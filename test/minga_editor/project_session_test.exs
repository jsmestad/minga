defmodule MingaEditor.ProjectSessionTest do
  @moduledoc """
  `minga .` in a project with a saved session: files, splits, cursors and scroll come back, the echo area says how many files, `SPC q n` starts fresh, and quitting saves what the window held.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Session
  alias Minga.Session.BufferEntry
  alias Minga.Session.Pane
  alias Minga.Session.Snapshot
  alias MingaEditor.Session.Capture
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Windows
  alias MingaEditor.State.Conversations
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
    lib_a = Path.join(root, "lib/a.ex")
    lib_b = Path.join(root, "lib/b.ex")
    File.write!(lib_a, Enum.map_join(1..120, "\n", &"a line #{&1}"))
    File.write!(lib_b, Enum.map_join(1..120, "\n", &"b line #{&1}"))

    %{root: root, sessions: Path.join(dir, "sessions"), lib_a: lib_a, lib_b: lib_b}
  end

  defp save_split_session(ctx, active_pane \\ 1)

  defp save_split_session(%{root: root, sessions: sessions, lib_a: a, lib_b: b}, active_pane) do
    snapshot = %Snapshot{
      version: 2,
      project_root: root,
      buffers: [
        %BufferEntry{file: a, cursor_line: 40, cursor_col: 2},
        %BufferEntry{file: b, cursor_line: 70, cursor_col: 0}
      ],
      active_file: b,
      layout:
        {:split, :vertical, {:pane, %Pane{file: a, cursor_line: 40, cursor_col: 2, top: 30}},
         {:pane, %Pane{file: b, cursor_line: 70, cursor_col: 0, top: 60}}, 0},
      active_pane: active_pane
    }

    :ok = Session.save(snapshot, session_dir: sessions, project_root: root)
  end

  # The next steps the restore notice names; the echo line draws each as a key and a word.
  defp notice_actions(editor), do: editor_state(editor).shell_runtime.state.notice.actions

  defp open_project(ctx) do
    start_editor("",
      empty: true,
      project_root: ctx.root,
      session_dir: ctx.sessions,
      rendering: :disabled,
      width: 120,
      height: 40
    )
  end

  test "a saved session comes back with its splits, cursors, scroll and an echo note", ctx do
    save_split_session(ctx)
    editor = open_project(ctx)

    state =
      wait_until(editor, &match?([_, _], &1.workspace.buffers.list),
        max_attempts: 100,
        message: "the saved session was not restored"
      )

    windows = state.workspace.windows
    assert {:split, :vertical, {:leaf, left}, {:leaf, right}, 0} = windows.tree
    assert windows.active == right
    assert Minga.Buffer.file_path(state.workspace.buffers.active) == ctx.lib_b
    assert Minga.Buffer.cursor(state.workspace.buffers.active) == {70, 0}
    assert windows.map[left].cursor == {40, 2}
    assert windows.map[left].viewport.top == 30
    assert windows.map[right].viewport.top == 60
    assert notice_message(editor) == "Restored 2 files from last time"

    assert [
             %{id: "session_start_fresh", key: "SPC q n", label: "start fresh"},
             %{id: "project_home", key: "SPC p h", label: "project home"}
           ] = notice_actions(editor)
  end

  for {before_notice, after_notice} <- [{"", "<SPC>op"}, {"<SPC>", "op"}, {"<SPC>o", "p"}] do
    test "a missing language server does not interrupt File Tree after #{inspect(before_notice)}",
         ctx do
      save_split_session(ctx)

      project =
        start_supervised!(
          {Minga.Project,
           name: nil,
           subscribe: false,
           command_frecency: %{},
           file_find_module: Minga.Project.SlowFileFind}
        )

      editor =
        start_editor("",
          empty: true,
          home: [place: :outside, projects: [Path.dirname(ctx.root), ctx.root]],
          project_server: project,
          session_dir: ctx.sessions,
          suppress_tool_prompts: false,
          rendering: :disabled
        )

      send_keys_sync(editor, "2")
      assert Minga.Project.root(project) == ctx.root
      assert Minga.Buffer.file_path(active_window_buffer(editor)) == ctx.lib_b
      refute file_tree_open?(editor)
      send_keys_sync(editor, unquote(before_notice))

      event = %Minga.Events.ToolMissingEvent{command: "pyright-langserver"}
      send(editor.editor, {:minga_event, :tool_missing, event})

      assert notice_message(editor) == "Language server not found: Pyright"
      assert [%{id: "tool_manage", label: "manage tools"}] = notice_actions(editor)

      send_keys_sync(editor, unquote(after_notice))
      assert file_tree_open?(editor)
    end
  end

  test "focus returns to the window that had it, even when it shows an earlier file", ctx do
    save_split_session(ctx, 0)
    editor = open_project(ctx)

    state = wait_until(editor, &(map_size(&1.workspace.windows.map) == 2), max_attempts: 100)

    assert {:split, :vertical, {:leaf, left}, {:leaf, _right}, 0} = state.workspace.windows.tree
    assert state.workspace.windows.active == left
    assert Minga.Buffer.file_path(state.workspace.buffers.active) == ctx.lib_a
    assert Minga.Buffer.cursor(state.workspace.buffers.active) == {40, 2}
  end

  test "a window whose file is gone is dropped and focus stays on the window that had it", ctx do
    save_split_session(ctx, 1)
    File.rm!(ctx.lib_a)
    editor = open_project(ctx)

    state = wait_until(editor, &match?([_], &1.workspace.buffers.list), max_attempts: 100)

    assert {:leaf, only} = state.workspace.windows.tree
    assert state.workspace.windows.active == only
    assert Minga.Buffer.file_path(state.workspace.buffers.active) == ctx.lib_b
    assert notice_message(editor) == "Restored 1 file from last time"
    assert ["SPC q n", "SPC p h"] == Enum.map(notice_actions(editor), & &1.key)
  end

  test "minga <file> neither restores nor saves the project's session", ctx do
    save_split_session(ctx)
    saved = File.read!(Session.session_file(session_dir: ctx.sessions, project_root: ctx.root))

    # Production starts the editor with no buffer; the editor opens the file argument itself (#4183).
    editor =
      start_editor("",
        empty: true,
        startup_file: ctx.lib_a,
        project_root: ctx.root,
        session_dir: ctx.sessions,
        rendering: :disabled
      )

    state = editor_state(editor)
    refute MingaEditor.Handlers.SessionHandler.persists_project?(state)
    assert [buffer] = state.workspace.buffers.list
    assert Minga.Buffer.file_path(buffer) == ctx.lib_a

    send(editor.editor, :save_session)
    _ = editor_state(editor)

    assert File.read!(Session.session_file(session_dir: ctx.sessions, project_root: ctx.root)) ==
             saved
  end

  test "an editor started with a file buffer neither restores nor saves the project's session",
       ctx do
    save_split_session(ctx)
    saved = File.read!(Session.session_file(session_dir: ctx.sessions, project_root: ctx.root))

    editor =
      start_editor("one file",
        file_path: ctx.lib_a,
        project_root: ctx.root,
        session_dir: ctx.sessions,
        rendering: :disabled
      )

    send(editor.editor, :save_session)
    state = editor_state(editor)

    refute MingaEditor.Handlers.SessionHandler.persists_project?(state)
    assert [_] = state.workspace.buffers.list

    assert File.read!(Session.session_file(session_dir: ctx.sessions, project_root: ctx.root)) ==
             saved
  end

  test "starting fresh closes the restored files and keeps unsaved ones", ctx do
    save_split_session(ctx)
    editor = open_project(ctx)
    wait_until(editor, &match?([_, _], &1.workspace.buffers.list), max_attempts: 100)

    send_keys_sync(editor, "ix<Esc>")
    dirty_buffer = editor_state(editor).workspace.buffers.active
    dirty_text = Minga.Buffer.content(dirty_buffer)

    state = start_fresh(editor)
    assert [^dirty_buffer] = MingaEditor.Handlers.BufferRegistry.buffer_inventory(state)
    assert Minga.Buffer.file_path(dirty_buffer) == ctx.lib_b
    assert Minga.Buffer.dirty?(dirty_buffer)
    assert Minga.Buffer.content(dirty_buffer) == dirty_text

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
             "Kept 1 unsaved file open"
  end

  test "starting fresh with nothing unsaved leaves no files open", ctx do
    save_split_session(ctx)
    editor = open_project(ctx)
    wait_until(editor, &match?([_, _], &1.workspace.buffers.list), max_attempts: 100)

    assert MingaEditor.Handlers.BufferRegistry.buffer_inventory(start_fresh(editor)) == []
  end

  # `SPC q n` binds the command once the project home lands; until then it runs from the command palette.
  defp start_fresh(editor) do
    editor |> editor_state() |> MingaEditor.Commands.Launchpad.execute(:session_start_fresh)
  end

  test "a project without a saved session opens with no files", ctx do
    editor = open_project(ctx)

    state = editor_state(editor)
    assert state.workspace.buffers.list == []
    assert WindowTree.count(state.workspace.windows.tree) == 1
  end

  test "the session captured from the editor round-trips through restore", ctx do
    save_split_session(ctx)
    editor = open_project(ctx)
    state = wait_until(editor, &match?([_, _], &1.workspace.buffers.list), max_attempts: 100)

    captured = Capture.snapshot(state)

    assert captured.project_root == ctx.root

    assert Enum.map(captured.buffers, & &1.file) |> Enum.sort() ==
             Enum.sort([ctx.lib_a, ctx.lib_b])

    assert captured.active_pane == 1

    assert {:split, :vertical, {:pane, %Pane{file: a, top: 30}}, {:pane, %Pane{file: b, top: 60}},
            0} =
             captured.layout

    assert {a, b} == {ctx.lib_a, ctx.lib_b}
  end

  test "a conversation leaf reuses its exact running session beside the restored source", ctx do
    id = "session-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    assert {:ok, ^id, pid} =
             MingaAgent.SessionManager.start_or_get_session(id,
               provider: Minga.Test.StubProvider,
               conversation_title: "Restored task",
               session_store_dir: Path.join(ctx.tmp_dir, "agent")
             )

    on_exit(fn -> MingaAgent.SessionManager.stop_session(id) end)
    :ok = save_source_and_conversation(ctx, %Pane{session_id: id})
    editor = open_project(ctx)
    state = wait_until(editor, &(Conversations.focused_id(&1) == id), max_attempts: 100)

    assert Conversations.session(state) == pid
    assert_capture_source_and_conversation(state, ctx.lib_a, id)

    send_keys_sync(editor, "q")
    assert editor_state(editor).workspace.buffers.active |> Minga.Buffer.file_path() == ctx.lib_a
    assert WindowTree.count(editor_state(editor).workspace.windows.tree) == 1
  end

  test "a missing restored launcher is not replaced by the next saved leaf", ctx do
    id = "session-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    assert {:ok, ^id, pid} =
             MingaAgent.SessionManager.start_or_get_session(id,
               provider: Minga.Test.StubProvider,
               conversation_title: "Restored task",
               session_store_dir: Path.join(ctx.tmp_dir, "agent")
             )

    on_exit(fn -> MingaAgent.SessionManager.stop_session(id) end)
    File.rm!(ctx.lib_a)

    snapshot = %Snapshot{
      version: 2,
      project_root: ctx.root,
      buffers: [%BufferEntry{file: ctx.lib_a}, %BufferEntry{file: ctx.lib_b}],
      active_file: ctx.lib_a,
      layout:
        {:split, :vertical, {:pane, %Pane{file: ctx.lib_a}},
         {:split, :vertical, {:pane, %Pane{file: ctx.lib_b, cursor_line: 70, cursor_col: 2}},
          {:pane, %Pane{session_id: id, launcher_pane: 0}}, 0}, 0},
      active_pane: 2
    }

    :ok = Session.save(snapshot, session_dir: ctx.sessions, project_root: ctx.root)
    editor = open_project(ctx)

    wait_until(editor, fn state ->
      Conversations.focused_id(state) == id and
        match?(%{target: %{session: ^pid, session_id: ^id}}, state.workspace.agent_ui.connection)
    end)

    send_keys_sync(editor, "<SPC>ar")
    assert notice_message(editor) == "Open a file in this task's workspace to review its changes"
    assert Conversations.focused_id(editor_state(editor)) == id

    send_keys_sync(editor, "q")
    source = active_window_buffer(editor)
    assert Minga.Buffer.file_path(source) == ctx.lib_b
    assert Minga.Buffer.cursor(source) == {70, 2}
  end

  test "a missing remote conversation does not take another session or prevent source restore",
       ctx do
    id = "session-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    :ok =
      save_source_and_conversation(ctx, %Pane{session_id: id, server_name: "absent test server"})

    editor = open_project(ctx)
    state = wait_until(editor, &(length(&1.workspace.buffers.list) == 1), max_attempts: 100)

    assert :error = Conversations.fetch(state, id)
    assert is_nil(Conversations.focused_id(state))
    assert WindowTree.count(state.workspace.windows.tree) == 1
    assert Minga.Buffer.file_path(state.workspace.buffers.active) == ctx.lib_a
    assert Minga.Buffer.cursor(state.workspace.buffers.active) == {40, 2}
  end

  defp save_source_and_conversation(ctx, pane) do
    source = %Pane{file: ctx.lib_a, cursor_line: 40, cursor_col: 2}

    snapshot = %Snapshot{
      version: 2,
      project_root: ctx.root,
      buffers: [%BufferEntry{file: ctx.lib_a, cursor_line: 40, cursor_col: 2}],
      active_file: ctx.lib_a,
      layout: {:split, :vertical, {:pane, source}, {:pane, pane}, 0},
      active_pane: 1
    }

    Session.save(snapshot, session_dir: ctx.sessions, project_root: ctx.root)
  end

  defp assert_capture_source_and_conversation(state, file, id) do
    assert %Snapshot{
             active_pane: 1,
             layout:
               {:split, :vertical, {:pane, %Pane{file: ^file}},
                {:pane, %Pane{session_id: ^id, server_name: nil}}, 0}
           } = Capture.snapshot(state)
  end

  test "capture focuses the second of two identical saved panes after omitting a non-file window",
       %{lib_a: path} do
    state = "file" |> start_editor(file_path: path, rendering: :disabled) |> editor_state()
    buffer = state.workspace.buffers.active
    tree = {:split, :horizontal, {:leaf, 1}, {:split, :vertical, {:leaf, 2}, {:leaf, 3}, 20}, 0}

    windows =
      Windows.new(tree, 3, 4, %{
        1 => Window.new_empty_state(1, 24, 40),
        2 => Window.new(2, buffer, 24, 40),
        3 => Window.new(3, buffer, 24, 40)
      })

    state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}
    pane = {:pane, %Pane{file: path}}

    assert %{layout: {:split, :vertical, ^pane, ^pane, 20}, active_pane: 1} =
             Capture.snapshot(state)
  end

  test "ordinary files restore without importing or touching old named layouts", ctx do
    legacy = Path.join(ctx.root, "lib/legacy_only.ex")
    File.write!(legacy, "legacy only\n")
    {legacy_dir, old_bytes} = write_legacy_layout(ctx.root, legacy)

    snapshot = %Snapshot{
      version: 2,
      project_root: ctx.root,
      buffers: [
        %BufferEntry{file: ctx.lib_a, cursor_line: 0, cursor_col: 0},
        %BufferEntry{file: ctx.lib_b, cursor_line: 0, cursor_col: 0}
      ],
      active_file: nil,
      layout: nil,
      active_pane: 0
    }

    :ok = Session.save(snapshot, session_dir: ctx.sessions, project_root: ctx.root)
    editor = open_project(ctx)

    state =
      wait_until(editor, &(MingaEditor.Handlers.BufferRegistry.buffer_inventory(&1) != []),
        max_attempts: 100,
        message: "the saved session was not restored"
      )

    refute MingaEditor.Input.EmptyState.showing_home?(state)
    assert Minga.Buffer.file_path(state.workspace.buffers.active) in [ctx.lib_a, ctx.lib_b]
    paths = Enum.map(state.workspace.buffers.list, &Minga.Buffer.file_path/1)
    refute legacy in paths
    assert File.ls!(legacy_dir) == ["1.json"]
    assert File.read!(Path.join(legacy_dir, "1.json")) == old_bytes
  end

  # The pre-cutover path is part of the fixture, not editor compatibility.
  defp write_legacy_layout(root, legacy) do
    {:ok, root} = Minga.Project.Root.canonical_path(root)
    key = :crypto.hash(:sha256, root) |> Base.url_encode64(padding: false)
    dir = Path.join([Minga.UserPaths.data_dir(), "workspaces", key])
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    bytes =
      JSON.encode!(%{
        "schema_version" => 2,
        "id" => 1,
        "kind" => "agent",
        "label" => "Legacy layout",
        "files" => [
          %{
            "kind" => "path",
            "project_root" => root,
            "relative_path" => Path.relative_to(legacy, root),
            "display_name" => Path.basename(legacy)
          }
        ]
      })

    File.write!(Path.join(dir, "1.json"), bytes)
    {dir, bytes}
  end
end
