defmodule MingaEditor.Handlers.HighlightHandlerTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.Syntax
  alias Minga.Events.BufferSyntaxEvent
  alias Minga.Parser.EventCorrelation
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

  # A fresh highlight and the registration `generation` the parser replied with.
  defp registered(state, pid, generation \\ make_ref()) do
    state = with_highlight(state, pid)

    {%{state | parser: ParserState.record_registration(state.parser, pid, generation, 0)},
     generation}
  end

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

  defp folds(buffer, generation, version, sequence, ranges),
    do:
      {:minga_highlight,
       {:buffer_event, buffer, EventCorrelation.new(generation, version, sequence),
        {:fold_ranges, ranges}}}

  describe "setup and parser lifecycle" do
    test "a parser restart forgets the injected regions the old parser reported" do
      state = base_state()
      buffer = active_buffer(state)

      state = %{
        state
        | parser:
            ParserState.accept_injection_ranges(state.parser, %{
              buffer => [:reported_by_old_parser]
            })
      }

      {restarted, _effects} =
        state
        |> with_highlight(buffer)
        |> mark_parser_restarting()
        |> HighlightHandler.handle({:minga_highlight, {:parser_restarted, 0, [buffer]}})

      assert restarted.parser.injection_ranges == %{}
    end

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
      {restart_base, generation} = registered(restart_base, buffer)
      {:ok, parser} = ParserState.admit_parse_event(restart_base.parser, buffer, generation, 5)
      restarted_state = mark_parser_restarting(%{restart_base | parser: parser})

      {restarted, effects} =
        HighlightHandler.handle(
          restarted_state,
          {:minga_highlight, {:parser_restarted, 0, [buffer]}}
        )

      assert restarted.parser.parser_status == :available

      assert Enum.all?(Map.values(restarted.workspace.windows.map), fn %Window{} = window ->
               match?(%MingaEditor.Window.RenderCache{}, window.render_cache)
             end)

      # The new parser counts versions from 1 again, so its first parse's fold ranges are taken.
      assert restarted.parser.registrations[buffer] == {generation, 0}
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

    test "queued parser events cannot recreate removed presentation state" do
      state = base_state()
      buffer = active_buffer(state)
      spans = [%{start_byte: 0, end_byte: 1, replacement: ""}]

      assert {^state, []} =
               HighlightHandler.handle(state, folds(buffer, make_ref(), 1, 0, [{0, 1}]))

      assert {^state, []} =
               HighlightHandler.handle(state, {:minga_highlight, {:injection_ranges, buffer, []}})

      assert {^state, []} =
               HighlightHandler.handle(state, {:minga_highlight, {:conceal_spans, buffer, spans}})
    end

    test "injection ranges update only the public highlight state" do
      state = base_state()
      buf = active_buffer(state)
      state = with_highlight(state, buf)
      ranges = [%{start: 0, end: 10, language: "elixir"}]

      {new_state, []} =
        HighlightHandler.handle(state, {:minga_highlight, {:injection_ranges, buf, ranges}})

      assert new_state.parser.injection_ranges[buf] == ranges
    end

    test "conceal spans produce visible-buffer effects and skip invisible buffers" do
      state = base_state()
      buf = active_buffer(state)
      state = with_highlight(state, buf)
      spans = [%{start_byte: 0, end_byte: 5, replacement: ""}]

      {_, effects} =
        HighlightHandler.handle(state, {:minga_highlight, {:conceal_spans, buf, spans}})

      assert effects == [{:conceal_spans, buf, spans}, :render]

      # A buffer no window shows still takes its conceals, without a frame.
      {hidden_state, hidden_buf} = state_with_other_buffer(base_state())
      hidden_state = with_highlight(hidden_state, hidden_buf)

      dispatch_state =
        HighlightHandler.dispatch(
          hidden_state,
          {:minga_highlight, {:conceal_spans, hidden_buf, spans}}
        )

      [conceal] = Buffer.decorations(hidden_buf).conceal_ranges

      assert dispatch_state == hidden_state
      assert conceal.start_pos == {0, 0}
      assert conceal.end_pos == {0, 5}
      assert conceal.replacement == nil
      assert conceal.group == :ts_conceal
    end
  end

  describe "conceal spans" do
    test "a parse result places conceals without the Editor reading the buffer, at the positions it used to" do
      content = "héllo wörld\n\n  ünïcode → line\nlast"
      buf = start_supervised!({Minga.Buffer.Process, content: content}, id: :conceal_buffer)
      state = with_highlight(base_state(), buf)
      size = byte_size(content)
      second_line = byte_size("héllo wörld\n\n")

      spans = [
        %{start_byte: 1, end_byte: 3, replacement: "e"},
        %{start_byte: 7, end_byte: 13, replacement: ""},
        %{start_byte: second_line + 2, end_byte: second_line + 9, replacement: "u"},
        %{start_byte: size - 2, end_byte: size, replacement: "·"},
        %{start_byte: size + 3, end_byte: size + 5, replacement: "x"}
      ]

      calls =
        trace_buffer_calls(buf, fn ->
          HighlightHandler.dispatch(state, {:minga_highlight, {:conceal_spans, buf, spans}})
        end)

      refute :content in calls
      assert [{:batch_decorations_by_byte, _fun}] = calls

      lines = String.split(content, "\n")

      expected =
        Enum.map(spans, fn span ->
          {Minga.Core.Unicode.position_at_byte_offset(lines, span.start_byte),
           Minga.Core.Unicode.position_at_byte_offset(lines, span.end_byte),
           if(span.replacement == "", do: nil, else: span.replacement)}
        end)

      placed =
        Enum.map(Buffer.decorations(buf).conceal_ranges, fn conceal ->
          assert conceal.group == :ts_conceal
          {conceal.start_pos, conceal.end_pos, conceal.replacement}
        end)

      assert Enum.sort(placed) == Enum.sort(expected)
    end
  end

  describe "fold ranges (#4314)" do
    test "fold ranges for a shown buffer schedule a frame, so the gutter draws them without a key press" do
      state = base_state()
      buf = active_buffer(state)

      assert {^state, []} = HighlightHandler.handle(state, folds(buf, make_ref(), 1, 0, [{0, 5}]))

      {_state, effects} =
        HighlightHandler.handle(state, {:minga_highlight, {:fold_ranges, buf, [{0, 5}]}})

      assert :render in effects
    end

    test "fold ranges a parse computed before a newer change to the buffer are ignored and draw no frame" do
      state = base_state()
      buffer = active_buffer(state)
      {state, generation} = registered(state, buffer)

      change = %Minga.Events.BufferChangedEvent{buffer: buffer, source: :user, sequence: 2}

      {windows, false} =
        MingaEditor.State.Windows.apply_buffer_change(state.workspace.windows, change)

      state = %{
        state
        | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)
      }

      {stale_state, effects} =
        HighlightHandler.handle(state, folds(buffer, generation, 1, 1, [{0, 5}]))

      refute :render in effects
      assert active_window(stale_state).fold_ranges == []

      {current_state, effects} =
        HighlightHandler.handle(stale_state, folds(buffer, generation, 2, 2, [{0, 5}]))

      assert :render in effects
      assert [%{start_line: 0, end_line: 5}] = active_window(current_state).fold_ranges
    end

    test "every window that shows the buffer takes its fold ranges, the active one or not" do
      {state, other_buf} = state_with_visible_other_buffer(base_state())

      {new_state, effects} =
        HighlightHandler.handle(state, {:minga_highlight, {:fold_ranges, other_buf, [{0, 5}]}})

      assert :render in effects

      assert [%{start_line: 0, end_line: 5}] =
               Map.fetch!(new_state.workspace.windows.map, 2).fold_ranges

      assert active_window(new_state).fold_ranges == []
    end

    test "parse events of another registration generation, or of a superseded parse, are dropped" do
      state = base_state()
      buffer = active_buffer(state)
      {state, generation} = registered(state, buffer)

      foreign =
        {:minga_highlight,
         {:buffer_event, buffer, EventCorrelation.new(make_ref(), 1), :parse_complete}}

      assert {^state, []} = HighlightHandler.handle(state, foreign)

      assert {^state, []} =
               HighlightHandler.handle(state, folds(buffer, make_ref(), 1, 0, [{0, 9}]))

      # The edit's parse (version 2) arrived; a late result of the parse before the edit (version 1) follows.
      state = apply_message(state, folds(buffer, generation, 2, 0, [{0, 3}]))

      assert {^state, []} =
               HighlightHandler.handle(state, folds(buffer, generation, 1, 0, [{0, 9}]))

      assert [%{start_line: 0, end_line: 3}] = active_window(state).fold_ranges
    end
  end

  describe "window metadata" do
    test "fold ranges update the active window and ignore invisible buffers" do
      state = base_state()
      buf = active_buffer(state)

      {new_state, _effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight, {:fold_ranges, buf, [{0, 5}, {10, 15}]}}
        )

      assert Enum.count(active_window(new_state).fold_ranges) == 2

      {other_state, other_buf} = state_with_other_buffer(base_state())

      assert {^other_state, []} =
               HighlightHandler.handle(
                 other_state,
                 {:minga_highlight, {:fold_ranges, other_buf, [{0, 5}]}}
               )
    end
  end

  # The parser manager's syntax off (#4553): the buffer withdraws its syntax and publishes that, and the Editor drops
  # what else the old parses produced.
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
          |> apply_message({:minga_highlight, {:syntax_unavailable, buffer, generation}})
          |> HighlightHandler.handle(published(buffer, cleared, :unavailable))

        highlight = HighlightSync.get_highlight(state, buffer)
        refute Highlight.has_line_spans?(highlight)
        assert [{"abc", _face}] = Highlight.styles_for_line(highlight, 0, "abc", nil)
        assert Highlight.parse_settled?(highlight)
        assert {:prettify_symbols, buffer} in effects
        assert :render in effects
      end
    end

    test "loses the fold ranges, tree-sitter conceals and injected regions of its old parses" do
      {state, buffer, generation, _result} = highlighted_state()
      regions = [%{start: 0, end: 1, language: "elixir"}]

      state =
        state
        |> apply_message({:minga_highlight, {:fold_ranges, buffer, [{0, 1}]}})
        |> apply_message({:minga_highlight, {:injection_ranges, buffer, regions}})

      assert [_fold] = active_window(state).fold_ranges
      assert state.parser.injection_ranges[buffer] == regions

      {state, effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight, {:syntax_unavailable, buffer, generation}}
        )

      assert active_window(state).fold_ranges == []
      refute Map.has_key?(state.parser.injection_ranges, buffer)

      # An empty conceal list replaces the buffer's tree-sitter conceal group with nothing.
      assert {:conceal_spans, buffer, []} in effects
      assert :render in effects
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

    test "the conceal effect it returns removes the buffer's tree-sitter conceals" do
      {state, hidden} = state_with_other_buffer(base_state())
      state = with_highlight(state, hidden)
      conceal = %{start_byte: 0, end_byte: 1, replacement: ""}

      state =
        HighlightHandler.dispatch(state, {:minga_highlight, {:conceal_spans, hidden, [conceal]}})

      assert [%{group: :ts_conceal}] = Buffer.decorations(hidden).conceal_ranges

      HighlightHandler.dispatch(state, {:minga_highlight, {:conceal_spans, hidden, []}})
      assert Buffer.decorations(hidden).conceal_ranges == []
    end

    test "a signal for another registration generation changes nothing" do
      {state, buffer, _generation, _result} = highlighted_state()

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight, {:syntax_unavailable, buffer, make_ref()}}
               )
    end

    test "its next result from the restarted parser is adopted and painted" do
      {state, buffer, generation, result} = highlighted_state()
      state = apply_changes(state, buffer, [4, 5])
      {:ok, cleared} = Syntax.clear_syntax(result, generation)

      state =
        state
        |> apply_message({:minga_highlight, {:parser_restarted, 0, [buffer]}})
        |> apply_message({:minga_highlight, {:syntax_unavailable, buffer, generation}})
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

  describe "a parser restart" do
    test "takes the new parser's first fold ranges, at version 1, for a buffer that kept its highlighting" do
      {state, buffer, generation, _result} = highlighted_state()
      {:ok, parser} = ParserState.admit_parse_event(state.parser, buffer, generation, 4)
      state = %{state | parser: parser}

      assert {^state, []} =
               HighlightHandler.handle(state, folds(buffer, generation, 1, 3, [{0, 1}]))

      state = apply_message(state, {:minga_highlight, {:parser_restarted, 0, [buffer]}})
      {state, effects} = HighlightHandler.handle(state, folds(buffer, generation, 1, 3, [{0, 1}]))
      assert :render in effects
      assert [_fold] = active_window(state).fold_ranges
    end
  end

  # Each parser program of the pool reports its own crashes and restarts (#4560).
  describe "a pool of parser programs" do
    test "a restart resets only the buffers of the restarted program" do
      {state, buffer, generation, _result} = highlighted_state()
      {state, other} = state_with_other_buffer(state)
      {state, other_generation} = registered(state, other)
      regions = [%{start: 0, end: 1, language: "elixir"}]

      {:ok, parser} = ParserState.admit_parse_event(state.parser, buffer, generation, 4)
      {:ok, parser} = ParserState.admit_parse_event(parser, other, other_generation, 7)

      state =
        %{state | parser: parser}
        |> apply_message({:minga_highlight, {:injection_ranges, buffer, regions}})
        |> apply_message({:minga_highlight, {:injection_ranges, other, regions}})

      kept = HighlightSync.get_highlight(state, other)

      state =
        state
        |> apply_message({:minga_highlight, {:parser_crashed, 1, [buffer]}})
        |> apply_message({:minga_highlight, {:parser_restarted, 1, [buffer]}})

      refute Map.has_key?(state.parser.injection_ranges, buffer)
      assert state.parser.injection_ranges[other] == regions
      assert HighlightSync.get_highlight(state, other) == kept
      assert state.parser.registrations[buffer] == {generation, 0}
      assert state.parser.registrations[other] == {other_generation, 7}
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

  # Returns the calls the buffer process received while `fun` ran.
  defp trace_buffer_calls(buffer, fun) do
    :erlang.trace(buffer, true, [:receive, {:tracer, self()}])

    try do
      fun.()
      delivery_ref = :erlang.trace_delivered(buffer)
      assert_receive {:trace_delivered, ^buffer, ^delivery_ref}
      drain_buffer_calls(buffer, [])
    after
      :erlang.trace(buffer, false, [:receive])
    end
  end

  defp drain_buffer_calls(buffer, acc) do
    receive do
      {:trace, ^buffer, :receive, {:"$gen_call", _from, message}} ->
        drain_buffer_calls(buffer, [message | acc])

      {:trace, ^buffer, :receive, _message} ->
        drain_buffer_calls(buffer, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp active_window(state),
    do: Map.fetch!(state.workspace.windows.map, state.workspace.windows.active)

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
