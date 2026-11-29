defmodule MingaEditor.RenderModel.Window.FoldSplices do
  @moduledoc """
  Turns a frame's edits and its fold changes into one list of source-line splices for a resident store.

  A resident store holds one group of rows per visible source line, and a closed fold is one group that stands for
  every line it covers. Two things change which groups exist: an edit, and a fold opening, closing or changing
  size. Both are expressed the same way, as "replace the rows of these old lines with the rows of these new
  lines", so a fold change costs the rows it touches and never the whole store.

  A splice must cover whole groups, or it would remove a fold's header while leaving the lines the header stood
  for without rows. So a splice that touches a fold, in the old store or in the new layout, grows to cover it.

  A line whose rows changed for another reason, such as a virtual line above or below it, is a third kind of change:
  an in-place splice of that line, which also grows to cover a fold it starts.

  Folds are `{first_line, last_line}`, top level and disjoint. Old folds, changed lines and the splices'
  `base_start` use the line numbers of the store before the frame's edits; new folds use the line numbers after
  them.
  """

  alias Minga.Buffer.EditDelta

  @type fold :: {first_line :: non_neg_integer(), last_line :: non_neg_integer()}
  @type splice :: EditDelta.line_splice()

  # A half-open run of old lines, `{first, past_last}`.
  @typep span :: {non_neg_integer(), non_neg_integer()}

  @doc """
  Returns the splices that take a store built with `old_folds` to the layout of `new_folds` after `edit_splices`,
  rebuilding the rows of every line in `changed_lines` in place.

  The result is ascending and disjoint, with at least one untouched line between two splices. A fold that the
  edits only moved, and that no edit touches, is left alone.
  """
  @spec merge([splice()], [fold()], [fold()], [non_neg_integer()]) :: [splice()]
  def merge(edit_splices, old_folds, new_folds, changed_lines \\ []) do
    new_in_base = Enum.map(new_folds, &to_base(&1, edit_splices))
    old_spans = Enum.map(old_folds, fn {first, last} -> {first, last + 1} end)
    kept = MapSet.intersection(MapSet.new(old_spans), kept_spans(new_folds, new_in_base))

    changed = Enum.reject(old_spans ++ new_in_base, &MapSet.member?(kept, &1))
    restyled = Enum.map(changed_lines, &{&1, &1 + 1})

    edited =
      Enum.map(edit_splices, fn {start, delete_count, _} -> {start, start + delete_count} end)

    (edited ++ changed ++ restyled)
    |> union()
    |> cover_whole_groups(Enum.uniq(old_spans ++ new_in_base))
    |> Enum.map(&to_splice(&1, edit_splices))
  end

  @doc """
  Returns the line before the edits that a line after them was, or nil for a line the edits inserted.

  `edit_splices` are ascending and disjoint, addressed in the store before the edits.
  """
  @spec base_line(non_neg_integer(), [splice()]) :: non_neg_integer() | nil
  def base_line(line, edit_splices), do: base_line(line, edit_splices, 0)

  defp base_line(line, [], shift), do: line - shift

  defp base_line(line, [{start, delete_count, insert_count} | rest], shift) do
    current_start = start + shift

    cond do
      line < current_start -> line - shift
      line < current_start + insert_count -> nil
      true -> base_line(line, rest, shift + insert_count - delete_count)
    end
  end

  @doc "Returns the line after the edits that a line before them became, or nil for a line the edits removed."
  @spec current_line(non_neg_integer(), [splice()]) :: non_neg_integer() | nil
  def current_line(line, edit_splices), do: current_line(line, edit_splices, 0)

  defp current_line(line, [], shift), do: line + shift

  defp current_line(line, [{start, delete_count, insert_count} | rest], shift) do
    cond do
      line < start -> line + shift
      line < start + delete_count -> nil
      true -> current_line(line, rest, shift + insert_count - delete_count)
    end
  end

  @doc """
  Splits merged splices back into what happened to each source line.

  `merge/3` grows an edit that touches a fold into one splice over the whole fold, which is right for rows: the
  fold's header must be rebuilt. A consumer that follows source lines, such as the diagnostic index, needs more:
  in that run only the lines of `edit_splices` were replaced, and the others kept their text and only need to be
  placed again. Each merged splice becomes its edits, with an in-place splice (as many lines in as out) for every
  stretch between them.

  A line the edits did not touch is therefore never reported as removed.
  """
  @spec line_splices([splice()], [splice()]) :: [splice()]
  def line_splices(merged, edit_splices) do
    Enum.flat_map(merged, fn {first, delete_count, _insert_count} ->
      past = first + delete_count

      inside =
        Enum.filter(edit_splices, fn {start, edit_delete, _} ->
          start >= first and start + edit_delete <= past
        end)

      {splices, cursor} =
        Enum.reduce(inside, {[], first}, fn {start, edit_delete, _} = edit, {acc, cursor} ->
          {[edit | in_place(cursor, start, acc)], start + edit_delete}
        end)

      cursor |> in_place(past, splices) |> Enum.reverse() |> join_shared_starts()
    end)
  end

  defp in_place(from, to, acc) when to > from, do: [{from, to - from, to - from} | acc]
  defp in_place(_from, _to, acc), do: acc

  # Two splices cannot start on the same line. An edit that removes no line is joined to the stretch after it.
  defp join_shared_starts([{start, 0, inserted}, {start, count, count} | rest]),
    do: join_shared_starts([{start, count, count + inserted} | rest])

  defp join_shared_starts([splice | rest]), do: [splice | join_shared_starts(rest)]
  defp join_shared_starts([]), do: []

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
