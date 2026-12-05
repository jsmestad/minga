defmodule MingaEditor.ShiftLinesKeysTest do
  @moduledoc "Actual-path smoke for multiline `>` and `<` through key dispatch (#3499)."

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer.Process, as: BufferProcess

  setup do
    ctx = start_editor("a\nb\nc\nd\ne")
    BufferProcess.set_option(ctx.buffer, :indent_with, :spaces)
    BufferProcess.set_option(ctx.buffer, :tab_width, 2)
    %{ctx: ctx}
  end

  test "a counted >> shifts the counted lines, dot repeats it, and each undo reverts one shift",
       %{
         ctx: ctx
       } do
    send_keys_sync(ctx, "3>>")
    assert buffer_content(ctx) == "  a\n  b\n  c\nd\ne"

    send_keys_sync(ctx, "jj.")
    assert buffer_content(ctx) == "  a\n  b\n    c\n  d\n  e"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "  a\n  b\n  c\nd\ne"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "a\nb\nc\nd\ne"
  end

  test "a visual line selection shifts right and back left", %{ctx: ctx} do
    send_keys_sync(ctx, "jVj>")
    assert buffer_content(ctx) == "a\n  b\n  c\nd\ne"

    send_keys_sync(ctx, "ggjVj<")
    assert buffer_content(ctx) == "a\nb\nc\nd\ne"
  end

  test "dot repeats visual indentation, not an earlier deletion, with independent undo and redo" do
    ctx = start_editor("abc\ndef\nghi\njkl\nmno")
    BufferProcess.set_option(ctx.buffer, :indent_with, :spaces)
    BufferProcess.set_option(ctx.buffer, :tab_width, 2)

    send_keys_sync(ctx, "xVj>")
    assert buffer_content(ctx) == "  bc\n  def\nghi\njkl\nmno"

    send_keys_sync(ctx, "3G.")
    assert buffer_content(ctx) == "  bc\n  def\n  ghi\n  jkl\nmno"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "  bc\n  def\nghi\njkl\nmno"

    send_keys_sync(ctx, "<C-r>")
    assert buffer_content(ctx) == "  bc\n  def\n  ghi\n  jkl\nmno"

    send_keys_sync(ctx, "u")
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "bc\ndef\nghi\njkl\nmno"
  end

  test "a reversed character selection repeats dedent over the same number of lines" do
    ctx = start_editor("abc\r\n  é\r\n\t世界\r\n  x\r\n\ty\r\nz")
    BufferProcess.set_option(ctx.buffer, :tab_width, 2)

    send_keys_sync(ctx, "x3Gvk<")
    assert buffer_content(ctx) == "bc\r\né\r\n世界\r\n  x\r\n\ty\r\nz"

    send_keys_sync(ctx, "4G.")
    assert buffer_content(ctx) == "bc\r\né\r\n世界\r\nx\r\ny\r\nz"

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "bc\r\né\r\n世界\r\n  x\r\n\ty\r\nz"
  end

  test "visual shift repeat preserves its extent and clips to the remaining lines at EOF", %{
    ctx: ctx
  } do
    send_keys_sync(ctx, "Vjj>5G.")
    assert buffer_content(ctx) == "  a\n  b\n  c\nd\n  e"

    send_keys_sync(ctx, "u4G1.")
    assert buffer_content(ctx) == "  a\n  b\n  c\n  d\n  e"
  end

  test "recording a macro containing dot replays a visual shift exactly once" do
    ctx = start_editor("abc\ndef\nghi\njkl\nmno\npqr")
    BufferProcess.set_option(ctx.buffer, :indent_with, :spaces)
    BufferProcess.set_option(ctx.buffer, :tab_width, 2)

    send_keys_sync(ctx, "Vj>3Gqa.q5G@a")
    assert buffer_content(ctx) == "  abc\n  def\n  ghi\n  jkl\n  mno\n  pqr"

    # The macro stores a literal dot, so it repeats the newly recorded
    # deletion instead of remembering the earlier visual shift.
    send_keys_sync(ctx, "gg0x6G0@a")
    assert buffer_content(ctx) == " abc\n  def\n  ghi\n  jkl\n  mno\n pqr"
  end
end
