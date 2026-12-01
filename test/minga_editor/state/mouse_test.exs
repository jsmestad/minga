defmodule MingaEditor.State.MouseTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State.Mouse
  alias MingaEditor.WindowTree

  test "default state uses tagged idle concerns" do
    assert %Mouse{} == %Mouse{drag: :idle, resize: :idle, clicks: :idle, hover: :idle}
  end

  describe "drag transitions" do
    test "start_drag/3 stores tagged active drag and stop_drag/1 clears it" do
      mouse = %Mouse{} |> Mouse.start_drag({5, 10}, 7)

      assert mouse.drag ==
               {:active, %{anchor: {5, 10}, origin_window: 7, source: :legacy, click_count: 1}}

      assert Mouse.dragging?(mouse)
      assert Mouse.active_drag(mouse) == {:active, {5, 10}, 7, 1}

      mouse = Mouse.stop_drag(mouse)

      assert mouse.drag == :idle
      refute Mouse.dragging?(mouse)
      assert Mouse.active_drag(mouse) == :idle
    end

    test "start_text_drag/5 binds the gesture to its buffer source version" do
      mouse = Mouse.start_text_drag(%Mouse{}, {2, 3}, 7, self(), 11)

      assert Mouse.active_text_drag(mouse) == {:active, {2, 3}, 7, self(), 11, 1}
      assert Mouse.active_drag(mouse) == {:active, {2, 3}, 7, 1}
    end

    test "start_drag/2 preserves recorded native double-click count" do
      mouse =
        %Mouse{}
        |> Mouse.record_press(5, 10, 2)
        |> Mouse.start_drag({5, 10})

      assert Mouse.active_drag(mouse) == {:active, {5, 10}, nil, 2}
    end
  end

  describe "resize transitions" do
    test "start_resize/2, update_resize/2, and stop_resize/1 use tagged resize state" do
      tree = {:split, :vertical, {:leaf, 1}, {:leaf, 2}, 20}
      screen = {0, 0, 40, 20}
      assert {:ok, target} = WindowTree.separator_at(tree, screen, 5, 20)
      assert {:ok, _tree, next_target} = WindowTree.resize_at(tree, screen, target, 5, 25)

      mouse = %Mouse{} |> Mouse.start_resize(target)

      assert mouse.resize == {:active, target}
      assert Mouse.resizing?(mouse)

      mouse = Mouse.update_resize(mouse, next_target)

      assert mouse.resize == {:active, next_target}

      mouse = Mouse.stop_resize(mouse)

      assert mouse.resize == :idle
      refute Mouse.resizing?(mouse)
    end
  end

  describe "text click history" do
    test "same row offsets in different windows remain separate clicks" do
      mouse = Mouse.record_text_press_at(%Mouse{}, 1, self(), 7, 44, 3, 1, 100)
      assert Mouse.click_count(mouse) == 1

      mouse = Mouse.record_text_press_at(mouse, 2, self(), 7, 44, 3, 1, 120)
      assert Mouse.click_count(mouse) == 1
    end

    test "a new source version resets timing-derived click history" do
      mouse = Mouse.record_text_press_at(%Mouse{}, 1, self(), 7, 44, 3, 1, 100)
      mouse = Mouse.record_text_press_at(mouse, 1, self(), 8, 44, 3, 1, 120)

      assert Mouse.click_count(mouse) == 1
    end
  end

  test "a buffer control activates once for a terminal or native click series" do
    assert {:first, mouse} = Mouse.press_buffer_control(%Mouse{}, 1, self(), :reject, 1, 100)
    assert {:repeat, mouse} = Mouse.press_buffer_control(mouse, 1, self(), :reject, 1, 120)
    assert {:repeat, _mouse} = Mouse.press_buffer_control(mouse, 1, self(), :reject, 2, 140)
    assert {:first, _mouse} = Mouse.press_buffer_control(mouse, 1, self(), :keep, 1, 140)
    assert {:first, _mouse} = Mouse.press_buffer_control(mouse, 2, self(), :reject, 1, 140)

    later = 121 + Mouse.double_click_ms()
    assert {:first, _mouse} = Mouse.press_buffer_control(mouse, 1, self(), :reject, 1, later)
  end

  describe "fold capsule click series" do
    test "a single press on the capsule is the first of its series" do
      assert {:first, _mouse} = Mouse.press_fold_capsule(%Mouse{}, 1, self(), 4, 1, 100)
    end

    test "a native double or triple click on the capsule is a repeat, even with no capsule press before it" do
      for count <- [2, 3] do
        assert {:repeat, _mouse} = Mouse.press_fold_capsule(%Mouse{}, 1, self(), 4, count, 100)
      end
    end

    test "a BEAM-timed repeat on the capsule is a repeat within the interval and a new series after it" do
      {:first, mouse} = Mouse.press_fold_capsule(%Mouse{}, 1, self(), 4, 1, 100)

      assert {:repeat, _mouse} =
               Mouse.press_fold_capsule(mouse, 1, self(), 4, 1, 100 + Mouse.double_click_ms())

      assert {:first, _mouse} =
               Mouse.press_fold_capsule(mouse, 1, self(), 4, 1, 101 + Mouse.double_click_ms())
    end

    test "the header's text continues the series: native counts at any delay, count 1 within the interval" do
      {:first, mouse} = Mouse.press_fold_capsule(%Mouse{}, 1, self(), 4, 1, 100)

      assert {:repeat, _mouse} = Mouse.continue_fold_capsule_series(mouse, 1, self(), 4, 2, 5_000)
      assert {:repeat, _mouse} = Mouse.continue_fold_capsule_series(mouse, 1, self(), 4, 1, 300)
      assert :new_press = Mouse.continue_fold_capsule_series(mouse, 1, self(), 4, 1, 600)
    end

    test "every repeat restarts the interval, so a slow triple click stays one series" do
      {:first, mouse} = Mouse.press_fold_capsule(%Mouse{}, 1, self(), 4, 1, 100)
      {:repeat, mouse} = Mouse.continue_fold_capsule_series(mouse, 1, self(), 4, 1, 450)

      assert {:repeat, _mouse} = Mouse.continue_fold_capsule_series(mouse, 1, self(), 4, 1, 800)
    end

    test "a press on another line, window or buffer starts its own series" do
      {:first, mouse} = Mouse.press_fold_capsule(%Mouse{}, 1, self(), 4, 1, 100)
      other_buffer = spawn(fn -> :ok end)

      assert :new_press = Mouse.continue_fold_capsule_series(mouse, 1, self(), 5, 2, 120)
      assert :new_press = Mouse.continue_fold_capsule_series(mouse, 2, self(), 4, 2, 120)
      assert :new_press = Mouse.continue_fold_capsule_series(mouse, 1, other_buffer, 4, 2, 120)
      assert {:first, _mouse} = Mouse.press_fold_capsule(mouse, 1, self(), 5, 1, 120)
    end

    test "only a capsule press starts a series the header's text can continue" do
      mouse = Mouse.record_text_press_at(%Mouse{}, 1, self(), 7, 44, 3, 1, 100)

      assert :new_press = Mouse.continue_fold_capsule_series(mouse, 1, self(), 4, 2, 120)
    end
  end

  describe "hover transitions" do
    test "prepare_hover/4 stores position and returns workflow scheduling decision" do
      old_timer = Process.send_after(self(), :old_hover, 10_000)
      mouse = %Mouse{hover: {:active, {1, 2}, old_timer}}

      {headless_mouse, returned_timer, schedule?} =
        Mouse.prepare_hover(mouse, 5, 10, backend: :headless)

      assert headless_mouse.hover == {:active, {5, 10}, nil}
      assert returned_timer == old_timer
      refute schedule?

      {_gui_mouse, _returned_timer, schedule?} = Mouse.prepare_hover(mouse, 6, 11, backend: :tui)
      assert schedule?
      Process.cancel_timer(old_timer)
    end

    test "accept_hover_timer/2 and prepare_clear_hover/1 preserve timer ownership" do
      timer = Process.send_after(self(), :hover, 10_000)

      mouse =
        %Mouse{}
        |> Mouse.set_hover(5, 10)
        |> Mouse.accept_hover_timer(timer)

      assert mouse.hover == {:active, {5, 10}, timer}

      {mouse, returned_timer} = Mouse.prepare_clear_hover(mouse)

      assert mouse.hover == :idle
      assert returned_timer == timer
      Process.cancel_timer(timer)
    end

    test "only the latest dwell can trigger hover, and it can trigger only once" do
      old = make_ref()
      current = make_ref()
      mouse = %Mouse{} |> Mouse.set_hover(5, 10) |> Mouse.accept_hover_timer(old)
      {moved, ^old, true} = Mouse.prepare_hover(mouse, 6, 11, backend: :tui)
      armed = Mouse.accept_hover_timer(moved, current)

      assert Mouse.dwell_elapsed(armed, old) == :stale
      assert {:ready, elapsed} = Mouse.dwell_elapsed(armed, current)
      assert Mouse.hover_position(elapsed) == {6, 11}
      assert Mouse.dwell_elapsed(elapsed, current) == :stale
      assert Mouse.dwell_elapsed(Mouse.clear_hover(armed), current) == :stale
    end

    test "hover_position/1 returns active position only" do
      assert Mouse.hover_position(%Mouse{}) == nil
      assert %Mouse{} |> Mouse.set_hover(5, 10) |> Mouse.hover_position() == {5, 10}
    end
  end
end
