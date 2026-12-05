defmodule MingaEditor.SharedSplitCursorTest do
  use Minga.Test.EditorCase, async: true

  @content "first line\nbefore anchor\nanchor distinct\nafter anchor\nlast line"

  test "line edits in one split leave the other split on its own text and column" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "jj07l:vsplit<CR>")
    assert buffer_cursor(ctx) == {2, 7}

    send_keys_sync(ctx, "ggiinserted<CR><Esc>")
    assert buffer_cursor(ctx) == {1, 0}

    send_keys_sync(ctx, "<Space>wl")
    assert cursor_text(ctx) == {"anchor distinct", 7}

    send_keys_sync(ctx, "<Space>whggdd<Space>wl")
    assert cursor_text(ctx) == {"anchor distinct", 7}
    assert buffer_content(ctx) == @content
  end

  test "a queued focus change uses the edited text before the buffer event reaches the editor" do
    ctx = start_editor(@content)
    send_keys_sync(ctx, "jj07l:vsplit<CR>gg")

    # Queue the delete, the focus change, a replacement at the restored cursor, and a
    # switch back before the editor can receive the delete's buffer-change event.
    queue_keys(ctx, ~c"dd wlrD wh")

    assert buffer_content(ctx) == "before anchor\nanchor Distinct\nafter anchor\nlast line"

    send_keys_sync(ctx, "<Space>wl")
    assert cursor_text(ctx) == {"anchor Distinct", 7}
  end

  test "whole-line insertion preserves the parked line, unlike splitting it with Enter" do
    for {edit, inserted, expected} <- [
          {"O<Esc>", "", {"anchor distinct", 7}},
          {"kyyjP", "before anchor", {"anchor distinct", 7}},
          {"0i<CR><Esc>", "", {"", 0}}
        ] do
      ctx = start_editor(@content)
      send_keys_sync(ctx, "jj07l:vsplit<CR>#{edit}<Space>wl")

      assert buffer_content(ctx) ==
               String.replace(@content, "\nanchor distinct", "\n#{inserted}\nanchor distinct")

      assert cursor_text(ctx) == expected, "after #{edit}"
    end
  end

  test "undoing and redoing large line edits preserves a parked line with a shared UTF-8 prefix" do
    removed = String.duplicate("    é" <> String.duplicate("x", 8_192) <> "\n", 32)
    remaining = "    èanchor distinct\nafter anchor\nlast line"
    ctx = start_editor(removed <> remaining, rendering: :disabled)
    send_keys_sync(ctx, "33G06l:vsplit<CR>gg32dd<Space>wl")
    assert buffer_content(ctx) == remaining
    assert cursor_text(ctx) == {"    èanchor distinct", 7}

    send_keys_sync(ctx, "<Space>wh")
    queue_keys(ctx, ~c"u wl")
    assert buffer_content(ctx) == removed <> remaining
    assert cursor_text(ctx) == {"    èanchor distinct", 7}

    send_keys_sync(ctx, "<Space>wh<C-r><Space>wl")
    assert buffer_content(ctx) == remaining
    assert cursor_text(ctx) == {"    èanchor distinct", 7}
  end

  defp queue_keys(ctx, keys) do
    :ok = :sys.suspend(ctx.editor)

    try do
      for key <- keys, do: send(ctx.editor, {:minga_input, {:key_press, key, 0}})
    after
      :ok = :sys.resume(ctx.editor)
    end

    send_keys_sync(ctx, "")
  end

  defp cursor_text(ctx) do
    {line, col} = buffer_cursor(ctx)
    {Enum.at(String.split(buffer_content(ctx), "\n"), line), col}
  end
end
