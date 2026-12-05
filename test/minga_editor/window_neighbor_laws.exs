defmodule MingaEditor.WindowNeighborLaws do
  # Lynx runs Lake in an external process for each law group.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.WindowTree

  @moduletag timeout: 120_000

  # These are closed, concrete geometry laws over the exact production tree
  # layout and neighbor selection. They are not a universal proof over all
  # binary split trees or of the editor input/focus workflow.
  laws "a directional move cannot skip an intermediate split" do
    law(no_skip_left(), expects: skip_left() === {{:ok, 3}, {:ok, 1}, :error}, proof: ~LEAN"rfl")

    law(no_skip_up(), expects: skip_up() === {{:ok, 3}, {:ok, 1}, :error}, proof: ~LEAN"rfl")

    law(squeezed_edge(),
      expects: touching_moves() === {{:ok, 4}, {:ok, 3}, {:ok, 3}},
      proof: ~LEAN"rfl"
    )
  end

  laws "only positive overlap is eligible, and reverse moves require a unique edge" do
    law(no_diagonal(), expects: diagonal() === {{:ok, 2}, {:ok, 1}, :error}, proof: ~LEAN"rfl")

    law(many_to_one(),
      expects: many_to_one_moves() === {{:ok, 4}, {:ok, 3}, {:ok, 4}},
      proof: ~LEAN"rfl"
    )
  end

  defp skip_left do
    tree = left_tree()
    screen = {2, 7, 100, 22}

    {WindowTree.focus_neighbor(tree, 4, :left, screen),
     WindowTree.focus_neighbor(tree, 3, :left, screen),
     WindowTree.focus_neighbor(tree, 1, :left, screen)}
  end

  defp skip_up do
    near = {:split, :vertical, {:leaf, 2}, {:leaf, 3}, 0}
    tree = {:split, :horizontal, {:leaf, 1}, {:split, :horizontal, near, {:leaf, 4}, 4}, 4}
    screen = {7, 2, 22, 100}

    {WindowTree.focus_neighbor(tree, 4, :up, screen),
     WindowTree.focus_neighbor(tree, 3, :up, screen),
     WindowTree.focus_neighbor(tree, 1, :up, screen)}
  end

  defp touching_moves do
    middle = {:split, :vertical, {:leaf, 2}, {:leaf, 3}, 4}
    tree = {:split, :vertical, {:leaf, 1}, {:split, :vertical, middle, {:leaf, 4}, 0}, 0}
    screen = {5, 2, 13, 22}

    {WindowTree.focus_neighbor(tree, 3, :right, screen),
     WindowTree.focus_neighbor(tree, 4, :left, screen),
     WindowTree.focus_neighbor(tree, 2, :right, screen)}
  end

  defp diagonal do
    left = {:split, :horizontal, {:leaf, 1}, {:leaf, 5}, 5}
    bottom_right = {:split, :vertical, {:leaf, 3}, {:leaf, 4}, 3}
    right = {:split, :horizontal, {:leaf, 2}, bottom_right, 5}
    tree = {:split, :vertical, left, right, 10}
    screen = {2, 7, 100, 22}

    {WindowTree.focus_neighbor(tree, 1, :right, screen),
     WindowTree.focus_neighbor(tree, 2, :left, screen),
     WindowTree.focus_neighbor(tree, 2, :up, screen)}
  end

  defp many_to_one_moves do
    tree = left_tree()
    screen = {2, 7, 100, 22}

    {WindowTree.focus_neighbor(tree, 2, :right, screen),
     WindowTree.focus_neighbor(tree, 4, :left, screen),
     WindowTree.focus_neighbor(tree, 3, :right, screen)}
  end

  defp left_tree do
    near = {:split, :horizontal, {:leaf, 2}, {:leaf, 3}, 0}
    {:split, :vertical, {:leaf, 1}, {:split, :vertical, near, {:leaf, 4}, 4}, 4}
  end
end
