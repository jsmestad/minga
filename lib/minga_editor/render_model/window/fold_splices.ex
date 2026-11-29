defmodule MingaEditor.RenderModel.Window.FoldSplices do
  @moduledoc """
  Turns a frame's edits and its fold changes into one list of source-line splices for a resident store.

  A resident store holds one group of rows per visible source line, and a closed fold is one group that stands for
  every line it covers. Two things change which groups exist: an edit, and a fold opening, closing or changing
  size. Both are expressed the same way, as "replace the rows of these old lines with the rows of these new
  lines", so a fold change costs the rows it touches and never the whole store.

  A splice must cover whole groups, or it would remove a fold's header while leaving the lines the header stood
  for without rows. So a splice that touches a fold, in the old store or in the new layout, grows to cover it.

  Folds are `{first_line, last_line}`, top level and disjoint. Old folds and the splices' `base_start` use the line
  numbers of the store before the frame's edits; new folds use the line numbers after them.
  """

  alias Minga.Buffer.EditDelta

  @type fold :: {first_line :: non_neg_integer(), last_line :: non_neg_integer()}
  @type splice :: EditDelta.line_splice()

  # A half-open run of old lines, `{first, past_last}`.
  @typep span :: {non_neg_integer(), non_neg_integer()}

  @doc """
  Returns the splices that take a store built with `old_folds` to the layout of `new_folds` after `edit_splices`.

  The result is ascending and disjoint, with at least one untouched line between two splices. A fold that the
  edits only moved, and that no edit touches, is left alone.
  """
  @spec merge([splice()], [fold()], [fold()]) :: [splice()]
  def merge(edit_splices, old_folds, new_folds) do
    new_in_base = Enum.map(new_folds, &to_base(&1, edit_splices))
    old_spans = Enum.map(old_folds, fn {first, last} -> {first, last + 1} end)
    kept = MapSet.intersection(MapSet.new(old_spans), kept_spans(new_folds, new_in_base))

    changed = Enum.reject(old_spans ++ new_in_base, &MapSet.member?(kept, &1))

    edited =
      Enum.map(edit_splices, fn {start, delete_count, _} -> {start, start + delete_count} end)

    (edited ++ changed)
    |> union()
    |> cover_whole_groups(Enum.uniq(old_spans ++ new_in_base))
    |> Enum.map(&to_splice(&1, edit_splices))
  end

  # A new fold keeps its old group when it maps back onto an old fold of the same length. A fold whose inside
  # gained or lost lines maps back to a run of a different length, so its header is rebuilt with the new count.
  @spec kept_spans([fold()], [span()]) :: MapSet.t(span())
  defp kept_spans(new_folds, new_in_base) do
    new_folds
    |> Enum.zip(new_in_base)
    |> Enum.filter(fn {{first, last}, {base_first, base_past}} ->
      last - first + 1 == base_past - base_first
    end)
    |> MapSet.new(fn {_fold, span} -> span end)
  end

  # Maps a fold in new line numbers to the run of old lines it replaces. A fold that begins or ends inside an
  # edit's inserted lines takes that edit's whole old run, so the result never cuts an edit in two.
  @spec to_base(fold(), [splice()]) :: span()
  defp to_base({first, last}, edit_splices) do
    base_first = base_boundary(first, :low, edit_splices, 0)
    {base_first, max(base_boundary(last + 1, :high, edit_splices, 0), base_first)}
  end

  # A boundary is the gap before a line. `shift` is the net lines added by the edits before the one in hand.
  @spec base_boundary(non_neg_integer(), :low | :high, [splice()], integer()) :: non_neg_integer()
  defp base_boundary(boundary, _side, [], shift), do: boundary - shift

  defp base_boundary(boundary, side, [{start, delete_count, insert_count} | rest], shift) do
    new_start = start + shift
    new_past = new_start + insert_count

    cond do
      boundary <= new_start ->
        boundary - shift

      boundary >= new_past ->
        base_boundary(boundary, side, rest, shift + insert_count - delete_count)

      side == :low ->
        start

      true ->
        start + delete_count
    end
  end

  # Joins runs that overlap or touch, so two splices never share a boundary.
  @spec union([span()]) :: [span()]
  defp union(spans) do
    spans
    |> Enum.sort()
    |> Enum.reduce([], fn
      {first, past}, [{open_first, open_past} | rest] when first <= open_past ->
        [{open_first, max(open_past, past)} | rest]

      span, acc ->
        [span | acc]
    end)
    |> Enum.reverse()
  end

  # Grows every run to cover each fold it touches, until nothing grows. Growing can reach another run or another
  # fold, so this repeats; each pass either joins two runs or stops.
  @spec cover_whole_groups([span()], [span()]) :: [span()]
  defp cover_whole_groups(spans, groups) do
    grown =
      spans
      |> Enum.map(fn span -> Enum.reduce(groups, span, &cover/2) end)
      |> union()

    if grown == spans, do: spans, else: cover_whole_groups(grown, groups)
  end

  # An empty run (lines inserted between two old lines) touches a fold only when it lies strictly inside it.
  defp cover({group_first, group_past}, {first, first})
       when group_first < first and first < group_past,
       do: {group_first, group_past}

  defp cover({group_first, group_past}, {first, past})
       when first < past and first < group_past and group_first < past,
       do: {min(first, group_first), max(past, group_past)}

  defp cover(_group, span), do: span

  # A run never cuts an edit in two, so each edit lies wholly before it, wholly inside it, or wholly after it.
  @spec to_splice(span(), [splice()]) :: splice()
  defp to_splice({first, past}, edit_splices) do
    inside_net =
      edit_splices
      |> Enum.filter(fn {start, delete_count, _} ->
        start >= first and start + delete_count <= past
      end)
      |> Enum.reduce(0, fn {_start, delete_count, insert_count}, net ->
        net + insert_count - delete_count
      end)

    {first, past - first, past - first + inside_net}
  end
end
