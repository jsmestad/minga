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
