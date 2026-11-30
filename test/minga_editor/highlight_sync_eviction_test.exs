defmodule MingaEditor.HighlightSyncEvictionTest do
  @moduledoc "Tests parser-manager ownership and editor presentation cleanup."

  use ExUnit.Case, async: true

  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.State.Buffers
  alias MingaEditor.Session.State, as: SessionState
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.Manager
  alias MingaEditor.HighlightSync
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Highlighting
  alias MingaEditor.UI.Highlight
  alias MingaEditor.VimState
  alias MingaEditor.Window

  setup do
    name = Module.concat(__MODULE__, "Parser#{System.unique_integer([:positive])}")

    manager =
      start_supervised!({Minga.Parser.Pool, name: name, parser_path: "/missing/minga-parser"})

    Process.put(:parser_manager, manager)
    :ok
  end

  describe "evict_inactive/2" do
    test "evicts stale manager registrations and their presentation caches" do
      stale = tracked_pid()
      id = register(stale)

      state =
        base_state()
        |> then(fn state ->
          %{
            state
            | parser:
                MingaEditor.State.Parser.accept_highlighting(
                  state.parser,
                  Highlighting.set_highlights(%Highlighting{}, %{stale => Highlight.new()})
                )
          }
        end)

      receive do
      after
        2 -> :ok
      end

      new_state = HighlightSync.evict_inactive(state, ttl_ms: 0)

      assert Manager.buffer_id(stale, manager()) == nil
      assert Minga.Parser.Worker.resolve_buffer(id, Manager.worker_for(stale, manager())) == nil
      refute Map.has_key?(new_state.parser.highlighting.highlights, stale)
    end

    test "keeps active and explicitly protected registrations" do
      active = tracked_pid()
      protected = tracked_pid()
      active_id = register(active)
      protected_id = register(protected)
      state = base_state() |> put_active(active)

      receive do
      after
        2 -> :ok
      end

      _state = HighlightSync.evict_inactive(state, ttl_ms: 0, protected_pids: [protected])

      assert Manager.buffer_id(active, manager()) == active_id
      assert Manager.buffer_id(protected, manager()) == protected_id
    end

    test "evicting a hidden buffer's copy keeps its closed folds until its next parse's ranges are matched" do
      stale = tracked_pid()
      register(stale)
      ranges = [FoldRange.new!(0, 2)]
      window = 1 |> Window.new(stale, 24, 80) |> Window.fold_at(0, ranges)

      state =
        base_state()
        |> with_windows(window)
        |> HighlightSync.put_highlight(stale, copy_with_folds([{0, 2}]))

      receive do
      after
        2 -> :ok
      end

      state = HighlightSync.evict_inactive(state, ttl_ms: 0)
      refute Map.has_key?(state.parser.highlighting.highlights, stale)
      assert closed_folds(state) == [{0, 2}]

      # Shown again, the buffer is registered again with an empty copy, which opens nothing.
      state = HighlightSync.put_highlight(state, stale, Highlight.new())
      assert closed_folds(state) == [{0, 2}]

      # The new registration's first parse reports the same range, so the fold stays closed; a later one that does not
      # report it opens it.
      state = HighlightSync.put_highlight(state, stale, copy_with_folds([{0, 2}]))
      assert closed_folds(state) == [{0, 2}]
      state = HighlightSync.put_highlight(state, stale, copy_with_folds([{1, 2}]))
      assert closed_folds(state) == []
    end

    test "returns state unchanged when no buffers are tracked" do
      state = base_state()
      assert HighlightSync.evict_inactive(state, ttl_ms: 0) == state
    end
  end

  describe "manager-backed identity" do
    test "parser identity remains outside editor presentation state" do
      buffer = tracked_pid()
      state = base_state() |> put_active(buffer)
      id = register(buffer)

      assert Manager.buffer_id(buffer, manager()) == id

      assert state.parser.highlighting |> Map.from_struct() |> Map.keys() |> Enum.sort() ==
               [:highlights, :revisions, :syntax_overrides]
    end

    test "registrations allocate stable monotonic IDs" do
      first = tracked_pid()
      second = tracked_pid()

      first_id = register(first)
      assert register(first) == first_id
      assert register(second) == first_id + 1
    end
  end

  describe "close_buffer/2" do
    test "unregisters manager state and removes both presentation stores" do
      buffer_pid = tracked_pid()
      id = register(buffer_pid)

      state =
        base_state()
        |> then(fn state ->
          %{
            state
            | parser:
                MingaEditor.State.Parser.accept_highlighting(
                  state.parser,
                  Highlighting.set_highlights(%Highlighting{}, %{buffer_pid => Highlight.new()})
                )
          }
        end)

      new_state = HighlightSync.close_buffer(state, buffer_pid)

      assert Manager.buffer_id(buffer_pid, manager()) == nil

      assert Minga.Parser.Worker.resolve_buffer(id, Manager.worker_for(buffer_pid, manager())) ==
               nil

      refute Map.has_key?(new_state.parser.highlighting.highlights, buffer_pid)
    end

    test "cleans presentation caches even without a parser registration" do
      buffer_pid = tracked_pid()

      state =
        base_state()
        |> then(fn state ->
          %{
            state
            | parser:
                MingaEditor.State.Parser.accept_highlighting(
                  state.parser,
                  Highlighting.set_highlights(%Highlighting{}, %{buffer_pid => Highlight.new()})
                )
          }
        end)

      new_state = HighlightSync.close_buffer(state, buffer_pid)

      refute Map.has_key?(new_state.parser.highlighting.highlights, buffer_pid)
    end
  end

  defp base_state do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      parser: %MingaEditor.State.Parser{parser_manager: manager()},
      workspace: %MingaEditor.Session.State{editing: VimState.new()}
    }
  end

  defp manager, do: Process.get(:parser_manager)

  defp with_windows(state, window) do
    windows = MingaEditor.State.Windows.set_map(state.workspace.windows, %{window.id => window})
    %{state | workspace: SessionState.set_windows(state.workspace, windows)}
  end

  defp closed_folds(state) do
    [window] = Map.values(state.workspace.windows.map)
    Enum.map(MingaEditor.FoldMap.folds(window.fold_map), &{&1.start_line, &1.end_line})
  end

  defp copy_with_folds(spans), do: Minga.Test.HighlightFixture.with_folds(Highlight.new(), spans)

  defp register(pid) do
    Manager.register_buffer(pid, %BufferConfig{language: "elixir"}, server: manager())
  end

  defp tracked_pid do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    ExUnit.Callbacks.on_exit(fn -> if Process.alive?(pid), do: send(pid, :stop) end)
    pid
  end

  defp put_active(state, pid),
    do: %{
      state
      | workspace:
          SessionState.set_buffers(
            state.workspace,
            Buffers.set_active_override(state.workspace.buffers, pid)
          )
    }
end
