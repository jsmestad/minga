defmodule MingaEditor.RenderPipeline.FileIdentityTest do
  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers, only: [base_state: 1]

  alias Minga.Buffer
  alias Minga.Events
  alias Minga.Events.BufferEvent
  alias Minga.Project.FileTree
  alias Minga.Session.BufferEntry
  alias Minga.Session.Snapshot
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.SessionRestore
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.StatusBar.Data
  alias MingaEditor.TabWorkflow
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @moduletag :tmp_dir

  test "one pane names both identical files as focus jumps, then drops the qualifier when the other tab closes",
       %{tmp_dir: root} do
    api_path = write_file(root, "apps/api/config/config.exs")
    web_path = write_file(root, "apps/web/config/config.exs")
    state = editor_with_tabs(root)
    api = start_buffer(state, file_path: api_path)
    state = BufferRegistry.add_buffer(state, api)
    api_tab = Runtime.active_tab(state.shell_runtime).id

    assert file_segment(Intent.from_editor_state(state), state).text == "config.exs"

    web = start_buffer(state, file_path: web_path)
    state = BufferRegistry.add_buffer(state, web)
    web_tab = Runtime.active_tab(state.shell_runtime).id
    intent = Intent.from_editor_state(state)

    assert intent.workspace.file_identities == %{
             web => identity("config.exs", "apps/web/config", "web/config")
           }

    assert file_segment(intent, state).text == "config.exs  web/config"

    jumped = MingaEditor.TabWorkflow.switch(state, api_tab)
    intent = Intent.from_editor_state(jumped)

    assert intent.workspace.file_identities == %{
             api => identity("config.exs", "apps/api/config", "api/config")
           }

    assert file_segment(intent, jumped).text == "config.exs  api/config"
    assert Buffer.content(api) == Buffer.content(web)
    refute Buffer.dirty?(api)
    refute Buffer.dirty?(web)

    closed = BufferManagement.execute(jumped, {:close_tab, web_tab})
    assert Process.alive?(web)
    assert file_segment(Intent.from_editor_state(closed), closed).text == "config.exs"

    reopened = BufferRegistry.add_buffer(closed, web)

    assert file_segment(Intent.from_editor_state(reopened), reopened).text ==
             "config.exs  web/config"
  end

  test "projection follows visible leaves and modeline uses the focused pane, not the buffer pool",
       %{tmp_dir: root} do
    state = editor(root)
    api_path = write_file(root, "apps/api/config/config.exs")
    web_path = write_file(root, "apps/web/config/config.exs")
    api = start_buffer(state, file_path: api_path)
    web = start_buffer(state, file_path: web_path)
    same_api = start_buffer(state, file_path: Path.dirname(api_path) <> "/./config.exs")
    hidden = start_buffer(state, buffer_name: "*hidden*")

    state =
      state
      |> BufferRegistry.add_buffer(api)
      |> BufferRegistry.retain_open_file(same_api)
      |> BufferRegistry.retain_open_file(hidden)

    assert file_segment(Intent.from_editor_state(state), state).text == "config.exs"
    state = BufferRegistry.retain_open_file(state, web)
    {:ok, tree} = WindowTree.split(WindowTree.new(1), 1, :vertical, 2)

    windows =
      Windows.new(tree, 2, 4, %{
        1 => Window.new(1, api, 24, 40),
        2 => Window.new(2, web, 24, 40),
        3 => Window.new(3, hidden, 24, 80)
      })

    # Browsing a subdirectory must not replace the project-relative root.
    file_tree =
      FileTreeState.begin_root_scan(
        state.workspace.file_tree,
        FileTree.new(Path.dirname(web_path)),
        :reroot
      )

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.set_file_tree(file_tree)

    state = %{state | workspace: workspace}
    assert state.workspace.buffers.active == api
    :ok = Buffer.insert_text(web, "# unsaved\n")
    intent = Intent.from_editor_state(state)

    assert intent.workspace.file_identities == %{
             api => identity("config.exs", "apps/api/config", "api/config"),
             web => identity("config.exs", "apps/web/config", "web/config")
           }

    assert %{text: "config.exs  web/config ●", target: :buffer_list, key: "SPC ,"} =
             file_segment(intent, state)

    # Commit normal focus before exercising retirement: the earlier divergent
    # buffer selection is deliberate and tests only the modeline's subject.
    workspace =
      state.workspace
      |> SessionState.focus_window(1, nil)
      |> SessionState.focus_window(2, nil)

    state = %{state | workspace: workspace}
    assert {:ok, state} = BufferRegistry.close_if_clean(state, same_api)
    intent = Intent.from_editor_state(state)

    assert intent.workspace.file_identities == %{
             api => identity("config.exs", "apps/api/config", "api/config"),
             web => identity("config.exs", "apps/web/config", "web/config")
           }

    assert file_segment(intent, state).text == "config.exs  web/config ●"
  end

  test "outside-project local collisions keep only their suffix; remote and scratch labels stay separate",
       %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(root)
    state = editor(root)
    one = write_file(dir, "not_project/private/a/settings/config.exs")
    two = write_file(dir, "not_project/private/b/settings/config.exs")
    remote_path = write_file(root, "private/server/config.exs")

    left = start_buffer(state, file_path: one)
    right = start_buffer(state, file_path: two)

    remote =
      start_buffer(state,
        file_path: remote_path,
        buffer_name: "[buildbox] config.exs",
        storage: {:remote, node(), remote_path}
      )

    scratch = start_buffer(state, buffer_name: "*notes*")

    state =
      state
      |> BufferRegistry.retain_open_file(left)
      |> BufferRegistry.retain_open_file(right)
      |> BufferRegistry.retain_open_file(remote)
      |> BufferRegistry.retain_open_file(scratch)

    cases = [
      {left, identity("config.exs", "", "a/settings")},
      {right, identity("config.exs", "", "b/settings")},
      {remote, identity("[buildbox] config.exs", "", "")},
      {scratch, identity("*notes*", "", "")}
    ]

    for {buffer, expected} <- cases do
      state = BufferRegistry.add_buffer(state, buffer)
      assert Intent.from_editor_state(state).workspace.file_identities == %{buffer => expected}
    end
  end

  test "preferred and compact labels distinguish a project directory from an outside suffix",
       %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    inside_path = write_file(root, "config/settings.exs")
    outside_path = write_file(dir, "config/settings.exs")
    state = editor(root)
    inside = start_buffer(state, file_path: inside_path)
    outside = start_buffer(state, file_path: outside_path)
    state = state |> BufferRegistry.add_buffer(inside) |> BufferRegistry.retain_open_file(outside)
    outside_suffix = Path.basename(dir) <> "/config"

    assert Intent.from_editor_state(state).workspace.file_identities == %{
             inside => identity("settings.exs", "./config", "./config")
           }

    state = BufferRegistry.add_buffer(state, outside)

    assert Intent.from_editor_state(state).workspace.file_identities == %{
             outside => identity("settings.exs", "", outside_suffix)
           }
  end

  test "file and project symlink spellings produce project-relative directories",
       %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    alias_root = Path.join(dir, "linked-project")
    api_path = write_file(root, "apps/api/config/config.exs")
    write_file(root, "apps/web/config/config.exs")
    File.ln_s!(root, alias_root)
    web_via_link = Path.join(alias_root, "apps/web/config/config.exs")

    for project_root <- [root, alias_root] do
      state = editor(project_root)
      api = start_buffer(state, file_path: api_path)
      web = start_buffer(state, file_path: web_via_link)
      state = state |> BufferRegistry.add_buffer(api) |> BufferRegistry.retain_open_file(web)

      assert Intent.from_editor_state(state).workspace.file_identities == %{
               api => identity("config.exs", "apps/api/config", "api/config")
             }

      state = BufferRegistry.add_buffer(state, web)

      assert Intent.from_editor_state(state).workspace.file_identities == %{
               web => identity("config.exs", "apps/web/config", "web/config")
             }
    end
  end

  test "same-name aliases into one canonical directory use their distinct visited directories",
       %{tmp_dir: root} do
    api_file = write_file(root, "src/api.exs")
    web_file = write_file(root, "src/web.exs")

    for {directory, target} <-
          [{"api", api_file}, {"nested/api", api_file}, {"web", web_file}] do
      path = Path.join(root, directory)
      File.mkdir_p!(path)
      File.ln_s!(target, Path.join(path, "config.exs"))
    end

    state = editor(root)
    api = start_buffer(state, file_path: Path.join(root, "api/config.exs"))
    same_api = start_buffer(state, file_path: Path.join(root, "nested/api/config.exs"))
    web = start_buffer(state, file_path: Path.join(root, "web/config.exs"))
    state = state |> BufferRegistry.add_buffer(api) |> BufferRegistry.retain_open_file(same_api)

    assert Intent.from_editor_state(state).workspace.file_identities == %{
             api => identity("config.exs", "src", "")
           }

    state = BufferRegistry.retain_open_file(state, web)

    for {buffer, directory, qualifier} <- [
          {api, "api", "api"},
          {web, "web", "web"},
          {same_api, "nested/api", "api"}
        ] do
      focused = BufferRegistry.add_buffer(state, buffer)
      intent = Intent.from_editor_state(focused)

      assert intent.workspace.file_identities == %{
               buffer => identity("config.exs", directory, qualifier)
             }

      assert file_segment(intent, focused).text == "config.exs  " <> qualifier
    end

    assert {:ok, state} = BufferRegistry.close_if_clean(state, web)

    assert Intent.from_editor_state(state).workspace.file_identities == %{
             api => identity("config.exs", "src", "")
           }
  end

  test "closing a file tab retains identities owned only by a surviving Agent snapshot",
       %{tmp_dir: root} do
    api_path = write_file(root, "apps/api/config/config.exs")
    web_path = write_file(root, "apps/web/config/config.exs")
    other_path = write_file(root, "notes.txt")
    state = editor_with_tabs(root)
    api = start_buffer(state, file_path: api_path)
    web = start_buffer(state, file_path: web_path)
    other = start_buffer(state, file_path: other_path)
    state = BufferRegistry.add_buffer(state, api)
    api_tab = Runtime.active_tab(state.shell_runtime)

    {tabs, agent_tab} =
      TabWorkflow.insert_agent(
        Runtime.traditional_tab_bar(state.shell_runtime),
        "Agent",
        state.frontend.terminal_viewport,
        root
      )

    state =
      state
      |> MingaEditor.WorkspaceWorkflow.install_tab_bar(tabs)
      |> TabWorkflow.switch(agent_tab.id)
      |> BufferRegistry.register_buffer_background(web, web_path)
      |> TabWorkflow.switch(api_tab.id)
      |> BufferRegistry.add_buffer(other)

    other_tab = Runtime.active_tab(state.shell_runtime)
    state = TabWorkflow.switch(state, api_tab.id)
    refute web in BufferRegistry.buffer_inventory(state)

    closed = BufferManagement.execute(state, {:close_tab, other_tab.id})
    refute TabBar.has_tab?(Runtime.traditional_tab_bar(closed.shell_runtime), other_tab.id)
    refute web in BufferRegistry.buffer_inventory(closed)

    intent = Intent.from_editor_state(closed)

    assert intent.workspace.file_identities == %{
             api => identity("config.exs", "apps/api/config", "api/config")
           }

    assert file_segment(intent, closed).text == "config.exs  api/config"
    restored = TabWorkflow.switch(closed, agent_tab.id)
    assert web in restored.workspace.buffers.list
  end

  test "save-as and rename update basename membership, including after a monitored peer dies",
       %{tmp_dir: root} do
    state = editor(root)
    registry = state.extension_surfaces.events_registry
    Events.subscribe(:buffer_path_changed, registry: registry)
    config_path = write_file(root, "api/config.exs")
    saved_path = Path.join(root, "web/config.exs")
    renamed_path = Path.join(root, "web/settings.exs")
    File.mkdir_p!(Path.dirname(saved_path))
    config = start_buffer(state, file_path: config_path)
    scratch = start_buffer(state, buffer_name: "Untitled-1", content: "hello")

    state = state |> BufferRegistry.add_buffer(config) |> BufferRegistry.retain_open_file(scratch)
    :ok = Buffer.save_as(scratch, saved_path)

    assert_receive {:minga_event, :buffer_path_changed,
                    %BufferEvent{buffer: ^scratch, path: ^saved_path}} = saved

    {state, [{:render, _}]} = FileEventHandler.handle(state, saved)
    assert file_segment(Intent.from_editor_state(state), state).text == "config.exs  api"

    :ok = File.rename(saved_path, renamed_path)
    :ok = Buffer.retarget_path(scratch, renamed_path)

    assert_receive {:minga_event, :buffer_path_changed,
                    %BufferEvent{buffer: ^scratch, path: ^renamed_path}} = renamed

    {state, [{:render, _}]} = FileEventHandler.handle(state, renamed)
    assert file_segment(Intent.from_editor_state(state), state).text == "config.exs"

    :ok = File.rename(renamed_path, saved_path)
    :ok = Buffer.retarget_path(scratch, saved_path)

    assert_receive {:minga_event, :buffer_path_changed,
                    %BufferEvent{buffer: ^scratch, path: ^saved_path}} = restored

    {state, [{:render, _}]} = FileEventHandler.handle(state, restored)
    assert file_segment(Intent.from_editor_state(state), state).text == "config.exs  api"

    :ok = GenServer.stop(scratch)
    assert_receive {:DOWN, _ref, :process, ^scratch, :normal}
    state = BufferRegistry.retire_dead_buffer(state, scratch)
    assert file_segment(Intent.from_editor_state(state), state).text == "config.exs"
  end

  test "restoring a session rebuilds collision membership before the first frame",
       %{tmp_dir: root} do
    first = write_file(root, "api/config.exs")
    second = write_file(root, "web/config.exs")
    state = editor_with_tabs(root)
    assert Intent.from_editor_state(state).workspace.file_identities == %{}

    snapshot = %Snapshot{
      version: 1,
      buffers: [%BufferEntry{file: first}, %BufferEntry{file: second}],
      active_file: first
    }

    restored = SessionRestore.apply_session_snapshot(state, snapshot)
    intent = Intent.from_editor_state(restored)
    assert {:ok, first_pid} = Buffer.pid_for_path(first)
    assert {:ok, second_pid} = Buffer.pid_for_path(second)

    assert intent.workspace.file_identities == %{
             first_pid => identity("config.exs", "api", "api")
           }

    assert file_segment(intent, restored).text == "config.exs  api"
    assert {:ok, restored} = BufferRegistry.close_if_clean(restored, second_pid)
    assert {:ok, _closed} = BufferRegistry.close_if_clean(restored, first_pid)
  end

  @spec editor(String.t()) :: EditorState.t()
  defp editor(root) do
    name = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: name})
    state = base_state(events_registry: name)
    file_tree = FileTreeState.set_project_root(state.workspace.file_tree, root)
    workspace = SessionState.set_file_tree(state.workspace, file_tree)
    surfaces = ExtensionSurfaces.install_events_registry(state.extension_surfaces, name)
    %{state | workspace: workspace, extension_surfaces: surfaces}
  end

  @spec editor_with_tabs(String.t()) :: EditorState.t()
  defp editor_with_tabs(root) do
    state = root |> editor() |> EditorState.enter_empty_state()

    shell =
      state.shell_runtime
      |> Runtime.state()
      |> TraditionalState.install_tab_bar(TabBar.new_empty(root))

    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)}
  end

  @spec start_buffer(EditorState.t(), keyword()) :: pid()
  defp start_buffer(state, opts) do
    opts = Keyword.put(opts, :events_registry, state.extension_surfaces.events_registry)
    {:ok, pid} = Buffer.start_link(opts)
    pid
  end

  @spec write_file(String.t(), String.t()) :: String.t()
  defp write_file(root, name) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "# identical contents\n")
    path
  end

  @spec identity(String.t(), String.t(), String.t()) :: map()
  defp identity(basename, directory, qualifier),
    do: %{basename: basename, directory: directory, qualifier: qualifier}

  @spec file_segment(Intent.t(), EditorState.t()) :: Minga.RenderModel.UI.StatusBar.Segment.t()
  defp file_segment(intent, state) do
    segmented = Data.with_modeline_segments(intent.frame.status_bar_data, state.appearance.theme)
    %{left: left, right: right} = segmented.common.status.modeline_segments
    Enum.find(left ++ right, &(&1.id == :filename))
  end
end
