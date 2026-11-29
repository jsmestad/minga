defmodule MingaEditor.RenderModel.Window.FoldSplicesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MingaEditor.RenderModel.Window.FoldSplices

  # The model of a resident store: one row per visible line, and one header row per closed fold. A line is
  # known by an identity that survives edits, as a row id does.
  defp rows(lines, folds) do
    starts = Map.new(folds)

    hidden =
      for {first, last} <- folds, line <- (first + 1)..last//1, into: MapSet.new(), do: line

    lines
    |> Enum.with_index()
    |> Enum.flat_map(fn {id, line} ->
      cond do
        MapSet.member?(hidden, line) -> []
        Map.has_key?(starts, line) -> [{:fold, id, starts[line] - line + 1}]
        true -> [{:line, id}]
      end
    end)
  end

  # The first rank of the group that holds a line: a hidden line resolves to its fold's header.
  defp rank(line, folds) do
    group_first =
      Enum.find_value(folds, line, fn {first, last} ->
        if line > first and line <= last, do: first
      end)

    hidden_before =
      Enum.sum_by(folds, fn {first, last} -> max(min(last, group_first - 1) - first, 0) end)

    group_first - hidden_before
  end

  defp apply_splices(old_rows, splices, old_folds, new_lines, new_folds) do
    {rows, _shift, _line_shift} =
      Enum.reduce(splices, {old_rows, 0, 0}, fn {start, delete_count, insert_count},
                                                {rows, shift, line_shift} ->
        first = rank(start, old_folds)
        past = rank(start + delete_count, old_folds)
        new_first = start + line_shift

        inserted =
          new_lines
          |> rows(new_folds)
          |> Enum.zip(row_lines(new_lines, new_folds))
          |> Enum.filter(fn {_row, line} ->
            line >= new_first and line < new_first + insert_count
          end)
          |> Enum.map(&elem(&1, 0))

        {List.flatten([Enum.take(rows, first + shift), inserted, Enum.drop(rows, past + shift)]),
         shift + length(inserted) - (past - first), line_shift + insert_count - delete_count}
      end)

    rows
  end

  # The line each row of `rows/2` starts at.
  defp row_lines(lines, folds) do
    hidden =
      for {first, last} <- folds, line <- (first + 1)..last//1, into: MapSet.new(), do: line

    for line <- 0..(length(lines) - 1)//1, not MapSet.member?(hidden, line), do: line
  end

  defp apply_edits(lines, splices, fresh) do
    {lines, _shift, _fresh} =
      Enum.reduce(splices, {lines, 0, fresh}, fn {start, delete_count, insert_count},
                                                 {lines, shift, fresh} ->
        inserted = Enum.to_list(fresh..(fresh + insert_count - 1)//1)

        {Enum.take(lines, start + shift) ++
           inserted ++ Enum.drop(lines, start + shift + delete_count),
         shift + insert_count - delete_count, fresh + insert_count}
      end)

    lines
  end

  defp folds_gen(line_count) do
    gen all(cuts <- list_of(integer(0..max(line_count - 1, 0)//1), max_length: 8)) do
      cuts
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.chunk_every(2)
      |> Enum.flat_map(fn
        [first, last] -> [{first, last}]
        _ -> []
      end)
    end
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

  property "the merged splices turn the old rows into the rows of a fresh build" do
    check all(
            line_count <- integer(1..40),
            old_folds <- folds_gen(line_count),
            edits <- edits_gen(line_count),
            new_lines = apply_edits(Enum.to_list(0..(line_count - 1)), edits, 1000),
            new_folds <- folds_gen(length(new_lines)),
            max_runs: 500
          ) do
      old_lines = Enum.to_list(0..(line_count - 1))
      splices = FoldSplices.merge(edits, old_folds, new_folds)

      assert apply_splices(rows(old_lines, old_folds), splices, old_folds, new_lines, new_folds) ==
               rows(new_lines, new_folds)

      # Ascending, with an untouched line between two splices.
      for [{start, delete_count, _}, {next_start, _, _}] <-
            Enum.chunk_every(splices, 2, 1, :discard) do
        assert start + delete_count < next_start
      end
    end
  end

  describe "line_splices/2" do
    test "an edit that reaches a fold is reported as the edit, and the fold's other lines as placed again" do
      # `dd` on line 9 joins it with line 10, the first line of a fold over lines 10 to 20.
      merged = FoldSplices.merge([{9, 2, 1}], [{10, 20}], [{9, 19}])
      assert merged == [{9, 12, 11}]

      assert FoldSplices.line_splices(merged, [{9, 2, 1}]) == [{9, 2, 1}, {11, 10, 10}]
    end

    test "a fold that only closes or opens removes no line" do
      merged = FoldSplices.merge([], [], [{10, 30}])
      assert FoldSplices.line_splices(merged, []) == [{10, 21, 21}]
    end

    test "an edit in the middle of a fold keeps the lines on both sides of it" do
      merged = FoldSplices.merge([{15, 1, 3}], [{10, 20}], [{10, 22}])
      assert merged == [{10, 11, 13}]

      assert FoldSplices.line_splices(merged, [{15, 1, 3}]) == [
               {10, 5, 5},
               {15, 1, 3},
               {16, 5, 5}
             ]
    end

    test "splices that touch no fold are returned as they are" do
      assert FoldSplices.line_splices([{3, 1, 2}, {40, 2, 2}], [{3, 1, 2}, {40, 2, 2}]) == [
               {3, 1, 2},
               {40, 2, 2}
             ]
    end

    property "the line splices add and remove the same lines as the merged ones, and name every edit" do
      check all(
              line_count <- integer(1..40),
              old_folds <- folds_gen(line_count),
              generated <- edits_gen(line_count),
              # A buffer edit always replaces at least the line it starts on.
              edits = Enum.filter(generated, fn {_start, removed, _added} -> removed > 0 end),
              new_lines = apply_edits(Enum.to_list(0..(line_count - 1)), edits, 1000),
              new_folds <- folds_gen(length(new_lines)),
              max_runs: 300
            ) do
        merged = FoldSplices.merge(edits, old_folds, new_folds)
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

  describe "merge/3" do
    test "no edit and no fold change is no splice" do
      assert FoldSplices.merge([], [{3, 9}], [{3, 9}]) == []
    end

    test "closing a fold replaces exactly the lines it covers" do
      assert FoldSplices.merge([], [], [{10, 30}]) == [{10, 21, 21}]
    end

    test "opening one of two folds leaves the other alone" do
      assert FoldSplices.merge([], [{2, 5}, {40, 60}], [{40, 60}]) == [{2, 4, 4}]
    end

    test "a fold that an edit above it only moved is left alone" do
      assert FoldSplices.merge([{0, 0, 3}], [{10, 20}], [{13, 23}]) == [{0, 0, 3}]
    end

    test "an edit inside a closed fold rebuilds the whole fold, with its new length" do
      # One line is added among the hidden lines, so the fold now covers one more line.
      assert FoldSplices.merge([{15, 0, 1}], [{10, 20}], [{10, 21}]) == [{10, 11, 12}]
    end

    test "an edit that reaches into a fold from above takes the whole fold" do
      assert FoldSplices.merge([{8, 4, 4}], [{10, 20}], [{10, 20}]) == [{8, 13, 13}]
    end

    test "a fold that grows over the next lines rebuilds the old and the new range together" do
      assert FoldSplices.merge([], [{10, 14}], [{10, 15}]) == [{10, 6, 6}]
    end
  end
end
