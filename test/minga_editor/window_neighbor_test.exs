defmodule MingaEditor.WindowNeighborTest do
  use ExUnit.Case, async: true

  alias MingaEditor.WindowTree

  @sideways {2, 7, 100, 22}
  @upright {7, 2, 22, 100}
  @near_column {:split, :horizontal, {:leaf, 2}, {:leaf, 3}, 0}
  @near_row {:split, :vertical, {:leaf, 2}, {:leaf, 3}, 0}
  @left {:split, :vertical, {:leaf, 1}, {:split, :vertical, @near_column, {:leaf, 4}, 4}, 4}
  @right {:split, :vertical, {:leaf, 4}, {:split, :vertical, @near_column, {:leaf, 1}, 4}, 90}
  @up {:split, :horizontal, {:leaf, 1}, {:split, :horizontal, @near_row, {:leaf, 4}, 4}, 4}
  @down {:split, :horizontal, {:leaf, 4}, {:split, :horizontal, @near_row, {:leaf, 1}, 4}, 92}

  @diagonal {:split, :vertical, {:split, :horizontal, {:leaf, 1}, {:leaf, 5}, 5},
             {:split, :horizontal, {:leaf, 2}, {:split, :vertical, {:leaf, 3}, {:leaf, 4}, 3}, 5},
             10}

  test "a narrow intermediate split cannot be skipped in any direction" do
    for {tree, screen, direction} <- [
          {@left, @sideways, :left},
          {@right, @sideways, :right},
          {@up, @upright, :up},
          {@down, @upright, :down}
        ] do
      # 2 and 3 are the only panes on the full-size pane's requested edge.
      # A narrow pane 1 beyond them used to win the center-distance heuristic.
      assert {:ok, 3} = WindowTree.focus_neighbor(tree, 4, direction, screen)
      assert {:ok, 1} = WindowTree.focus_neighbor(tree, 3, direction, screen)
      assert :error = WindowTree.focus_neighbor(tree, 1, direction, screen)

      # The return is unambiguous from either of the two narrow panes, but
      # a return from the full-size pane need not pick the original one.
      for neighbor <- [2, 3] do
        assert {:ok, 4} = WindowTree.focus_neighbor(tree, neighbor, opposite(direction), screen)
      end
    end
  end

  test "a narrow diagonal pane cannot beat the wider pane on the shared edge" do
    assert {:ok, 2} = WindowTree.focus_neighbor(@diagonal, 1, :right, @sideways)
    assert {:ok, 1} = WindowTree.focus_neighbor(@diagonal, 2, :left, @sideways)
    assert :error = WindowTree.focus_neighbor(@diagonal, 2, :up, @sideways)
  end

  test "a squeezed nested split may have touching panes with no separator cell" do
    tree =
      {:split, :vertical, {:leaf, 1},
       {:split, :vertical, {:split, :vertical, {:leaf, 2}, {:leaf, 3}, 4}, {:leaf, 4}, 0}, 0}

    screen = {5, 2, 13, 22}

    assert WindowTree.layout(tree, screen) == [
             {1, {5, 2, 6, 22}},
             {2, {5, 9, 1, 22}},
             {3, {5, 11, 1, 22}},
             {4, {5, 12, 3, 22}}
           ]

    assert {:ok, 4} = WindowTree.focus_neighbor(tree, 3, :right, screen)
    assert {:ok, 3} = WindowTree.focus_neighbor(tree, 4, :left, screen)
    assert {:ok, 3} = WindowTree.focus_neighbor(tree, 2, :right, screen)
    assert {:ok, 2} = WindowTree.focus_neighbor(tree, 3, :left, screen)
  end

  test "a touching one-cell pane blocks any pane a cell farther away on the same ray" do
    inner = {:split, :vertical, {:leaf, 2}, {:leaf, 3}, 4}
    packed = {:split, :vertical, inner, {:leaf, 4}, 0}
    tree = {:split, :vertical, {:leaf, 1}, {:split, :vertical, packed, {:leaf, 5}, 0}, 0}
    screen = {0, 0, 10, 22}

    # Minimum widths can also change physical order relative to tree order.
    # Panes 2, 4, 3, 5 touch in that order, so no move can jump over 4 or 3.
    assert {:ok, 4} = WindowTree.focus_neighbor(tree, 2, :right, screen)
    assert {:ok, 3} = WindowTree.focus_neighbor(tree, 4, :right, screen)
    assert {:ok, 5} = WindowTree.focus_neighbor(tree, 3, :right, screen)
    assert {:ok, 3} = WindowTree.focus_neighbor(tree, 5, :left, screen)
    assert {:ok, 4} = WindowTree.focus_neighbor(tree, 3, :left, screen)
    assert {:ok, 2} = WindowTree.focus_neighbor(tree, 4, :left, screen)
  end

  test "a collapsed pane cannot become a focus target or its own neighbor" do
    horizontal = {:split, :horizontal, {:leaf, 1}, {:leaf, 2}, 0}
    vertical = {:split, :vertical, {:leaf, 1}, {:leaf, 2}, 0}

    for {tree, screen} <- [{horizontal, {0, 0, 10, 1}}, {vertical, {0, 0, 2, 10}}],
        id <- [1, 2],
        direction <- [:left, :right, :up, :down] do
      assert :error = WindowTree.focus_neighbor(tree, id, direction, screen)
    end
  end

  test "resizing a split changes which pane covers the midpoint" do
    {r, c, _, _} = @sideways
    assert {:ok, target} = WindowTree.separator_at(@left, @sideways, r + 10, c + 6)
    assert {:ok, resized, _} = WindowTree.resize_at(@left, @sideways, target, r + 15, c + 6)
    assert {:ok, 2} = WindowTree.focus_neighbor(resized, 4, :left, @sideways)
    assert {:ok, 4} = WindowTree.focus_neighbor(resized, 3, :right, @sideways)
  end

  test "when the midpoint falls on a divider, prefer the first equally near pane" do
    tree = {:split, :horizontal, {:leaf, 1}, {:split, :vertical, {:leaf, 8}, {:leaf, 2}, 10}, 0}
    assert {:ok, 8} = WindowTree.focus_neighbor(tree, 1, :down, {3, 5, 20, 20})
  end

  test "directional moves across a range of sizes and origins follow visible edge cells" do
    trees = [@left, @right, @up, @down, @diagonal, WindowTree.new(1)]

    for tree <- trees,
        screen <- [{0, 0, 100, 100}, {2, 7, 120, 130}, {11, 13, 101, 103}],
        {id, rect} <- WindowTree.layout(tree, screen),
        direction <- [:left, :right, :up, :down] do
      eligible = edge_neighbors(tree, screen, rect, direction)

      case WindowTree.focus_neighbor(tree, id, direction, screen) do
        :error ->
          assert eligible == []

        {:ok, neighbor} ->
          assert neighbor in eligible

          {^neighbor, neighbor_rect} = List.keyfind(WindowTree.layout(tree, screen), neighbor, 0)

          if edge_neighbors(tree, screen, neighbor_rect, opposite(direction)) == [id] do
            assert {:ok, ^id} =
                     WindowTree.focus_neighbor(tree, neighbor, opposite(direction), screen)
          end
      end
    end
  end

  defp edge_neighbors(tree, screen, rect, direction) do
    rect
    |> edge_cells(direction)
    |> Enum.flat_map(fn {row, col} ->
      case WindowTree.window_at(tree, screen, row, col) do
        {:ok, id, _} -> [id]
        :error -> []
      end
    end)
    |> Enum.uniq()
  end

  defp edge_cells({r, c, _w, h}, :left), do: for(row <- r..(r + h - 1), do: {row, c - 2})
  defp edge_cells({r, c, w, h}, :right), do: for(row <- r..(r + h - 1), do: {row, c + w + 1})
  defp edge_cells({r, c, w, _h}, :up), do: for(col <- c..(c + w - 1), do: {r - 1, col})
  defp edge_cells({r, c, w, h}, :down), do: for(col <- c..(c + w - 1), do: {r + h, col})

  defp opposite(:left), do: :right
  defp opposite(:right), do: :left
  defp opposite(:up), do: :down
  defp opposite(:down), do: :up
end
