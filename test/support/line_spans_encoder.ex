defmodule Minga.Test.LineSpansEncoder do
  @moduledoc """
  Builds the line binaries of a `highlight_line_spans` result from absolute spans and the text they describe, for tests that install highlights without the parser.

  It follows the rule in `Minga.Language.Highlight.LineSpans` independently of the parser: a span has a record on its start line and on every later line that starts before its end, each clipped to its line. `Minga.Language.Highlight.LineSpans.expand/2` turns the result back into the same spans.
  """

  alias Minga.Language.Highlight.Span

  @line_end 0xFFFF_FFFF

  @doc "Returns one binary per line of `text` for `spans`, which must be sorted by start byte."
  @spec encode([Span.t()], String.t()) :: tuple()
  def encode(spans, text) when is_list(spans) and is_binary(text) do
    starts = [0 | for({at, 1} <- :binary.matches(text, "\n"), do: at + 1)] |> List.to_tuple()
    count = tuple_size(starts)
    by_line = Enum.reduce(spans, %{}, fn span, acc -> add_span(acc, span, starts, count) end)

    0..(count - 1)//1
    |> Enum.map(fn line ->
      by_line |> Map.get(line, []) |> Enum.reverse() |> IO.iodata_to_binary()
    end)
    |> List.to_tuple()
  end

  @spec add_span(map(), Span.t(), tuple(), pos_integer()) :: map()
  defp add_span(acc, span, starts, count) do
    first = line_of(starts, span.start_byte, 0, count)
    add_records(acc, span, first, first, starts, count)
  end

  defp add_records(acc, span, line, first, starts, count) do
    if line < count and (line == first or elem(starts, line) < span.end_byte) do
      record = record(span, line, first, starts, count)

      acc
      |> Map.update(line, [record], &[record | &1])
      |> add_records(span, line + 1, first, starts, count)
    else
      acc
    end
  end

  # The last line whose start is at or before `byte`, by binary search over the line starts in `[low, high)`.
  @spec line_of(tuple(), non_neg_integer(), non_neg_integer(), pos_integer()) :: non_neg_integer()
  defp line_of(_starts, _byte, low, high) when high - low <= 1, do: low

  defp line_of(starts, byte, low, high) do
    middle = div(low + high, 2)

    if elem(starts, middle) <= byte,
      do: line_of(starts, byte, middle, high),
      else: line_of(starts, byte, low, middle)
  end

  @spec record(Span.t(), non_neg_integer(), non_neg_integer(), tuple(), pos_integer()) :: binary()
  defp record(span, line, first, starts, count) do
    line_start = elem(starts, line)
    below? = line + 1 < count and span.end_byte > elem(starts, line + 1)
    start_col = if line == first, do: span.start_byte - line_start, else: 0
    end_col = if below?, do: @line_end, else: span.end_byte - line_start
    flags = if(line == first, do: 0, else: 1) + if(below?, do: 2, else: 0)

    <<start_col::32, end_col::32, span.end_byte - span.start_byte::32, span.capture_id::16,
      span.pattern_index::16, span.layer::16, flags::8>>
  end
end
