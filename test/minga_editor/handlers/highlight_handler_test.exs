defmodule MingaEditor.Handlers.HighlightHandlerTest do
  alias Minga.Test.LineSpansEncoder
  alias Minga.Buffer
  alias Minga.Language.Highlight.Span
  use ExUnit.Case, async: true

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

  @spec with_highlight(EditorState.t(), pid()) :: EditorState.t()
  defp with_highlight(state, pid) do
    hl = state.parser.highlighting
    theme = state.appearance.theme

    buf_hl = Highlight.from_theme(theme)

    updated_hl = %{hl | highlights: Map.put(hl.highlights, pid, buf_hl)}
    %{state | parser: ParserState.accept_highlighting(state.parser, updated_hl)}
  end

  # Correlates the buffer's highlight with a registration, and returns the correlation of its first parse.
  defp correlated(state, pid) do
    registered = EventCorrelation.new(make_ref(), 0)
    current = HighlightSync.get_highlight(state, pid)
    state = HighlightSync.put_highlight(state, pid, Highlight.correlate(current, registered))
    {state, %{registered | version: 1}}
  end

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

      restarted_state =
        restart_base |> with_highlight(active_buffer(restart_base)) |> mark_parser_restarting()

      {restarted, effects} =
        HighlightHandler.handle(
          restarted_state,
          {:minga_highlight, {:parser_restarted, 0, [active_buffer(restart_base)]}}
        )

      assert restarted.parser.parser_status == :available

      assert Enum.all?(Map.values(restarted.workspace.windows.map), fn %Window{} = window ->
               match?(%MingaEditor.Window.RenderCache{}, window.render_cache)
             end)

      # Every highlight forgets the old parser's versions, so the new parser's first parse is accepted.
      assert Enum.all?(restarted.parser.highlighting.highlights, fn {_pid, hl} ->
               Highlight.completed_parse(hl) == nil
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

  describe "highlight metadata" do
    test "highlight names support active and non-active buffers" do
      state = base_state()
      buf = active_buffer(state)
      state = with_highlight(state, buf)

      {new_state, []} =
        HighlightHandler.handle(
          state,
          {:minga_highlight, {:highlight_names, buf, ["keyword"]}}
        )

      assert Highlight.capture_names(HighlightSync.get_highlight(new_state, buf)) == {"keyword"}

      {state, other_buf} = state_with_other_buffer(base_state())
      state = with_highlight(state, other_buf)

      {new_state, []} =
        HighlightHandler.handle(
          state,
          {:minga_highlight, {:highlight_names, other_buf, ["string"]}}
        )

      assert Highlight.capture_names(HighlightSync.get_highlight(new_state, other_buf)) ==
               {"string"}
    end

    test "an old queued event is rejected after registration presentation replacement" do
      state = base_state()
      buffer = active_buffer(state)
      old_correlation = EventCorrelation.new(make_ref(), 4)
      current_correlation = EventCorrelation.new(make_ref(), 0)

      state =
        state
        |> with_highlight(buffer)
        |> then(fn state ->
          current = HighlightSync.get_highlight(state, buffer)

          HighlightSync.put_highlight(
            state,
            buffer,
            Highlight.correlate(current, current_correlation)
          )
        end)

      old_event =
        {:minga_highlight,
         {:buffer_event, buffer, old_correlation, {:highlight_line_spans, {""}}}}

      assert {^state, []} = HighlightHandler.handle(state, old_event)

      current_event =
        {:minga_highlight,
         {:buffer_event, buffer, %{current_correlation | version: 1},
          {:highlight_line_spans, {""}}}}

      {accepted, effects} = HighlightHandler.handle(state, current_event)
      assert effects == [{:prettify_symbols, buffer}, :render]

      assert Highlight.parser_correlation(HighlightSync.get_highlight(accepted, buffer)).version ==
               1
    end

    test "queued parser events cannot recreate removed presentation state" do
      state = base_state()
      buffer = active_buffer(state)
      spans = [Span.new(0, 1, 0)]

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight, {:highlight_names, buffer, ["keyword"]}}
               )

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight,
                  {:buffer_event, buffer, EventCorrelation.new(make_ref(), 1),
                   {:highlight_line_spans, {""}}}}
               )

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight, {:injection_ranges, buffer, []}}
               )

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight, {:conceal_spans, buffer, spans}}
               )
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

    test "highlight and conceal spans produce visible-buffer effects and skip invisible buffers" do
      state = base_state()
      buf = active_buffer(state)
      state = with_highlight(state, buf)
      {state, parse} = correlated(state, buf)

      lines =
        LineSpansEncoder.encode([Span.new(0, 9, 0), Span.new(10, 15, 1)], "defmodule Foo do")

      {new_state, effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight, {:buffer_event, buf, parse, {:highlight_line_spans, lines}}}
        )

      assert Highlight.has_line_spans?(HighlightSync.get_highlight(new_state, buf))
      assert effects == [{:prettify_symbols, buf}, :render]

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

      {visible_state, visible_buf} = state_with_visible_other_buffer(base_state())

      {visible_state, visible_parse} =
        visible_state |> with_highlight(visible_buf) |> correlated(visible_buf)

      assert {_, [:render]} =
               HighlightHandler.handle(
                 visible_state,
                 {:minga_highlight,
                  {:buffer_event, visible_buf, visible_parse, {:highlight_line_spans, {""}}}}
               )

      {state, other_buf} = state_with_other_buffer(base_state())
      {state, other_parse} = state |> with_highlight(other_buf) |> correlated(other_buf)

      assert {_, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight,
                  {:buffer_event, other_buf, other_parse, {:highlight_line_spans, {""}}}}
               )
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

      correlation = EventCorrelation.new(make_ref(), 1)

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight, {:buffer_event, buf, correlation, {:fold_ranges, [{0, 5}]}}}
               )

      {_state, effects} =
        HighlightHandler.handle(state, {:minga_highlight, {:fold_ranges, buf, [{0, 5}]}})

      assert :render in effects
    end

    test "fold ranges a parse computed before a newer change to the buffer are ignored and draw no frame" do
      state = base_state()
      buffer = active_buffer(state)
      registered = EventCorrelation.new(make_ref(), 0)

      state =
        state
        |> with_highlight(buffer)
        |> then(fn state ->
          current = HighlightSync.get_highlight(state, buffer)
          HighlightSync.put_highlight(state, buffer, Highlight.correlate(current, registered))
        end)

      change = %Minga.Events.BufferChangedEvent{buffer: buffer, source: :user, sequence: 2}

      {windows, false} =
        MingaEditor.State.Windows.apply_buffer_change(state.workspace.windows, change)

      state = %{
        state
        | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)
      }

      ranges = fn sequence ->
        parse = %{registered | version: sequence, sequence: sequence}
        {:minga_highlight, {:buffer_event, buffer, parse, {:fold_ranges, [{0, 5}]}}}
      end

      {stale_state, effects} = HighlightHandler.handle(state, ranges.(1))
      refute :render in effects
      assert active_window(stale_state).fold_ranges == []

      {current_state, effects} = HighlightHandler.handle(stale_state, ranges.(2))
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

    test "a parse settles only when parse_complete follows its spans and fold ranges" do
      state = base_state()
      buffer = active_buffer(state)
      registered = EventCorrelation.new(make_ref(), 0)
      parse = %{registered | version: 7}

      state =
        state
        |> with_highlight(buffer)
        |> then(fn state ->
          current = HighlightSync.get_highlight(state, buffer)
          HighlightSync.put_highlight(state, buffer, Highlight.correlate(current, registered))
        end)

      span_event =
        {:minga_highlight, {:buffer_event, buffer, parse, {:highlight_line_spans, {""}}}}

      {state, effects} = HighlightHandler.handle(state, span_event)
      assert effects == [{:prettify_symbols, buffer}, :render]

      assert Highlight.parser_correlation(HighlightSync.get_highlight(state, buffer)) == parse

      refute Highlight.parse_settled?(HighlightSync.get_highlight(state, buffer))

      fold_event = {:minga_highlight, {:buffer_event, buffer, parse, {:fold_ranges, [{0, 5}]}}}
      {state, effects} = HighlightHandler.handle(state, fold_event)
      assert :render in effects
      refute Highlight.parse_settled?(HighlightSync.get_highlight(state, buffer))

      {state, []} =
        HighlightHandler.handle(
          state,
          {:minga_highlight, {:buffer_event, buffer, parse, :parse_complete}}
        )

      assert Highlight.parse_settled?(HighlightSync.get_highlight(state, buffer))
      assert [%{start_line: 0, end_line: 5}] = active_window(state).fold_ranges

      # The next parse's spans unsettle it again until that parse completes.
      {state, _effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight,
           {:buffer_event, buffer, %{parse | version: 8}, {:highlight_line_spans, {""}}}}
        )

      refute Highlight.parse_settled?(HighlightSync.get_highlight(state, buffer))
    end

    test "a parse result is one line spans event, which draws the frame and asks for what new spans need" do
      state = base_state()
      buffer = active_buffer(state)
      registered = EventCorrelation.new(make_ref(), 0)
      parse = %{registered | version: 3}
      record = <<0::32, 2::32, 2::32, 0::16, 0::16, 0::16, 0::8>>

      state =
        state
        |> with_highlight(buffer)
        |> then(fn state ->
          current = HighlightSync.get_highlight(state, buffer)
          HighlightSync.put_highlight(state, buffer, Highlight.correlate(current, registered))
        end)

      line_event =
        {:minga_highlight, {:buffer_event, buffer, parse, {:highlight_line_spans, {record, ""}}}}

      {state, line_effects} = HighlightHandler.handle(state, line_event)
      highlight = HighlightSync.get_highlight(state, buffer)

      # A parse result does not ask for semantic tokens: the language server's synced document does (#4483).
      assert line_effects == [{:prettify_symbols, buffer}, :render]

      assert Highlight.parser_correlation(highlight) == parse
      assert Highlight.has_line_spans?(highlight)
      assert Highlight.matches?(highlight, parse.sequence)

      # The same line spans again are accepted, compared, and find nothing changed.
      {again, [_prettify, :render]} = HighlightHandler.handle(state, line_event)
      again = HighlightSync.get_highlight(again, buffer)
      assert Highlight.lines_changed_since(again, Highlight.cursor(highlight)) == []
    end

    test "an empty line spans result alone clears a buffer's highlights and draws a frame" do
      state = base_state()
      buffer = active_buffer(state)
      {state, parse} = state |> with_highlight(buffer) |> correlated(buffer)
      lines = LineSpansEncoder.encode([Span.new(0, 3, 0)], "def x")

      {state, _effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight, {:buffer_event, buffer, parse, {:highlight_line_spans, lines}}}
        )

      highlighted = HighlightSync.get_highlight(state, buffer)
      assert Highlight.has_line_spans?(highlighted)

      {state, effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight,
           {:buffer_event, buffer, %{parse | version: 2}, {:highlight_line_spans, {}}}}
        )

      cleared = HighlightSync.get_highlight(state, buffer)
      refute Highlight.has_line_spans?(cleared)
      assert :render in effects
      assert Highlight.lines_changed_since(cleared, Highlight.cursor(highlighted)) == :all
    end

    test "line spans for a buffer no window shows draw no frame" do
      {state, hidden} = state_with_other_buffer(base_state())
      registered = EventCorrelation.new(make_ref(), 0)

      state =
        state
        |> with_highlight(hidden)
        |> then(fn state ->
          current = HighlightSync.get_highlight(state, hidden)
          HighlightSync.put_highlight(state, hidden, Highlight.correlate(current, registered))
        end)

      line_event =
        {:minga_highlight,
         {:buffer_event, hidden, %{registered | version: 1}, {:highlight_line_spans, {""}}}}

      {state, effects} = HighlightHandler.handle(state, line_event)

      assert effects == []
      assert Highlight.matches?(HighlightSync.get_highlight(state, hidden), 0)
    end

    test "a parse_complete from another registration generation is dropped" do
      state = base_state()
      buffer = active_buffer(state)
      registered = EventCorrelation.new(make_ref(), 0)

      state =
        state
        |> with_highlight(buffer)
        |> then(fn state ->
          current = HighlightSync.get_highlight(state, buffer)
          HighlightSync.put_highlight(state, buffer, Highlight.correlate(current, registered))
        end)

      foreign = EventCorrelation.new(make_ref(), 1)

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight, {:buffer_event, buffer, foreign, :parse_complete}}
               )
    end

    test "fold ranges from a parse an edit has superseded do not apply" do
      state = base_state()
      buffer = active_buffer(state)
      registered = EventCorrelation.new(make_ref(), 0)

      state =
        state
        |> with_highlight(buffer)
        |> then(fn state ->
          current = HighlightSync.get_highlight(state, buffer)
          HighlightSync.put_highlight(state, buffer, Highlight.correlate(current, registered))
        end)

      # The edit's parse (version 2) has completed; a late result of the parse before the edit (version 1) arrives.
      {state, _effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight,
           {:buffer_event, buffer, %{registered | version: 2}, {:fold_ranges, [{0, 3}]}}}
        )

      {state, _effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight,
           {:buffer_event, buffer, %{registered | version: 2}, {:highlight_line_spans, {""}}}}
        )

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight,
                  {:buffer_event, buffer, %{registered | version: 1}, {:fold_ranges, [{0, 9}]}}}
               )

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

  # The parser manager's syntax off (#4553): a buffer the parser could not handle paints without syntax, and its next
  # result, from a restarted parser whose versions start again at 1, paints again.
  describe "a buffer with syntax off" do
    # {case, buffer changes the editor applied after the stored result at sequence 3}
    @store_cases [
      {"the store at the result's sequence", []},
      {"the store ahead of what the manager knew, after edits it had not seen", [4, 5, 6]}
    ]

    for {name, changes} <- @store_cases do
      @tag changes: changes
      test "is painted with no syntax records after the restart: #{name}", %{changes: changes} do
        {state, buffer, generation} = highlighted_state()
        state = apply_changes(state, buffer, changes)

        {state, effects} =
          state
          |> apply_message({:minga_highlight, {:parser_crashed, 0, [buffer]}})
          |> apply_message({:minga_highlight, {:parser_restarted, 0, [buffer]}})
          |> HighlightHandler.handle(
            {:minga_highlight, {:syntax_unavailable, buffer, generation}}
          )

        highlight = HighlightSync.get_highlight(state, buffer)
        refute Highlight.has_line_spans?(highlight)
        assert [{"abc", _face}] = Highlight.styles_for_line(highlight, 0, "abc", nil)
        assert Highlight.parse_settled?(highlight)
        assert :render in effects
      end
    end

    test "loses the fold ranges, tree-sitter conceals and injected regions of its old parses" do
      {state, buffer, generation} = highlighted_state()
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
      assert {:prettify_symbols, buffer} in effects
      assert :render in effects
    end

    # The parser stops a parse in its fold query after it wrote the highlights (#4476): they reach the editor with the
    # parse's correlation, then the manager's syntax_unavailable signal, with no parse_complete in between.
    test "a parse stopped by its budget after its highlights loses them, its folds and conceals, and is settled" do
      {state, buffer, generation} = highlighted_state()
      state = apply_changes(state, buffer, [4])
      stopped = EventCorrelation.new(generation, 5, 4)
      regions = [%{start: 0, end: 1, language: "elixir"}]

      state =
        state
        |> apply_message({:minga_highlight, {:fold_ranges, buffer, [{0, 1}]}})
        |> apply_message(
          {:minga_highlight,
           {:buffer_event, buffer, stopped, {:highlight_line_spans, {record(2)}}}}
        )
        |> apply_message(
          {:minga_highlight, {:buffer_event, buffer, stopped, {:injection_ranges, regions}}}
        )

      highlight = HighlightSync.get_highlight(state, buffer)
      assert Highlight.matches?(highlight, 4)
      refute Highlight.parse_settled?(highlight)
      assert state.parser.injection_ranges[buffer] == regions

      {state, effects} =
        HighlightHandler.handle(
          state,
          {:minga_highlight, {:syntax_unavailable, buffer, generation}}
        )

      highlight = HighlightSync.get_highlight(state, buffer)
      refute Highlight.has_line_spans?(highlight)
      assert Highlight.parse_settled?(highlight)
      assert active_window(state).fold_ranges == []
      refute Map.has_key?(state.parser.injection_ranges, buffer)
      assert {:conceal_spans, buffer, []} in effects
      assert {:prettify_symbols, buffer} in effects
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

    test "an empty parse result behind the store is dropped, which is why syntax off is its own signal" do
      {state, buffer, generation} = highlighted_state()
      state = apply_changes(state, buffer, [4, 5])
      empty = EventCorrelation.new(generation, 0, 4)

      state =
        state
        |> apply_message({:minga_highlight, {:parser_restarted, 0, [buffer]}})
        |> apply_message(
          {:minga_highlight, {:buffer_event, buffer, empty, {:highlight_line_spans, {}}}}
        )

      assert Highlight.has_line_spans?(HighlightSync.get_highlight(state, buffer))
    end

    test "a signal for another registration generation changes nothing" do
      {state, buffer, _generation} = highlighted_state()
      before = HighlightSync.get_highlight(state, buffer)

      assert {^state, []} =
               HighlightHandler.handle(
                 state,
                 {:minga_highlight, {:syntax_unavailable, buffer, make_ref()}}
               )

      assert HighlightSync.get_highlight(state, buffer) == before
    end

    test "its next result from the restarted parser, at version 1, is installed and painted" do
      {state, buffer, generation} = highlighted_state()
      state = apply_changes(state, buffer, [4, 5])

      state =
        state
        |> apply_message({:minga_highlight, {:parser_restarted, 0, [buffer]}})
        |> apply_message({:minga_highlight, {:syntax_unavailable, buffer, generation}})

      refute Highlight.has_line_spans?(HighlightSync.get_highlight(state, buffer))

      # The edit that released it is sequence 6, and the restarted parser's first parse reads it.
      state = apply_changes(state, buffer, [6])
      assert_result_installed(state, buffer, EventCorrelation.new(generation, 1, 6))
    end
  end

  describe "a parser restart" do
    test "accepts the new parser's first result, at version 1, for a buffer that kept its highlighting" do
      {state, buffer, generation} = highlighted_state()
      state = apply_changes(state, buffer, [4])
      state = apply_message(state, {:minga_highlight, {:parser_restarted, 0, [buffer]}})

      assert_result_installed(state, buffer, EventCorrelation.new(generation, 1, 4))
    end
  end

  # Each parser program of the pool reports its own crashes and restarts (#4560).
  describe "a pool of parser programs" do
    test "a restart resets only the buffers of the restarted program" do
      {state, buffer, generation} = highlighted_state()
      {state, other} = state_with_other_buffer(state)
      other_parse = EventCorrelation.new(generation, 7, 3)
      regions = [%{start: 0, end: 1, language: "elixir"}]

      state =
        state
        |> with_highlight(other)
        |> then(fn state ->
          current = HighlightSync.get_highlight(state, other)
          correlated = Highlight.correlate(current, EventCorrelation.new(generation, 0))
          completed = Highlight.complete_parse(correlated, other_parse)
          HighlightSync.put_highlight(state, other, completed)
        end)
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
      assert Highlight.completed_parse(HighlightSync.get_highlight(state, buffer)) == nil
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

  # An active buffer whose parser registration `generation` delivered one result (version 4, sequence 3) with a
  # record on line 0.
  defp highlighted_state do
    state = base_state()
    buffer = active_buffer(state)
    generation = make_ref()
    parse = EventCorrelation.new(generation, 4, 3)

    state =
      state
      |> with_highlight(buffer)
      |> then(fn state ->
        current = HighlightSync.get_highlight(state, buffer)
        correlated = Highlight.correlate(current, EventCorrelation.new(generation, 0))
        HighlightSync.put_highlight(state, buffer, correlated)
      end)
      |> apply_message(
        {:minga_highlight, {:buffer_event, buffer, parse, {:highlight_line_spans, {record(0)}}}}
      )
      |> apply_message({:minga_highlight, {:buffer_event, buffer, parse, :parse_complete}})

    assert Highlight.has_line_spans?(HighlightSync.get_highlight(state, buffer))
    {state, buffer, generation}
  end

  # The buffer changes the Editor applies to the line store, each typing one character on line 0.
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

  defp assert_result_installed(state, buffer, correlation) do
    {state, effects} =
      HighlightHandler.handle(
        state,
        {:minga_highlight,
         {:buffer_event, buffer, correlation, {:highlight_line_spans, {record(1)}}}}
      )

    highlight = HighlightSync.get_highlight(state, buffer)
    assert Highlight.has_line_spans?(highlight)
    assert Highlight.matches?(highlight, correlation.sequence)
    assert :render in effects
  end

  defp record(capture_id), do: <<0::32, 1::32, 1::32, capture_id::16, 0::16, 0::16, 0::8>>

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

  defp mark_parser_restarting(state) do
    buf = active_buffer(state)
    hl = state.parser.highlighting
    buf_hl = Map.fetch!(hl.highlights, buf)

    completed = Highlight.complete_parse(buf_hl, EventCorrelation.new(make_ref(), 3))
    updated_hl = %{hl | highlights: Map.put(hl.highlights, buf, completed)}

    parser =
      state.parser
      |> ParserState.accept_highlighting(updated_hl)
      |> ParserState.report_status(:restarting)

    %{state | parser: parser}
  end
end
