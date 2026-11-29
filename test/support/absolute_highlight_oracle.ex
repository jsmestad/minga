defmodule Minga.Test.AbsoluteHighlightOracle do
  @moduledoc """
  A naive reference for syntax highlighting over absolute spans, for property tests of the line store's consumers.

  The editor keeps a highlight as per-line records (`Minga.Language.Highlight.LineSpans`). This module answers the same questions from the start-sorted absolute spans those records were built from, one byte at a time, with no index and no line store, so a property can compare the two representations. It follows the precedence the editor has always used: among the non-internal spans that cover a byte, a higher layer wins, then a narrower span, then a higher pattern index, then the span that comes first in start order.

  Spans are `Minga.Language.Highlight.Span` structs sorted by start byte. `names` is the tuple of capture names their ids index.
  """

  alias Minga.Core.Face
  alias Minga.Core.Unicode
  alias Minga.Language.Highlight.Span
  alias MingaEditor.UI.Face.Registry, as: FaceRegistry

  @comment_delimiters ["#", "//", "/*", "--", "%", "\"", "<!--", "<%!--", ";", "{-", "(*"]

  @typedoc "A styled piece of a line, as `MingaEditor.UI.Highlight` paints it."
  @type segment :: {String.t(), Face.t()}

  @doc """
  Paints one line of text that starts at `line_start` from the spans, one byte at a time.

  Adjacent bytes with the same face form one segment, so compare it with `merge/1` of the editor's segments.
  """
  @spec styles_for_line([Span.t()], tuple(), FaceRegistry.t(), String.t(), non_neg_integer()) ::
          [segment()]
  def styles_for_line(spans, names, registry, line_text, line_start) do
    line_end = line_start + byte_size(line_text)
    near = Enum.filter(spans, &(&1.start_byte < line_end and &1.end_byte > line_start))

    0..(byte_size(line_text) - 1)//1
    |> Enum.map(fn col ->
      face =
        case winner(near, names, line_start + col) do
          nil -> Face.new()
          span -> FaceRegistry.style_for(registry, elem(names, span.capture_id))
        end

      {binary_part(line_text, col, 1), face}
    end)
    |> merge()
  end

  @doc "Joins adjacent segments with equal faces and drops empty ones, so two paintings compare by their colors."
  @spec merge([segment()]) :: [segment()]
  def merge(segments) do
    segments
    |> Enum.reject(fn {text, _face} -> text == "" end)
    |> Enum.chunk_by(fn {_text, face} -> face end)
    |> Enum.map(fn [{_text, face} | _rest] = chunk ->
      {Enum.map_join(chunk, fn {text, _face} -> text end), face}
    end)
  end

  @doc "Returns the scope at a byte, classifying a comment capture from the text at its start when `source` is given."
  @spec scope_at([Span.t()], tuple(), non_neg_integer(), String.t() | nil) ::
          :code | :string | :comment
  def scope_at(spans, names, byte, source) do
    case winner(spans, names, byte) do
      nil -> :code
      span -> classify(name(names, span.capture_id), source, span)
    end
  end

  @doc "Returns the byte ranges of a line covered by comment captures, in span order."
  @spec comment_ranges([Span.t()], tuple(), String.t(), non_neg_integer()) ::
          [{non_neg_integer(), non_neg_integer()}]
  def comment_ranges(spans, names, line_text, line_start) do
    line_end = line_start + byte_size(line_text)

    for span <- spans,
        span.start_byte < line_end and span.end_byte > line_start,
        String.starts_with?(name(names, span.capture_id) || "", "comment"),
        start_col = max(span.start_byte, line_start) - line_start,
        end_col = min(span.end_byte, line_end) - line_start,
        end_col > start_col,
        do: {start_col, end_col}
  end

  @doc """
  Returns the conceals prettify-symbols makes: for each span, in reverse start order, whose capture names a rule and whose text is the rule's source, its start and end positions and the replacement.
  """
  @spec prettify_conceals([Span.t()], tuple(), [map()], String.t()) ::
          [
            {{non_neg_integer(), non_neg_integer()}, {non_neg_integer(), non_neg_integer()},
             String.t()}
          ]
  def prettify_conceals(spans, names, rules, content) do
    lines = String.split(content, "\n")

    Enum.reduce(spans, [], fn span, acc ->
      text = binary_part(content, span.start_byte, span.end_byte - span.start_byte)
      capture = name(names, span.capture_id)

      case Enum.find(rules, &(capture in &1.captures and &1.source == text)) do
        nil ->
          acc

        rule ->
          start_pos = Unicode.position_at_byte_offset(lines, span.start_byte)
          end_pos = Unicode.position_at_byte_offset(lines, span.end_byte)
          [{start_pos, end_pos, rule.replacement} | acc]
      end
    end)
  end

  @doc "Returns the span whose capture decides a byte, by the precedence in the moduledoc, or `nil`."
  @spec winner([Span.t()], tuple(), non_neg_integer()) :: Span.t() | nil
  def winner(spans, names, byte) do
    spans
    |> Enum.filter(&(&1.start_byte <= byte and byte < &1.end_byte))
    |> Enum.reject(&String.starts_with?(name(names, &1.capture_id) || "", "_"))
    |> Enum.reduce(nil, fn
      span, nil -> span
      span, best -> if precedes?(span, best), do: span, else: best
    end)
  end

  # Strictly better: a tie keeps the span that came first.
  @spec precedes?(Span.t(), Span.t()) :: boolean()
  defp precedes?(span, best), do: rank(span) > rank(best)

  # A span mapped through an edit can carry the width it had before the edit as `:width`, which is what the
  # editor's records keep until the next parse result; precedence then uses that width.
  @spec rank(Span.t()) :: {non_neg_integer(), integer(), non_neg_integer()}
  defp rank(span),
    do: {span.layer, -Map.get(span, :width, span.end_byte - span.start_byte), span.pattern_index}

  @doc "Classifies the winning `span` by its capture name, reading a comment capture's text at its start in `source`."
  @spec classify_span(Span.t() | nil, tuple(), String.t() | nil) :: :code | :string | :comment
  def classify_span(nil, _names, _source), do: :code
  def classify_span(span, names, source), do: classify(name(names, span.capture_id), source, span)

  @spec classify(String.t() | nil, String.t() | nil, Span.t()) :: :code | :string | :comment
  defp classify(name, _source, _span) when name in ["string", "string.escape", "string.regexp"],
    do: :string

  defp classify("comment.documentation" <> _rest, _source, _span), do: :comment
  defp classify("comment", nil, _span), do: :comment

  defp classify("comment", source, span) do
    start = min(span.start_byte, byte_size(source))
    stop = min(max(span.end_byte, start), byte_size(source))
    trimmed = source |> binary_part(start, stop - start) |> String.trim_leading()

    if Enum.any?(@comment_delimiters, &String.starts_with?(trimmed, &1)),
      do: :comment,
      else: :code
  end

  defp classify(_name, _source, _span), do: :code

  @spec name(tuple(), non_neg_integer()) :: String.t() | nil
  defp name(names, id) when id < tuple_size(names), do: elem(names, id)
  defp name(_names, _id), do: nil
end
