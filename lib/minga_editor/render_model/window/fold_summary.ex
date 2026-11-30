defmodule MingaEditor.RenderModel.Window.FoldSummary do
  @moduledoc """
  The tail a closed fold's header row draws after its line's text.

  The tail is one unpainted cell, the capsule, one unpainted cell and the number of lines the fold hides. The capsule is a midline ellipsis with one padding cell on each side, drawn on a tint; a click on it opens the fold. A decoration fold has no line text, so its row starts with the capsule.

  Every producer of a fold header composes its tail here, and the pointer finds the capsule here, so the text, the spans and the click read one layout.
  """

  alias Minga.Core.Face
  alias Minga.Core.Plural
  alias Minga.Core.Unicode
  alias Minga.RenderModel.Window.Span
  alias MingaEditor.UI.Theme

  @capsule " ⋯ "

  @doc """
  Appends a closed window fold's tail to the composed text and spans of its header line.

  The unpainted cell before the capsule belongs to the line even when the line is empty, so a click there places the
  cursor on the header instead of opening the fold.
  """
  @spec append(String.t(), [Span.t()], pos_integer(), Theme.fold_summary_colors()) ::
          {String.t(), [Span.t()]}
  def append(composed, spans, hidden, colors) when is_integer(hidden) and hidden > 0,
    do: compose(composed <> " ", spans, hidden, colors)

  @doc "Returns the row of a closed decoration fold, which has no line text: the tail alone, starting with the capsule."
  @spec decoration(pos_integer(), Theme.fold_summary_colors()) :: {String.t(), [Span.t()]}
  def decoration(hidden, colors) when is_integer(hidden) and hidden > 0,
    do: compose("", [], hidden, colors)

  @spec compose(String.t(), [Span.t()], pos_integer(), Theme.fold_summary_colors()) ::
          {String.t(), [Span.t()]}
  defp compose(prefix, spans, hidden, colors) do
    capsule_start = Unicode.display_width(prefix)
    capsule_end = capsule_start + Unicode.display_width(@capsule)
    count = Plural.count(hidden, "line", "lines")
    count_start = capsule_end + 1
    count_end = count_start + Unicode.display_width(count)

    capsule_span =
      Span.from_face(
        Face.new(fg: colors.capsule_fg, bg: colors.capsule_bg),
        capsule_start,
        capsule_end
      )

    count_span = Span.from_face(Face.new(fg: colors.count_fg), count_start, count_end)

    {prefix <> @capsule <> " " <> count, Enum.concat(spans, [capsule_span, count_span])}
  end

  @doc """
  Returns the display column a fold header's capsule starts at, or nil for text with no capsule.

  The capsule is the last one in the row: a count holds no ellipsis, so a capsule in the line's own text comes first.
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
