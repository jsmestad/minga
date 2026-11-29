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

    test "a broken continuation chain answers by the capture alone, without reading the start text" do
      # Lines 1 and 2 of two comments were deleted: line 1 continues one comment whose line above continues none.
      # A text check would read "value" and answer :code; with no start to read, the capture decides.
      text = "value\n b */"
      continued = <<0::32, 4::32, 30::32, 1::16, 0::16, 0::16, 1::8>>

      hl =
        Highlight.new()
        |> Highlight.put_names(@names)
        |> Highlight.put_line_spans(
          Minga.Parser.EventCorrelation.new(make_ref(), 1, 0),
          {<<>>, continued}
        )

      assert Highlight.scope_at(hl, {1, 1}, line_text(text)) == :comment
    end

    test "after deleting lines, unequal counts of continuing records pair only an unambiguous span" do
      # Line 0 continues a string and a comment; line 1 continues only the comment, as after a deletion.
      string = <<2::32, 0xFFFF_FFFF::32, 40::32, 0::16, 0::16, 0::16, 2::8>>
      comment = <<0::32, 0xFFFF_FFFF::32, 50::32, 1::16, 0::16, 0::16, 2::8>>
      continued = <<0::32, 3::32, 50::32, 1::16, 0::16, 0::16, 1::8>>
      text = "x \"\n  */"

      hl =
        Highlight.new()
        |> Highlight.put_names(@names)
        |> Highlight.put_line_spans(
          Minga.Parser.EventCorrelation.new(make_ref(), 1, 0),
          {comment <> string, continued}
        )

      # The comment is paired by its key and read from line 0, whose text there is no delimiter: code.
      assert Highlight.scope_at(hl, {1, 1}, line_text(text)) == :code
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

  describe "lines typed inside a span before its parse result" do
    @heredoc ~s(@doc """\n  a\n"""\n)
    @heredoc_string Span.new(5, 16, 0)

    defp heredoc_highlight,
      do:
        Highlight.new()
        |> Highlight.put_names(@names)
        |> HighlightFixture.with_spans([@heredoc_string], @heredoc, 1)

    test "o then a key inside a heredoc, with the result for o arriving late, is string" do
      typed = ~s(@doc """\n  a\nx\n"""\n)

      hl =
        heredoc_highlight()
        |> Highlight.apply_buffer_change(EditDelta.insertion(12, {1, 3}, "\n", {2, 0}), 2)
        |> Highlight.apply_buffer_change(EditDelta.insertion(13, {2, 0}, "x", {2, 1}), 3)

      # The parse of the text after o is behind the store, so it is dropped.
      late =
        HighlightFixture.with_spans(hl, [Span.new(5, 17, 0)], ~s(@doc """\n  a\n\n"""\n), 2)

      assert late == hl
      assert Highlight.scope_at(hl, {2, 0}, line_text(typed)) == :string
      assert Highlight.scope_at(hl, {2, 1}, line_text(typed)) == :string
    end

    test "Enter at the end of a heredoc line before any result is string on the new line" do
      hl =
        Highlight.apply_buffer_change(
          heredoc_highlight(),
          EditDelta.insertion(12, {1, 3}, "\n", {2, 0}),
          2
        )

      assert Highlight.scope_at(hl, {2, 0}, line_text(~s(@doc """\n  a\n\n"""\n))) == :string
    end

    test "o inside a C block comment is comment on the new line, read from the comment's start" do
      text = "int x; /* a\n b */\n"

      hl =
        Highlight.new()
        |> Highlight.put_names(@names)
        |> HighlightFixture.with_spans([Span.new(7, 17, 1)], text, 1)
        |> Highlight.apply_buffer_change(EditDelta.insertion(11, {0, 11}, "\n", {1, 0}), 2)

      assert Highlight.scope_at(hl, {1, 0}, line_text("int x; /* a\n\n b */\n")) == :comment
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

  # ── Edits before the parse result ────────────────────────────────────

  defp edit_case_gen do
    gen(
      all(
        {text, spans} <- case_gen(),
        line <- integer(0..(length(String.split(text, "\n")) - 1)),
        count <- integer(1..3)
      ),
      do: {text, spans, line, count}
    )
  end

  defp line_end(text, line) do
    lines = String.split(text, "\n")

    {Enum.sum_by(Enum.take(lines, line + 1), &(byte_size(&1) + 1)) - 1,
     byte_size(Enum.at(lines, line))}
  end

  # A span as the text after an insertion of `size` bytes at `at` places it.
  defp shifted(%Span{} = span, at, size) do
    if span.start_byte > at or (span.start_byte == at and span.end_byte == at),
      do: %{span | start_byte: span.start_byte + size, end_byte: span.end_byte + size},
      else: %{
        span
        | end_byte: if(span.end_byte > at, do: span.end_byte + size, else: span.end_byte)
      }
  end

  property "lines inserted at the end of a line keep every old position's scope and take the scope of a span around them" do
    names = List.to_tuple(@names)

    check all({text, spans, line, count} <- edit_case_gen(), max_runs: 400) do
      {at, col} = line_end(text, line)
      inserted = String.duplicate("\nzz", count)
      size = byte_size(inserted)

      new_text =
        binary_part(text, 0, at) <> inserted <> binary_part(text, at, byte_size(text) - at)

      delta = EditDelta.insertion(at, {line, col}, inserted, {line + count, 2})
      hl = text |> highlight(spans) |> Highlight.apply_buffer_change(delta, 1)

      # Spans that go on past the end of the edited line, onto the lines below it.
      around = Enum.filter(spans, &(&1.start_byte <= at and &1.end_byte > at + 1))

      for byte <- 0..byte_size(new_text)//1 do
        {old_byte, candidates} =
          cond do
            byte <= at -> {byte, spans}
            byte > at + size -> {byte - size, spans}
            true -> {at, around}
          end

        winner = Oracle.winner(candidates, names, old_byte)
        expected = Oracle.classify_span(winner && shifted(winner, at, size), names, new_text)
        assert scope_in(hl, new_text, byte, true) == expected, inspect({byte, old_byte})
      end
    end
  end

  property "after deleting whole lines, every old position keeps the scope its own records give" do
    names = List.to_tuple(@names)

    check all({text, spans, line, count} <- edit_case_gen(), max_runs: 400) do
      lines = String.split(text, "\n")
      last = min(line + count, length(lines) - 1)
      {from, col} = line_end(text, line)
      {to, last_col} = line_end(text, last)
      new_text = binary_part(text, 0, from) <> binary_part(text, to, byte_size(text) - to)
      delta = EditDelta.deletion(from, to, {line, col}, {last, last_col})
      hl = text |> highlight(spans) |> Highlight.apply_buffer_change(delta, 1)

      for byte <- 0..byte_size(new_text)//1, byte != from do
        old_byte = if byte < from, do: byte, else: byte + (to - from)
        winner = Oracle.winner(spans, names, old_byte)
        by_name = Oracle.classify_span(winner, names, nil)
        actual = scope_in(hl, new_text, byte, true)

        # The winning record is the line's own, so its capture decides; only a comment's start text may differ.
        if by_name == :comment and elem(names, winner.capture_id) == "comment",
          do: assert(actual in [:comment, :code]),
          else: assert(actual == by_name, inspect({byte, old_byte}))
      end
    end
  end
end
