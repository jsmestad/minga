defmodule MingaEditor.Renderer.RenderWindowTest do
  use ExUnit.Case, async: true

  alias MingaEditor.RenderPipeline.WindowIntent
  alias MingaEditor.Renderer.{RenderWindow, WindowCache}
  alias MingaEditor.Window

  test "cursor following reads the wheel gesture until an authoritative jump replaces it" do
    caret = {8, 2}
    moved = {8, 3}
    window = Window.new(1, self(), 24, 80, caret)

    detached =
      Enum.reduce(-1_040..-1_000//10, window, fn now, window ->
        Window.record_scroll_event(window, now, caret)
      end)

    frame = render_window(detached)
    refute RenderWindow.scroll_follow_cursor?(frame, moved, -800)
    assert RenderWindow.scroll_follow_cursor?(frame, moved, -799)
    refute RenderWindow.scroll_follow_cursor?(frame, caret, -799)

    jumped = Window.mark_authoritative_scroll(detached)
    assert RenderWindow.scroll_follow_cursor?(render_window(jumped), caret, -800)

    wheel = Window.record_scroll_event(jumped, -799, caret)
    refute RenderWindow.scroll_follow_cursor?(render_window(wheel), caret, -799)
  end

  defp render_window(window) do
    RenderWindow.materialize(window.id, WindowIntent.from_window(window, []), WindowCache.reset())
  end
end
