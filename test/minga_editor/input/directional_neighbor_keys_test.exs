defmodule MingaEditor.Input.DirectionalNeighborKeysTest do
  use Minga.Test.EditorCase, async: true

  test "leader motions cross the adjacent edge, not a narrower diagonal pane" do
    ctx = start_editor("hello", width: 200, height: 24, shell: :traditional)
    upper_left = active_window_id(ctx)

    send_keys_sync(ctx, "<SPC>wv<SPC>wl")
    upper_right = active_window_id(ctx)
    refute upper_left == upper_right

    send_keys_sync(ctx, "<SPC>ws<SPC>wj")
    lower_middle = active_window_id(ctx)
    refute upper_right == lower_middle

    send_keys_sync(ctx, "<SPC>wv<SPC>wl")
    lower_right = active_window_id(ctx)
    refute lower_middle == lower_right

    send_keys_sync(ctx, "<SPC>wh<SPC>wh")
    assert active_window_id(ctx) == upper_left

    send_keys_sync(ctx, "<SPC>ws<SPC>wj")
    lower_left = active_window_id(ctx)
    refute upper_left == lower_left
    assert window_count(ctx) == 5

    send_keys_sync(ctx, "<SPC>wk")
    assert active_window_id(ctx) == upper_left

    # The lower-middle window has a closer center, but it is entirely below
    # the upper-left window. Only the upper-right window shares this edge.
    send_keys_sync(ctx, "<SPC>wl")
    assert active_window_id(ctx) == upper_right
    send_keys_sync(ctx, "<SPC>wl")
    assert active_window_id(ctx) == upper_right
    send_keys_sync(ctx, "<SPC>wh")
    assert active_window_id(ctx) == upper_left

    send_keys_sync(ctx, "<SPC>wj<SPC>wl")
    assert active_window_id(ctx) == lower_middle
    send_keys_sync(ctx, "<SPC>wl")
    assert active_window_id(ctx) == lower_right
    send_keys_sync(ctx, "<SPC>wh")
    assert active_window_id(ctx) == lower_middle
    send_keys_sync(ctx, "<SPC>wh")
    assert active_window_id(ctx) == lower_left
    send_keys_sync(ctx, "<SPC>wk")
    assert active_window_id(ctx) == upper_left
  end
end
