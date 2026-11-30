defmodule MingaEditor.RenderModel.Window.FoldSummary do
  @moduledoc """
  The tail a closed fold's header row draws after its line's text.

  The tail is one unpainted cell, the capsule, one unpainted cell and the number of lines the fold hides. The capsule is a midline ellipsis with one padding cell on each side, drawn on a tint; a click on it opens the fold. A decoration fold has no line text, so its row starts with the capsule.

  A window fold whose last line closes it, such as `end` or `}`, keeps that line's word after the capsule, so the header still reads as code: one unpainted cell, the closer in its own colours, two unpainted cells and the count. The count then leaves out the closing line, because the reader sees it, and a fold that hides nothing else draws no count. `closer/2` decides which last lines close a fold.

  Every producer of a fold header composes its tail here, and the pointer finds the capsule here, so the text, the spans and the click read one layout.
  """

  alias Minga.Core.Face
  alias Minga.Core.Plural
  alias Minga.Core.Unicode
  alias Minga.RenderModel.Window.Span
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.Theme

  @capsule " ⋯ "
  @ellipsis "⋯"
  @closer_max_cells 20

  # A fold's last line is a closer only when it closes something: a manual fold or a markdown section ends on ordinary
  # content. So a closer starts with a closing delimiter, or its first word (its leading run of letters, digits and
  # underscores) is a closing keyword. `end)` closes a fold; `end_time = 5` does not.
  @closing_tokens [
    delimiters: [")", "]", "}", ~s("""), "'''", "</"],
    words:
      ~w(end fi done esac od endif endfor endwhile endfunction endmodule endcase endclass enddef)
  ]

  @typedoc "A closer composed for a header: its text and its spans, in display columns from the closer's first cell."
  @type closer :: {String.t(), [Span.t()]}

  @doc """
  Returns the word a fold's last line closes it with, or nil when the fold has no closer.

  The last line closes the fold when its text, trimmed of surrounding whitespace, is not empty, is at most 20 display cells, holds no `⋯`, starts with a closing token, and the line starts with exactly the header line's leading whitespace. A closing token is a closing delimiter (a bracket, a triple quote or `</`) or a first word such as `end`, `fi` or `done`, so `end)`, `};` and `</div>` close a fold while `# B`, `line 30` and `ending` do not. A `>` and a code fence are left out, because a markdown section can end on a quote or a fence that does not close it. Without the ellipsis rule a closer could hold a capsule and move the click target; see `capsule_column/1`.
  """
  @spec closer(String.t(), String.t()) :: String.t() | nil
  def closer(header_line, last_line) when is_binary(header_line) and is_binary(last_line) do
    word = String.trim(last_line)

    cond do
      word == "" -> nil
      leading_whitespace(last_line) != leading_whitespace(header_line) -> nil
      Unicode.display_width(word) > @closer_max_cells -> nil
      String.contains?(word, @ellipsis) -> nil
      closing_token?(word) -> word
      true -> nil
    end
  end

  @spec closing_token?(String.t()) :: boolean()
  defp closing_token?(word) do
    String.starts_with?(word, @closing_tokens[:delimiters]) or
      leading_word(word) in @closing_tokens[:words]
  end

  # The identifier a word starts with: its leading run of ASCII letters, digits and underscores.
  @spec leading_word(String.t()) :: String.t()
  defp leading_word(word) do
    [letters] = Regex.run(~r/\A[A-Za-z0-9_]*/, word)
    letters
  end

  @doc """
  Returns the closer's styled segments, cut from the last line's own segments, or nil when the fold has no closer.

  With no segments for the last line, or segments that do not spell it, the closer is one segment in the default face.
  """
  @spec closer_segments(String.t(), String.t(), [Highlight.styled_segment()] | nil) ::
          [Highlight.styled_segment()] | nil
  def closer_segments(header_line, last_line, segments) do
    case closer(header_line, last_line) do
      nil -> nil
      word -> styled_closer(word, byte_size(leading_whitespace(last_line)), segments)
    end
  end

  @spec styled_closer(String.t(), non_neg_integer(), [Highlight.styled_segment()] | nil) ::
          [Highlight.styled_segment()]
  defp styled_closer(word, _from, nil), do: [{word, Face.new()}]

  defp styled_closer(word, from, segments) do
    cut = cut_segments(segments, from, from + byte_size(word), 0, [])

    if Enum.map_join(cut, &elem(&1, 0)) == word, do: cut, else: [{word, Face.new()}]
  end

  # The parts of `segments` between two byte offsets of the text they spell, in order.
  @spec cut_segments(
          [Highlight.styled_segment()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [Highlight.styled_segment()]
        ) :: [Highlight.styled_segment()]
  defp cut_segments([], _from, _to, _at, acc), do: Enum.reverse(acc)
  defp cut_segments(_segments, _from, to, at, acc) when at >= to, do: Enum.reverse(acc)

  defp cut_segments([{text, face} | rest], from, to, at, acc) do
    size = byte_size(text)
    first = max(from, at)
    past = min(to, at + size)

    acc =
      if past > first,
        do: [{binary_part(text, first - at, past - first), face} | acc],
        else: acc

    cut_segments(rest, from, to, at + size, acc)
  end

  @spec leading_whitespace(String.t()) :: String.t()
  defp leading_whitespace(text),
    do: binary_part(text, 0, byte_size(text) - byte_size(String.trim_leading(text)))

  @doc """
  Appends a closed window fold's tail to the composed text and spans of its header line.

  The unpainted cell before the capsule belongs to the line even when the line is empty, so a click there places the
  cursor on the header instead of opening the fold. With a closer, the count leaves out the closing line, and a fold
  that hides only that line draws no count.
  """
  @spec append(String.t(), [Span.t()], pos_integer(), Theme.fold_summary_colors(), closer() | nil) ::
          {String.t(), [Span.t()]}
  def append(composed, spans, hidden, colors, closer \\ nil)

  def append(composed, spans, hidden, colors, nil) when is_integer(hidden) and hidden > 0 do
    prefix = composed <> " "
    {capsule_span, capsule_end} = capsule(prefix, colors)
    {count_text, count_spans} = count(" ", capsule_end + 1, hidden, colors)
    {prefix <> @capsule <> count_text, Enum.concat(spans, [capsule_span | count_spans])}
  end

  def append(composed, spans, hidden, colors, {word, word_spans})
      when is_integer(hidden) and hidden > 0 do
    prefix = composed <> " "
    {capsule_span, capsule_end} = capsule(prefix, colors)
    word_start = capsule_end + 1
    word_width = Unicode.display_width(word)

    word_spans =
      Enum.flat_map(word_spans, &Span.rebase_to_visual_row(&1, 0, word_width, word_start))

    {count_text, count_spans} = count("  ", word_start + word_width + 2, hidden - 1, colors)

    {prefix <> @capsule <> " " <> word <> count_text,
     Enum.concat([spans, [capsule_span | word_spans], count_spans])}
  end

  @doc "Returns the row of a closed decoration fold, which has no line text: the tail alone, starting with the capsule."
  @spec decoration(pos_integer(), Theme.fold_summary_colors()) :: {String.t(), [Span.t()]}
  def decoration(hidden, colors) when is_integer(hidden) and hidden > 0 do
    {capsule_span, capsule_end} = capsule("", colors)
    {count_text, count_spans} = count(" ", capsule_end + 1, hidden, colors)
    {@capsule <> count_text, [capsule_span | count_spans]}
  end

  # The capsule's span after `prefix`, with the column it ends at.
  @spec capsule(String.t(), Theme.fold_summary_colors()) :: {Span.t(), non_neg_integer()}
  defp capsule(prefix, colors) do
    capsule_start = Unicode.display_width(prefix)
    capsule_end = capsule_start + Unicode.display_width(@capsule)

    capsule_span =
      Span.from_face(
        Face.new(fg: colors.capsule_fg, bg: colors.capsule_bg),
        capsule_start,
        capsule_end
      )

    {capsule_span, capsule_end}
  end

  # The count of `lines` at column `count_start`, after the unpainted `gap` that leads to it. No line, no count.
  @spec count(String.t(), non_neg_integer(), non_neg_integer(), Theme.fold_summary_colors()) ::
          {String.t(), [Span.t()]}
  defp count(_gap, _count_start, 0, _colors), do: {"", []}

  defp count(gap, count_start, lines, colors) do
    count = Plural.count(lines, "line", "lines")

    count_span =
      Span.from_face(
        Face.new(fg: colors.count_fg),
        count_start,
        count_start + Unicode.display_width(count)
      )

    {gap <> count, [count_span]}
  end

  @doc """
  Returns the display column a fold header's capsule starts at, or nil for text with no capsule.

  The capsule is the last one in the row: a closer and a count hold no ellipsis, so a capsule in the line's own text
  comes first.
  """
  @spec capsule_column(String.t()) :: non_neg_integer() | nil
  def capsule_column(text) when is_binary(text) do
    case :binary.matches(text, @capsule) do
      [] ->
        nil

      matches ->
        {position, _length} = List.last(matches)
        Unicode.display_width(binary_part(text, 0, position))
    end
  end
end
