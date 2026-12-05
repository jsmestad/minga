defmodule MingaEditor.Commands.NormalAddressTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  test "unaddressed normal edits at the cursor, whereas explicit line addresses start at column zero" do
    ctx = start_editor("alpha\nbravo\ngamma")
    send_keys_sync(ctx, "jll:normal rX<CR>")
    assert buffer_content(ctx) == "alpha\nbrXvo\ngamma"

    send_keys_sync(ctx, ":.normal rY<CR>")
    assert buffer_content(ctx) == "alpha\nYrXvo\ngamma"

    send_keys_sync(ctx, ":%norm rZ<CR>")
    assert buffer_content(ctx) == "Zlpha\nZrXvo\nZamma"
  end

  test "a global delete with unaddressed norm never deletes neighboring nonmatches" do
    ctx = start_editor("keep first\ndrop\nkeep middle\ndrop\nkeep last")
    send_keys_sync(ctx, ":g/^drop$/norm dd<CR>")
    assert buffer_content(ctx) == "keep first\nkeep middle\nkeep last"
  end

  test "an incomplete delete cannot borrow its motion from another row or the next keyboard event" do
    ctx = start_editor("alpha\nbravo\ngamma\ndelta")
    send_keys_sync(ctx, ":1,3normal d<CR>j")
    assert buffer_content(ctx) == "alpha\nbravo\ngamma\ndelta"
    assert buffer_cursor(ctx) == {3, 0}
  end

  test "each append ends before the next addressed row and before a real key" do
    ctx = start_editor("alpha\nbravo\ngamma\ndelta")
    send_keys_sync(ctx, ":1,3normal A!<CR>0")
    assert buffer_content(ctx) == "alpha!\nbravo!\ngamma!\ndelta"
    assert buffer_cursor(ctx) == {2, 0}
    assert editor_mode(ctx) == :normal
  end

  test "an incomplete count is discarded without cancelling a completed Visual selection" do
    ctx = start_editor("alpha\nbravo")
    send_keys_sync(ctx, ":normal 3<CR>x")
    assert buffer_content(ctx) == "lpha\nbravo"

    send_keys_sync(ctx, ":normal vl<CR>d")
    assert buffer_content(ctx) == "ha\nbravo"
  end

  test "an unfinished Visual g prefix cannot turn the user's change key into a comment" do
    ctx = start_editor("alpha bravo")
    send_keys_sync(ctx, ":normal vlg<CR>cX<Esc>")
    assert buffer_content(ctx) == "Xpha bravo"
  end

  test "an unfinished Visual inner prefix cannot turn the next word motion into a text object" do
    ctx = start_editor("alpha bravo")
    send_keys_sync(ctx, ":normal vi<CR>wd")
    assert buffer_content(ctx) == "ravo"
  end
end
