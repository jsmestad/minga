defmodule Minga.Language.Highlight.LineSpansTest do
  @moduledoc """
  The `highlight_line_spans` record format (#4475): one line's records decode in order, and the lines of a result expand back to its absolute spans.

  A small encoder below follows the documented rule independently of the parser, so the examples and the property check the format, and the Zig tests and `Minga.Parser.LineSpansParserTest` check that the parser writes it.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Language.Highlight.LineSpans
  alias Minga.Language.Highlight.LineSpans.Record
  alias Minga.Language.Highlight.Span

  @line_end 0xFFFF_FFFF

  # ── A test-only encoder, straight from the rule in the moduledoc ──

  # Every line's records for `spans`, which must be sorted by start byte.
  defp encode(text, spans) do
    starts = line_starts(text)
    count = length(starts)

    starts
    |> Enum.with_index()
    |> Enum.map(fn {line_start, line} ->
      next_start = if line + 1 < count, do: Enum.at(starts, line + 1)

      for span <- spans,
          on_line?(span, starts, line),
          into: <<>>,
          do: record(span, starts, line, line_start, next_start)
    end)
    |> List.to_tuple()
  end

  defp line_starts(text), do: [0 | for({at, 1} <- :binary.matches(text, "\n"), do: at + 1)]

  defp first_line(span, starts), do: Enum.count(starts, &(&1 <= span.start_byte)) - 1

  defp on_line?(span, starts, line) do
    first = first_line(span, starts)
    line == first or (line > first and span.end_byte > Enum.at(starts, line))
  end

  defp record(span, starts, line, line_start, next_start) do
    first? = line == first_line(span, starts)
    below? = next_start != nil and span.end_byte > next_start
    start_col = if first?, do: span.start_byte - line_start, else: 0
    end_col = if below?, do: @line_end, else: span.end_byte - line_start
    flags = if(first?, do: 0, else: 1) + if(below?, do: 2, else: 0)

    <<start_col::32, end_col::32, span.end_byte - span.start_byte::32, span.capture_id::16,
      span.pattern_index::16, span.layer::16, flags::8>>
  end

  defp rec(start_col, end_col, width, flags) do
    %Record{
      start_col: start_col,
      end_col: end_col,
      width: width,
      capture_id: 3,
      pattern_index: 4,
      layer: 0,
      continued_above: flags in [:above, :both],
      continues_below: flags in [:below, :both]
    }
  end

  defp span(start_byte, end_byte), do: Span.new(start_byte, end_byte, 3, 4, 0)

  # ── Examples ──

  # {name, text, spans, every line's records}
  @cases [
    {"empty text has one line", "", [], [[]]},
    {"zero-width span in an empty text", "", [{0, 0}], [[{0, 0, 0, :none}]]},
    {"no trailing newline", "ab", [{0, 2}], [[{0, 2, 2, :none}]]},
    {"a trailing newline adds an empty last line", "ab\n", [{0, 2}], [[{0, 2, 2, :none}], []]},
    {"only newlines", "\n\n", [], [[], [], []]},
    {"span ending at the end of a line's content", "ab\ncd", [{0, 2}], [[{0, 2, 2, :none}], []]},
    {"span ending at column 0 of the next line counts the newline", "ab\ncd", [{1, 3}],
     [[{1, 3, 2, :none}], []]},
    {"zero-width spans at a line end and a line start", "ab\ncd", [{2, 2}, {3, 3}],
     [[{2, 2, 0, :none}], [{0, 0, 0, :none}]]},
    {"span covering three lines", "a\nbb\nccc\nd", [{1, 7}],
     [[{1, :line_end, 6, :below}], [{0, :line_end, 6, :both}], [{0, 2, 6, :above}], []]},
    {"nested multi-line spans put the continuing span first", "a\nbb\nccc\nd", [{0, 9}, {2, 6}],
     [
       [{0, :line_end, 9, :below}],
       [{0, :line_end, 9, :both}, {0, :line_end, 4, :below}],
       [{0, 4, 9, :above}, {0, 1, 4, :above}],
       []
     ]},
    {"span through the end of a text without a trailing newline", "ab\ncd", [{1, 5}],
     [[{1, :line_end, 4, :below}], [{0, 2, 4, :above}]]},
    {"CRLF: the carriage return is a byte of the line", "ab\r\ncd\r\n", [{0, 4}, {2, 3}, {4, 8}],
     [[{0, 4, 4, :none}, {2, 3, 1, :none}], [{0, 4, 4, :none}], []]}
  ]

  describe "records/1 and expand/2" do
    test "decode every edge case to the records written out by hand and expand to its spans" do
      for {name, text, ranges, expected_lines} <- @cases do
        spans = Enum.map(ranges, fn {s, e} -> span(s, e) end)
        lines = encode(text, spans)

        decoded = lines |> Tuple.to_list() |> Enum.map(&LineSpans.records/1)

        expected =
          Enum.map(expected_lines, fn records ->
            Enum.map(records, fn {s, e, w, f} -> rec(s, e, w, f) end)
          end)

        assert decoded == expected, name
        assert LineSpans.expand(lines, text) == {:ok, spans}, name
      end
    end

    test "identical ranges on different layers keep their order and layers" do
      spans = [Span.new(0, 5, 1, 2, 1), Span.new(0, 5, 7, 2, 0)]
      lines = encode("ab\ncd", spans)

      for line <- Tuple.to_list(lines) do
        assert [%Record{layer: 1, capture_id: 1}, %Record{layer: 0, capture_id: 7}] =
                 LineSpans.records(line)
      end

      assert LineSpans.expand(lines, "ab\ncd") == {:ok, spans}
    end

    test "expand/2 rejects text with a different number of lines" do
      lines = encode("a\nb", [span(0, 1)])
      assert LineSpans.expand(lines, "a") == {:error, :line_count_mismatch}
      assert LineSpans.expand(lines, "a\nb\n") == {:error, :line_count_mismatch}
    end

    test "records/1 raises on a binary that is not a whole number of records" do
      assert LineSpans.records(<<>>) == []
      assert_raise ArgumentError, fn -> LineSpans.records(<<0::8>>) end
    end

    test "record_size/0 is the 19-byte wire record" do
      assert LineSpans.record_size() == 19
      assert byte_size(record(span(0, 1), [0], 0, 0, nil)) == LineSpans.record_size()
    end
  end

  # ── Property ──

  defp text_gen, do: string([?a, ?b, ?\n, ?\r], max_length: 40)

  defp spans_gen(size) do
    {integer(0..(size + 2)), integer(0..(size + 2)), integer(0..5), integer(0..3), integer(0..2)}
    |> tuple()
    |> list_of(max_length: 12)
    |> map(fn raw ->
      raw
      |> Enum.map(fn {a, b, capture, pattern, layer} ->
        Span.new(min(a, b), max(a, b), capture, pattern, layer)
      end)
      |> Enum.sort_by(& &1.start_byte)
    end)
  end

  property "expanding the lines of any text and start-sorted spans gives the spans back, in order" do
    check all(
            text <- text_gen(),
            spans <- spans_gen(byte_size(text))
          ) do
      lines = encode(text, spans)
      assert tuple_size(lines) == length(line_starts(text))
      assert LineSpans.expand(lines, text) == {:ok, spans}

      # Each span has exactly one record that starts it, and continued records never start a span.
      starting =
        lines
        |> Tuple.to_list()
        |> Enum.flat_map(&LineSpans.records/1)
        |> Enum.count(&(not &1.continued_above))

      assert starting == length(spans)
    end
  end
end
