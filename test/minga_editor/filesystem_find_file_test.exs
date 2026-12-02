defmodule MingaEditor.FilesystemFindFileTest do
  # Uses the shared Project inventory and changes the VM cwd in the projectless cases.
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias Minga.Protocol.Opcodes
  alias Minga.Test.SessionCase
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.EventLog.EventRecord
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.SessionStore
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.FindFileWorkflow
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Router
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.State.Workspace
  alias MingaEditor.TabWorkflow
  alias MingaEditor.Target
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FetchEffect
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.FilesystemContext
  alias MingaEditor.UI.Picker.FilesystemQuery
  alias MingaEditor.UI.Picker.FindFileSession
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias MingaEditor.WorkspaceWorkflow

  @op_gui_action Opcodes.gui_action()
  @gui_action_picker_query_changed Opcodes.gui_action_picker_query_changed()
  @gui_action_picker_item_activate Opcodes.gui_action_picker_item_activate()

  test "project finder switches to an absolute directory and restores the captured project source",
       %{
         tmp_dir: tmp_dir
       } do
    project = Path.join(tmp_dir, "project")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir!(project)
    File.mkdir!(outside)
    {:ok, root} = Root.directory(project)
    session = FindFileSession.new(project, tmp_dir, WorkspaceSnapshot.activate(root))
    state = project_picker_state(session)

    switched =
      PickerUI.replace_query(state, picker_state(state).query_generation, 1, outside <> "/")

    {:picker, %{picker_ui: filesystem}} = switched.shell_runtime.state.modal

    assert filesystem.source == DirectorySource
    assert filesystem.picker.query == outside <> "/"
    assert filesystem.context.query.resolution == {:browse, outside, ""}
    assert filesystem.restore == 0

    restored = PickerUI.replace_query(switched, filesystem.query_generation, 2, "readme")
    {:picker, %{picker_ui: project_picker}} = restored.shell_runtime.state.modal

    assert project_picker.source == FileSource
    assert project_picker.picker.query == "readme"
    assert project_picker.context.find_file_session == session
    assert project_picker.restore == 0
  end

  test "filtering a loaded directory reuses its direct children and invalidates the old query", %{
    tmp_dir: tmp_dir
  } do
    alpha = Path.join(tmp_dir, "alpha.txt")
    File.write!(alpha, "alpha")
    File.write!(Path.join(tmp_dir, "beta.txt"), "beta")
    query = directory_query(tmp_dir)
    ready = ready_directory_state(query)
    {:picker, %{picker_ui: before}} = ready.shell_runtime.state.modal
    File.rm!(alpha)

    filtered =
      PickerUI.replace_query(
        ready,
        before.query_generation,
        1,
        Path.join(tmp_dir, "alp")
      )

    {:picker, %{picker_ui: after_edit}} = filtered.shell_runtime.state.modal

    assert after_edit.load_status == :ready
    assert after_edit.fetch_revision == nil
    refute after_edit.context.query.identity == query.identity
    assert [%Item{id: %FilesystemCandidate{path: path}}] = after_edit.picker.filtered
    assert path == alpha
    refute PickerState.current_fetch?(after_edit, before.fetch_revision, query.identity)
  end

  test "folder confirmation stays in one picker and preserves its original restore point", %{
    tmp_dir: tmp_dir
  } do
    nested = Path.join(tmp_dir, "folder with space")
    File.mkdir!(nested)
    File.write!(Path.join(nested, "inside.txt"), "inside")
    ready = ready_directory_state(directory_query(tmp_dir))
    {:picker, %{picker_ui: picker_state}} = ready.shell_runtime.state.modal

    directory =
      Enum.find(picker_state.picker.filtered, &match?(%FilesystemCandidate{path: ^nested}, &1.id))

    selected = select_item(picker_state, directory)
    state = replace_picker_state(ready, selected)

    navigated = PickerUI.handle_key(state, 13, 0)
    assert {:picker, %{picker_ui: next}} = navigated.shell_runtime.state.modal
    assert next.source == DirectorySource
    assert next.restore == picker_state.restore

    assert next.picker.query ==
             FilesystemQuery.for_directory(picker_state.context.query.session, nested).text

    assert next.context.query.resolution == {:browse, nested, ""}

    typed = PickerUI.handle_key(navigated, ?i, 0)
    assert picker_state(typed).picker.query == next.picker.query <> "i"

    backed_up = PickerUI.handle_key(navigated, 127, 0)

    assert picker_state(backed_up).context.query.resolution ==
             {:browse, tmp_dir, "folder with space"}
  end

  test "Tab on a folder descends into it and lists its entries without opening anything", %{
    tmp_dir: tmp_dir
  } do
    nested = Path.join(tmp_dir, "nested")
    File.mkdir!(nested)
    inside = Path.join(nested, "inside.txt")
    File.write!(inside, "inside")
    ready = ready_directory_state(directory_query(tmp_dir))
    before = picker_state(ready)

    directory =
      Enum.find(before.picker.filtered, &match?(%FilesystemCandidate{path: ^nested}, &1.id))

    state = replace_picker_state(ready, select_item(before, directory))

    tabbed = PickerUI.handle_key(state, 9, 0)
    descended = picker_state(tabbed)

    assert descended.source == DirectorySource

    assert descended.picker.query ==
             FilesystemQuery.for_directory(before.context.query.session, nested).text

    assert descended.context.query.resolution == {:browse, nested, ""}
    assert descended.acknowledged_query_edit_seq == before.acknowledged_query_edit_seq

    listed = picker_state(complete_current_fetch(tabbed))
    assert contains_path?(listed.picker.filtered, inside)
    assert tabbed.workspace.buffers.list == ready.workspace.buffers.list
  end

  test "Tab on a file completes the query to its path and keeps the picker open", %{
    tmp_dir: tmp_dir
  } do
    alpha = Path.join(tmp_dir, "alpha.txt")
    File.write!(alpha, "alpha")
    File.write!(Path.join(tmp_dir, "beta.txt"), "beta")
    ready = ready_directory_state(directory_query(tmp_dir))
    before = picker_state(ready)
    file = Enum.find(before.picker.filtered, &match?(%FilesystemCandidate{path: ^alpha}, &1.id))
    state = replace_picker_state(ready, select_item(before, file))

    tabbed = PickerUI.handle_key(state, 9, 0)
    completed = picker_state(tabbed)
    expected_text = FilesystemQuery.display_path(before.context.query, alpha)

    assert completed.source == DirectorySource
    assert completed.picker.query == expected_text
    assert completed.context.query.text == expected_text
    assert completed.load_status == :ready
    assert completed.fetch_revision == nil
    assert completed.acknowledged_query_edit_seq == before.acknowledged_query_edit_seq
    assert %Item{id: %FilesystemCandidate{path: ^alpha}} = Picker.selected_item(completed.picker)
    assert tabbed.workspace.buffers.list == ready.workspace.buffers.list

    opened = PickerUI.handle_key(tabbed, 13, 0)
    on_exit(fn -> stop_added_buffers(opened, ready) end)
    assert opened.shell_runtime.state.modal == :none
    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == alpha
  end

  test "native query and semantic activation open the exact Unicode file outside a different project",
       %{
         tmp_dir: tmp_dir
       } do
    project = Path.join(tmp_dir, "project")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir!(project)
    File.mkdir!(outside)
    path = Path.join(outside, "résumé file.txt")
    File.write!(path, "opened through native actions")
    {:ok, root} = Root.directory(project)
    session = FindFileSession.new(project, tmp_dir, WorkspaceSnapshot.activate(root))
    state = project_picker_state(session)
    generation = picker_state(state).query_generation

    query_packet =
      <<@op_gui_action, @gui_action_picker_query_changed, generation::32, 1::32,
        byte_size(path)::16, path::binary>>

    assert {:ok, {:gui_action, query_action}} = Protocol.decode_event(query_packet)
    loading = GuiActionHandler.dispatch(state, query_action)
    ready = complete_current_fetch(loading)
    {:picker, %{picker_ui: picker_state}} = ready.shell_runtime.state.modal
    assert [%Item{id: %FilesystemCandidate{path: ^path}}] = picker_state.picker.filtered

    generation = picker_state.activation_offer.generation
    activation_id = picker_state.activation_offer.items |> hd() |> elem(0)

    activation_packet =
      <<@op_gui_action, @gui_action_picker_item_activate, generation::32, activation_id::32>>

    assert {:ok, {:gui_action, activation_action}} = Protocol.decode_event(activation_packet)
    opened = GuiActionHandler.dispatch(ready, activation_action)
    on_exit(fn -> stop_added_buffers(opened, state) end)

    assert opened.shell_runtime.state.modal == :none
    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == path
  end

  test "a disappeared selected file keeps the query open and reports the exact failure", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "vanishes.txt")
    File.write!(path, "temporary")
    ready = ready_directory_state(FilesystemQuery.parse(session(tmp_dir), path))
    {:picker, %{picker_ui: picker_state}} = ready.shell_runtime.state.modal
    File.rm!(path)

    failed = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: after_failure}} = failed.shell_runtime.state.modal
    assert after_failure.picker.query == path
    assert {:error, message} = after_failure.load_status
    assert message =~ "does not exist"
    assert failed.shell_runtime.state.notice.message == message
    assert picker_state.restore == after_failure.restore
  end

  test "a selected entry that changes into a directory is not opened as a file", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "changes-kind.txt")
    File.write!(path, "temporary")
    ready = ready_directory_state(FilesystemQuery.parse(session(tmp_dir), path))
    File.rm!(path)
    File.mkdir!(path)

    failed = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: after_failure}} = failed.shell_runtime.state.modal
    assert after_failure.picker.query == path
    assert {:error, message} = after_failure.load_status
    assert message =~ "directory"
    assert failed.workspace.buffers.list == ready.workspace.buffers.list
  end

  test "an unreadable selected file keeps the picker and exact query", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "unreadable.txt")
    File.write!(path, "private")
    ready = ready_directory_state(FilesystemQuery.parse(session(tmp_dir), path))
    File.chmod!(path, 0o000)
    on_exit(fn -> File.chmod(path, 0o600) end)

    failed = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: after_failure}} = failed.shell_runtime.state.modal
    assert after_failure.picker.query == path
    assert {:error, message} = after_failure.load_status
    assert message =~ "eacces" or message =~ "readable"
    assert failed.workspace.buffers.list == ready.workspace.buffers.list
  end

  test "a rejected binary file keeps the picker and does not register a buffer", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "binary.dat")
    File.write!(path, <<255, 254, 253>>)
    ready = ready_directory_state(FilesystemQuery.parse(session(tmp_dir), path))

    failed = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: after_failure}} = failed.shell_runtime.state.modal
    assert after_failure.picker.query == path
    assert {:error, message} = after_failure.load_status
    assert message =~ "binary_file"
    assert Minga.Buffer.pid_for_path(path) == :not_found
  end

  test "target-first filesystem opens deduplicate a later symlink without project side effects",
       %{
         tmp_dir: tmp_dir
       } do
    assert_filesystem_symlink_dedup(tmp_dir, :target_first)
  end

  test "alias-first filesystem opens canonicalize before duplicate lookup without project side effects",
       %{
         tmp_dir: tmp_dir
       } do
    assert_filesystem_symlink_dedup(tmp_dir, :alias_first)
  end

  test "an oversized exact target uses the production refusal surface without opening file bytes",
       %{
         tmp_dir: tmp_dir
       } do
    options_server =
      start_supervised!(
        {Options, name: :"filesystem_find_opts_#{System.unique_integer([:positive])}"}
      )

    Options.set(options_server, :max_file_size, 8)
    path = Path.join(tmp_dir, "oversized.txt")
    File.write!(path, "these bytes must not enter a file buffer")

    initial = TestHelpers.base_state(content: "initial")
    state = %{initial | interaction: Interaction.new(options_server: options_server)}
    opened = state |> ready_for_file(path, tmp_dir) |> PickerUI.handle_key(13, 0)
    on_exit(fn -> stop_added_buffers(opened, initial) end)

    assert opened.shell_runtime.state.modal == :none
    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == nil
    assert Minga.Buffer.content(opened.workspace.buffers.active) =~ "File too large for Minga V1"
    assert Minga.Buffer.pid_for_path(path) == :not_found
  end

  test "an older directory result cannot replace a newer query even when it completes last", %{
    tmp_dir: tmp_dir
  } do
    first_dir = Path.join(tmp_dir, "first")
    second_dir = Path.join(tmp_dir, "second")
    File.mkdir!(first_dir)
    File.mkdir!(second_dir)
    File.write!(Path.join(first_dir, "old.txt"), "old")
    File.write!(Path.join(second_dir, "new.txt"), "new")
    first_query = FilesystemQuery.for_directory(session(tmp_dir), first_dir)
    {first_loading, first_request} = loading_directory_state(first_query)
    {:ok, first_result} = FetchEffect.run(first_request.effect)

    second_loading =
      PickerUI.replace_query(
        first_loading,
        picker_state(first_loading).query_generation,
        1,
        second_dir <> "/"
      )

    second_ready = complete_current_fetch(second_loading)
    first_outcome = Outcome.completed(first_request, first_result)

    assert {^second_ready, %Outcome{value: {:stale, :picker_closed_or_replaced}}} =
             FetchEffect.apply(second_ready, first_outcome)

    {:picker, %{picker_ui: current}} = second_ready.shell_runtime.state.modal
    assert contains_path?(current.picker.items, Path.join(second_dir, "new.txt"))
    refute contains_path?(current.picker.items, Path.join(first_dir, "old.txt"))
  end

  test "a project result captured before another activation is rejected before publication", %{
    tmp_dir: tmp_dir
  } do
    original_workspace = Project.snapshot()
    project_a = Path.join(tmp_dir, "project-a")
    project_b = Path.join(tmp_dir, "project-b")
    File.mkdir!(project_a)
    File.mkdir!(project_b)
    File.write!(Path.join(project_a, "a.txt"), "A")
    File.write!(Path.join(project_b, "b.txt"), "B")
    {:ok, root_a} = Root.directory(project_a)
    {:ok, root_b} = Root.directory(project_b)
    snapshot_a = activate_project!(root_a)
    on_exit(fn -> restore_project(original_workspace) end)

    session = FindFileSession.new(project_a, tmp_dir, snapshot_a)
    {loading, request} = loading_project_state(session)
    {:ok, result} = FetchEffect.run(request.effect)
    snapshot_b = activate_project!(root_b)
    outcome = Outcome.completed(request, result)

    assert snapshot_b.activation_id != snapshot_a.activation_id

    assert {^loading, %Outcome{value: {:stale, :picker_closed_or_replaced}}} =
             FetchEffect.apply(loading, outcome)

    assert picker_state(loading).picker.items == []
  end

  test "an installed project candidate is rejected after another workspace activates", %{
    tmp_dir: tmp_dir
  } do
    original_workspace = Project.snapshot()
    project_a = Path.join(tmp_dir, "project-a")
    project_b = Path.join(tmp_dir, "project-b")
    File.mkdir!(project_a)
    File.mkdir!(project_b)
    path_a = Path.join(project_a, "a.txt")
    File.write!(path_a, "A")
    File.write!(Path.join(project_b, "b.txt"), "B")
    {:ok, root_a} = Root.directory(project_a)
    {:ok, root_b} = Root.directory(project_b)
    snapshot_a = activate_project!(root_a)
    on_exit(fn -> restore_project(original_workspace) end)

    session = FindFileSession.new(project_a, tmp_dir, snapshot_a)
    {loading, request} = loading_project_state(session)
    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(loading, Outcome.completed(request, result))

    assert [%Item{id: %MingaEditor.UI.Picker.ProjectFileCandidate{activation_id: activation_id}}] =
             picker_state(ready).picker.items

    assert activation_id == snapshot_a.activation_id
    _snapshot_b = activate_project!(root_b)
    rejected = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: rejected_picker}} = rejected.shell_runtime.state.modal
    assert rejected_picker.picker.query == ""
    assert rejected.shell_runtime.state.notice.message =~ "Project changed"
    assert rejected.workspace.buffers.list == ready.workspace.buffers.list
    assert Minga.Buffer.pid_for_path(path_a) == :not_found
  end

  test "projectless workflow starts at captured cwd even when the file tree was never opened", %{
    tmp_dir: tmp_dir
  } do
    original_workspace = Project.snapshot()
    previous_cwd = File.cwd!()
    Project.close()
    _ = :sys.get_state(Project)
    File.cd!(tmp_dir)

    on_exit(fn ->
      File.cd!(previous_cwd)
      restore_project(original_workspace)
    end)

    state = FindFileWorkflow.open(TestHelpers.base_state(content: "initial"))
    assert {:picker, %{picker_ui: picker_state}} = state.shell_runtime.state.modal
    assert picker_state.source == DirectorySource
    assert picker_state.context.query.resolution == {:browse, tmp_dir, ""}

    expected_session = FindFileSession.new(tmp_dir, Path.expand("~"), nil)

    assert picker_state.picker.query ==
             FilesystemQuery.for_directory(expected_session, tmp_dir).text
  end

  test "general and project-specific finders keep distinct project source contexts", %{
    tmp_dir: tmp_dir
  } do
    original_workspace = Project.snapshot()
    project = Path.join(tmp_dir, "project")
    File.mkdir!(project)
    {:ok, root} = Root.directory(project)
    assert {:ok, %WorkspaceSnapshot{activation_id: activation_id}} = Project.activate(root)

    on_exit(fn -> restore_project(original_workspace) end)

    general = FindFileWorkflow.open(TestHelpers.base_state(content: "general"))
    assert picker_state(general).source == FileSource

    assert %FindFileSession{project_root: ^root, project_activation_id: ^activation_id} =
             picker_state(general).context.find_file_session

    project_only =
      ProjectCommands.execute(TestHelpers.base_state(content: "project"), :project_find_file)

    assert picker_state(project_only).source == FileSource
    assert picker_state(project_only).context == nil
  end

  describe "Find file in project from a conversation" do
    test "a semantic choice opens the first ordinary file from Home; SPC a v returns to B, not A",
         %{tmp_dir: dir} do
      api = project_file!(dir, "apps/api/config/settings.txt", "identical")
      web = project_file!(dir, "apps/web/config/settings.txt", "identical")
      home = project_home(dir)
      assert active_tab(home) == nil

      {first, a, draft_a} = add_conversation(home, "Draft for A")
      {second, b, draft_b} = add_conversation(first, "Draft for B")
      :ok = Events.subscribe(:buffer_opened, second.extension_surfaces.events_registry)

      selected =
        second |> open_project_picker() |> click_project_file("apps/web/config/settings.txt")

      buffer = selected.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(selected, home) end)

      assert %Tab{id: file_tab, kind: :file, group_id: 0} = active_tab(selected)
      assert Buffer.file_path(buffer) == web

      assert_received {:minga_event, :buffer_opened,
                       %Events.BufferEvent{buffer: ^buffer, path: ^web}}

      refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^web}}

      assert %Window{content: {:buffer, ^buffer}} =
               SessionState.active_window_struct(selected.workspace)

      assert TabBar.count(tab_bar(selected)) == 3
      assert :ok = Buffer.insert_text(buffer, "web ")
      assert :ok = Buffer.save(buffer)
      assert File.read!(api) == "identical"
      assert File.read!(web) == "web identical"

      returned = keys(selected, " av")
      assert %Tab{id: ^b, kind: :agent} = active_tab(returned)
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Draft for B"
      assert Buffer.content(draft_a) == "Draft for A"
      assert TabBar.get(tab_bar(returned), a) == TabBar.get(tab_bar(selected), a)
      assert Runtime.active_session(returned.shell_runtime) == nil
      assert TabBar.count(tab_bar(returned)) == 3

      # The existing reveal command also makes the file the return leg from B.
      assert %Tab{id: ^file_tab} = returned |> keys("\e av") |> active_tab()
    end

    test "Enter prefers the dirty file's split even when its standalone tab comes first",
         %{tmp_dir: dir} do
      web = project_file!(dir, "web/settings.txt", "web on disk")
      api = project_file!(dir, "api/settings.txt", "api on disk")
      dirty = start_supervised!({BufferProcess, file_path: web}, id: :web)
      sibling = start_supervised!({BufferProcess, file_path: api}, id: :api)
      assert :ok = Buffer.insert_text(dirty, "unsaved ")

      home = project_home(dir)
      standalone = BufferRegistry.add_buffer(home, dirty)
      standalone_id = active_tab(standalone).id

      tabs =
        TabBar.update_context(
          tab_bar(standalone),
          standalone_id,
          SessionState.to_tab_context(standalone.workspace)
        )

      standalone = WorkspaceWorkflow.install_tab_bar(standalone, tabs)
      manual = manual_split(standalone, sibling, dirty)
      split_id = active_tab(manual).id
      {second, b, draft_b} = add_conversation(manual, "Keep the work")

      selected =
        second
        |> open_project_picker()
        |> select_project_file("web/settings.txt")
        |> keys("\r")

      assert %Tab{id: ^split_id, kind: :file, group_id: 0} = active_tab(selected)
      assert selected.workspace.keymap_scope == :editor
      assert selected.workspace.buffers.active == dirty
      assert Buffer.content(dirty) == "unsaved web on disk"
      assert Buffer.dirty?(dirty)
      assert File.read!(web) == "web on disk"
      assert selected.workspace.windows.tree == manual.workspace.windows.tree
      assert %{active: 2, map: windows} = selected.workspace.windows
      assert %Window{content: {:buffer, ^sibling}} = Map.fetch!(windows, 1)
      assert %Window{content: {:buffer, ^dirty}} = Map.fetch!(windows, 2)
      assert Buffer.content(sibling) == "api on disk"
      assert TabBar.count(tab_bar(selected)) == 3

      assert %{context: %{buffers: %Buffers{active: ^dirty}}} =
               TabBar.get(tab_bar(selected), standalone_id)

      returned = keys(selected, " av")
      assert %Tab{id: ^b} = active_tab(returned)
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Keep the work"
    end

    test "an already-open file row cannot leave the conversation after becoming a directory",
         %{tmp_dir: dir} do
      path = project_file!(dir, "replace.txt", "kept in memory")
      buffer = start_supervised!({BufferProcess, file_path: path})
      assert :ok = Buffer.insert_text(buffer, "dirty ")
      {conversation, b, draft} = dir |> project_home() |> add_conversation("Hold this draft")
      ready = open_project_picker(conversation)
      history = Project.recent_files()
      File.rm!(path)
      File.mkdir!(path)

      refused = keys(ready, "\r")
      assert active_tab(refused).id == b
      assert refused.workspace.agent_ui.panel.prompt_buffer == draft
      assert NoticeWorkflow.message(refused) == "Could not open replace.txt"
      assert Buffer.content(buffer) == "dirty kept in memory"
      assert Project.recent_files() == history
    end

    for change <- [:close, :retarget] do
      test "a #{change} between finding a pane and committing the focus keeps the conversation",
           %{tmp_dir: dir} do
        target_path = project_file!(dir, "target.txt", "target")
        sibling_path = project_file!(dir, "sibling.txt", "sibling")
        target = start_supervised!({BufferProcess, file_path: target_path}, id: :target)
        sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
        assert :ok = Buffer.insert_text(target, "dirty ")
        manual = dir |> project_home() |> manual_split(sibling, target)
        {conversation, b, draft} = add_conversation(manual, "Stay here")
        ready = conversation |> open_project_picker() |> select_project_file("target.txt")
        history = Project.recent_files()
        ref = pause_buffer_call(sibling, :cursor)

        # During focus preparation the editor asks the outgoing sibling for
        # its cursor. The selected buffer changes before that call completes.
        task = Task.async(fn -> keys(ready, "\r") end)
        assert_receive {:before_focus_commit, ^ref}, 1_000

        change_target(unquote(change), target, dir)

        send(sibling, {:resume_focus, ref})
        refused = Task.await(task)
        assert active_tab(refused).id == b
        assert refused.workspace.agent_ui.panel.prompt_buffer == draft
        assert NoticeWorkflow.message(refused) == "Could not open target.txt"
        assert Project.recent_files() == history
      end
    end

    test "a project activation during exact validation cannot focus the pane or move its cursor",
         %{tmp_dir: dir} do
      path = project_file!(dir, "target.txt", "target")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      other_dir = Path.join(dir, "other")
      File.mkdir!(other_dir)
      {:ok, other} = Root.directory(other_dir)
      target = start_supervised!({BufferProcess, file_path: path}, id: :target)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      assert :ok = Buffer.move_to(target, {0, 3})
      manual = dir |> project_home() |> manual_split(sibling, target)
      {conversation, b, draft} = add_conversation(manual, "Do not leave")
      ready = conversation |> open_project_picker() |> select_project_file("target.txt")
      history = Project.recent_files()
      ref = pause_buffer_call(target, {:validate_local_file_navigation, path})

      task = Task.async(fn -> keys(ready, "\r") end)
      assert_receive {:before_focus_commit, ^ref}, 1_000
      assert {:ok, _snapshot} = Project.activate(other)
      send(target, {:resume_focus, ref})
      refused = Task.await(task)

      assert active_tab(refused).id == b
      assert refused.workspace.agent_ui.panel.prompt_buffer == draft
      assert NoticeWorkflow.message(refused) =~ "Project changed"
      assert Buffer.cursor(target) == {0, 3}
      assert Project.recent_files() == history
    end

    for change <- [:delete, :retarget_symlink, :retarget_buffer_and_symlink] do
      test "a #{change} while the final project snapshot waits refuses the exact file",
           %{tmp_dir: dir} do
        path = project_file!(dir, "target.txt", "target")
        sibling_path = project_file!(dir, "sibling.txt", "sibling")
        {backing_path, change_on_disk} = backing_path_fixture(unquote(change), dir, path)
        target = start_supervised!({BufferProcess, file_path: backing_path}, id: :target)
        sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
        assert :ok = Buffer.insert_text(target, "dirty ")
        assert :ok = Buffer.move_to(target, {0, 3})
        manual = dir |> project_home() |> manual_split(sibling, target)
        {conversation, b, draft} = add_conversation(manual, "Stay here")
        ready = conversation |> open_project_picker() |> select_project_file("target.txt")
        history = Project.recent_files()
        events = ready.extension_surfaces.events_registry
        :ok = Events.subscribe(:buffer_opened, events)

        gate = :atomics.new(1, [])

        {proxy, snapshot_ref} =
          proxy_project_snapshot(self(), fn ->
            if :atomics.get(gate, 1) == 1, do: {:ok, target}, else: :not_found
          end)

        # Pass the picker's earlier project checks before pausing the final snapshot.
        buffer_ref = pause_buffer_call(target, {:validate_local_file_navigation, path})
        state = %{ready | interaction: %{ready.interaction | project_server: proxy}}
        task = Task.async(fn -> keys(state, "\r") end)
        assert_receive {:before_focus_commit, ^buffer_ref}, 1_000
        :atomics.put(gate, 1, 1)
        send(target, {:resume_focus, buffer_ref})
        assert_receive {:staged_file, ^snapshot_ref, ^target}, 1_000

        assert :ok = change_on_disk.(target)
        :atomics.put(gate, 1, 0)
        send(proxy, {:resume_focus, snapshot_ref})
        refused = Task.await(task)

        assert active_tab(refused).id == b
        assert refused.workspace.agent_ui.panel.prompt_buffer == draft
        assert Buffer.content(draft) == "Stay here"
        assert NoticeWorkflow.message(refused) == "Could not open target.txt"
        assert Buffer.cursor(target) == {0, 3}
        assert Buffer.content(target) == "dirty target"
        assert Project.recent_files() == history
        refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
      end
    end

    for disposition <- [:clean, :dirty] do
      test "a fresh #{disposition} buffer is not announced before the final project admission",
           %{tmp_dir: dir} do
        path = project_file!(dir, "target.txt", "target")
        other_dir = Path.join(dir, "other")
        File.mkdir!(other_dir)
        {:ok, other} = Root.directory(other_dir)
        {conversation, b, draft} = dir |> project_home() |> add_conversation("Do not leave")
        ready = open_project_picker(conversation)
        history = Project.recent_files()
        events = ready.extension_surfaces.events_registry
        :ok = Events.subscribe(:buffer_opened, events)
        :ok = Events.subscribe(:buffer_closed, events)

        {proxy, ref} = proxy_project_snapshot(self(), fn -> Buffer.pid_for_path(path) end)
        state = %{ready | interaction: %{ready.interaction | project_server: proxy}}
        task = Task.async(fn -> keys(state, "\r") end)
        assert_receive {:staged_file, ^ref, buffer}, 1_000
        monitor = Process.monitor(buffer)
        refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}

        prepare_rejected_file(unquote(disposition), buffer)
        assert {:ok, _snapshot} = Project.activate(other)
        send(proxy, {:resume_focus, ref})
        refused = Task.await(task)

        assert active_tab(refused).id == b
        assert refused.workspace.agent_ui.panel.prompt_buffer == draft
        assert NoticeWorkflow.message(refused) =~ "Project changed"
        assert Project.recent_files() == history
        assert_rejected_file(unquote(disposition), refused, buffer, path, monitor)
        refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
        refute_received {:minga_event, :buffer_closed, %Events.BufferClosedEvent{path: ^path}}
      end
    end

    test "preview, cancel, stale choice, missing file, and failed read keep the conversation and draft",
         %{tmp_dir: dir} do
      path = project_file!(dir, "will-vanish.txt", "temporary")
      _binary = project_file!(dir, "binary.dat", <<255, 254, 253>>)
      {conversation, b, draft} = dir |> project_home() |> add_conversation("Do not lose this")
      ready = open_project_picker(conversation)

      preview = Router.dispatch(ready, ?j, 2)
      assert picker_state(preview).picker.selected != picker_state(ready).picker.selected
      assert active_tab(preview).id == b
      assert preview.workspace.windows == conversation.workspace.windows
      assert preview.workspace.buffers == conversation.workspace.buffers
      canceled = keys(preview, "\e")
      assert canceled.shell_runtime.state.modal == :none
      assert active_tab(canceled).id == b

      binary = ready |> select_project_file("binary.dat") |> keys("\r")
      assert NoticeWorkflow.message(binary) == "Could not open binary.dat"
      assert active_tab(binary).id == b
      assert binary.workspace.buffers == conversation.workspace.buffers

      File.rm!(path)
      missing = ready |> select_project_file("will-vanish.txt") |> keys("\r")
      assert NoticeWorkflow.message(missing) == "Could not open will-vanish.txt"
      assert active_tab(missing).id == b
      assert missing.workspace.buffers == conversation.workspace.buffers

      other = Path.join(dir, "other-project")
      File.mkdir!(other)
      {:ok, other_root} = Root.directory(other)
      _snapshot = activate_project!(other_root)
      stale = ready |> select_project_file("will-vanish.txt") |> keys("\r")
      assert NoticeWorkflow.message(stale) =~ "Project changed"
      assert active_tab(stale).id == b
      assert stale.workspace.agent_ui.panel.prompt_buffer == draft
      assert Buffer.content(draft) == "Do not lose this"
    end

    test "project finder cannot refresh onto another project or create from a zero-result query",
         %{tmp_dir: dir} do
      old = Path.join(dir, "original")
      _path = project_file!(old, "old.txt", "old")
      new = Path.join(dir, "new")
      _path = project_file!(new, "new.txt", "new")
      {conversation, b, draft} = old |> project_home() |> add_conversation("Keep this")
      ready = open_project_picker(conversation)
      generation = picker_state(ready).query_generation
      empty = PickerUI.replace_query(ready, generation, 1, "new-file.txt")
      assert picker_state(empty).picker.filtered == []
      canceled = keys(empty, "\r")
      assert active_tab(canceled).id == b
      refute File.exists?(Path.join(old, "new-file.txt"))

      {:ok, other_root} = Root.directory(new)
      _snapshot = activate_project!(other_root)
      refreshed = PickerUI.refresh_items(ready)
      {refused, _outcome} = apply_project_fetch(refreshed)

      assert {:error, "Directory workspace is no longer active"} =
               picker_state(refused).load_status

      refute Enum.any?(picker_state(refused).picker.filtered, fn item ->
               match?(%ProjectFileCandidate{path: "new.txt"}, item.id)
             end)

      {wrong_root, _outcome} = conversation |> keys(" pf") |> apply_project_fetch()

      assert {:error, "Directory workspace is no longer active"} =
               picker_state(wrong_root).load_status

      assert active_tab(wrong_root).id == b
      assert Buffer.content(draft) == "Keep this"
      refute File.exists?(Path.join(new, "new-file.txt"))
    end

    test "a local selection opens disk content despite a remote path collision and an unpublished edit",
         %{tmp_dir: dir} do
      path = project_file!(dir, "shared.txt", "local bytes")
      {state, b, _draft} = dir |> project_home() |> add_conversation("Keep my draft")
      {:ok, view} = ProjectView.overlay(Path.dirname(path))
      on_exit(fn -> ProjectView.close(view) end)
      assert :ok = ProjectView.write_file(view, "shared.txt", "unpublished bytes")

      remote =
        start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}})

      assert :ok = Buffer.insert_text(remote, "remote ")
      assert Buffer.pid_for_path(path) == :not_found
      assert Buffer.pid_for_file(path) == :not_found

      # This is a real unpublished overlay for the same logical project path,
      # and the remote namesake is in B's buffer inventory.
      tabs = TabBar.set_workspace_project_view(tab_bar(state), active_tab(state).group_id, view)
      shell = ShellState.install_tab_bar(Runtime.state(state.shell_runtime), tabs)
      runtime = Runtime.install_traditional_state(state.shell_runtime, shell)

      conversation =
        %{state | shell_runtime: runtime}
        |> MingaEditor.Handlers.BufferRegistry.retain_open_file(remote)

      opened =
        conversation |> open_project_picker() |> select_project_file("shared.txt") |> keys("\r")

      local = opened.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(opened, conversation) end)
      assert local != remote
      assert Buffer.storage(local) == :local
      assert Buffer.file_path(local) == path
      assert Buffer.content(local) == "local bytes"
      assert %Tab{group_id: 0, kind: :file} = active_tab(opened)
      assert Buffer.content(remote) == "remote local bytes"
      assert {:ok, "unpublished bytes"} = ProjectView.read_file(view, "shared.txt")

      assert :ok = Buffer.insert_text(local, "dirty ")
      events = opened.extension_surfaces.events_registry
      assert {:ok, ^local, :existing} = Buffer.acquire_file(path, events, [])
      assert {:ok, ^local} = Buffer.pid_for_file(path)

      {:ok, fresh_view} = ProjectView.overlay(Path.dirname(path))
      on_exit(fn -> ProjectView.close(fresh_view) end)
      assert {:ok, "dirty local bytes"} = ProjectView.read_file(fresh_view, "shared.txt")

      assert :ok = GenServer.stop(remote)
      assert {:ok, ^local, :existing} = Buffer.acquire_file(path, events, [])
      assert Buffer.content(local) == "dirty local bytes"

      returned = keys(opened, " av")
      assert active_tab(returned).id == b
      reopened = returned |> keys("\e") |> open_project_picker() |> keys("\r")
      assert reopened.workspace.buffers.active == local
    end

    test "saving a remote namesake cannot make ordinary local open show the remote buffer", %{
      tmp_dir: dir
    } do
      path = project_file!(dir, "shared.txt", "local bytes")
      home = project_home(dir)
      events = home.extension_surfaces.events_registry
      :ok = Events.subscribe(:buffer_saved, events)

      remote =
        start_supervised!({
          BufferProcess,
          file_path: path, storage: {:remote, node(), path}, events_registry: events
        })

      state = BufferRegistry.add_buffer(home, remote)
      {runtime, workspace} = Runtime.route_buffer_switched(state.shell_runtime, state.workspace)
      state = %{state | shell_runtime: runtime, workspace: workspace}
      remote_tab = active_tab(state).id

      assert :ok = Buffer.insert_text(remote, "saved ")
      assert :ok = Buffer.save(remote)
      assert_receive {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: ^remote}} = saved
      {state, _effects} = FileEventHandler.handle(state, saved)

      assert %Tab{payload: %Tab.File{file_ref: %{kind: :buffer, buffer_pid: ^remote}}} =
               TabBar.get(tab_bar(state), remote_tab)

      assert :ok = Buffer.insert_text(remote, "unsaved ")
      assert {:ok, opened} = BufferRegistry.open_file_by_path_result(state, path)
      on_exit(fn -> stop_added_buffers(opened, state) end)
      local = opened.workspace.buffers.active
      assert local != remote

      assert %{content: {:buffer, ^local}} =
               opened.workspace.windows.map[opened.workspace.windows.active]

      assert Buffer.storage(local) == :local
      assert Buffer.content(local) == "saved local bytes"
      assert Buffer.dirty?(remote)
    end

    test "a removed conversation refuses the return once and does not open A on that press",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      {first, a, draft_a} = add_conversation(home, "Leave A alone")
      {second, b, _draft_b} = add_conversation(first, "This destination will change")
      opened = second |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(opened, home) end)
      %Tab{id: file, group_id: 0} = active_tab(opened)
      tabs = tab_bar(opened)
      {:ok, removed} = TabBar.remove(tabs, b)
      refused = opened |> WorkspaceWorkflow.install_tab_bar(removed) |> keys(" av")
      assert %Tab{id: ^file, payload: %Tab.File{conversation_return: nil}} = active_tab(refused)
      assert NoticeWorkflow.message(refused) =~ "Conversation is no longer available"
      assert TabBar.count(tab_bar(refused)) == TabBar.count(removed)
      assert TabBar.get(tab_bar(refused), a) == TabBar.get(tabs, a)
      assert Buffer.content(draft_a) == "Leave A alone"
    end

    test "a pending restart keeps B's receipt until continuity or terminal stop is known",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      {first, a, draft_a} = add_conversation(home, "Draft for A")
      {conversation, b, draft} = add_conversation(first, "Draft through bind")
      ready = open_project_picker(conversation)
      store = Path.join(dir, "records")

      session =
        SessionCase.start_test_session(
          provider: Minga.Test.SessionMockProvider,
          persist?: true,
          session_store_dir: store,
          hooks_enabled?: false
        )

      %{connection: connection} = Session.editor_snapshot(session)
      assert is_reference(connection.conversation)
      owner = active_tab(conversation).group_id
      tabs = TabBar.set_workspace_session(tab_bar(ready), owner, session)
      ui = UIState.project_connection(ready.workspace.agent_ui, connection)

      opened =
        ready
        |> WorkspaceWorkflow.install_tab_bar(tabs)
        |> TraditionalWorkflow.install_agent_ui(ui)
        |> keys("\r")

      on_exit(fn -> stop_added_buffers(opened, home) end)
      assert %Tab{kind: :file, group_id: 0} = active_tab(opened)
      back = keys(opened, " av")
      assert %Tab{id: ^b} = active_tab(back)
      assert Runtime.active_session(back.shell_runtime) == session
      assert Buffer.content(draft) == "Draft through bind"

      file = back |> keys("\e") |> open_project_picker() |> keys("\r")
      %Tab{id: file_id, payload: %Tab.File{conversation_return: receipt}} = active_tab(file)
      refute is_nil(receipt)
      id = Session.session_id(session)

      assert :ok =
               SessionStore.save(
                 %{
                   id: id,
                   timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                   model_name: "test:loaded",
                   usage: Session.usage(session),
                   messages: [],
                   continuation: Continuation.new()
                 },
                 store
               )

      assert :ok = GenServer.stop(session)

      waiting = keys(file, " av")

      assert %Tab{id: ^file_id, payload: %Tab.File{conversation_return: ^receipt}} =
               active_tab(waiting)

      assert NoticeWorkflow.message(waiting) ==
               "Conversation temporarily unavailable. Try SPC a v again."

      assert Runtime.active_session(waiting.shell_runtime) == nil
      assert Buffer.content(draft) == "Draft through bind"

      stopped =
        waiting
        |> BufferManagement.handle_agent_session_down(session, :normal)
        |> keys(" av")

      assert %Tab{id: ^file_id, payload: %Tab.File{conversation_return: nil}} =
               active_tab(stopped)

      assert NoticeWorkflow.message(stopped) =~ "Conversation is no longer available"
      assert Runtime.active_session(stopped.shell_runtime) == nil

      restarted =
        SessionCase.start_test_session(
          provider: Minga.Test.SessionMockProvider,
          persist?: true,
          session_store_dir: store,
          hooks_enabled?: false
        )

      assert :ok = Session.load_session(restarted, id)
      %{connection: restarted_connection} = Session.editor_snapshot(restarted)
      assert restarted_connection.target.session_id == id
      assert restarted_connection.conversation != connection.conversation

      resumed =
        waiting
        |> BufferManagement.handle_agent_session_restarted(id, session, restarted, :killed)
        |> keys(" av")

      assert active_tab(resumed).id == b
      assert Runtime.active_session(resumed.shell_runtime) == restarted
      assert resumed.workspace.agent_ui.panel.prompt_buffer == draft
      assert Buffer.content(draft) == "Draft through bind"
      assert Session.messages(restarted) == []
      assert TabBar.get(tab_bar(resumed), a) == TabBar.get(tab_bar(file), a)
      assert Buffer.content(draft_a) == "Draft for A"

      file = resumed |> keys("\e") |> open_project_picker() |> keys("\r")
      assert active_tab(file).id == file_id

      assert :ok = Session.load_session(restarted, id)
      %{connection: replacement} = Session.editor_snapshot(restarted)
      assert replacement.target.session_id == id
      assert replacement.conversation != restarted_connection.conversation

      {runtime, workspace, _persistence} =
        Runtime.route_agent_event(
          file.shell_runtime,
          file.workspace,
          restarted,
          {:connection_changed, replacement}
        )

      refused = keys(%{file | shell_runtime: runtime, workspace: workspace}, " av")

      assert %Tab{id: ^file_id, payload: %Tab.File{conversation_return: nil}} =
               active_tab(refused)

      assert NoticeWorkflow.message(refused) =~ "Conversation is no longer available"
    end

    test "a saved-draft hydration while the file is in front keeps the exact return",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      {conversation, b, empty_prompt} = add_conversation(home, "")
      owner = active_tab(conversation).group_id
      ready = open_project_picker(conversation)
      store = Path.join(dir, "records")

      session =
        SessionCase.start_test_session(
          provider: Minga.Test.SessionMockProvider,
          persist?: true,
          session_store_dir: store,
          hooks_enabled?: false
        )

      id = Session.session_id(session)
      messages = Session.messages(session)

      draft = %DraftSnapshot{
        text: "Hydrated draft",
        cursor: {0, 4},
        paste_blocks: [],
        attachments: []
      }

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, store)
      %{connection: connection} = Session.editor_snapshot(session)
      tabs = TabBar.set_workspace_session(tab_bar(ready), owner, session)
      ui = UIState.project_connection(ready.workspace.agent_ui, connection)

      file =
        ready
        |> WorkspaceWorkflow.install_tab_bar(tabs)
        |> TraditionalWorkflow.install_agent_ui(ui)
        |> keys("\r")

      on_exit(fn -> stop_added_buffers(file, home) end)
      assert %Tab{kind: :file, group_id: 0} = active_tab(file)

      assert_receive {:composer_draft_result, ^session, ^id, {^owner, ref},
                      {:ok, 1, ^draft} = result}

      hydrated = DraftWorkflow.handle_result(file, session, id, owner, ref, result)
      refute Process.alive?(empty_prompt)

      back = keys(hydrated, " av")
      assert active_tab(back).id == b
      assert Runtime.active_session(back.shell_runtime) == session
      prompt = back.workspace.agent_ui.panel.prompt_buffer
      assert prompt != empty_prompt
      on_exit(fn -> if Process.alive?(prompt), do: GenServer.stop(prompt) end)
      assert Buffer.content(prompt) == "Hydrated draft"
      assert Buffer.cursor(prompt) == {0, 4}
      assert Session.messages(session) == messages
    end

    test "return reveals the same remote record after reconnect and drains its queued replay",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      {conversation, b, _draft} = add_conversation(home, "Remote draft")
      owner = active_tab(conversation).group_id
      tabs = tab_bar(conversation)
      record = "remote-return"

      remote_workspace =
        tabs
        |> TabBar.get_workspace(owner)
        |> Workspace.put_remote_session("home", record, :disconnected, 41)

      opened =
        conversation
        |> WorkspaceWorkflow.install_tab_bar(TabBar.accept_workspace(tabs, remote_workspace))
        |> open_project_picker()
        |> keys("\r")

      on_exit(fn -> stop_added_buffers(opened, home) end)
      assert %Tab{kind: :file, group_id: 0} = active_tab(opened)

      fixture = MingaAgent.Test.ModelSelectionFixture

      session =
        SessionCase.start_test_session(
          provider: MingaAgent.Providers.Native,
          session_id: record,
          hooks_enabled?: false,
          provider_opts: [
            model: fixture.model_intent(),
            model_resolver_opts: fixture.resolver_opts(),
            credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
            project_root: dir,
            tools: [],
            mcp_enabled?: false
          ]
        )

      assert :ok = Session.add_system_message(session, "Remote work available after reconnect")
      event = %{EventRecord.new(record, :message_changed, %{}) | id: 42}

      tabs =
        opened
        |> tab_bar()
        |> TabBar.set_workspace_session(owner, session)
        |> TabBar.set_workspace_remote_connection_status(owner, :connected)
        |> TabBar.set_workspace_pending_catchup_events(owner, [event])

      back =
        opened
        |> WorkspaceWorkflow.install_tab_bar(tabs)
        |> keys(" av")
        |> Minga.Test.TranscriptSyncDriver.settle()

      assert active_tab(back).id == b
      assert Runtime.active_session(back.shell_runtime) == session

      assert %{pending_catchup_events: [], remote_session: %{last_seen_event_id: 42}} =
               TabBar.get_workspace(tab_bar(back), owner).payload

      messages = Minga.Test.TranscriptFixture.messages(back.workspace.agent_ui.panel.transcript)
      assert {:system, "Remote work available after reconnect", :info} in messages
    end
  end

  describe "any file opened from a conversation" do
    test "`:e` opens one of two same-name files in the ordinary editor; SPC a v returns to B, not A",
         %{tmp_dir: dir} do
      api = project_file!(dir, "apps/api/config/settings.txt", "identical")
      web = project_file!(dir, "apps/web/config/settings.txt", "identical")
      home = project_home(dir)
      {first, a, draft_a} = add_conversation(home, "Draft for A")
      {second, b, draft_b} = add_conversation(first, "Draft for B")
      b_group = active_tab(second).group_id

      assert {:ok, opened} = BufferRegistry.open_file_by_path_result(second, web)
      buffer = opened.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(opened, home) end)

      assert %Tab{kind: :file, group_id: 0} = active_tab(opened)
      assert opened.workspace.keymap_scope == :editor
      assert Buffer.file_path(buffer) == web

      assert %Window{content: {:buffer, ^buffer}} =
               SessionState.active_window_struct(opened.workspace)

      refute Enum.any?(
               TabBar.get_workspace(tab_bar(opened), b_group).files,
               &(&1.relative_path =~ "settings")
             )

      assert :ok = Buffer.insert_text(buffer, "web ")
      assert :ok = Buffer.save(buffer)
      assert File.read!(api) == "identical"
      assert File.read!(web) == "web identical"

      returned = keys(opened, " av")
      assert %Tab{id: ^b, kind: :agent} = active_tab(returned)
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Draft for B"
      assert Buffer.content(draft_a) == "Draft for A"
      assert TabBar.get(tab_bar(returned), a) == TabBar.get(tab_bar(second), a)
      assert Runtime.active_session(returned.shell_runtime) == nil
    end

    test "a path open focuses the dirty file's existing split and keeps its sibling",
         %{tmp_dir: dir} do
      web = project_file!(dir, "web/settings.txt", "web on disk")
      api = project_file!(dir, "api/settings.txt", "api on disk")
      dirty = start_supervised!({BufferProcess, file_path: web}, id: :web)
      sibling = start_supervised!({BufferProcess, file_path: api}, id: :api)
      assert :ok = Buffer.insert_text(dirty, "unsaved ")

      manual = dir |> project_home() |> manual_split(sibling, dirty)
      split_id = active_tab(manual).id
      {second, b, draft_b} = add_conversation(manual, "Keep the work")

      assert {:ok, opened, ^dirty, _status} = BufferRegistry.open_or_activate_path(second, web)

      assert %Tab{id: ^split_id, kind: :file, group_id: 0} = active_tab(opened)
      assert opened.workspace.buffers.active == dirty
      assert opened.workspace.windows.tree == manual.workspace.windows.tree
      assert %{active: 2, map: windows} = opened.workspace.windows
      assert %Window{content: {:buffer, ^sibling}} = Map.fetch!(windows, 1)
      assert %Window{content: {:buffer, ^dirty}} = Map.fetch!(windows, 2)
      assert Buffer.content(dirty) == "unsaved web on disk"
      assert Buffer.dirty?(dirty)
      assert TabBar.count(tab_bar(opened)) == TabBar.count(tab_bar(second))

      returned = keys(opened, " av")
      assert %Tab{id: ^b} = active_tab(returned)
      assert Buffer.content(draft_b) == "Keep the work"
    end

    test "a remote namesake held by the conversation is not reused for a local path open",
         %{tmp_dir: dir} do
      path = project_file!(dir, "shared.txt", "local bytes")
      {state, b, _draft} = dir |> project_home() |> add_conversation("Keep my draft")

      remote =
        start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}})

      conversation = BufferRegistry.retain_open_file(state, remote)

      assert {:ok, opened, local, _status} =
               BufferRegistry.open_or_activate_path(conversation, path)

      on_exit(fn -> stop_added_buffers(opened, conversation) end)

      assert local != remote
      assert Buffer.storage(local) == :local
      assert Buffer.content(local) == "local bytes"
      assert %Tab{kind: :file, group_id: 0} = active_tab(opened)
      assert opened.workspace.buffers.active == local
      assert %Tab{id: ^b} = opened |> keys(" av") |> active_tab()
    end

    test "confirming a file in the buffer picker from a conversation opens it in the ordinary editor",
         %{tmp_dir: dir} do
      path = project_file!(dir, "picked.txt", "picked")
      file = start_supervised!({BufferProcess, file_path: path}, id: :picked)
      {state, b, draft} = dir |> project_home() |> add_conversation("Picker draft")
      conversation = BufferRegistry.retain_open_file(state, file)

      opened =
        MingaEditor.UI.Picker.BufferSource.on_select(
          %Item{id: {:buffer, file}, label: "picked.txt"},
          conversation
        )

      assert %Tab{kind: :file, group_id: 0} = active_tab(opened)
      assert opened.workspace.buffers.active == file

      returned = keys(opened, " av")
      assert %Tab{id: ^b} = active_tab(returned)
      assert Buffer.content(draft) == "Picker draft"
    end

    test "a conversation whose session stopped keeps its receipt and never returns to another one",
         %{tmp_dir: dir} do
      path = project_file!(dir, "stopped.txt", "stopped")
      home = project_home(dir)
      {first, a, draft_a} = add_conversation(home, "Draft for A")
      {conversation, b, _draft_b} = add_conversation(first, "Draft for B")
      owner = active_tab(conversation).group_id

      session =
        SessionCase.start_test_session(
          provider: Minga.Test.SessionMockProvider,
          hooks_enabled?: false
        )

      %{connection: connection} = Session.editor_snapshot(session)
      tabs = TabBar.set_workspace_session(tab_bar(conversation), owner, session)
      ui = UIState.project_connection(conversation.workspace.agent_ui, connection)

      bound =
        conversation
        |> WorkspaceWorkflow.install_tab_bar(tabs)
        |> TraditionalWorkflow.install_agent_ui(ui)

      monitor = Process.monitor(session)
      GenServer.stop(session)
      assert_receive {:DOWN, ^monitor, :process, ^session, _reason}

      assert {:ok, opened} = BufferRegistry.open_file_by_path_result(bound, path)
      on_exit(fn -> stop_added_buffers(opened, home) end)

      assert %Tab{id: file, group_id: 0, payload: %Tab.File{conversation_return: {^b, _, _}}} =
               active_tab(opened)

      pressed = keys(opened, " av")
      assert active_tab(pressed).id == file
      assert NoticeWorkflow.message(pressed) =~ "temporarily unavailable"
      refute active_tab(pressed).id == a
      assert Buffer.content(draft_a) == "Draft for A"
    end

    test "a picker preview from a conversation stays in the conversation", %{tmp_dir: dir} do
      path = project_file!(dir, "preview.txt", "preview")
      {state, b, _draft} = dir |> project_home() |> add_conversation("Still here")

      preview = %{
        state
        | buffer_lifecycle:
            MingaEditor.State.BufferLifecycle.expect_buffer(state.buffer_lifecycle, :preview)
      }

      assert {:ok, previewed, buffer, _status} =
               BufferRegistry.open_or_activate_path(preview, path)

      on_exit(fn -> if Process.alive?(buffer), do: GenServer.stop(buffer) end)
      assert %Tab{id: ^b, kind: :agent} = active_tab(previewed)
    end
  end

  defp project_home(dir) do
    original = Project.snapshot()
    on_exit(fn -> restore_project(original) end)
    {:ok, root} = Root.directory(dir)
    _snapshot = activate_project!(root)

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    initial = TestHelpers.gui_state(effect_scheduler: scheduler, port_manager: nil)
    file_tree = FileTreeState.set_project_root(initial.workspace.file_tree, root.path)
    initial = %{initial | workspace: SessionState.set_file_tree(initial.workspace, file_tree)}

    initial
    |> WorkspaceWorkflow.install_tab_bar(TabBar.new_empty())
    |> EditorState.enter_empty_state()
  end

  defp project_file!(dir, relative, contents) do
    path = Path.join(dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    Buffer.file_identity(path)
  end

  defp add_conversation(state, text) do
    {tabs, workspace} = TabBar.add_workspace(tab_bar(state), "Agent")

    {tabs, tab} =
      TabWorkflow.insert_agent(
        tabs,
        "Agent",
        state.frontend.terminal_viewport,
        state.workspace.file_tree.project_root
      )

    tabs = TabBar.move_tab_to_workspace(tabs, tab.id, workspace.id)
    active = state |> WorkspaceWorkflow.install_tab_bar(tabs) |> TabWorkflow.switch(tab.id)
    prompt = active.workspace.agent_ui.panel.prompt_buffer
    assert is_pid(prompt)
    on_exit(fn -> if Process.alive?(prompt), do: GenServer.stop(prompt) end)
    assert :ok = Buffer.insert_text(prompt, text)
    {active, tab.id, prompt}
  end

  defp manual_split(state, sibling, dirty) do
    viewport = state.frontend.terminal_viewport
    {:ok, tree} = WindowTree.split(WindowTree.new(1), 1, :vertical, 2)

    windows = %Windows{
      tree: tree,
      map: %{
        1 => Window.new(1, sibling, viewport.rows, viewport.cols),
        2 => Window.new(2, dirty, viewport.rows, viewport.cols)
      },
      active: 1,
      next_id: 3
    }

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.activate_buffer(%Buffers{active: sibling, list: [sibling, dirty]})
      |> SessionState.set_keymap_scope(:file_tree)

    {tabs, _tab} = TabBar.add(tab_bar(state), :file, "settings.txt")
    WorkspaceWorkflow.install_tab_bar(%{state | workspace: workspace}, tabs)
  end

  defp open_project_picker(state), do: state |> keys(" pf") |> finish_project_fetch()

  defp finish_project_fetch(state) do
    {ready, _outcome} = apply_project_fetch(state)
    assert picker_state(ready).load_status == :ready
    ready
  end

  defp apply_project_fetch(state) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %FetchEffect{source: FileSource}}} = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {ready, applied} = FetchEffect.apply(state, outcome)
    assert :ok = EffectScheduler.finalize(scheduler, applied)
    {ready, applied}
  end

  defp change_target(:close, target, _dir), do: assert(:ok = GenServer.stop(target))

  defp change_target(:retarget, target, dir) do
    assert :ok = Buffer.retarget_path(target, Path.join(dir, "retargeted.txt"))
    assert Buffer.content(target) == "dirty target"
  end

  defp backing_path_fixture(:delete, _dir, path), do: {path, fn _buffer -> File.rm!(path) end}

  defp backing_path_fixture(:retarget_symlink, dir, path) do
    replacement = project_file!(dir, "replacement.txt", "replacement")
    link = Path.join(Path.dirname(path), "local-link.txt")
    File.ln_s!(path, link)

    {link,
     fn _buffer ->
       File.rm!(link)
       File.ln_s!(replacement, link)
     end}
  end

  defp backing_path_fixture(:retarget_buffer_and_symlink, dir, path) do
    {link, repoint} = backing_path_fixture(:retarget_symlink, dir, path)

    {path,
     fn buffer ->
       assert :ok = Buffer.retarget_path(buffer, link)
       assert :ok = repoint.(buffer)
       assert Buffer.file_path(buffer) == link
       assert Buffer.file_identities(buffer) == [path]
       assert File.read!(path) == "target"
       :ok
     end}
  end

  defp pause_buffer_call(buffer, request) do
    owner = self()
    ref = make_ref()

    :ok =
      :sys.install(
        buffer,
        {fn
           state, {:in, {:"$gen_call", _from, ^request}}, _process ->
             send(owner, {:before_focus_commit, ref})

             receive do
               {:resume_focus, ^ref} -> :done
             after
               2_000 -> state
             end

           state, _event, _process ->
             state
         end, nil}
      )

    ref
  end

  defp proxy_project_snapshot(owner, lookup_buffer) do
    ref = make_ref()

    pid =
      start_supervised!({Task, fn -> project_snapshot_requests(owner, lookup_buffer, ref) end})

    {pid, ref}
  end

  defp project_snapshot_requests(owner, lookup_buffer, ref) do
    receive do
      {:"$gen_call", caller, :snapshot} ->
        with {:ok, buffer} <- lookup_buffer.() do
          send(owner, {:staged_file, ref, buffer})

          receive do
            {:resume_focus, ^ref} -> :ok
          end
        end

        GenServer.reply(caller, Project.snapshot())
        project_snapshot_requests(owner, lookup_buffer, ref)
    end
  end

  defp prepare_rejected_file(:clean, _buffer), do: :ok

  defp prepare_rejected_file(:dirty, buffer),
    do: assert(:ok = Buffer.insert_text(buffer, "dirty "))

  defp assert_rejected_file(:clean, state, buffer, path, monitor) do
    assert_receive {:DOWN, ^monitor, :process, ^buffer, :normal}
    assert Buffer.pid_for_path(path) == :not_found
    refute BufferRegistry.buffer_tracked?(state, buffer)
  end

  defp assert_rejected_file(:dirty, state, buffer, path, monitor) do
    Process.demonitor(monitor, [:flush])
    on_exit(fn -> if Process.alive?(buffer), do: GenServer.stop(buffer) end)

    assert_received {:minga_event, :buffer_opened,
                     %Events.BufferEvent{
                       buffer: ^buffer,
                       path: ^path,
                       history_attribution: :caller_managed
                     }}

    assert BufferRegistry.buffer_tracked?(state, buffer)
    assert Buffer.content(buffer) == "dirty target"
  end

  defp select_project_file(state, path) do
    picker = picker_state(state)
    item = Enum.find(picker.picker.filtered, &match?(%ProjectFileCandidate{path: ^path}, &1.id))
    assert %Item{} = item
    replace_picker_state(state, select_item(picker, item))
  end

  defp click_project_file(state, path) do
    offer = picker_state(state).activation_offer

    assert {id, _index, _item} =
             Enum.find(offer.items, fn {_, _, item} ->
               match?(%ProjectFileCandidate{path: ^path}, item.id)
             end)

    GuiActionHandler.dispatch(state, %Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<id::32>>
    })
  end

  defp keys(state, sequence),
    do: sequence |> String.to_charlist() |> Enum.reduce(state, &Router.dispatch(&2, &1, 0))

  defp tab_bar(state), do: Runtime.traditional_tab_bar(state.shell_runtime)
  defp active_tab(state), do: Runtime.active_tab(state.shell_runtime)

  @spec project_picker_state(FindFileSession.t()) :: MingaEditor.State.t()
  defp project_picker_state(session) do
    picker = Picker.new([%Item{id: :project, label: "README.md"}], title: "Find file")

    picker_state =
      %PickerState{
        picker: picker,
        source: FileSource,
        restore: 0,
        context: FindFileSession.project_context(session)
      }
      |> PickerState.begin_query_session()

    TestHelpers.base_state(content: "initial")
    |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})
  end

  @spec directory_query(String.t()) :: FilesystemQuery.t()
  defp directory_query(directory),
    do: FilesystemQuery.for_directory(session(directory), directory)

  @spec session(String.t()) :: FindFileSession.t()
  defp session(directory), do: FindFileSession.new(directory, directory, nil)

  @spec ready_directory_state(FilesystemQuery.t()) :: MingaEditor.State.t()
  defp ready_directory_state(query) do
    {loading, request} = loading_directory_state(query)
    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(loading, Outcome.completed(request, result))
    ready
  end

  @spec ready_for_file(MingaEditor.State.t(), String.t(), String.t()) :: MingaEditor.State.t()
  defp ready_for_file(state, path, launch_directory) do
    query = FilesystemQuery.parse(session(launch_directory), path)
    {loading, request} = loading_directory_state(state, query)
    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(loading, Outcome.completed(request, result))
    ready
  end

  @spec loading_directory_state(FilesystemQuery.t()) ::
          {MingaEditor.State.t(), MingaEditor.Effect.Request.t()}
  defp loading_directory_state(query) do
    loading_directory_state(TestHelpers.base_state(content: "initial"), query)
  end

  @spec loading_directory_state(MingaEditor.State.t(), FilesystemQuery.t()) ::
          {MingaEditor.State.t(), MingaEditor.Effect.Request.t()}
  defp loading_directory_state(state, query) do
    context = FilesystemContext.new(query)
    {loading, revision} = PickerUI.open_loading(state, DirectorySource, context)
    picker_state = picker_state(loading)

    request =
      FetchEffect.request(
        DirectorySource,
        picker_state.callback_source,
        Context.from_editor_state(loading),
        revision
      )

    {loading, request}
  end

  @spec loading_project_state(FindFileSession.t()) ::
          {MingaEditor.State.t(), MingaEditor.Effect.Request.t()}
  defp loading_project_state(session) do
    context = FindFileSession.project_context(session)

    {loading, revision} =
      PickerUI.open_loading(TestHelpers.base_state(content: "initial"), FileSource, context)

    current = picker_state(loading)

    request =
      FetchEffect.request(
        FileSource,
        current.callback_source,
        Context.from_editor_state(loading),
        revision
      )

    {loading, request}
  end

  @spec complete_current_fetch(MingaEditor.State.t()) :: MingaEditor.State.t()
  defp complete_current_fetch(state) do
    current = picker_state(state)

    request =
      FetchEffect.request(
        current.source,
        current.callback_source,
        Context.from_editor_state(state),
        current.fetch_revision
      )

    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(state, Outcome.completed(request, result))
    ready
  end

  @spec picker_state(MingaEditor.State.t()) :: PickerState.t()
  defp picker_state(%{shell_runtime: %{state: %{modal: {:picker, payload}}}}),
    do: payload.picker_ui

  @spec select_item(PickerState.t(), Item.t()) :: PickerState.t()
  defp select_item(picker_state, item) do
    index = Enum.find_index(picker_state.picker.filtered, &(&1.id == item.id))
    picker = Picker.select_index(picker_state.picker, index)
    PickerState.update_picker(picker_state, picker)
  end

  @spec replace_picker_state(MingaEditor.State.t(), PickerState.t()) :: MingaEditor.State.t()
  defp replace_picker_state(state, picker_state) do
    PickerUI.update_picker(state, fn _current -> picker_state end)
  end

  @spec stop_added_buffers(MingaEditor.State.t(), MingaEditor.State.t()) :: :ok
  defp stop_added_buffers(after_state, before_state) do
    existing = MapSet.new(before_state.workspace.buffers.list)

    after_state.workspace.buffers.list
    |> Enum.reject(&MapSet.member?(existing, &1))
    |> Enum.each(&GenServer.stop/1)
  end

  @spec contains_path?([Item.t()], String.t()) :: boolean()
  defp contains_path?(items, expected_path) do
    Enum.any?(items, fn
      %Item{id: %FilesystemCandidate{path: path}} -> path == expected_path
      %Item{} -> false
    end)
  end

  @spec assert_filesystem_symlink_dedup(String.t(), :target_first | :alias_first) :: :ok
  defp assert_filesystem_symlink_dedup(tmp_dir, order) do
    original_workspace = Project.snapshot()
    known_projects = Project.known_projects()
    Project.close()
    _ = :sys.get_state(Project)
    on_exit(fn -> restore_project(original_workspace) end)

    target = Path.join(tmp_dir, "canonical.txt")
    alias_path = Path.join(tmp_dir, "canonical-link.txt")
    File.write!(target, "canonical")
    File.ln_s!(target, alias_path)
    initial = TestHelpers.base_state(content: "initial")
    {first_path, second_path} = symlink_open_order(order, target, alias_path)

    first = initial |> ready_for_file(first_path, tmp_dir) |> PickerUI.handle_key(13, 0)
    first_pid = first.workspace.buffers.active
    first_count = length(first.workspace.buffers.list)
    second = first |> ready_for_file(second_path, tmp_dir) |> PickerUI.handle_key(13, 0)
    on_exit(fn -> stop_added_buffers(second, initial) end)

    assert second.workspace.buffers.active == first_pid
    assert length(second.workspace.buffers.list) == first_count
    assert Minga.Buffer.content(first_pid) == "canonical"
    assert Minga.Buffer.file_path(first_pid) == target
    assert Project.snapshot() == nil
    assert Project.known_projects() == known_projects
    assert second.workspace.file_tree == initial.workspace.file_tree
    :ok
  end

  @spec symlink_open_order(:target_first | :alias_first, String.t(), String.t()) ::
          {String.t(), String.t()}
  defp symlink_open_order(:target_first, target, alias_path), do: {target, alias_path}
  defp symlink_open_order(:alias_first, target, alias_path), do: {alias_path, target}

  @spec activate_project!(Root.t()) :: WorkspaceSnapshot.t()
  defp activate_project!(%Root{path: path} = root) do
    Minga.Events.subscribe(:project_rebuilt)
    assert {:ok, snapshot} = Project.activate(root)

    if snapshot.rebuilding? do
      assert_receive {:minga_event, :project_rebuilt,
                      %Minga.Events.ProjectRebuiltEvent{root: ^path}},
                     5_000
    end

    _ = :sys.get_state(Project)
    Project.snapshot()
  end

  @spec restore_project(WorkspaceSnapshot.t() | nil) :: :ok
  defp restore_project(nil) do
    Project.close()
    _ = :sys.get_state(Project)
    :ok
  end

  defp restore_project(%WorkspaceSnapshot{root: root}) do
    Project.close()
    _ = :sys.get_state(Project)
    _ = Project.activate(root)
    :ok
  end
end
