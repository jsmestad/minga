defmodule MingaEditor.Handlers.SessionRestoreTest do
  # Uses the application-wide buffer supervisor and event registry while restoring real file buffers.
  use ExUnit.Case, async: false

  alias Minga.Test.LineSpansEncoder
  alias MingaEditor.UI.Highlight
  alias Minga.Language.Highlight.Span
  alias Minga.Parser.Manager
  alias Minga.Session
  alias Minga.Session.BufferEntry
  alias Minga.Session.Snapshot
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.HighlightHandler
  alias MingaEditor.Handlers.SessionRestore
  alias MingaEditor.HighlightSync
  alias MingaEditor.Startup
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.TabBar

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  test "late parser results survive switching between restored files", %{tmp_dir: dir} do
    first_path = Path.join(dir, "first.ex")
    second_path = Path.join(dir, "second.ex")
    File.write!(first_path, "defmodule First do\nend\n")
    File.write!(second_path, "defmodule Second do\nend\n")

    snapshot = %Snapshot{
      version: 1,
      buffers: [%BufferEntry{file: first_path}, %BufferEntry{file: second_path}],
      active_file: first_path
    }

    assert :ok = Session.save(snapshot, session_dir: dir, project_root: dir)

    restored = dir |> initial_state() |> SessionRestore.restore_session()
    # Both files come back into the one editor, which shows the active file.
    assert [_] = TabBar.visible_file_tabs(restored.shell_runtime.state.tab_bar)
    assert Minga.Buffer.file_path(restored.workspace.buffers.active) == first_path

    second_buffer =
      Enum.find(restored.workspace.buffers.list, &(Minga.Buffer.file_path(&1) == second_path))

    assert Manager.buffer_id(second_buffer, restored.parser.parser_manager) > 0

    # The buffer publishes the parse result of its text, names and records together, after the restore.
    lines = LineSpansEncoder.encode([Span.new(0, 9, 0)], File.read!(second_path))
    {_version, sequence} = Minga.Buffer.sync_revision(second_buffer)

    event = %Minga.Events.BufferSyntaxEvent{
      buffer: second_buffer,
      syntax: Minga.Test.HighlightFixture.publication(["keyword"], lines, sequence),
      deltas: []
    }

    {with_spans, _effects} =
      HighlightHandler.handle(restored, {:minga_event, :buffer_syntax_changed, event})

    switched = BufferRegistry.register_buffer(with_spans, second_buffer, second_path)
    assert switched.workspace.buffers.active == second_buffer
    highlight = HighlightSync.get_highlight(switched, second_buffer)

    assert Highlight.capture_names(highlight) == {"keyword"}
    assert Highlight.has_line_spans?(highlight)
    assert highlight == HighlightSync.get_highlight(with_spans, second_buffer)
    assert switched.parser.highlighting == with_spans.parser.highlighting
  end

  test "non-headless session restore schedules one post-batch LSP refresh", %{tmp_dir: dir} do
    first_path = Path.join(dir, "first.ex")
    second_path = Path.join(dir, "second.ex")
    File.write!(first_path, "defmodule First do\nend\n")
    File.write!(second_path, "defmodule Second do\nend\n")

    snapshot = %Snapshot{
      version: 1,
      buffers: [%BufferEntry{file: first_path}, %BufferEntry{file: second_path}],
      active_file: first_path
    }

    assert :ok = Session.save(snapshot, session_dir: dir, project_root: dir)

    %EditorState{} = state = initial_state(dir)

    assert {1, restored} = restore_and_count_refreshes(state)

    assert [_] = TabBar.visible_file_tabs(restored.shell_runtime.state.tab_bar)
    assert [_, _] = restored.workspace.buffers.list
    assert Minga.Buffer.file_path(restored.workspace.buffers.active) == first_path
  end

  test "partial non-headless restore schedules one refresh for the live buffer", %{tmp_dir: dir} do
    existing_path = Path.join(dir, "existing.ex")
    missing_path = Path.join(dir, "missing.ex")
    File.write!(existing_path, "defmodule Existing do\nend\n")

    snapshot = %Snapshot{
      version: 1,
      buffers: [%BufferEntry{file: existing_path}, %BufferEntry{file: missing_path}],
      active_file: missing_path
    }

    assert :ok = Session.save(snapshot, session_dir: dir, project_root: dir)
    %EditorState{} = state = initial_state(dir)

    assert {1, restored} = restore_and_count_refreshes(state)

    assert [_] = TabBar.visible_file_tabs(restored.shell_runtime.state.tab_bar)
    assert Minga.Buffer.file_path(restored.workspace.buffers.active) == existing_path
  end

  test "all-missing non-headless restore schedules no refresh", %{tmp_dir: dir} do
    first_path = Path.join(dir, "first-missing.ex")
    second_path = Path.join(dir, "second-missing.ex")

    snapshot = %Snapshot{
      version: 1,
      buffers: [%BufferEntry{file: first_path}, %BufferEntry{file: second_path}],
      active_file: first_path
    }

    assert :ok = Session.save(snapshot, session_dir: dir, project_root: dir)
    %EditorState{} = state = initial_state(dir)

    assert {0, restored} = restore_and_count_refreshes(state)

    assert [] = TabBar.visible_file_tabs(restored.shell_runtime.state.tab_bar)
    assert restored.shell_runtime.state.tab_bar.active_id == nil
  end

  test "restoring loose files under a marker-bearing home keeps the workspace unset", %{
    tmp_dir: dir
  } do
    fake_home = Path.join(dir, "home")
    File.mkdir_p!(fake_home)
    File.write!(Path.join(fake_home, "package.json"), "{}")
    first_path = Path.join(fake_home, "notes.org")
    second_path = Path.join(fake_home, "cacheless_design.org")
    File.write!(first_path, "notes")
    File.write!(second_path, "design")

    snapshot = %Snapshot{
      version: 1,
      buffers: [%BufferEntry{file: first_path}, %BufferEntry{file: second_path}],
      active_file: first_path
    }

    assert :ok = Session.save(snapshot, session_dir: dir)
    Minga.Project.close()
    _ = :sys.get_state(Minga.Project)
    known_before = Minga.Project.known_projects()

    restored = dir |> initial_state(project_root: nil) |> SessionRestore.restore_session()
    project_state = :sys.get_state(Minga.Project)

    assert Minga.Project.root() == nil
    assert Minga.Project.workspace_root() == nil
    assert project_state.workspace == nil
    assert Minga.Project.files() == []
    assert Minga.Project.known_projects() == known_before
    refute fake_home in Minga.Project.known_projects()
    assert restored.workspace.file_tree.project_root == nil
    assert Minga.Buffer.file_path(restored.workspace.buffers.active) == first_path
  end

  test "already-read recovered contents are applied by the SessionRestore owner", %{tmp_dir: dir} do
    path = Path.join(dir, "recovered.ex")
    File.write!(path, "old\n")
    state = initial_state(dir)
    entry = recovery_entry(path, dir, "new\n")
    recovered = SessionRestore.apply_recovered_entries(state, [entry])
    buffer = recovered.workspace.buffers.active

    assert Minga.Buffer.file_path(buffer) == path
    assert Minga.Buffer.content(buffer) == "new\n"
  end

  test "a buffer with newer unsaved changes keeps them, and the older text stays in its swap", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "edited_since.ex")
    File.write!(path, "saved\n")
    {entry, result} = recovery_entry(path, dir, "from before the crash\n")
    swap_path = entry.swap_path
    {:ok, buffer} = Minga.Buffer.ensure_for_path(path)
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)
    :ok = Minga.Buffer.replace_content(buffer, "typed since the restart\n")
    state = initial_state(dir)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert SessionRestore.apply_recovered_entries(state, [{entry, result}]) == state
      end)

    assert Minga.Buffer.content(buffer) == "typed since the restart\n"
    assert File.exists?(swap_path)
    assert log =~ "#{path} has newer unsaved changes"
    assert log =~ "The unsaved text stays in #{swap_path}"
  end

  test "unsaved text is still recovered when a file the user opened replaced the saved session",
       %{
         tmp_dir: dir
       } do
    path = Path.join(dir, "recovered.ex")
    File.write!(path, "saved\n")
    opened = Path.join(dir, "opened_meanwhile.ex")
    File.write!(opened, "opened\n")
    state = initial_state(dir)
    opts = MingaEditor.Handlers.SessionHandler.project_session_opts(state)

    request =
      MingaEditor.Session.Recovery.request(state, [swap_dir: nil], opts, false, true)

    snapshot = %Snapshot{version: 1, buffers: [%BufferEntry{file: path}], active_file: path}
    entry = recovery_entry(path, dir, "unsaved\n")

    outcome =
      MingaEditor.Effect.Outcome.completed(
        request,
        {:resume,
         %{
           snapshot: snapshot,
           recovered: [entry],
           held_back: [],
           waiting_elsewhere: 0,
           waiting_projects: [],
           lost_review_marks: 0
         }}
      )

    # The user opened a file before the startup read finished.
    {:ok, opened_buffer} = Minga.Buffer.ensure_for_path(opened)
    state = MingaEditor.Handlers.BufferRegistry.register_buffer(state, opened_buffer, opened)

    {resumed, %MingaEditor.Effect.Outcome{value: {:completed, _result}}} =
      MingaEditor.Session.Recovery.apply(state, outcome)

    {:ok, recovered_buffer} = Minga.Buffer.pid_for_path(path)

    on_exit(fn ->
      for buffer <- [opened_buffer, recovered_buffer],
          do: DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer)
    end)

    # The file the user opened keeps the screen; the unsaved text is there in the background.
    assert resumed.workspace.buffers.active == opened_buffer
    assert recovered_buffer in resumed.workspace.buffers.list
    assert Minga.Buffer.content(recovered_buffer) == "unsaved\n"
    assert Minga.Buffer.dirty?(recovered_buffer)
  end

  defp recovery_entry(path, swap_dir, content) do
    opts = [swap_dir: swap_dir, os_pid: 99_999]
    :ok = Minga.Session.Swap.write(path, content, opts)
    swap_path = Minga.Session.Swap.swap_path(path, opts)
    {%{path: path, swap_path: swap_path, swap_mtime: 0}, Session.read_swap_file(swap_path)}
  end

  describe "the lines a start writes about unsaved text it did not put back" do
    test "say how many files are waiting and name the key that lists them" do
      for {count, line} <- [
            {0, nil},
            {1,
             "Unsaved text of 1 other file is waiting; open its project or the file to recover it, or list it with SPC q u"},
            {3,
             "Unsaved text of 3 other files is waiting; open their project or the files to recover it, or list it with SPC q u"}
          ] do
        assert SessionRestore.waiting_elsewhere_line(count) == line
      end
    end

    test "say once how many files lost their review marks" do
      assert SessionRestore.lost_review_marks_line(1) ==
               "Could not restore review marks for 1 file; its changes are now untracked."

      assert SessionRestore.lost_review_marks_line(3) ==
               "Could not restore review marks for 3 files; their changes are now untracked."
    end

    test "say which file changed after its text was kept and name the same key" do
      assert SessionRestore.held_back_line("/work/lib/a.ex") ==
               "/work/lib/a.ex changed after its unsaved text was kept, so the text was not put back; " <>
                 "recover or discard it with SPC q u"
    end
  end

  test "a deleted saved active file is not reopened as an empty buffer", %{tmp_dir: dir} do
    existing_path = Path.join(dir, "existing.ex")
    missing_path = Path.join(dir, "deleted.ex")
    File.write!(existing_path, "defmodule Existing do\nend\n")

    snapshot = %Snapshot{
      version: 1,
      buffers: [%BufferEntry{file: existing_path}, %BufferEntry{file: missing_path}],
      active_file: missing_path
    }

    assert :ok = Session.save(snapshot, session_dir: dir, project_root: dir)

    restored = dir |> initial_state() |> SessionRestore.restore_session()

    assert [_] = TabBar.visible_file_tabs(restored.shell_runtime.state.tab_bar)
    assert Minga.Buffer.file_path(restored.workspace.buffers.active) == existing_path
    refute File.exists?(missing_path)
    refute_receive :request_code_lens_and_inlay_hints, 20
  end

  # Observe scheduled LSP refreshes before their debounce expires, including the
  # absence of redundant per-buffer refreshes.
  defp restore_and_count_refreshes(state) do
    tracer = Task.async(fn -> count_refreshes(0) end)
    trace = :trace.session_create(__MODULE__, tracer.pid, [])
    match = [{[self(), :request_code_lens_and_inlay_hints, :_], [], []}]

    try do
      assert 1 = :trace.function(trace, {Process, :send_after, 3}, match, [:global])
      assert 1 = :trace.process(trace, self(), true, [:call])

      restored =
        SessionRestore.restore_session(%{state | frontend: %{state.frontend | backend: :tui}})

      ref = :erlang.trace_delivered(self())
      assert_receive {:trace_delivered, _, ^ref}
      send(tracer.pid, :done)
      {Task.await(tracer), restored}
    after
      :trace.session_destroy(trace)
    end
  end

  defp count_refreshes(count) do
    receive do
      {:trace, _, :call, {Process, :send_after, _args}} -> count_refreshes(count + 1)
      :done -> count
    end
  end

  @spec initial_state(String.t(), keyword()) :: EditorState.t()
  defp initial_state(dir, opts \\ []) do
    manager_name = Module.concat(__MODULE__, "Parser#{System.unique_integer([:positive])}")

    manager =
      start_supervised!(
        {Minga.Parser.Pool, name: manager_name, parser_path: "/missing/minga-parser"}
      )

    sidebar = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
    start_supervised!({MingaEditor.Extension.Sidebar, name: sidebar, notify: false})

    Startup.build_initial_state(
      backend: :headless,
      port_manager: nil,
      parser_manager: manager,
      sidebar_registry: sidebar,
      session_dir: dir,
      project_root: Keyword.get(opts, :project_root, dir)
    )
  end
end
