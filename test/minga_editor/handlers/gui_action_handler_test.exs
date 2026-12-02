defmodule MingaEditor.Handlers.GuiActionHandlerTest do
  @moduledoc """
  Pure-function tests for `MingaEditor.Handlers.GuiActionHandler`.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Minga.Events
  alias Minga.Editing.Completion
  alias Minga.Editing.Completion.Item, as: CompletionItem
  alias Minga.Extension.CodeLease
  alias Minga.RenderModel.UI.ExtensionPanel.Content.Text
  alias Minga.Test.FileTreeCopyFixture, as: CopyFixture
  alias MingaEditor.BottomPanel
  alias MingaEditor.Agent.FileChange
  alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUIRegistry
  alias MingaEditor.Commands
  alias MingaEditor.Editing
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.FileTree.Feature, as: FileTreeFeature
  alias MingaEditor.Sidebar.BuiltinSurfaces
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.GitStatus.Panel, as: GitStatusPanel
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.RenderModel.UI.SidebarsBuilder
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Test.SidebarActionProbe
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Observatory
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Window
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.ResourcePressure
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.State.Workspace
  alias MingaEditor.State.Workspace.Persistence, as: WorkspacePersistence
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.UI.Notification
  alias MingaEditor.UI.NotificationCenter
  alias MingaEditor.UI.Popup.Active, as: PopupActive
  alias Minga.Popup.Rule
  alias Minga.Project.FileTree, as: ProjectFileTree
  alias MingaEditor.WorkspaceWorkflow
  alias MingaEditor.WindowTree

  setup do
    table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
    semantic_table = Module.concat(__MODULE__, "SemanticUI#{System.unique_integer([:positive])}")
    start_supervised!({Sidebar, name: table, notify: false})
    start_supervised!({SemanticUIRegistry, name: semantic_table, notify: false})
    %{sidebar_registry: table, semantic_registry: semantic_table}
  end

  test "scroll_to_line is state-only and outer housekeeping submits exactly one render", %{
    sidebar_registry: table
  } do
    state = base_state(table, backend: :gui)
    state = %{state | render: MingaEditor.State.Render.connect_renderer(state.render, self())}
    snapshot = MingaEditor.Input.Router.capture_snapshot(state)
    revision = state.render.render_correlation.latest_intent_revision

    window = state.workspace.windows.map[state.workspace.windows.active]

    handled =
      GuiActionHandler.dispatch(
        state,
        {:scroll_to_line, window.id, window.accessibility_generation, 1}
      )

    assert handled.render.render_correlation.latest_intent_revision == revision

    window = Map.fetch!(handled.workspace.windows.map, handled.workspace.windows.active)
    assert window.viewport.top == 1
    assert window.scroll_echo_anchor == {1, 0, 0}
    assert window.scroll_detach_cursor == {0, 0}
    refute_receive {:"$gen_cast", {:render, _, _, _}}, 0

    rendered = MingaEditor.Input.Router.post_action_housekeeping(handled, snapshot)

    assert rendered.render.render_correlation.latest_intent_revision == revision + 1

    assert_receive {:"$gen_cast", {:render, %MingaEditor.Renderer.Submission{}, _seq, _pushed_at}}

    refute_receive {:"$gen_cast", {:render, _, _, _}}, 0
  end

  test "config_query refreshes settings and submits a framed keyframe response", %{
    sidebar_registry: table
  } do
    capabilities = %Capabilities{frontend_type: :native_gui, semantic_ui: true}
    owner = self()
    renderer = spawn(fn -> renderer_probe(owner) end)
    on_exit(fn -> Process.exit(renderer, :kill) end)
    state = base_state(table, backend: :gui, capabilities: capabilities)
    state = %{state | render: MingaEditor.State.Render.connect_renderer(state.render, renderer)}
    snapshot = MingaEditor.Input.Router.capture_snapshot(state)

    handled = GuiActionHandler.dispatch(state, :config_query)

    assert handled.appearance.gui_config_state != nil
    assert handled.render.render_correlation.keyframe_pending?

    MingaEditor.Input.Router.post_action_housekeeping(handled, snapshot)

    assert_receive {:renderer_reset,
                    %MingaEditor.RenderPipeline.Intent{
                      frame: %MingaEditor.RenderPipeline.FrameIntent{
                        force_keyframe?: false,
                        gui_config_state: config_state
                      }
                    }}

    assert config_state == handled.appearance.gui_config_state
  end

  test "space leader replay is key-local and outer housekeeping submits exactly one render", %{
    sidebar_registry: table
  } do
    state = base_state(table, backend: :gui)
    state = %{state | render: MingaEditor.State.Render.connect_renderer(state.render, self())}
    snapshot = MingaEditor.Input.Router.capture_snapshot(state)
    revision = state.render.render_correlation.latest_intent_revision

    original = Minga.Buffer.content(state.workspace.buffers.active)

    handled = GuiActionHandler.dispatch(state, {:space_leader_chord, ?j, 0})

    # Vim Normal: the withheld SPC replays as a leader key, never as text.
    assert Minga.Buffer.content(handled.workspace.buffers.active) == original
    assert Minga.Buffer.cursor(handled.workspace.buffers.active) == {0, 0}
    assert MingaEditor.KeystrokeHistory.size(handled.interaction.keystroke_history) == 2
    assert handled.render.render_correlation.latest_intent_revision == revision
    refute_receive {:"$gen_cast", {:render, _, _, _}}, 0

    rendered = MingaEditor.Input.Router.post_action_housekeeping(handled, snapshot)

    assert rendered.render.render_correlation.latest_intent_revision == revision + 1

    assert_receive {:"$gen_cast", {:render, %MingaEditor.Renderer.Submission{}, _seq, _pushed_at}}

    refute_receive {:"$gen_cast", {:render, _, _, _}}, 0
  end

  describe "space_leader_chord in CUA mode" do
    test "a chord that matches a leader binding enters the leader and types nothing", %{
      sidebar_registry: table
    } do
      state = cua_state(table)
      original = Minga.Buffer.content(state.workspace.buffers.active)

      handled = GuiActionHandler.dispatch(state, {:space_leader_chord, ?f, 0})

      assert Minga.Buffer.content(handled.workspace.buffers.active) == original
      assert Runtime.state(handled.shell_runtime).whichkey.node != nil
    end

    test "a chord with no leader binding types the withheld space and the key", %{
      sidebar_registry: table
    } do
      state = cua_state(table)

      handled = GuiActionHandler.dispatch(state, {:space_leader_chord, ?~, 0})

      assert Minga.Buffer.content(handled.workspace.buffers.active) ==
               " ~line one\nline two\nline three"
    end
  end

  test "stale and unknown completion identities cannot mutate the active completion", %{
    sidebar_registry: table
  } do
    item = CompletionItem.from_fields(:test, %{label: "candidate"})
    completion = Completion.new([item], {0, 0})
    payload = CompletionPayload.new(1, completion: completion)
    generation = CompletionPayload.presentation_generation(payload)

    state = table |> base_state() |> ModalWorkflow.open({:completion, payload})
    original_text = Minga.Buffer.content(state.workspace.buffers.active)

    stale =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :completion,
          intent: :accept,
          generation: generation + 1,
          item_id: CompletionItem.wire_id(item)
        }
      )

    assert ModalWorkflow.completion(stale) == completion
    assert Minga.Buffer.content(stale.workspace.buffers.active) == original_text
    assert stale.render.render_correlation.keyframe_pending?

    unknown =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :completion,
          intent: :accept,
          generation: generation,
          item_id: "unknown-item"
        }
      )

    assert ModalWorkflow.completion(unknown) == completion
    assert Minga.Buffer.content(unknown.workspace.buffers.active) == original_text
    assert unknown.render.render_correlation.keyframe_pending?
  end

  test "notification dismiss removes only the selected notification", %{sidebar_registry: table} do
    state =
      table
      |> base_state()
      |> then(fn state ->
        %{
          state
          | feedback:
              MingaEditor.State.Feedback.upsert_notification(
                state.feedback,
                Notification.new(
                  id: "build:test",
                  level: :progress,
                  title: "Building Minga",
                  created_at: 1_715_000_000
                )
              )
        }
      end)
      |> then(fn state ->
        %{
          state
          | feedback:
              MingaEditor.State.Feedback.upsert_notification(
                state.feedback,
                Notification.new(
                  id: "other",
                  level: :info,
                  title: "Still here",
                  created_at: 1_715_000_010
                )
              )
        }
      end)

    state = GuiActionHandler.dispatch(state, {:notification_dismiss, "build:test"})

    assert NotificationCenter.find(state.feedback.notifications, "build:test") == nil
    assert [%{id: "other"}] = NotificationCenter.list(state.feedback.notifications)
  end

  @tag :tmp_dir
  test "config recovery opens the current failed source, not a superseded offer", %{
    sidebar_registry: table,
    tmp_dir: dir
  } do
    path = Path.join(dir, "custom.exs")
    File.write!(path, "use Minga.Config\n\nset :theme, )\n")
    stale = Minga.Config.LoadFailure.new(Path.join(dir, "old.exs"), "old failure", 1)
    failure = Minga.Config.LoadFailure.new(path, "unexpected token", 3)

    state = MingaEditor.Handlers.Notifications.report_config_load(base_state(table), stale)
    [old] = NotificationCenter.list(state.feedback.notifications)

    state = MingaEditor.Handlers.Notifications.report_config_load(state, failure)
    [current] = NotificationCenter.list(state.feedback.notifications)
    assert current.body == "custom.exs:3: unexpected token"

    assert GuiActionHandler.dispatch(state, {:notification_action, old.id, "open_config"}) ==
             state

    opened = GuiActionHandler.dispatch(state, {:notification_action, current.id, "open_config"})
    buffer = opened.workspace.buffers.active
    assert Minga.Buffer.file_path(buffer) == path
    assert Minga.Buffer.cursor(buffer) == {2, 0}
    assert NotificationCenter.list(opened.feedback.notifications) == []

    assert MingaEditor.StatusBar.Data.from_state(opened).common.config_problem ==
             "unexpected token"
  end

  test "Escape leaves insert mode before dismissing the config recovery notice", %{
    sidebar_registry: table
  } do
    failure = Minga.Config.LoadFailure.new("/tmp/config.exs", "unexpected token", 3)
    state = MingaEditor.Handlers.Notifications.report_config_load(base_state(table), failure)
    [notice] = NotificationCenter.list(state.feedback.notifications)

    insert = MingaEditor.Input.Router.route_key(state, ?i, 0)
    assert Minga.Editing.mode(insert) == :insert
    normal = MingaEditor.Input.Router.route_key(insert, 27, 0)
    assert Minga.Editing.mode(normal) == :normal
    assert NotificationCenter.find(normal.feedback.notifications, notice.id)

    dismissed = MingaEditor.Input.Router.route_key(normal, 27, 0)
    refute NotificationCenter.find(dismissed.feedback.notifications, notice.id)

    assert MingaEditor.StatusBar.Data.from_state(dismissed).common.config_problem ==
             "unexpected token"
  end

  test "a ready language server retires its own recovery offer, not a peer's", %{
    sidebar_registry: table
  } do
    failed = %Minga.Events.LspStatusEvent{
      name: :expert,
      uri: "file:///projects/one",
      status: :crashed,
      failure: {:server_exited, 1}
    }

    initial = base_state(table, backend: :tui, rendering: :disabled)
    dispatch = &MingaEditor.Handlers.EventDispatcher.dispatch(&1, :lsp_status_changed, &2, nil)
    state = dispatch.(initial, failed)
    [one] = NotificationCenter.list(state.feedback.notifications)
    assert one.title == "expert failed"
    assert one.body =~ "one"

    state = dispatch.(state, %{failed | uri: "file:///projects/two"})
    [^one, two] = NotificationCenter.list(state.feedback.notifications)
    assert two.body =~ "two"

    handshook = dispatch.(state, %{failed | status: :ready, failure: nil})
    assert NotificationCenter.list(handshook.feedback.notifications) == [one, two]

    ref = make_ref()
    lsp = MingaEditor.State.LSP.begin_reconciliation(state.lsp, {failed.name, failed.uri}, ref)
    state = %{state | lsp: lsp}
    ready = dispatch.(state, %{failed | status: :ready, failure: nil, reconciliation_ref: ref})
    assert NotificationCenter.list(ready.feedback.notifications) == [two]
    assert GuiActionHandler.dispatch(ready, {:notification_action, one.id, "restart"}) == ready

    dismissed = MingaEditor.Input.Router.route_key(ready, 27, 0)
    assert NotificationCenter.list(dismissed.feedback.notifications) == []

    assert MingaEditor.StatusBar.Data.from_state(dismissed).common.failed_language_servers ==
             ["expert"]
  end

  test "a repeated server crash renews a consumed restart offer", %{sidebar_registry: table} do
    failed = %Minga.Events.LspStatusEvent{
      name: :expert,
      uri: "file:///projects/one",
      status: :crashed,
      failure: {:server_exited, 1}
    }

    initial = base_state(table, backend: :tui, rendering: :disabled)
    dispatch = &MingaEditor.Handlers.EventDispatcher.dispatch(&1, :lsp_status_changed, &2, nil)
    first = dispatch.(initial, failed)
    [notice] = NotificationCenter.list(first.feedback.notifications)
    dismissed = GuiActionHandler.dispatch(first, {:notification_dismiss, notice.id})
    assert NotificationCenter.list(dismissed.feedback.notifications) == []

    failed_again = dispatch.(dismissed, failed)
    assert [replacement] = NotificationCenter.list(failed_again.feedback.notifications)
    assert replacement.id != notice.id

    assert Enum.any?(replacement.actions, fn action ->
             action.dispatch == {:command, {:lsp_recover, {:expert, "/projects/one"}}}
           end)

    assert GuiActionHandler.dispatch(failed_again, {:notification_action, notice.id, "restart"}) ==
             failed_again
  end

  test "panel_dismiss hides the panel through the owner", %{sidebar_registry: table} do
    panel = %BottomPanel{visible: true, focused: true, filter: :warnings, height_percent: 45}

    state =
      base_state(table)
      |> then(fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_bottom_panel(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            panel
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)

    new_panel = GuiActionHandler.dispatch(state, :panel_dismiss).shell_runtime.state.bottom_panel

    assert new_panel.visible == false
    assert new_panel.focused == false
    assert new_panel.filter == :warnings
    assert new_panel.height_percent == 45
  end

  test "accessibility pane focus uses the window focus workflow", %{sidebar_registry: table} do
    panel = %BottomPanel{visible: true, focused: true, filter: :all, height_percent: 30}

    state =
      base_state(table)
      |> then(fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_bottom_panel(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            panel
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)

    active_id = state.workspace.windows.active

    generation =
      state.workspace.windows.map |> Map.fetch!(active_id) |> Window.accessibility_generation()

    focused = GuiActionHandler.dispatch(state, {:focus_window, active_id, generation})

    refute focused.shell_runtime.state.bottom_panel.focused
    assert focused.workspace.windows.active == state.workspace.windows.active
  end

  @tag :tmp_dir
  test "admitted pane focus leaves the visible file tree, but stale focus does not", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    state = base_state(table)
    other = Window.new(2, state.workspace.buffers.active, 24, 40)
    {:ok, tree} = WindowTree.split(state.workspace.windows.tree, 1, :vertical, other.id)

    windows = state.workspace.windows |> Windows.add_window(other) |> Windows.set_tree(tree)
    tree = ProjectFileTree.new(root) |> ProjectFileTree.put_entries([])
    file_tree = FileTreeState.open(state.workspace.file_tree, tree, nil)

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.set_file_tree(file_tree)

    state = Commands.FileTree.focus_tree(%{state | workspace: workspace})
    assert state.workspace.keymap_scope == :file_tree
    assert FileTreeState.focused?(state.workspace.file_tree)

    for id <- [1, 2] do
      generation = Window.accessibility_generation(Map.fetch!(windows.map, id))
      stale = GuiActionHandler.dispatch(state, {:focus_window, id, generation + 1})
      assert stale.workspace.windows.active == 1
      assert stale.workspace.keymap_scope == :file_tree
      assert FileTreeState.focused?(stale.workspace.file_tree)

      focused = GuiActionHandler.dispatch(state, {:focus_window, id, generation})
      assert focused.workspace.windows.active == id
      assert focused.workspace.keymap_scope == :editor
      assert FileTreeState.visible?(focused.workspace.file_tree)
      refute FileTreeState.focused?(focused.workspace.file_tree)
    end
  end

  @tag :tmp_dir
  test "a pane label returns the keyboard to its pane without closing Git Status", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    state = base_state(table)
    other = Window.new(2, state.workspace.buffers.active, 24, 40)
    {:ok, tree} = WindowTree.split(state.workspace.windows.tree, 1, :vertical, other.id)
    windows = state.workspace.windows |> Windows.add_window(other) |> Windows.set_tree(tree)

    state =
      %{state | workspace: SessionState.set_windows(state.workspace, windows)}
      |> SidebarWorkflow.replace_git_status(GitStatusPanel.new(%{git_root: root, entries: []}))
      |> GuiActionHandler.dispatch({:sidebar_action, "git_status", "git_status", "activate"})

    panel = SidebarWorkflow.git_status_panel(state)
    assert state.workspace.keymap_scope == :git_status

    for id <- [1, 2] do
      generation = Window.accessibility_generation(Map.fetch!(windows.map, id))
      stale = GuiActionHandler.dispatch(state, {:focus_window, id, generation + 1})
      assert stale.workspace.windows.active == 1
      assert stale.workspace.keymap_scope == :git_status

      focused = GuiActionHandler.dispatch(state, {:focus_window, id, generation})
      assert focused.workspace.windows.active == id
      assert SidebarWorkflow.git_status_panel(focused) == panel
      assert {:passthrough, _} = MingaEditor.Input.GitStatus.handle_key(focused, ?j, 0)
      assert focused.workspace.keymap_scope == :editor
    end
  end

  test "queued accessibility focus cannot target replacement content", %{sidebar_registry: table} do
    panel = %BottomPanel{visible: true, focused: true, filter: :all, height_percent: 30}
    state = base_state(table)
    active_id = state.workspace.windows.active
    old_window = Map.fetch!(state.workspace.windows.map, active_id)
    old_generation = Window.accessibility_generation(old_window)
    replacement = Window.show_empty_state(old_window)
    refute Window.accessibility_generation(replacement) == old_generation

    shell_state =
      MingaEditor.Shell.Traditional.State.install_bottom_panel(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        panel
      )

    state = %{
      state
      | workspace: SessionState.replace_window(state.workspace, active_id, replacement),
        shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }

    stale = GuiActionHandler.dispatch(state, {:focus_window, active_id, old_generation})
    assert stale.shell_runtime.state.bottom_panel.focused

    current_generation = Window.accessibility_generation(replacement)
    focused = GuiActionHandler.dispatch(state, {:focus_window, active_id, current_generation})
    refute focused.shell_runtime.state.bottom_panel.focused
  end

  test "panel_resize clamps through the owner", %{sidebar_registry: table} do
    state = base_state(table)

    low_panel =
      GuiActionHandler.dispatch(state, {:panel_resize, 5}).shell_runtime.state.bottom_panel

    high_panel =
      GuiActionHandler.dispatch(state, {:panel_resize, 80}).shell_runtime.state.bottom_panel

    assert low_panel.height_percent == 10
    assert high_panel.height_percent == 60
  end

  test "tab context actions target the requested tab without selecting it", %{
    sidebar_registry: table
  } do
    tab1 = Tab.new_file(1, "a.ex")
    tab2 = Tab.new_file(2, "b.ex")
    tab3 = Tab.new_file(3, "c.ex")
    tab_bar = %TabBar{tabs: [tab1, tab2, tab3], active_id: 1, next_id: 4}

    state =
      base_state(table)
      |> then(fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)

    pinned = GuiActionHandler.dispatch(state, {:tab_pin, 3})
    pinned_tab_bar = pinned.shell_runtime.state.tab_bar

    assert pinned_tab_bar.active_id == 1
    assert TabBar.get(pinned_tab_bar, 3).pinned?
    assert Enum.map(TabBar.visible_file_tabs(pinned_tab_bar), & &1.id) == [3, 1, 2]

    moved = GuiActionHandler.dispatch(pinned, {:tab_move_left, 2})
    moved_tab_bar = moved.shell_runtime.state.tab_bar

    assert moved_tab_bar.active_id == 1
    assert Enum.map(TabBar.visible_file_tabs(moved_tab_bar), & &1.id) == [3, 2, 1]

    unpinned = GuiActionHandler.dispatch(moved, {:tab_unpin, 3})
    unpinned_tab_bar = unpinned.shell_runtime.state.tab_bar

    assert unpinned_tab_bar.active_id == 1
    refute TabBar.get(unpinned_tab_bar, 3).pinned?
  end

  test "execute_command switches workspaces by exact workspace id", %{sidebar_registry: table} do
    manual_tab = Tab.new_file(1, "main.ex")
    agent_tab = Tab.new_agent(2, "Agent") |> Tab.set_group(7)

    tab_bar = %TabBar{
      tabs: [manual_tab, agent_tab],
      active_id: 1,
      next_id: 3,
      workspaces: [Workspace.new_manual(nil), Workspace.new_agent(7, "Agent")]
    }

    state =
      base_state(table)
      |> then(fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)

    switched = GuiActionHandler.dispatch(state, {:execute_command, "workspace_goto_id:7"})

    assert switched.shell_runtime.state.tab_bar.active_id == 2
    assert TabBar.active_workspace_id(switched.shell_runtime.state.tab_bar) == 7
  end

  test "activating visible sidebars updates focus and keyboard scope", %{sidebar_registry: table} do
    file_tree_state = FileTreeState.loading(%FileTreeState{})
    # Startup registers both built-in sidebars, so actions route through their owners.
    assert :ok = FileTreeFeature.sync_sidebar(file_tree_state, table)
    assert :ok = BuiltinSurfaces.register_contributions(table)

    state = base_state(table)
    state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree_state)}

    file_tree_active =
      GuiActionHandler.dispatch(state, {:sidebar_action, "file_tree", "renamed_kind", "activate"})

    assert file_tree_active.workspace.file_tree.visibility == :focused
    assert file_tree_active.workspace.keymap_scope == :file_tree
    assert SidebarWorkflow.active_id(file_tree_active) == "file_tree"

    git_state = SidebarWorkflow.replace_git_status(state, GitStatusPanel.new(%{entries: []}))

    assert %{visible?: true, focused?: false} = Sidebar.get(table, "git_status")

    git_active =
      GuiActionHandler.dispatch(
        git_state,
        {:sidebar_action, "git_status", "renamed_kind", "activate"}
      )

    assert git_active.workspace.keymap_scope == :git_status
    assert SidebarWorkflow.active_id(git_active) == "git_status"
    assert Sidebar.get(table, "git_status").focused?

    observatory_state =
      state
      |> SidebarWorkflow.open_observatory(nil)
      |> then(fn current ->
        %{current | workspace: SessionState.set_keymap_scope(current.workspace, :file_tree)}
      end)

    observatory_active =
      GuiActionHandler.dispatch(
        observatory_state,
        {:sidebar_action, "observatory", "observatory", "activate"}
      )

    refute FileTreeState.focused?(observatory_active.workspace.file_tree)
    assert observatory_active.workspace.keymap_scope == :editor
    assert SidebarWorkflow.active_id(observatory_active) == "observatory"
  end

  @tag :tmp_dir
  test "TUI open closes Git status before switching tabs, but only for the exact row", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    target_path = Path.join(root, "target.txt")
    previous_path = Path.join(root, "previous.txt")
    File.write!(target_path, "target\n")
    File.write!(previous_path, "previous\n")

    initial = base_state(table, backend: :tui, rendering: :disabled)
    tab_bar = TabBar.new(Tab.new_file(1, "scratch"))

    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        Runtime.state(initial.shell_runtime),
        tab_bar
      )

    state =
      %{
        initial
        | shell_runtime: Runtime.install_traditional_state(initial.shell_runtime, shell_state)
      }
      |> BufferRegistry.open_file_by_path(target_path)
      |> BufferRegistry.open_file_by_path(previous_path)

    previous_tab_id = state.shell_runtime.state.tab_bar.active_id
    entry = %Minga.Git.StatusEntry{path: "target.txt", status: :modified, staged: false}

    focused =
      state
      |> SidebarWorkflow.replace_git_status(
        GitStatusPanel.new(%{git_root: root, entries: [entry]})
      )
      |> GuiActionHandler.dispatch({:sidebar_action, "git_status", "git_status", "activate"})

    panel_id = SidebarWorkflow.git_status_panel(focused).id
    denied = GuiActionHandler.dispatch(focused, {:git_open_file, panel_id, entry.path, 0})
    assert denied.workspace.keymap_scope == :git_status
    assert denied.shell_runtime.state.tab_bar.active_id == previous_tab_id
    assert SidebarWorkflow.git_status_panel(denied).id == panel_id

    {:handled, selected} = MingaEditor.Input.GitStatus.handle_key(denied, ?j, 0)
    {:handled, opened} = MingaEditor.Input.GitStatus.handle_key(selected, ?o, 0)
    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == target_path
    assert SidebarWorkflow.git_status_panel(opened) == nil

    returned = GuiActionHandler.dispatch(opened, {:select_tab, previous_tab_id})
    assert Minga.Buffer.file_path(returned.workspace.buffers.active) == previous_path
    assert returned.workspace.keymap_scope == :editor
    assert SidebarWorkflow.git_status_panel(returned) == nil

    target_tab_id = opened.shell_runtime.state.tab_bar.active_id

    focused =
      returned
      |> SidebarWorkflow.replace_git_status(
        GitStatusPanel.new(%{git_root: root, entries: [entry]})
      )
      |> GuiActionHandler.dispatch({:sidebar_action, "git_status", "git_status", "activate"})

    offered_id = SidebarWorkflow.git_status_panel(focused).id
    switched = GuiActionHandler.dispatch(focused, {:select_tab, target_tab_id})
    closed = GuiActionHandler.dispatch(switched, {:git_open_file, offered_id, entry.path, 1})
    assert SidebarWorkflow.git_status_panel(closed) == nil

    restored = GuiActionHandler.dispatch(closed, {:select_tab, previous_tab_id})
    assert Minga.Buffer.file_path(restored.workspace.buffers.active) == previous_path
    assert restored.workspace.keymap_scope == :editor
  end

  @tag :tmp_dir
  test "native GUI file tree sidebar actions use the registered FileTree action handler", %{
    sidebar_registry: table,
    tmp_dir: tmp_dir
  } do
    assert :ok = FileTreeFeature.sync_sidebar(%FileTreeState{}, table)

    state = base_state(table)

    file_tree =
      %FileTreeState{}
      |> FileTreeState.open(ProjectFileTree.new(tmp_dir) |> ProjectFileTree.put_entries([]), nil)
      |> FileTreeState.hide()

    state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

    opened =
      GuiActionHandler.dispatch(state, {:sidebar_action, "file_tree", "file_tree", "toggle"})

    assert FileTreeState.tree(opened.workspace.file_tree) != nil
    assert FileTreeState.focused?(opened.workspace.file_tree)
    assert SidebarWorkflow.active_id(opened) == "file_tree"
    assert %{visible?: true, focused?: true} = Sidebar.get(table, "file_tree")

    assert %{active_id: "file_tree", sidebars: [%{visible?: true, focused?: true}]} =
             SidebarsBuilder.build(Context.from_editor_state(opened))

    focused =
      GuiActionHandler.dispatch(
        %{opened | workspace: %{opened.workspace | keymap_scope: :editor}},
        {:sidebar_action, "file_tree", "file_tree", "activate"}
      )

    assert FileTreeState.focused?(focused.workspace.file_tree)
    assert focused.workspace.keymap_scope == :file_tree
    assert SidebarWorkflow.active_id(focused) == "file_tree"

    hidden =
      GuiActionHandler.dispatch(focused, {:sidebar_action, "file_tree", "file_tree", "toggle"})

    # Toggling off now hides the sidebar without tearing down the tree (#2626):
    # the data stays loaded so re-showing is a pure layout change, but the
    # sidebar is no longer visible/focused and its contribution is deregistered.
    hidden_state = hidden.workspace.file_tree
    assert FileTreeState.tree(hidden_state) != nil
    refute FileTreeState.visible?(hidden_state)
    refute FileTreeState.focused?(hidden_state)
    assert SidebarWorkflow.active_id(hidden) == nil
    assert %{visible?: false, focused?: false} = Sidebar.get(table, "file_tree")

    assert %{active_id: "", sidebars: [%{visible?: false, focused?: false}]} =
             SidebarsBuilder.build(Context.from_editor_state(hidden))
  end

  @tag :tmp_dir
  test "stale and unknown file-tree identities cannot move the current selection", %{
    sidebar_registry: table,
    tmp_dir: tmp_dir
  } do
    entries = [
      %{
        name: "a.ex",
        path: Path.join(tmp_dir, "a.ex"),
        dir?: false,
        depth: 0,
        last_child?: false,
        guides: []
      },
      %{
        name: "b.ex",
        path: Path.join(tmp_dir, "b.ex"),
        dir?: false,
        depth: 0,
        last_child?: true,
        guides: []
      }
    ]

    file_tree =
      %FileTreeState{}
      |> FileTreeState.open(
        ProjectFileTree.new(tmp_dir) |> ProjectFileTree.put_entries(entries),
        nil
      )

    generation = FileTreeState.presentation_generation(file_tree)
    state = base_state(table)
    state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

    stale =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :file_tree,
          intent: :primary,
          generation: generation + 1,
          item_id: Path.expand(Path.join(tmp_dir, "b.ex"))
        }
      )

    assert FileTreeState.tree(stale.workspace.file_tree).cursor == 0
    assert stale.render.render_correlation.keyframe_pending?

    unknown =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :file_tree,
          intent: :primary,
          generation: generation,
          item_id: "missing-row"
        }
      )

    assert FileTreeState.tree(unknown.workspace.file_tree).cursor == 0
    assert unknown.render.render_correlation.keyframe_pending?

    # Toggling a named file is a no-op, not an implicit selection or open.
    resolved =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :file_tree,
          intent: :toggle,
          generation: generation,
          item_id: Path.expand(Path.join(tmp_dir, "b.ex"))
        }
      )

    assert FileTreeState.tree(resolved.workspace.file_tree).cursor == 0
  end

  test "stale Git sidebar actions cannot open an unavailable surface", %{sidebar_registry: table} do
    state = base_state(table)

    toggled = GuiActionHandler.dispatch(state, {:toggle_panel, 2})

    assert toggled == state

    activated =
      GuiActionHandler.dispatch(state, {:sidebar_action, "git_status", "git_status", "activate"})

    assert activated == state
  end

  test "extension panel actions route semantic registry entries before legacy extensions", %{
    sidebar_registry: table,
    semantic_registry: semantic_table
  } do
    :ok =
      SemanticUIRegistry.register(semantic_table, {:bundle, :gui_action_test}, %{
        id: "gui-action-test",
        surface: :dashboard_section,
        payload: [%Text{text: "GUI action test"}],
        actions: [
          %{
            id: "choose_register",
            label: "Choose register",
            editor_action: {:select_register, "g"}
          }
        ]
      })

    state = base_state(table, agent_semantic_ui_registry: semantic_table)

    new_state =
      GuiActionHandler.dispatch(
        state,
        {:extension_panel_action, "bundle:gui_action_test", "choose_register", %{source: :mouse}}
      )

    assert Editing.active_register(new_state) == "g"
  end

  test "extension panel actions report unavailable extensions", %{sidebar_registry: table} do
    state = base_state(table)

    log =
      capture_log(fn ->
        new_state =
          GuiActionHandler.dispatch(
            state,
            {:extension_panel_action, "missing_extension_for_gui_action", :refresh, %{}}
          )

        assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(new_state) ==
                 "Extension panel action unavailable"
      end)

    assert log =~ "Extension panel action ignored"
    assert log =~ "missing_extension_for_gui_action/refresh"
  end

  test "font size actions mark retained window state reset-pending", %{sidebar_registry: table} do
    state = table |> base_state() |> clear_window_reset_pending()

    new_state = GuiActionHandler.dispatch(state, {:font_size_adjust, :increase})

    assert new_state.appearance.font_size_override != nil

    assert Enum.all?(Map.values(new_state.workspace.windows.map), fn %Window{} = window ->
             match?(%MingaEditor.Window.RenderCache{}, window.render_cache)
           end)
  end

  test "font size reset clears override and marks retained state reset-pending", %{
    sidebar_registry: table
  } do
    state =
      table
      |> base_state()
      |> clear_window_reset_pending()
      |> Map.put(:font_size_override, 18)

    new_state = GuiActionHandler.dispatch(state, {:font_size_adjust, :reset})

    assert new_state.appearance.font_size_override == nil

    assert Enum.all?(Map.values(new_state.workspace.windows.map), fn %Window{} = window ->
             match?(%MingaEditor.Window.RenderCache{}, window.render_cache)
           end)
  end

  test "native GUI sidebar actions route to extension-owned sidebars", %{sidebar_registry: table} do
    source = {:extension, :gui_action_test}
    :ok = CodeLease.activate_source(source, [SidebarActionProbe])

    on_exit(fn ->
      {:ok, token} = CodeLease.quiesce_source(source)
      CodeLease.complete_unload(token)
    end)

    assert :ok =
             Sidebar.register(table, source, %{
               id: "outline",
               display_name: "Outline",
               action_handler: {SidebarActionProbe, :publish_notice}
             })

    state = base_state(table)

    new_state =
      GuiActionHandler.dispatch(state, {:sidebar_action, "outline", "generic_tree", "activate"})

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(new_state) ==
             "activate:generic_tree"
  end

  test "unknown sidebar action is reported instead of silently ignored", %{
    sidebar_registry: table
  } do
    state = base_state(table)

    log =
      capture_log(fn ->
        new_state =
          GuiActionHandler.dispatch(state, {:sidebar_action, "custom", "custom_kind", "toggle"})

        assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(new_state) ==
                 "Unsupported sidebar action: custom_kind/toggle"
      end)

    assert log =~ "Ignored sidebar action"
    assert log =~ "custom_kind"
  end

  test "command-opened observatory replaces stale active sidebar id", %{sidebar_registry: table} do
    state = base_state(table)

    frontend =
      FrontendState.accept_capabilities(
        state.frontend,
        %Capabilities{frontend_type: :native_gui, semantic_ui: true}
      )

    file_tree = state.workspace.file_tree |> FileTreeState.loading() |> FileTreeState.focus()

    workspace =
      state.workspace
      |> SessionState.set_file_tree(file_tree)
      |> SessionState.set_keymap_scope(:file_tree)

    state =
      %{state | frontend: frontend, workspace: workspace}
      |> SidebarWorkflow.select("git_status")

    new_state = Commands.execute(state, :toggle_beam_observatory)

    assert SidebarWorkflow.active_id(new_state) == "observatory"
    assert SidebarWorkflow.observatory_visible?(new_state)
    refute FileTreeState.focused?(new_state.workspace.file_tree)
    assert new_state.workspace.keymap_scope == :editor
  end

  test "observatory inspect is a no-op when the active shell has no observatory state", %{
    sidebar_registry: table
  } do
    entry = %Entry{
      id: :fake,
      source: :config,
      module: MingaEditor.Test.FakeShell,
      display_name: "Fake",
      description: "Fake shell",
      capabilities: [:gui],
      generation: 1
    }

    state = %{base_state(table) | shell_runtime: Runtime.new(entry, %{})}

    assert GuiActionHandler.dispatch(state, {:observatory_inspect, "<0.1.0>"}) == state
  end

  test "float_popup_dismiss clears a visible observatory inspection float (#2338)", %{
    sidebar_registry: table
  } do
    # The observatory inspection is the higher-priority float source
    # (FloatPopupBuilder checks it first), so dismissing the float clears it back
    # to nil, the same effect inspect_process(state, "") produces.
    inspection = %MingaEditor.Observatory.Inspection{
      visible: true,
      title: "Process <0.1.0>",
      lines: ["Class: worker"],
      width: 82,
      height: 10
    }

    state = base_state(table) |> SidebarWorkflow.inspect_observatory(inspection)

    new_state = GuiActionHandler.dispatch(state, :float_popup_dismiss)

    assert new_state |> SidebarWorkflow.observatory() |> Observatory.inspection() == nil
  end

  test "float_popup_dismiss closes the open :float popup window (#2338)", %{
    sidebar_registry: table
  } do
    # A window carrying a :float popup rule is the second float source; dismissing
    # the float removes that window from the workspace, the same effect the popup
    # lifecycle close produces (and the keyboard quit key reaches).
    state = base_state(table)
    main_id = state.workspace.windows.active
    popup_id = state.workspace.windows.next_id

    {:ok, popup_buf} = Minga.Buffer.Process.start_link(content: "help")

    popup_window =
      %Window{
        Window.new(popup_id, popup_buf, 10, 40)
        | popup_meta: PopupActive.new(Rule.new("*Help*", display: :float), main_id)
      }

    state =
      %{
        state
        | workspace:
            MingaEditor.Session.State.set_windows(
              state.workspace,
              then(state.workspace.windows, fn windows ->
                %{
                  windows
                  | map: Map.put(windows.map, popup_id, popup_window),
                    active: popup_id,
                    next_id: popup_id + 1
                }
              end)
            )
      }

    assert Map.has_key?(state.workspace.windows.map, popup_id)

    new_state = GuiActionHandler.dispatch(state, :float_popup_dismiss)

    refute Map.has_key?(new_state.workspace.windows.map, popup_id)
  end

  test "float_popup_dismiss is a no-op when no float popup is visible (#2338)", %{
    sidebar_registry: table
  } do
    state = base_state(table)

    assert GuiActionHandler.dispatch(state, :float_popup_dismiss) == state
  end

  test "power thermal gui action updates resource pressure and broadcasts the event", %{
    sidebar_registry: table
  } do
    registry = power_thermal_events_registry()
    start_supervised!({Events, name: registry})
    Events.subscribe(:power_thermal_state_changed, registry: registry)

    state = base_state(table)

    state = %{
      state
      | extension_surfaces:
          ExtensionSurfaces.install_events_registry(state.extension_surfaces, registry)
    }

    assert {:ok, {:power_thermal_state, true, {:unknown, 255}}} =
             ProtocolGUI.decode_gui_action(0x47, <<1, 255>>)

    new_state = GuiActionHandler.dispatch(state, {:power_thermal_state, true, {:unknown, 255}})

    assert new_state.frontend.resource_pressure ==
             ResourcePressure.update(ResourcePressure.new(), true, {:unknown, 255})

    assert_receive {:minga_event, :power_thermal_state_changed,
                    %Events.PowerThermalStateEvent{
                      low_power?: true,
                      thermal_state: {:unknown, 255}
                    }}
  end

  describe "agent chat pin intents (#2654)" do
    alias MingaEditor.Agent.UIState

    test "chat_scrolled_away_from_bottom unpins without moving the offset", %{
      sidebar_registry: table
    } do
      # Seed a pinned scroll that sits at a concrete offset so the test can prove
      # the offset a round-trip frontend relies on is left untouched.
      seeded =
        base_state(table)
        |> then(fn state ->
          MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
            state,
            (fn ui ->
               %{
                 ui
                 | panel: %{
                     ui.panel
                     | scroll: Minga.Editing.set_pinned(Minga.Editing.Scroll.new(5), true)
                   }
               }
             end).(state.workspace.agent_ui)
          )
        end)

      assert seeded.workspace.agent_ui.panel.scroll.pinned == true

      scrolled = GuiActionHandler.dispatch(seeded, :chat_scrolled_away_from_bottom)
      scroll = scrolled.workspace.agent_ui.panel.scroll

      assert scroll.pinned == false
      assert scroll.offset == 5
    end

    test "chat_returned_to_bottom re-pins without moving the offset", %{
      sidebar_registry: table
    } do
      seeded =
        base_state(table)
        |> then(fn state ->
          MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
            state,
            (fn ui -> %{ui | panel: %{ui.panel | scroll: Minga.Editing.Scroll.new(9)}} end).(
              state.workspace.agent_ui
            )
          )
        end)

      assert seeded.workspace.agent_ui.panel.scroll.pinned == false

      returned = GuiActionHandler.dispatch(seeded, :chat_returned_to_bottom)
      scroll = returned.workspace.agent_ui.panel.scroll

      assert scroll.pinned == true
      assert scroll.offset == 9
    end

    test "UIState.set_pinned toggles the pin flag without touching the offset" do
      state = UIState.new()
      unpinned = %{state | panel: %{state.panel | scroll: Minga.Editing.Scroll.new(3)}}

      assert UIState.set_pinned(unpinned, true).panel.scroll == %{
               unpinned.panel.scroll
               | pinned: true
             }

      assert UIState.set_pinned(unpinned, true).panel.scroll.offset == 3
    end
  end

  @tag :tmp_dir
  test "GUI workspace close, rename, and icon actions persist their durable transitions", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    state = base_state(table)
    initial_tab_bar = state.shell_runtime.state.tab_bar || TabBar.new(Tab.new_file(1, "file.ex"))
    {tab_bar, workspace} = TabBar.add_workspace(initial_tab_bar, "Agent")
    workspace = Workspace.with_project_root(workspace, root)
    tab_bar = TabBar.accept_workspace(tab_bar, workspace)
    state = WorkspaceWorkflow.install_tab_bar(state, tab_bar)
    path = WorkspacePersistence.path_for(root, workspace.id)
    assert :ok = WorkspacePersistence.write(workspace, root)
    assert File.exists?(path)

    renamed = GuiActionHandler.dispatch(state, {:workspace_rename, workspace.id, "Renamed"})
    assert {:ok, persisted} = WorkspacePersistence.read(path, root)
    assert persisted.label == "Renamed"

    assert TabBar.get_workspace(renamed.shell_runtime.state.tab_bar, workspace.id).label ==
             "Renamed"

    reiconed = GuiActionHandler.dispatch(renamed, {:workspace_set_icon, workspace.id, "sparkles"})
    assert {:ok, persisted} = WorkspacePersistence.read(path, root)
    assert persisted.icon == "sparkles"

    assert TabBar.get_workspace(reiconed.shell_runtime.state.tab_bar, workspace.id).icon ==
             "sparkles"

    closed = GuiActionHandler.dispatch(reiconed, {:workspace_close, workspace.id})
    refute File.exists?(path)
    refute TabBar.get_workspace(closed.shell_runtime.state.tab_bar, workspace.id)
  end

  @tag :tmp_dir
  test "GUI persistence errors are logged without rolling back visible state", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    invalid_root = Path.join(root, "missing")
    state = base_state(table)
    initial_tab_bar = state.shell_runtime.state.tab_bar || TabBar.new(Tab.new_file(1, "file.ex"))
    {tab_bar, workspace} = TabBar.add_workspace(initial_tab_bar, "Agent")
    workspace = Workspace.with_project_root(workspace, invalid_root)
    tab_bar = TabBar.accept_workspace(tab_bar, workspace)

    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        Runtime.state(state.shell_runtime),
        tab_bar
      )

    state = %{
      state
      | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }

    parent = self()

    log =
      capture_log(fn ->
        result = GuiActionHandler.dispatch(state, {:workspace_rename, workspace.id, "Visible"})
        send(parent, {:gui_persistence_result, result})
      end)

    assert_receive {:gui_persistence_result, result}

    assert TabBar.get_workspace(result.shell_runtime.state.tab_bar, workspace.id).label ==
             "Visible"

    assert log =~ "Workspace persistence write failed"
    assert log =~ "invalid_project_root"
  end

  @tag :tmp_dir
  test "named tree operations leave the unrelated selected row untouched", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    for intent <- [:rename, :delete, :duplicate, :new_file, :new_folder] do
      directory = Path.join(root, Atom.to_string(intent))
      File.mkdir_p!(directory)
      {state, target} = targeted_tree_state(table, directory)
      state = if intent == :duplicate, do: CopyFixture.install_scheduler(state), else: state
      generation = FileTreeState.presentation_generation(state.workspace.file_tree)
      selected = ProjectFileTree.selected_entry(FileTreeState.tree(state.workspace.file_tree))

      result =
        GuiActionHandler.dispatch(
          state,
          %MingaEditor.Target{
            surface: :file_tree,
            intent: intent,
            generation: generation,
            item_id: target.path
          }
        )

      result = if intent == :duplicate, do: CopyFixture.complete_copy(result), else: result

      assert ProjectFileTree.selected_entry(FileTreeState.tree(result.workspace.file_tree)).path ==
               selected.path

      assert result.workspace.buffers.active == state.workspace.buffers.active

      assert Minga.Buffer.content(result.workspace.buffers.active) ==
               Minga.Buffer.content(state.workspace.buffers.active)

      case intent do
        :rename ->
          assert FileTreeState.editing(result.workspace.file_tree).source_path == target.path

        :delete ->
          assert result.workspace.editing.mode == :delete_confirm
          assert result.workspace.editing.mode_state.path == target.path

        :duplicate ->
          assert File.read!(Path.join(directory, "target copy/inside.txt")) == "target"
          assert File.read!(Path.join(target.path, "inside.txt")) == "target"

        creation when creation in [:new_file, :new_folder] ->
          editing = FileTreeState.editing(result.workspace.file_tree)
          assert editing.parent_path == target.path
          assert editing.type == creation
      end
    end
  end

  @tag :tmp_dir
  test "header creation admits root independently of the selected nested parent", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    {state, target} = targeted_tree_state(table, root)
    tree = FileTreeState.tree(state.workspace.file_tree)
    {:ok, tree} = ProjectFileTree.select_path(tree, target.path)
    file_tree = FileTreeState.set_tree(state.workspace.file_tree, tree)
    state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}
    generation = FileTreeState.presentation_generation(file_tree)

    for intent <- [:new_file, :new_folder] do
      result =
        GuiActionHandler.dispatch(
          state,
          %MingaEditor.Target{
            surface: :file_tree,
            intent: intent,
            generation: generation,
            item_id: ""
          }
        )

      editing = FileTreeState.editing(result.workspace.file_tree)
      assert editing.parent_path == root

      assert ProjectFileTree.selected_entry(FileTreeState.tree(result.workspace.file_tree)).path ==
               target.path

      if intent == :new_folder do
        confirmed =
          GuiActionHandler.dispatch(result, {:file_tree_edit_confirm, editing.token, "at-root"})

        assert File.dir?(Path.join(root, "at-root"))
        refute File.exists?(Path.join(target.path, "at-root"))

        assert ProjectFileTree.selected_entry(FileTreeState.tree(confirmed.workspace.file_tree)).path ==
                 target.path
      end
    end
  end

  test "completion acceptance uses the named candidate instead of the highlighted candidate", %{
    sidebar_registry: table
  } do
    active = CompletionItem.from_fields(:test, %{label: "active"})
    target = CompletionItem.from_fields(:test, %{label: "target"})
    completion = Completion.new([active, target], {0, 0})
    payload = CompletionPayload.new(1, completion: completion)
    state = table |> base_state() |> ModalWorkflow.open({:completion, payload})

    result =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :completion,
          intent: :accept,
          generation: CompletionPayload.presentation_generation(payload),
          item_id: CompletionItem.wire_id(target)
        }
      )

    assert Minga.Buffer.content(result.workspace.buffers.active) =~ "target"
    refute Minga.Buffer.content(result.workspace.buffers.active) =~ "active"
    assert ModalWorkflow.completion(result) == nil
  end

  test "command completion accepts a named nonselected label and invalidates the old offer", %{
    sidebar_registry: table
  } do
    state = command_target_state(base_state(table))
    payload = ModalWorkflow.command_completion(state)
    target = Enum.at(payload.candidates, 1)
    assert target

    result =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :command_completion,
          intent: :accept,
          generation: payload.generation,
          item_id: target.label
        }
      )

    assert result.workspace.editing.mode_state.input == target.label

    assert Minga.Buffer.content(result.workspace.buffers.active) ==
             Minga.Buffer.content(state.workspace.buffers.active)

    assert ModalWorkflow.command_completion(result).generation != payload.generation
  end

  @tag :tmp_dir
  test "timeline navigation opens the named path, independently of the active buffer", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    state = base_state(table)
    path = Path.join(root, "named.ex")
    File.write!(path, "named document")

    timeline =
      MingaEditor.Agent.EditTimeline.record_edit(
        MingaEditor.Agent.EditTimeline.new(),
        %FileChange{
          path: path,
          before_content: "before",
          after_content: "after",
          tool_call_id: "tool",
          tool_name: "edit"
        }
      )

    [entry] = MingaEditor.Agent.EditTimeline.entries_for(timeline, path)
    ui = MingaEditor.Agent.UIState.replace_edit_timeline(state.workspace.agent_ui, timeline)
    state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
    original = Minga.Buffer.content(state.workspace.buffers.active)

    result =
      GuiActionHandler.dispatch(
        state,
        %MingaEditor.Target{
          surface: :timeline,
          intent: :navigate,
          generation: timeline.generation,
          item_id: MingaEditor.Agent.EditTimeline.entry_id(path, entry)
        }
      )

    assert Minga.Buffer.file_path(result.workspace.buffers.active) == path

    assert MingaEditor.Agent.EditTimeline.viewing_index(
             result.workspace.agent_ui.view.edit_timeline,
             path
           ) == entry.index

    assert Minga.Buffer.content(state.workspace.buffers.active) == original
    assert File.read!(path) == "named document"
  end

  @tag :tmp_dir
  test "every surface rejects stale or missing identities with reason, no semantic changes, and render reset",
       %{sidebar_registry: table, tmp_dir: root} do
    state = base_state(table)
    {trees, target} = targeted_tree_state(table, root)
    tree_generation = FileTreeState.presentation_generation(trees.workspace.file_tree)
    item = CompletionItem.from_fields(:test, %{label: "candidate"})
    completion = Completion.new([item], {0, 0})
    payload = CompletionPayload.new(1, completion: completion)
    completions = ModalWorkflow.open(state, {:completion, payload})
    commands = command_target_state(state)
    command_payload = ModalWorkflow.command_completion(commands)

    picker_state =
      %MingaEditor.State.Picker{
        picker:
          MingaEditor.UI.Picker.new([%MingaEditor.UI.Picker.Item{id: :named, label: "Named"}])
      }
      |> MingaEditor.State.Picker.begin_query_session()

    pickers =
      ModalWorkflow.open(
        state,
        {:picker, MingaEditor.State.ModalOverlay.Picker.new(picker_state)}
      )

    [{picker_id, _, _}] = picker_state.activation_offer.items

    timeline =
      MingaEditor.Agent.EditTimeline.record_edit(
        MingaEditor.Agent.EditTimeline.new(),
        %FileChange{
          path: target.path,
          before_content: "old",
          after_content: "new",
          tool_call_id: "tool",
          tool_name: "edit"
        }
      )

    [entry] = MingaEditor.Agent.EditTimeline.entries_for(timeline, target.path)

    timelines =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        state,
        MingaEditor.Agent.UIState.replace_edit_timeline(state.workspace.agent_ui, timeline)
      )

    window = state.workspace.windows.map[1]

    drop =
      MingaEditor.FileTree.DropIntent.new(
        source_paths: [],
        target_index: 999,
        target_id: target.path,
        target_path_hash: :erlang.phash2(Path.expand(target.path), 0xFFFFFFFF),
        target_path: target.path,
        target_dir?: true,
        modifiers: 0,
        generation: tree_generation + 1
      )

    cases = [
      {state, {:close_tab, 999}, :tab, :not_found},
      {state, {:focus_window, 1, window.accessibility_generation + 1}, :window,
       :stale_generation},
      {state, {:scroll_to_line, 1, window.accessibility_generation + 1, 2}, :window,
       :stale_generation},
      {state, {:fold_toggle_at_line, 1, window.accessibility_generation + 1, 0}, :window,
       :stale_generation},
      {completions,
       %MingaEditor.Target{
         surface: :completion,
         intent: :accept,
         generation: CompletionPayload.presentation_generation(payload) + 1,
         item_id: CompletionItem.wire_id(item)
       }, :completion, :stale_generation},
      {pickers,
       %MingaEditor.Target{
         surface: :picker,
         intent: :activate_item,
         generation: picker_state.activation_offer.generation + 1,
         item_id: <<picker_id::32>>
       }, :picker, :stale_generation},
      {trees,
       %MingaEditor.Target{
         surface: :file_tree,
         intent: :delete,
         generation: tree_generation + 1,
         item_id: target.path
       }, :file_tree, :stale_generation},
      {trees, {:file_tree_drop, drop}, :file_tree, :stale_generation},
      {commands,
       %MingaEditor.Target{
         surface: :command_completion,
         intent: :accept,
         generation: command_payload.generation + 1,
         item_id: hd(command_payload.candidates).label
       }, :command_completion, :stale_generation},
      {timelines,
       %MingaEditor.Target{
         surface: :timeline,
         intent: :navigate,
         generation: timeline.generation + 1,
         item_id: MingaEditor.Agent.EditTimeline.entry_id(target.path, entry)
       }, :timeline, :stale_generation},
      {trees,
       %MingaEditor.Target{
         surface: :file_tree,
         intent: :delete,
         generation: tree_generation,
         item_id: ""
       }, :file_tree, :target_mismatch}
    ]

    for {snapshot, action, surface, reason} <- cases do
      log =
        capture_log(fn ->
          result = GuiActionHandler.dispatch(snapshot, action)
          assert Map.delete(result, :render) == Map.delete(snapshot, :render)
          assert result.render.render_correlation.keyframe_pending?

          assert Minga.Buffer.content(result.workspace.buffers.active) ==
                   Minga.Buffer.content(snapshot.workspace.buffers.active)
        end)

      assert log =~ "surface=#{surface}"
      assert log =~ "generation="
      assert log =~ "id="
      assert log =~ "reason=#{reason}"
    end
  end

  @tag :tmp_dir
  test "nonactive window scroll modifies only the named window and retains focus", %{
    sidebar_registry: table,
    tmp_dir: _root
  } do
    state = base_state(table)
    target = Window.new(2, state.workspace.buffers.active, 24, 80)
    windows = %{state.workspace.windows | map: Map.put(state.workspace.windows.map, 2, target)}
    state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

    result =
      GuiActionHandler.dispatch(
        state,
        {:scroll_to_line, target.id, target.accessibility_generation, 2}
      )

    assert result.workspace.windows.active == state.workspace.windows.active
    assert result.workspace.windows.map[1] == state.workspace.windows.map[1]
    assert result.workspace.windows.map[2].viewport.top == 2
  end

  defp command_target_state(state) do
    workspace =
      SessionState.transition_mode(state.workspace, :command, Minga.Mode.CommandState.new("e"))

    %{state | workspace: workspace} |> MingaEditor.KeyDispatch.refresh_command_completion()
  end

  defp targeted_tree_state(table, root) do
    target_path = Path.join(root, "target")
    File.mkdir_p!(target_path)
    File.write!(Path.join(target_path, "inside.txt"), "target")
    File.write!(Path.join(root, "active.txt"), "active")

    active = %{
      path: Path.join(root, "active.txt"),
      name: "active.txt",
      dir?: false,
      depth: 0,
      last_child?: false,
      guides: []
    }

    target = %{
      path: target_path,
      name: "target",
      dir?: true,
      identity: Minga.Core.FileIdentity.from_stat(File.lstat!(target_path, time: :posix)),
      depth: 0,
      last_child?: true,
      guides: []
    }

    tree =
      root
      |> ProjectFileTree.new()
      |> ProjectFileTree.expand_path(target_path)
      |> ProjectFileTree.put_entries([active, target])

    file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)
    state = base_state(table)
    {%{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}, target}
  end

  @tag :tmp_dir
  test "named primary and split opens navigate to the resolved file", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    for intent <- [:primary, :open_in_split] do
      state = base_state(table)
      first_path = Path.join(root, "#{intent}-active.txt")
      target_path = Path.join(root, "#{intent}-named.txt")
      File.write!(first_path, "active")
      File.write!(target_path, "named")

      entries = [
        %{
          path: first_path,
          name: Path.basename(first_path),
          dir?: false,
          depth: 0,
          last_child?: false,
          guides: []
        },
        %{
          path: target_path,
          name: Path.basename(target_path),
          dir?: false,
          depth: 0,
          last_child?: true,
          guides: []
        }
      ]

      tree = ProjectFileTree.new(root) |> ProjectFileTree.put_entries(entries)
      file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)
      state = %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}

      result =
        GuiActionHandler.dispatch(
          state,
          %MingaEditor.Target{
            surface: :file_tree,
            intent: intent,
            generation: file_tree.presentation_generation,
            item_id: target_path
          }
        )

      assert Minga.Buffer.file_path(result.workspace.buffers.active) == target_path
      assert Minga.Buffer.content(result.workspace.buffers.active) == "named"

      assert Minga.Buffer.content(state.workspace.buffers.active) ==
               "line one\nline two\nline three"

      assert FileTreeState.tree(result.workspace.file_tree).cursor ==
               if(intent == :primary, do: 1, else: 0)

      if intent == :open_in_split, do: assert(map_size(result.workspace.windows.map) == 2)
    end
  end

  test "nonactive gutter folding changes the named pane without changing focus", %{
    sidebar_registry: table
  } do
    state = base_state(table)

    target =
      Window.new(2, state.workspace.buffers.active, 24, 80)
      |> Window.set_extension_fold_ranges([Minga.Editing.Fold.Range.new!(0, 2)], [])

    windows = %{state.workspace.windows | map: Map.put(state.workspace.windows.map, 2, target)}
    state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

    result =
      GuiActionHandler.dispatch(
        state,
        {:fold_toggle_at_line, 2, target.accessibility_generation, 0}
      )

    assert result.workspace.windows.active == 1
    assert result.workspace.windows.map[1] == state.workspace.windows.map[1]
    assert MingaEditor.FoldMap.fold_at(result.workspace.windows.map[2].fold_map, 0) != :none
    assert result.workspace.buffers.active == state.workspace.buffers.active
  end

  @tag :tmp_dir
  test "drop uses its named destination even when the frontend index names another row", %{
    sidebar_registry: table,
    tmp_dir: root
  } do
    project_root = Path.join(root, "project")
    {state, target} = targeted_tree_state(table, project_root)
    state = CopyFixture.install_scheduler(state)
    source_root = Path.join(root, "external")
    File.mkdir_p!(source_root)
    source = Path.join(source_root, "copy.txt")
    File.write!(source, "external")
    generation = FileTreeState.presentation_generation(state.workspace.file_tree)

    intent =
      MingaEditor.FileTree.DropIntent.new(
        source_paths: [source],
        target_index: 0,
        target_id: target.path,
        target_path_hash: :erlang.phash2(Path.expand(target.path), 0xFFFFFFFF),
        target_path: target.path,
        target_dir?: true,
        modifiers: 0,
        generation: generation
      )

    result =
      state
      |> GuiActionHandler.dispatch({:file_tree_drop, intent})
      |> CopyFixture.complete_copy()

    assert File.read!(Path.join(target.path, "copy.txt")) == "external"
    assert FileTreeState.tree(result.workspace.file_tree).cursor == 0
    assert result.workspace.buffers.active == state.workspace.buffers.active
    refute File.exists?(Path.join(project_root, "copy.txt"))
  end

  defp base_state(sidebar_registry, opts \\ []) do
    opts = Keyword.put(opts, :sidebar_registry, sidebar_registry)
    state = TestHelpers.base_state(opts)

    case Keyword.fetch(opts, :agent_semantic_ui_registry) do
      {:ok, registry} ->
        %{
          state
          | extension_surfaces:
              MingaEditor.State.ExtensionSurfaces.install_agent_semantic_ui_registry(
                state.extension_surfaces,
                registry
              )
        }

      :error ->
        state
    end
  end

  defp cua_state(sidebar_registry) do
    state = base_state(sidebar_registry, backend: :gui)
    %{state | interaction: MingaEditor.State.Interaction.new(editing_model: :cua)}
  end

  defp clear_window_reset_pending(state), do: state

  defp renderer_probe(owner) do
    receive do
      {:"$gen_cast", {:recover, :keyframe, submission, _seq, _pushed_at}} ->
        {intent, _, _} = MingaEditor.Renderer.Submission.materialize(submission, %{}, %{})
        send(owner, {:renderer_reset, intent})
        renderer_probe(owner)
    end
  end

  defp power_thermal_events_registry do
    :"power_thermal_events_#{System.unique_integer([:positive])}"
  end
end

defmodule MingaEditor.Handlers.GuiActionHandlerPublicTargetTest do
  use ExUnit.Case, async: true
  use Minga.Test.EditorCase

  @moduletag :tmp_dir

  for operation <- [
        :tab_pin,
        :tab_unpin,
        :tab_move_left,
        :tab_move_right,
        :tab_reorder,
        :tab_copy_path,
        :close_tab,
        :select_tab
      ] do
    @operation operation
    test "#{operation} names the inactive tab rather than the current one", %{tmp_dir: root} do
      first_path = Path.join(root, "first.txt")
      target_path = Path.join(root, "target.txt")
      active_path = Path.join(root, "active.txt")
      File.write!(first_path, "first")
      File.write!(target_path, "target")
      File.write!(active_path, "active")
      ctx = start_editor("first", file_path: first_path)
      assert :ok = MingaEditor.open_file(ctx.editor, target_path)
      assert :ok = MingaEditor.open_file(ctx.editor, active_path)
      workspace = active_workspace_id(ctx)
      tabs = visible_file_tabs(ctx, workspace)
      target = Enum.find(tabs, &(&1.label == "target.txt"))
      assert target
      active = active_buffer(ctx)
      before = Enum.map(tabs, & &1.id)

      if @operation == :tab_unpin do
        send_gui_action(ctx, {:tab_pin, target.id})
        assert Enum.find(visible_file_tabs(ctx, workspace), &(&1.id == target.id)).pinned?
      end

      action =
        if @operation == :tab_reorder,
          do: {:tab_reorder, target.id, 0},
          else: {@operation, target.id}

      send_gui_action(ctx, action)
      after_tabs = visible_file_tabs(ctx, workspace)
      named = Enum.find(after_tabs, &(&1.id == target.id))

      case @operation do
        :tab_pin ->
          assert named.pinned?

        :tab_unpin ->
          refute named.pinned?

        :tab_move_left ->
          assert Enum.find_index(after_tabs, &(&1.id == target.id)) ==
                   Enum.find_index(tabs, &(&1.id == target.id)) - 1

        :tab_move_right ->
          assert Enum.find_index(after_tabs, &(&1.id == target.id)) ==
                   Enum.find_index(tabs, &(&1.id == target.id)) + 1

        :tab_reorder ->
          assert hd(after_tabs).id == target.id

        :tab_copy_path ->
          assert notice_message(ctx) == "Copied #{target_path}"

        :close_tab ->
          refute named

        :select_tab ->
          assert active_content(ctx) == "target"
      end

      unless @operation == :select_tab do
        assert active_buffer(ctx) == active
        assert active_content(ctx) == "active"
      end

      if @operation in [:tab_copy_path, :select_tab],
        do: assert(Enum.map(after_tabs, & &1.id) == before)

      assert buffer_content(ctx) == "first"
      assert File.read!(target_path) == "target"
    end
  end

  test "typing between render and command acceptance rejects the old identity without replacing input" do
    ctx = start_editor("unchanged")
    send_keys_sync(ctx, ":e")
    offered = MingaEditor.MinibufferData.from_state(editor_state(ctx))
    candidate = hd(offered.candidates)
    send_keys_sync(ctx, "d")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send_gui_action(
          ctx,
          %MingaEditor.Target{
            surface: :command_completion,
            intent: :accept,
            generation: offered.generation,
            item_id: candidate.label
          }
        )
      end)

    assert minibuffer(ctx) == ":ed"
    assert buffer_content(ctx) == "unchanged"
    assert log =~ "surface=command_completion"
    assert log =~ "reason=stale_generation"
  end

  test "picker activates the named unhighlighted buffer through the editor", %{tmp_dir: root} do
    first_path = Path.join(root, "first.txt")
    target_path = Path.join(root, "named.txt")
    File.write!(first_path, "first buffer")
    File.write!(target_path, "named buffer")
    ctx = start_editor("first buffer", file_path: first_path)
    send_ex_sync(ctx, "e #{target_path}")
    send_gui_action(ctx, {:execute_command, "buffer_list"})
    await_picker_fetch(ctx)
    payload = modal_picker!(ctx)
    offer = payload.picker_ui.activation_offer

    {id, _index, item} =
      Enum.find(offer.items, fn {_id, _index, item} -> item.id == {:file, target_path} end)

    assert item

    send_gui_action(
      ctx,
      %MingaEditor.Target{
        surface: :picker,
        intent: :activate_item,
        generation: offer.generation,
        item_id: <<id::32>>
      }
    )

    assert active_content(ctx) == "named buffer"
    assert buffer_content(ctx) == "first buffer"
    refute picker_open?(ctx)
  end
end
