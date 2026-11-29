defmodule Minga.Language.Highlight.LineSpansStoreTest do
  @moduledoc """
  The per-line highlight store (#4475): which lines `replace/2`, `reset/2` and `splice/2` stamp, and what `changed_since/2` reports afterwards.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Language.Highlight.LineSpans
  alias Minga.Language.Highlight.Span
  alias Minga.Test.LineSpansEncoder

  # A line's binary only has to be a whole number of records for `records/2`; the store compares bytes.
  defp rec(capture_id), do: <<0::32, 1::32, 1::32, capture_id::16, 0::16, 0::16, 0::8>>

  # Table rows name a line by its capture id, or nil for a line with no records.
  defp line(nil), do: <<>>
  defp line(capture_id), do: rec(capture_id)

  defp lines(names), do: names |> Enum.map(&line/1) |> List.to_tuple()

  defp store(names), do: LineSpans.reset(LineSpans.new(0), lines(names))

  defp changed_after(%LineSpans{} = before, %LineSpans{} = later),
    do: LineSpans.changed_since(later, LineSpans.revision(before))

  describe "new/1" do
    test "an empty store has no lines, no records and nothing changed" do
      empty = LineSpans.new(0)

      assert LineSpans.line_count(empty) == 0
      assert LineSpans.changed_since(empty, 0) == []
      assert LineSpans.records(empty, 0) == []
      refute LineSpans.any_records?(empty)
    end

    test "a new store's lines are empty and stamped with revision 0" do
      fresh = LineSpans.new(3)

      assert LineSpans.line_count(fresh) == 3
      assert LineSpans.changed_since(fresh, 0) == []
      assert LineSpans.line_binary(fresh, 2) == <<>>
    end
  end

  describe "replace/2" do
    # {name, stored lines, new lines, lines reported}
    @replace_cases [
      {"an unchanged frame reports nothing", [1, nil, 2], [1, nil, 2], []},
      {"one changed line", [1, 2, 3], [1, 9, 3], [1]},
      {"a line that lost its records", [1, 2], [1, nil], [1]},
      {"grown: the added lines are reported", [1, 2], [1, 2, nil, 4], [2, 3]},
      {"grown and changed", [1, 2], [7, 2, 3], [0, 2]},
      {"shrunk: only changed common lines", [1, 2, 3, 4], [1, 5], [1]},
      {"an empty store reports every line", [], [nil, 1], [0, 1]},
      {"to no lines", [1], [], []}
    ]

    for {name, stored, lines, reported} <- @replace_cases do
      test name do
        before = store(unquote(stored))
        replaced = LineSpans.replace(before, lines(unquote(lines)))

        assert changed_after(before, replaced) == unquote(reported)
        assert LineSpans.line_count(replaced) == length(unquote(lines))
      end
    end

    test "takes the new binaries even where the bytes are unchanged" do
      before = store([1, 2])
      new_lines = {:binary.copy(rec(1)), rec(2)}
      replaced = LineSpans.replace(before, new_lines)

      assert :erts_debug.same(elem(LineSpans.lines(replaced), 0), elem(new_lines, 0))

      refute :erts_debug.same(
               elem(LineSpans.lines(replaced), 0),
               elem(LineSpans.lines(before), 0)
             )
    end

    test "a line changed by an earlier replace is still reported against an older revision" do
      first = store([1, 2, 3])
      second = LineSpans.replace(first, {rec(1), rec(9), rec(3)})
      third = LineSpans.replace(second, {rec(1), rec(9), rec(8)})

      assert changed_after(first, third) == [1, 2]
      assert changed_after(second, third) == [2]
    end
  end

  describe "reset/2" do
    test "stamps every line, unchanged or not" do
      before = store([1, 2])
      reset = LineSpans.reset(before, {rec(1), rec(2), <<>>})

      assert changed_after(before, reset) == [0, 1, 2]
    end
  end

  describe "splice/2" do
    # {name, stored lines, splices, lines afterwards, lines reported}
    @splice_cases [
      {"no splice changes nothing", [0, 1], [], [0, 1], []},
      {"a one-line edit keeps the line's records as a stand-in", [0, 1, 2], [{1, 1, 1}],
       [0, 1, 2], [1]},
      {"inserting lines: the first keeps the old records, the rest are empty", [0, 1, 2],
       [{1, 1, 3}], [0, 1, nil, nil, 2], [1, 2, 3]},
      {"deleting lines", [0, 1, 2, 3, 4], [{1, 3, 1}], [0, 1, 4], [1]},
      {"two edits, the second shifted by the first", [0, 1, 2, 3], [{0, 1, 2}, {2, 2, 1}],
       [0, nil, 1, 2], [0, 1, 3]},
      {"a splice that reaches past the stored lines", [0], [{0, 3, 2}], [0, nil], [0, 1]},
      {"an insert that replaces no line", [0, 1], [{1, 0, 1}], [0, nil, 1], [1]}
    ]

    for {name, stored, splices, after_lines, reported} <- @splice_cases do
      test name do
        before = store(unquote(stored))
        spliced = LineSpans.splice(before, unquote(Macro.escape(splices)))

        assert LineSpans.lines(spliced) == lines(unquote(after_lines))
        assert changed_after(before, spliced) == unquote(reported)
      end
    end

    test "a stand-in whose result has identical bytes is reported once" do
      before = store([0, 1, 2])
      spliced = LineSpans.splice(before, [{1, 1, 1}])
      result = LineSpans.replace(spliced, {rec(0), rec(1), rec(2)})

      assert changed_after(before, result) == [1]
      assert changed_after(spliced, result) == []
    end

    test "splice then replace with a changed line reports both edits since the older revision" do
      before = store([0, 1, 2, 3])
      spliced = LineSpans.splice(before, [{0, 1, 2}])
      result = LineSpans.replace(spliced, {rec(0), rec(5), rec(1), rec(2), rec(9)})

      assert changed_after(before, result) == [0, 1, 4]
      assert changed_after(spliced, result) == [1, 4]
    end

    test "tracks whether any line has records" do
      only = store([nil, 1, nil])
      assert LineSpans.any_records?(only)

      refute only |> LineSpans.splice([{0, 3, 1}]) |> LineSpans.any_records?()
      assert only |> LineSpans.splice([{1, 2, 1}]) |> LineSpans.any_records?()
      refute only |> LineSpans.splice([{1, 1, 0}]) |> LineSpans.any_records?()
    end
  end

  describe "splice/2 inside multi-line spans" do
    # Line 0 "a", lines 1 to 3 a block comment (capture 1), and on lines 1 and 2 a nested string (capture 2).
    @text "a\n/* \"b\n c\" \n d */\ne"
    @comment Span.new(2, 18, 1)
    @string Span.new(5, 11, 2)

    defp nested_store,
      do: LineSpans.reset(LineSpans.new(0), LineSpansEncoder.encode([@comment, @string], @text))

    defp comment_store,
      do: LineSpans.reset(LineSpans.new(0), LineSpansEncoder.encode([@comment], @text))

    # Each record as {start_col, end_col, width, capture_id, continued_above, continues_below}.
    defp shape(store) do
      for index <- 0..(LineSpans.line_count(store) - 1)//1 do
        for r <- LineSpans.records(store, index),
            do:
              {r.start_col, r.end_col, r.width, r.capture_id, r.continued_above,
               r.continues_below}
      end
    end

    @comment_through {0, :line_end, 16, 1, true, true}

    # {name, store, splices, the shape of the lines from the first spliced line on}
    @inside_cases [
      {"one line inserted inside a span continues it", :comment, [{1, 1, 2}],
       [[{0, :line_end, 16, 1, false, true}], [@comment_through], [@comment_through]]},
      {"three lines inserted inside a span all continue it", :comment, [{2, 1, 4}],
       [
         [@comment_through],
         [@comment_through],
         [@comment_through],
         [@comment_through],
         [{0, 5, 16, 1, true, false}]
       ]},
      {"a line inserted after a span's last line has no records", :comment, [{3, 1, 2}],
       [[{0, 5, 16, 1, true, false}], [], []]},
      {"a line inserted between nested spans continues both, outer first", :nested, [{1, 1, 2}],
       [
         [{0, :line_end, 16, 1, false, true}, {3, :line_end, 6, 2, false, true}],
         [@comment_through, {0, :line_end, 6, 2, true, true}],
         [@comment_through, {0, 3, 6, 2, true, false}]
       ]}
    ]

    for {name, which, splices, shape} <- @inside_cases do
      test name do
        before = if unquote(which) == :nested, do: nested_store(), else: comment_store()
        first = elem(hd(unquote(Macro.escape(splices))), 0)
        spliced = LineSpans.splice(before, unquote(Macro.escape(splices)))

        expected = unquote(Macro.escape(shape))
        assert spliced |> shape() |> Enum.slice(first, length(expected)) == expected

        assert_paired(spliced)
      end
    end

    test "Enter in the middle of a line that continues a span below continues it on the new line" do
      spliced = LineSpans.splice(comment_store(), [{2, 1, 2}])

      assert Enum.at(shape(spliced), 3) == [@comment_through]
      assert Enum.at(shape(spliced), 4) == [{0, 5, 16, 1, true, false}]
      assert_paired(spliced)
    end

    test "deleting lines inside a span and joining a span's last line keep the store usable" do
      for splices <- [[{1, 2, 1}], [{3, 2, 1}], [{2, 2, 1}]] do
        spliced = LineSpans.splice(nested_store(), splices)
        assert LineSpans.line_count(spliced) == 4
        assert Enum.all?(0..3, &is_list(LineSpans.records(spliced, &1)))
      end

      # Lines 1 and 2 inside the comment become one; the line after still continues from it.
      inside = LineSpans.splice(comment_store(), [{1, 2, 1}])
      assert Enum.at(shape(inside), 1) == [{0, :line_end, 16, 1, false, true}]
      assert Enum.at(shape(inside), 2) == [{0, 5, 16, 1, true, false}]
      assert_paired(inside)
    end

    # The continues_below records of each line, in order, are the continued_above records of the next.
    defp assert_paired(store) do
      for index <- 0..(LineSpans.line_count(store) - 2)//1 do
        below = for r <- LineSpans.records(store, index), r.continues_below, do: key(r)
        above = for r <- LineSpans.records(store, index + 1), r.continued_above, do: key(r)

        assert below == above,
               "lines #{index} and #{index + 1} do not pair: #{inspect({below, above})}"
      end
    end

    defp key(r), do: {r.capture_id, r.width, r.layer, r.pattern_index}
  end

  describe "records/2" do
    test "decodes a stored line and returns none past the last line" do
      lines = store([4])

      assert [%{capture_id: 4, start_col: 0, end_col: 1}] = LineSpans.records(lines, 0)
      assert LineSpans.records(lines, 1) == []
    end
  end

  property "replace reports exactly the lines whose bytes differ, plus the lines past the shorter count" do
    name = StreamData.member_of([nil, 1, 2, 3])

    check all(old <- StreamData.list_of(name), new <- StreamData.list_of(name)) do
      before = store(old)
      replaced = LineSpans.replace(before, lines(new))
      common = min(length(old), length(new))

      expected =
        for {bytes, index} <- Enum.with_index(new),
            index >= common or Enum.at(old, index) != bytes,
            do: index

      assert changed_after(before, replaced) == expected
      assert LineSpans.any_records?(replaced) == Enum.any?(new, &(&1 != nil))
    end
  end
end
