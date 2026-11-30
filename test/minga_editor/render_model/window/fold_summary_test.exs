defmodule MingaEditor.RenderModel.Window.FoldSummaryTest do
  use ExUnit.Case, async: true

  alias Minga.Core.Face
  alias Minga.RenderModel.Window.Span
  alias MingaEditor.RenderModel.Window.FoldSummary

  @colors %{capsule_fg: 0xC6D0F5, capsule_bg: 0x4A4F67, count_fg: 0x949CBB}

  describe "append/4" do
    test "a window fold's header keeps its line, then one cell, the capsule, one cell and the count" do
      line_span = Span.from_face(Face.new(fg: 0xCA9EE6), 0, 3)

      assert FoldSummary.append("def merge(a, b) do", [line_span], 6, @colors) ==
               {"def merge(a, b) do  ⋯  6 lines",
                [
                  line_span,
                  Span.from_face(Face.new(fg: 0xC6D0F5, bg: 0x4A4F67), 19, 22),
                  Span.from_face(Face.new(fg: 0x949CBB), 23, 30)
                ]}
    end

    test "a window fold on an empty line keeps the line's cell before the capsule" do
      assert {"  ⋯  6 lines", [%Span{start_col: 1, end_col: 4}, %Span{start_col: 5, end_col: 12}]} =
               FoldSummary.append("", [], 6, @colors)
    end

    test "a fold that hides one line names one line" do
      assert {"x  ⋯  1 line", [_capsule, %Span{start_col: 6, end_col: 12}]} =
               FoldSummary.append("x", [], 1, @colors)
    end

    test "spans count display columns, so wide text before the capsule moves it by its width" do
      {_text, [capsule, _count]} = FoldSummary.append("日本", [], 2, @colors)
      assert {capsule.start_col, capsule.end_col} == {5, 8}
    end
  end

  describe "decoration/2" do
    test "a decoration fold's row starts with the capsule" do
      assert FoldSummary.decoration(6, @colors) ==
               {" ⋯  6 lines",
                [
                  Span.from_face(Face.new(fg: 0xC6D0F5, bg: 0x4A4F67), 0, 3),
                  Span.from_face(Face.new(fg: 0x949CBB), 4, 11)
                ]}
    end
  end

  describe "capsule_column/1" do
    test "finds the capsule of a composed header" do
      {text, [capsule | _]} = FoldSummary.append("def merge(a, b) do", [], 6, @colors)
      assert FoldSummary.capsule_column(text) == capsule.start_col
    end

    test "an ellipsis in the line's own text is not the capsule" do
      {text, [capsule | _]} = FoldSummary.append("a ⋯ b ⋯", [], 12, @colors)
      assert FoldSummary.capsule_column(text) == capsule.start_col
    end

    test "text without a capsule has none" do
      assert FoldSummary.capsule_column("plain line") == nil
    end
  end
end
