defmodule MingaEditor.RenderModel.Window.FoldLayout do
  @moduledoc """
  Which source lines have rows in a resident store, given a window's closed folds.

  A closed fold shows one row, its header, on the fold's first line. The lines after it, to the fold's last
  line, have no rows. Every other line has one row. This value answers that question for one line in
  logarithmic time, so a frame that touches one line does not walk the lines a fold hides.

  Only the outermost folds matter: a fold inside a closed fold is hidden with it.
  """

  alias MingaEditor.FoldMap
  alias MingaEditor.RenderModel.Window.FoldSplices

  @enforce_keys [:folds]
  defstruct folds: {}

  @type t :: %__MODULE__{folds: tuple()}

  @typedoc "What a line shows: its own row, a fold header that also stands for `hidden` lines, or nothing."
  @type role :: :line | {:header, hidden :: pos_integer()} | :hidden

  @doc "Builds the layout of a window's closed folds."
  @spec new(FoldMap.t()) :: t()
  def new(%FoldMap{} = fold_map) do
    folds =
      fold_map
      |> FoldMap.visible_folds()
      |> Enum.map(&{&1.start_line, &1.end_line})
      |> Enum.sort()

    %__MODULE__{folds: List.to_tuple(folds)}
  end

  @doc "The layout of a window with no closed fold."
  @spec none() :: t()
  def none, do: %__MODULE__{folds: {}}

  @doc "Returns true when no fold is closed, so every line has one row."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{folds: folds}), do: tuple_size(folds) == 0

  @doc "Returns the closed folds as `{first_line, last_line}`, ascending and disjoint."
  @spec folds(t()) :: [FoldSplices.fold()]
  def folds(%__MODULE__{folds: folds}), do: Tuple.to_list(folds)

  @doc "Returns what `line` shows."
  @spec role(t(), non_neg_integer()) :: role()
  def role(%__MODULE__{folds: folds}, line) when is_integer(line) and line >= 0,
    do: search(folds, line, 0, tuple_size(folds) - 1)

  @spec search(tuple(), non_neg_integer(), integer(), integer()) :: role()
  defp search(_folds, _line, low, high) when low > high, do: :line

  defp search(folds, line, low, high) do
    middle = div(low + high, 2)

    case elem(folds, middle) do
      {^line, last} -> {:header, last - line}
      {first, last} when line > first and line <= last -> :hidden
      {first, _last} when line < first -> search(folds, line, low, middle - 1)
      {_first, _last} -> search(folds, line, middle + 1, high)
    end
  end
end
