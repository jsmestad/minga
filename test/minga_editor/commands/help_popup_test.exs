defmodule MingaEditor.Commands.HelpPopupTest do
  @moduledoc false
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  test "another Help page reuses the split and close returns to the exact originating pane" do
    ctx = start_editor("first pane")
    send_ex_sync(ctx, "vsplit")
    send_ex_sync(ctx, "enew")
    send_keys_sync(ctx, "ione<CR>two<Esc>")
    origin = active_window_buffer(ctx)
    panes = window_count(ctx)
    {_, origin_col, origin_width, _} = origin_area = pane_area(ctx)
    origin_cursor = Minga.Buffer.cursor(origin)

    send_ex_sync(ctx, "checkhealth terminal")
    assert active_content(ctx) =~ "This is not a terminal."
    help = active_window_buffer(ctx)
    assert help != origin
    assert window_count(ctx) == panes + 1
    assert {_, ^origin_col, ^origin_width, _} = pane_area(ctx)

    send_keys_sync(ctx, "G<SPC>wk")
    assert active_window_buffer(ctx) == origin
    assert Minga.Buffer.cursor(origin) == origin_cursor

    send_ex_sync(ctx, "checkhealth")
    assert active_content(ctx) =~ "Health pages"
    assert active_window_buffer(ctx) == help
    assert window_count(ctx) == panes + 1
    assert Minga.Buffer.cursor(help) == {0, 0}

    send_keys_sync(ctx, "<SPC>bd")
    assert active_window_buffer(ctx) == origin
    assert window_count(ctx) == panes
    assert pane_area(ctx) == origin_area
    assert Minga.Buffer.cursor(origin) == origin_cursor
  end

  test "a pending motion and a visual selection keep their keys before Help closes" do
    ctx = start_editor("first pane")
    send_ex_sync(ctx, "checkhealth terminal")
    help = active_window_buffer(ctx)

    send_keys_sync(ctx, "fq")
    assert active_window_buffer(ctx) == help
    send_keys_sync(ctx, "2<Esc>")
    assert active_window_buffer(ctx) == help
    send_keys_sync(ctx, "v<Esc>")
    assert active_window_buffer(ctx) == help
    assert editor_mode(ctx) == :normal

    send_keys_sync(ctx, "<Esc>")
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_content(ctx) == "first pane"
  end

  test "q stops a recording before it closes Help" do
    ctx = start_editor("first pane")
    send_keys_sync(ctx, "qa")
    send_ex_sync(ctx, "checkhealth terminal")
    help = active_window_buffer(ctx)

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == help

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == ctx.buffer
  end

  defp pane_area(ctx) do
    state = editor_state(ctx)

    %{total: area} =
      state |> MingaEditor.Layout.get() |> MingaEditor.Layout.active_window_layout(state)

    area
  end
end
