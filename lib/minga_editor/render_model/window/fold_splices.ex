defmodule MingaEditor.RenderModel.Window.FoldSplices do
  @moduledoc """
  Turns a frame's edits and the lines whose rows changed in place into one list of source-line splices for a
  resident store.

  A resident store holds one group of rows for every source line, hidden or not (`RowLayout.store_wire_group/2`),
  so an edit's line splice already covers whole groups. A fold that opens, closes or changes size changes only the
  head of its first line, and a line whose virtual lines changed changes only its own group: both are an in-place
  splice of that line, as many lines in as out. Neither ever costs the lines a fold covers.

  Changed lines and the splices' `base_start` use the line numbers of the store before the frame's edits.
  """

  alias Minga.Buffer.EditDelta

  @type fold :: {first_line :: non_neg_integer(), last_line :: non_neg_integer()}
  @type splice :: EditDelta.line_splice()

  # A half-open run of old lines, `{first, past_last}`.
  @typep span :: {non_neg_integer(), non_neg_integer()}

  @doc """
  Returns `edit_splices` with the rows of every line in `changed_lines` rebuilt in place.

  The result is ascending and disjoint, with at least one untouched line between two splices: a changed line that
  touches an edit, or another changed line, shares its splice. `line_splices/2` splits such a splice back into what
  happened to each line.
  """
  @spec merge([splice()], [non_neg_integer()]) :: [splice()]
  def merge(edit_splices, changed_lines) do
    restyled = Enum.map(changed_lines, &{&1, &1 + 1})

    edited =
      Enum.map(edit_splices, fn {start, delete_count, _} -> {start, start + delete_count} end)

    (edited ++ restyled)
    |> union()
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

  `merge/2` joins an edit and the changed lines that touch it into one splice, which is right for rows. A consumer
  that follows source lines, such as the diagnostic index, needs more: in that run only the lines of
  `edit_splices` were replaced, and the others kept their text and only need to be placed again. Each merged splice
  becomes its edits, with an in-place splice (as many lines in as out) for every stretch between them.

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
