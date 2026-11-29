defmodule MingaEditor.UI.HighlightScopeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.EditDelta
  alias Minga.Language.Highlight.Span
  alias Minga.Test.AbsoluteHighlightOracle, as: Oracle
  alias Minga.Test.HighlightFixture
  alias MingaEditor.UI.Highlight

  @names ["string", "comment", "keyword", "_delimiter", "comment.documentation", "string.escape"]

  # The scope at `byte` of `text` with `spans`, asked by line and column, reading the text's lines or none.
  defp scope(text, spans, byte, read_text? \\ true, names \\ @names),
    do: text |> highlight(spans, names) |> scope_in(text, byte, read_text?)

  defp highlight(text, spans, names \\ @names),
    do: Highlight.new() |> Highlight.put_names(names) |> HighlightFixture.with_spans(spans, text)

  defp scope_in(hl, text, byte, read_text?),
    do: Highlight.scope_at(hl, position(text, byte), if(read_text?, do: line_text(text)))

  defp line_text(text) do
    lines = text |> String.split("\n") |> List.to_tuple()
    fn line -> if line < tuple_size(lines), do: elem(lines, line) end
  end

  defp position(text, byte) do
    [last | earlier] = text |> binary_part(0, byte) |> String.split("\n") |> Enum.reverse()
    {length(earlier), byte_size(last)}
  end

  describe "scope_at/3" do
    test "no line store, or no record at the position, is code" do
      assert Highlight.scope_at(Highlight.new(), {0, 0}, nil) == :code
      assert scope("x = 1", [Span.new(0, 1, 2)], 3) == :code
    end

    test "classifies string and comment captures" do
      prefix = String.duplicate("x", 20)
      spans = [Span.new(0, 3, 2), Span.new(4, 12, 0), Span.new(20, 30, 1)]

      assert scope(prefix <> "# comment " <> "tail", spans, 5) == :string
      assert scope(prefix <> "# comment ", spans, 25, false) == :comment

      for delimiter <- ["# ", "// ", "-- ", "% ", "\" ", "<%!-- "] do
        text = prefix <> String.pad_trailing(delimiter <> "comment", 10) <> "tail"
        assert scope(text, spans, 25) == :comment, delimiter
      end

      assert scope(prefix <> "_unused = value", spans, 25) == :code
      assert scope(prefix <> "# comment " <> "tail", spans, 1) == :code
      assert scope(prefix <> "# comment " <> "tail", spans, 31) == :code
    end

    test "a block comment that started lines above is classified by the text at its start" do
      text = "let x = 1\n/* a\n   b\n   c */ y"
      comment = Span.new(10, byte_size(text) - 2, 1)

      assert scope(text, [comment], byte_size("let x = 1\n/* a\n   b\n  ")) == :comment
      assert scope(text, [comment], byte_size("let x = 1\n/* a\n ")) == :comment
    end

    test "leading whitespace before the delimiter can run over lines" do
      text = "x\n  \n\n  # note\ny"
      comment = Span.new(2, byte_size("x\n  \n\n  # note"), 1)

      assert scope(text, [comment], byte_size("x\n  \n\n  # n")) == :comment
      assert scope(text, [comment], 3) == :comment
    end

    test "a comment capture whose text does not start with a delimiter is code" do
      text = "s = 1\nvalue\nmore"
      assert scope(text, [Span.new(4, 14, 1)], 12) == :code
    end

    test "two equal multi-line spans from different lines each find their own start" do
      # Both comment spans are 10 bytes wide and cover line 2. Only the first one's text starts with a delimiter.
      text = "# a\nb c\nd e\nf"
      first = Span.new(0, 10, 1)
      second = Span.new(3, 13, 1)

      assert scope(text, [first], 9) == :comment
      assert scope(text, [second], 9) == :code
      assert scope(text, [first, second], 9) == :comment
    end

    test "a store one edit behind the text, whose continuation chain is broken, falls back to the capture" do
      text = "/* a\nb */"

      hl =
        Highlight.new()
        |> Highlight.put_names(@names)
        |> HighlightFixture.with_spans([Span.new(0, byte_size(text), 1)], text, 1)

      # A newline typed at the start inserts an empty line with no records between the comment's two lines.
      newline = EditDelta.insertion(0, {0, 0}, "\n", {1, 0})
      edited = Highlight.apply_buffer_change(hl, newline, 2)

      assert Highlight.scope_at(edited, {2, 1}, line_text("\n" <> text)) == :comment
    end

    test "does not treat string styling captures as string scope" do
      assert scope(":atom", [Span.new(0, 5, 0)], 2, true, ["string.special.symbol"]) == :code
    end

    test "uses the innermost capture when spans overlap" do
      spans = [Span.new(0, 20, 0), Span.new(5, 10, 4)]
      text = String.duplicate("a", 25)

      assert scope(text, spans, 6) == :comment
      assert scope(text, spans, 12) == :string
    end

    test "ignores internal captures" do
      spans = [Span.new(0, 20, 0), Span.new(5, 10, 3)]
      assert scope(String.duplicate("a", 25), spans, 6) == :string
    end

    test "a position at the end of a line is inside a span that runs over the newline" do
      text = "/* a\nb */"
      assert scope(text, [Span.new(0, byte_size(text), 1)], 4) == :comment
      assert scope(text, [Span.new(0, 4, 1)], 4) == :code
    end
  end

  # ── Property ─────────────────────────────────────────────────────────

  defp text_gen do
    line =
      list_of(member_of(["a", "#", " ", "/", "*", "-", "\r", "\"", "<", "!"]), max_length: 12)

    gen(all(lines <- list_of(map(line, &Enum.join/1), min_length: 1, max_length: 10)),
      do: Enum.join(lines, "\n")
    )
  end

  defp span_gen(size) do
    gen(
      all(
        start <- integer(0..size),
        len <- one_of([integer(0..4), integer(0..(size + 1))]),
        id <- integer(0..(length(@names) - 1)),
        pattern <- integer(0..2),
        layer <- integer(0..1)
      ),
      do: Span.new(start, min(start + len, size), id, pattern, layer)
    )
  end

  defp case_gen do
    gen all(
          text <- text_gen(),
          spans <- list_of(span_gen(byte_size(text)), max_length: 25)
        ) do
      {text, Enum.sort_by(spans, & &1.start_byte)}
    end
  end

  # Equal spans from different lines, with the same capture, overlap often here, so the walk up is tested by
  # its ordinal pairing, not only by keys.
  property "the scope at every position equals the scope over the absolute spans" do
    names = List.to_tuple(@names)

    check all({text, spans} <- case_gen(), max_runs: 1000) do
      hl = highlight(text, spans)

      for byte <- 0..byte_size(text)//1 do
        assert scope_in(hl, text, byte, true) == Oracle.scope_at(spans, names, byte, text)
        assert scope_in(hl, text, byte, false) == Oracle.scope_at(spans, names, byte, nil)
      end
    end
  end
end
