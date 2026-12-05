defmodule MingaEditor.WindowTree do
  @moduledoc """
  A binary tree representing the spatial layout of editor windows.

  Each leaf is a window id. Each branch is a horizontal or vertical split
  containing two subtrees. The tree is used to compute screen regions for
  each window and to navigate between them directionally.

  ## Structure

      {:leaf, window_id}
      {:split, :vertical, left_tree, right_tree}
      {:split, :horizontal, top_tree, bottom_tree}

  Vertical splits produce side-by-side panes. Horizontal splits produce
  stacked panes.
  """

  alias MingaEditor.Window

  @typedoc "Split direction."
  @type direction :: :vertical | :horizontal

  @typedoc "A screen rectangle: {row, col, width, height}."
  @type rect :: {non_neg_integer(), non_neg_integer(), pos_integer(), pos_integer()}

  @type size :: non_neg_integer() | {:capped_half, pos_integer()}

  @typedoc """
  The tree structure.

  Split nodes carry a `size` for the first child: a fixed number of cells, `0` for an even
  split, or `{:capped_half, cells}` for an even split that stops growing at a given width.
  """
  @type t :: {:leaf, Window.id()} | {:split, direction(), t(), t(), size()}

  @typedoc "Navigation direction for focus movement."
  @type nav_direction :: :left | :right | :up | :down

  @typep split_path :: [:first | :second]
  @typep split_size_change :: :equal | {:pointer, integer(), integer()}
  @typedoc "A divider picked from a specific window tree."
  @opaque separator :: {t(), split_path()}

  # ── Construction ──────────────────────────────────────────────────────────

  @doc "Creates a tree with a single window."
  @spec new(Window.id()) :: t()
  def new(id) when is_integer(id) and id > 0 do
    {:leaf, id}
  end

  defguardp valid_split_size(size)
            when (is_integer(size) and size >= 0) or
                   (is_tuple(size) and tuple_size(size) == 2 and elem(size, 0) == :capped_half and
                      is_integer(elem(size, 1)) and elem(size, 1) > 0)

  @doc """
  Splits the leaf containing `window_id` in the given direction.

  The new window follows the existing window by default. With `:before`, it takes the left/top
  child of this split without reordering other panes. `size` controls the first child's allocation.

  Returns `{:ok, new_tree}` or `:error` if `window_id` is not found.
  """
  @spec split(t(), Window.id(), direction(), Window.id(), :before | :after, size()) ::
          {:ok, t()} | :error
  def split(tree, target_id, direction, new_id, order \\ :after, size \\ 0)
      when direction in [:vertical, :horizontal] and order in [:before, :after] and
             is_integer(target_id) and is_integer(new_id) and valid_split_size(size) do
    case do_split(tree, target_id, direction, new_id, order, size) do
      {:ok, _} = result -> result
      :not_found -> :error
    end
  end

  defp do_split({:leaf, id}, id, direction, new_id, :before, size) do
    {:ok, {:split, direction, {:leaf, new_id}, {:leaf, id}, size}}
  end

  defp do_split({:leaf, id}, id, direction, new_id, :after, size) do
    {:ok, {:split, direction, {:leaf, id}, {:leaf, new_id}, size}}
  end

  defp do_split({:leaf, _other}, _target, _dir, _new_id, _order, _size), do: :not_found

  defp do_split({:split, dir, left, right, size}, target, split_dir, new_id, order, new_size) do
    case do_split(left, target, split_dir, new_id, order, new_size) do
      {:ok, new_left} ->
        {:ok, {:split, dir, new_left, right, size}}

      :not_found ->
        case do_split(right, target, split_dir, new_id, order, new_size) do
          {:ok, new_right} -> {:ok, {:split, dir, left, new_right, size}}
          :not_found -> :not_found
        end
    end
  end

  # ── Removal ───────────────────────────────────────────────────────────────

  @doc """
  Removes the leaf containing `window_id` from the tree.

  The sibling subtree takes the removed node's place. Returns `:error` if
  the tree is a single leaf (cannot close the last window) or if the id
  is not found.
  """
  @spec close(t(), Window.id()) :: {:ok, t()} | :error
  def close(tree, target) do
    case close_with_survivor(tree, target) do
      {:ok, new_tree, _survivor} -> {:ok, new_tree}
      :error -> :error
    end
  end

  @doc """
  Closes a leaf and returns the first window in the sibling subtree promoted in its place.

  The survivor belongs to the split being collapsed, not necessarily the first
  window in the resulting layout.
  """
  @spec close_with_survivor(t(), Window.id()) :: {:ok, t(), Window.id()} | :error
  def close_with_survivor({:leaf, _id}, _target), do: :error

  def close_with_survivor({:split, _, _, _, _} = tree, target) do
    case do_close(tree, target) do
      {:ok, _, _} = result -> result
      :not_found -> :error
    end
  end

  defp do_close({:leaf, _}, _target), do: :not_found

  defp do_close({:split, _dir, {:leaf, id}, right, _ratio}, id),
    do: {:ok, right, first_leaf(right)}

  defp do_close({:split, _dir, left, {:leaf, id}, _ratio}, id),
    do: {:ok, left, first_leaf(left)}

  defp do_close({:split, dir, left, right, ratio}, target) do
    case do_close(left, target) do
      {:ok, new_left, survivor} ->
        {:ok, {:split, dir, new_left, right, ratio}, survivor}

      :not_found ->
        case do_close(right, target) do
          {:ok, new_right, survivor} -> {:ok, {:split, dir, left, new_right, ratio}, survivor}
          :not_found -> :not_found
        end
    end
  end

  @spec first_leaf(t()) :: Window.id()
  defp first_leaf({:leaf, id}), do: id
  defp first_leaf({:split, _, first, _, _}), do: first_leaf(first)

  # ── Querying ──────────────────────────────────────────────────────────────

  @doc "Returns all window ids in the tree, left-to-right / top-to-bottom order."
  @spec leaves(t()) :: [Window.id()]
  def leaves({:leaf, id}), do: [id]
  def leaves({:split, _dir, left, right, _ratio}), do: leaves(left) ++ leaves(right)

  @doc "Returns the number of leaves (windows) in the tree."
  @spec count(t()) :: pos_integer()
  def count({:leaf, _}), do: 1
  def count({:split, _dir, left, right, _ratio}), do: count(left) + count(right)

  @doc "Returns true if the given window id exists in the tree."
  @spec member?(t(), Window.id()) :: boolean()
  def member?({:leaf, id}, id), do: true
  def member?({:leaf, _}, _target), do: false

  def member?({:split, _dir, left, right, _ratio}, target),
    do: member?(left, target) or member?(right, target)

  # ── Layout ────────────────────────────────────────────────────────────────

  @doc """
  Computes the screen rectangle for each leaf window.

  Given the total available rect `{row, col, width, height}`, recursively
  splits the space according to the tree structure. Vertical splits divide
  width (with 1 column reserved for the separator). Horizontal splits
  divide height.

  Returns a list of `{window_id, {row, col, width, height}}`.
  """
  @spec layout(t(), rect()) :: [{Window.id(), rect()}]
  def layout(tree, rect)

  def layout({:leaf, id}, rect), do: [{id, rect}]

  def layout({:split, :vertical, left, right, size}, {row, col, width, height}) do
    # Reserve 1 column for the vertical separator
    usable = width - 1
    left_width = clamp_size(size, usable)
    right_width = max(usable - left_width, 1)
    separator_col = col + left_width

    left_layouts = layout(left, {row, col, left_width, height})
    right_layouts = layout(right, {row, separator_col + 1, right_width, height})

    left_layouts ++ right_layouts
  end

  def layout({:split, :horizontal, top, bottom, size}, {row, col, width, height}) do
    top_height = clamp_size(size, height)
    bottom_height = max(height - top_height, 1)

    top_layouts = layout(top, {row, col, width, top_height})
    bottom_layouts = layout(bottom, {row + top_height, col, width, bottom_height})

    top_layouts ++ bottom_layouts
  end

  @doc """
  Resolves a fixed, even, or capped-even allocation. Fixed sizes are clamped to
  the available space; capped-even keeps at least half for the second child.

  Used by layout and renderer to consistently compute child dimensions.
  """
  @spec clamp_size(size(), pos_integer()) :: non_neg_integer()
  def clamp_size(0, total), do: div(total, 2)
  def clamp_size({:capped_half, cap}, total), do: min(cap, div(total, 2))
  def clamp_size(size, total), do: max(min(size, total - 1), 1)

  # ── Navigation ────────────────────────────────────────────────────────────

  @doc """
  Finds the neighbor window id when moving from `from_id` in the given direction.

  Only windows sharing the requested edge (normally across a separator for
  left/right) are eligible. Prefer the pane nearest the source edge's
  midpoint, then the smaller gap, then layout order. This is a geometric
  policy, not Vim's cursor-position tie break.

  Returns `{:ok, neighbor_id}` or `:error` if there is no neighbor.
  """
  @spec focus_neighbor(t(), Window.id(), nav_direction(), rect()) :: {:ok, Window.id()} | :error
  def focus_neighbor(tree, from_id, direction, screen_rect) do
    layouts = layout(tree, screen_rect)

    case find_layout(layouts, from_id) do
      nil ->
        :error

      {_id, from_rect} ->
        best_neighbor(layouts, from_rect, direction, :error)
    end
  end

  defp find_layout([], _id), do: nil
  defp find_layout([{id, _rect} = entry | _rest], id), do: entry
  defp find_layout([_entry | rest], id), do: find_layout(rest, id)

  defp best_neighbor([], _from_rect, _direction, :error), do: :error
  defp best_neighbor([], _from_rect, _direction, {id, _score}), do: {:ok, id}

  defp best_neighbor([{id, rect} | rest], from_rect, direction, best) do
    best =
      case neighbor_score(from_rect, rect, direction) do
        nil -> best
        score -> prefer_neighbor(best, id, score)
      end

    best_neighbor(rest, from_rect, direction, best)
  end

  defp prefer_neighbor(:error, id, score), do: {id, score}
  defp prefer_neighbor({_previous, score}, id, better) when better < score, do: {id, better}
  defp prefer_neighbor(best, _id, _score), do: best

  defp neighbor_score({_fr, _fc, fw, fh}, {_r, _c, w, h}, _direction)
       when fw <= 0 or fh <= 0 or w <= 0 or h <= 0,
       do: nil

  # On a squeezed layout, minimum pane sizes may consume the separator column.
  # When the same ray crosses two such panes, the touching pane wins the tie.
  defp neighbor_score({fr, fc, _fw, fh}, {r, c, w, h}, :left)
       when c + w <= fc and c + w + 1 >= fc,
       do: edge_score(fr, fh, r, h, fc - c - w)

  defp neighbor_score({fr, fc, fw, fh}, {r, c, _w, h}, :right)
       when fc + fw <= c and fc + fw + 1 >= c,
       do: edge_score(fr, fh, r, h, c - fc - fw)

  defp neighbor_score({fr, fc, fw, _fh}, {r, c, w, h}, :up) when r + h == fr,
    do: edge_score(fc, fw, c, w, 0)

  defp neighbor_score({fr, fc, fw, fh}, {r, c, w, _h}, :down) when fr + fh == r,
    do: edge_score(fc, fw, c, w, 0)

  defp neighbor_score(_from_rect, _rect, _direction), do: nil

  defp edge_score(from, from_size, start, size, gap)
       when from < start + size and start < from + from_size do
    midpoint = from + div(from_size, 2)
    distance = max(max(start - midpoint, midpoint - (start + size - 1)), 0)
    {distance, gap}
  end

  defp edge_score(_from, _from_size, _start, _size, _gap), do: nil

  # ── Hit testing ────────────────────────────────────────────────────────────

  @doc """
  Finds which window contains the given screen coordinate.

  Returns `{:ok, window_id, {row, col, width, height}}` or `:error` if the
  coordinate is outside any window rect (e.g. on a separator).
  """
  @spec window_at(t(), rect(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Window.id(), rect()} | :error
  def window_at(tree, screen_rect, row, col) do
    layouts = layout(tree, screen_rect)

    case Enum.find(layouts, fn {_id, {r, c, w, h}} ->
           row >= r and row < r + h and col >= c and col < c + w
         end) do
      {id, rect} -> {:ok, id, rect}
      nil -> :error
    end
  end

  # ── Separator hit testing ──────────────────────────────────────────────────

  @doc """
  Picks the divider under the exact screen coordinate.

  The returned target identifies a split branch, not its current row or column.
  Pass it to `resize_at/5` to continue dragging that branch.
  """
  @spec separator_at(t(), rect(), non_neg_integer(), non_neg_integer()) ::
          {:ok, separator()} | :error
  def separator_at(tree, screen_rect, row, col) do
    case find_separator(tree, screen_rect, row, col) do
      nil -> :error
      path -> {:ok, {tree, path}}
    end
  end

  @spec find_separator(t(), rect(), non_neg_integer(), non_neg_integer()) :: split_path() | nil
  defp find_separator({:leaf, _}, _rect, _row, _col), do: nil

  defp find_separator(
         {:split, direction, first, second, size},
         {rect_row, rect_col, width, height} = rect,
         row,
         col
       ) do
    position = split_position(direction, rect, size)

    hit? =
      case direction do
        :vertical -> col == position and row >= rect_row and row < rect_row + height
        :horizontal -> row == position and col >= rect_col and col < rect_col + width
      end

    if hit? do
      []
    else
      prepend_side(
        find_separator(first, child_rect(direction, rect, position, :first), row, col),
        :first
      ) ||
        prepend_side(
          find_separator(second, child_rect(direction, rect, position, :second), row, col),
          :second
        )
    end
  end

  @spec prepend_side(split_path() | nil, :first | :second) :: split_path() | nil
  defp prepend_side(nil, _side), do: nil
  defp prepend_side(path, side), do: [side | path]

  # ── Resize ─────────────────────────────────────────────────────────────────

  @doc """
  Moves the selected divider toward the pointer, clamped to leave both panes non-empty.

  On success, carry the returned target into the next drag event. If the tree
  changed outside this drag, returns `:error` rather than looking up a new divider.
  """
  @spec resize_at(t() | nil, rect(), separator(), integer(), integer()) ::
          {:ok, t(), separator()} | :error
  def resize_at(tree, screen_rect, {expected_tree, path}, row, col) when tree === expected_tree do
    new_tree = update_split_size(tree, screen_rect, path, {:pointer, row, col})
    {:ok, new_tree, {new_tree, path}}
  end

  def resize_at(_tree, _screen_rect, _target, _row, _col), do: :error

  @doc """
  Resets the split that owns `separator_pos` to equal halves.

  The stored split size is set to `0`, which `clamp_size/2` resolves to an even split during layout. If multiple separators share the same row or column, this returns `:error` rather than guessing.
  """
  @spec reset_split_at(t(), rect(), direction(), non_neg_integer()) :: {:ok, t()} | :error
  def reset_split_at(tree, screen_rect, direction, separator_pos) do
    case do_reset_split(tree, screen_rect, direction, separator_pos) do
      [new_tree] -> {:ok, new_tree}
      _none_or_ambiguous -> :error
    end
  end

  @doc """
  Resets the split separator under the exact screen coordinate to equal halves.

  Use this for mouse interactions because multiple separators can share the same row or column in different panes.
  """
  @spec reset_split_at_coordinate(t(), rect(), non_neg_integer(), non_neg_integer()) ::
          {:ok, t()} | :error
  def reset_split_at_coordinate(tree, screen_rect, row, col) do
    case find_separator(tree, screen_rect, row, col) do
      nil -> :error
      path -> {:ok, update_split_size(tree, screen_rect, path, :equal)}
    end
  end

  @spec do_reset_split(t(), rect(), direction(), non_neg_integer()) :: [t()]
  defp do_reset_split({:leaf, _}, _rect, _dir, _sep), do: []

  defp do_reset_split(
         {:split, :vertical, left, right, size},
         {rect_row, rect_col, width, height},
         :vertical,
         separator_pos
       ) do
    usable = width - 1
    left_width = clamp_size(size, usable)
    sep_col = rect_col + left_width
    left_rect = {rect_row, rect_col, left_width, height}
    right_rect = {rect_row, sep_col + 1, max(usable - left_width, 1), height}
    node = {:split, :vertical, left, right, size}
    child_matches = reset_child_matches(node, left_rect, right_rect, :vertical, separator_pos)

    if sep_col == separator_pos do
      [{:split, :vertical, left, right, 0} | child_matches]
    else
      child_matches
    end
  end

  defp do_reset_split(
         {:split, :horizontal, top, bottom, size},
         {rect_row, rect_col, width, height},
         :horizontal,
         separator_pos
       ) do
    top_height = clamp_size(size, height)
    bottom_height = max(height - top_height, 1)
    modeline_row = rect_row + top_height - 1
    top_rect = {rect_row, rect_col, width, top_height}
    bottom_rect = {rect_row + top_height, rect_col, width, bottom_height}
    node = {:split, :horizontal, top, bottom, size}
    child_matches = reset_child_matches(node, top_rect, bottom_rect, :horizontal, separator_pos)

    if modeline_row == separator_pos do
      [{:split, :horizontal, top, bottom, 0} | child_matches]
    else
      child_matches
    end
  end

  defp do_reset_split(
         {:split, :vertical, left, right, size},
         {rect_row, rect_col, width, height},
         :horizontal,
         separator_pos
       ) do
    usable = width - 1
    left_width = clamp_size(size, usable)
    left_rect = {rect_row, rect_col, left_width, height}
    right_rect = {rect_row, rect_col + left_width + 1, max(usable - left_width, 1), height}
    node = {:split, :vertical, left, right, size}

    reset_child_matches(node, left_rect, right_rect, :horizontal, separator_pos)
  end

  defp do_reset_split(
         {:split, :horizontal, top, bottom, size},
         {rect_row, rect_col, width, height},
         :vertical,
         separator_pos
       ) do
    top_height = clamp_size(size, height)
    bottom_height = max(height - top_height, 1)
    top_rect = {rect_row, rect_col, width, top_height}
    bottom_rect = {rect_row + top_height, rect_col, width, bottom_height}
    node = {:split, :horizontal, top, bottom, size}

    reset_child_matches(node, top_rect, bottom_rect, :vertical, separator_pos)
  end

  @spec reset_child_matches(t(), rect(), rect(), direction(), non_neg_integer()) :: [t()]
  defp reset_child_matches(
         {:split, dir, left, right, size},
         left_rect,
         right_rect,
         search_dir,
         sep_pos
       ) do
    left_matches =
      Enum.map(do_reset_split(left, left_rect, search_dir, sep_pos), fn new_left ->
        {:split, dir, new_left, right, size}
      end)

    right_matches =
      Enum.map(do_reset_split(right, right_rect, search_dir, sep_pos), fn new_right ->
        {:split, dir, left, new_right, size}
      end)

    left_matches ++ right_matches
  end

  @spec update_split_size(t(), rect(), split_path(), split_size_change()) :: t()
  defp update_split_size({:split, direction, first, second, _size}, rect, [], change) do
    {:split, direction, first, second, split_size(direction, rect, change)}
  end

  defp update_split_size(
         {:split, direction, first, second, size},
         rect,
         [:first | path],
         change
       ) do
    first_rect = child_rect(direction, rect, split_position(direction, rect, size), :first)
    {:split, direction, update_split_size(first, first_rect, path, change), second, size}
  end

  defp update_split_size(
         {:split, direction, first, second, size},
         rect,
         [:second | path],
         change
       ) do
    second_rect = child_rect(direction, rect, split_position(direction, rect, size), :second)
    {:split, direction, first, update_split_size(second, second_rect, path, change), size}
  end

  @spec split_size(direction(), rect(), split_size_change()) :: non_neg_integer()
  defp split_size(_direction, _rect, :equal), do: 0

  defp split_size(:vertical, {_row, col, width, _height}, {:pointer, _pointer_row, pointer_col}) do
    max(min(pointer_col - col, width - 2), 1)
  end

  defp split_size(:horizontal, {row, _col, _width, height}, {:pointer, pointer_row, _pointer_col}) do
    # The top pane's modeline is the last row of the first child.
    max(min(pointer_row - row + 1, height - 1), 1)
  end

  @spec split_position(direction(), rect(), size()) :: integer()
  defp split_position(:vertical, {_row, col, width, _height}, size),
    do: col + clamp_size(size, width - 1)

  defp split_position(:horizontal, {row, _col, _width, height}, size),
    do: row + clamp_size(size, height) - 1

  @spec child_rect(direction(), rect(), integer(), :first | :second) :: rect()
  defp child_rect(:vertical, {row, col, _width, height}, position, :first),
    do: {row, col, position - col, height}

  defp child_rect(:vertical, {row, col, width, height}, position, :second),
    do: {row, position + 1, max(col + width - position - 1, 1), height}

  defp child_rect(:horizontal, {row, col, width, _height}, position, :first),
    do: {row, col, width, position - row + 1}

  defp child_rect(:horizontal, {row, col, width, height}, position, :second),
    do: {position + 1, col, width, max(row + height - position - 1, 1)}
end
