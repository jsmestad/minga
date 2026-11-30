defmodule MingaEditor.Handlers.HighlightHandlerTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Syntax
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Events.BufferSyntaxEvent
  alias MingaEditor.FoldMap
  alias MingaEditor.Handlers.HighlightHandler
  alias MingaEditor.HighlightSync
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Parser, as: ParserState
  alias MingaEditor.UI.Highlight
  alias MingaEditor.Window

  @spec base_state(keyword()) :: EditorState.t()
  defp base_state(opts \\ []) do
    manager = Module.concat(__MODULE__, "Parser#{System.unique_integer([:positive])}")

    start_supervised!(
      {Minga.Parser.Pool, name: manager, parser_path: "/missing/minga-parser"},
      id: {:parser_manager, manager}
    )

    state = TestHelpers.base_state(opts)
    %{state | parser: ParserState.new(manager)}
  end

  # A fresh highlight for the buffer, as a registration installs one, with no registration recorded.
  @spec with_highlight(EditorState.t(), pid()) :: EditorState.t()
  defp with_highlight(state, pid),
    do: HighlightSync.put_highlight(state, pid, Highlight.from_theme(state.appearance.theme))

  # A fresh highlight, as a new parser registration `generation` of the buffer installs one.
  defp registered(state, pid, generation \\ make_ref()),
    do: {with_highlight(state, pid), generation}

  # The buffer's syntax as it publishes it: the result of `version` of `generation`, parsed from change `parsed`.
  defp publication(generation, version, parsed, lines) do
    parse = {generation, version, parsed}

    {:accepted, syntax} =
      generation |> Syntax.for_registration() |> Syntax.accept_names(parse, ["keyword", "string"])

    {:accepted, syntax} = Syntax.accept_result(syntax, parse, lines, parsed)
    syntax
  end

  defp published(buffer, syntax, deltas \\ []),
    do:
      {:minga_event, :buffer_syntax_changed,
       %BufferSyntaxEvent{buffer: buffer, syntax: syntax, deltas: deltas}}

  defp completed(syntax) do
    {:accepted, completed} = Syntax.accept_completion(syntax, Syntax.parse(syntax))
    completed
  end

  defp conceals_changed(buffer),
    do:
      {:minga_event, :buffer_conceals_changed,
       %Minga.Events.BufferConcealsChangedEvent{buffer: buffer}}

  # The buffer's syntax after the parse whose records `syntax` holds sent `spans` as its fold ranges and completed.
  defp folded(syntax, spans) do
    ranges = Enum.map(spans, fn {first, last} -> FoldRange.new!(first, last) end)
    {:accepted, syntax} = Syntax.accept_folds(syntax, Syntax.parse(syntax), ranges)
    completed(syntax)
  end

  defp spans(ranges), do: Enum.map(ranges, &{&1.start_line, &1.end_line})

  defp window_fold_ranges(state, id),
    do: spans(HighlightSync.fold_ranges(state, Map.fetch!(state.workspace.windows.map, id)))

  defp suspended_folds(state, id),
    do: spans(Map.fetch!(state.workspace.windows.map, id).suspended_folds)

  # The active buffer's completed parse with fold ranges `spans`, every one of them closed in the active window.
  defp closed_fold_state(spans) do
    state = base_state()
    buffer = active_buffer(state)
    id = state.workspace.windows.active
    {state, generation} = registered(state, buffer)
    lines = List.to_tuple([record(0) | List.duplicate("", 3)])
    result = folded(publication(generation, 1, 0, lines), spans)
    state = apply_message(state, published(buffer, result))

    # The buffer's first copy guessed the change it heard; hearing change 0, as the windows have, confirms it.
    heard = state |> HighlightSync.get_highlight(buffer) |> Highlight.apply_buffer_change(nil, 0)
    state = HighlightSync.put_highlight(state, buffer, heard)
    assert Highlight.folds_settled?(heard)

    windows =
      MingaEditor.State.Windows.fold_all(
        state.workspace.windows,
        id,
        HighlightSync.parser_fold_ranges(state, buffer)
      )

    state = %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
    assert closed_folds(state, id) == spans
    {state, buffer, id, generation, result}
  end

  defp closed_folds(state, id),
    do: spans(FoldMap.folds(Map.fetch!(state.workspace.windows.map, id).fold_map))

  describe "setup and parser lifecycle" do
    test "setup, parser status, eviction, and catch-all messages return the expected effects" do
      state = base_state()

      # Setting up a buffer's highlighting does not ask for semantic tokens.
      # The language server's synced document does (#4483).
      {_, setup_effects} = HighlightHandler.handle(state, :setup_highlight)
      assert setup_effects == []

      {crashed, effects} =
        HighlightHandler.handle(base_state(), {:minga_highlight, {:parser_crashed, 0, []}})

      assert crashed.parser.parser_status == :restarting
      assert effects == []

      restart_base = base_state()
      buffer = active_buffer(restart_base)
      {restart_base, _generation} = registered(restart_base, buffer)
      restarted_state = mark_parser_restarting(restart_base)

      {restarted, effects} =
        HighlightHandler.handle(
          restarted_state,
          {:minga_highlight, {:parser_restarted, 0, [buffer]}}
        )

      assert restarted.parser.parser_status == :available

      assert Enum.all?(Map.values(restarted.workspace.windows.map), fn %Window{} = window ->
               match?(%MingaEditor.Window.RenderCache{}, window.render_cache)
             end)

      assert {:log_message, "Parser restarted, syntax highlighting recovered"} in effects

      {unavailable, effects} =
        HighlightHandler.handle(base_state(), {:minga_highlight, {:parser_unavailable, 0}})

      # The worker's warning is the one *Messages* line, so the status changes without another.
      assert unavailable.parser.parser_status == :unavailable
      assert effects == []

      {_, headless_effects} = HighlightHandler.handle(base_state(), :evict_parser_trees)
      refute {:evict_parser_trees_timer} in headless_effects

      tui_state = base_state(backend: :tui)
      {_, tui_effects} = HighlightHandler.handle(tui_state, :evict_parser_trees)
      assert {:evict_parser_trees_timer} in tui_effects

      catch_all_state = base_state()

      assert {^catch_all_state, []} =
               HighlightHandler.handle(catch_all_state, {:minga_highlight, :unknown_event})
    end

    test "grammar and port log messages are translated to log effects" do
      success_state = base_state()

      assert {^success_state, [{:log, :editor, :info, "Grammar loaded: elixir"}]} =
               HighlightHandler.handle(
                 success_state,
                 {:minga_highlight, {:grammar_loaded, true, "elixir"}}
               )

      failure_state = base_state()

      assert {^failure_state, [{:log, :editor, :warning, "Grammar failed to load: unknown"}]} =
               HighlightHandler.handle(
                 failure_state,
                 {:minga_highlight, {:grammar_loaded, false, "unknown"}}
               )

      {_, parser_effects} =
        HighlightHandler.handle(
          base_state(),
          {:minga_highlight, {:log_message, :info, "test msg"}}
        )

      assert {:log_message, "[PARSER/info] test msg"} in parser_effects

      {_, input_effects} =
        HighlightHandler.handle(base_state(), {:minga_input, {:log_message, :info, "test msg"}})

      assert Enum.any?(input_effects, fn
               {:log_message, msg} -> String.contains?(msg, "test msg")
               _ -> false
             end)
    end
  end

  describe "the buffer's published syntax" do
    test "capture names arrive with the publication, for active and non-active buffers" do
      state = base_state()
      buf = active_buffer(state)
      {state, generation} = registered(state, buf)
      {state, other_buf} = state_with_other_buffer(state)
      state = with_highlight(state, other_buf)

      state =
        state
        |> apply_message(published(buf, publication(generation, 1, 0, {""})))
        |> apply_message(published(other_buf, publication(make_ref(), 1, 0, {""})))

      for buffer <- [buf, other_buf] do
        assert Highlight.capture_names(HighlightSync.get_highlight(state, buffer)) ==
                 {"keyword", "string"}
      end
    end

    test "a changed store draws a frame for a shown buffer, and asks the active one for prettification" do
      state = base_state()
      buf = active_buffer(state)
      {state, generation} = registered(state, buf)
      result = publication(generation, 1, 0, {record(0)})

      {new_state, effects} = HighlightHandler.handle(state, published(buf, result))
      assert Highlight.has_line_spans?(HighlightSync.get_highlight(new_state, buf))
      assert effects == [{:prettify_symbols, buf}, :render]

      # A completed parse publishes the same records again, which changes no line and draws nothing.
      {settled, effects} = HighlightHandler.handle(new_state, published(buf, completed(result)))
      assert effects == []
      assert Highlight.parse_settled?(HighlightSync.get_highlight(settled, buf))

      {visible_state, visible_buf} = state_with_visible_other_buffer(base_state())
      visible_state = with_highlight(visible_state, visible_buf)

      assert {_, [:render]} =
               HighlightHandler.handle(
                 visible_state,
                 published(visible_buf, publication(make_ref(), 1, 0, {record(0)}))
               )

      {hidden_state, hidden_buf} = state_with_other_buffer(base_state())
      hidden_state = with_highlight(hidden_state, hidden_buf)

      assert {_, []} =
               HighlightHandler.handle(
                 hidden_state,
                 published(hidden_buf, publication(make_ref(), 1, 0, {record(0)}))
               )
    end

    test "the same result published again is compared line by line and finds nothing changed" do
      state = base_state()
      buffer = active_buffer(state)
      {state, generation} = registered(state, buffer)
      lines = {record(2), ""}

      state = apply_message(state, published(buffer, publication(generation, 3, 0, lines)))
      highlight = HighlightSync.get_highlight(state, buffer)
      assert Highlight.matches?(highlight, 0)

      {again, [_prettify, :render]} =
        HighlightHandler.handle(state, published(buffer, publication(generation, 4, 0, lines)))

      again = HighlightSync.get_highlight(again, buffer)
      assert Highlight.lines_changed_since(again, Highlight.cursor(highlight)) == []
    end

    test "a result with no records withdraws the buffer's colors and repaints every line" do
      state = base_state()
      buffer = active_buffer(state)
      {state, generation} = registered(state, buffer)

      state = apply_message(state, published(buffer, publication(generation, 1, 0, {record(0)})))
      highlighted = HighlightSync.get_highlight(state, buffer)
      assert Highlight.has_line_spans?(highlighted)

      {state, effects} =
        HighlightHandler.handle(state, published(buffer, publication(generation, 2, 0, {})))

      cleared = HighlightSync.get_highlight(state, buffer)
      refute Highlight.has_line_spans?(cleared)
      assert :render in effects
      assert Highlight.lines_changed_since(cleared, Highlight.cursor(highlighted)) == :all
    end

    # The buffer queued the :buffer_changed of an edit before it published a result parsed from that edit's text.
    test "a publication racing a deferred buffer change ends with the right colors on every line" do
      state = base_state()
      buffer = active_buffer(state)
      {state, generation} = registered(state, buffer)
      line_break = Minga.Buffer.EditDelta.insertion(0, {0, 0}, "\n", {1, 0})

      state =
        apply_message(
          state,
          published(buffer, publication(generation, 1, 0, {record(0), record(1)}))
        )

      # The next result was parsed from change 1, the line break; a second line break followed before it published.
      racing = publication(generation, 2, 1, {"", record(1), record(0)})
      state = apply_message(state, published(buffer, racing, [line_break]))

      state =
        Enum.reduce([1, 2], state, fn sequence, state ->
          highlight =
            state
            |> HighlightSync.get_highlight(buffer)
            |> Highlight.apply_buffer_change(line_break, sequence)

          HighlightSync.put_highlight(state, buffer, highlight)
        end)

      highlight = HighlightSync.get_highlight(state, buffer)
      assert highlight.pending == nil
      assert capture_ids(highlight, 4) == [nil, nil, 1, 0]
    end

    test "a publication for a buffer the Editor has no highlight for changes nothing" do
      state = base_state()
      buffer = active_buffer(state)

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 published(buffer, publication(make_ref(), 1, 0, {""}))
               )
    end

    test "the buffer's changed conceals draw a frame when a window shows the buffer, and none otherwise" do
      state = base_state()
      buf = active_buffer(state)

      assert {^state, [:render]} = HighlightHandler.handle(state, conceals_changed(buf))

      {hidden_state, hidden_buf} = state_with_other_buffer(base_state())

      assert {^hidden_state, []} =
               HighlightHandler.handle(hidden_state, conceals_changed(hidden_buf))
    end
  end

  describe "fold ranges (#4314)" do
    test "a completed parse that brings fold ranges draws a frame, so the gutter draws them without a key press" do
      state = base_state()
      buf = active_buffer(state)
      {state, generation} = registered(state, buf)
      result = publication(generation, 1, 0, {record(0), "", ""})

      state = apply_message(state, published(buf, result))
      {state, effects} = HighlightHandler.handle(state, published(buf, folded(result, [{0, 2}])))

      assert effects == [:render]
      assert window_fold_ranges(state, state.workspace.windows.active) == [{0, 2}]

      # The same ranges published again draw nothing.
      assert {_state, []} =
               HighlightHandler.handle(state, published(buf, folded(result, [{0, 2}])))
    end

    test "every window that shows the buffer folds by the copy's ranges, a window shown later at once" do
      {state, other_buf} = state_with_visible_other_buffer(base_state())
      {state, generation} = registered(state, other_buf)
      result = folded(publication(generation, 1, 0, {record(0), "", ""}), [{0, 2}])

      {state, effects} = HighlightHandler.handle(state, published(other_buf, result))
      assert :render in effects
      assert window_fold_ranges(state, 2) == [{0, 2}]
      assert window_fold_ranges(state, state.workspace.windows.active) == []

      # A split that starts showing the buffer folds by the same ranges without waiting for a parse.
      split = Window.new(3, other_buf, 24, 80)
      assert spans(HighlightSync.fold_ranges(state, split)) == [{0, 2}]
    end

    test "new fold ranges keep each showing window's closed folds that still match, and open the rest" do
      state = base_state()
      buf = active_buffer(state)
      id = state.workspace.windows.active
      {state, generation} = registered(state, buf)
      first = folded(publication(generation, 1, 0, {record(0), "", "", "", ""}), [{0, 1}, {2, 4}])
      state = apply_message(state, published(buf, first))

      windows =
        state.workspace.windows
        |> MingaEditor.State.Windows.fold_at(id, 0, HighlightSync.parser_fold_ranges(state, buf))
        |> MingaEditor.State.Windows.fold_at(id, 3, HighlightSync.parser_fold_ranges(state, buf))

      state = %{
        state
        | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)
      }

      assert closed_folds(state, id) == [{0, 1}, {2, 4}]

      # The next parse reports lines 2 to 4 still, and no longer lines 0 to 1.
      second = folded(publication(generation, 2, 0, {record(0), "", "", "", ""}), [{2, 4}])
      state = apply_message(state, published(buf, second))
      assert closed_folds(state, id) == [{2, 4}]
    end
  end

  # The parser manager's syntax off (#4553): the buffer withdraws its syntax, with every output of its parses, and
  # publishes that.
  describe "a buffer with syntax off" do
    # {case, buffer changes the Editor followed after the stored result at sequence 3}
    @store_cases [
      {"the copy at the result's sequence", []},
      {"the copy ahead of the result, after edits", [4, 5, 6]}
    ]

    for {name, changes} <- @store_cases do
      @tag changes: changes
      test "is painted with no syntax records once the withdrawn syntax is published: #{name}",
           %{changes: changes} do
        {state, buffer, generation, result} = highlighted_state()
        state = apply_changes(state, buffer, changes)
        {:ok, cleared} = Syntax.clear_syntax(result, generation)

        {state, effects} =
          state
          |> apply_message({:minga_highlight, {:parser_crashed, 0, [buffer]}})
          |> apply_message({:minga_highlight, {:parser_restarted, 0, [buffer]}})
          |> HighlightHandler.handle(published(buffer, cleared, :unavailable))

        highlight = HighlightSync.get_highlight(state, buffer)
        refute Highlight.has_line_spans?(highlight)
        assert [{"abc", _face}] = Highlight.styles_for_line(highlight, 0, "abc", nil)
        assert Highlight.parse_settled?(highlight)
        assert {:prettify_symbols, buffer} in effects
        assert :render in effects
      end
    end

    test "loses the fold ranges of its old parses, and draws its closed folds open until a parse names them again" do
      {state, buffer, id, generation, result} = closed_fold_state([{0, 1}])

      {:ok, cleared} = Syntax.clear_syntax(result, generation)
      {state, effects} = HighlightHandler.handle(state, published(buffer, cleared, :unavailable))

      assert window_fold_ranges(state, id) == []
      assert closed_folds(state, id) == []
      assert suspended_folds(state, id) == [{0, 1}]
      assert :render in effects

      # Syntax on again is a new registration, and its first parse reports the same range: the fold closes again.
      generation = make_ref()
      state = apply_message(state, published(buffer, Syntax.for_registration(generation)))
      reparsed = folded(publication(generation, 1, 0, {record(0), ""}), [{0, 1}])
      state = apply_message(state, published(buffer, reparsed))
      assert closed_folds(state, id) == [{0, 1}]
      assert suspended_folds(state, id) == []
    end

    test "a withdrawn syntax published for a buffer no window shows clears its prettify conceals" do
      {state, hidden} = state_with_other_buffer(base_state())
      {state, generation} = registered(state, hidden)
      result = publication(generation, 1, 0, {record(0)})
      state = apply_message(state, published(hidden, result))
      {:ok, cleared} = Syntax.clear_syntax(result, generation)

      {_state, effects} = HighlightHandler.handle(state, published(hidden, cleared, :unavailable))
      assert effects == [{:prettify_symbols, hidden}]
    end

    test "its next result from the restarted parser is adopted and painted" do
      {state, buffer, generation, result} = highlighted_state()
      state = apply_changes(state, buffer, [4, 5])
      {:ok, cleared} = Syntax.clear_syntax(result, generation)

      state =
        state
        |> apply_message({:minga_highlight, {:parser_restarted, 0, [buffer]}})
        |> apply_message(published(buffer, cleared, :unavailable))

      refute Highlight.has_line_spans?(HighlightSync.get_highlight(state, buffer))

      # The edit that released it is sequence 6, and the restarted parser's first parse reads it.
      state = apply_changes(state, buffer, [6])

      {state, effects} =
        HighlightHandler.handle(
          state,
          published(buffer, publication(generation, 1, 6, {record(1)}))
        )

      highlight = HighlightSync.get_highlight(state, buffer)
      assert Highlight.has_line_spans?(highlight)
      assert Highlight.matches?(highlight, 6)
      assert :render in effects
    end
  end

  # AC 1 of #4569: a reparse of the same text keeps the user's closed folds whose ranges still match, whatever withdrew
  # the old ranges in between; AC 3: no range of the old parse is shown meanwhile.
  describe "closed folds across a new registration or a parser restart" do
    for transition <- [:registration, :restart] do
      @tag transition: transition
      test "a reparse of the same text closes the fold again: #{transition}", %{
        transition: transition
      } do
        {state, buffer, id, generation, result} = closed_fold_state([{0, 1}, {2, 3}])

        {withdrawn, generation} =
          case transition do
            :registration -> {Syntax.for_registration(make_ref()), nil}
            :restart -> {Syntax.reset_parser_version(result), generation}
          end

        state = apply_message(state, published(buffer, withdrawn))
        assert window_fold_ranges(state, id) == []
        assert closed_folds(state, id) == []

        generation = generation || Syntax.parser_generation(withdrawn)

        # The reparse reports the first range only.
        reparsed = folded(publication(generation, 1, 0, {record(0), "", "", ""}), [{0, 1}])
        state = apply_message(state, published(buffer, reparsed))
        assert closed_folds(state, id) == [{0, 1}]
        assert suspended_folds(state, id) == []
      end
    end

    # The user types `O` above the fold while the new registration's first parse is in flight. The buffer handles the
    # edit before the queued parse output, so both publications carry the edit's delta and reach the Editor before the
    # edit's :buffer_changed does.
    test "an edit racing the first parse moves the fold once, and the parse closes it again" do
      {state, buffer, id, _generation, _result} = closed_fold_state([{10, 20}])
      generation = make_ref()
      state = apply_message(state, published(buffer, Syntax.for_registration(generation)))
      assert closed_folds(state, id) == []

      opened_above = Minga.Buffer.EditDelta.insertion(0, {5, 0}, "\n", {6, 0})
      lines = List.to_tuple([record(0) | List.duplicate("", 3)])
      parse = publication(generation, 1, 0, lines)
      state = apply_message(state, published(buffer, parse, [opened_above]))
      state = apply_message(state, published(buffer, folded(parse, [{10, 20}]), [opened_above]))

      # The copy's ranges describe the text the window's folds have followed, so the fold closes again at once.
      assert closed_folds(state, id) == [{10, 20}]

      change = %Minga.Events.BufferChangedEvent{
        buffer: buffer,
        source: :user,
        sequence: 1,
        delta: opened_above
      }

      {state, _effects} =
        MingaEditor.Handlers.FileEventHandler.handle(
          state,
          {:minga_event, :buffer_changed, change}
        )

      assert closed_folds(state, id) == [{11, 21}]
      assert window_fold_ranges(state, id) == [{11, 21}]
    end

    # The buffer was evicted while hidden, so the copy that shows it again has no predecessor and must guess the change
    # it heard. The same edit races its first parse.
    test "an edit racing the first parse of a copy with no predecessor never drops the closed fold" do
      {state, buffer, id, _generation, _result} = closed_fold_state([{10, 20}])

      # Eviction drops the copy; showing the buffer again installs a new one.
      state = %{state | parser: ParserState.retire_buffer(state.parser, buffer)}

      state =
        HighlightSync.put_highlight(state, buffer, Highlight.from_theme(state.appearance.theme))

      assert closed_folds(state, id) == [{10, 20}]

      generation = make_ref()
      state = apply_message(state, published(buffer, Syntax.for_registration(generation)))
      opened_above = Minga.Buffer.EditDelta.insertion(0, {5, 0}, "\n", {6, 0})
      lines = List.to_tuple([record(0) | List.duplicate("", 3)])
      parse = publication(generation, 1, 0, lines)
      state = apply_message(state, published(buffer, parse, [opened_above]))
      state = apply_message(state, published(buffer, folded(parse, [{10, 20}]), [opened_above]))

      # The copy guessed it heard the edit; the window has not. The fold waits open instead of being dropped.
      assert closed_folds(state, id) == []
      assert suspended_folds(state, id) == [{10, 20}]

      change = %Minga.Events.BufferChangedEvent{
        buffer: buffer,
        source: :user,
        sequence: 1,
        delta: opened_above
      }

      {state, _effects} =
        MingaEditor.Handlers.FileEventHandler.handle(
          state,
          {:minga_event, :buffer_changed, change}
        )

      # Hearing the edit confirms the guess, and the settled ranges close the moved fold again.
      assert closed_folds(state, id) == [{11, 21}]
      assert suspended_folds(state, id) == []
      assert window_fold_ranges(state, id) == [{11, 21}]
    end

    test "a file type change whose ranges do not name the fold opens it for good" do
      {state, buffer, id, _generation, _result} = closed_fold_state([{0, 1}])
      generation = make_ref()
      state = apply_message(state, published(buffer, Syntax.for_registration(generation)))

      other_language = folded(publication(generation, 1, 0, {record(0), "", ""}), [{0, 2}])
      state = apply_message(state, published(buffer, other_language))
      assert closed_folds(state, id) == []
      assert suspended_folds(state, id) == []
      assert window_fold_ranges(state, id) == [{0, 2}]
    end
  end

  describe "a parser restart" do
    test "drops the old program's fold ranges, and takes the new program's first ones, at version 1" do
      state = base_state()
      buffer = active_buffer(state)
      id = state.workspace.windows.active
      {state, generation} = registered(state, buffer)
      result = folded(publication(generation, 4, 0, {record(0), ""}), [{0, 1}])
      state = apply_message(state, published(buffer, result))
      assert window_fold_ranges(state, id) == [{0, 1}]

      restarted = Syntax.reset_parser_version(result)

      state =
        state
        |> apply_message({:minga_highlight, {:parser_restarted, 0, [buffer]}})
        |> apply_message(published(buffer, restarted))

      assert window_fold_ranges(state, id) == []

      {:accepted, first} = Syntax.accept_result(restarted, {generation, 1, 0}, {record(0), ""}, 0)
      state = apply_message(state, published(buffer, folded(first, [{0, 1}])))
      assert window_fold_ranges(state, id) == [{0, 1}]
    end
  end

  # Each parser program of the pool reports its own crashes and restarts (#4560).
  describe "a pool of parser programs" do
    test "a restart leaves the buffers of the other programs as they are" do
      {state, buffer, _generation, _result} = highlighted_state()
      {state, other} = state_with_other_buffer(state)
      {state, _other_generation} = registered(state, other)

      kept = HighlightSync.get_highlight(state, other)

      state =
        state
        |> apply_message({:minga_highlight, {:parser_crashed, 1, [buffer]}})
        |> apply_message({:minga_highlight, {:parser_restarted, 1, [buffer]}})

      assert HighlightSync.get_highlight(state, other) == kept
    end

    # {events in order, the status the status bar shows}
    @status_cases [
      {[], :available},
      {[{:parser_crashed, 1, []}], :restarting},
      {[{:parser_crashed, 1, []}, {:parser_restarted, 1, []}], :available},
      {[{:parser_crashed, 0, []}, {:parser_unavailable, 1}], :unavailable},
      {[{:parser_unavailable, 1}, {:parser_crashed, 0, []}, {:parser_restarted, 0, []}],
       :unavailable},
      {[{:parser_crashed, 0, []}, {:parser_crashed, 2, []}, {:parser_restarted, 0, []}],
       :restarting}
    ]

    for {{events, expected}, index} <- Enum.with_index(@status_cases) do
      @tag events: events, expected: expected
      test "the status bar shows the worst program's status, case #{index}: #{expected}", ctx do
        state =
          Enum.reduce(ctx.events, base_state(), &apply_message(&2, {:minga_highlight, &1}))

        assert state.parser.parser_status == ctx.expected
      end
    end
  end

  # An active buffer whose parser registration `generation` published one completed result (version 4, sequence 3)
  # with a record on line 0.
  defp highlighted_state do
    state = base_state()
    buffer = active_buffer(state)
    {state, generation} = registered(state, buffer)
    result = completed(publication(generation, 4, 3, {record(0)}))
    state = apply_changes(state, buffer, [1, 2, 3])
    state = apply_message(state, published(buffer, result))

    assert Highlight.has_line_spans?(HighlightSync.get_highlight(state, buffer))
    {state, buffer, generation, result}
  end

  # The buffer changes the Editor's copy follows, each typing one character on line 0.
  defp apply_changes(state, buffer, sequences) do
    Enum.reduce(sequences, state, fn sequence, state ->
      delta = Minga.Buffer.EditDelta.insertion(0, {0, 0}, "x", {0, 1})

      highlight =
        state
        |> HighlightSync.get_highlight(buffer)
        |> Highlight.apply_buffer_change(delta, sequence)

      HighlightSync.put_highlight(state, buffer, highlight)
    end)
  end

  defp record(capture_id), do: <<0::32, 1::32, 1::32, capture_id::16, 0::16, 0::16, 0::8>>

  defp capture_ids(highlight, count) do
    for line <- 0..(count - 1) do
      case Syntax.records(Highlight.syntax(highlight), line) do
        [record | _] -> record.capture_id
        [] -> nil
      end
    end
  end

  defp active_buffer(state), do: state.workspace.buffers.active

  # Applies the state transition only; the effects (rendering, logs) are not under test.
  defp apply_message(state, message), do: state |> HighlightHandler.handle(message) |> elem(0)

  defp state_with_other_buffer(state) do
    {:ok, other_buf} = Minga.Buffer.Process.start_link(content: "other")
    {state, other_buf}
  end

  defp state_with_visible_other_buffer(state) do
    {:ok, other_buf} = Minga.Buffer.Process.start_link(content: "other")
    window = Window.new(2, other_buf, 24, 80)

    windows = %{
      state.workspace.windows
      | map: Map.put(state.workspace.windows.map, 2, window),
        next_id: 3
    }

    {%{state | workspace: %{state.workspace | windows: windows}}, other_buf}
  end

  defp mark_parser_restarting(state),
    do: %{state | parser: ParserState.report_status(state.parser, :restarting)}
end
