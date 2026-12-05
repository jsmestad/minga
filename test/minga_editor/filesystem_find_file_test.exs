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
  alias Minga.Test.ScopedInputHelpers
  alias Minga.Test.SessionCase
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.EventLog.EventRecord
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.Session.Continuation
  alias MingaAgent.SessionStore
  alias MingaAgent.ToolCall
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.{Range, Reference}
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Agent.TranscriptSourceTarget
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Commands.Agent, as: AgentCommands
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
  alias MingaEditor.RenderModel.UI.{AgentChatBuilder, AgentChatResident}
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.TranscriptUpdate
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Remote
  alias MingaEditor.State.Windows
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
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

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
    assert filesystem.restore == picker_state(state).restore

    restored = PickerUI.replace_query(switched, filesystem.query_generation, 2, "readme")
    {:picker, %{picker_ui: project_picker}} = restored.shell_runtime.state.modal

    assert project_picker.source == FileSource
    assert project_picker.picker.query == "readme"
    assert project_picker.context.find_file_session == session
    assert project_picker.restore == picker_state(state).restore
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
      assert %Window{id: source, content: {:empty, :semantic}} = active_window(home)

      {first, b, draft_b} = add_conversation(home, "Draft for B")
      {newest, a, draft_a} = add_conversation(first, "Draft for A")
      second = AgentCommands.open_session(newest, b)
      :ok = Events.subscribe(:buffer_opened, second.extension_surfaces.events_registry)

      selected =
        second |> open_project_picker() |> click_project_file("apps/web/config/settings.txt")

      buffer = selected.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(selected, home) end)

      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(selected)
      assert Buffer.file_path(buffer) == web

      assert_received {:minga_event, :buffer_opened,
                       %Events.BufferEvent{buffer: ^buffer, path: ^web}}

      refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^web}}

      assert :ok = Buffer.insert_text(buffer, "web ")
      assert :ok = Buffer.save(buffer)
      assert File.read!(api) == "identical"
      assert File.read!(web) == "web identical"

      returned = keys(selected, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Draft for B"
      assert Buffer.content(draft_a) == "Draft for A"
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)

      assert %Window{id: ^source, content: {:buffer, ^buffer}} =
               returned |> keys("\e\eq") |> active_window()
    end

    test "Enter focuses the existing dirty source pane without replacing its sibling",
         %{tmp_dir: dir} do
      web = project_file!(dir, "web/settings.txt", "web on disk")
      api = project_file!(dir, "api/settings.txt", "api on disk")
      dirty = start_supervised!({BufferProcess, file_path: web}, id: :web)
      sibling = start_supervised!({BufferProcess, file_path: api}, id: :api)
      assert :ok = Buffer.insert_text(dirty, "unsaved ")

      assert :ok = Buffer.move_to(dirty, {0, 2})
      manual = dir |> project_home() |> manual_split(sibling, dirty)
      {second, b, draft_b} = add_conversation(manual, "Keep the work")

      selected =
        second
        |> open_project_picker()
        |> select_project_file("web/settings.txt")
        |> keys("\r")

      assert %Window{id: 2, content: {:buffer, ^dirty}} = active_window(selected)
      assert Buffer.content(dirty) == "unsaved web on disk"
      assert Buffer.dirty?(dirty)
      assert File.read!(web) == "web on disk"
      assert Buffer.cursor(dirty) == {0, 2}
      assert %Window{content: {:buffer, ^sibling}} = selected.workspace.windows.map[1]
      assert Windows.find_conversation(selected.workspace.windows, b)
      assert Buffer.content(sibling) == "api on disk"

      returned = keys(selected, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Keep the work"
    end

    test "an already-open file row cannot leave the conversation after becoming a directory",
         %{tmp_dir: dir} do
      path = project_file!(dir, "replace.txt", "kept in memory")
      buffer = start_supervised!({BufferProcess, file_path: path})
      assert :ok = Buffer.insert_text(buffer, "dirty ")
      state = dir |> project_home() |> BufferRegistry.retain_open_file(buffer)
      {conversation, b, draft} = add_conversation(state, "Hold this draft")
      ready = conversation |> open_project_picker() |> select_project_file("replace.txt")
      history = Project.recent_files()
      File.rm!(path)
      File.mkdir!(path)

      refused = keys(ready, "\r")
      assert Conversations.focused_id(refused) == b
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

        refused =
          confirm_during_final_project_check(ready, target, target_path, fn ->
            change_target(unquote(change), target, dir)
          end)

        assert Conversations.focused_id(refused) == b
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

      assert Conversations.focused_id(refused) == b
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

        refused =
          confirm_during_final_project_check(ready, target, path, fn ->
            assert :ok = change_on_disk.(target)
          end)

        assert Conversations.focused_id(refused) == b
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

        assert Conversations.focused_id(refused) == b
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
      assert Conversations.focused_id(preview) == b
      assert preview.workspace.windows == conversation.workspace.windows
      assert preview.workspace.buffers == conversation.workspace.buffers
      canceled = keys(preview, "\e")
      assert canceled.shell_runtime.state.modal == :none
      assert Conversations.focused_id(canceled) == b

      binary = ready |> select_project_file("binary.dat") |> keys("\r")
      assert NoticeWorkflow.message(binary) == "Could not open binary.dat"
      assert Conversations.focused_id(binary) == b
      assert binary.workspace.buffers == conversation.workspace.buffers

      File.rm!(path)
      missing = ready |> select_project_file("will-vanish.txt") |> keys("\r")
      assert NoticeWorkflow.message(missing) == "Could not open will-vanish.txt"
      assert Conversations.focused_id(missing) == b
      assert missing.workspace.buffers == conversation.workspace.buffers

      other = Path.join(dir, "other-project")
      File.mkdir!(other)
      {:ok, other_root} = Root.directory(other)
      _snapshot = activate_project!(other_root)
      stale = ready |> select_project_file("will-vanish.txt") |> keys("\r")
      assert NoticeWorkflow.message(stale) =~ "Project changed"
      assert Conversations.focused_id(stale) == b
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
      assert Conversations.focused_id(canceled) == b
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

      assert Conversations.focused_id(wrong_root) == b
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

      conversation = BufferRegistry.retain_open_file(state, remote)

      opened =
        conversation |> open_project_picker() |> select_project_file("shared.txt") |> keys("\r")

      local = opened.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(opened, conversation) end)
      assert local != remote
      assert Buffer.storage(local) == :local
      assert Buffer.file_path(local) == path
      assert Buffer.content(local) == "local bytes"
      assert %Window{content: {:buffer, ^local}} = active_window(opened)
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
      assert Conversations.focused_id(returned) == b
      reopened = returned |> keys("\e\e") |> open_project_picker() |> keys("\r")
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

      assert :ok = Buffer.insert_text(remote, "saved ")
      assert :ok = Buffer.save(remote)
      assert_receive {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: ^remote}} = saved
      {state, _effects} = FileEventHandler.handle(state, saved)

      assert %Window{content: {:buffer, ^remote}} = active_window(state)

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

    test "a removed named conversation is unavailable without opening A",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      {first, a, draft_a} = add_conversation(home, "Leave A alone")
      {second, b, _draft_b} = add_conversation(first, "This destination will change")
      opened = second |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(opened, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(opened)
      refused = opened |> Conversations.close(b) |> AgentCommands.open_session(b)
      refused = finish_conversation_restore(refused)

      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(refused)
      assert NoticeWorkflow.message(refused) == "That conversation is unavailable"
      refute Windows.find_conversation(refused.workspace.windows, a)
      assert Buffer.content(draft_a) == "Leave A alone"
    end

    test "a managed restart while source has focus retains the exact return and draft",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      {first, a, draft_a} = add_conversation(home, "Draft for A")
      store = Path.join(dir, "records")
      id = "restart-return"

      session =
        start_conversation_session(session_id: id, persist?: true, session_store_dir: store)

      {conversation, ^id, draft} = add_conversation(first, "Draft through restart", session)
      file = conversation |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(file, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(file)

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

      manager = start_conversation_manager()
      assert :ok = GenServer.stop(session)

      assert {:ok, ^id, restarted} =
               SessionManager.start_session(manager,
                 session_id: id,
                 provider: Minga.Test.SessionMockProvider,
                 persist?: true,
                 session_store_dir: store,
                 hooks_enabled?: false
               )

      assert :ok = Session.load_session(restarted, id)
      file = put_in(file.agent_connection.session_manager, manager)

      event = %SessionManager.SessionRestartedEvent{
        session_id: id,
        old_pid: session,
        new_pid: restarted,
        reason: :killed
      }

      assert {:noreply, replaced} =
               MingaEditor.handle_info({:minga_event, :agent_session_restarted, event}, file)

      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(replaced)
      returned = keys(replaced, " av")
      assert Conversations.focused_id(returned) == id
      assert Conversations.session(returned) == restarted
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft
      assert Buffer.content(draft) == "Draft through restart"
      assert Session.messages(restarted) == []
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)
      assert Buffer.content(draft_a) == "Draft for A"
    end

    test "a saved-draft hydration while the file is in front keeps the exact return",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      store = Path.join(dir, "records")
      session = start_conversation_session(persist?: true, session_store_dir: store)
      id = Session.session_id(session)
      {conversation, ^id, empty_prompt} = add_conversation(home, "", session)
      messages = Session.messages(session)

      draft = %DraftSnapshot{
        text: "Hydrated draft",
        cursor: {0, 4},
        paste_blocks: [],
        attachments: []
      }

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, store)
      %{connection: connection} = Session.editor_snapshot(session)
      monitor = Process.monitor(empty_prompt)

      focused =
        TraditionalWorkflow.install_agent_ui(
          conversation,
          UIState.project_connection(conversation.workspace.agent_ui, connection)
        )

      file = focused |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(file, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(file)

      assert_receive {:composer_draft_result, ^session, ^id, {^id, _ref}, {:ok, 1, ^draft}} =
                       result

      assert {:noreply, hydrated} = MingaEditor.handle_info(result, file)
      assert_receive {:DOWN, ^monitor, :process, ^empty_prompt, :normal}
      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(hydrated)

      back = keys(hydrated, " av")
      assert Conversations.focused_id(back) == id
      assert Conversations.session(back) == session
      prompt = back.workspace.agent_ui.panel.prompt_buffer
      on_exit(fn -> if Process.alive?(prompt), do: GenServer.stop(prompt) end)
      assert Buffer.content(prompt) == "Hydrated draft"
      assert Buffer.cursor(prompt) == {0, 4}
      assert Session.messages(session) == messages
    end

    test "return reveals the same remote record after reconnect and drains its queued replay",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      record = "remote-return"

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

      {conversation, ^record, draft} = add_conversation(home, "Remote draft", session)
      opened = conversation |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(opened, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(opened)

      remote = RemoteSession.new("home", record, :disconnected, 41)

      disconnected =
        Conversations.update(opened, record, &Conversation.set_remote_session(&1, remote))

      assert :ok = Session.add_system_message(session, "Remote work available after reconnect")
      event = %{EventRecord.new(record, :message_changed, %{}) | id: 42}

      receipt = %{
        messages: Session.messages(session),
        snapshot: Session.editor_snapshot(session),
        events: [event],
        latest_event_id: 42
      }

      attached =
        record
        |> Conversation.new(UIState.new())
        |> Conversation.attach(session)
        |> Conversation.set_remote_session(RemoteSession.new("home", record, :connected, 41))

      attachment = {attached, receipt}
      registered = ConversationRestore.register(disconnected, attachment)
      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(registered)

      assert {:ok, %{pending_catchup_events: [^event], remote_session: %{last_seen_event_id: 41}}} =
               Conversations.fetch(registered, record)

      connected = %{
        registered
        | remote: Remote.put_server_status(registered.remote, "home", :connected)
      }

      back = keys(connected, " av")
      assert Conversations.focused_id(back) == record

      # Complete the actual refresh request at the transport boundary. The remote broker
      # is not part of this fixture; the attached Session provides the replay payload.
      key = {record, "home"}
      scheduler = back.effect_scheduler

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{
                        request:
                          %{effect: %ConversationRestore{key: ^key, last_seen: 41}} = request
                      } = transport_result},
                     1_000

      assert {:ok, driver} = Attachment.start(self(), record, session)
      assert :ok = Attachment.bind(driver, session, nil)

      assert {:ok, remote} =
               Remote.stage_attach(
                 back.remote,
                 {request.resource, request.id},
                 {"home", record, session, driver}
               )

      result =
        Outcome.completed(request, {Conversation.set_remote_driver(attached, driver), receipt})

      assert :ok = EffectScheduler.claim(scheduler, transport_result)
      {back, _outcome} = ConversationRestore.apply(%{back | remote: remote}, result)
      assert :ok = EffectScheduler.finalize(scheduler, transport_result)
      back = Minga.Test.TranscriptSyncDriver.settle(back)

      assert Conversations.focused_id(back) == record
      assert Conversations.session(back) == session
      assert back.workspace.agent_ui.panel.prompt_buffer == draft
      assert Buffer.content(draft) == "Remote draft"

      assert {:ok, %{pending_catchup_events: [], remote_session: remote}} =
               Conversations.fetch(back, record)

      assert %RemoteSession{server_name: "home", session_id: ^record, last_seen_event_id: 42} =
               remote

      messages = Minga.Test.TranscriptFixture.messages(back.workspace.agent_ui.panel.transcript)
      assert {:system, "Remote work available after reconnect", :info} in messages
    end
  end

  describe "any file opened from a conversation" do
    test "absolute opens and picker confirmations reach the exact file; SPC a v returns to B",
         %{tmp_dir: dir} do
      api = project_file!(dir, "apps/api/config/settings.txt", "identical")
      web = project_file!(dir, "apps/web/config/settings.txt", "identical")
      home = project_home(dir)
      {first, a, draft_a} = add_conversation(home, "Draft for A")
      {second, b, draft_b} = add_conversation(first, "Draft for B")

      assert {:ok, opened} = BufferRegistry.open_file_by_path_result(second, web)
      buffer = opened.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(opened, home) end)

      assert Buffer.file_path(buffer) == web

      assert %Window{content: {:buffer, ^buffer}} =
               SessionState.active_window_struct(opened.workspace)

      assert :ok = Buffer.insert_text(buffer, "web ")
      assert :ok = Buffer.save(buffer)
      assert File.read!(api) == "identical"
      assert File.read!(web) == "web identical"

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Draft for B"
      assert Buffer.content(draft_a) == "Draft for A"
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)

      picked = returned |> keys("\e\e") |> ready_for_file(api, dir) |> keys("\r")
      assert %Window{content: {:buffer, other}} = active_window(picked)
      on_exit(fn -> stop_added_buffers(picked, opened) end)
      assert Buffer.file_path(other) == api
      assert Buffer.content(other) == "identical"
      assert picked |> keys(" av") |> Conversations.focused_id() == b
    end

    test "a path open focuses the dirty file's existing split and keeps its sibling",
         %{tmp_dir: dir} do
      web = project_file!(dir, "web/settings.txt", "web on disk")
      api = project_file!(dir, "api/settings.txt", "api on disk")
      dirty = start_supervised!({BufferProcess, file_path: web}, id: :web)
      sibling = start_supervised!({BufferProcess, file_path: api}, id: :api)
      assert :ok = Buffer.insert_text(dirty, "unsaved ")

      manual = dir |> project_home() |> manual_split(sibling, dirty)
      {second, b, draft_b} = add_conversation(manual, "Keep the work")

      assert {:ok, opened, ^dirty, _status} = BufferRegistry.open_or_activate_path(second, web)

      assert %Window{id: 2, content: {:buffer, ^dirty}} = active_window(opened)
      assert %Window{content: {:buffer, ^sibling}} = opened.workspace.windows.map[1]
      assert Windows.find_conversation(opened.workspace.windows, b)
      assert Buffer.content(dirty) == "unsaved web on disk"
      assert Buffer.dirty?(dirty)
      assert File.read!(web) == "web on disk"

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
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
      assert %Window{content: {:buffer, ^local}} = active_window(opened)
      assert opened |> keys(" av") |> Conversations.focused_id() == b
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

      assert %Window{content: {:buffer, ^file}} = active_window(opened)

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert Buffer.content(draft) == "Picker draft"
    end

    test "a conversation whose session stopped keeps its receipt and never returns to another one",
         %{tmp_dir: dir} do
      path = project_file!(dir, "stopped.txt", "stopped")
      home = project_home(dir)
      {first, a, draft_a} = add_conversation(home, "Draft for A")
      session = start_conversation_session()
      {conversation, b, draft_b} = add_conversation(first, "Draft for B", session)

      assert {:ok, opened} = BufferRegistry.open_file_by_path_result(conversation, path)
      on_exit(fn -> stop_added_buffers(opened, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(opened)

      assert :ok = GenServer.stop(session)
      event = %SessionManager.SessionStoppedEvent{session_id: b, pid: session, reason: :normal}

      assert {:noreply, stopped} =
               MingaEditor.handle_info({:minga_event, :agent_session_stopped, event}, opened)

      refused = stopped |> keys(" av") |> finish_conversation_restore()
      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(refused)
      assert NoticeWorkflow.message(refused) == "That conversation is unavailable"
      refute Windows.find_conversation(refused.workspace.windows, a)
      assert Buffer.content(draft_b) == "Draft for B"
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
      assert Conversations.focused_id(previewed) == b
    end
  end

  describe "verified step sources" do
    test "plain and styled verified rows offer their exact occurrences alongside retained output",
         %{tmp_dir: dir} do
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")
      api = start_supervised!({BufferProcess, file_path: api_path}, id: :api)
      web = start_supervised!({BufferProcess, file_path: web_path}, id: :web)
      assert :ok = Buffer.insert_text(api, "unsaved ")
      assert :ok = Buffer.insert_text(web, "changed ")
      assert :ok = Buffer.move_to(web, {0, 4})
      manual = dir |> project_home() |> manual_split(api, web)
      {first, a, draft_a} = add_conversation(manual, "Draft A")
      {conversation, b, draft_b} = add_conversation(first, "Draft B")
      newer = start_conversation_session()
      c = Session.session_id(newer)

      conversation =
        Conversations.open(
          conversation,
          Conversation.new(c, UIState.new()) |> Conversation.attach(newer)
        )

      {:ok, token} = Reference.token(b, String.duplicate("a", 32))

      {:ok, reference} =
        Reference.new(
          token: token,
          media_type: "text/plain",
          bytes: 3,
          sha256: Reference.digest("old")
        )

      {:ok, range} = Range.new(:full, :bytes, 0, 3, 3)
      {:ok, output} = Output.new("", :complete, range, reference: reference)

      old = source_call("request-a", api_path, output)
      latest = source_call("request-b", web_path, output)

      legacy =
        ToolCall.new("reused", "edit_file", %{"path" => api_path}) |> ToolCall.complete("Edited")

      messages = [
        {:tool_call, old},
        {:tool_call, latest},
        {:tool_call, legacy},
        {:assistant, "[settings](file:#{api_path})"}
      ]

      styles = [nil, {:styled_lines, [[{"cached output", 0xBBC2CF, 0, 0}]]}, nil, nil]
      state = install_source_projection(conversation, messages, styled_messages: styles)

      {root, projection} = admit_source_projection(state)

      assert {[
                {1,
                 {:tool_call,
                  %{
                    source_link: {old_offer, "settings.txt"},
                    retained_output_offer: old_output,
                    step: "Edited"
                  }}},
                {2,
                 {:styled_tool_call,
                  %{
                    source_link: {latest_offer, "settings.txt"},
                    step: "Edited",
                    retained_output_offer: latest_output
                  }, _}},
                {3, {:tool_call, %{source_link: nil}}},
                {4, {:assistant, _}}
                | _
              ], _} = AgentChatResident.resident_messages(root)

      assert byte_size(old_output) == 16
      assert byte_size(latest_output) == 16
      refute old_offer == latest_offer
      refute latest_offer == latest_output

      old_target = TranscriptSourceTarget.new(old_offer, 1)
      selected = TranscriptSourceTarget.new(latest_offer, 2)
      assert {:ok, ^api_path, _, ^b} = TranscriptSourceTarget.resolve(state, old_target)
      assert {:ok, ^web_path, _, ^b} = TranscriptSourceTarget.resolve(state, selected)

      assert {:error, :stale_source} =
               TranscriptSourceTarget.resolve(state, %{selected | offer: old_offer})

      hidden = TranscriptProjection.set_display_start(projection, 1)

      hidden_state =
        TraditionalWorkflow.install_agent_panel(
          state,
          Panel.install_transcript(state.workspace.agent_ui.panel, hidden, :keep)
        )

      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(hidden_state, old_target)

      opened = TranscriptSourceTarget.open(state, selected)
      assert %Window{id: 2, content: {:buffer, ^web}} = active_window(opened)
      assert %Window{content: {:buffer, ^api}} = opened.workspace.windows.map[1]
      assert Buffer.cursor(web) == {0, 4}
      assert Buffer.content(api) == "unsaved API"
      assert Buffer.content(web) == "changed WEB"
      assert File.read!(api_path) == "API"
      assert File.read!(web_path) == "WEB"
      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)
      assert Buffer.content(draft_b) == "Draft B"
    end

    test "gf offers resident occurrences, rejects an evicted choice and returns to B's draft",
         %{tmp_dir: dir} do
      options_server = start_supervised!({Options, name: nil})
      Process.put(:minga_config_options, options_server)
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")
      web = start_supervised!({BufferProcess, file_path: web_path})
      assert :ok = Buffer.insert_text(web, "dirty ")
      assert :ok = Buffer.move_to(web, {0, 6})
      manual = dir |> project_home() |> manual_split(web, web)
      assert :ok = Buffer.move_to(web, {0, 2})
      manual = MingaEditor.WindowFocus.focus(manual, 2)
      {first, _a, _draft_a} = add_conversation(manual, "Draft A")
      {conversation, b, draft_b} = add_conversation(first, "Draft B")
      newer = start_conversation_session()
      c = Session.session_id(newer)

      conversation =
        Conversations.open(
          conversation,
          Conversation.new(c, UIState.new()) |> Conversation.attach(newer)
        )

      state =
        install_source_projection(
          conversation,
          [
            {:assistant, "[settings](file:#{web_path})"},
            {:tool_call, source_call("request-a", api_path)},
            {:tool_call, source_call("request-b", web_path)}
          ],
          styled_messages: [nil, nil, {:styled_lines, [[{"output", 0xBBC2CF, 0, 0}]]}]
        )

      {root, _projection} = admit_source_projection(state)
      {messages, false} = AgentChatResident.resident_messages(root)

      picked = keys(state, "gf")
      picker = picker_state(picked)

      assert [
               %Item{id: %TranscriptSourceTarget{message_id: 2} = old, label: "api/settings.txt"},
               %Item{
                 id: %TranscriptSourceTarget{message_id: 3} = latest,
                 label: "web/settings.txt",
                 description: "Edited · step 3"
               }
             ] = picker.picker.items

      assert {:ok, ^api_path, _, ^b} = TranscriptSourceTarget.resolve(state, old)
      assert {:ok, ^web_path, _, ^b} = TranscriptSourceTarget.resolve(state, latest)

      retained_bytes =
        messages
        |> Enum.drop_while(fn {id, _body} -> id != 3 end)
        |> Enum.reduce(0, fn msg, acc ->
          acc + Minga.Frontend.Adapter.GUI.AgentChatMessageCodec.resident_entry_size(msg)
        end)

      assert :ok = Minga.Config.set(:agent_transcript_resident_max_bytes, retained_bytes)
      rejected = keys(picked, "\r")
      assert Conversations.focused_id(rejected) == b
      assert NoticeWorkflow.message(rejected) =~ "source step changed"
      assert :not_found = Buffer.pid_for_file(api_path)

      # Reopening now lists only the source whose inline link survived the resident cap.
      fresh = keys(rejected, "gf")
      assert [%Item{id: ^latest}] = picker_state(fresh).picker.items

      opened = keys(fresh, "\r")
      assert %Window{id: 2, content: {:buffer, ^web}} = active_window(opened)
      assert Buffer.cursor(web) == {0, 6}
      assert %Window{content: {:buffer, ^web}, cursor: {0, 2}} = opened.workspace.windows.map[1]
      assert Buffer.content(web) == "dirty WEB"
      assert File.read!(web_path) == "WEB"

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Draft B"
    end

    test "gf cannot activate a captured choice after picker, transcript, connection or project replacement",
         %{tmp_dir: dir} do
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")
      {conversation, b, draft} = dir |> project_home() |> add_conversation("Stay in B")

      state =
        install_source_projection(conversation, [{:tool_call, source_call("request-a", api_path)}])

      picked = keys(state, "gf")
      offer = picker_state(picked).activation_offer
      assert [{id, _, _}] = offer.items
      replacement = picked |> PickerUI.close() |> keys("gf")

      picked =
        GuiActionHandler.dispatch(replacement, %Target{
          surface: :picker,
          intent: :activate_item,
          generation: offer.generation,
          item_id: <<id::32>>
        })

      assert picker_state(picked).activation_offer.generation != offer.generation
      assert Conversations.focused_id(picked) == b
      assert :not_found = Buffer.pid_for_file(api_path)

      replaced =
        install_source_projection(picked, [{:tool_call, source_call("request-b", web_path)}])

      rejected = keys(replaced, "\r")
      assert Conversations.focused_id(rejected) == b
      assert :not_found = Buffer.pid_for_file(api_path)
      assert :not_found = Buffer.pid_for_file(web_path)

      picked = keys(rejected, "gf")
      connection = picked.workspace.agent_ui.connection
      changed = %{connection | target: %{connection.target | epoch: make_ref()}}

      epoch_state =
        TraditionalWorkflow.install_agent_ui(
          picked,
          UIState.project_connection(picked.workspace.agent_ui, changed)
        )

      epoch_rejected = keys(epoch_state, "\r")
      assert Conversations.focused_id(epoch_rejected) == b
      assert :not_found = Buffer.pid_for_file(web_path)

      picked = keys(rejected, "gf")
      {:ok, directory} = Root.directory(dir)
      assert {:ok, _} = Project.activate(directory)
      rejected = keys(picked, "\r")
      assert Conversations.focused_id(rejected) == b
      assert Buffer.content(draft) == "Stay in B"
      assert :not_found = Buffer.pid_for_file(web_path)
    end

    test "source offers expire across receipt replacement, connection epoch, project activation and remote collision",
         %{tmp_dir: dir} do
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")

      outside_path =
        project_file!(Path.dirname(dir), "#{Path.basename(dir)}-outside.txt", "outside")

      on_exit(fn -> File.rm(outside_path) end)
      {state, b, draft} = dir |> project_home() |> add_conversation("Stay in B")
      old = source_call("request-a", api_path)
      latest = source_call("request-b", web_path)
      outside = source_call("request-c", outside_path)
      state = install_source_projection(state, [{:tool_call, old}, {:tool_call, outside}])
      {root, projection} = admit_source_projection(state)

      assert {[
                {1, {:tool_call, %{source_link: {offer, "settings.txt"}}}},
                {2, {:tool_call, %{source_link: nil}}}
                | _
              ], _} = AgentChatResident.resident_messages(root)

      target = TranscriptSourceTarget.new(offer, 1)
      scope = TranscriptSourceTarget.scope(state)

      {reused_offer, "settings.txt"} =
        TranscriptSourceTarget.offer(scope, 1, source_call("request-new", api_path))

      refute reused_offer == offer

      assert {:error, :stale_source} =
               TranscriptSourceTarget.resolve(state, TranscriptSourceTarget.new(reused_offer, 1))

      refreshed = install_source_projection(state, [{:tool_call, latest}])
      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(refreshed, target)
      rejected = TranscriptSourceTarget.open(refreshed, target)
      assert Conversations.focused_id(rejected) == b
      assert Buffer.content(draft) == "Stay in B"

      connection = state.workspace.agent_ui.connection
      changed = %{connection | target: %{connection.target | epoch: make_ref()}}

      epoch_state =
        TraditionalWorkflow.install_agent_ui(
          state,
          UIState.project_connection(state.workspace.agent_ui, changed)
        )

      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(epoch_state, target)

      remote =
        Conversations.update(
          state,
          b,
          &Conversation.set_remote_session(&1, RemoteSession.new("remote", b))
        )

      assert TranscriptSourceTarget.scope(remote) == nil
      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(remote, target)
      {remote_root, _} = admit_source_projection(remote)

      assert {[{1, {:tool_call, %{source_link: nil}}} | _], _} =
               AgentChatResident.resident_messages(remote_root)

      {:ok, directory} = Root.directory(dir)
      assert {:ok, _} = Project.activate(directory)
      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(state, target)

      intent = Intent.from_editor_state(state)

      update =
        {:unchanged, projection.generation, 0,
         TranscriptProjection.presentation_epoch(projection)}

      assert {:ok, changed_root} = AgentChatBuilder.admit(root, update, intent)

      assert {[{1, {:tool_call, %{source_link: {fresh_offer, "settings.txt"}}}} | _], _} =
               AgentChatResident.resident_messages(changed_root)

      refute fresh_offer == offer
      fresh = TranscriptSourceTarget.new(fresh_offer, 1)
      assert {:ok, ^api_path, _, ^b} = TranscriptSourceTarget.resolve(state, fresh)

      File.rm!(api_path)
      missing = TranscriptSourceTarget.open(state, fresh)
      assert Conversations.focused_id(missing) == b
      assert NoticeWorkflow.message(missing) =~ "no longer available"
      File.ln_s!(web_path, api_path)
      rejected = TranscriptSourceTarget.open(state, fresh)
      assert Conversations.focused_id(rejected) == b
      assert Buffer.content(draft) == "Stay in B"
      assert :not_found = Buffer.pid_for_file(web_path)
      assert File.read!(web_path) == "WEB"
    end

    test "two panes of the same dirty local file retain their distinct cursors and return to B",
         %{tmp_dir: dir} do
      path = project_file!(dir, "shared.txt", "the disk text")
      file = start_supervised!({BufferProcess, file_path: path})
      assert :ok = Buffer.insert_text(file, "dirty ")
      assert :ok = Buffer.move_to(file, {0, 6})
      manual = dir |> project_home() |> manual_split(file, file)
      assert :ok = Buffer.move_to(file, {0, 2})
      manual = MingaEditor.WindowFocus.focus(manual, 2)
      {first, a, draft_a} = add_conversation(manual, "Draft A")
      {conversation, b, draft_b} = add_conversation(first, "Draft B")

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(conversation, path, project_scope(), b)

      assert %Window{id: 2, content: {:buffer, ^file}} = active_window(opened)
      assert Buffer.cursor(file) == {0, 6}
      assert %Window{content: {:buffer, ^file}, cursor: {0, 2}} = opened.workspace.windows.map[1]
      assert Buffer.dirty?(file)
      assert Buffer.content(file) == "dirty the disk text"
      assert File.read!(path) == "the disk text"
      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)
      assert Buffer.content(draft_a) == "Draft A"
      assert Buffer.content(draft_b) == "Draft B"
    end

    test "a painted B source link activates while an ordinary sibling owns the keyboard",
         %{tmp_dir: dir} do
      first_path = project_file!(dir, "first.txt", "first")
      source_path = project_file!(dir, "source.txt", "source")
      first = start_supervised!({BufferProcess, file_path: first_path}, id: :first)
      source = start_supervised!({BufferProcess, file_path: source_path}, id: :source)
      assert :ok = Buffer.insert_text(first, "unsaved ")
      assert :ok = Buffer.move_to(source, {0, 3})
      manual = dir |> project_home() |> manual_split(first, source)
      {conversation, b, draft} = add_conversation(manual, "Draft B")
      tool = source_call("request", source_path)
      offered = install_source_projection(conversation, [{:tool_call, tool}])
      editing = MingaEditor.WindowFocus.focus(offered, 1)
      assert is_nil(Conversations.focused_id(editing))

      {offer, "source.txt"} =
        TranscriptSourceTarget.offer(TranscriptSourceTarget.scope(editing), 1, tool)

      opened =
        GuiActionHandler.dispatch(
          editing,
          {:agent_open_transcript_source, TranscriptSourceTarget.new(offer, 1)}
        )

      assert %Window{id: 2, content: {:buffer, ^source}} = active_window(opened)
      assert Buffer.cursor(source) == {0, 3}
      assert %Window{content: {:buffer, ^first}} = opened.workspace.windows.map[1]
      assert Buffer.content(first) == "unsaved first"
      assert File.read!(first_path) == "first"

      # The editor owns the live cursor while this exact pane is focused; the
      # saved pane checkpoint still describes the previous focus transition.
      assert :ok = Buffer.move_to(source, {0, 5})
      assert opened.workspace.windows.map[2].cursor == {0, 3}

      opened =
        GuiActionHandler.dispatch(
          opened,
          {:agent_open_transcript_source, TranscriptSourceTarget.new(offer, 1)}
        )

      assert %Window{id: 2, content: {:buffer, ^source}} = active_window(opened)
      assert Buffer.cursor(source) == {0, 5}
      assert opened |> keys(" av") |> Conversations.focused_id() == b
      assert Buffer.content(draft) == "Draft B"
    end

    test "a visible source link replaces its already-focused clean launcher without displacing another pane",
         %{tmp_dir: dir} do
      launcher_path = project_file!(dir, "launcher.txt", "launcher")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      target_path = project_file!(dir, "target.txt", "target")
      launcher = start_supervised!({BufferProcess, file_path: launcher_path}, id: :launcher)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      assert :ok = Buffer.insert_text(sibling, "dirty ")
      manual = dir |> project_home() |> manual_split(launcher, sibling)
      {conversation, b, draft} = add_conversation(manual, "Draft B")
      tool = source_call("request", target_path)
      offered = install_source_projection(conversation, [{:tool_call, tool}])
      editing = MingaEditor.WindowFocus.focus(offered, 1)
      assert %Window{id: 1, content: {:buffer, ^launcher}} = active_window(editing)
      assert :not_found = Buffer.pid_for_file(target_path)

      {offer, "target.txt"} =
        TranscriptSourceTarget.offer(TranscriptSourceTarget.scope(editing), 1, tool)

      opened =
        GuiActionHandler.dispatch(
          editing,
          {:agent_open_transcript_source, TranscriptSourceTarget.new(offer, 1)}
        )

      assert %Window{id: 1, content: {:buffer, target}} = active_window(opened)
      assert opened.workspace.buffers.active == target
      assert Buffer.file_path(target) == target_path
      assert %Window{content: {:buffer, ^sibling}} = opened.workspace.windows.map[2]
      assert Buffer.content(sibling) == "dirty sibling"
      assert File.read!(sibling_path) == "sibling"
      assert File.read!(launcher_path) == "launcher"
      assert opened |> keys(" av") |> Conversations.focused_id() == b
      assert Buffer.content(draft) == "Draft B"
    end

    test "a missing launcher cannot redirect an unmounted verified source into a clean sibling",
         %{tmp_dir: dir} do
      launcher_path = project_file!(dir, "launcher.txt", "launcher")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      target_path = project_file!(dir, "target.txt", "target")
      launcher = start_supervised!({BufferProcess, file_path: launcher_path}, id: :launcher)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      manual = dir |> project_home() |> manual_split(launcher, sibling)
      {conversation, b, _draft} = add_conversation(manual, "Draft B")
      windows = conversation.workspace.windows
      {:ok, remaining} = Windows.remove_window(windows, 1)
      workspace = SessionState.set_windows(conversation.workspace, remaining)
      state = %{conversation | workspace: workspace}

      assert {:error, ^state, :source_pane_unavailable} =
               BufferRegistry.open_verified_source(state, target_path, project_scope(), b)

      assert %Window{content: {:buffer, ^sibling}} = state.workspace.windows.map[2]

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(state, sibling_path, project_scope(), b)

      assert %Window{id: 2, content: {:buffer, ^sibling}} = active_window(opened)
    end

    test "registering restored local history preserves the session's source project, not this project",
         %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "source")
      other = Path.join(dir, "other")
      File.mkdir_p!(other)
      File.write!(Path.join(other, "mix.exs"), "")
      link = Path.join(dir, "other-alias")
      File.ln_s!(other, link)
      {:ok, canonical_other} = Root.canonical_path(other)
      assert {:project, ^link} = working_folder = MingaAgent.WorkingFolder.at(link)
      manager = start_conversation_manager()
      fixture = MingaAgent.Test.ModelSelectionFixture

      assert {:ok, b, session} =
               SessionManager.start_session(manager,
                 provider: MingaAgent.Providers.Native,
                 credentials_snapshot_fn: fn ->
                   MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil)
                 end,
                 provider_opts: [
                   model: fixture.model_intent(),
                   model_resolver_opts: fixture.resolver_opts(),
                   credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
                   working_folder: working_folder,
                   project_root: link,
                   tools: [],
                   mcp_enabled?: false
                 ],
                 persist?: false,
                 hooks_enabled?: false
               )

      assert Session.source_project_root(session) == link

      home = project_home(dir)
      {conversation, ^b, _draft} = add_conversation(home, "Draft B", session)
      context = %{ConversationRestore.context(conversation) | manager: manager}

      assert {:ok, {%Conversation{project_root: ^canonical_other}, {:local, _title}} = attachment} =
               ConversationRestore.acquire(context, {b, nil})

      state = ConversationRestore.register(conversation, attachment)
      state = install_source_projection(state, [{:tool_call, source_call("request", path)}])

      assert {:ok, %Conversation{project_root: ^canonical_other}} = Conversations.fetch(state, b)
      assert is_nil(TranscriptSourceTarget.scope(state))
    end

    test "a mounted exact path wins over the dirty launching pane with the same basename",
         %{tmp_dir: dir} do
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")
      api = start_supervised!({BufferProcess, file_path: api_path}, id: :api)
      web = start_supervised!({BufferProcess, file_path: web_path}, id: :web)
      assert :ok = Buffer.insert_text(api, "unsaved ")
      assert :ok = Buffer.insert_text(web, "changed ")
      assert :ok = Buffer.move_to(web, {0, 4})
      manual = dir |> project_home() |> manual_split(api, web)
      {conversation, b, _draft} = add_conversation(manual, "Keep both")

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(conversation, web_path, project_scope(), b)

      assert %Window{id: 2, content: {:buffer, ^web}} = active_window(opened)
      assert %Window{content: {:buffer, ^api}} = opened.workspace.windows.map[1]
      assert Buffer.cursor(web) == {0, 4}
      assert Buffer.content(api) == "unsaved API"
      assert Buffer.content(web) == "changed WEB"
      assert File.read!(api_path) == "API"
      assert File.read!(web_path) == "WEB"
      assert opened |> keys(" av") |> Conversations.focused_id() == b
    end

    test "an unmounted file cannot displace a dirty launcher or use its sibling instead",
         %{tmp_dir: dir} do
      path = project_file!(dir, "new.txt", "source")
      launch_path = project_file!(dir, "launch.txt", "launch")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      launcher = start_supervised!({BufferProcess, file_path: launch_path}, id: :launcher)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      assert :ok = Buffer.insert_text(launcher, "dirty ")
      manual = dir |> project_home() |> manual_split(launcher, sibling)
      {conversation, b, draft} = add_conversation(manual, "Stay here")
      cursor = Buffer.cursor(launcher)

      assert {:error, ^conversation, :source_pane_unavailable} =
               BufferRegistry.open_verified_source(conversation, path, project_scope(), b)

      tool = source_call("request", path)
      offered = install_source_projection(conversation, [{:tool_call, tool}])

      {offer, "new.txt"} =
        TranscriptSourceTarget.offer(TranscriptSourceTarget.scope(offered), 1, tool)

      refused = TranscriptSourceTarget.open(offered, TranscriptSourceTarget.new(offer, 1))
      assert Conversations.focused_id(refused) == b
      assert NoticeWorkflow.message(refused) =~ "without replacing an unsaved"

      assert Buffer.cursor(launcher) == cursor
      assert Buffer.content(launcher) == "dirty launch"
      assert File.read!(launch_path) == "launch"
      assert Buffer.content(sibling) == "sibling"
      assert Buffer.content(draft) == "Stay here"
      assert :not_found = Buffer.pid_for_file(path)
    end

    test "an absent local file pane opens from disk, not a remote or staged collision",
         %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "local bytes")
      launch_path = project_file!(dir, "launch.txt", "launch")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      launcher = start_supervised!({BufferProcess, file_path: launch_path}, id: :launcher)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      assert :ok = Buffer.move_to(launcher, {0, 3})
      assert :ok = Buffer.insert_text(sibling, "dirty ")
      manual = dir |> project_home() |> manual_split(launcher, sibling)
      {conversation, b, draft} = add_conversation(manual, "Return here")
      {:ok, view} = ProjectView.overlay(Path.dirname(path))
      on_exit(fn -> ProjectView.close(view) end)
      assert :ok = ProjectView.write_file(view, "source.txt", "staged bytes")

      remote =
        start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}},
          id: :remote
        )

      assert :ok = Buffer.insert_text(remote, "remote ")
      conversation = BufferRegistry.retain_open_file(conversation, remote)

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(conversation, path, project_scope(), b)

      on_exit(fn -> stop_added_buffers(opened, conversation) end)
      assert %Window{id: 1, content: {:buffer, local}} = active_window(opened)
      assert local != remote
      assert Buffer.storage(local) == :local
      assert Buffer.file_path(local) == path
      assert Buffer.content(local) == "local bytes"
      assert Buffer.cursor(local) == {0, 0}
      assert %Window{content: {:buffer, ^sibling}} = opened.workspace.windows.map[2]
      assert Buffer.content(sibling) == "dirty sibling"
      assert Buffer.cursor(launcher) == {0, 3}
      assert Buffer.content(remote) == "remote local bytes"
      assert {:ok, "staged bytes"} = ProjectView.read_file(view, "source.txt")
      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert Buffer.content(draft) == "Return here"
    end

    test "stale activation, replaced conversation, deleted and unavailable files cannot leave B",
         %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "on disk")
      binary = project_file!(dir, "unavailable.dat", <<255, 254, 253>>)
      {first, a, _draft_a} = dir |> project_home() |> add_conversation("A")
      {conversation, b, draft_b} = add_conversation(first, "B")
      scope = project_scope()

      assert {:error, ^conversation, :conversation_unavailable} =
               BufferRegistry.open_verified_source(conversation, path, scope, a)

      {:ok, root} = Root.directory(dir)
      {:ok, _snapshot} = Project.activate(root)

      assert {:error, ^conversation, :project_changed} =
               BufferRegistry.open_verified_source(conversation, path, scope, b)

      current_scope = project_scope()
      File.rm!(path)

      assert {:error, ^conversation, :enoent} =
               BufferRegistry.open_verified_source(conversation, path, current_scope, b)

      assert {:error, ^conversation, _reason} =
               BufferRegistry.open_verified_source(conversation, binary, current_scope, b)

      assert Buffer.content(draft_b) == "B"
    end

    for change <- [:activation, :delete] do
      test "a #{change} during final admission cannot commit the prepared source focus",
           %{tmp_dir: dir} do
        path = project_file!(dir, "target.txt", "target")
        launch_path = project_file!(dir, "launcher.txt", "launcher")
        target = start_supervised!({BufferProcess, file_path: path}, id: :target)
        launcher = start_supervised!({BufferProcess, file_path: launch_path}, id: :launcher)
        assert :ok = Buffer.insert_text(target, "dirty ")
        assert :ok = Buffer.move_to(target, {0, 3})
        manual = dir |> project_home() |> manual_split(launcher, target)
        {conversation, b, _draft} = add_conversation(manual, "Stay here")
        assert :ok = Buffer.move_to(target, {0, 1})
        scope = project_scope()
        gate = :atomics.new(1, [])

        {proxy, snapshot_ref} =
          proxy_project_snapshot(self(), fn ->
            if :atomics.get(gate, 1) == 1, do: {:ok, target}, else: :not_found
          end)

        buffer_ref = pause_buffer_call(target, {:validate_local_file_navigation, path})
        state = %{conversation | interaction: %{conversation.interaction | project_server: proxy}}
        task = Task.async(fn -> BufferRegistry.open_verified_source(state, path, scope, b) end)
        assert_receive {:before_focus_commit, ^buffer_ref}, 1_000
        :atomics.put(gate, 1, 1)
        send(target, {:resume_focus, buffer_ref})
        assert_receive {:staged_file, ^snapshot_ref, ^target}, 1_000

        reason =
          case unquote(change) do
            :activation ->
              {:ok, root} = Root.directory(dir)
              assert {:ok, _} = Project.activate(root)
              :project_changed

            :delete ->
              File.rm!(path)
              :file_changed
          end

        :atomics.put(gate, 1, 0)
        send(proxy, {:resume_focus, snapshot_ref})
        assert {:error, ^state, ^reason} = Task.await(task)
        assert Buffer.cursor(target) == {0, 1}
        assert Buffer.content(target) == "dirty target"
      end
    end

    test "without an ordinary pane an unmounted source is refused unchanged", %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "source")
      {conversation, b, _draft} = dir |> project_home() |> add_conversation("Keep this")
      windows = conversation.workspace.windows
      {:ok, remaining} = Windows.remove_window(windows, Windows.first_ordinary(windows))
      workspace = SessionState.set_windows(conversation.workspace, remaining)
      only_chat = %{conversation | workspace: workspace}

      assert {:error, ^only_chat, :source_pane_unavailable} =
               BufferRegistry.open_verified_source(only_chat, path, project_scope(), b)
    end
  end

  defp source_call(request, path, output \\ nil) do
    identity = {request, "checkpoint", "reused"}

    ToolCall.new("reused", "edit_file", %{"path" => "untrusted-name.txt"}, identity)
    |> ToolCall.complete("Edited", output)
    |> ToolCall.bind_source(%{identity: identity, path: path})
  end

  defp install_source_projection(state, messages, opts \\ []) do
    %{connection: connection} = Session.editor_snapshot(Conversations.session(state))
    projection = Minga.Test.TranscriptFixture.projection(messages, opts)
    ui = UIState.project_connection(state.workspace.agent_ui, connection)
    panel = Panel.install_transcript(ui.panel, projection, :keep)
    TraditionalWorkflow.install_agent_ui(state, UIState.replace_panel(ui, panel))
  end

  defp admit_source_projection(state) do
    projection = state.workspace.agent_ui.panel.transcript
    intent = Intent.from_editor_state(state)
    {:ok, root} = AgentChatBuilder.admit(nil, TranscriptUpdate.seed(projection, 0), intent)
    {root, projection}
  end

  defp project_scope do
    %WorkspaceSnapshot{root: %{path: root}, activation_id: activation} = Project.snapshot()
    {root, activation}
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

    EditorState.enter_empty_state(initial)
  end

  defp project_file!(dir, relative, contents) do
    path = Path.join(dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    Buffer.file_identity(path)
  end

  defp add_conversation(state, text, session \\ nil) do
    session = session || start_conversation_session()
    id = Session.session_id(session)
    prompt = start_supervised!({BufferProcess, content: ""}, id: {:draft, id})
    ui = UIState.new() |> UIState.attach_prompt_buffer(prompt)

    entry =
      id
      |> Conversation.new(ui, state.workspace.file_tree.project_root)
      |> Conversation.attach(session)

    active =
      state
      |> Conversations.open(entry)
      |> Conversations.open_in_split(id)
      |> ScopedInputHelpers.focus_prompt(text)
      |> AgentCommands.scope_unfocus_input()

    assert Conversations.focused_id(active) == id
    {active, id, prompt}
  end

  defp start_conversation_session(opts \\ []) do
    SessionCase.start_test_session(
      Keyword.merge([provider: Minga.Test.SessionMockProvider, hooks_enabled?: false], opts)
    )
  end

  defp start_conversation_manager do
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    name = :"find_file_session_manager_#{System.unique_integer([:positive])}"
    start_supervised!({SessionManager, name: name, session_supervisor: supervisor})
  end

  defp finish_conversation_restore(state) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %ConversationRestore{}}}} = result,
                   1_000

    assert {:noreply, restored} = MingaEditor.handle_info(result, state)
    restored
  end

  defp manual_split(state, sibling, dirty) do
    viewport = state.frontend.terminal_viewport
    {:ok, tree} = WindowTree.split(WindowTree.new(1), 1, :vertical, 2)

    windows =
      Windows.new(tree, 1, 3, %{
        1 => Window.new(1, sibling, viewport.rows, viewport.cols),
        2 => Window.new(2, dirty, viewport.rows, viewport.cols, Buffer.cursor(dirty))
      })

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.activate_buffer(%Buffers{active: sibling, list: [sibling, dirty]})

    %{state | workspace: workspace}
  end

  defp confirm_during_final_project_check(ready, target, path, change) do
    gate = :atomics.new(1, [])

    {proxy, snapshot_ref} =
      proxy_project_snapshot(self(), fn ->
        if :atomics.get(gate, 1) == 1, do: {:ok, target}, else: :not_found
      end)

    # Pass the earlier picker checks, then change the target while final admission waits.
    buffer_ref = pause_buffer_call(target, {:validate_local_file_navigation, path})
    state = %{ready | interaction: %{ready.interaction | project_server: proxy}}
    task = Task.async(fn -> keys(state, "\r") end)
    assert_receive {:before_focus_commit, ^buffer_ref}, 1_000
    :atomics.put(gate, 1, 1)
    send(target, {:resume_focus, buffer_ref})
    assert_receive {:staged_file, ^snapshot_ref, ^target}, 1_000

    change.()
    :atomics.put(gate, 1, 0)
    send(proxy, {:resume_focus, snapshot_ref})
    Task.await(task)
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

  defp active_window(state), do: Windows.active_struct(state.workspace.windows)

  @spec project_picker_state(FindFileSession.t()) :: MingaEditor.State.t()
  defp project_picker_state(session) do
    picker = Picker.new([%Item{id: :project, label: "README.md"}], title: "Find file")
    state = TestHelpers.base_state(content: "initial")

    picker_state =
      %PickerState{
        picker: picker,
        source: FileSource,
        restore: Source.capture_origin(state),
        context: FindFileSession.project_context(session)
      }
      |> PickerState.begin_query_session()

    state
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
