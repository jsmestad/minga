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

  describe "closer/2" do
    # {header line, last line, closer}
    @closers [
      {"  def merge(a, b) do", "  end", "end"},
      {"function f(a) {", "}", "}"},
      {"  @moduledoc \"\"\"", "  \"\"\"", "\"\"\""},
      {"y = [", "]", "]"},
      {"\tif x {", "\t} else {", "} else {"},
      {"  def a do", "  end  ", "end"},
      {"x do", "end # done here, at last", nil},
      {"x do", "end # twenty cell ok", "end # twenty cell ok"},
      {"def f(a):", "    return x", nil},
      {"  def a do", "end", nil},
      {"  def a do", "\t\tend", nil},
      {"\tdef a do", "  end", nil},
      {"def a do", "", nil},
      {"def a do", "   ", nil},
      {"a = [", "] ⋯", nil},
      {"日本 = {", "} 日本日本日本日本日", "} 日本日本日本日本日"},
      {"a = {", "} 日本日本日本日本日本", nil},
      # Closing delimiters and closing words start a closer; what follows them on the line comes along.
      {"f(", "end)", "end)"},
      {"foo({", "})", "})"},
      {"struct A {", "};", "};"},
      {"<div>", "</div>", "</div>"},
      {"x = '''", "'''", "'''"},
      {"```elixir", "```", nil},
      {"<a", ">", nil},
      {"# A", "> quote", nil},
      {"if x; then", "fi", "fi"},
      {"for x; do", "done", "done"},
      {"case x in", "esac", "esac"},
      {"do x", "od", "od"},
      {"if x", "endif", "endif"},
      {"for x", "endfor", "endfor"},
      {"while x", "endwhile", "endwhile"},
      {"function f()", "endfunction", "endfunction"},
      {"module m;", "endmodule", "endmodule"},
      {"case (x)", "endcase", "endcase"},
      {"class c;", "endclass", "endclass"},
      {"def f", "enddef", "enddef"},
      # Ordinary content is no closer: a markdown section, list or fence ranged onto the next line, plain text under a
      # manual fold, and words that only start like a closing word.
      {"# A", "# B", nil},
      {"- item", "- next", nil},
      {"```elixir", "After text", nil},
      {"line 10", "line 30", nil},
      {"def f(a):", "return x", nil},
      {"x do", "ending", nil},
      {"x do", "endless()", nil},
      {"x do", "_end", nil},
      {"x = 1", "end_time = now()", nil},
      {"x = 1", "done_count += 1", nil},
      {"x = 1", "end2", nil},
      {"x do", "End", nil}
    ]

    test "a last line closes the fold only when it is a short closing token at the header's indentation" do
      for {header, last, expected} <- @closers do
        assert FoldSummary.closer(header, last) == expected,
               "closer(#{inspect(header)}, #{inspect(last)})"
      end
    end
  end

  describe "closer_segments/3" do
    test "cuts the closer out of the last line's own segments" do
      keyword = Face.new(fg: 0xCA9EE6)
      comment = Face.new(fg: 0x737994)

      segments = [
        {"  ", Face.new()},
        {"end", keyword},
        {" ", Face.new()},
        {"# x", comment},
        {"  ", Face.new()}
      ]

      assert FoldSummary.closer_segments("  def a do", "  end # x  ", segments) ==
               [{"end", keyword}, {" ", Face.new()}, {"# x", comment}]
    end

    test "a last line with no segments, or segments that do not spell it, gives the closer in the default face" do
      assert FoldSummary.closer_segments("def a do", "end", nil) == [{"end", Face.new()}]

      assert FoldSummary.closer_segments("def a do", "end", [{"en", Face.new(fg: 1)}]) == [
               {"end", Face.new()}
             ]
    end

    test "a last line that does not close the fold has no segments" do
      assert FoldSummary.closer_segments("def f(a):", "    return x", nil) == nil
    end
  end

  describe "append/5 with a closer" do
    test "the header keeps its line, the capsule, the closer in its colours, then the lines the reader cannot see" do
      keyword = Span.from_face(Face.new(fg: 0xCA9EE6), 0, 3)

      assert FoldSummary.append("def merge(a, b) do", [], 7, @colors, {"end", [keyword]}) ==
               {"def merge(a, b) do  ⋯  end  6 lines",
                [
                  Span.from_face(Face.new(fg: 0xC6D0F5, bg: 0x4A4F67), 19, 22),
                  Span.from_face(Face.new(fg: 0xCA9EE6), 23, 26),
                  Span.from_face(Face.new(fg: 0x949CBB), 28, 35)
                ]}
    end

    test "a fold that hides only its closing line draws no count" do
      closer = Span.from_face(Face.new(), 0, 1)

      assert FoldSummary.append("a = [", [], 1, @colors, {"]", [closer]}) ==
               {"a = [  ⋯  ]",
                [
                  Span.from_face(Face.new(fg: 0xC6D0F5, bg: 0x4A4F67), 6, 9),
                  Span.from_face(Face.new(), 10, 11)
                ]}
    end

    test "a wide closer moves the count by its width" do
      closer = Span.from_face(Face.new(), 0, 4)
      {text, [_capsule, word, count]} = FoldSummary.append("x", [], 3, @colors, {"日本", [closer]})

      assert text == "x  ⋯  日本  2 lines"
      assert {word.start_col, word.end_col} == {6, 10}
      assert {count.start_col, count.end_col} == {12, 19}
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

    test "an ellipsis capsule in the line's own text is not the capsule when the header has a closer" do
      {text, [capsule | _]} =
        FoldSummary.append(
          "a = [\" ⋯ \"",
          [],
          4,
          @colors,
          {"]", [Span.from_face(Face.new(), 0, 1)]}
        )

      assert text == "a = [\" ⋯ \"  ⋯  ]  3 lines"
      assert FoldSummary.capsule_column(text) == capsule.start_col
    end

    test "text without a capsule has none" do
      assert FoldSummary.capsule_column("plain line") == nil
    end
  end
end
