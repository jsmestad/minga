defmodule MingaEditor.Commands.ReplaceModeTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer

  test "typing past the end of a line extends only that line and undoes as one change" do
    ctx = start_editor("ab\nNEXT")

    send_keys_sync(ctx, "RXYZW")
    assert buffer_content(ctx) == "XYZW\nNEXT"
    assert buffer_cursor(ctx) == {0, 4}

    send_keys_sync(ctx, "<Esc>u")
    assert buffer_content(ctx) == "ab\nNEXT"
  end

  test "Backspace removes appended text and restores overwritten characters" do
    ctx = start_editor("ab")

    send_keys_sync(ctx, "RXYZ<BS>")
    assert buffer_content(ctx) == "XY"
    assert buffer_cursor(ctx) == {0, 2}

    send_keys_sync(ctx, "<BS><Esc>")
    assert buffer_content(ctx) == "Xb"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "ab"
  end

  test "Backspace restores every overwrite after removing an append at EOF" do
    ctx = start_editor("ab")

    send_keys_sync(ctx, "RXYZ<BS><BS><BS>")

    assert buffer_content(ctx) == "ab"
    assert buffer_cursor(ctx) == {0, 0}
  end

  test "Backspace restores multibyte characters without consuming the line separator" do
    ctx = start_editor("α猫\n守る")

    send_keys_sync(ctx, "R界λ🙂")
    assert buffer_content(ctx) == "界λ🙂\n守る"

    send_keys_sync(ctx, "<BS><BS><BS><Esc>")
    assert buffer_content(ctx) == "α猫\n守る"
    assert buffer_cursor(ctx) == {0, 0}
  end

  test "Backspace removes only a separately entered combining mark after an overwrite" do
    ctx = start_editor("a\nNEXT")
    send_keys_sync(ctx, "RX")
    send_key_sync(ctx, 0x0301)
    assert buffer_content(ctx) == "X\u0301\nNEXT"

    send_keys_sync(ctx, "<BS>")
    assert buffer_content(ctx) == "X\nNEXT"
    assert buffer_cursor(ctx) == {0, 1}

    send_keys_sync(ctx, "<BS><Esc>")
    assert buffer_content(ctx) == "a\nNEXT"
  end

  test "restoring a replacement combining mark preserves bytes before the edit" do
    ctx = start_editor("ab")
    send_keys_sync(ctx, "lR")
    send_key_sync(ctx, 0x0301)
    assert buffer_content(ctx) == "a\u0301"

    send_keys_sync(ctx, "<BS><Esc>")
    assert buffer_content(ctx) == "ab"
  end

  test "Backspace restores individual emoji sequence input and one undo restores the file" do
    ctx = start_editor("a\nNEXT")
    send_keys_sync(ctx, "R👩")
    send_key_sync(ctx, 0x200D)
    send_key_sync(ctx, 0x1F4BB)
    assert buffer_content(ctx) == "👩‍💻\nNEXT"

    send_keys_sync(ctx, "<BS>")
    assert buffer_content(ctx) == "👩‍\nNEXT"

    send_keys_sync(ctx, "<BS>")
    assert buffer_content(ctx) == "👩\nNEXT"

    send_keys_sync(ctx, "<Esc>u")
    assert buffer_content(ctx) == "a\nNEXT"
  end

  test "restoring a regional indicator keeps the edit caret inside the recomposed flag" do
    ctx = start_editor("a🇧c")
    send_keys_sync(ctx, "R🇦X")
    assert buffer_content(ctx) == "🇦Xc"

    send_keys_sync(ctx, "<BS>")
    assert buffer_content(ctx) == "🇦🇧c"
    assert buffer_cursor(ctx) == {0, 4}

    send_keys_sync(ctx, "<BS><Esc>")
    assert buffer_content(ctx) == "a🇧c"
  end

  test "typing on an empty line preserves its line break" do
    ctx = start_editor("\nNEXT")

    send_keys_sync(ctx, "RX<BS><Esc>")
    assert buffer_content(ctx) == "\nNEXT"
  end

  test "Backspace restores a real space but not an end-of-line insertion" do
    ctx = start_editor("prefix \nNEXT")

    send_keys_sync(ctx, "6lRXY<BS><BS>")
    assert buffer_content(ctx) == "prefix \nNEXT"
    assert buffer_cursor(ctx) == {0, 6}
  end

  test "typing past a CRLF line end preserves both separator bytes" do
    ctx = start_editor("ab\r\nNEXT")

    send_keys_sync(ctx, "RXYZ<BS><BS><Esc>")
    assert buffer_content(ctx) == "Xb\r\nNEXT"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "ab\r\nNEXT"
  end

  test "Backspace does not remove text on another line after moving away from an append" do
    ctx = start_editor("ab\nNEXT")

    send_keys_sync(ctx, "RXYZ")
    send_key_sync(ctx, 57_353)
    send_keys_sync(ctx, "<BS><Esc>")

    assert buffer_content(ctx) == "XYZ\nNEXT"
  end

  test "overwriting after an arrow move starts a fresh restoration history" do
    ctx = start_editor("abcd")

    send_keys_sync(ctx, "RX")
    send_key_sync(ctx, 57_351)
    send_keys_sync(ctx, "Y<BS><BS><Esc>")

    assert buffer_content(ctx) == "Xbcd"
  end

  test "moving away and back does not revive previous restoration history" do
    ctx = start_editor("ab")

    send_keys_sync(ctx, "RX")
    send_key_sync(ctx, 57_350)
    send_key_sync(ctx, 57_351)
    send_keys_sync(ctx, "<BS><Esc>")

    assert buffer_content(ctx) == "Xb"
  end

  test "a blocked arrow move preserves restoration history at the same position" do
    ctx = start_editor("ab")

    send_keys_sync(ctx, "RX")
    send_key_sync(ctx, 57_352)
    send_keys_sync(ctx, "<BS><Esc>")

    assert buffer_content(ctx) == "ab"
  end

  test "Backspace ignores history from before a separate edit at the same cursor" do
    ctx = start_editor("ab\nNEXT")
    send_keys_sync(ctx, "RXYZ")

    assert :ok = Buffer.apply_edit(ctx.buffer, 0, 1, 0, 1, "Q")
    Buffer.move_to(ctx.buffer, {0, 3})
    send_keys_sync(ctx, "<BS><Esc>")

    assert buffer_content(ctx) == "XQZ\nNEXT"
  end

  test "Backspace ignores history after a non-keyboard cursor relocation" do
    ctx = start_editor("ab\nNEXT")
    send_keys_sync(ctx, "RXYZ")

    Buffer.move_to(ctx.buffer, {1, 2})
    send_keys_sync(ctx, "<BS><Esc>")

    assert buffer_content(ctx) == "XYZ\nNEXT"
  end
end
