defmodule Minga.Editing.Fold.RangeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.EditDelta

  alias Minga.Editing.Fold.Range, as: FoldRange

  describe "new/3" do
    test "creates a valid range" do
      assert {:ok, range} = FoldRange.new(5, 10)
      assert range.start_line == 5
      assert range.end_line == 10
      assert range.kind == :block
      assert range.summary == nil
    end

    test "accepts options" do
      assert {:ok, range} = FoldRange.new(0, 5, summary: "··· 5 lines", kind: :heading)
      assert range.summary == "··· 5 lines"
      assert range.kind == :heading
    end

    test "rejects degenerate range where end equals start" do
      assert {:error, _} = FoldRange.new(5, 5)
    end

    test "rejects degenerate range where end is before start" do
      assert {:error, _} = FoldRange.new(10, 5)
    end
  end

  describe "new!/3" do
    test "returns range on valid input" do
      range = FoldRange.new!(2, 8)
      assert range.start_line == 2
      assert range.end_line == 8
    end

    test "raises on invalid input" do
      assert_raise ArgumentError, fn -> FoldRange.new!(5, 3) end
    end
  end

  describe "hidden_count/1" do
    test "returns lines hidden by the fold" do
      range = FoldRange.new!(0, 10)
      assert FoldRange.hidden_count(range) == 10
    end

    test "minimum fold hides one line" do
      range = FoldRange.new!(5, 6)
      assert FoldRange.hidden_count(range) == 1
    end
  end

  describe "contains?/2" do
    test "start line is contained" do
      range = FoldRange.new!(5, 10)
      assert FoldRange.contains?(range, 5)
    end

    test "end line is contained" do
      range = FoldRange.new!(5, 10)
      assert FoldRange.contains?(range, 10)
    end

    test "middle line is contained" do
      range = FoldRange.new!(5, 10)
      assert FoldRange.contains?(range, 7)
    end

    test "line before range is not contained" do
      range = FoldRange.new!(5, 10)
      refute FoldRange.contains?(range, 4)
    end

    test "line after range is not contained" do
      range = FoldRange.new!(5, 10)
      refute FoldRange.contains?(range, 11)
    end
  end

  describe "hides?/2" do
    test "start line is visible (not hidden)" do
      range = FoldRange.new!(5, 10)
      refute FoldRange.hides?(range, 5)
    end

    test "lines after start are hidden" do
      range = FoldRange.new!(5, 10)
      assert FoldRange.hides?(range, 6)
      assert FoldRange.hides?(range, 10)
    end

    test "line before range is not hidden" do
      range = FoldRange.new!(5, 10)
      refute FoldRange.hides?(range, 4)
    end
  end

  describe "overlaps?/2" do
    test "identical ranges overlap" do
      a = FoldRange.new!(5, 10)
      assert FoldRange.overlaps?(a, a)
    end

    test "nested ranges overlap" do
      outer = FoldRange.new!(5, 20)
      inner = FoldRange.new!(8, 15)
      assert FoldRange.overlaps?(outer, inner)
      assert FoldRange.overlaps?(inner, outer)
    end

    test "adjacent but non-overlapping ranges do not overlap" do
      a = FoldRange.new!(5, 10)
      b = FoldRange.new!(11, 15)
      refute FoldRange.overlaps?(a, b)
    end

    test "touching at boundary overlaps" do
      a = FoldRange.new!(5, 10)
      b = FoldRange.new!(10, 15)
      assert FoldRange.overlaps?(a, b)
    end

    test "completely separate ranges do not overlap" do
      a = FoldRange.new!(0, 5)
      b = FoldRange.new!(20, 30)
      refute FoldRange.overlaps?(a, b)
    end
  end

  describe "apply_edit/2" do
    # Drops the first `count` bytes of the first line, as a deletion that ends mid-line does.
    defp tail_of([line | rest], count),
      do: [binary_part(line, count, byte_size(line) - count) | rest]

    # Lines 10..20 are folded. Bytes are not read by the rule, so they stay 0.
    defp insert(at, new_end), do: EditDelta.insertion(0, at, "", new_end)
    defp delete(from, to), do: EditDelta.deletion(0, 0, from, to)

    test "an edit moves the range only as far as it moves the text the range names" do
      cases = [
        {"text typed below", insert({25, 0}, {26, 0}), {10, 20}},
        {"a line added just below", insert({20, 3}, {21, 0}), {10, 20}},
        {"a line added above", insert({0, 0}, {1, 0}), {11, 21}},
        {"three lines added above", insert({4, 2}, {7, 0}), {13, 23}},
        {"a line break at column 0 of the first line", insert({10, 0}, {11, 0}), {11, 21}},
        {"a line break at the end of the first line", insert({10, 8}, {11, 0}), {10, 21}},
        {"a line added inside", insert({15, 0}, {16, 0}), {10, 21}},
        {"a line break at column 0 of the last line", insert({20, 0}, {21, 0}), {10, 21}},
        {"text typed on the first line", insert({10, 4}, {10, 5}), {10, 20}},
        {"text typed on the last line", insert({20, 0}, {20, 1}), {10, 20}},
        {"the first line dedented", delete({10, 0}, {10, 2}), {10, 20}},
        {"the last line dedented", delete({20, 0}, {20, 2}), {10, 20}},
        {"the start of the first line replaced",
         EditDelta.replacement(0, 0, {10, 0}, {10, 3}, "", {10, 5}), {10, 20}},
        {"the first line joined mid-line to the line above", delete({9, 5}, {10, 3}), {9, 19}},
        {"the tail removed up to part of the last line", delete({15, 2}, {20, 3}), {10, 15}},
        {"a line removed above", delete({3, 0}, {4, 0}), {9, 19}},
        {"the line just above removed", delete({9, 0}, {10, 0}), {9, 19}},
        {"the first line joined to the line above", delete({9, 5}, {10, 0}), {9, 19}},
        {"a line removed inside", delete({12, 0}, {13, 0}), {10, 19}},
        {"a line removed below", delete({21, 0}, {22, 0}), {10, 20}}
      ]

      range = FoldRange.new!(10, 20, summary: "kept", kind: :heading)

      for {name, delta, {first, last}} <- cases do
        assert {:ok, moved} = FoldRange.apply_edit(range, delta), name
        assert {moved.start_line, moved.end_line} == {first, last}, name
        assert {moved.summary, moved.kind} == {"kept", :heading}, name
      end
    end

    test "an edit that removes the whole first or last line removes the range" do
      cases = [
        {"the first line removed", delete({10, 0}, {11, 0})},
        {"the last line removed", delete({20, 0}, {21, 0})},
        {"a removal that starts above and ends inside", delete({8, 2}, {12, 1})},
        {"a removal that starts inside and ends below", delete({18, 0}, {24, 0})},
        {"the whole range removed", delete({9, 0}, {22, 0})}
      ]

      for {name, delta} <- cases do
        assert FoldRange.apply_edit(FoldRange.new!(10, 20), delta) == :removed, name
      end
    end

    test "only an edit that adds or removes a line after the first changes the hidden lines" do
      cases = [
        {"a line added above", insert({0, 0}, {1, 0}), false},
        {"a line break at column 0 of the first line", insert({10, 0}, {11, 0}), false},
        {"text typed on the first line", insert({10, 4}, {10, 5}), false},
        {"a line added below", insert({21, 0}, {22, 0}), false},
        {"a removal from above into the range", delete({8, 2}, {12, 1}), false},
        {"text typed inside", insert({15, 2}, {15, 3}), false},
        {"a hidden line indented", insert({15, 0}, {15, 2}), false},
        {"a hidden line dedented", delete({15, 0}, {15, 2}), false},
        {"a line break at the end of the first line", insert({10, 8}, {11, 0}), true},
        {"the second line joined to the first", delete({10, 8}, {11, 0}), true},
        {"a line removed inside", delete({12, 0}, {13, 0}), true},
        {"the line below removed from the end of the last line", delete({20, 3}, {21, 4}), true}
      ]

      for {name, delta, expected} <- cases do
        assert FoldRange.adds_or_removes_hidden_lines?(FoldRange.new!(10, 20), delta) == expected,
               name
      end
    end

    test "a range left with one line is removed" do
      assert FoldRange.apply_edit(FoldRange.new!(10, 11), delete({10, 3}, {11, 0})) == :removed
    end

    property "whole lines added or removed outside the range leave it on the same text" do
      check all(
              first <- integer(1..30),
              length <- integer(1..10),
              at <- integer(0..50),
              count <- integer(1..5),
              add? <- boolean(),
              tail <- integer(0..3)
            ) do
        last = first + length
        lines = Enum.map(0..60, &"line #{&1}")

        delta =
          if add?, do: insert({at, 0}, {at + count, 0}), else: delete({at, 0}, {at + count, tail})

        edited =
          if add?,
            do: Enum.take(lines, at) ++ List.duplicate("new", count) ++ Enum.drop(lines, at),
            else: Enum.take(lines, at) ++ tail_of(Enum.drop(lines, at + count), tail)

        case FoldRange.apply_edit(FoldRange.new!(first, last), delta) do
          {:ok, moved} ->
            assert String.ends_with?("line #{first}", Enum.at(edited, moved.start_line))
            assert String.ends_with?("line #{last}", Enum.at(edited, moved.end_line))

          :removed ->
            refute add?
            assert first in at..(at + count - 1) or last in at..(at + count - 1)
        end
      end
    end
  end
end
