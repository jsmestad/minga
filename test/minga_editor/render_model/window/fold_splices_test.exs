defmodule MingaEditor.RenderModel.Window.FoldSplicesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MingaEditor.RenderModel.Window.FoldSplices

  # The model of a resident store: one group of rows per source line, hidden or not, known by an identity that
  # survives edits, as a row id does, and by what it shows, which changes when the line's head or virtual lines do.

  # Applies line splices to the old groups, reading the groups each splice inserts from the new document at their
  # current lines.
  defp apply_splices(old_groups, splices, new_groups) do
    {groups, _shift} =
      Enum.reduce(splices, {old_groups, 0}, fn {start, delete_count, insert_count},
                                               {groups, shift} ->
        inserted = Enum.slice(new_groups, start + shift, insert_count)

        {Enum.take(groups, start + shift) ++
           inserted ++ Enum.drop(groups, start + shift + delete_count),
         shift + insert_count - delete_count}
      end)

    groups
  end

  # The document after the edits: every inserted line gets a new identity. `changed` are lines before the edits whose
  # groups now show something else.
  defp apply_edits(line_count, splices, changed) do
    old =
      for line <- 0..(line_count - 1)//1,
          do: {line, if(line in changed, do: :changed, else: :same)}

    {groups, _shift, _fresh} =
      Enum.reduce(splices, {old, 0, 1000}, fn {start, delete_count, insert_count},
                                              {groups, shift, fresh} ->
        inserted = for id <- fresh..(fresh + insert_count - 1)//1, do: {id, :same}

        {Enum.take(groups, start + shift) ++
           inserted ++ Enum.drop(groups, start + shift + delete_count),
         shift + insert_count - delete_count, fresh + insert_count}
      end)

    groups
  end

  defp edits_gen(line_count) do
    gen all(
          points <- list_of(integer(0..line_count), max_length: 6),
          inserts <- list_of(integer(0..3), length: 6)
        ) do
      points
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.chunk_every(2)
      |> Enum.zip(inserts)
      |> Enum.map(fn
        {[start, past], insert_count} -> {start, past - start, insert_count}
        {[start], insert_count} -> {start, 0, insert_count}
      end)
      |> Enum.reject(fn {_start, delete_count, insert_count} ->
        delete_count == 0 and insert_count == 0
      end)
      |> separated()
    end
  end

  # Edit splices from the buffer never touch each other.
  defp separated(splices) do
    splices
    |> Enum.reduce([], fn
      {start, _, _} = splice, [{prev_start, prev_delete, _} | _] = acc
      when start > prev_start + prev_delete ->
        [splice | acc]

      splice, [] ->
        [splice]

      _splice, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  # Lines an edit does not remove, as `RowLayout.store_changed_lines/3` reports them.
  defp changed_gen(line_count, edits) do
    gen all(lines <- list_of(integer(0..(line_count - 1)), max_length: 6)) do
      lines
      |> Enum.reject(fn line ->
        Enum.any?(edits, fn {start, delete_count, _} ->
          line >= start and line < start + delete_count
        end)
      end)
      |> Enum.uniq()
      |> Enum.sort()
    end
  end

  property "the merged splices turn the old groups into the groups of a fresh build" do
    check all(
            line_count <- integer(1..40),
            edits <- edits_gen(line_count),
            changed <- changed_gen(line_count, edits),
            max_runs: 500
          ) do
      old = apply_edits(line_count, [], [])
      new = apply_edits(line_count, edits, changed)
      splices = FoldSplices.merge(edits, changed)

      assert apply_splices(old, splices, new) == new

      # Ascending, with an untouched line between two splices.
      for [{start, delete_count, _}, {next_start, _, _}] <-
            Enum.chunk_every(splices, 2, 1, :discard) do
        assert start + delete_count < next_start
      end
    end
  end

  describe "merge/2" do
    test "no edit and no changed line is no splice" do
      assert FoldSplices.merge([], []) == []
    end

    test "a fold that closes or opens is an in-place splice of its first line" do
      assert FoldSplices.merge([], [10]) == [{10, 1, 1}]
    end

    test "an edit inside a closed fold is the edit, and the fold's resized header an in-place splice" do
      assert FoldSplices.merge([{15, 1, 2}], [10]) == [{10, 1, 1}, {15, 1, 2}]
    end

    test "a changed line that touches an edit shares its splice" do
      assert FoldSplices.merge([{9, 2, 1}], [11]) == [{9, 3, 2}]

      assert FoldSplices.merge([{9, 2, 1}, {30, 1, 1}], [8, 20]) == [
               {8, 3, 2},
               {20, 1, 1},
               {30, 1, 1}
             ]
    end
  end

  describe "line_splices/2" do
    test "a changed line joined to an edit is reported as placed again" do
      merged = FoldSplices.merge([{9, 2, 1}], [11])
      assert FoldSplices.line_splices(merged, [{9, 2, 1}]) == [{9, 2, 1}, {11, 1, 1}]
    end

    test "a fold that only closes or opens removes no line" do
      merged = FoldSplices.merge([], [10])
      assert FoldSplices.line_splices(merged, []) == [{10, 1, 1}]
    end

    test "splices that join nothing are returned as they are" do
      assert FoldSplices.line_splices([{3, 1, 2}, {40, 2, 2}], [{3, 1, 2}, {40, 2, 2}]) == [
               {3, 1, 2},
               {40, 2, 2}
             ]
    end

    property "the line splices add and remove the same lines as the merged ones, and name every edit" do
      check all(
              line_count <- integer(1..40),
              generated <- edits_gen(line_count),
              # A buffer edit always replaces at least the line it starts on.
              edits = Enum.filter(generated, fn {_start, removed, _added} -> removed > 0 end),
              changed <- changed_gen(line_count, edits),
              max_runs: 300
            ) do
        merged = FoldSplices.merge(edits, changed)
        lines = FoldSplices.line_splices(merged, edits)

        net = fn splices ->
          Enum.sum_by(splices, fn {_start, removed, added} -> added - removed end)
        end

        assert net.(lines) == net.(merged)
        assert Enum.sum_by(lines, &elem(&1, 1)) == Enum.sum_by(merged, &elem(&1, 1))

        # Every other splice puts as many lines back as it takes, so it removes none.
        for {_start, removed, added} = splice <- lines, splice not in edits do
          assert removed == added
        end

        assert Enum.all?(edits, &(&1 in lines))
      end
    end
  end
end
