defmodule Minga.RenderModel.Window.RowTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.Window.Row

  describe "stable_id/3" do
    test "uses an injective kind, source, and producer slot layout" do
      ids = [
        Row.stable_id(:normal, 12, 0),
        Row.stable_id(:wrap_continuation, 12, 1),
        Row.stable_id(:fold_start, 12, 0),
        Row.stable_id(:virtual_line, 12, 1),
        Row.stable_id(:block, 12, 1),
        Row.stable_id(:decoration_fold, 12, 0),
        Row.stable_id(:normal, 13, 0)
      ]

      assert Enum.uniq(ids) == ids
      assert Row.stable_id(:normal, 12, 7) == Row.stable_id(:normal, 12, 7)
    end

    test "rejects values that cannot fit instead of masking into collisions" do
      assert_raise FunctionClauseError, fn -> Row.stable_id(:normal, 0x1_0000_0000) end
      assert_raise FunctionClauseError, fn -> Row.stable_id(:normal, 1, 0x1000_0000) end
    end
  end

  describe "source_lines/1" do
    defp row(type, source_lines \\ nil) do
      %Row{
        row_id: 1,
        row_type: type,
        buf_line: 0,
        text: "",
        spans: [],
        source_lines: source_lines
      }
    end

    test "a line's first row stands for one line and a fold header for its own count" do
      assert Row.source_lines(row(:normal)) == 1
      assert Row.source_lines(row(:fold_start, 1)) == 1
      assert Row.source_lines(row(:fold_start, 201)) == 201
      assert Row.source_lines(row(:fold_start, Row.max_source_lines())) == Row.max_source_lines()
    end

    test "rows that belong to the line before them stand for none" do
      for type <- [:wrap_continuation, :virtual_line, :block] do
        assert Row.source_lines(row(type)) == 0
      end
    end

    test "a fold header without a count in range is rejected, not given a default" do
      for count <- [nil, 0, -1, Row.max_source_lines() + 1] do
        assert_raise FunctionClauseError, fn -> Row.source_lines(row(:fold_start, count)) end
      end
    end
  end

  describe "compute_fold_hash/3" do
    test "a fold header's hash changes when only its line count changes" do
      assert Row.compute_fold_hash("def run do", [], 4) !=
               Row.compute_fold_hash("def run do", [], 5)

      assert Row.compute_fold_hash("def run do", [], 4) ==
               Row.compute_fold_hash("def run do", [], 4)
    end

    test "rejects a count no row can carry" do
      assert_raise FunctionClauseError, fn -> Row.compute_fold_hash("", [], 0) end

      assert_raise FunctionClauseError, fn ->
        Row.compute_fold_hash("", [], Row.max_source_lines() + 1)
      end
    end
  end

  describe "stable_decoration_id/3" do
    test "accepts only producer-allocated integer slots" do
      assert Row.stable_decoration_id(:virtual_line, 12, 7) ==
               Row.stable_decoration_id(:virtual_line, 12, 7)

      assert Row.stable_decoration_id(:virtual_line, 12, 7) !=
               Row.stable_decoration_id(:virtual_line, 12, 8)

      assert Row.stable_decoration_id(:block, 12, 7) !=
               Row.stable_decoration_id(:virtual_line, 12, 7)
    end
  end
end
