defmodule MingaEditor.FoldMap do
  @moduledoc """
  Tracks which buffer ranges are currently folded (collapsed) in a window.

  Pure data structure, no GenServer. Owned by each `Window`, so different
  windows viewing the same buffer can have independent fold states (like
  Neovim's per-window folds).

  Internally stores a sorted list of compatible `FoldRange` structs. Ranges may be nested for recursive fold operations, but partial overlaps are rejected.
  Lookups are linear scans over the sorted list. When the list is empty,
  all translation functions are O(1) via guard clauses (zero overhead
  for buffers without folds). This is adequate for typical fold counts
  (tens, not thousands). The planned `DisplayMap` (#522) will replace
  this module with an interval-tree-backed unified coordinate mapping.

  ## Coordinate translation

  The fold map translates between two coordinate systems:

  - **Buffer lines**: the actual line numbers in the document (0-indexed).
  - **Visible lines**: the line numbers as displayed on screen, with folded
    regions collapsed to a single summary line.

  A visible folded range `{start_line, end_line}` contributes exactly one visible
  line (the start/summary line). The `end_line - start_line` hidden lines
  are skipped. Nested folds may be stored for recursive commands, but only the outer visible fold contributes to coordinate translation while its parent is closed.

  ## Design

  Mirrors `WrapMap` in philosophy: a rendering concern, not a buffer
  concern. Pure functions, stateless computation, per-window ownership.
  """

  alias Minga.Editing.Fold.Range, as: FoldRange

  @enforce_keys [:folds]
  defstruct folds: []

  @typedoc """
  The fold map: a sorted list of non-overlapping, currently-folded ranges.
  """
  @type t :: %__MODULE__{
          folds: [FoldRange.t()]
        }

  @doc "Creates an empty fold map."
  @spec new() :: t()
  def new, do: %__MODULE__{folds: []}

  @doc "Creates a fold map from a list of fold ranges. Preserves nested ranges and rejects partial overlaps."
  @spec from_ranges([FoldRange.t()]) :: t()
  def from_ranges(ranges) when is_list(ranges) do
    ranges
    |> sort_folds()
    |> Enum.reduce(new(), &fold(&2, &1))
  end

  @doc "Returns true if the fold map has no folds."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{folds: []}), do: true
  def empty?(%__MODULE__{}), do: false

  @doc "Returns the number of active folds."
  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{folds: folds}), do: length(folds)

  @doc "Returns the list of active fold ranges."
  @spec folds(t()) :: [FoldRange.t()]
  def folds(%__MODULE__{folds: folds}), do: folds

  @doc "Returns active folds that are visible at the current fold depth."
  @spec visible_folds(t()) :: [FoldRange.t()]
  def visible_folds(%__MODULE__{folds: folds}), do: top_level_folds(folds)

  # ── Fold/Unfold operations ───────────────────────────────────────────────

  @doc """
  Adds a fold range. Returns the updated fold map, or the original if the
  range partially overlaps with an existing fold.
  """
  @spec fold(t(), FoldRange.t()) :: t()
  def fold(%__MODULE__{folds: folds} = fm, %FoldRange{} = range) do
    if Enum.any?(folds, &conflicts?(&1, range)) do
      fm
    else
      new_folds = insert_sorted(folds, range)
      %__MODULE__{fm | folds: new_folds}
    end
  end

  @doc """
  Opens the visible fold containing the given line. Nested folds stay closed.
  """
  @spec unfold_at(t(), non_neg_integer()) :: t()
  def unfold_at(%__MODULE__{folds: folds} = fm, line) do
    %{fm | folds: open_visible_fold(folds, line)}
  end

  # Ranges are sorted by start, outermost first at the same start.
  @spec open_visible_fold([FoldRange.t()], non_neg_integer()) :: [FoldRange.t()]
  defp open_visible_fold([], _line), do: []

  defp open_visible_fold([%FoldRange{start_line: start} | _] = folds, line) when line < start,
    do: folds

  defp open_visible_fold([%FoldRange{end_line: last} | rest], line) when line <= last, do: rest

  defp open_visible_fold([fold | rest], line) do
    [fold | open_visible_fold(rest, line)]
  end

  @doc """
  Toggles the fold at the given buffer line. If the line is inside a fold,
  removes it. If the line is the start of a foldable range in the provided
  available ranges, adds the fold.
  """
  @spec toggle(t(), non_neg_integer(), [FoldRange.t()]) :: t()
  def toggle(%__MODULE__{} = fm, line, available_ranges) do
    case fold_at(fm, line) do
      {:ok, _range} ->
        unfold_at(fm, line)

      :none ->
        # Pick the innermost (smallest) range containing the cursor line.
        # Without this, the outermost range (e.g., defmodule) always wins.
        case innermost_range(available_ranges, line) do
          nil -> fm
          range -> fold(fm, range)
        end
    end
  end

  @doc """
  Finds the innermost (smallest) fold range containing the given line.

  When multiple ranges contain the same line (e.g., a `def` inside a
  `defmodule`), returns the one with the smallest span. This ensures
  `za` folds the nearest enclosing block, not the outermost one.
  """
  @spec innermost_range([FoldRange.t()], non_neg_integer()) :: FoldRange.t() | nil
  def innermost_range(ranges, line) do
    ranges
    |> Enum.filter(&FoldRange.contains?(&1, line))
    |> Enum.min_by(fn %FoldRange{start_line: s, end_line: e} -> e - s end, fn -> nil end)
  end

  @doc "Removes all folds."
  @spec unfold_all(t()) :: t()
  def unfold_all(%__MODULE__{} = _fm), do: new()

  @doc "Folds all provided ranges (non-overlapping only)."
  @spec fold_all(t(), [FoldRange.t()]) :: t()
  def fold_all(%__MODULE__{}, ranges), do: from_ranges(ranges)

  @doc "Folds the outermost range containing `line` and all ranges nested inside it."
  @spec fold_recursive(t(), non_neg_integer(), [FoldRange.t()]) :: t()
  def fold_recursive(%__MODULE__{} = fm, line, ranges) do
    case outermost_range(ranges, line) do
      nil -> fm
      range -> fold_many(fm, contained_ranges(ranges, range))
    end
  end

  @doc "Unfolds every active fold inside the outermost range containing `line`."
  @spec unfold_recursive(t(), non_neg_integer(), [FoldRange.t()]) :: t()
  def unfold_recursive(%__MODULE__{folds: []} = fm, _line, _ranges), do: fm

  def unfold_recursive(%__MODULE__{folds: folds} = fm, line, ranges) do
    case recursive_unfold_target(folds, ranges, line) do
      nil -> fm
      target -> %{fm | folds: Enum.reject(folds, &contained_in?(&1, target))}
    end
  end

  @typedoc """
  How closed folds follow an edit.

  - `:move`: every fold keeps covering the text it covered, growing or shrinking with it.
  - `:reveal`: as `:move`, but a fold opens when the edit adds or removes one of the lines it hides. Used for the window the writer is typing in, so the cursor is never left on a hidden line.
  """
  @type edit_mode :: :move | :reveal

  @doc """
  Carries every closed fold through one buffer edit, so each still covers the text it covered before.

  A fold whose first or last line the edit deleted is dropped; see `Minga.Editing.Fold.Range.apply_edit/2`.
  """
  @spec apply_edit(t(), Minga.Buffer.EditDelta.t(), edit_mode()) :: t()
  def apply_edit(%__MODULE__{folds: []} = fm, _delta, _mode), do: fm

  def apply_edit(%__MODULE__{folds: folds} = fm, delta, :move) do
    case FoldRange.apply_edits(folds, delta) do
      ^folds -> fm
      moved -> from_ranges(moved)
    end
  end

  def apply_edit(%__MODULE__{folds: folds} = fm, delta, :reveal) do
    # Reveal mode opens folds at the join, so surviving ranges stay sorted and compatible.
    case Enum.flat_map(folds, &keep_after_reveal(&1, delta)) do
      ^folds -> fm
      moved -> %{fm | folds: moved}
    end
  end

  @spec keep_after_reveal(FoldRange.t(), Minga.Buffer.EditDelta.t()) :: [FoldRange.t()]
  defp keep_after_reveal(range, delta) do
    if FoldRange.adds_or_removes_hidden_lines?(range, delta) do
      []
    else
      case FoldRange.apply_edit(range, delta) do
        {:ok, moved} -> [moved]
        :removed -> []
      end
    end
  end

  @doc "Finds the outermost (largest) fold range containing the given line."
  @spec outermost_range([FoldRange.t()], non_neg_integer()) :: FoldRange.t() | nil
  def outermost_range(ranges, line) do
    ranges
    |> Enum.filter(&FoldRange.contains?(&1, line))
    |> Enum.max_by(fn %FoldRange{start_line: s, end_line: e} -> e - s end, fn -> nil end)
  end

  # ── Query operations ─────────────────────────────────────────────────────

  @doc "Returns true if the given buffer line is hidden by a fold (inside but not the start line)."
  @spec folded?(t(), non_neg_integer()) :: boolean()
  def folded?(%__MODULE__{folds: []}, _line), do: false

  def folded?(%__MODULE__{folds: folds}, line) do
    folds
    |> top_level_folds()
    |> Enum.any?(&FoldRange.hides?(&1, line))
  end

  @doc "Returns the line whose row shows `line`: the line itself, or the first line of the closed fold that hides it."
  @spec shown_line(t(), non_neg_integer()) :: non_neg_integer()
  def shown_line(%__MODULE__{folds: []}, line), do: line

  def shown_line(%__MODULE__{folds: folds}, line) do
    case Enum.find(top_level_folds(folds), &FoldRange.hides?(&1, line)) do
      nil -> line
      %FoldRange{start_line: start} -> start
    end
  end

  @doc "Returns the fold range containing the given line, or :none."
  @spec fold_at(t(), non_neg_integer()) :: {:ok, FoldRange.t()} | :none
  def fold_at(%__MODULE__{folds: []}, _line), do: :none

  def fold_at(%__MODULE__{folds: folds}, line) do
    case Enum.find(top_level_folds(folds), &FoldRange.contains?(&1, line)) do
      nil -> :none
      range -> {:ok, range}
    end
  end

  @doc "Returns true if the given buffer line is the start (summary) line of a fold."
  @spec fold_start?(t(), non_neg_integer()) :: boolean()
  def fold_start?(%__MODULE__{folds: []}, _line), do: false

  def fold_start?(%__MODULE__{folds: folds}, line) do
    Enum.any?(folds, fn %FoldRange{start_line: s} -> s == line end)
  end

  # ── Coordinate translation ──────────────────────────────────────────────

  @doc """
  Translates a buffer line number to a visible line number.

  Each folded range hides `end_line - start_line` lines (the start line
  remains visible as the summary). Lines before the first fold are
  unchanged. Returns the buffer line number minus the total hidden lines
  from folds that end before or contain this line.

  For hidden lines (inside a fold), returns the visible line of the fold's
  start line.
  """
  @spec buffer_to_visible(t(), non_neg_integer()) :: non_neg_integer()
  def buffer_to_visible(%__MODULE__{folds: []}, line), do: line

  def buffer_to_visible(%__MODULE__{folds: folds}, line) do
    hidden =
      folds
      |> top_level_folds()
      |> Enum.reduce(0, fn fold, acc -> hidden_offset_for_line(fold, line, acc) end)

    line - hidden
  end

  @doc """
  Translates a visible line number to a buffer line number.

  Inverse of `buffer_to_visible/2`. Walks through folds, adding back
  the hidden lines to map from visible coordinates to buffer coordinates.
  """
  @spec visible_to_buffer(t(), non_neg_integer()) :: non_neg_integer()
  def visible_to_buffer(%__MODULE__{folds: []}, visible), do: visible

  def visible_to_buffer(%__MODULE__{folds: folds}, visible) do
    do_visible_to_buffer(top_level_folds(folds), visible, 0)
  end

  @spec hidden_offset_for_line(FoldRange.t(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp hidden_offset_for_line(%FoldRange{start_line: s, end_line: e}, line, acc) when e < line,
    do: acc + (e - s)

  defp hidden_offset_for_line(%FoldRange{start_line: s, end_line: e}, line, acc)
       when line > s and line <= e,
       do: acc + (line - s)

  defp hidden_offset_for_line(%FoldRange{}, _line, acc), do: acc

  @spec do_visible_to_buffer([FoldRange.t()], non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp do_visible_to_buffer([], visible, offset), do: visible + offset

  defp do_visible_to_buffer(
         [%FoldRange{start_line: s, end_line: e} | rest],
         visible,
         offset
       ) do
    # The fold's start line appears at visible position (s - offset)
    fold_visible = s - offset

    if visible <= fold_visible do
      # The visible line is before this fold
      visible + offset
    else
      # Skip past this fold's hidden lines
      hidden = e - s
      do_visible_to_buffer(rest, visible, offset + hidden)
    end
  end

  @doc """
  Returns the total number of visible lines given the buffer's total line count.
  """
  @spec visible_line_count(t(), non_neg_integer()) :: non_neg_integer()
  def visible_line_count(%__MODULE__{folds: []}, total), do: total

  def visible_line_count(%__MODULE__{folds: folds}, total) do
    hidden =
      folds
      |> top_level_folds()
      |> Enum.reduce(0, fn %FoldRange{start_line: s, end_line: e}, acc -> acc + (e - s) end)

    max(total - hidden, 0)
  end

  @doc """
  Returns the next visible buffer line after the given buffer line.

  Skips over folded regions. If the line is inside a fold, jumps to
  the line after the fold's end.
  """
  @spec next_visible(t(), non_neg_integer()) :: non_neg_integer()
  def next_visible(%__MODULE__{folds: []}, line), do: line + 1

  def next_visible(%__MODULE__{folds: folds}, line) do
    next = line + 1

    case Enum.find(top_level_folds(folds), fn %FoldRange{start_line: s, end_line: e} ->
           next > s and next <= e
         end) do
      nil -> next
      %FoldRange{end_line: e} -> e + 1
    end
  end

  @doc """
  Returns the previous visible buffer line before the given buffer line.

  Skips over folded regions. If the previous line is inside a fold,
  jumps to the fold's start line.
  """
  @spec prev_visible(t(), non_neg_integer()) :: non_neg_integer()
  def prev_visible(%__MODULE__{folds: []}, line), do: max(line - 1, 0)

  def prev_visible(%__MODULE__{folds: folds}, line) do
    prev = max(line - 1, 0)

    case Enum.find(top_level_folds(folds), fn %FoldRange{start_line: s, end_line: e} ->
           prev > s and prev <= e
         end) do
      nil -> prev
      %FoldRange{start_line: s} -> s
    end
  end

  @doc """
  Unfolds any fold that contains a line in the given list.

  Used by search to auto-unfold matches.
  """
  @spec unfold_containing(t(), [non_neg_integer()]) :: t()
  def unfold_containing(%__MODULE__{folds: []} = fm, _lines), do: fm

  def unfold_containing(%__MODULE__{folds: folds} = fm, lines) do
    new_folds =
      Enum.reject(folds, fn range ->
        Enum.any?(lines, &FoldRange.hides?(range, &1))
      end)

    %__MODULE__{fm | folds: new_folds}
  end

  # ── Private helpers ─────────────────────────────────────────────────────

  @spec fold_many(t(), [FoldRange.t()]) :: t()
  defp fold_many(fm, ranges) do
    Enum.reduce(ranges, fm, &fold(&2, &1))
  end

  @spec recursive_unfold_target([FoldRange.t()], [FoldRange.t()], non_neg_integer()) ::
          FoldRange.t() | nil
  defp recursive_unfold_target(folds, ranges, line) do
    case outermost_range(folds, line) do
      nil -> outermost_range(ranges, line)
      range -> range
    end
  end

  @spec contained_ranges([FoldRange.t()], FoldRange.t()) :: [FoldRange.t()]
  defp contained_ranges(ranges, target) do
    ranges
    |> Enum.filter(&contained_in?(&1, target))
    |> sort_folds()
  end

  @spec top_level_folds([FoldRange.t()]) :: [FoldRange.t()]
  defp top_level_folds(folds) do
    folds
    |> sort_folds()
    |> Enum.reduce([], fn fold, acc ->
      if Enum.any?(acc, &contained_in?(fold, &1)) do
        acc
      else
        Enum.concat(acc, [fold])
      end
    end)
  end

  @spec insert_sorted([FoldRange.t()], FoldRange.t()) :: [FoldRange.t()]
  defp insert_sorted(folds, range) do
    [range | folds]
    |> Enum.uniq_by(fn %FoldRange{start_line: s, end_line: e} -> {s, e} end)
    |> sort_folds()
  end

  @spec sort_folds([FoldRange.t()]) :: [FoldRange.t()]
  defp sort_folds(folds) do
    Enum.sort_by(folds, fn %FoldRange{start_line: s, end_line: e} -> {s, -(e - s)} end)
  end

  @spec conflicts?(FoldRange.t(), FoldRange.t()) :: boolean()
  defp conflicts?(existing, range) do
    FoldRange.overlaps?(existing, range) and not nested_or_same?(existing, range)
  end

  @spec nested_or_same?(FoldRange.t(), FoldRange.t()) :: boolean()
  defp nested_or_same?(a, b), do: contained_in?(a, b) or contained_in?(b, a)

  @spec contained_in?(FoldRange.t(), FoldRange.t()) :: boolean()
  defp contained_in?(%FoldRange{start_line: s1, end_line: e1}, %FoldRange{
         start_line: s2,
         end_line: e2
       }) do
    s1 >= s2 and e1 <= e2
  end
end
