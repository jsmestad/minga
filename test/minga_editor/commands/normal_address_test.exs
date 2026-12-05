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
end
