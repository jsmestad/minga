defmodule MingaEditor.Shell.Traditional.Chrome.Helpers do
  @moduledoc """
  Helper for Traditional shell chrome geometry.

  Collects vertical split-separator positions from the window tree. The GUI
  adapter renders these as native Metal quads (0x84 opcode); the
  `SplitSeparatorsBuilder` consumes `collect_vertical_separators/2`.

  The cell-grid painters this module used to carry (tab bar, workspace row,
  which-key popup, separator `│` draws, horizontal separator bars) were removed
  in #2311 — the semantic frontends render those surfaces natively and nothing
  consumed the cell draws.
  """

  alias MingaEditor.WindowTree

  @typep separator_span :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @doc """
  Collects vertical separator positions from the window tree.

  Returns a list of `{col, start_row, end_row}` tuples for each vertical split
  border. The GUI adapter renders native Metal quads (0x84 opcode) from these.
  """
  @spec collect_vertical_separators(WindowTree.t(), WindowTree.rect()) :: [separator_span()]
  def collect_vertical_separators(tree, rect), do: collect_separators(tree, rect)

  @spec collect_separators(WindowTree.t(), WindowTree.rect()) :: [separator_span()]
  defp collect_separators({:leaf, _}, _rect), do: []

  # Degenerate dimensions: nothing to render.
  defp collect_separators(_tree, {_row, _col, width, height})
       when width <= 1 or height <= 0,
       do: []

  defp collect_separators({:split, dir, first, second, size}, {row, _, _, height} = rect) do
    {position, first_rect, second_rect} = WindowTree.split_geometry(dir, rect, size)
    children = collect_separators(first, first_rect) ++ collect_separators(second, second_rect)

    case dir do
      :vertical -> [{position, row, row + height - 1} | children]
      :horizontal -> children
    end
  end
end
