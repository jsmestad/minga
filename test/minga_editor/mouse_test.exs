defmodule MingaEditor.MouseTest do
  @moduledoc """
  Focused mouse behavior tests at the `MingaEditor.Mouse` boundary.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.Decorations
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Mode.VisualState
  alias MingaEditor.Commands.Movement
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Layout
  alias MingaEditor.Mouse
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Startup
  alias MingaEditor.State.Windows
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Mouse, as: MouseState
  alias MingaEditor.Viewport
  alias MingaEditor.WindowTree

  @shift 0x01
  @ctrl 0x02
  @super 0x08

  test "trackpad advances and reverses inside the only logical line without moving the cursor" do
    {state, buffer} = start_mouse_state(String.duplicate("x", 256), width: 26, height: 8)
    state = native_gui_state(state)
    assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
    assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)
    win_id = state.workspace.windows.active

    state = Mouse.handle_scroll_batch(state, win_id, 1, :down)
    assert %{top: 0, visual_row_offset: 1} = window_viewport(state, win_id)

    state = Mouse.handle_scroll_batch(state, win_id, 100, :down)
    assert %{top: 0, visual_row_offset: bottom} = window_viewport(state, win_id)
    assert bottom > 1
    assert %{pinned: true} = Map.fetch!(state.workspace.windows.map, win_id)

    state = Mouse.handle_scroll_batch(state, win_id, -1, :up)
    assert %{top: 0, visual_row_offset: offset} = window_viewport(state, win_id)
    assert offset == bottom - 1
    assert BufferProcess.cursor(buffer) == {0, 0}
  end

  test "horizontal wheel and pan intent leave the caret in place and ignore wrap" do
    {state, buffer} = start_mouse_state(String.duplicate("x", 80), width: 24, height: 8)
    state = native_gui_state(state)
    win_id = state.workspace.windows.active
    assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
    state = with_pan_limit(state, win_id, 5)

    state = mouse(state, 0, 0, :wheel_right, :press)
    assert %{left: 1, top: 0} = window_viewport(state, win_id)
    state = Mouse.handle_horizontal_pan(state, win_id, 4, 1)
    assert %{left: 5, top: 0} = window_viewport(state, win_id)

    assert %{left: 5, top: 0} =
             state |> Mouse.handle_horizontal_pan(win_id, 1, 2) |> window_viewport(win_id)

    state = Mouse.handle_horizontal_pan(state, win_id, -10, 3)
    assert %{left: 0, top: 0} = window_viewport(state, win_id)
    assert BufferProcess.cursor(buffer) == {0, 0}

    assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
    assert Mouse.handle_horizontal_pan(state, win_id, 12, 4) == state
    assert mouse(state, 0, 0, :wheel_right, :press) == state
  end

  test "horizontal pan targets the named split without changing focus" do
    {state, buffer} = start_mouse_state(String.duplicate("x", 160), width: 80, height: 12)
    assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
    state = Movement.execute(state, :split_vertical)
    active = state.workspace.windows.active
    [target] = Map.keys(state.workspace.windows.map) -- [active]
    state = with_pan_limit(state, target, 8)

    state = Mouse.handle_horizontal_pan(state, target, 7, 1)
    assert state.workspace.windows.active == active
    assert %{left: 0, top: 0} = window_viewport(state, active)
    assert %{left: 7, top: 0} = window_viewport(state, target)
    assert BufferProcess.cursor(buffer) == {0, 0}
  end

  describe "resident window scroll intent (#2661)" do
    test "handle_scroll_batch records the committed top as the free-scroll echo top" do
      {state, _buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active
      state = mark_resident(state, win_id)

      state = Mouse.handle_scroll_batch(state, win_id, 3, :down)

      window = Map.fetch!(state.workspace.windows.map, win_id)
      assert window.scroll_echo_anchor == Viewport.scroll_anchor(window.viewport)
    end

    test "H resolves against the reported top after a scroll report (ordered channel, AC2)" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active

      state = Mouse.handle_scroll_batch(state, win_id, 10, :down)
      state = Movement.execute(state, {:move_to_screen, :top})

      {cursor_line, _col} = BufferProcess.cursor(buffer)
      assert cursor_line == window_viewport(state, win_id).top
      assert cursor_line == 10
    end

    test "M and L resolve against the reported top after a scroll report (ordered channel, AC2)" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active

      state = Mouse.handle_scroll_batch(state, win_id, 10, :down)
      vp = window_viewport(state, win_id)
      visible_rows = Viewport.content_rows(vp)

      state = Movement.execute(state, {:move_to_screen, :middle})
      {middle_line, _col} = BufferProcess.cursor(buffer)
      assert middle_line == 10 + div(visible_rows, 2)

      Movement.execute(state, {:move_to_screen, :bottom})
      {bottom_line, _col} = BufferProcess.cursor(buffer)
      assert bottom_line == 10 + visible_rows - 1
    end
  end

  describe "active-window discrete wheel scroll (#2671)" do
    test "a resident GUI window free-scrolls via apply_scroll_intent, marking the echo top" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active
      state = mark_resident(state, win_id)
      state = set_window_top(state, win_id, 40)
      BufferProcess.move_to(buffer, {50, 0})

      state = mouse(state, 0, 0, :wheel_down, :press)

      window = Map.fetch!(state.workspace.windows.map, win_id)
      # apply_scroll_intent marks the committed top as a free-scroll echo; the
      # viewport-only path never touches the scroll echo.
      assert window.scroll_echo_anchor == Viewport.scroll_anchor(window.viewport)
      assert BufferProcess.cursor(buffer) == {50, 0}
    end

    test "a resident GUI window never moves the cursor no matter how far the wheel scrolls (#2684)" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active
      state = mark_resident(state, win_id)
      state = set_window_top(state, win_id, 40)
      BufferProcess.move_to(buffer, {50, 0})

      state = Enum.reduce(1..20, state, fn _, acc -> mouse(acc, 0, 0, :wheel_down, :press) end)

      window = Map.fetch!(state.workspace.windows.map, win_id)
      new_top = window.viewport.top
      # The viewport scrolled well past the cursor line, yet the cursor is unchanged
      # and every committed top stayed a free-scroll echo.
      assert new_top > 50
      assert BufferProcess.cursor(buffer) == {50, 0}
      assert window.scroll_echo_anchor == {new_top, 0, 0}
    end

    test "a resident GUI window scrolls up through apply_scroll_intent as well" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active
      state = mark_resident(state, win_id)
      state = set_window_top(state, win_id, 40)
      BufferProcess.move_to(buffer, {50, 0})

      state = mouse(state, 0, 0, :wheel_up, :press)

      window = Map.fetch!(state.workspace.windows.map, win_id)
      assert window.scroll_echo_anchor == Viewport.scroll_anchor(window.viewport)
      assert window.viewport.top == 39
      assert BufferProcess.cursor(buffer) == {50, 0}
    end

    test "the TUI keeps unwrapped viewport-only wheel behavior" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
      win_id = state.workspace.windows.active
      # Resident, but a non-GUI frontend: the shared clause must NOT free-scroll.
      state = mark_resident(state, win_id)
      state = set_window_top(state, win_id, 40)
      BufferProcess.move_to(buffer, {50, 0})

      before_top = window_viewport(state, win_id).top
      state = mouse(state, 0, 0, :wheel_down, :press)

      window = Map.fetch!(state.workspace.windows.map, win_id)
      assert window.scroll_echo_anchor == nil
      assert BufferProcess.cursor(buffer) == {50, 0}
      assert window.viewport.top > before_top
    end

    test "an eligible GUI window uses semantic free-scroll without renderer residence state" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active
      state = set_window_top(state, win_id, 40)
      BufferProcess.move_to(buffer, {50, 0})

      before_top = window_viewport(state, win_id).top
      state = mouse(state, 0, 0, :wheel_down, :press)

      window = Map.fetch!(state.workspace.windows.map, win_id)
      assert window.scroll_echo_anchor == Viewport.scroll_anchor(window.viewport)
      assert BufferProcess.cursor(buffer) == {50, 0}
      assert window.viewport.top > before_top
    end
  end

  describe "scrollbar thumb-drag commit (:scroll_to_line, #2665)" do
    test "echo-marks the committed top so the drag's own commit does not bump scroll_seq" do
      {state, _buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active
      state = mark_resident(state, win_id)

      generation = state.workspace.windows.map[win_id].accessibility_generation
      state = GuiActionHandler.dispatch(state, {:scroll_to_line, win_id, generation, 30})

      window = Map.fetch!(state.workspace.windows.map, win_id)
      # The committed top is recorded as a free-scroll echo, exactly like the wheel
      # path, so settle_scroll_seq/1 treats it as an echo and never bumps scroll_seq.
      assert window.viewport.top == 30
      assert window.scroll_echo_anchor == {30, 0, 0}
    end

    test "never moves the cursor even when the target scrolls it off-screen (#2691)" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active
      BufferProcess.move_to(buffer, {50, 0})

      generation = state.workspace.windows.map[win_id].accessibility_generation
      state = GuiActionHandler.dispatch(state, {:scroll_to_line, win_id, generation, 0})

      window = Map.fetch!(state.workspace.windows.map, win_id)
      # Thumb drag is VSCode-style viewport-only: the cursor stays put and
      # scroll_detach_cursor is armed so cursor-follow will not re-anchor the view.
      # Without the detach the viewport would snap back toward the cursor (line 50);
      # it must stay on the dragged top instead.
      assert window.viewport.top == 0
      assert BufferProcess.cursor(buffer) == {50, 0}
      assert window.scroll_detach_cursor == {50, 0}
      assert window.scroll_echo_anchor == Viewport.scroll_anchor(window.viewport)
    end

    test "commits the exact dragged top so the frontend offset reconciles to zero" do
      {state, _buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      state = native_gui_state(state)
      win_id = state.workspace.windows.active
      state = mark_resident(state, win_id)
      state = set_window_top(state, win_id, 10)

      generation = state.workspace.windows.map[win_id].accessibility_generation
      state = GuiActionHandler.dispatch(state, {:scroll_to_line, win_id, generation, 72})

      window = Map.fetch!(state.workspace.windows.map, win_id)
      # The committed anchor lands exactly on the requested line so the frontend's
      # local presentation offset (target - anchorTop) drains to zero on grid.
      assert window.viewport.top == 72
      assert window.scroll_echo_anchor == {72, 0, 0}
    end
  end

  describe "click-to-position" do
    test "left click moves the cursor to the clicked buffer position" do
      {state, buffer} = start_mouse_state("hello\nworld\nfoo bar baz")
      {row, col} = buffer_screen_pos(state, 1, 3)

      state = mouse(state, row, col, :left, :press)
      mouse(state, row, col, :left, :release)

      assert BufferProcess.cursor(buffer) == {1, 3}
    end

    test "clicking chrome or virtual rows leaves the cursor alone" do
      {state, buffer} = start_mouse_state("hello\nworld")
      original_cursor = BufferProcess.cursor(buffer)

      state = mouse(state, 8, 5, :left, :press)
      state = mouse(state, 9, 5, :left, :press)
      mouse(state, 5, 0, :left, :press)

      assert BufferProcess.cursor(buffer) == original_cursor
    end

    test "right click inside an active selection preserves it, outside clears it" do
      {state, buffer} = start_mouse_state("hello world\nsecond line")
      {inside_row, inside_col} = buffer_screen_pos(state, 0, 2)
      {outside_row, outside_col} = buffer_screen_pos(state, 1, 2)
      state = set_visual_selection(state, buffer, {0, 0}, {0, 4}, :char)

      state = mouse(state, inside_row, inside_col, :right, :press)

      assert state.workspace.editing.mode == :visual
      assert state.workspace.editing.mode_state.visual_anchor == {0, 0}
      assert BufferProcess.cursor(buffer) == {0, 4}

      state = mouse(state, outside_row, outside_col, :right, :press)

      assert state.workspace.editing.mode == :normal
      assert BufferProcess.cursor(buffer) == {1, 2}
    end

    test "triple-click on a wrapped continuation row selects the source line" do
      {state, buffer} = start_mouse_state(String.duplicate("a", 100), width: 20)
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)
      {content_row, content_col} = active_content_origin(state)

      state = mouse(state, content_row + 1, content_col, :left, :press, 0, 3)

      assert BufferProcess.cursor(buffer) == {0, 99}
      assert state.workspace.editing.mode == :visual
      assert state.workspace.editing.mode_state.visual_anchor == {0, 0}
      assert state.workspace.editing.mode_state.visual_type == :line
      assert MouseState.dragging?(state.workspace.mouse)

      assert MouseState.active_drag(state.workspace.mouse) ==
               {:active, {0, 0}, state.workspace.windows.active, 3}
    end

    test "triple-click uses folded display-map line mapping" do
      {state, buffer} = start_mouse_state(lines(0..49))
      state = set_active_fold_ranges(state, [FoldRange.new!(0, 2)])
      state = fold_active_window_at(state, 0)
      state = set_window_top(state, state.workspace.windows.active, 1)
      {content_row, content_col} = active_content_origin(state)

      gutter_width =
        MingaEditor.Mouse.HitTest.buffer_gutter_width(buffer, BufferProcess.line_count(buffer))

      state = mouse(state, content_row, content_col + gutter_width, :left, :press, 0, 3)

      assert BufferProcess.cursor(buffer) == {3, 5}
      assert state.workspace.editing.mode == :visual
      assert state.workspace.editing.mode_state.visual_anchor == {3, 0}
      assert state.workspace.editing.mode_state.visual_type == :line
      assert MouseState.dragging?(state.workspace.mouse)

      assert MouseState.active_drag(state.workspace.mouse) ==
               {:active, {3, 0}, state.workspace.windows.active, 3}
    end

    test "wrapped visual row offset maps top-screen clicks into the visible continuation row" do
      {state, buffer} = start_mouse_state(String.duplicate("a", 120), width: 80)
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)

      state =
        then(state, fn state ->
          %{
            state
            | workspace:
                then(
                  state.workspace,
                  &MingaEditor.Session.State.set_windows(
                    &1,
                    MingaEditor.State.Windows.set_viewport(
                      state.workspace.windows,
                      state.workspace.windows.active,
                      MingaEditor.Viewport.put_top_visual(
                        Map.fetch!(state.workspace.windows.map, state.workspace.windows.active).viewport,
                        0,
                        1,
                        3
                      )
                    )
                  )
                )
          }
        end)

      {content_row, content_col} = active_content_origin(state)

      gutter_width =
        MingaEditor.Mouse.HitTest.buffer_gutter_width(buffer, BufferProcess.line_count(buffer))

      target =
        MingaEditor.Mouse.HitTest.resolve_buffer(
          state,
          content_row,
          content_col + gutter_width + 2
        )

      assert {:buffer, target} = target
      assert MingaEditor.Mouse.Target.Buffer.position(target) == {0, 76}

      state = mouse(state, content_row, content_col + gutter_width + 2, :left, :press)

      assert BufferProcess.cursor(buffer) == {0, 76}
      assert active_viewport(state).visual_row_offset == 1
    end

    test "wrapped mouse hit testing uses composed inline virtual text wrap boundaries" do
      {state, buffer} = start_mouse_state(String.duplicate("a", 100), width: 80)
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)

      BufferProcess.add_virtual_text(buffer, {0, 70},
        placement: :inline,
        segments: [{String.duplicate("V", 20), Minga.Core.Face.new()}]
      )

      {content_row, content_col} = active_content_origin(state)

      target = MingaEditor.Mouse.HitTest.resolve_buffer(state, content_row + 1, content_col)

      assert {:buffer, target} = target
      assert MingaEditor.Mouse.Target.Buffer.position(target) == {0, 70}
    end

    test "wrapped mouse hit testing does not adjust inline virtual text twice" do
      {state, buffer} = start_mouse_state(String.duplicate("a", 100), width: 80)
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)

      BufferProcess.add_virtual_text(buffer, {0, 70},
        placement: :inline,
        segments: [{String.duplicate("V", 20), Minga.Core.Face.new()}]
      )

      {content_row, content_col} = active_content_origin(state)
      click_col_after_virtual_text = content_col + 25

      target =
        MingaEditor.Mouse.HitTest.resolve_buffer(
          state,
          content_row + 1,
          click_col_after_virtual_text
        )

      assert {:buffer, target} = target
      assert MingaEditor.Mouse.Target.Buffer.position(target) == {0, 79}
    end

    test "native GUI Ctrl-left click positions the cursor without TUI goto-definition feedback" do
      {state, buffer} = start_mouse_state("hello\nworld\nfoo bar baz")
      state = set_capabilities(state, :native_gui)
      {row, col} = buffer_screen_pos(state, 1, 3)

      state = mouse(state, row, col, :left, :press, @ctrl)

      assert BufferProcess.cursor(buffer) == {1, 3}
      refute MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "No language server"
    end

    test "TUI Ctrl-left click keeps goto-definition feedback" do
      {state, buffer} = start_mouse_state("hello\nworld\nfoo bar baz")
      {row, col} = buffer_screen_pos(state, 1, 3)

      state = mouse(state, row, col, :left, :press, @ctrl)

      assert BufferProcess.cursor(buffer) == {1, 3}
      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "No language server"
    end

    test "double-click selects a Unicode word by character offsets" do
      {state, buffer} = start_mouse_state("éclair test")
      {row, col} = buffer_screen_pos(state, 0, 1)

      state = mouse(state, row, col, :left, :press, 0, 2)

      assert BufferProcess.cursor(buffer) == {0, 6}
      assert state.workspace.editing.mode == :visual
      assert state.workspace.editing.mode_state.visual_anchor == {0, 0}
    end
  end

  describe "split separators" do
    test "a displayed divider inside the top pane can be dragged and reset without moving its parent" do
      {state, _buffer} = start_mouse_state("nested", width: 80, height: 32)
      state = state |> Movement.execute(:split_horizontal) |> Movement.execute(:split_horizontal)
      [a, b, c] = WindowTree.leaves(state.workspace.windows.tree)

      tree =
        {:split, :horizontal, {:split, :horizontal, {:leaf, a}, {:leaf, b}, 0}, {:leaf, c}, 12}

      state = state |> set_window_tree(tree) |> Layout.fit_windows()
      [parent, {row, col, width}] = Layout.get(state).horizontal_separators

      state = mouse(state, row, col, :left, :press)
      assert MouseState.resizing?(state.workspace.mouse)
      state = mouse(state, row + 2, col, :left, :drag)
      state = mouse(state, row + 2, col, :left, :release)
      assert Layout.get(state).horizontal_separators == [parent, {row + 2, col, width}]

      state = mouse(state, row + 2, col, :left, :press, 0, 2)
      assert Layout.get(state).horizontal_separators == [parent, {row, col, width}]
    end

    test "dragging a capped divider leaves an aligned divider in another pane untouched" do
      {state, _buffer} = start_mouse_state("hello world", width: 160, height: 24)

      state =
        state
        |> Movement.execute(:split_horizontal)
        |> Movement.execute(:split_vertical)
        |> Movement.execute(:split_vertical)

      [top_left, top_right, bottom_left, bottom_right] =
        WindowTree.leaves(state.workspace.windows.tree)

      tree =
        {:split, :horizontal, {:split, :vertical, {:leaf, top_left}, {:leaf, top_right}, 52},
         {:split, :vertical, {:leaf, bottom_left}, {:leaf, bottom_right}, {:capped_half, 52}}, 0}

      state = set_window_tree(state, tree)
      screen = Layout.get(state).editor_area
      assert {row, col, 160, height} = screen
      bottom_row = row + div(height, 2) + 1

      state = mouse(state, bottom_row, col + 52, :left, :press)
      state = mouse(state, row, col + 60, :left, :drag)

      assert [{^top_left, {_, _, 52, _}}, _, {^bottom_left, {_, _, 60, _}}, _] =
               WindowTree.layout(state.workspace.windows.tree, screen)

      state = mouse(state, row, col + 159, :left, :drag)

      assert [
               {^top_left, {_, _, 52, _}},
               _,
               {^bottom_left, {_, _, 158, _}},
               {^bottom_right, {_, _, 1, _}}
             ] =
               WindowTree.layout(state.workspace.windows.tree, screen)

      state = mouse(state, row, col + 66, :left, :drag)

      assert [{^top_left, {_, _, 52, _}}, _, {^bottom_left, {_, _, 66, _}}, _] =
               WindowTree.layout(state.workspace.windows.tree, screen)
    end

    test "replacing the split tree cancels an in-progress divider drag" do
      {state, _buffer} = start_mouse_state("hello world")
      state = Movement.execute(state, :split_vertical)
      {:split, :vertical, left, right, 0} = state.workspace.windows.tree
      {row, col, width, _height} = Layout.get(state).editor_area
      divider = col + div(width - 1, 2)

      state = mouse(state, row, divider, :left, :press)
      assert MouseState.resizing?(state.workspace.mouse)

      replacement = {:split, :vertical, right, left, 0}
      state = set_window_tree(state, replacement)
      state = mouse(state, row, divider + 5, :left, :drag)

      assert state.workspace.windows.tree == replacement
      refute MouseState.resizing?(state.workspace.mouse)
    end

    test "double-clicking a separator resets split size without entering visual mode" do
      {state, _buffer} = start_mouse_state("hello world")
      state = Movement.execute(state, :split_vertical)
      screen = Layout.get(state).editor_area
      {screen_row, screen_col, screen_width, screen_height} = screen
      row = screen_row + div(screen_height, 2)
      initial_sep_col = screen_col + div(screen_width - 1, 2)

      state = mouse(state, row, initial_sep_col, :left, :press)
      state = mouse(state, row, initial_sep_col - 5, :left, :drag)
      state = mouse(state, row, initial_sep_col - 5, :left, :release)
      assert {:split, :vertical, _, _, size} = state.workspace.windows.tree
      assert size == div(screen_width - 1, 2) - 5

      state = mouse(state, row, initial_sep_col - 5, :left, :press, 0, 2)

      assert {:split, :vertical, _left, _right, 0} = state.workspace.windows.tree
      assert state.workspace.editing.mode == :normal
    end

    test "dragging a horizontal divider moves the next pane label with its content" do
      {state, _buffer} = start_mouse_state("hello world", width: 80, height: 24)
      state = Movement.execute(state, :split_horizontal)
      %{horizontal_separators: [{row, col, _width}]} = Layout.get(state)
      active = state.workspace.windows.active
      [bottom] = Map.keys(state.workspace.windows.map) -- [active]

      state = mouse(state, row, col, :left, :press)
      state = mouse(state, row + 2, col, :left, :drag)
      state = mouse(state, row + 2, col, :left, :release)

      layout = Layout.get(state)
      assert layout.horizontal_separators == [{row + 2, col, 80}]
      assert layout.window_layouts[bottom].file_label == {row + 3, col, 80, 1}
      assert {content_row, ^col, 80, _height} = layout.window_layouts[bottom].content
      assert content_row == row + 4
      assert state.workspace.windows.active == active
      refute MouseState.resizing?(state.workspace.mouse)
    end
  end

  describe "active drag release cleanup" do
    test "resize release clears state even after the active buffer disappears" do
      {state, _buffer} = start_mouse_state("hello")

      state = Movement.execute(state, :split_vertical)
      {row, col, width, _height} = Layout.get(state).editor_area
      state = mouse(state, row, col + div(width - 1, 2), :left, :press)
      assert MouseState.resizing?(state.workspace.mouse)
      state = remove_active_buffer(state)

      new_state = mouse(state, 0, 0, :left, :release)

      refute MouseState.resizing?(new_state.workspace.mouse)
    end

    test "text drag release clears dragging even after the active buffer disappears" do
      {state, buffer} = start_mouse_state("hello")

      state =
        state
        |> install_mouse(
          MouseState.start_drag(
            state.workspace.mouse,
            {0, 0},
            state.workspace.windows.active,
            buffer
          )
        )
        |> remove_active_buffer()

      new_state = mouse(state, 0, 0, :left, :release)

      refute MouseState.dragging?(new_state.workspace.mouse)
      assert MouseState.active_drag(new_state.workspace.mouse) == :idle
    end
  end

  describe "drag selection" do
    test "left press and drag creates a visual selection" do
      {state, buffer} = start_mouse_state("hello world foo")
      {press_row, press_col} = buffer_screen_pos(state, 0, 2)
      {drag_row, drag_col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, press_row, press_col, :left, :press)
      state = mouse(state, drag_row, drag_col, :left, :drag)

      assert BufferProcess.cursor(buffer) == {0, 8}
      assert state.workspace.editing.mode == :visual
    end

    test "release after drag stops dragging and keeps the selection" do
      {state, _buffer} = start_mouse_state("hello world foo")
      {press_row, press_col} = buffer_screen_pos(state, 0, 2)
      {drag_row, drag_col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, press_row, press_col, :left, :press)
      state = mouse(state, drag_row, drag_col, :left, :drag)
      assert state.workspace.editing.mode == :visual

      state = mouse(state, drag_row, drag_col, :left, :release)

      assert state.workspace.editing.mode == :visual
      refute MouseState.dragging?(state.workspace.mouse)
    end

    test "dragging past the bottom and right edges autoscrolls while extending selection" do
      {state, buffer} =
        start_mouse_state(
          String.duplicate("abcdefghijklmnopqrstuvwxyz", 4) <> "\n" <> lines(1..29)
        )

      BufferProcess.set_option(buffer, :wrap, false)
      %{content: {row, col, width, height}} = active_window_layout(state)
      {press_row, press_col} = buffer_screen_pos(state, 0, 0)

      state = mouse(state, press_row, press_col, :left, :press)
      state = mouse(state, row + height, col + width, :left, :drag)

      assert active_viewport(state).top > 0 or active_viewport(state).left > 0
      assert state.workspace.editing.mode == :visual
    end

    test "dragging across a split boundary stays associated with the originating window" do
      {state, _buffer} = start_mouse_state("hello world\nsecond line\nthird line")
      state = Movement.execute(state, :split_vertical)
      origin_id = state.workspace.windows.active
      layout = Layout.get(state)

      {other_id, _other_layout} =
        Enum.find(layout.window_layouts, fn {id, _layout} -> id != origin_id end)

      other_state =
        then(state, fn state ->
          %{
            state
            | workspace:
                then(state.workspace, fn workspace ->
                  MingaEditor.Session.State.set_windows(
                    workspace,
                    Windows.set_active(state.workspace.windows, other_id)
                  )
                end)
          }
        end)

      {origin_press_row, origin_press_col} = buffer_screen_pos(state, 0, 0)
      {other_drag_row, other_drag_col} = buffer_screen_pos(other_state, 0, 0)

      state = mouse(state, origin_press_row, origin_press_col, :left, :press)
      state = mouse(state, other_drag_row, other_drag_col, :left, :drag)

      assert state.workspace.windows.active == origin_id
      assert MouseState.active_drag(state.workspace.mouse) == {:active, {0, 0}, origin_id, 1}
      assert state.workspace.editing.mode == :visual
    end

    test "closing the captured pane retires its drag instead of applying it to the remaining pane" do
      {state, buffer} = start_mouse_state("hello world\nsecond line", width: 80)
      state = Movement.execute(state, :split_vertical)
      origin = state.workspace.windows.active
      {row, col} = buffer_screen_pos(state, 0, 0)
      state = MingaEditor.Input.Router.dispatch_mouse(state, row, col, :left, 0, :press, 1)
      assert MouseState.dragging?(state.workspace.mouse)

      state = Movement.execute(state, :window_close)
      refute Map.has_key?(state.workspace.windows.map, origin)
      {row, col} = buffer_screen_pos(state, 0, 7)
      before = BufferProcess.cursor(buffer)
      state = MingaEditor.Input.Router.dispatch_mouse(state, row, col, :left, 0, :drag, 1)
      assert BufferProcess.cursor(buffer) == before
      assert state.workspace.editing.mode == :normal
      refute MouseState.dragging?(state.workspace.mouse)

      state = MingaEditor.Input.Router.dispatch_mouse(state, row, col, :left, 0, :press, 1)
      assert BufferProcess.cursor(buffer) == {0, 7}
      assert MouseState.click_count(state.workspace.mouse) == 1
    end

    test "replacing a captured pane's buffer rejects its drag or release without a final drag" do
      for event_type <- [:drag, :release] do
        {state, original} = start_mouse_state("hello world")
        window = state.workspace.windows.active
        {row, col} = buffer_screen_pos(state, 0, 0)
        state = MingaEditor.Input.Router.dispatch_mouse(state, row, col, :left, 0, :press, 1)
        assert MouseState.dragging?(state.workspace.mouse)

        replacement = start_test_buffer(state, "other buffer", :capture_replacement)
        state = MingaEditor.Handlers.BufferRegistry.add_buffer(state, replacement, context: :open)
        assert state.workspace.windows.active == window
        assert state.workspace.buffers.active == replacement
        {row, col} = buffer_screen_pos(state, 0, 6)

        state = MingaEditor.Input.Router.dispatch_mouse(state, row, col, :left, 0, event_type, 1)
        assert BufferProcess.cursor(original) == {0, 0}
        assert BufferProcess.cursor(replacement) == {0, 0}
        assert state.workspace.editing.mode == :normal
        refute MouseState.dragging?(state.workspace.mouse)
        assert MouseState.click_count(state.workspace.mouse) == 0

        state = MingaEditor.Input.Router.dispatch_mouse(state, row, col, :left, 0, :press, 1)
        assert BufferProcess.cursor(replacement) == {0, 6}
        assert MouseState.click_count(state.workspace.mouse) == 1
      end
    end

    test "drag events without an active drag are ignored" do
      {state, buffer} = start_mouse_state("hello world")
      {row, col} = buffer_screen_pos(state, 0, 5)
      original_cursor = BufferProcess.cursor(buffer)

      mouse(state, row, col, :left, :drag)

      assert BufferProcess.cursor(buffer) == original_cursor
    end
  end

  describe "block decoration clicks" do
    test "clicking a block decoration dispatches its on_click callback" do
      test_pid = self()
      {state, buffer} = start_mouse_state("agent output\nline two")

      BufferProcess.batch_decorations(buffer, fn decorations ->
        {_id, decorations} =
          Decorations.add_block_decoration(decorations, 0,
            placement: :above,
            render: fn _width -> [{"clickable", Minga.Core.Face.new()}] end,
            on_click: fn line_index, col -> send(test_pid, {:block_clicked, line_index, col}) end
          )

        decorations
      end)

      {row, col} = buffer_screen_pos(state, 0, 4)
      mouse(state, row, col, :left, :press)

      assert_receive {:block_clicked, 0, 4}
    end
  end

  describe "fold gutter clicks" do
    test "raw mouse coordinates cannot select a fold on a semantic frontend" do
      {state, _buffer} = start_mouse_state("defmodule Example do\n  def run, do: :ok\nend")

      frontend =
        MingaEditor.State.Frontend.accept_capabilities(
          state.frontend,
          %Capabilities{frontend_type: :tui, semantic_ui: true}
        )

      state = set_active_fold_ranges(%{state | frontend: frontend}, [FoldRange.new!(0, 2)])
      {row, col} = active_content_origin(state)
      clicked = mouse(state, row, col + 2, :left, :press)

      refute FoldMap.fold_start?(SessionState.active_window_struct(clicked.workspace).fold_map, 0)
    end

    test "clicking a fold indicator toggles the window fold" do
      {state, _buffer} = start_mouse_state("defmodule Example do\n  def run, do: :ok\nend")
      state = set_active_fold_ranges(state, [FoldRange.new!(0, 2)])
      {row, col} = active_content_origin(state)

      state =
        mouse(state, row, col + 2, :left, :press)

      assert FoldMap.fold_start?(
               MingaEditor.Session.State.active_window_struct(state.workspace).fold_map,
               0
             )

      {state, _buffer} = start_mouse_state("defmodule Example do\n  def run, do: :ok\nend")
      state = set_active_fold_ranges(state, [FoldRange.new!(0, 2)])
      state = fold_active_window_at(state, 0)
      {row, col} = active_content_origin(state)

      state =
        mouse(state, row, col + 2, :left, :press)

      refute FoldMap.fold_start?(
               MingaEditor.Session.State.active_window_struct(state.workspace).fold_map,
               0
             )
    end

    test "wrapped fold gutter hits first segments and summaries, not continuation rows" do
      {state, buffer} =
        start_mouse_state("#{String.duplicate("a", 40)}\nfold start\nfold end\nafter\nlast",
          width: 20
        )

      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)

      state = set_active_fold_ranges(state, [FoldRange.new!(0, 4), FoldRange.new!(1, 2)])
      state = fold_active_window_at(state, 1)
      {row, col} = active_content_origin(state)
      fold_col = col

      assert %{fold_map: closed} = SessionState.active_window_struct(state.workspace)
      assert FoldMap.fold_start?(closed, 1)

      # The first source line occupies three rows; only its first row has a fold control.
      for offset <- 1..2 do
        clicked = mouse(state, row + offset, fold_col, :left, :press)
        assert %{fold_map: ^closed} = SessionState.active_window_struct(clicked.workspace)
        assert {0, _byte} = BufferProcess.cursor(buffer)
      end

      head_clicked = mouse(state, row, fold_col, :left, :press)
      assert %{fold_map: head_fold} = SessionState.active_window_struct(head_clicked.workspace)
      assert FoldMap.fold_start?(head_fold, 0)

      summary_clicked = mouse(state, row + 3, fold_col, :left, :press)
      assert %{fold_map: opened} = SessionState.active_window_struct(summary_clicked.workspace)
      assert FoldMap.empty?(opened)

      # With no closed folds, the same wrapped geometry still puts the control on row three.
      opened_state = install_mouse(summary_clicked, state.workspace.mouse)
      source_clicked = mouse(opened_state, row + 3, fold_col, :left, :press)
      assert %{fold_map: reclosed} = SessionState.active_window_struct(source_clicked.workspace)
      assert FoldMap.fold_start?(reclosed, 1)
    end

    test "clicking a decoration fold indicator opens the folded region" do
      {state, buffer} = start_mouse_state("agent output\nline two\nline three")

      BufferProcess.batch_decorations(buffer, fn decs ->
        {_id, decs} = Decorations.add_fold_region(decs, 0, 2, closed: true)
        decs
      end)

      {row, col} = active_content_origin(state)
      mouse(state, row, col + 2, :left, :press)

      assert Decorations.closed_fold_regions(BufferProcess.decorations(buffer)) == []
    end
  end

  describe "fold capsule clicks" do
    test "a click on a window fold's capsule opens the fold and leaves the cursor" do
      {state, buffer} = start_mouse_state("def f do\n  body\nend\nafter")
      state = state |> set_active_fold_ranges([FoldRange.new!(0, 2)]) |> fold_active_window_at(0)
      :ok = BufferProcess.move_to(buffer, {3, 0})
      target = capsule_target(state, buffer, 0)

      clicked = Mouse.handle_text_event(state, text_event(state, :press), target)

      refute FoldMap.fold_start?(SessionState.active_window_struct(clicked.workspace).fold_map, 0)
      assert BufferProcess.cursor(buffer) == {3, 0}
    end

    test "a click on a decoration fold's capsule opens the region" do
      {state, buffer} = start_mouse_state("agent output\nline two\nline three")

      BufferProcess.batch_decorations(buffer, fn decs ->
        {_id, decs} = Decorations.add_fold_region(decs, 0, 2, closed: true)
        decs
      end)

      Mouse.handle_text_event(state, text_event(state, :press), capsule_target(state, buffer, 0))

      assert Decorations.closed_fold_regions(BufferProcess.decorations(buffer)) == []
    end

    test "a decoration fold's capsule inside an open window fold range opens the region, not the window fold" do
      {state, buffer} = start_mouse_state("def f do\n  agent output\n  more\n  last\nend")
      state = set_active_fold_ranges(state, [FoldRange.new!(0, 4)])

      BufferProcess.batch_decorations(buffer, fn decs ->
        {_id, decs} = Decorations.add_fold_region(decs, 1, 3, closed: true)
        decs
      end)

      folds = SessionState.active_window_struct(state.workspace).fold_map

      clicked =
        Mouse.handle_text_event(
          state,
          text_event(state, :press),
          capsule_target(state, buffer, 1)
        )

      assert Decorations.closed_fold_regions(BufferProcess.decorations(buffer)) == []
      assert SessionState.active_window_struct(clicked.workspace).fold_map == folds
    end

    test "a modified click on the capsule acts on the end of the header's line" do
      {state, buffer} = start_mouse_state("def f do\n  body\nend\nafter")
      state = state |> set_active_fold_ranges([FoldRange.new!(0, 2)]) |> fold_active_window_at(0)
      :ok = BufferProcess.move_to(buffer, {3, 0})
      event = %{text_event(state, :press) | mods: @shift}

      clicked = Mouse.handle_text_event(state, event, capsule_target(state, buffer, 0))

      assert FoldMap.fold_start?(SessionState.active_window_struct(clicked.workspace).fold_map, 0)
      assert BufferProcess.cursor(buffer) == {0, 7}
    end

    test "a native double or triple click on a closed capsule toggles nothing and selects nothing" do
      {state, buffer} = start_mouse_state("def f do\n  body\nend\nafter")
      state = state |> set_active_fold_ranges([FoldRange.new!(0, 2)]) |> fold_active_window_at(0)
      :ok = BufferProcess.move_to(buffer, {3, 0})

      for count <- [2, 3] do
        event = %{text_event(state, :press) | click_count: count}
        clicked = Mouse.handle_text_event(state, event, capsule_target(state, buffer, 0))

        assert FoldMap.fold_start?(
                 SessionState.active_window_struct(clicked.workspace).fold_map,
                 0
               )

        assert clicked.workspace.editing.mode == :normal
        assert BufferProcess.cursor(buffer) == {3, 0}
      end
    end

    # The first press opens the fold, so the next frame shows the header as a normal row and the rest of the click
    # series lands on the header's own text: natively counted on macOS, counted by the BEAM in the terminal.
    for {frontend, counts} <- [macos: [1, 2, 3], tui: [1, 1, 1]] do
      test "a #{frontend} triple click on the capsule opens the fold once and selects nothing" do
        {state, buffer} = start_mouse_state("def f do\n  body\nend\nafter")

        state =
          state |> set_active_fold_ranges([FoldRange.new!(0, 2)]) |> fold_active_window_at(0)

        :ok = BufferProcess.move_to(buffer, {3, 0})
        [first, second, third] = unquote(counts)
        press = text_event(state, :press)

        state =
          Mouse.handle_text_event(
            state,
            %{press | click_count: first},
            capsule_target(state, buffer, 0)
          )

        refute FoldMap.fold_start?(SessionState.active_window_struct(state.workspace).fold_map, 0)

        header_end = text_target(state, buffer, BufferProcess.version(buffer), {0, 7})
        state = Mouse.handle_text_event(state, %{press | click_count: second}, header_end)
        state = Mouse.handle_text_event(state, %{press | click_count: third}, header_end)

        refute FoldMap.fold_start?(SessionState.active_window_struct(state.workspace).fold_map, 0)
        assert state.workspace.editing.mode == :normal
        assert BufferProcess.cursor(buffer) == {3, 0}
      end
    end

    test "a repeat press that still lands on the capsule, before the opened frame arrives, does not close it again" do
      {state, buffer} = start_mouse_state("def f do\n  body\nend\nafter")
      state = state |> set_active_fold_ranges([FoldRange.new!(0, 2)]) |> fold_active_window_at(0)
      target = capsule_target(state, buffer, 0)
      press = text_event(state, :press)

      state = Mouse.handle_text_event(state, press, target)
      state = Mouse.handle_text_event(state, press, target)

      refute FoldMap.fold_start?(SessionState.active_window_struct(state.workspace).fold_map, 0)
    end

    for {frontend, counts} <- [macos: [1, 2], tui: [1, 1]] do
      test "a #{frontend} double click on a folded header's own text still selects a word" do
        {state, buffer} = start_mouse_state("def f do\n  body\nend\nafter")

        state =
          state |> set_active_fold_ranges([FoldRange.new!(0, 2)]) |> fold_active_window_at(0)

        [first, second] = unquote(counts)
        press = text_event(state, :press)
        word = text_target(state, buffer, BufferProcess.version(buffer), {0, 1})

        state = Mouse.handle_text_event(state, %{press | click_count: first}, word)
        state = Mouse.handle_text_event(state, %{press | click_count: second}, word)

        assert state.workspace.editing.mode == :visual
        assert BufferProcess.cursor(buffer) == {0, 2}
      end
    end

    # A frontend sliding a fold shut still draws its lines, so a press can name a line the window has just hidden.
    test "a press on a line a closed window fold hides does nothing" do
      {state, buffer} = start_mouse_state("def f do\n  body\nend\nafter")
      state = state |> set_active_fold_ranges([FoldRange.new!(0, 2)]) |> fold_active_window_at(0)
      :ok = BufferProcess.move_to(buffer, {3, 0})
      hidden = text_target(state, buffer, BufferProcess.version(buffer), {1, 2})

      for button <- [:left, :right, :middle] do
        event = %{text_event(state, :press) | button: button}
        pressed = Mouse.handle_text_event(state, event, hidden)

        assert BufferProcess.cursor(buffer) == {3, 0}, "after a #{button} press"

        assert FoldMap.fold_start?(
                 SessionState.active_window_struct(pressed.workspace).fold_map,
                 0
               )
      end
    end

    test "a press on a line a closed decoration fold hides does nothing, and its first line still takes one" do
      {state, buffer} = start_mouse_state("agent output\nline two\nline three\nafter")

      BufferProcess.batch_decorations(buffer, fn decs ->
        {_id, decs} = Decorations.add_fold_region(decs, 0, 2, closed: true)
        decs
      end)

      :ok = BufferProcess.move_to(buffer, {3, 0})
      version = BufferProcess.version(buffer)

      Mouse.handle_text_event(
        state,
        text_event(state, :press),
        text_target(state, buffer, version, {2, 1})
      )

      assert BufferProcess.cursor(buffer) == {3, 0}

      Mouse.handle_text_event(
        state,
        text_event(state, :press),
        text_target(state, buffer, version, {0, 1})
      )

      assert BufferProcess.cursor(buffer) == {0, 1}
    end

    test "a capsule from an older buffer version toggles nothing" do
      {state, buffer} = start_mouse_state("def f do\n  body\nend\nafter")
      state = state |> set_active_fold_ranges([FoldRange.new!(0, 2)]) |> fold_active_window_at(0)
      target = capsule_target(state, buffer, 0)
      :ok = BufferProcess.move_to(buffer, {3, 0})
      :ok = BufferProcess.insert_text(buffer, "x")

      clicked = Mouse.handle_text_event(state, text_event(state, :press), target)

      assert FoldMap.fold_start?(SessionState.active_window_struct(clicked.workspace).fold_map, 0)
    end
  end

  defp capsule_target(state, buffer, line) do
    [text] = BufferProcess.lines(buffer, line, 1)

    {:fold_capsule,
     text_target(state, buffer, BufferProcess.version(buffer), {line, byte_size(text) - 1})}
  end

  describe "Cmd/Ctrl+hover link preview (#2630)" do
    test "Cmd+motion over a symbol sets the link decoration on the full word range" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      {row, col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, row, col, :none, :motion, @super)

      # "world" spans bytes 6..10 inclusive; the decoration range is end-exclusive.
      assert state.workspace.hover_observation.link == {{0, 6}, {0, 11}}
    end

    test "leaving editor text clears the link without hovering another cell" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      {row, col} = buffer_screen_pos(state, 0, 8)
      state = mouse(state, row, col, :none, :motion, @super)
      assert state.workspace.hover_observation.link != nil

      state = MingaEditor.Input.Router.dispatch_mouse(state, -1, -1, :none, 0, :motion, 1)
      assert state.workspace.hover_observation.link == nil
      assert state.workspace.hover_observation.cell == nil
    end

    test "releasing the modifier clears the link decoration" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      {row, col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, row, col, :none, :motion, @super)
      assert state.workspace.hover_observation.link != nil

      # Same position, modifier released: the preview clears immediately.
      state = mouse(state, row, col, :none, :motion, 0)
      assert state.workspace.hover_observation.link == nil
    end

    test "moving onto whitespace while Cmd is held clears the link decoration" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      {word_row, word_col} = buffer_screen_pos(state, 0, 8)
      {space_row, space_col} = buffer_screen_pos(state, 0, 5)

      state = mouse(state, word_row, word_col, :none, :motion, @super)
      assert state.workspace.hover_observation.link != nil

      state = mouse(state, space_row, space_col, :none, :motion, @super)
      assert state.workspace.hover_observation.link == nil
    end

    test "Cmd+motion over whitespace sets no link decoration" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      {row, col} = buffer_screen_pos(state, 0, 5)

      state = mouse(state, row, col, :none, :motion, @super)

      assert state.workspace.hover_observation.link == nil
    end

    test "Ctrl+motion previews the link on the TUI" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      state = set_capabilities(state, :tui)
      {row, col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, row, col, :none, :motion, @ctrl)

      assert state.workspace.hover_observation.link == {{0, 6}, {0, 11}}
    end

    test "Ctrl+motion does not preview on native GUI (context-menu modifier)" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      state = set_capabilities(state, :native_gui)
      {row, col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, row, col, :none, :motion, @ctrl)

      assert state.workspace.hover_observation.link == nil
    end

    test "Cmd+click go-to-definition clears the link preview before navigating" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      {row, col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, row, col, :none, :motion, @super)
      assert state.workspace.hover_observation.link != nil

      # Cmd+click navigates (possibly to another buffer); the stale underline and
      # GUI hand cursor (derived from cmd_hover_link != nil) must clear.
      state = mouse(state, row, col, :left, :press, @super)
      assert state.workspace.hover_observation.link == nil
      assert state.workspace.hover_observation.cell == nil
    end

    test "switching buffers clears a standing link preview" do
      {state, buf1, _buf2} = start_two_buffer_state()
      {row, col} = buffer_screen_pos(state, 0, 2)

      state = mouse(state, row, col, :none, :motion, @super)
      assert state.workspace.hover_observation.link != nil

      # A keyboard buffer switch swaps the window's buffer with no intervening motion;
      # the link preview must not carry over to the new buffer's coordinates.
      state = MingaEditor.Handlers.BufferRegistry.add_buffer(state, buf1, context: :open)
      assert state.workspace.buffers.active == buf1
      assert state.workspace.hover_observation.link == nil
      assert state.workspace.hover_observation.cell == nil
    end

    test "focusing another window clears a standing link preview" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      state = Movement.execute(state, :split_vertical)
      {row, col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, row, col, :none, :motion, @super)
      assert state.workspace.hover_observation.link != nil

      other_id =
        Enum.find(Map.keys(state.workspace.windows.map), &(&1 != state.workspace.windows.active))

      state = MingaEditor.WindowFocus.focus(state, other_id)
      assert state.workspace.hover_observation.link == nil
      assert state.workspace.hover_observation.cell == nil
    end

    test "a repeated motion at the same cell preserves the link without re-resolving" do
      {state, _buffer} = start_mouse_state("hello world\nfoo bar baz", width: 80)
      {row, col} = buffer_screen_pos(state, 0, 8)

      state = mouse(state, row, col, :none, :motion, @super)
      assert state.workspace.hover_observation.link == {{0, 6}, {0, 11}}
      assert state.workspace.hover_observation.cell == {row, col}

      # Same cell again: the dedup short-circuit returns unchanged state.
      again = mouse(state, row, col, :none, :motion, @super)
      assert again.workspace.hover_observation.link == state.workspace.hover_observation.link
      assert again.workspace.hover_observation.cell == {row, col}
    end
  end

  # Builds a state with an open hover popup and returns its placed screen rect.

  defp start_mouse_state(content, opts \\ []) do
    id = :erlang.unique_integer([:positive])
    events_registry = :"#{__MODULE__}.Events.#{id}"
    project_root = Path.join(System.tmp_dir!(), "minga-mouse-#{id}")
    File.rm_rf!(project_root)
    File.mkdir_p!(project_root)
    start_supervised!({Minga.Events, name: events_registry}, id: {:events, id})
    sidebar_registry = start_sidebar_registry(id)

    options_server =
      start_supervised!({Minga.Config.Options, name: nil, events_registry: events_registry},
        id: {:options, id}
      )

    buffer =
      start_supervised!(
        {BufferProcess,
         content: content, events_registry: events_registry, options_server: options_server},
        id: {:buffer, id}
      )

    BufferProcess.set_option(buffer, :clipboard, :none)

    state =
      Startup.build_initial_state(
        port_manager: nil,
        buffer: buffer,
        width: Keyword.get(opts, :width, 40),
        height: Keyword.get(opts, :height, 10),
        editing_model: :vim,
        options_server: options_server,
        events_registry: events_registry,
        sidebar_registry: sidebar_registry,
        project_root: project_root,
        suppress_tool_prompts: true
      )

    {state, buffer}
  end

  defp install_mouse(state, mouse) do
    %{state | workspace: SessionState.set_mouse(state.workspace, mouse)}
  end

  defp remove_active_buffer(state) do
    buffers = Buffers.remove(state.workspace.buffers, state.workspace.buffers.active)
    %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}
  end

  defp start_sidebar_registry(id) do
    name = Module.concat(__MODULE__, "Sidebar#{id}")
    start_supervised!({Sidebar, name: name, notify: false}, id: {:sidebars, id})
    name
  end

  defp start_two_buffer_state do
    {state, buf1} = start_mouse_state("hello", width: 80)
    buf2 = start_test_buffer(state, "world", :two_buffer)
    state = MingaEditor.Handlers.BufferRegistry.add_buffer(state, buf2, context: :open)
    {state, buf1, buf2}
  end

  defp mouse(state, row, col, button, event_type, mods \\ 0, click_count \\ 1) do
    Mouse.handle(state, row, col, button, mods, event_type, click_count)
  end

  defp start_test_buffer(state, content, id_prefix) do
    start_supervised!(
      {BufferProcess,
       [
         content: content,
         events_registry: state.extension_surfaces.events_registry,
         options_server: state.interaction.options_server
       ]},
      id: {id_prefix, System.unique_integer([:positive])}
    )
  end

  defp lines(range), do: Enum.map_join(range, "\n", &"line #{&1}")

  defp window_viewport(state, window_id),
    do: Map.fetch!(state.workspace.windows.map, window_id).viewport

  defp with_pan_limit(state, id, limit) do
    viewport = state |> window_viewport(id) |> Viewport.put_horizontal_pan_limit(limit)
    windows = Windows.set_viewport(state.workspace.windows, id, viewport)
    %{state | workspace: SessionState.set_windows(state.workspace, windows)}
  end

  defp native_gui_state(state) do
    frontend =
      MingaEditor.State.Frontend.accept_capabilities(
        state.frontend,
        %Capabilities{frontend_type: :native_gui}
      )

    %{state | frontend: frontend}
  end

  defp mark_resident(state, _window_id), do: state

  defp set_window_top(state, window_id, top) do
    then(state, fn state ->
      %{
        state
        | workspace:
            then(
              state.workspace,
              &MingaEditor.Session.State.set_windows(
                &1,
                MingaEditor.State.Windows.set_viewport(
                  state.workspace.windows,
                  window_id,
                  %{Map.fetch!(state.workspace.windows.map, window_id).viewport | top: top}
                )
              )
            )
      }
    end)
  end

  describe "presented text targets" do
    test "a source-version change rejects the resolved position before moving" do
      {state, buffer} = start_mouse_state("alpha\nbeta")
      stale_version = BufferProcess.version(buffer)
      :ok = BufferProcess.insert_text(buffer, "x")
      :ok = BufferProcess.move_to(buffer, {0, 0})

      event = text_event(state, :press)
      target = text_target(state, buffer, stale_version, {1, 2})

      state = Mouse.handle_text_event(state, event, target)

      assert BufferProcess.cursor(buffer) == {0, 0}
      refute MouseState.dragging?(state.workspace.mouse)
    end

    test "a valid Unicode byte target moves atomically and preserves the origin window" do
      {state, buffer} = start_mouse_state("a😀b\nsecond")
      version = BufferProcess.version(buffer)
      event = text_event(state, :press)
      target = text_target(state, buffer, version, {0, 5})

      state = Mouse.handle_text_event(state, event, target)

      assert BufferProcess.cursor(buffer) == {0, 5}

      assert {:active, {0, 5}, state.workspace.windows.active, 1} ==
               MouseState.active_drag(state.workspace.mouse)
    end

    test "a drag may continue through a newer presentation of the same buffer version" do
      {state, buffer} = start_mouse_state("alpha beta")
      version = BufferProcess.version(buffer)
      press = text_event(state, :press)
      state = Mouse.handle_text_event(state, press, text_target(state, buffer, version, {0, 1}))

      drag = %{press | event_type: :drag, presentation_id: press.presentation_id + 1}
      state = Mouse.handle_text_event(state, drag, text_target(state, buffer, version, {0, 7}))

      assert BufferProcess.cursor(buffer) == {0, 7}
      assert %VisualState{visual_anchor: {0, 1}} = state.workspace.editing.mode_state
    end

    test "an edit between press and drag rejects the old semantic anchor" do
      {state, buffer} = start_mouse_state("alpha beta")
      version = BufferProcess.version(buffer)
      press = text_event(state, :press)
      state = Mouse.handle_text_event(state, press, text_target(state, buffer, version, {0, 1}))

      :ok = BufferProcess.insert_text(buffer, "!")
      cursor_after_edit = BufferProcess.cursor(buffer)
      current_version = BufferProcess.version(buffer)
      drag = %{press | event_type: :drag, presentation_id: press.presentation_id + 1}

      state =
        Mouse.handle_text_event(
          state,
          drag,
          text_target(state, buffer, current_version, {0, 7})
        )

      assert BufferProcess.cursor(buffer) == cursor_after_edit
      assert state.workspace.editing.mode == :normal
      refute MouseState.dragging?(state.workspace.mouse)
    end

    test "a different buffer between press and drag rejects the old semantic anchor" do
      {state, buffer} = start_mouse_state("alpha beta")
      other = start_test_buffer(state, "other buffer", :semantic_drag_other)
      version = BufferProcess.version(buffer)
      press = text_event(state, :press)
      state = Mouse.handle_text_event(state, press, text_target(state, buffer, version, {0, 1}))

      other_version = BufferProcess.version(other)
      drag = %{press | event_type: :drag, presentation_id: press.presentation_id + 1}
      target = text_target(state, other, other_version, {0, 4})
      state = Mouse.handle_text_event(state, drag, target)

      assert BufferProcess.cursor(buffer) == {0, 1}
      assert BufferProcess.cursor(other) == {0, 0}
      assert state.workspace.editing.mode == :normal
    end

    test "a retained text drag cannot edit the previous buffer after its pane is reused" do
      {state, original} = start_mouse_state("alpha beta")
      window = state.workspace.windows.active
      version = BufferProcess.version(original)
      press = text_event(state, :press)
      state = Mouse.handle_text_event(state, press, text_target(state, original, version, {0, 1}))

      replacement = start_test_buffer(state, "other buffer", :retained_capture)
      state = MingaEditor.Handlers.BufferRegistry.add_buffer(state, replacement, context: :open)
      assert state.workspace.windows.active == window
      assert state.workspace.buffers.active == replacement

      # The index may still resolve the acknowledged old presentation until a new frame arrives.
      stale = text_target_for_window(window, original, version, {0, 7})
      state = Mouse.handle_text_event(state, %{press | event_type: :drag}, stale)
      assert BufferProcess.cursor(original) == {0, 1}
      assert BufferProcess.cursor(replacement) == {0, 0}
      assert state.workspace.editing.mode == :normal
      refute MouseState.dragging?(state.workspace.mouse)

      assert ^state = Mouse.handle_text_event(state, press, stale)

      new_target = text_target(state, replacement, BufferProcess.version(replacement), {0, 4})
      state = Mouse.handle_text_event(state, press, new_target)
      assert BufferProcess.cursor(replacement) == {0, 4}
      assert MouseState.click_count(state.workspace.mouse) == 1
    end

    test "a retained text drag cannot move a cursor in another pane after the captured pane closes" do
      {state, buffer} = start_mouse_state("alpha beta", width: 80)
      state = Movement.execute(state, :split_vertical)
      origin = state.workspace.windows.active
      version = BufferProcess.version(buffer)
      press = text_event(state, :press)
      state = Mouse.handle_text_event(state, press, text_target(state, buffer, version, {0, 1}))
      state = Movement.execute(state, :window_close)
      refute Map.has_key?(state.workspace.windows.map, origin)

      stale = text_target_for_window(origin, buffer, version, {0, 7})
      before = BufferProcess.cursor(buffer)
      state = Mouse.handle_text_event(state, %{press | event_type: :drag}, stale)
      assert BufferProcess.cursor(buffer) == before
      assert state.workspace.editing.mode == :normal
      refute MouseState.dragging?(state.workspace.mouse)
    end

    test "an unresolved drag also retires a closed pane's text capture" do
      {state, buffer} = start_mouse_state("alpha beta", width: 80)
      state = Movement.execute(state, :split_vertical)
      origin = state.workspace.windows.active
      press = text_event(state, :press)
      target = text_target(state, buffer, BufferProcess.version(buffer), {0, 1})
      state = Mouse.handle_text_event(state, press, target)
      drag = %{press | event_type: :drag}

      assert ^state = Mouse.handle_text_event(state, drag, nil)
      state = Movement.execute(state, :window_close)
      refute Map.has_key?(state.workspace.windows.map, origin)
      before = BufferProcess.cursor(buffer)
      retired = Mouse.handle_text_event(state, drag, nil)

      assert BufferProcess.cursor(buffer) == before
      assert retired.workspace.editing.mode == :normal
      refute MouseState.dragging?(retired.workspace.mouse)
    end

    test "a drag aiming at a sibling does not migrate or retire an otherwise live capture" do
      {state, buffer} = start_mouse_state("alpha beta", width: 80)
      state = Movement.execute(state, :split_vertical)
      origin = state.workspace.windows.active
      [other] = Map.keys(state.workspace.windows.map) -- [origin]
      version = BufferProcess.version(buffer)
      press = text_event(state, :press)
      state = Mouse.handle_text_event(state, press, text_target(state, buffer, version, {0, 1}))
      other_target = text_target_for_window(other, buffer, version, {0, 7})
      state = Mouse.handle_text_event(state, text_event_for_window(other, :drag), other_target)

      assert BufferProcess.cursor(buffer) == {0, 1}
      assert state.workspace.editing.mode == :normal
      assert MouseState.dragging?(state.workspace.mouse)

      origin_target = text_target_for_window(origin, buffer, version, {0, 7})
      state = Mouse.handle_text_event(state, text_event_for_window(origin, :drag), origin_target)
      assert BufferProcess.cursor(buffer) == {0, 7}
      assert %VisualState{visual_anchor: {0, 1}} = state.workspace.editing.mode_state
    end

    test "a stale press cannot arm a following valid press as a double click" do
      {state, buffer} = start_mouse_state("alpha beta")
      stale_version = BufferProcess.version(buffer)
      :ok = BufferProcess.insert_text(buffer, "!")
      press = text_event(state, :press)

      state =
        Mouse.handle_text_event(
          state,
          press,
          text_target(state, buffer, stale_version, {0, 1})
        )

      assert MouseState.click_count(state.workspace.mouse) == 0

      current_version = BufferProcess.version(buffer)

      state =
        Mouse.handle_text_event(
          state,
          press,
          text_target(state, buffer, current_version, {0, 1})
        )

      assert state.workspace.editing.mode == :normal
      assert MouseState.click_count(state.workspace.mouse) == 1
      assert {:active, {0, 1}, _, 1} = MouseState.active_drag(state.workspace.mouse)
    end

    test "rapid clicks at the same retained row offset in different panes stay single clicks" do
      {state, buffer} = start_mouse_state("alpha beta")
      state = Movement.execute(state, :split_vertical)
      first_window = state.workspace.windows.active
      second_window = Enum.find(Map.keys(state.workspace.windows.map), &(&1 != first_window))
      version = BufferProcess.version(buffer)

      first_event = text_event_for_window(first_window, :press)
      first_target = text_target_for_window(first_window, buffer, version, {0, 2})
      state = Mouse.handle_text_event(state, first_event, first_target)

      second_event = text_event_for_window(second_window, :press)
      second_target = text_target_for_window(second_window, buffer, version, {0, 2})
      state = Mouse.handle_text_event(state, second_event, second_target)

      assert state.workspace.editing.mode == :normal
      assert {:active, {0, 2}, ^second_window, 1} = MouseState.active_drag(state.workspace.mouse)
    end

    test "a stale release still terminates the drag gesture" do
      {state, buffer} = start_mouse_state("alpha\nbeta")
      version = BufferProcess.version(buffer)
      press = text_event(state, :press)
      target = text_target(state, buffer, version, {0, 2})
      state = Mouse.handle_text_event(state, press, target)
      assert MouseState.dragging?(state.workspace.mouse)

      :ok = BufferProcess.insert_text(buffer, "x")
      release = %{press | event_type: :release, presentation_id: 0, row_id: 0}
      state = Mouse.handle_text_event(state, release, nil)

      refute MouseState.dragging?(state.workspace.mouse)
    end

    test "Shift keeps the existing cursor as the semantic selection anchor" do
      {state, buffer} = start_mouse_state("alpha\nbeta")
      :ok = BufferProcess.move_to(buffer, {0, 2})
      version = BufferProcess.version(buffer)
      event = %{text_event(state, :press) | mods: 0x01}
      target = text_target(state, buffer, version, {1, 3})

      state = Mouse.handle_text_event(state, event, target)

      assert BufferProcess.cursor(buffer) == {1, 3}

      assert %VisualState{visual_anchor: {0, 2}, visual_type: :char} =
               state.workspace.editing.mode_state
    end

    test "right press inside the semantic visual selection preserves it" do
      {state, buffer} = start_mouse_state("alpha beta")
      state = set_visual_selection(state, buffer, {0, 0}, {0, 8}, :char)
      version = BufferProcess.version(buffer)
      event = %{text_event(state, :press) | button: :right}
      target = text_target(state, buffer, version, {0, 3})

      state = Mouse.handle_text_event(state, event, target)

      assert BufferProcess.cursor(buffer) == {0, 8}
      assert %VisualState{visual_anchor: {0, 0}} = state.workspace.editing.mode_state
    end

    test "drag edge intent scrolls the originating window and extends from the original anchor" do
      {state, buffer} = start_mouse_state(lines(0..99), width: 40, height: 20)
      version = BufferProcess.version(buffer)
      press = text_event(state, :press)
      origin = text_target(state, buffer, version, {0, 0})
      state = Mouse.handle_text_event(state, press, origin)
      win_id = state.workspace.windows.active

      drag = %{press | event_type: :drag, scroll_y: 1}
      destination = text_target(state, buffer, version, {4, 2})
      state = Mouse.handle_text_event(state, drag, destination)

      assert window_viewport(state, win_id).top == 1
      assert BufferProcess.cursor(buffer) == {4, 2}
      assert %VisualState{visual_anchor: {0, 0}} = state.workspace.editing.mode_state
    end
  end

  defp text_event(state, event_type),
    do: text_event_for_window(state.workspace.windows.active, event_type)

  defp text_event_for_window(window_id, event_type) do
    TextEvent.new(%{
      window_id: window_id,
      presentation_id: 11,
      row_index: 0,
      row_id: 22,
      utf16_offset: 0,
      button: :left,
      mods: 0,
      event_type: event_type,
      click_count: 1,
      scroll_x: 0,
      scroll_y: 0
    })
  end

  defp text_target(state, buffer, version, position),
    do: text_target_for_window(state.workspace.windows.active, buffer, version, position)

  defp text_target_for_window(window_id, buffer, version, {line, byte}) do
    TextTarget.new(%{
      window_id: window_id,
      buffer: buffer,
      source_version: version,
      line: line,
      byte: byte
    })
  end

  defp active_viewport(state),
    do: MingaEditor.Session.State.active_window_struct(state.workspace).viewport

  defp active_window_layout(state), do: Layout.active_window_layout(Layout.get(state), state)

  defp active_content_origin(state) do
    %{content: {row, col, _width, _height}} = active_window_layout(state)
    {row, col}
  end

  defp buffer_screen_pos(state, buffer_line, buffer_col) do
    {content_row, content_col} = active_content_origin(state)
    buffer = state.workspace.buffers.active
    total_lines = BufferProcess.line_count(buffer)
    gutter_width = MingaEditor.Mouse.HitTest.buffer_gutter_width(buffer, total_lines)

    {content_row + buffer_line, content_col + gutter_width + buffer_col}
  end

  defp set_visual_selection(state, buffer, anchor, cursor, visual_type) do
    BufferProcess.move_to(buffer, cursor)

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.transition_mode(workspace, :visual, %VisualState{
                visual_anchor: anchor,
                visual_type: visual_type
              })
            end)
      }
    end)
  end

  defp set_capabilities(state, frontend_type) do
    frontend =
      MingaEditor.State.Frontend.accept_capabilities(
        state.frontend,
        %Capabilities{frontend_type: frontend_type}
      )

    %{state | frontend: frontend}
  end

  defp set_window_tree(state, tree) do
    windows = Windows.set_tree(state.workspace.windows, tree)

    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_windows(workspace, windows)
            end)
      }
    end)
  end

  defp set_active_fold_ranges(state, ranges) do
    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_windows(
                workspace,
                MingaEditor.State.Windows.set_extension_fold_ranges(
                  state.workspace.windows,
                  state.workspace.windows.active,
                  ranges,
                  []
                )
              )
            end)
      }
    end)
  end

  defp fold_active_window_at(state, line) do
    then(state, fn state ->
      %{
        state
        | workspace:
            then(state.workspace, fn workspace ->
              MingaEditor.Session.State.set_windows(
                workspace,
                MingaEditor.State.Windows.fold_at(
                  state.workspace.windows,
                  state.workspace.windows.active,
                  line,
                  []
                )
              )
            end)
      }
    end)
  end
end
