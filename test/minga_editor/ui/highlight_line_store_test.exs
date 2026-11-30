defmodule MingaEditor.UI.HighlightLineStoreTest do
  @moduledoc """
  The line stores in `MingaEditor.UI.Highlight` (#4475): line-addressed painting of the parser's store and a semantic layer equals a naive painter over the same absolute spans (`Minga.Test.AbsoluteHighlightOracle`), results are taken by buffer change sequence, and a cursor reports the lines either store may paint differently.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.Syntax
  alias Minga.Language.Highlight.Span
  alias Minga.Parser.EventCorrelation
  alias Minga.Test.AbsoluteHighlightOracle, as: Oracle
  alias Minga.Test.LineSpansEncoder
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.Highlight.SemanticLayer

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

  # A semantic token lies on one line, as the client's capabilities promise: from a column of the line to a later
  # column or the line's end, zero-width included.
  defp semantic_span_gen(text) do
    lines = lines_with_offsets(text)

    gen all(
          {line, offset} <- member_of(lines),
          start_col <- integer(0..byte_size(line)),
          end_col <- integer(start_col..byte_size(line)),
          capture_id <- integer(0..(length(@semantic_names) - 1))
        ) do
      Span.new(offset + start_col, offset + end_col, capture_id, 0, 2)
    end
  end

  defp case_gen do
    gen all(
          text <- document_gen(),
          spans <- list_of(span_gen(byte_size(text), @capture_names, [0, 1]), max_length: 60),
          semantic <-
            one_of([constant(nil), list_of(semantic_span_gen(text), max_length: 20)])
        ) do
      {text, Enum.sort_by(spans, & &1.start_byte), sort_semantic(semantic)}
    end
  end

  defp sort_semantic(nil), do: nil
  defp sort_semantic(semantic), do: Enum.sort_by(semantic, & &1.start_byte)

  defp correlation(sequence), do: EventCorrelation.new(make_ref(), 1, sequence)

  # The spans as one parse result's line records, with a semantic layer of the semantic spans attached.
  defp highlight(text, spans, semantic) do
    Highlight.new(@syntax)
    |> Highlight.put_names(@capture_names)
    |> Highlight.put_line_spans(correlation(0), LineSpansEncoder.encode(spans, text))
    |> Highlight.with_semantic(semantic_layer(text, semantic))
  end

  defp semantic_layer(_text, nil), do: nil

  defp semantic_layer(text, semantic),
    do:
      SemanticLayer.install(
        nil,
        List.to_tuple(@semantic_names),
        LineSpansEncoder.encode(semantic, text),
        0
      )

  # The absolute spans the naive painter reads, under one names tuple: the semantic names follow the parser's, and
  # the two sets are ordered by start, the parser's first on equal starts.
  defp absolute(hl, spans, nil), do: {spans, Highlight.capture_names(hl)}

  defp absolute(hl, spans, semantic) do
    shift = tuple_size(Highlight.capture_names(hl))
    shifted = Enum.map(semantic, &%{&1 | capture_id: &1.capture_id + shift})
    names = List.to_tuple(Tuple.to_list(Highlight.capture_names(hl)) ++ @semantic_names)
    {Enum.sort_by(spans ++ shifted, & &1.start_byte), names}
  end

  defp lines_with_offsets(text) do
    {lines, _offset} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(0, fn line, offset -> {{line, offset}, offset + byte_size(line) + 1} end)

    lines
  end

  # ── Painting ─────────────────────────────────────────────────────────

  property "line-addressed painting equals the naive painter on every line, with and without a semantic layer" do
    check all({text, spans, semantic} <- case_gen(), max_runs: 300) do
      hl = highlight(text, spans, semantic)
      {all_spans, names} = absolute(hl, spans, semantic)
      lines = lines_with_offsets(text)
      batch = Highlight.styles_for_visible_lines(hl, 0, Enum.map(lines, &elem(&1, 0)), nil)

      lines
      |> Enum.with_index()
      |> Enum.zip(batch)
      |> Enum.each(fn {{{line, offset}, index}, batched} ->
        segments = Highlight.styles_for_line(hl, index, line, nil)
        assert batched == segments

        assert Oracle.merge(segments) ==
                 Oracle.styles_for_line(all_spans, names, hl.face_registry, line, offset)

        # Syntax ranges come before semantic ones, where the absolute spans interleave them by start.
        assert Enum.sort(Highlight.comment_ranges_for_line(hl, index, line)) ==
                 Enum.sort(Oracle.comment_ranges(all_spans, names, line, offset))

        # Scope reads the parser's records only: a semantic layer never changes it.
        for col <- 0..byte_size(line)//1 do
          assert Highlight.scope_at(hl, {index, col}, nil) ==
                   Highlight.scope_at(Highlight.with_semantic(hl, nil), {index, col}, nil)
        end
      end)

      assert Highlight.has_line_spans?(hl) == (all_spans != [])
    end
  end

  property "the parser's spans starting on each line are its absolute spans in start order" do
    check all({text, spans, semantic} <- case_gen(), max_runs: 300) do
      hl = highlight(text, spans, semantic)

      listed =
        text
        |> lines_with_offsets()
        |> Enum.with_index()
        |> Enum.flat_map(fn {{_line, offset}, index} ->
          for {col, width, name} <- Highlight.captures_starting_on_line(hl, index),
              do: {offset + col, width, name}
        end)

      assert listed ==
               Enum.map(spans, fn span ->
                 {span.start_byte, span.end_byte - span.start_byte,
                  elem(Highlight.capture_names(hl), span.capture_id)}
               end)
    end
  end

  test "an empty line inside a multi-line span paints no segment, as the absolute painter does" do
    text = "ab\n\ncd"
    hl = highlight(text, [Span.new(0, 6, 1)], nil)

    assert Highlight.styles_for_line(hl, 1, "", nil) == []
  end

  test "an empty line that a span only starts on paints one unstyled segment" do
    text = "ab\n\ncd"
    hl = highlight(text, [Span.new(3, 6, 1)], nil)

    assert [{"", _face}] = Highlight.styles_for_line(hl, 1, "", nil)
  end

  test "without a line store a line has no syntax spans" do
    hl = Highlight.new(@syntax) |> Highlight.put_names(@capture_names)

    assert [{"abc", _face}] = Highlight.styles_for_line(hl, 0, "abc", nil)
    refute Highlight.has_line_spans?(hl)
    assert Highlight.comment_ranges_for_line(hl, 0, "abc") == []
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
            assert Highlight.matches?(after_result, unquote(result_sequence))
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
      assert Highlight.matches?(first, 2)
      assert empty |> Highlight.put_line_spans(correlation(1), lines([1])) == empty
    end
  end

  describe "apply_buffer_change/3" do
    test "an edit stamps the lines it replaced without changing the fingerprint" do
      before = stored([1, 2, 3], 3)
      edited = Highlight.apply_buffer_change(before, newline_delta(1), 4)

      assert Highlight.lines_changed_since(edited, Highlight.cursor(before)) == [1, 2]
      assert Highlight.fingerprint(edited) == Highlight.fingerprint(before)
      refute Highlight.matches?(edited, 3)
      assert Highlight.matches?(edited, 4)
    end

    test "an edit that changes no text keeps every line's records" do
      before = stored([1, 2, 3], 3)
      unchanged = EditDelta.insertion(0, {0, 0}, "", {0, 0})
      edited = Highlight.apply_buffer_change(before, unchanged, 4)

      for line <- 0..2 do
        assert Highlight.styles_for_line(edited, line, "x", nil) ==
                 Highlight.styles_for_line(before, line, "x", nil)
      end

      assert Highlight.has_line_spans?(edited)
      assert Highlight.lines_changed_since(edited, Highlight.cursor(before)) == [0]
    end

    test "a change with no delta drops every line's records, so no line paints another's" do
      before = stored([1, 2, 3], 3)
      edited = Highlight.apply_buffer_change(before, nil, 4)

      assert Highlight.lines_changed_since(edited, Highlight.cursor(before)) == :all
      refute Highlight.has_line_spans?(edited)
      assert Highlight.matches?(edited, 4)
    end

    test "a change the store already followed is skipped" do
      before = stored([1, 2, 3], 3)
      assert Highlight.apply_buffer_change(before, delta(0), 3) == before
    end

    test "an edit before any result only records the sequence" do
      edited = Highlight.new(@syntax) |> Highlight.apply_buffer_change(delta(0), 4)

      assert Highlight.matches?(edited, 0)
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
        assert Highlight.styles_for_line(projected, line, "x", nil) ==
                 Highlight.styles_for_line(followed, line, "x", nil)
      end

      # The projection is for painting: it still reports the stored sequence and fingerprint.
      refute Highlight.matches?(projected, 5)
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
        refute Highlight.matches?(projected, 5)
        assert Highlight.lines_changed_since(projected, Highlight.cursor(hl)) == :all
      end
    end

    test "a highlight with no line store has nothing to project" do
      hl = Highlight.new(@syntax)
      assert Highlight.following(hl, 9, unavailable()) == hl
    end

    test "a semantic layer that cannot be placed on the text is detached, so it never holds back the parser's restyles" do
      synced = stored([1, 2, 3], 5)

      # Behind with no edits to follow it through (its buffer's log was cleared), and ahead of the text.
      for layer <- [semantic_stored([0, 1, 2], 3), semantic_stored([0, 1, 2], 6)] do
        projected = Highlight.following(Highlight.with_semantic(synced, layer), 5, unavailable())

        assert projected.semantic == nil
        assert Highlight.matches?(projected, 5)

        assert Syntax.line_store(Highlight.syntax(projected)) ==
                 Syntax.line_store(Highlight.syntax(synced))

        # The frame painted without the layer remembers no semantic identity, so attaching it compares every line.
        attached =
          Highlight.with_semantic(
            synced,
            SemanticLayer.install(layer, layer.names, layer.store.lines, 5)
          )

        assert Highlight.lines_changed_since(attached, Highlight.cursor(projected)) == :all
      end
    end

    test "a semantic layer behind the text but projectable stays attached, and its frame waits for the buffer events" do
      layer = semantic_stored([0, 1, 2], 4)

      projected =
        Highlight.following(
          Highlight.with_semantic(stored([1, 2, 3], 5), layer),
          5,
          edits_from(%{5 => delta(0)})
        )

      assert projected.semantic.identity == layer.identity
      refute Highlight.matches?(projected, 5)
    end

    test "the semantic layer projects from its own sequence, whatever the parser's store has followed" do
      layer = semantic_stored([0, 1, 2], 3)
      hl = stored([nil, nil, nil], 5) |> Highlight.with_semantic(layer)
      log = %{4 => newline_delta(0), 5 => delta(2)}
      projected = Highlight.following(hl, 5, edits_from(log))

      followed =
        layer
        |> SemanticLayer.apply_buffer_change(newline_delta(0), 4)
        |> SemanticLayer.apply_buffer_change(delta(2), 5)

      for line <- 0..3 do
        assert Highlight.styles_for_line(projected, line, "x", nil) ==
                 Highlight.styles_for_line(Highlight.with_semantic(hl, followed), line, "x", nil)
      end

      refute Highlight.matches?(projected, 5)
      assert Highlight.matches?(Highlight.with_semantic(hl, followed), 5)
      refute Highlight.has_line_spans?(Highlight.following(hl, 5, unavailable()))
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

    test "attaching, removing or replacing a semantic layer wholesale reports every line" do
      hl = stored([1, 2], 0) |> Highlight.put_names(@capture_names)
      layer = semantic_stored([0, nil], 0)
      attached = Highlight.with_semantic(hl, layer)

      assert Highlight.lines_changed_since(attached, Highlight.cursor(hl)) == :all
      assert Highlight.lines_changed_since(hl, Highlight.cursor(attached)) == :all

      other = Highlight.with_semantic(hl, semantic_stored([0, nil], 0))
      assert Highlight.lines_changed_since(other, Highlight.cursor(attached)) == :all
      assert Highlight.lines_changed_since(attached, Highlight.cursor(attached)) == []
    end

    test "a semantic result reports only the lines whose tokens changed" do
      hl = stored([1, 2, 3, 4], 0) |> Highlight.put_names(@capture_names)
      layer = semantic_stored([0, 1, nil, 3], 0)
      before = Highlight.with_semantic(hl, layer)
      names = List.to_tuple(@semantic_names)
      replaced = SemanticLayer.install(layer, names, semantic_lines([0, 3, nil, 2]), 0)
      after_result = Highlight.with_semantic(hl, replaced)

      assert Highlight.lines_changed_since(after_result, Highlight.cursor(before)) == [1, 3]
      refute Highlight.fingerprint(after_result) == Highlight.fingerprint(before)
      assert Highlight.palette_fingerprint(after_result) == Highlight.palette_fingerprint(before)
    end

    test "the candidates are the union of both stores' stamped lines" do
      hl = stored([1, 2, 3, 4], 0) |> Highlight.put_names(@capture_names)
      layer = semantic_stored([0, nil, nil, 3], 0)
      before = Highlight.with_semantic(hl, layer)

      syntax = Highlight.put_line_spans(hl, correlation(0), lines([1, 9, 3, 4]))
      semantic = SemanticLayer.install(layer, layer.names, semantic_lines([0, 2, nil, 2]), 0)
      both = Highlight.with_semantic(syntax, semantic)

      assert Highlight.lines_changed_since(both, Highlight.cursor(before)) == [1, 3]
    end

    test "an edit the semantic layer follows reports the lines it replaced, without a new fingerprint" do
      layer = semantic_stored([0, 1, 2], 3)
      before = Highlight.with_semantic(stored([nil, nil, nil], 3), layer)

      edited =
        Highlight.with_semantic(
          before,
          SemanticLayer.apply_buffer_change(layer, newline_delta(1), 4)
        )

      assert Highlight.lines_changed_since(edited, Highlight.cursor(before)) == [1, 2]
      assert Highlight.fingerprint(edited) == Highlight.fingerprint(before)
    end
  end

  # One single-line semantic record per line, with the given semantic capture id, or none for nil.
  defp semantic_lines(ids),
    do:
      ids
      |> Enum.map(fn
        nil -> <<>>
        id -> Minga.Language.Highlight.LineSpans.line_record(0, 1, id, 0, 2)
      end)
      |> List.to_tuple()

  defp semantic_stored(ids, sequence),
    do: SemanticLayer.install(nil, List.to_tuple(@semantic_names), semantic_lines(ids), sequence)

  describe "palette_fingerprint/1" do
    test "changes with the parser's capture names" do
      hl = Highlight.new(@syntax) |> Highlight.put_names(["keyword"])

      refute Highlight.palette_fingerprint(Highlight.put_names(hl, ["string"])) ==
               Highlight.palette_fingerprint(hl)
    end

    test "ignores the semantic layer's names, which keep every id's name and only grow" do
      hl = Highlight.new(@syntax) |> Highlight.put_names(@capture_names)
      layer = SemanticLayer.install(nil, {"function", "parameter"}, {<<>>}, 0)

      assert Highlight.palette_fingerprint(Highlight.with_semantic(hl, layer)) ==
               Highlight.palette_fingerprint(hl)
    end
  end
end
