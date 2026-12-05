defmodule Minga.Buffer.LineTraversal do
  @moduledoc """
  Unvisited original lines in an edit-aware traversal. Consuming a line removes
  its mark, and a splice removes marks on deleted rows without marking inserted
  rows. The ordered tree shifts a suffix lazily instead of visiting every mark
  after each edit.
  """

  alias Minga.Buffer.LocalMarks
  alias Minga.Core.LazyRowTree, as: Tree

  @opaque t :: Tree.t(:marked, non_neg_integer())

  @spec new([non_neg_integer()]) :: t()
  def new(lines) do
    lines
    |> Enum.map(fn line -> {line, :marked, :erlang.phash2({:line_traversal, line})} end)
    |> Tree.from_sorted(&summarize/4)
  end

  @spec take(t()) :: :done | {non_neg_integer(), t()}
  def take(nil), do: :done

  def take(tree) do
    first = Tree.summary(tree)
    {first, Tree.update(tree, first, fn :marked -> :delete end, &summarize/4, &shift/2)}
  end

  @spec adjust(t(), [LocalMarks.change()]) :: t()
  def adjust(tree, changes), do: Enum.reduce(changes, tree, &apply_change/2)

  @spec apply_change(LocalMarks.change(), t()) :: t()
  defp apply_change(:unknown, _tree), do: nil

  defp apply_change({:splice, first, removed, inserted}, tree),
    do: splice(tree, first, removed, inserted)

  # A split retains its first row; a join consumes subsequent rows even if
  # some of their text survives on the first row.
  defp apply_change({:range, {first, _}, {old_last, _}, {new_last, _}}, tree),
    do: splice(tree, first + 1, old_last - first, new_last - first)

  @spec splice(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) :: t()
  defp splice(tree, first, removed, inserted) do
    {before, rest} = Tree.split(tree, first, &summarize/4, &shift/2)
    {_deleted, after_rows} = Tree.split(rest, first + removed, &summarize/4, &shift/2)
    shifted = Tree.shift(after_rows, inserted - removed, &shift/2)
    Tree.merge(before, shifted, &summarize/4, &shift/2)
  end

  @spec summarize(non_neg_integer(), :marked, non_neg_integer() | nil, non_neg_integer() | nil) ::
          non_neg_integer()
  defp summarize(key, :marked, left, _right), do: left || key

  @spec shift(non_neg_integer(), integer()) :: non_neg_integer()
  defp shift(minimum, delta), do: minimum + delta
end
