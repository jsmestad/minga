defmodule Minga.Editing.TextObjectTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Document
  alias Minga.Editing.TextObject
  alias Minga.Test.ReadableDocument

  # ── Helpers ──────────────────────────────────────────────────────────────────

  defp buf(text), do: Document.new(text)

  defp readables(text) do
    doc = buf(text)
    [doc, %ReadableDocument{document: doc}]
  end

  # ── inner_word/2 ──────────────────────────────────────────────────────────────

  describe "inner_word/2 (iw)" do
    test "selects a word when cursor is at start of word" do
      b = buf("hello world")
      assert {{0, 0}, {0, 4}} = TextObject.inner_word(b, {0, 0})
    end

    test "selects a word when cursor is in the middle of a word" do
      b = buf("hello world")
      assert {{0, 0}, {0, 4}} = TextObject.inner_word(b, {0, 2})
    end

    test "selects a word when cursor is at the end of a word" do
      b = buf("hello world")
      assert {{0, 0}, {0, 4}} = TextObject.inner_word(b, {0, 4})
    end

    test "selects the second word when cursor is on it" do
      b = buf("hello world")
      assert {{0, 6}, {0, 10}} = TextObject.inner_word(b, {0, 6})
    end

    test "selects a whitespace run when cursor is on whitespace" do
      b = buf("hello   world")
      assert {{0, 5}, {0, 7}} = TextObject.inner_word(b, {0, 6})
    end

    test "selects a single character word" do
      b = buf("a b c")
      assert {{0, 0}, {0, 0}} = TextObject.inner_word(b, {0, 0})
    end

    test "works on the correct line in a multi-line buffer" do
      b = buf("foo\nhello world\nbar")
      assert {{1, 6}, {1, 10}} = TextObject.inner_word(b, {1, 8})
    end

    test "handles empty line" do
      b = buf("foo\n\nbar")
      assert {{1, 0}, {1, 0}} = TextObject.inner_word(b, {1, 0})
    end

    test "selects underscore-containing identifier" do
      b = buf("foo_bar baz")
      assert {{0, 0}, {0, 6}} = TextObject.inner_word(b, {0, 3})
    end

    test "selects punctuation runs separately from words" do
      b = buf("foo...bar")
      assert {{0, 3}, {0, 5}} = TextObject.inner_word(b, {0, 4})
    end

    test "treats hyphenated identifiers as word punctuation word" do
      b = buf("foo-bar")
      assert {{0, 4}, {0, 6}} = TextObject.inner_word(b, {0, 5})
    end

    test "selects complete Unicode word ranges by byte offsets" do
      b = buf("éclair café")
      assert {{0, 0}, {0, 6}} = TextObject.inner_word(b, {0, 1})
      assert {{0, 8}, {0, 11}} = TextObject.inner_word(b, {0, 11})
    end
  end

  # ── a_word/2 ──────────────────────────────────────────────────────────────────

  describe "a_word/2 (aw)" do
    test "selects a word plus trailing space" do
      b = buf("hello world")
      assert {{0, 0}, {0, 5}} = TextObject.a_word(b, {0, 2})
    end

    test "selects a word plus leading space when at end of line" do
      b = buf("hello world")
      # 'world' has no trailing space; should consume leading space
      assert {{0, 5}, {0, 10}} = TextObject.a_word(b, {0, 8})
    end

    test "selects word alone when no surrounding whitespace" do
      b = buf("hello")
      assert {{0, 0}, {0, 4}} = TextObject.a_word(b, {0, 2})
    end

    test "selects all trailing spaces when word is followed by multiple spaces" do
      b = buf("hi   there")
      assert {{0, 0}, {0, 4}} = TextObject.a_word(b, {0, 1})
    end

    test "selects the entire blank run and the following word but not its trailing blanks" do
      b = buf("éclair\t  déjà vu")

      for col <- 7..9 do
        assert {{0, 7}, {0, 14}} = TextObject.a_word(b, {0, col})
      end
    end

    test "preserves leading indentation when beginning on the first word" do
      assert {{0, 2}, {0, 5}} = TextObject.a_word(buf("  word"), {0, 3})
    end

    test "selects through the next word or empty row across separators" do
      assert {{0, 3}, {1, 4}} = TextObject.a_word(buf("one  \n  two next"), {0, 4})
      assert {{0, 3}, {0, 5}} = TextObject.a_word(buf("one  \n\nnext"), {0, 4})
    end

    test "finds no selection when there is no next word after blanks" do
      assert nil == TextObject.a_word(buf("one  "), {0, 3})
      assert nil == TextObject.a_word(buf(""), {0, 0})
    end
  end

  # ── inner_quotes/3 ────────────────────────────────────────────────────────────

  describe "inner_quotes/3 (i\")" do
    test "selects content between double quotes" do
      b = buf(~s(say "hello world" now))
      # cursor inside the quotes
      assert {{0, 5}, {0, 15}} = TextObject.inner_quotes(b, {0, 8}, "\"")
    end

    test "selects content between single quotes" do
      b = buf("say 'hello' now")
      assert {{0, 5}, {0, 9}} = TextObject.inner_quotes(b, {0, 7}, "'")
    end

    test "returns nil when cursor is outside any quote pair" do
      b = buf(~s(no "quotes" here))
      # cursor before the first quote
      assert nil == TextObject.inner_quotes(b, {0, 0}, "\"")
    end

    test "handles cursor on the opening quote" do
      b = buf(~s("hello"))
      assert {{0, 1}, {0, 5}} = TextObject.inner_quotes(b, {0, 0}, "\"")
    end

    test "handles cursor on the closing quote" do
      b = buf(~s("hello"))
      assert {{0, 1}, {0, 5}} = TextObject.inner_quotes(b, {0, 6}, "\"")
    end

    test "handles empty quoted string" do
      b = buf(~s(""))
      result = TextObject.inner_quotes(b, {0, 1}, "\"")
      # Empty content — start > end (zero-width range)
      assert {{0, 1}, {0, 0}} = result
    end

    test "selects the enclosing pair after an earlier pair" do
      b = buf(~s("outer" and "inner"))
      # cursor on 'i' in "inner" — the second quote pair is at positions 12..18
      # so inner content is positions 13..17
      assert {{0, 13}, {0, 17}} = TextObject.inner_quotes(b, {0, 13}, "\"")
    end

    test "ignores escaped quotes" do
      b = buf(~s("hello \\"world\\" again"))
      assert {{0, 1}, {0, 21}} = TextObject.inner_quotes(b, {0, 12}, "\"")
    end
  end

  # ── a_quotes/3 ────────────────────────────────────────────────────────────────

  describe "a_quotes/3 (a\")" do
    test "selects content including double quotes" do
      b = buf(~s(say "hello" now))
      assert {{0, 4}, {0, 10}} = TextObject.a_quotes(b, {0, 7}, "\"")
    end

    test "selects content including single quotes" do
      b = buf("say 'hi' now")
      assert {{0, 4}, {0, 7}} = TextObject.a_quotes(b, {0, 6}, "'")
    end

    test "returns nil when not inside quotes" do
      b = buf("no quotes here")
      assert nil == TextObject.a_quotes(b, {0, 0}, "\"")
    end
  end

  describe "quote pairing" do
    test "escapes quotes after one or three backslashes but not after two" do
      for {slash_count, inner_end, around_end} <- [{1, 4, 5}, {2, 3, 4}, {3, 6, 7}] do
        b = buf("\"a" <> String.duplicate("\\", slash_count) <> "\"b\"")
        cursor = {0, slash_count + 2}

        assert {{0, 1}, {0, ^inner_end}} = TextObject.inner_quotes(b, cursor, "\"")
        assert {{0, 0}, {0, ^around_end}} = TextObject.a_quotes(b, cursor, "\"")
      end
    end

    test "only a standalone backslash grapheme escapes a quote" do
      b = buf("\"a\\\\" <> "\u0301\"b\"")

      assert {{0, 1}, {0, 3}} = TextObject.inner_quotes(b, {0, 6}, "\"")
      assert {{0, 0}, {0, 6}} = TextObject.a_quotes(b, {0, 6}, "\"")
    end

    test "returns byte columns for a cursor inside a decomposed grapheme" do
      b = buf("日\"e\u0301\"")

      assert {{0, 4}, {0, 4}} = TextObject.inner_quotes(b, {0, 6}, "\"")
      assert {{0, 3}, {0, 7}} = TextObject.a_quotes(b, {0, 6}, "\"")
    end

    test "retains complete pairs but ignores gaps and an unmatched trailing quote" do
      b = buf(~s("a" "b" "))

      assert {{0, 5}, {0, 5}} = TextObject.inner_quotes(b, {0, 5}, "\"")
      assert {{0, 4}, {0, 6}} = TextObject.a_quotes(b, {0, 5}, "\"")

      for col <- [3, 8] do
        assert nil == TextObject.inner_quotes(b, {0, col}, "\"")
        assert nil == TextObject.a_quotes(b, {0, col}, "\"")
      end
    end
  end

  # ── inner_parens/4 ────────────────────────────────────────────────────────────

  describe "inner_parens/4 (i()" do
    test "selects content inside parentheses" do
      b = buf("foo(bar baz)qux")
      # cursor on 'b' in 'bar'
      assert {{0, 4}, {0, 10}} = TextObject.inner_parens(b, {0, 5}, "(", ")")
    end

    test "selects content inside curly braces" do
      b = buf("fn { body }")
      assert {{0, 4}, {0, 9}} = TextObject.inner_parens(b, {0, 6}, "{", "}")
    end

    test "selects content inside square brackets" do
      b = buf("[1, 2, 3]")
      assert {{0, 1}, {0, 7}} = TextObject.inner_parens(b, {0, 3}, "[", "]")
    end

    test "selects the innermost pair from its opening, content, or closing delimiter" do
      for b <- readables("(a (b) c)"), col <- 3..5 do
        assert {{0, 4}, {0, 4}} = TextObject.inner_parens(b, {0, col}, "(", ")")
      end
    end

    test "handles deeply nested parens" do
      b = buf("((hello))")
      # cursor on 'h'
      result = TextObject.inner_parens(b, {0, 2}, "(", ")")
      # innermost pair is positions 1..7, inner content is 2..6
      assert {{0, 2}, {0, 6}} = result
    end

    test "returns nil when not inside parens" do
      for {text, col} <- [{"no parens here", 5}, {"open ( unmatched", 5}],
          b <- readables(text) do
        assert nil == TextObject.inner_parens(b, {0, col}, "(", ")")
      end
    end

    test "returns the insertion point inside empty parens from either delimiter" do
      for {content, opening_col} <- [{"()", 0}, {"ab()", 2}, {"(a () c)", 3}] do
        closing_col = opening_col + 1

        for b <- readables(content), col <- opening_col..closing_col do
          assert {{0, ^closing_col}, {0, ^opening_col}} =
                   TextObject.inner_parens(b, {0, col}, "(", ")")
        end
      end
    end

    test "includes the newline after an open delimiter at end of line" do
      b = buf("foo(\nbar\n)")
      assert {{0, 4}, {1, 2}} = TextObject.inner_parens(b, {1, 1}, "(", ")")
    end

    test "reports no inner range for an empty pair whose open delimiter is at EOL" do
      assert nil == TextObject.inner_parens(buf("x(\n)"), {0, 2}, "(", ")")
    end

    test "leaves a plain single-line pair unchanged" do
      assert {{0, 1}, {0, 1}} = TextObject.inner_parens(buf("(x)"), {0, 1}, "(", ")")
      assert {{0, 3}, {0, 4}} = TextObject.inner_parens(buf("ab(cd)"), {0, 4}, "(", ")")
    end

    test "works across multiple lines" do
      b = buf("foo(\n  bar\n)")
      result = TextObject.inner_parens(b, {1, 2}, "(", ")")
      assert {{0, 4}, {1, 4}} = result
    end

    test "ignores escaped delimiters" do
      assert nil == TextObject.inner_parens(buf("foo \\(bar) baz"), {0, 6}, "(", ")")

      b = buf("foo(a \\) b)")
      assert {{0, 4}, {0, 9}} = TextObject.inner_parens(b, {0, 9}, "(", ")")
    end

    test "recognizes an opener at the cursor only when it is not escaped" do
      for b <- readables("\\(x\\)") do
        assert nil == TextObject.inner_parens(b, {0, 1}, "(", ")")
      end

      for b <- readables("\\\\(x)") do
        assert {{0, 3}, {0, 3}} = TextObject.inner_parens(b, {0, 2}, "(", ")")
      end
    end

    test "tracks byte columns through multi-byte graphemes" do
      b = buf("fn(é (x) 😄)")
      assert {{0, 3}, {0, 10}} = TextObject.inner_parens(b, {0, 10}, "(", ")")
    end

    test "preserves nesting depth across lines" do
      assert {{0, 1}, {1, 3}} = TextObject.inner_parens(buf("(a (b\nc) d)"), {1, 3}, "(", ")")
    end
  end

  # ── a_parens/4 ───────────────────────────────────────────────────────────────

  describe "a_parens/4 (a()" do
    test "selects content including parentheses" do
      b = buf("foo(bar)qux")
      assert {{0, 3}, {0, 7}} = TextObject.a_parens(b, {0, 5}, "(", ")")
    end

    test "selects content including curly braces" do
      b = buf("fn { body } end")
      assert {{0, 3}, {0, 10}} = TextObject.a_parens(b, {0, 6}, "{", "}")
    end

    test "returns nil when not inside delimiters" do
      for {text, col} <- [{"no brackets here", 0}, {"open [ unmatched", 5}],
          b <- readables(text) do
        assert nil == TextObject.a_parens(b, {0, col}, "[", "]")
      end
    end

    test "includes exactly the innermost pair from either delimiter or its content" do
      for b <- readables("(a (b) c)"), col <- 3..5 do
        assert {{0, 3}, {0, 5}} = TextObject.a_parens(b, {0, col}, "(", ")")
      end
    end

    test "includes a nested pair opening on a later line with a multibyte prefix" do
      for b <- readables("(outside\n α(inner)\n end)"), col <- [3, 9] do
        assert {{1, 3}, {1, 9}} = TextObject.a_parens(b, {1, col}, "(", ")")
        assert {{1, 4}, {1, 8}} = TextObject.inner_parens(b, {1, col}, "(", ")")
      end
    end
  end

  # ── inner_paragraph/2 ─────────────────────────────────────────────────────────

  describe "inner_paragraph/2 (ip)" do
    test "selects contiguous non-blank lines around the cursor" do
      b = buf("one\ntwo\n\nthree")
      assert {{0, 0}, {1, 2}} = TextObject.inner_paragraph(b, {1, 1})
    end

    test "selects the blank-line run when cursor is on a blank line" do
      b = buf("one\n\n  \ntwo")
      assert {{1, 0}, {2, 1}} = TextObject.inner_paragraph(b, {1, 0})
    end

    test "selects a single-line buffer" do
      b = buf("only line")
      assert {{0, 0}, {0, 8}} = TextObject.inner_paragraph(b, {0, 4})
    end

    test "returns nil for an empty buffer" do
      assert nil == TextObject.inner_paragraph(buf(""), {0, 0})
    end

    test "handles document boundaries" do
      b = buf("first\n\nlast")
      assert {{0, 0}, {0, 4}} = TextObject.inner_paragraph(b, {0, 0})
      assert {{2, 0}, {2, 3}} = TextObject.inner_paragraph(b, {2, 3})
    end
  end

  # ── a_paragraph/2 ─────────────────────────────────────────────────────────────

  describe "a_paragraph/2 (ap)" do
    test "includes one trailing blank line when available" do
      b = buf("one\ntwo\n\nthree")
      assert {{0, 0}, {2, 0}} = TextObject.a_paragraph(b, {0, 1})
    end

    test "includes one leading blank line when paragraph is at end of file" do
      b = buf("one\n\ntwo\nthree")
      assert {{1, 0}, {3, 4}} = TextObject.a_paragraph(b, {2, 1})
    end

    test "keeps a single paragraph without surrounding blank lines unchanged" do
      b = buf("one\ntwo")
      assert {{0, 0}, {1, 2}} = TextObject.a_paragraph(b, {1, 0})
    end

    test "handles cursor on a blank separator line by selecting the following paragraph" do
      b = buf("one\n\nthree\n\nfour")
      assert {{2, 0}, {3, 0}} = TextObject.a_paragraph(b, {1, 0})
    end

    test "returns nil for an empty buffer" do
      assert nil == TextObject.a_paragraph(buf(""), {0, 0})
    end
  end

  # ── inner_sentence/2 ──────────────────────────────────────────────────────────

  test "sentence spans distinguish opening, inner, and inter-sentence whitespace" do
    buffer = buf("\tA.)x?]  B!\n\tC  ")

    for {cursor, inner, around} <- [
          {{0, 0}, {{0, 0}, {0, 6}}, {{0, 0}, {0, 8}}},
          {{0, 2}, {{0, 1}, {0, 6}}, {{0, 1}, {0, 8}}},
          {{0, 8}, {{0, 7}, {0, 8}}, {{0, 7}, {1, 0}}},
          {{0, 11}, {{0, 11}, {1, 0}}, {{0, 11}, {1, 3}}}
        ] do
      assert TextObject.inner_sentence(buffer, cursor) == inner
      assert TextObject.a_sentence(buffer, cursor) == around
    end
  end

  test "sentence selection advances past a cursor inside a multiline grapheme" do
    buffer = buf("A.\n👩‍💻  ")
    assert TextObject.inner_sentence(buffer, {1, 0}) == {{1, 0}, {1, 0}}
    assert TextObject.a_sentence(buffer, {1, 0}) == {{1, 0}, {1, 12}}
    assert TextObject.inner_sentence(buffer, {1, 4}) == {{1, 11}, {1, 12}}
    assert TextObject.a_sentence(buffer, {1, 4}) == nil
  end

  describe "inner_sentence/2 (is)" do
    test "selects the current sentence on a multi-sentence line" do
      b = buf("First sentence. Second sentence!")
      assert {{0, 16}, {0, 31}} = TextObject.inner_sentence(b, {0, 20})
    end

    test "selects a sentence spanning multiple lines" do
      b = buf("First sentence spans\ntwo lines. Next one.")
      assert {{0, 0}, {1, 9}} = TextObject.inner_sentence(b, {1, 4})
    end

    test "includes closing delimiters after terminal punctuation" do
      b = buf(~s(He said "stop." Then left.))
      assert {{0, 0}, {0, 14}} = TextObject.inner_sentence(b, {0, 10})
    end

    test "cursor on punctuation selects that sentence" do
      b = buf("Hello. Bye.")
      assert {{0, 0}, {0, 5}} = TextObject.inner_sentence(b, {0, 5})
    end

    test "cursor on whitespace inside a sentence selects the sentence" do
      b = buf("One continues.")
      assert {{0, 0}, {0, 13}} = TextObject.inner_sentence(b, {0, 3})
    end

    test "cursor on embedded newline inside a sentence selects the sentence" do
      b = buf("One continues\nacross lines.")
      assert {{0, 0}, {1, 12}} = TextObject.inner_sentence(b, {0, 13})
    end

    test "cursor on leading whitespace selects the first sentence" do
      b = buf("  Hello. Bye.")
      assert {{0, 0}, {0, 7}} = TextObject.inner_sentence(b, {0, 0})
    end

    test "cursor on whitespace between sentences selects the whitespace run" do
      b = buf("Hello.   Bye.")
      assert {{0, 6}, {0, 8}} = TextObject.inner_sentence(b, {0, 7})
    end

    test "cursor on trailing whitespace selects the trailing spaces only" do
      b = buf("Hello.   ")
      assert {{0, 6}, {0, 8}} = TextObject.inner_sentence(b, {0, 7})
    end

    test "returns nil for empty buffer and blank lines" do
      assert nil == TextObject.inner_sentence(buf(""), {0, 0})
      assert nil == TextObject.inner_sentence(buf("Hello.\n\nBye."), {1, 0})
    end

    test "treats an unterminated single line as a sentence" do
      b = buf("No punctuation")
      assert {{0, 0}, {0, 13}} = TextObject.inner_sentence(b, {0, 3})
    end
  end

  # ── a_sentence/2 ──────────────────────────────────────────────────────────────

  describe "a_sentence/2 (as)" do
    test "includes trailing whitespace" do
      b = buf("Hello.   Bye.")
      assert {{0, 0}, {0, 8}} = TextObject.a_sentence(b, {0, 1})
    end

    test "cursor on whitespace inside a single sentence selects that sentence" do
      b = buf("One continues.")
      assert {{0, 0}, {0, 13}} = TextObject.a_sentence(b, {0, 3})
    end

    test "cursor on whitespace inside a sentence selects the sentence" do
      b = buf("One continues. Two.")
      assert {{0, 0}, {0, 14}} = TextObject.a_sentence(b, {0, 3})
    end

    test "cursor on whitespace between sentences selects whitespace plus following sentence" do
      b = buf("Hello.   Bye.")
      assert {{0, 6}, {0, 12}} = TextObject.a_sentence(b, {0, 7})
    end

    test "includes newline whitespace before the next sentence" do
      b = buf("Hello.\nBye.")
      assert {{0, 0}, {0, 6}} = TextObject.a_sentence(b, {0, 1})
    end

    test "handles sentence at document end" do
      b = buf("Hello. Bye.")
      assert {{0, 7}, {0, 10}} = TextObject.a_sentence(b, {0, 8})
    end

    test "returns nil for trailing whitespace after the final sentence" do
      assert nil == TextObject.a_sentence(buf("Hello.   "), {0, 7})
    end

    test "returns nil for empty buffer and blank lines" do
      assert nil == TextObject.a_sentence(buf(""), {0, 0})
      assert nil == TextObject.a_sentence(buf("Hello.\n\nBye."), {1, 0})
    end
  end

  describe "sentence cursor positions" do
    test "a byte inside a grapheme resolves forward to trailing whitespace" do
      b = buf("é   ")

      assert {{0, 2}, {0, 4}} = TextObject.inner_sentence(b, {0, 1})
      assert nil == TextObject.a_sentence(b, {0, 1})
    end

    test "selects an exact newline but resolves a later column to the next line" do
      b = buf("One.\nTwo.")

      assert {{0, 4}, {0, 4}} = TextObject.inner_sentence(b, {0, 4})
      assert {{0, 4}, {1, 3}} = TextObject.a_sentence(b, {0, 4})

      assert {{1, 0}, {1, 3}} = TextObject.inner_sentence(b, {0, 5})
      assert {{1, 0}, {1, 3}} = TextObject.a_sentence(b, {0, 5})
    end

    test "a column beyond the final token resolves to that token" do
      b = buf("One.\nTwo.")

      assert {{1, 0}, {1, 3}} = TextObject.inner_sentence(b, {1, 10})
      assert {{1, 0}, {1, 3}} = TextObject.a_sentence(b, {1, 10})

      trailing = buf("One.\nTwo.  ")
      assert {{1, 4}, {1, 5}} = TextObject.inner_sentence(trailing, {1, 10})
      assert nil == TextObject.a_sentence(trailing, {1, 10})
    end

    test "a nonexistent line does not resolve to the final sentence" do
      b = buf("One.\nTwo.")

      assert nil == TextObject.inner_sentence(b, {2, 0})
      assert nil == TextObject.a_sentence(b, {2, 0})
    end
  end
end
