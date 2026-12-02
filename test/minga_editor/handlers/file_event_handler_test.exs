defmodule MingaEditor.Handlers.FileEventHandlerTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Language.Highlight.LineSpans
  alias Minga.Events.GitStatusEvent
  alias Minga.Git.Repo.StatusSnapshot
  alias Minga.Git.StatusEntry
  alias Minga.Project.FileRef
  alias Minga.Project.FileTree
  alias MingaEditor.EffectScheduler
  alias MingaEditor.GitStatus.Panel, as: GitStatusPanel
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Highlight.SemanticLayer
  alias MingaEditor.State.Workspace, as: WorkspaceModel
  alias MingaEditor.Session.State, as: SessionState

  import MingaEditor.RenderPipeline.TestHelpers

  describe "git_status_changed" do
    test "with an open panel projects the same nested paths and metadata as the cached read" do
      state = base_state()

      state =
        SidebarWorkflow.replace_git_status(
          state,
          GitStatusPanel.new(%{
            repo_state: :normal,
            git_root: "/tmp/repo",
            entry_base_path: "/tmp/repo/apps/myapp",
            branch: "main",
            ahead: 0,
            behind: 0,
            entries: []
          })
        )

      entry = %StatusEntry{path: "lib/foo.ex", status: :modified, staged: false}

      fields = %{
        git_root: "/tmp/repo",
        entry_base_path: "/tmp/repo/apps/myapp",
        entries: [entry],
        branch: "develop",
        ahead: 1,
        behind: 2,
        last_commit_message: "feat: previous subject",
        stash_count: 3
      }

      event = struct!(GitStatusEvent, fields)

      {new_state, effects} =
        FileEventHandler.handle(state, {:minga_event, :git_status_changed, event})

      panel = SidebarWorkflow.git_status_panel(new_state)

      assert %GitStatusPanel{
               repo_state: :normal,
               entry_base_path: "/tmp/repo/apps/myapp",
               entries: [^entry],
               branch: "develop",
               ahead: 1,
               behind: 2,
               last_commit_message: "feat: previous subject",
               stash_count: 3
             } = panel

      snapshot_panel = fields |> StatusSnapshot.new() |> GitStatusPanel.from_repo_status()
      old_panel = SidebarWorkflow.git_status_panel(state)
      refute panel.id == old_panel.id
      refute panel.commit_target_id == old_panel.commit_target_id

      identity_fields = [:id, :commit_target_id]

      assert Map.drop(GitStatusPanel.to_map(panel), identity_fields) ==
               Map.drop(GitStatusPanel.to_map(snapshot_panel), identity_fields)

      assert {:render, 16} in effects
    end

    test "background git refresh updates visible Git panel without stealing Observatory focus" do
      base = base_state()

      state =
        base
        |> SidebarWorkflow.open_observatory(nil)
        |> SidebarWorkflow.select("observatory")
        |> SidebarWorkflow.replace_git_status(
          GitStatusPanel.new(%{git_root: "/tmp/repo", entries: []})
        )

      table = state.extension_surfaces.sidebar_registry
      assert Sidebar.get(table, "observatory").focused?
      refute Sidebar.get(table, "git_status").focused?

      entry = %StatusEntry{path: "foo.ex", status: :modified, staged: false}

      event =
        {:minga_event, :git_status_changed,
         %Minga.Events.GitStatusEvent{
           git_root: "/tmp/repo",
           entries: [entry],
           branch: nil,
           ahead: 1,
           behind: 0
         }}

      {new_state, effects} = FileEventHandler.handle(state, event)

      assert SidebarWorkflow.active_id(new_state) == "observatory"

      assert %GitStatusPanel{entries: [^entry], branch: "", entry_base_path: "/tmp/repo"} =
               panel =
               SidebarWorkflow.git_status_panel(new_state)

      previous = SidebarWorkflow.git_status_panel(state)
      refute panel.id == previous.id
      assert panel.commit_target_id == previous.commit_target_id

      assert %{visible?: true, focused?: false, badge_count: 1} = Sidebar.get(table, "git_status")
      assert Sidebar.get(table, "observatory").focused?
      assert {:render, 16} in effects
    end

    test "does not create tui state during generic panel refresh" do
      state =
        base_state()
        |> SidebarWorkflow.replace_git_status(
          GitStatusPanel.new(%{
            repo_state: :normal,
            git_root: "/tmp/repo",
            branch: "main",
            ahead: 0,
            behind: 0,
            entries: []
          })
        )

      event =
        {:minga_event, :git_status_changed,
         %Minga.Events.GitStatusEvent{
           git_root: "/tmp/repo",
           entries: [%StatusEntry{path: "foo.ex", status: :modified, staged: false}],
           branch: "develop",
           ahead: 1,
           behind: 0
         }}

      {new_state, _effects} = FileEventHandler.handle(state, event)

      panel = SidebarWorkflow.git_status_panel(new_state)
      refute Map.has_key?(panel, :tui_state)
      assert ShellState.git_status_tui_state(Runtime.state(new_state.shell_runtime)) == nil
    end

    test "an update for another repository cannot replace the open Git panel" do
      panel = GitStatusPanel.new(%{git_root: "/tmp/repo", branch: "main"})
      state = SidebarWorkflow.replace_git_status(base_state(), panel)
      installed_panel = SidebarWorkflow.git_status_panel(state)

      event = %GitStatusEvent{
        git_root: "/tmp/other",
        entries: [%StatusEntry{path: "foreign.ex", status: :modified, staged: false}],
        branch: "foreign",
        ahead: 1,
        behind: 0
      }

      {new_state, []} = FileEventHandler.handle(state, {:minga_event, :git_status_changed, event})
      assert SidebarWorkflow.git_status_panel(new_state) == installed_panel
    end

    test "without git panel or file tree open is a no-op" do
      state = base_state()

      event =
        {:minga_event, :git_status_changed,
         %Minga.Events.GitStatusEvent{
           git_root: "/tmp/repo",
           entries: [],
           branch: "main",
           ahead: 0,
           behind: 0
         }}

      {new_state, effects} = FileEventHandler.handle(state, event)
      assert new_state == state
      assert effects == []
    end

    test "without git panel open refreshes file tree badges from the event", %{tmp_dir: tmp_dir} do
      file_path = Path.join(tmp_dir, "alpha.ex")
      File.write!(file_path, "")
      state = state_with_tree(tmp_dir)

      event =
        {:minga_event, :git_status_changed,
         %Minga.Events.GitStatusEvent{
           git_root: tmp_dir,
           entries: [%StatusEntry{path: "alpha.ex", status: :modified, staged: false}],
           branch: "main",
           ahead: 0,
           behind: 0
         }}

      {new_state, effects} = FileEventHandler.handle(state, event)

      assert tree(new_state).git_status[file_path] == :modified
      assert {:render, 16} in effects
    end
  end

  describe "file tree freshness" do
    @describetag :tmp_dir

    test "file change under the tree root starts one correlated debounce at its origin", %{
      tmp_dir: tmp_dir
    } do
      state = state_with_tree(tmp_dir)
      changed_path = Path.join(tmp_dir, "created.ex")

      {scheduled, effects} = FileEventHandler.handle(state, {:file_changed_on_disk, changed_path})
      {:debounced, token, 0} = ft(scheduled).refresh.phase

      {repeated, repeated_effects} =
        FileEventHandler.handle(scheduled, {:file_changed_on_disk, changed_path})

      assert is_reference(token)
      assert ft(repeated).refresh.phase == {:debounced, token, 0}
      assert effects == []
      assert repeated_effects == []
    end

    test "file change outside the tree root does not refresh", %{tmp_dir: tmp_dir} do
      state = state_with_tree(tmp_dir)
      outside_path = Path.join(tmp_dir <> "_sibling", "created.ex")

      {_state, effects} = FileEventHandler.handle(state, {:file_changed_on_disk, outside_path})

      assert effects == []
    end

    test "file_written under the tree root schedules a debounced refresh", %{tmp_dir: tmp_dir} do
      state = state_with_tree(tmp_dir)
      changed_path = Path.join(tmp_dir, "created_by_agent.ex")

      {scheduled, effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :file_written,
          %Minga.Events.FileWrittenEvent{path: changed_path, change_type: :created}
        })

      assert match?({:debounced, token, 0} when is_reference(token), ft(scheduled).refresh.phase)
      assert effects == []
    end

    test "file_written outside the tree root does not refresh", %{tmp_dir: tmp_dir} do
      state = state_with_tree(tmp_dir)
      outside_path = Path.join(tmp_dir <> "_sibling", "created_by_agent.ex")

      {_state, effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :file_written,
          %Minga.Events.FileWrittenEvent{path: outside_path, change_type: :created}
        })

      assert effects == []
    end

    test "diagnostics under the tree root schedule render", %{tmp_dir: tmp_dir} do
      file_path = Path.join(tmp_dir, "alpha.ex")
      state = state_with_tree(tmp_dir)
      uri = Minga.LSP.SyncServer.path_to_uri(file_path)

      {_state, effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :diagnostics_updated,
          %Minga.Events.DiagnosticsUpdatedEvent{uri: uri, source: :test}
        })

      assert effects == [{:render, 16}]
    end

    test "diagnostics outside the tree root do not render the tree", %{tmp_dir: tmp_dir} do
      state = state_with_tree(tmp_dir)
      uri = Minga.LSP.SyncServer.path_to_uri(Path.join(tmp_dir <> "_sibling", "alpha.ex"))

      {_state, effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :diagnostics_updated,
          %Minga.Events.DiagnosticsUpdatedEvent{uri: uri, source: :test}
        })

      assert effects == []
    end

    test "buffer changes under the tree root schedule render", %{tmp_dir: tmp_dir} do
      file_path = Path.join(tmp_dir, "alpha.ex")
      File.write!(file_path, "alpha")
      {:ok, buffer} = BufferProcess.start_link(file_path: file_path)

      state =
        tmp_dir
        |> state_with_tree()
        |> put_active_buffer(buffer)
        |> seed_semantic_tokens(buffer)

      {new_state, effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :buffer_changed,
          %Minga.Events.BufferChangedEvent{sequence: 1, buffer: buffer, source: :test}
        })

      assert effects == [{:render, 16}]

      # A change with no delta cannot say where the tokens moved, so the layer keeps none until the next result.
      refute SemanticLayer.any_records?(Map.fetch!(new_state.lsp.semantic_tokens, buffer))
    end

    test "an unknown change empties the highlight and the tokens at its sequence, so neither is left behind" do
      {:ok, buffer} = BufferProcess.start_link(content: "abc\ndef")
      state = base_state() |> seed_semantic_tokens(buffer)
      highlight = MingaEditor.HighlightSync.get_highlight(state, buffer)

      highlight =
        Minga.Test.HighlightFixture.with_spans(
          highlight,
          [Minga.Language.Highlight.Span.new(0, 3, 0)],
          "abc\ndef"
        )

      state = MingaEditor.HighlightSync.put_highlight(state, buffer, highlight)
      layer = Map.fetch!(state.lsp.semantic_tokens, buffer)

      {new_state, _effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :buffer_changed,
          %Minga.Events.BufferChangedEvent{
            sequence: 4,
            buffer: buffer,
            source: :unknown,
            delta: nil
          }
        })

      emptied = Map.fetch!(new_state.lsp.semantic_tokens, buffer)
      assert emptied.sequence == 4
      refute SemanticLayer.any_records?(emptied)
      refute emptied.identity == layer.identity

      moved = MingaEditor.HighlightSync.get_highlight(new_state, buffer)
      assert MingaEditor.UI.Highlight.matches?(moved, 4)
      refute MingaEditor.UI.Highlight.has_line_spans?(moved)
    end

    test "handling the change an agent's write caused writes nothing back and asks only for a frame" do
      Minga.Events.subscribe(:buffer_changed)
      {:ok, buffer} = BufferProcess.start_link(content: "abc\ndef")
      state = base_state() |> seed_semantic_tokens(buffer)

      :ok = BufferProcess.accept_saved_content(buffer, "abc\nDEF")

      assert_receive {:minga_event, :buffer_changed,
                      %Minga.Events.BufferChangedEvent{buffer: ^buffer, source: :unknown} = event}

      {version, sequence} = BufferProcess.sync_revision(buffer)

      {new_state, effects} =
        FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})

      assert Enum.all?(effects, &match?({:render, _}, &1))
      assert BufferProcess.sync_revision(buffer) == {version, sequence}

      refute_receive {:minga_event, :buffer_changed,
                      %Minga.Events.BufferChangedEvent{buffer: ^buffer}},
                     100

      assert Map.fetch!(new_state.lsp.semantic_tokens, buffer).sequence == sequence
    end

    test "semantic tokens follow an edit instead of being cleared" do
      {:ok, buffer} = BufferProcess.start_link(content: "abc\ndef")
      state = base_state() |> seed_semantic_tokens(buffer)
      before = Map.fetch!(state.lsp.semantic_tokens, buffer)
      delta = Minga.Buffer.EditDelta.insertion(0, {0, 0}, "\n", {1, 0})

      {new_state, _effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :buffer_changed,
          %Minga.Events.BufferChangedEvent{
            sequence: 1,
            buffer: buffer,
            source: :user,
            delta: delta
          }
        })

      moved = Map.fetch!(new_state.lsp.semantic_tokens, buffer)
      assert LineSpans.records(moved.store, 1) == LineSpans.records(before.store, 0)
      assert LineSpans.records(moved.store, 2) == LineSpans.records(before.store, 1)
      assert moved.sequence == 1
      refute new_state.lsp.semantic_token_revisions == state.lsp.semantic_token_revisions

      {again, _effects} =
        FileEventHandler.handle(new_state, {
          :minga_event,
          :buffer_changed,
          %Minga.Events.BufferChangedEvent{
            sequence: 1,
            buffer: buffer,
            source: :user,
            delta: delta
          }
        })

      assert again.lsp == new_state.lsp
    end

    test "buffer changes outside the tree root do not render the tree", %{tmp_dir: tmp_dir} do
      file_path = Path.join(tmp_dir <> "_sibling", "alpha.ex")
      File.mkdir_p!(Path.dirname(file_path))
      File.write!(file_path, "alpha")
      {:ok, buffer} = BufferProcess.start_link(file_path: file_path)

      state = state_with_tree(tmp_dir) |> seed_semantic_tokens(buffer)

      {new_state, effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :buffer_changed,
          %Minga.Events.BufferChangedEvent{sequence: 1, buffer: buffer, source: :test}
        })

      assert effects == []
      refute SemanticLayer.any_records?(Map.fetch!(new_state.lsp.semantic_tokens, buffer))
    end

    test "a change by another writer to a buffer shown in a window schedules a frame" do
      state = base_state()

      {_id, %{content: {:buffer, buffer}}} =
        MingaEditor.State.Windows.find_buffer_window(state.workspace.windows)

      for source <- [:unknown, {:lsp, :elixir_ls}] do
        event = %Minga.Events.BufferChangedEvent{sequence: 1, buffer: buffer, source: source}

        assert {_state, [{:render, 16}]} =
                 FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})
      end
    end

    test "a user's edit to a buffer shown in a window schedules no second frame" do
      state = base_state()

      {_id, %{content: {:buffer, buffer}}} =
        MingaEditor.State.Windows.find_buffer_window(state.workspace.windows)

      event = %Minga.Events.BufferChangedEvent{sequence: 1, buffer: buffer, source: :user}

      assert {_state, []} = FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})
    end

    # Installs the Editor's copy of `buffer`'s syntax: a completed parse of change `sequence` with fold ranges `spans`.
    defp with_parser_folds(state, buffer, spans, sequence) do
      highlight =
        state.appearance.theme
        |> MingaEditor.UI.Highlight.from_theme()
        |> Minga.Test.HighlightFixture.with_folds(spans, sequence)

      MingaEditor.HighlightSync.put_highlight(state, buffer, highlight)
    end

    defp window_fold_spans(state, window_id) do
      {:ok, window} = MingaEditor.State.Windows.fetch(state.workspace.windows, window_id)

      state
      |> MingaEditor.HighlightSync.fold_ranges(window)
      |> Enum.map(&{&1.start_line, &1.end_line})
    end

    test "an edit that moves the parser's fold ranges moves them for every window showing the buffer and schedules a frame" do
      state = base_state()
      windows = state.workspace.windows
      {id, %{content: {:buffer, buffer}}} = MingaEditor.State.Windows.find_buffer_window(windows)
      other = MingaEditor.Window.new(id + 100, buffer, 24, 80)

      state = %{
        state
        | workspace:
            SessionState.set_windows(
              state.workspace,
              MingaEditor.State.Windows.add_window(windows, other)
            )
      }

      state = with_parser_folds(state, buffer, [{10, 20}], 0)
      added_above = Minga.Buffer.EditDelta.insertion(0, {0, 0}, "\n", {1, 0})
      added_below = Minga.Buffer.EditDelta.insertion(0, {30, 0}, "\n", {31, 0})

      # The user's own command draws its edit, but that frame may predate this event, so a moved fold needs one more.
      for source <- [:user, :unknown] do
        event = %Minga.Events.BufferChangedEvent{
          sequence: 1,
          buffer: buffer,
          source: source,
          delta: added_above
        }

        assert {new_state, [{:render, 16}]} =
                 FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})

        for window_id <- [id, other.id] do
          assert window_fold_spans(new_state, window_id) == [{11, 21}]
        end
      end

      below = %Minga.Events.BufferChangedEvent{
        sequence: 1,
        buffer: buffer,
        source: :user,
        delta: added_below
      }

      assert {after_below, []} =
               FileEventHandler.handle(state, {:minga_event, :buffer_changed, below})

      for window_id <- [id, other.id] do
        assert window_fold_spans(after_below, window_id) == [{10, 20}]
      end
    end

    test "an edit that moves the fold ranges of a buffer no window shows schedules no frame" do
      state = base_state()
      {:ok, hidden} = BufferProcess.start_link(content: Enum.map_join(0..30, "\n", &"line #{&1}"))
      state = with_parser_folds(state, hidden, [{10, 20}], 0)

      event = %Minga.Events.BufferChangedEvent{
        sequence: 1,
        buffer: hidden,
        source: {:lsp, :elixir_ls},
        delta: Minga.Buffer.EditDelta.insertion(0, {0, 0}, "\n", {1, 0})
      }

      assert {new_state, []} =
               FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})

      # The copy still followed the edit.
      assert Enum.map(
               MingaEditor.HighlightSync.parser_fold_ranges(new_state, hidden),
               &{&1.start_line, &1.end_line}
             ) ==
               [{11, 21}]
    end

    test "an edit moves an extension's fold ranges in the window that holds them" do
      state = base_state()
      windows = state.workspace.windows
      {id, %{content: {:buffer, buffer}}} = MingaEditor.State.Windows.find_buffer_window(windows)

      windows =
        MingaEditor.State.Windows.set_extension_fold_ranges(
          windows,
          id,
          [Minga.Editing.Fold.Range.new!(10, 20)],
          []
        )

      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

      event = %Minga.Events.BufferChangedEvent{
        sequence: 1,
        buffer: buffer,
        source: :user,
        delta: Minga.Buffer.EditDelta.insertion(0, {0, 0}, "\n", {1, 0})
      }

      assert {new_state, [{:render, 16}]} =
               FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})

      assert window_fold_spans(new_state, id) == [{11, 21}]
    end

    test "a change the copy's fold ranges already reflect moves no range a second time" do
      state = base_state()
      windows = state.workspace.windows
      {id, %{content: {:buffer, buffer}}} = MingaEditor.State.Windows.find_buffer_window(windows)

      # The parse of change 5 published its ranges before the change event reached the Editor.
      state = with_parser_folds(state, buffer, [{11, 21}], 5)

      event = %Minga.Events.BufferChangedEvent{
        sequence: 5,
        buffer: buffer,
        source: {:lsp, :elixir_ls},
        delta: Minga.Buffer.EditDelta.insertion(0, {0, 0}, "\n", {1, 0})
      }

      {new_state, _effects} =
        FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})

      assert window_fold_spans(new_state, id) == [{11, 21}]
    end

    test "a line the user opens inside a closed fold opens it only in the window they type in" do
      state = base_state()
      windows = state.workspace.windows
      {id, %{content: {:buffer, buffer}}} = MingaEditor.State.Windows.find_buffer_window(windows)
      assert windows.active == id

      ranges = [Minga.Editing.Fold.Range.new!(10, 20)]
      other = MingaEditor.Window.new(id + 100, buffer, 24, 80)

      windows =
        Enum.reduce(
          [id, other.id],
          MingaEditor.State.Windows.add_window(windows, other),
          fn window_id, acc ->
            {:ok, window} = MingaEditor.State.Windows.fetch(acc, window_id)

            window =
              window
              |> MingaEditor.Window.set_extension_fold_ranges(ranges, [])
              |> MingaEditor.Window.fold_at(10, [])

            MingaEditor.State.Windows.replace_buffer_windows(acc, buffer, %{window_id => window})
          end
        )

      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}
      opened_below_summary = Minga.Buffer.EditDelta.insertion(0, {10, 4}, "\n", {11, 0})

      closed = fn new_state, window_id ->
        {:ok, window} = MingaEditor.State.Windows.fetch(new_state.workspace.windows, window_id)
        Enum.map(MingaEditor.FoldMap.folds(window.fold_map), &{&1.start_line, &1.end_line})
      end

      for {source, typing_window} <- [{:user, []}, {{:lsp, :elixir_ls}, [{10, 21}]}] do
        event = %Minga.Events.BufferChangedEvent{
          sequence: 1,
          buffer: buffer,
          source: source,
          delta: opened_below_summary
        }

        {new_state, [{:render, 16}]} =
          FileEventHandler.handle(state, {:minga_event, :buffer_changed, event})

        assert closed.(new_state, id) == typing_window
        assert closed.(new_state, other.id) == [{10, 21}]
      end
    end

    test "project rebuild immediately publishes the new root loading state", %{tmp_dir: tmp_dir} do
      old_root = Path.join(tmp_dir, "old")
      new_root = Path.join(tmp_dir, "new")
      File.mkdir_p!(old_root)
      File.mkdir_p!(new_root)

      tasks = start_supervised!({Task.Supervisor, []})
      scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks, owner: self()})
      state = %{state_with_tree(old_root) | effect_scheduler: scheduler}

      {new_state, effects} =
        FileEventHandler.handle(state, {
          :minga_event,
          :project_rebuilt,
          %Minga.Events.ProjectRebuiltEvent{root: new_root}
        })

      assert ft(new_state).project_root == Path.expand(new_root)
      assert tree(new_state).root == Path.expand(new_root)
      assert tree(new_state).entries == []
      assert FileTreeState.status(ft(new_state)) == :loading
      refute FileTreeState.resident_tree(ft(new_state))
      assert {:render, 16} in effects
    end
  end

  describe "buffer_saved" do
    test "rebinds a saved scratch buffer from buffer ref to path ref" do
      uniq = System.unique_integer([:positive])
      root = Path.join(System.tmp_dir!(), "minga-file-event-buffer-saved-#{uniq}")
      path = Path.join([root, "lib", "user.ex"])
      File.mkdir_p!(Path.dirname(path))

      buffer =
        start_supervised!(%{
          id: {:buffer, uniq},
          start:
            {BufferProcess, :start_link, [[content: "scratch", buffer_name: "*scratch-#{uniq}*"]]},
          restart: :temporary
        })

      old_ref = FileRef.from_buffer(buffer)
      {:ok, new_ref} = FileRef.from_path(root, path)

      workspace =
        %SessionState{buffers: %Buffers{active: buffer, list: [buffer], active_index: 0}}
        |> SessionState.set_file_tree(%FileTreeState{project_root: root})

      tab =
        Tab.new_file(1, "scratch")
        |> Tab.set_file_ref(old_ref)
        |> Tab.set_context(SessionState.to_tab_context(workspace))

      tab_bar = TabBar.new(tab, root)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace: workspace
      }

      state =
        then(state, fn root ->
          shell_state =
            MingaEditor.Shell.Traditional.State.install_tab_bar(
              MingaEditor.Shell.Runtime.state(root.shell_runtime),
              tab_bar
            )

          %{
            root
            | shell_runtime:
                MingaEditor.Shell.Runtime.install_traditional_state(
                  root.shell_runtime,
                  shell_state
                )
          }
        end)

      :ok = BufferProcess.save_as(buffer, path)

      event =
        {:minga_event, :buffer_saved, %Minga.Events.BufferEvent{buffer: buffer, path: path}}

      {new_state, effects} = FileEventHandler.handle(state, event)

      assert TabBar.active(new_state.shell_runtime.state.tab_bar).payload.file_ref == new_ref

      assert WorkspaceModel.has_file?(
               TabBar.get_workspace(new_state.shell_runtime.state.tab_bar, 0),
               new_ref
             )

      refute WorkspaceModel.has_file?(
               TabBar.get_workspace(new_state.shell_runtime.state.tab_bar, 0),
               old_ref
             )

      assert {:request_code_lens} in effects
      assert {:request_inlay_hints} in effects
    end

    test "rebinds an inactive saved buffer ref without clearing the workspace active file" do
      uniq = System.unique_integer([:positive])
      root = Path.join(System.tmp_dir!(), "minga-file-event-buffer-saved-inactive-#{uniq}")
      path = Path.join([root, "lib", "user.ex"])
      File.mkdir_p!(Path.dirname(path))

      target_buffer =
        start_supervised!(%{
          id: {:target_buffer, uniq},
          start:
            {BufferProcess, :start_link, [[content: "scratch", buffer_name: "*scratch-#{uniq}*"]]},
          restart: :temporary
        })

      active_buffer =
        start_supervised!(%{
          id: {:active_buffer, uniq},
          start:
            {BufferProcess, :start_link, [[content: "active", buffer_name: "active-#{uniq}"]]},
          restart: :temporary
        })

      old_ref = FileRef.from_buffer(target_buffer)
      {:ok, new_ref} = FileRef.from_path(root, path)
      {:ok, active_ref} = FileRef.from_path(root, "lib/active.ex")

      tab =
        Tab.new_file(1, "active.ex")
        |> Tab.set_file_ref(active_ref)
        |> Tab.set_context(%{
          buffers: %Buffers{active: active_buffer, list: [active_buffer], active_index: 0}
        })

      inactive_tab =
        Tab.new_file(2, "scratch")
        |> Tab.set_file_ref(old_ref)
        |> Tab.set_context(%{
          buffers: %Buffers{active: nil, list: [target_buffer], active_index: 0}
        })

      tab_bar =
        TabBar.new(tab, root)
        |> Map.put(:tabs, [tab, inactive_tab])
        |> Map.put(:active_id, tab.id)
        |> Map.put(:next_id, 3)
        |> TabBar.add_workspace_file(0, active_ref)

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: self()},
        workspace:
          %SessionState{
            buffers: %Buffers{active: active_buffer, list: [active_buffer], active_index: 0}
          }
          |> SessionState.set_file_tree(%FileTreeState{project_root: root})
      }

      state =
        then(state, fn root ->
          shell_state =
            MingaEditor.Shell.Traditional.State.install_tab_bar(
              MingaEditor.Shell.Runtime.state(root.shell_runtime),
              tab_bar
            )

          %{
            root
            | shell_runtime:
                MingaEditor.Shell.Runtime.install_traditional_state(
                  root.shell_runtime,
                  shell_state
                )
          }
        end)

      :ok = BufferProcess.save_as(target_buffer, path)

      event =
        {:minga_event, :buffer_saved,
         %Minga.Events.BufferEvent{buffer: target_buffer, path: path}}

      {new_state, _effects} = FileEventHandler.handle(state, event)
      updated_tb = new_state.shell_runtime.state.tab_bar

      assert TabBar.get(updated_tb, inactive_tab.id).payload.file_ref == new_ref
      assert WorkspaceModel.has_file?(TabBar.get_workspace(updated_tb, 0), new_ref)
      refute WorkspaceModel.has_file?(TabBar.get_workspace(updated_tb, 0), old_ref)
    end

    test "returns code_lens and inlay_hints effects" do
      state = base_state()

      event =
        {:minga_event, :buffer_saved,
         %Minga.Events.BufferEvent{buffer: state.workspace.buffers.active, path: "/tmp/test.ex"}}

      {_state, effects} = FileEventHandler.handle(state, event)

      assert {:request_code_lens} in effects
      assert {:request_inlay_hints} in effects
    end

    test "a write Minga made still refreshes code lenses and inlay hints" do
      state = base_state()

      event =
        {:minga_event, :buffer_saved,
         %Minga.Events.BufferEvent{
           buffer: state.workspace.buffers.active,
           path: "/tmp/test.ex",
           author: {:minga, "task", "step"}
         }}

      {_state, effects} = FileEventHandler.handle(state, event)

      assert {:request_code_lens} in effects
      assert {:request_inlay_hints} in effects
    end

    test "returns save_session_deferred in non-headless mode" do
      state = base_state()
      state = %{state | frontend: %{state.frontend | backend: :tui}}

      event =
        {:minga_event, :buffer_saved,
         %Minga.Events.BufferEvent{buffer: state.workspace.buffers.active, path: "/tmp/test.ex"}}

      {_state, effects} = FileEventHandler.handle(state, event)

      assert {:save_session_deferred} in effects
    end

    test "does not return save_session_deferred in headless mode" do
      state = base_state()

      event =
        {:minga_event, :buffer_saved,
         %Minga.Events.BufferEvent{buffer: state.workspace.buffers.active, path: "/tmp/test.ex"}}

      {_state, effects} = FileEventHandler.handle(state, event)

      refute {:save_session_deferred} in effects
    end
  end

  describe "catch-all" do
    test "unknown messages return no-op" do
      state = base_state()
      {new_state, effects} = FileEventHandler.handle(state, :unknown_file_event)
      assert new_state == state
      assert effects == []
    end
  end

  # Tokens on the first two lines, for the text at change sequence 0.
  defp seed_semantic_tokens(state, buffer) do
    lines = {LineSpans.line_record(0, 3, 0, 0, 2), LineSpans.line_record(1, 2, 0, 0, 2)}

    %{
      state
      | lsp: LSPState.accept_semantic_tokens(state.lsp, buffer, {"@lsp.type.variable"}, lines, 0)
    }
  end

  defp ft(state), do: state.workspace.file_tree
  defp tree(state), do: state |> ft() |> FileTreeState.tree()

  defp state_with_tree(root) do
    tree = FileTree.new(root)
    file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)

    then(base_state(), fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_file_tree(workspace, file_tree)
            end)
      }
    end)
  end

  defp put_active_buffer(state, buffer) do
    buffers = %Buffers{active: buffer, list: [buffer], active_index: 0}

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_buffers(workspace, buffers)
            end)
      }
    end)
  end
end
