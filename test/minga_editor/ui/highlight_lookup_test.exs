defmodule MingaEditor.UI.HighlightLookupTest do
  @moduledoc """
  Single-position and single-line highlight lookups agree with a full scan, and read only the spans near the
  position they ask about.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Language.Highlight.Span
  alias MingaEditor.UI.Highlight

  @capture_names ["comment", "string", "keyword", "_internal", "comment.line", "variable"]

  # ── Generators ───────────────────────────────────────────────────────

  defp document_gen do
    gen all(lines <- list_of(string(?a..?z, max_length: 40), min_length: 1, max_length: 30)) do
      Enum.join(lines, "\n")
    end
  end

  # Mixes short spans, spans just around the long-span width, and spans that start before and end after most of
  # the document, so nested, adjacent and overlapping spans all occur.
  defp span_gen(size) do
    gen all(
          start_byte <- integer(0..size),
          length <-
            one_of([integer(0..12), integer(120..140), integer(0..(size + 5))]),
          capture_id <- integer(0..(length(@capture_names) - 1)),
          pattern_index <- integer(0..2),
          layer <- integer(0..1)
        ) do
      Span.new(start_byte, start_byte + length, capture_id, pattern_index, layer)
    end
  end

  defp case_gen do
    gen all(
          text <- document_gen(),
          spans <- list_of(span_gen(byte_size(text)), max_length: 60)
        ) do
      {text, Enum.sort_by(spans, & &1.start_byte)}
    end
  end

  defp highlight(spans) do
    Highlight.new(%{})
    |> Highlight.put_names(@capture_names)
    |> Highlight.put_spans(1, spans)
  end

  defp lines_with_offsets(text) do
    {lines, _offset} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(0, fn line, offset -> {{line, offset}, offset + byte_size(line) + 1} end)

    lines
  end

  # ── Naive full scans ─────────────────────────────────────────────────

  defp naive_overlapping(spans, first_byte, end_byte),
    do: Enum.filter(spans, &(&1.start_byte < end_byte and &1.end_byte > first_byte))

  defp naive_comment_ranges(spans, line_text, line_start) do
    line_end = line_start + byte_size(line_text)

    spans
    |> naive_overlapping(line_start, line_end)
    |> Enum.filter(&String.starts_with?(Enum.at(@capture_names, &1.capture_id), "comment"))
    |> Enum.map(
      &{max(&1.start_byte, line_start) - line_start, min(&1.end_byte, line_end) - line_start}
    )
    |> Enum.reject(fn {first, last} -> last <= first end)
  end

  # The documented priority: higher layer, then narrower span, then higher pattern index; the first span wins a tie.
  defp naive_scope(spans, position) do
    winner =
      spans
      |> Enum.filter(&(&1.start_byte <= position and &1.end_byte > position))
      |> Enum.reject(&String.starts_with?(Enum.at(@capture_names, &1.capture_id), "_"))
      |> Enum.reduce(nil, fn span, best ->
        if best == nil or scope_rank(span) > scope_rank(best), do: span, else: best
      end)

    case winner && Enum.at(@capture_names, winner.capture_id) do
      "string" -> :string
      "comment" -> :comment
      _other -> :code
    end
  end

  defp scope_rank(span),
    do: {span.layer, -(span.end_byte - span.start_byte), span.pattern_index}

  defp position_gen(text),
    do: one_of([constant(0), constant(byte_size(text)), integer(0..(byte_size(text) + 3))])

  # ── Properties ───────────────────────────────────────────────────────

  property "overlapping_spans returns exactly the spans a full scan finds, in tuple order" do
    check all(
            {text, spans} <- case_gen(),
            first_byte <- position_gen(text),
            width <- one_of([constant(0), integer(0..60)])
          ) do
      hl = highlight(spans)
      end_byte = first_byte + width

      assert {found, _read} = Highlight.overlapping_spans(hl, first_byte, end_byte)
      assert found == naive_overlapping(spans, first_byte, end_byte)
    end
  end

  property "scope_at agrees with a full scan" do
    check all({text, spans} <- case_gen(), position <- position_gen(text)) do
      assert Highlight.scope_at(highlight(spans), position) == naive_scope(spans, position)
    end
  end

  property "comment_ranges_for_line agrees with a full scan on every line, empty lines included" do
    check all({text, spans} <- case_gen()) do
      hl = highlight(spans)

      for {line, offset} <- lines_with_offsets(text) do
        assert Highlight.comment_ranges_for_line(hl, line, offset) ==
                 naive_comment_ranges(spans, line, offset)
      end
    end
  end

  # A batch that starts at byte 0 walks every span from the first, as every lookup did before the index.
  property "styles_for_line and a batch from any line agree with a batch over the whole document" do
    check all({text, spans} <- case_gen()) do
      hl = highlight(spans)
      lines = lines_with_offsets(text)
      full_scan = Highlight.styles_for_visible_lines(hl, lines)

      for {{line, offset}, index} <- Enum.with_index(lines) do
        expected = Enum.at(full_scan, index)
        assert Highlight.styles_for_line(hl, line, offset) == expected
        [from_here | _rest] = Highlight.styles_for_visible_lines(hl, Enum.drop(lines, index))
        assert from_here == expected
      end
    end
  end

  property "masked batches agree with a batch over the whole document" do
    check all({text, spans} <- case_gen(), first_line <- integer(0..29)) do
      hl = highlight(spans)
      lines = lines_with_offsets(text)
      first_line = min(first_line, Enum.count(lines) - 1)
      {_text, first_offset} = Enum.at(lines, first_line)
      tail = lines |> Enum.drop(first_line) |> Enum.map(&elem(&1, 0))
      dirty = MapSet.new(0..(Enum.count(tail) - 1))

      assert Highlight.styles_for_text_lines_masked(hl, tail, first_offset, dirty) ==
               hl |> Highlight.styles_for_visible_lines(lines) |> Enum.drop(first_line)
    end
  end

  test "an empty span set finds nothing at the start and the end" do
    hl = highlight([])

    assert Highlight.overlapping_spans(hl, 0, 0) == {[], 0}
    assert Highlight.overlapping_spans(hl, 0, 10) == {[], 0}
    assert Highlight.scope_at(hl, 0) == :code
    assert Highlight.comment_ranges_for_line(hl, "", 0) == []
  end

  # ── Work bounds (AC 4) ───────────────────────────────────────────────

  describe "a lookup near the end of a 7,000-line file" do
    setup do
      line = "  value = call(arg) # note"
      line_bytes = byte_size(line) + 1
      line_count = 7_000

      # Three short spans per line, as an identifier, a call and a trailing comment.
      short =
        for row <- 0..(line_count - 1), span <- row_spans(row * line_bytes), do: span

      # A heredoc from line 10 to the last line, a fenced block inside it, and a long comment near the end.
      long = [
        Span.new(10 * line_bytes, line_count * line_bytes - 1, 1),
        Span.new(100 * line_bytes, 6_995 * line_bytes, 2),
        Span.new(6_980 * line_bytes, 6_986 * line_bytes, 0)
      ]

      spans = Enum.sort_by(long ++ short, & &1.start_byte)

      %{
        hl: highlight(spans),
        spans: spans,
        text: line,
        line_bytes: line_bytes,
        span_count: length(spans)
      }
    end

    test "scope_at and the single-line lookups read a few dozen of the 21,000 spans", ctx do
      offset = 6_990 * ctx.line_bytes
      line_end = offset + byte_size(ctx.text)

      {containing, read_at_position} = Highlight.overlapping_spans(ctx.hl, offset + 4, offset + 5)
      {on_line, read_for_line} = Highlight.overlapping_spans(ctx.hl, offset, line_end)

      # The heredoc and the fenced block start thousands of lines up and still cover the position.
      assert Enum.count(containing, &(&1.start_byte < offset)) == 2
      assert Enum.count(on_line) == 5
      assert ctx.span_count > 21_000
      assert read_at_position <= 64
      assert read_for_line <= 64

      assert Highlight.scope_at(ctx.hl, offset + 4) == :code
      assert Highlight.comment_ranges_for_line(ctx.hl, ctx.text, offset) == [{20, 26}]
    end

    # A markdown fenced block is one capture around every long span inside it. Each long span that starts between
    # the block and the position is read once; the short spans before the position still are not.
    test "inside a block that encloses many long spans, a lookup reads those long spans and no others",
         ctx do
      inner_long =
        for row <- 200..6_900//20,
            do: Span.new(row * ctx.line_bytes, (row + 6) * ctx.line_bytes, 1)

      hl = ctx.spans |> Enum.concat(inner_long) |> Enum.sort_by(& &1.start_byte) |> highlight()
      offset = 6_990 * ctx.line_bytes

      {containing, read} = Highlight.overlapping_spans(hl, offset + 4, offset + 5)

      assert Enum.count(containing) == 3
      assert read <= Enum.count(inner_long) + 64
    end
  end

  defp row_spans(offset) do
    [
      Span.new(offset + 2, offset + 7, 5),
      Span.new(offset + 10, offset + 14, 2),
      Span.new(offset + 20, offset + 26, 0)
    ]
  end
end
