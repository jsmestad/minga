defmodule MingaEditor.Commands.WindowCloseKeysTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  @content "abcdef\nghijkl\nmnopqr"

  for close <- ["<Space>wd", ":close<CR>"] do
    @tag :tmp_dir
    test "#{close} returns to the nested sibling and edits its buffer, not the left pane", %{
      tmp_dir: dir
    } do
      ctx = start_editor("LEFT-one\nLEFT-two", width: 120, height: 40)
      left = active_window_id(ctx)
      send_keys_sync(ctx, "<Space>wv<Space>wl")
      top = active_window_id(ctx)
      top_buffer = open_file(ctx, dir, "top.txt", "TOP-one\nTOP-two")
      send_keys_sync(ctx, "j2l<Space>ws<Space>wj")
      bottom = active_window_id(ctx)
      bottom_buffer = open_file(ctx, dir, "bottom.txt", "BOTTOM-one\nBOTTOM-two")
      send_keys_sync(ctx, "j3l<Space>wk")
      assert active_window_id(ctx) == top
      assert Minga.Buffer.cursor(top_buffer) == {1, 2}

      send_keys_sync(ctx, unquote(close))
      assert window_count(ctx) == 2
      assert active_window_id(ctx) == bottom
      assert active_window_buffer(ctx) == bottom_buffer
      assert active_buffer(ctx) == bottom_buffer
      assert Minga.Buffer.cursor(bottom_buffer) == {1, 3}
      send_keys_sync(ctx, "iZ<Esc>")
      assert active_content(ctx) == "BOTTOM-one\nBOTZTOM-two"
      assert buffer_content(ctx) == "LEFT-one\nLEFT-two"
      assert Minga.Buffer.content(top_buffer) == "TOP-one\nTOP-two"
      send_keys_sync(ctx, "<Space>wh")
      assert active_window_id(ctx) == left
    end

    test "#{close} restores the other pane's cursor when both show the same buffer" do
      ctx = start_editor(@content)
      survivor = active_window_id(ctx)
      send_keys_sync(ctx, "j2l<Space>wv<Space>wlgg4l")
      refute active_window_id(ctx) == survivor
      assert buffer_cursor(ctx) == {0, 4}

      send_keys_sync(ctx, unquote(close))
      assert window_count(ctx) == 1
      assert active_window_id(ctx) == survivor
      assert buffer_cursor(ctx) == {1, 2}
      send_keys_sync(ctx, "iZ<Esc>")
      assert buffer_content(ctx) == "abcdef\nghZijkl\nmnopqr"
    end

    test "#{close} cannot remove the last window or disturb its editing position" do
      ctx = start_editor(@content)
      survivor = active_window_id(ctx)
      send_keys_sync(ctx, "j2l")
      send_keys_sync(ctx, unquote(close))
      assert window_count(ctx) == 1
      assert active_window_id(ctx) == survivor
      assert buffer_cursor(ctx) == {1, 2}
      send_keys_sync(ctx, "iZ<Esc>")
      assert buffer_content(ctx) == "abcdef\nghZijkl\nmnopqr"
    end
  end

  defp open_file(ctx, dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    assert :ok = MingaEditor.open_file(ctx.editor, path)
    active_buffer(ctx)
  end
end
