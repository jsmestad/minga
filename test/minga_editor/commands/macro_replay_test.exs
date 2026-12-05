defmodule MingaEditor.Commands.MacroReplayTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  @content "alpha\nbravo\ncharlie"

  test "a recorded macro stops when its next motion cannot move" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "qaj0xquG0@a")

    assert buffer_content(ctx) == @content
    assert buffer_cursor(ctx) == {2, 0}

    send_keys_sync(ctx, "x")
    assert buffer_content(ctx) == "alpha\nbravo\nharlie"
  end

  test "counted replay preserves successful edits and stops at the boundary" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "qaj0xqugg4@a")

    assert buffer_content(ctx) == "alpha\nravo\nharlie"
    assert buffer_cursor(ctx) == {2, 0}

    send_keys_sync(ctx, "gg@a")
    assert buffer_content(ctx) == "alpha\navo\nharlie"
  end

  test "insert escape at the first column does not abort a following normal motion" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "qaiZ<BS><Esc>j0xq")
    assert buffer_content(ctx) == "alpha\nravo\ncharlie"

    send_keys_sync(ctx, "gg0@a")
    assert buffer_content(ctx) == "alpha\navo\ncharlie"
  end
end
