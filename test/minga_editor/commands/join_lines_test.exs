defmodule MingaEditor.Commands.JoinLinesTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  test "J on the final file line leaves the cursor, bytes and clean state unchanged" do
    for terminator <- ["\r\n", "\n", ""] do
      source = "before\nalpha" <> terminator
      ctx = start_editor(source)
      send_keys_sync(ctx, "jlJ")
      assert buffer_content(ctx) == source
      assert buffer_cursor(ctx) == {1, 1}
      refute Buffer.dirty?(ctx.buffer)
    end
  end

  test "J's count includes the current line rather than consuming an extra line" do
    source = "one\ntwo\nthree\nfour\nfive"

    for {keys, joined, cursor} <- [
          {"1J", "one two\nthree\nfour\nfive", {0, 3}},
          {"2J", "one two\nthree\nfour\nfive", {0, 3}},
          {"3J", "one two three\nfour\nfive", {0, 7}},
          {"j3J", "one\ntwo three four\nfive", {1, 9}}
        ] do
      ctx = start_editor(source)
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == joined
      assert buffer_cursor(ctx) == cursor
    end
  end

  test "counted J preserves Unicode, CRLF and the final file terminator" do
    for {source, keys, joined} <- [
          {"é界\r\n \tbeta\r\n gamma\r\nuntouched\r\n", "3J", "é界 beta gamma\r\nuntouched\r\n"},
          {"a\r\nb\r\nc\r\n", "4J", "a b c\r\n"},
          {"a\nb\nc", "4J", "a b c"},
          {"a\nb\nc\n", "j5J", "a\nb c\n"},
          {"a\nb\nc\n", "jj5J", "a\nb\nc\n"},
          {"a\r\n\r\nc\r\n", "2J", "a\r\nc\r\n"},
          {"a\nb\nc\n", "9999J", "a b c\n"}
        ] do
      ctx = start_editor(source)
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == joined
    end
  end

  test "joining across a merged grapheme keeps joining and places the caret on its boundary" do
    for {source, keys, joined, cursor} <- [
          {"a \n\u0301b\nc\n", "J", "a \u0301b\nc\n", {0, 1}},
          {"a\n\u0301b\nc\n", "J", "a \u0301b\nc\n", {0, 1}},
          {"a \n\u0301b\nc\n", "3J", "a \u0301b c\n", {0, 5}},
          {"a\nb \n\u0301c\ntail\n", "3J", "a b \u0301c\ntail\n", {0, 3}},
          {"a \n\u0301b\n)c\ntail\n", "3J", "a \u0301b)c\ntail\n", {0, 5}},
          {"a \n)\u0301b\nc\n", "J", "a )\u0301b\nc\n", {0, 2}}
        ] do
      ctx = start_editor(source)
      send_keys_sync(ctx, keys)
      assert buffer_content(ctx) == joined
      assert buffer_cursor(ctx) == cursor
    end
  end

  test "dot repeats the recorded join count and accepts an explicit replacement count" do
    ctx = start_editor("one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine")
    send_keys_sync(ctx, "3Jj.")
    assert buffer_content(ctx) == "one two three\nfour five six\nseven\neight\nnine"

    send_keys_sync(ctx, "j2.")
    assert buffer_content(ctx) == "one two three\nfour five six\nseven eight\nnine"
  end

  test "J joins real lines at the byte boundary and undoes in one step" do
    for {source, joined, cursor} <- [
          {"é界\r\n \t beta\r\n", "é界 beta\r\n", 5},
          {"é界\r\n\r\n", "é界\r\n", 2},
          {"a\n\r\nnext", "a\r\nnext", 0},
          {"a\r\n b\r", "a b\r", 1},
          {"a\n \t)", "a)", 1},
          {"a \r\n b", "a b", 2},
          {"\r\n \tb", "b", 0},
          {"a\r\n　b", "a 　b", 1}
        ] do
      ctx = start_editor(source)
      send_keys_sync(ctx, "J")
      assert buffer_content(ctx) == joined
      assert buffer_cursor(ctx) == {0, cursor}
      send_keys_sync(ctx, "u")
      assert buffer_content(ctx) == source
    end
  end
end
