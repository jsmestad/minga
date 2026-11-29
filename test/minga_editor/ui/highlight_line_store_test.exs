defmodule MingaEditor.UI.HighlightLineStoreTest do
  @moduledoc """
  The line store in `MingaEditor.UI.Highlight` (#4475): line-addressed painting equals a naive painter over the same absolute spans (`Minga.Test.AbsoluteHighlightOracle`), results are taken by buffer change sequence, and a cursor reports the lines that may paint differently.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.EditDelta
  alias Minga.Language.Highlight.Span
  alias Minga.Parser.EventCorrelation
  alias Minga.Test.AbsoluteHighlightOracle, as: Oracle
  alias Minga.Test.LineSpansEncoder
  alias MingaEditor.UI.Highlight

  # Every name paints a different color, so a row painted from the wrong capture differs.
  @syntax %{
    "comment" => [fg: 0x111111],
    "string" => [fg: 0x222222],
    "keyword" => [fg: 0x333333],
    "comment.line" => [fg: 0x444444],
    "variable" => [fg: 0x555555],
    "function" => [fg: 0x666666]
  }
  @capture_names ["comment", "string", "keyword", "_internal", "comment.line", "variable"]
  @semantic_names ["variable", "_hidden", "comment", "function"]

  # ── Generators ───────────────────────────────────────────────────────

  # Lines mix letters, spaces, a carriage return and empty lines, so spans land on empty lines and on line ends.
  # The text is ASCII because the naive painter cuts segments byte by byte; `highlight_test.exs` covers the
  # line painter's handling of spans that end inside a character.
  defp document_gen do
    line = list_of(member_of(["a", "b", " ", "c", "\r"]), max_length: 30)

    gen all(lines <- list_of(map(line, &Enum.join/1), min_length: 1, max_length: 25)) do
      Enum.join(lines, "\n")
    end
  end

  # Short spans, spans around the long-span width, and spans that cover most of the document.
  # All stay inside the document, as the parser's do.
  defp span_gen(size, names, layers) do
    gen all(
          start_byte <- integer(0..size),
          length <- one_of([integer(0..12), integer(120..140), integer(0..(size + 1))]),
          capture_id <- integer(0..(length(names) - 1)),
          pattern_index <- integer(0..2),
          layer <- member_of(layers)
        ) do
      Span.new(start_byte, min(start_byte + length, size), capture_id, pattern_index, layer)
    end
  end

  defp case_gen do
    gen all(
          text <- document_gen(),
          spans <- list_of(span_gen(byte_size(text), @capture_names, [0, 1]), max_length: 60),
          semantic <-
            one_of([
              constant(nil),
              list_of(span_gen(byte_size(text), @semantic_names, [2]), max_length: 20)
            ])
        ) do
      {text, Enum.sort_by(spans, & &1.start_byte), semantic}
    end
  end

  defp correlation(sequence), do: EventCorrelation.new(make_ref(), 1, sequence)

  # The spans as one parse result's line records, with the semantic spans composed over them.
  defp highlight(text, spans, semantic) do
    Highlight.new(@syntax)
    |> Highlight.put_names(@capture_names)
    |> Highlight.put_line_spans(correlation(0), LineSpansEncoder.encode(spans, text))
    |> compose(semantic)
  end

  # The absolute spans the naive painter reads: the semantic spans take their composed ids, and the two sets are
  # ordered by start, the parser's first on equal starts.
  defp absolute(hl, spans, nil), do: {spans, hl.capture_names}

  defp absolute(hl, spans, semantic) do
    names = Tuple.to_list(hl.capture_names)

    remapped =
      semantic
      |> Enum.map(fn span ->
        name = Enum.at(@semantic_names, span.capture_id)
        %{span | capture_id: Enum.find_index(names, &(&1 == name))}
      end)
      |> Enum.sort_by(& &1.start_byte)

    {Enum.sort_by(spans ++ remapped, & &1.start_byte), hl.capture_names}
  end

  defp compose(hl, nil), do: hl

  defp compose(hl, semantic),
    do:
      Highlight.compose_semantic_layer(
        hl,
        {List.to_tuple(@semantic_names), List.to_tuple(semantic)}
      )

  defp lines_with_offsets(text) do
    {lines, _offset} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(0, fn line, offset -> {{line, offset}, offset + byte_size(line) + 1} end)

    lines
  end

  # ── Painting ─────────────────────────────────────────────────────────

  property "line-addressed painting equals the naive painter on every line, with and without semantic spans" do
    check all({text, spans, semantic} <- case_gen(), max_runs: 300) do
      hl = highlight(text, spans, semantic)
      {all_spans, names} = absolute(hl, spans, semantic)
      lines = lines_with_offsets(text)
      batch = Highlight.styles_for_visible_lines(hl, 0, lines, nil)

      lines
      |> Enum.with_index()
      |> Enum.zip(batch)
      |> Enum.each(fn {{{line, offset}, index}, batched} ->
        segments = Highlight.styles_for_line(hl, index, line, offset, nil)
        assert batched == segments

        assert Oracle.merge(segments) ==
                 Oracle.styles_for_line(all_spans, names, hl.face_registry, line, offset)

        # Syntax ranges come before semantic ones, where the absolute spans interleave them by start.
        assert Enum.sort(Highlight.comment_ranges_for_line(hl, index, line, offset)) ==
                 Enum.sort(Oracle.comment_ranges(all_spans, names, line, offset))
      end)

      assert Highlight.has_line_spans?(hl) == (all_spans != [])
    end
  end

  property "the spans starting on each line are the absolute spans in start order" do
    check all({text, spans, semantic} <- case_gen(), max_runs: 300) do
      hl = highlight(text, spans, semantic)
      {all_spans, names} = absolute(hl, spans, semantic)

      listed =
        text
        |> lines_with_offsets()
        |> Enum.with_index()
        |> Enum.flat_map(fn {{line, offset}, index} ->
          for {col, width, name} <-
                Highlight.captures_starting_on_line(hl, index, offset, byte_size(line)),
              do: {offset + col, width, name}
        end)

      assert listed ==
               Enum.map(all_spans, fn span ->
                 {span.start_byte, span.end_byte - span.start_byte, elem(names, span.capture_id)}
               end)
    end
  end

  test "an empty line inside a multi-line span paints no segment, as the absolute painter does" do
    text = "ab\n\ncd"
    hl = highlight(text, [Span.new(0, 6, 1)], nil)

    assert Highlight.styles_for_line(hl, 1, "", 3, nil) == []
  end

  test "an empty line that a span only starts on paints one unstyled segment" do
    text = "ab\n\ncd"
    hl = highlight(text, [Span.new(3, 6, 1)], nil)

    assert [{"", _face}] = Highlight.styles_for_line(hl, 1, "", 3, nil)
  end

  test "without a line store a line has no syntax spans" do
    hl = Highlight.new(@syntax) |> Highlight.put_names(@capture_names)

    assert [{"abc", _face}] = Highlight.styles_for_line(hl, 0, "abc", 0, nil)
    refute Highlight.has_line_spans?(hl)
    assert Highlight.comment_ranges_for_line(hl, 0, "abc", 0) == []
  end

  # ── Results and buffer changes ───────────────────────────────────────

  defp lines(names), do: List.to_tuple(Enum.map(names, &line/1))
  defp line(nil), do: <<>>
  defp line(id), do: <<0::32, 1::32, 1::32, id::16, 0::16, 0::16, 0::8>>

  defp delta(line) do
    %EditDelta{
      start_byte: 0,
      old_end_byte: 0,
      new_end_byte: 1,
      start_position: {line, 0},
      old_end_position: {line, 0},
      new_end_position: {line, 1},
      inserted_text: "x"
    }
  end

  defp newline_delta(line) do
    %{delta(line) | new_end_position: {line + 1, 0}, inserted_text: "\n"}
  end

  defp stored(names, sequence) do
    Highlight.new(@syntax) |> Highlight.put_line_spans(correlation(sequence), lines(names))
  end

  describe "put_line_spans/3" do
    # {name, store's sequence, buffer changes after the stored result, the result's sequence, outcome}
    @temporal_cases [
      {"a result for the store's sequence is compared line by line", 3, [], 3, {:replace, [1]}},
      {"a result after an edit the store followed is compared", 3, [{4, 0}], 4, {:replace, [1]}},
      {"a result ahead of the store is taken whole", 3, [], 5, {:reset, [0, 1, 2]}},
      {"a result behind the store is dropped", 3, [{4, 0}], 3, :dropped},
      {"a result older than the stored one is dropped", 3, [], 2, :dropped}
    ]

    for {name, sequence, changes, result_sequence, outcome} <- @temporal_cases do
      test name do
        before =
          Enum.reduce(unquote(changes), stored([1, 2, 3], unquote(sequence)), fn {seq, line},
                                                                                 hl ->
            Highlight.apply_buffer_change(hl, delta(line), seq)
          end)

        after_result =
          Highlight.put_line_spans(
            before,
            correlation(unquote(result_sequence)),
            lines([1, 9, 3])
          )

        changed = Highlight.lines_changed_since(after_result, Highlight.cursor(before))

        case unquote(outcome) do
          :dropped ->
            assert after_result == before
            assert changed == []

          {_taken, lines} ->
            assert Highlight.syntax_matches?(after_result, unquote(result_sequence))
            assert changed == lines
            refute Highlight.fingerprint(after_result) == Highlight.fingerprint(before)
        end
      end
    end

    test "buffer changes the result already read are skipped afterwards" do
      ahead = stored([1, 2, 3], 3) |> Highlight.put_line_spans(correlation(5), lines([1, 2, 3]))

      assert Highlight.apply_buffer_change(ahead, newline_delta(0), 4) == ahead
      assert Highlight.apply_buffer_change(ahead, newline_delta(0), 5) == ahead
      refute Highlight.apply_buffer_change(ahead, newline_delta(0), 6) == ahead
    end

    test "after a parser restart a result for the same text is compared like any other" do
      generation = make_ref()
      first = EventCorrelation.new(generation, 7, 3)
      restarted = EventCorrelation.new(generation, 1, 3)

      before =
        Highlight.new(@syntax)
        |> Highlight.accept_correlation(first)
        |> Highlight.put_line_spans(first, lines([1, 2, 3]))

      reset = Highlight.reset_parser_version(before)
      assert Highlight.accepts_correlation?(reset, restarted)

      after_restart = Highlight.put_line_spans(reset, restarted, lines([1, 2, 4]))
      assert Highlight.lines_changed_since(after_restart, Highlight.cursor(before)) == [2]
    end

    test "the first result stamps every line, whatever the sequence" do
      empty = Highlight.new(@syntax) |> Highlight.apply_buffer_change(delta(0), 2)
      first = Highlight.put_line_spans(empty, correlation(2), lines([1, nil]))

      assert Highlight.lines_changed_since(first, Highlight.cursor(empty)) == :all
      assert Highlight.syntax_matches?(first, 2)
      assert empty |> Highlight.put_line_spans(correlation(1), lines([1])) == empty
    end
  end

  describe "apply_buffer_change/3" do
    test "an edit stamps the lines it replaced without changing the fingerprint" do
      before = stored([1, 2, 3], 3)
      edited = Highlight.apply_buffer_change(before, newline_delta(1), 4)

      assert Highlight.lines_changed_since(edited, Highlight.cursor(before)) == [1, 2]
      assert Highlight.fingerprint(edited) == Highlight.fingerprint(before)
      refute Highlight.syntax_matches?(edited, 3)
      assert Highlight.syntax_matches?(edited, 4)
    end

    test "an edit that changes no text keeps every line's records" do
      before = stored([1, 2, 3], 3)
      unchanged = EditDelta.insertion(0, {0, 0}, "", {0, 0})
      edited = Highlight.apply_buffer_change(before, unchanged, 4)

      for line <- 0..2 do
        assert Highlight.styles_for_line(edited, line, "x", 0, nil) ==
                 Highlight.styles_for_line(before, line, "x", 0, nil)
      end

      assert Highlight.has_line_spans?(edited)
      assert Highlight.lines_changed_since(edited, Highlight.cursor(before)) == [0]
    end

    test "a change with no delta drops every line's records, so no line paints another's" do
      before = stored([1, 2, 3], 3)
      edited = Highlight.apply_buffer_change(before, nil, 4)

      assert Highlight.lines_changed_since(edited, Highlight.cursor(before)) == :all
      refute Highlight.has_line_spans?(edited)
      assert Highlight.syntax_matches?(edited, 4)
    end

    test "a change the store already followed is skipped" do
      before = stored([1, 2, 3], 3)
      assert Highlight.apply_buffer_change(before, delta(0), 3) == before
    end

    test "an edit before any result only records the sequence" do
      edited = Highlight.new(@syntax) |> Highlight.apply_buffer_change(delta(0), 4)

      assert Highlight.syntax_matches?(edited, 0)
      assert edited |> Highlight.put_line_spans(correlation(3), lines([1])) == edited
    end
  end

  describe "following/3" do
    defp edits_from(log),
      do: fn from, to -> {:ok, for(s <- (from + 1)..to//1, do: Map.fetch!(log, s))} end

    defp unavailable, do: fn _from, _to -> :unavailable end

    test "a highlight that has followed every edit is returned as it is" do
      hl = stored([1, 2, 3], 3)
      assert Highlight.following(hl, 3, unavailable()) == hl
    end

    test "pending edits project as the buffer events will, and the stored highlight keeps its stamps" do
      hl = stored([1, 2, 3], 3)
      log = %{4 => newline_delta(0), 5 => delta(2)}
      projected = Highlight.following(hl, 5, edits_from(log))

      followed =
        hl
        |> Highlight.apply_buffer_change(newline_delta(0), 4)
        |> Highlight.apply_buffer_change(delta(2), 5)

      for line <- 0..3 do
        assert Highlight.styles_for_line(projected, line, "x", 0, nil) ==
                 Highlight.styles_for_line(followed, line, "x", 0, nil)
      end

      # The projection is for painting: it still reports the stored sequence and fingerprint.
      refute Highlight.syntax_matches?(projected, 5)
      assert Highlight.fingerprint(projected) == Highlight.fingerprint(hl)
      assert Highlight.lines_changed_since(hl, Highlight.cursor(hl)) == []
    end

    test "missing edits, or a store ahead of the text, paint no records instead of another line's" do
      hl = stored([1, 2, 3], 3)

      for projected <- [
            Highlight.following(hl, 5, unavailable()),
            Highlight.following(hl, 2, unavailable())
          ] do
        refute Highlight.has_line_spans?(projected)
        refute Highlight.syntax_matches?(projected, 5)
        assert Highlight.lines_changed_since(projected, Highlight.cursor(hl)) == :all
      end
    end

    test "a highlight with no line store has nothing to project" do
      hl = Highlight.new(@syntax)
      assert Highlight.following(hl, 9, unavailable()) == hl
    end
  end

  describe "cursor/1 and lines_changed_since/2" do
    test "a nil cursor or a cursor from another store reports every line" do
      hl = stored([1, 2], 0)

      assert Highlight.lines_changed_since(hl, nil) == :all
      assert Highlight.lines_changed_since(hl, Highlight.cursor(stored([1, 2], 0))) == :all
      assert Highlight.lines_changed_since(hl, Highlight.cursor(hl)) == []
    end

    test "gaining the first span or losing the last one reports every line" do
      empty = stored([nil, nil], 0)
      first = Highlight.put_line_spans(empty, correlation(0), lines([nil, 1]))
      cleared = Highlight.put_line_spans(first, correlation(0), lines([nil, nil]))

      assert Highlight.lines_changed_since(first, Highlight.cursor(empty)) == :all
      assert Highlight.lines_changed_since(cleared, Highlight.cursor(first)) == :all
    end

    test "a change of semantic spans reports every line" do
      hl = stored([1, 2], 0) |> Highlight.put_names(@capture_names)
      semantic = {List.to_tuple(@semantic_names), {Span.new(0, 1, 0, 0, 2)}}
      composed = Highlight.compose_semantic_layer(hl, semantic)

      assert Highlight.lines_changed_since(composed, Highlight.cursor(hl)) == :all

      assert Highlight.lines_changed_since(
               Highlight.compose_semantic_layer(hl, semantic),
               Highlight.cursor(composed)
             ) == []
    end
  end

  describe "palette_fingerprint/1" do
    test "changes with the parser's capture names" do
      hl = Highlight.new(@syntax) |> Highlight.put_names(["keyword"])

      refute Highlight.palette_fingerprint(Highlight.put_names(hl, ["string"])) ==
               Highlight.palette_fingerprint(hl)
    end

    test "ignores the names a semantic layer adds, which change with every token refresh" do
      hl = Highlight.new(@syntax) |> Highlight.put_names(@capture_names)
      semantic = {{"function", "parameter"}, {Span.new(0, 1, 1, 0, 2)}}

      assert Highlight.palette_fingerprint(Highlight.compose_semantic_layer(hl, semantic)) ==
               Highlight.palette_fingerprint(hl)
    end
  end
end
