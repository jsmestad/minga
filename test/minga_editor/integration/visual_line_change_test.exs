defmodule MingaEditor.Integration.VisualLineChangeTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  for {source, keys, expected} <- [
        {"first\nsecond\nthird\nfourth", "jVjcNEW<Esc>", "first\nNEW\nfourth"},
        {"first\nsecond\nthird\nfourth", "jjVkcNEW<Esc>", "first\nNEW\nfourth"},
        {"first\nsecond\nthird", "jVjcNEW<Esc>", "first\nNEW"},
        {"first\nsecond", "VjcNEW<Esc>", "NEW"},
        {"first\nsecond\nthird", "jVcNEW<Esc>", "first\nNEW\nthird"},
        {"first\r\nsecond\r\nthird\r\n", "jVcNEW<Esc>", "first\r\nNEW\r\nthird\r\n"},
        {"first\r\nsecond\r\nthird\r\nfourth\r\n", "jVjcNEW<Esc>", "first\r\nNEW\r\nfourth\r\n"},
        {"first\nsecond\nthird\n", "jVjcNEW<Esc>", "first\nNEW\n"},
        {"first\nsecond\n", "VjcNEW<Esc>", "NEW\n"},
        {"first\r\nsecond\r\n", "VjcNEW<Esc>", "NEW\r\n"},
        {"first\r\nsecond\r\nthird\r\n", "jVjcNEW<Esc>", "first\r\nNEW\r\n"},
        {"first\r\nsecond\r\nthird\nfourth\r\n", "jVjcNEW<Esc>", "first\r\nNEW\nfourth\r\n"},
        {"first\nsecond\nthird\r\nfourth\n", "jVjcNEW<Esc>", "first\nNEW\r\nfourth\n"},
        {"first\n\nthird\n", "jVcNEW<Esc>", "first\nNEW\nthird\n"},
        {"first\r\nsecond\r\nthird\r\n", "jccNEW<Esc>", "first\r\nNEW\r\nthird\r\n"},
        {"first\nsecond\nthird\n", "j2ccNEW<Esc>", "first\nNEW\n"},
        {"first\nsecond\n", "VGcNEW<Esc>", "NEW\n"},
        {"first\r\nsecond\r\n", "VGcNEW<Esc>", "NEW\r\n"}
      ] do
    test "#{keys} changes only the selected lines in #{inspect(source)}" do
      ctx = start_editor(unquote(source))
      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == unquote(expected)
    end
  end

  test "linewise change starts at column zero and is undone and redone together with replacement" do
    source = "first\r\nsecond\r\nthird\r\n"
    ctx = start_editor(source)
    send_keys_sync(ctx, "jlVjc")
    assert buffer_content(ctx) == "first\r\n\r\n"
    assert buffer_cursor(ctx) == {1, 0}
    assert editor_mode(ctx) == :insert

    send_keys_sync(ctx, "NEW<Esc>")
    assert buffer_content(ctx) == "first\r\nNEW\r\n"
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == source
    send_keys_sync(ctx, "<C-r>")
    assert buffer_content(ctx) == "first\r\nNEW\r\n"
  end
end
