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

    spans
    |> Enum.reduce(%{}, fn span, acc -> add_span(acc, span, starts, count) end)
    |> then(fn by_line ->
      for line <- 0..(count - 1)//1 do
        by_line |> Map.get(line, []) |> Enum.reverse() |> IO.iodata_to_binary()
      end
    end)
    |> List.to_tuple()
  end

  @spec add_span(map(), Span.t(), tuple(), pos_integer()) :: map()
  defp add_span(acc, span, starts, count) do
    first = line_of(starts, span.start_byte, 0, count)

    Enum.reduce_while(first..(count - 1)//1, acc, fn line, acc ->
      if line == first or elem(starts, line) < span.end_byte do
        record = record(span, line, first, starts, count)
        {:cont, Map.update(acc, line, [record], &[record | &1])}
      else
        {:halt, acc}
      end
    end)
  end

  # The last line whose start is at or before `byte`.
  @spec line_of(tuple(), non_neg_integer(), non_neg_integer(), pos_integer()) :: non_neg_integer()
  defp line_of(starts, byte, line, count) do
    if line + 1 < count and elem(starts, line + 1) <= byte,
      do: line_of(starts, byte, line + 1, count),
      else: line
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
