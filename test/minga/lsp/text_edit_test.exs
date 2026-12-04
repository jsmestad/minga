defmodule Minga.LSP.TextEditTest do
  @moduledoc "Protocol-correct LSP text edit application tests."

  use ExUnit.Case, async: true

  alias Minga.LSP.TextEdit

  test "applies unordered edits against the original snapshot without positional shift" do
    edits = [edit(0, 4, 0, 6, "EF"), edit(0, 0, 0, 2, "AB")]

    assert TextEdit.apply("abcdef", edits, :utf8) == {:ok, "ABcdEF"}
  end

  test "preserves adjacent bytes for replacement, insertion, and deletion" do
    assert TextEdit.apply("abc!", [edit(0, 1, 0, 2, "Z")], :utf8) == {:ok, "aZc!"}
    assert TextEdit.apply("abc!", [edit(0, 1, 0, 1, "Z")], :utf8) == {:ok, "aZbc!"}
    assert TextEdit.apply("abc!", [edit(0, 1, 0, 2, "")], :utf8) == {:ok, "ac!"}
  end

  test "preserves the next line when a multiline range ends at column zero" do
    assert TextEdit.apply("first\nsecond\nthird", [edit(0, 2, 1, 0, "X")], :utf8) ==
             {:ok, "fiXsecond\nthird"}
  end

  test "handles the reported UTF-16 corruption without consuming adjacent text" do
    assert TextEdit.apply("é foo!", [edit(0, 2, 0, 5, "bar")], :utf16) == {:ok, "é bar!"}
  end

  test "applies an edit spanning multiple lines" do
    edits = [edit(0, 2, 2, 2, "X\nY")]

    assert TextEdit.apply("abc\ndef\nghi", edits, :utf8) == {:ok, "abX\nYi"}
  end

  test "converts non-ASCII positions for every negotiated encoding" do
    content = "a😀éb"

    assert TextEdit.apply(content, [edit(0, 1, 0, 5, "X")], :utf8) == {:ok, "aXéb"}
    assert TextEdit.apply(content, [edit(0, 1, 0, 3, "X")], :utf16) == {:ok, "aXéb"}
    assert TextEdit.apply(content, [edit(0, 1, 0, 2, "X")], :utf32) == {:ok, "aXéb"}
  end

  test "clamps overlong character offsets to the end of each line" do
    content = "😀foo + foo\nnext"
    edits = [edit(0, 0, 0, 99, "source")]

    assert TextEdit.apply(content, edits, :utf8) == {:ok, "source\nnext"}
    assert TextEdit.apply(content, edits, :utf16) == {:ok, "source\nnext"}
    assert TextEdit.apply(content, edits, :utf32) == {:ok, "source\nnext"}
  end

  test "rejects overlapping ranges without producing partial content" do
    edits = [edit(0, 0, 0, 3, "first"), edit(0, 2, 0, 4, "second")]

    assert TextEdit.apply("abcdef", edits, :utf8) == {:error, :overlapping_edits}
  end

  test "reports an invalid range before reporting overlap elsewhere in the batch" do
    edits = [edit(0, 0, 0, 3, "first"), edit(0, 2, 0, 4, "second"), edit(0, 3, 0, 2, "invalid")]

    assert TextEdit.apply("abcdef", edits, :utf8) == {:error, :invalid_edit}
  end

  test "preserves response order for tied insertions before a replacement at that position" do
    edits = [edit(0, 2, 0, 3, "X"), edit(0, 2, 0, 2, "first"), edit(0, 2, 0, 2, "second")]

    assert TextEdit.apply("abcdef", edits, :utf8) == {:ok, "abfirstsecondXdef"}
  end

  test "preserves line endings while resolving logical lines and EOL offsets" do
    assert TextEdit.apply("a\r\nb", [edit(1, 0, 1, 1, "B")], :utf8) == {:ok, "a\r\nB"}
    assert TextEdit.apply("a\rb", [edit(1, 0, 1, 1, "B")], :utf8) == {:ok, "a\rB"}
    assert TextEdit.apply("a\r\nb", [edit(0, 2, 0, 2, "X")], :utf8) == {:ok, "aX\r\nb"}
  end

  test "rejects positions inside variable-width encoding units" do
    assert TextEdit.apply("é", [edit(0, 1, 0, 2, "x")], :utf8) ==
             {:error, :invalid_edit}

    assert TextEdit.apply("😀", [edit(0, 1, 0, 2, "x")], :utf16) ==
             {:error, :invalid_edit}
  end

  test "rejects invalid lines, reversed ranges, and malformed edits" do
    assert TextEdit.apply("abc", [edit(1, 0, 1, 0, "x")], :utf8) ==
             {:error, :invalid_edit}

    assert TextEdit.apply("abc", [edit(0, 2, 0, 1, "x")], :utf8) ==
             {:error, :invalid_edit}

    assert TextEdit.apply("abc", [%{"newText" => "x"}], :utf8) ==
             {:error, :invalid_edit}
  end

  defp edit(start_line, start_character, end_line, end_character, new_text) do
    %{
      "range" => %{
        "start" => %{"line" => start_line, "character" => start_character},
        "end" => %{"line" => end_line, "character" => end_character}
      },
      "newText" => new_text
    }
  end
end
