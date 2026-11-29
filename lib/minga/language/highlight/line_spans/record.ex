defmodule Minga.Language.Highlight.LineSpans.Record do
  @moduledoc """
  One `highlight_line_spans` record: the part of one highlight span that lies on one line.

  Columns are byte offsets from the start of the line. `end_col` is `:line_end` when the span continues past the end of this line. `width` is the whole span's byte width, the same on every line the span touches, because precedence between overlapping spans uses it. `continued_above` is true when the span started on an earlier line, and `continues_below` when it goes on to the next line.

  `Minga.Language.Highlight.LineSpans` owns the wire layout and decodes these records.
  """

  import Bitwise

  @typedoc "A span's part on one line."
  @type t :: %__MODULE__{
          start_col: non_neg_integer(),
          end_col: non_neg_integer() | :line_end,
          width: non_neg_integer(),
          capture_id: non_neg_integer(),
          pattern_index: non_neg_integer(),
          layer: non_neg_integer(),
          continued_above: boolean(),
          continues_below: boolean()
        }

  @enforce_keys [
    :start_col,
    :end_col,
    :width,
    :capture_id,
    :pattern_index,
    :layer,
    :continued_above,
    :continues_below
  ]
  defstruct @enforce_keys

  @line_end 0xFFFF_FFFF
  @continued_above 0x01
  @continues_below 0x02

  @doc """
  Builds a record from its wire values: `end_col` `0xFFFFFFFF` means `:line_end`, and `flags` bit 0 is `continued_above`, bit 1 `continues_below`.
  """
  @spec new(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          0..255
        ) :: t()
  def new(start_col, end_col, width, capture_id, pattern_index, layer, flags)
      when is_integer(start_col) and is_integer(end_col) and is_integer(width) and
             is_integer(flags) do
    %__MODULE__{
      start_col: start_col,
      end_col: if(end_col == @line_end, do: :line_end, else: end_col),
      width: width,
      capture_id: capture_id,
      pattern_index: pattern_index,
      layer: layer,
      continued_above: band(flags, @continued_above) != 0,
      continues_below: band(flags, @continues_below) != 0
    }
  end
end
