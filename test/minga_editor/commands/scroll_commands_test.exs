defmodule MingaEditor.Commands.ScrollCommandsTest do
  @moduledoc """
  Layer 1 command/state-handler coverage for scroll commands.

  These tests call `MingaEditor.Commands.Movement.execute/2` directly on constructed state and assert observable cursor and active-window viewport outcomes. Key-to-command routing is covered separately in `Minga.Mode.NormalMovementDispatchTest`, so this file does not boot the `MingaEditor` GenServer.
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.WrapMap
  alias MingaEditor.Commands.Movement
  alias MingaEditor.Layout
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.Window
  alias MingaEditor.Session.State, as: SessionState

  defp start_buffer(content) do
    start_supervised!({BufferProcess, content: content, filetype: :elixir})
  end

  defp build_state(buf, opts \\ []) do
    rows = Keyword.get(opts, :rows, 24)
    cols = Keyword.get(opts, :cols, 80)
    window = Window.new(1, buf, rows, cols)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{
        port_manager: nil,
        terminal_viewport: Viewport.new(rows, cols)
      },
      workspace: %SessionState{
        buffers: %Buffers{active: buf, list: [buf]},
        windows: %Windows{tree: {:leaf, 1}, map: %{1 => window}, active: 1, next_id: 2}
      }
    }
  end

  defp active_viewport(state),
    do:
      MingaEditor.Session.State.current_viewport(
        state.workspace,
        state.frontend.terminal_viewport
      )

  @wrapped_cursor_col 500

  defp wrapped_scroll_state do
    state =
      TestHelpers.base_state(
        content: String.duplicate("a", 600) <> "\n" <> "tail",
        rows: 10,
        cols: 40
      )

    buffer = state.workspace.buffers.active

    _ = BufferProcess.set_option(buffer, :wrap, true)
    _ = BufferProcess.set_option(buffer, :line_numbers, :none)
    BufferProcess.move_to(buffer, {0, @wrapped_cursor_col})

    state
  end

  defp wrapped_cursor_visual_row(state, buffer) do
    content_width = wrapped_content_width(state, buffer)

    String.duplicate("a", 600)
    |> then(&WrapMap.compute([&1], content_width))
    |> hd()
    |> Enum.with_index()
    |> Enum.filter(fn {row, _idx} -> row.byte_offset <= @wrapped_cursor_col end)
    |> Enum.at(-1)
    |> elem(1)
  end

  defp wrapped_content_width(state, buffer) do
    layout = Layout.get(state)

    content_width =
      case Layout.active_window_layout(layout, state) do
        %{content: {_row, _col, width, _height}} -> width
        nil -> elem(layout.editor_area, 2)
      end

    line_count = BufferProcess.line_count(buffer)

    gutter_width =
      case BufferProcess.get_option(buffer, :line_numbers) do
        :none -> Gutter.total_width(0)
        _ -> Gutter.total_width(Viewport.gutter_width(line_count))
      end

    max(content_width - gutter_width, 1)
  end

  describe "Layer 1 command/state handler — Ctrl-e scroll_down_line" do
    test "scrolls viewport down and clamps cursor when off-screen" do
      buf = start_buffer(lines(0..99))
      state = build_state(buf)

      state = Movement.execute(state, :scroll_down_line)

      assert active_viewport(state).top == 1
      {cursor_line, _} = BufferProcess.cursor(buf)
      assert cursor_line >= 1
    end

    test "wrapped scroll preserves the cursor when it stays visible" do
      content =
        String.duplicate("a", 120) <> "\n" <> String.duplicate("b", 160) <> "\n" <> "tail\nfinal"

      state = TestHelpers.base_state(content: content, rows: 10, cols: 40)
      buffer = state.workspace.buffers.active
      BufferProcess.set_option(buffer, :wrap, true)

      BufferProcess.move_to(buffer, {1, 0})
      original_cursor = BufferProcess.cursor(buffer)

      state = Movement.execute(state, :scroll_down_line)
      assert BufferProcess.cursor(buffer) == original_cursor

      _state = Movement.execute(state, :scroll_up_line)
      assert BufferProcess.cursor(buffer) == original_cursor
    end

    test "scrolls past the end of the file until the last line is the top row, as in Vim" do
      buf = start_buffer("a\nb\nc")
      BufferProcess.move_to(buf, {2, 0})
      state = build_state(buf)

      state = Enum.reduce(1..4, state, fn _, acc -> Movement.execute(acc, :scroll_down_line) end)

      assert active_viewport(state).top == 2
      assert BufferProcess.cursor(buf) == {2, 0}
    end

    test "wrapped scroll nudges the cursor when it would leave the viewport" do
      content =
        String.duplicate("a", 120) <> "\n" <> String.duplicate("b", 160) <> "\n" <> "tail\nfinal"

      state = TestHelpers.base_state(content: content, rows: 10, cols: 40)
      buffer = state.workspace.buffers.active
      BufferProcess.set_option(buffer, :wrap, true)

      BufferProcess.move_to(buffer, {0, 0})
      original_cursor = BufferProcess.cursor(buffer)

      _state = Movement.execute(state, :scroll_down_line)

      {cursor_line, cursor_col} = BufferProcess.cursor(buffer)
      refute {cursor_line, cursor_col} == original_cursor
      assert cursor_line == 0
      assert cursor_col > 0
    end

    test "preserves cursor when it stays visible" do
      buf = start_buffer(lines(0..99))
      BufferProcess.move_to(buf, {10, 0})
      state = build_state(buf)

      Movement.execute(state, :scroll_down_line)

      assert BufferProcess.cursor(buf) == {10, 0}
    end
  end

  describe "Layer 1 command/state handler — Ctrl-y scroll_up_line" do
    test "scrolls viewport up and clamps cursor when off-screen" do
      buf = start_buffer(lines(0..99))
      state = build_state(buf)

      state =
        Enum.reduce(1..5, state, fn _step, acc -> Movement.execute(acc, :scroll_down_line) end)

      max_visible = active_viewport(state).top + 20
      BufferProcess.move_to(buf, {max_visible, 0})

      state = Movement.execute(state, :scroll_up_line)

      assert active_viewport(state).top == 4
      {cursor_line, _} = BufferProcess.cursor(buf)

      assert cursor_line <=
               active_viewport(state).top + Viewport.content_rows(active_viewport(state)) - 1
    end
  end

  describe "zz (scroll_center)" do
    test "centers the wrapped visual row on screen" do
      state = wrapped_scroll_state()
      buffer = state.workspace.buffers.active
      cursor_visual_row = wrapped_cursor_visual_row(state, buffer)

      state = Movement.execute(state, :scroll_center)
      win = MingaEditor.Session.State.active_window_struct(state.workspace)
      visible = MingaEditor.Viewport.content_rows(win.viewport)
      centered_row = win.viewport.top + win.viewport.visual_row_offset + div(visible, 2)

      assert centered_row == cursor_visual_row
    end

    test "clamps wrapped eof rows to the final visual row span" do
      state =
        TestHelpers.base_state(
          content: "head\n" <> String.duplicate("a", 600),
          rows: 10,
          cols: 40
        )

      buffer = state.workspace.buffers.active

      _ = BufferProcess.set_option(buffer, :wrap, true)
      _ = BufferProcess.set_option(buffer, :line_numbers, :none)
      _ = BufferProcess.set_option(buffer, :linebreak, false)
      _ = BufferProcess.set_option(buffer, :breakindent, true)

      content_width = wrapped_content_width(state, buffer)

      [head_entry, eof_entry] =
        WrapMap.compute(["head", String.duplicate("a", 600)], content_width,
          breakindent: true,
          linebreak: false,
          tab_width: 2
        )

      head_rows = Enum.count(head_entry)
      eof_visual_rows = Enum.count(eof_entry)

      visible =
        Viewport.content_rows(
          MingaEditor.Session.State.active_window_struct(state.workspace).viewport
        )

      expected_top_offset = head_rows + max(eof_visual_rows - visible, 0)

      BufferProcess.move_to(buffer, {1, Enum.at(eof_entry, -1).byte_offset})

      state = Movement.execute(state, :scroll_center)
      win = MingaEditor.Session.State.active_window_struct(state.workspace)
      bottom_row = win.viewport.top + win.viewport.visual_row_offset + visible - 1

      assert win.viewport.top + win.viewport.visual_row_offset == expected_top_offset
      assert bottom_row == head_rows + eof_visual_rows - 1
    end
  end

  describe "zt (scroll_cursor_top)" do
    test "scrolls a wrapped visual row to the top of the viewport" do
      state = wrapped_scroll_state()
      buffer = state.workspace.buffers.active
      content_width = wrapped_content_width(state, buffer)
      cursor_visual_row = wrapped_cursor_visual_row(state, buffer)

      total_visual_rows =
        [String.duplicate("a", 600), "tail"]
        |> WrapMap.compute(content_width)
        |> WrapMap.visual_row_count()

      state = Movement.execute(state, :scroll_cursor_top)
      win = MingaEditor.Session.State.active_window_struct(state.workspace)
      visible = MingaEditor.Viewport.content_rows(win.viewport)
      expected = min(cursor_visual_row, max(total_visual_rows - visible, 0))

      assert win.viewport.top + win.viewport.visual_row_offset == expected
    end
  end

  describe "zb (scroll_cursor_bottom)" do
    test "scrolls a wrapped visual row to the bottom of the viewport" do
      state = wrapped_scroll_state()
      buffer = state.workspace.buffers.active
      cursor_visual_row = wrapped_cursor_visual_row(state, buffer)

      state = Movement.execute(state, :scroll_cursor_bottom)
      win = MingaEditor.Session.State.active_window_struct(state.workspace)
      visible = MingaEditor.Viewport.content_rows(win.viewport)
      bottom_row = win.viewport.top + win.viewport.visual_row_offset + visible - 1

      assert bottom_row == cursor_visual_row
    end

    test "clamps wrapped eof rows so the viewport ends at eof" do
      state =
        TestHelpers.base_state(
          content: "head\n" <> String.duplicate("a", 600),
          rows: 10,
          cols: 40
        )

      buffer = state.workspace.buffers.active

      _ = BufferProcess.set_option(buffer, :wrap, true)
      _ = BufferProcess.set_option(buffer, :line_numbers, :none)
      _ = BufferProcess.set_option(buffer, :linebreak, false)
      _ = BufferProcess.set_option(buffer, :breakindent, true)

      content_width = wrapped_content_width(state, buffer)

      [head_entry, eof_entry] =
        WrapMap.compute(["head", String.duplicate("a", 600)], content_width,
          breakindent: true,
          linebreak: false,
          tab_width: 2
        )

      head_rows = Enum.count(head_entry)
      eof_visual_rows = Enum.count(eof_entry)

      visible =
        Viewport.content_rows(
          MingaEditor.Session.State.active_window_struct(state.workspace).viewport
        )

      BufferProcess.move_to(buffer, {1, Enum.at(eof_entry, -1).byte_offset})

      state = Movement.execute(state, :scroll_cursor_bottom)
      win = MingaEditor.Session.State.active_window_struct(state.workspace)
      bottom_row = win.viewport.top + win.viewport.visual_row_offset + visible - 1

      assert bottom_row == head_rows + eof_visual_rows - 1

      assert win.viewport.top + win.viewport.visual_row_offset ==
               head_rows + max(eof_visual_rows - visible, 0)
    end
  end

  describe "Layer 1 command/state handler — z-prefixed viewport positioning" do
    test "zz centers viewport on cursor" do
      buf = start_buffer(lines(0..99))
      BufferProcess.move_to(buf, {50, 0})
      state = build_state(buf, rows: 24)

      state = Movement.execute(state, :scroll_center)
      viewport = active_viewport(state)
      midpoint = viewport.top + div(Viewport.content_rows(viewport), 2)

      assert abs(midpoint - 50) <= 1
    end

    test "zt scrolls cursor near the top of the viewport" do
      buf = start_buffer(lines(0..99))
      BufferProcess.move_to(buf, {50, 0})
      state = build_state(buf, rows: 24)

      state = Movement.execute(state, :scroll_cursor_top)
      viewport = active_viewport(state)
      visible = Viewport.content_rows(viewport)

      assert viewport.top <= 50 and viewport.top >= 50 - visible + 1
    end

    test "zb scrolls cursor near the bottom of the viewport" do
      buf = start_buffer(lines(0..99))
      BufferProcess.move_to(buf, {50, 0})
      state = build_state(buf, rows: 24)

      state = Movement.execute(state, :scroll_cursor_bottom)
      viewport = active_viewport(state)
      bottom = viewport.top + Viewport.content_rows(viewport) - 1

      assert abs(bottom - 50) <= 6
    end
  end

  defp lines(range), do: Enum.map_join(range, "\n", &"line #{&1}")

  describe "with a closed fold" do
    alias Minga.Editing.Fold.Range, as: FoldRange
    alias MingaEditor.FoldMap

    # The viewport counts visible lines, so a 100-line buffer with lines 11 to 30 hidden must scroll exactly as an
    # 80-line buffer does. Each command runs on both, from the same top and with the cursor on the same row.
    @folded_lines 100
    @fold {10, 30}
    @hidden 20

    defp at_top(state, top) do
      window = MingaEditor.Session.State.active_window_struct(state.workspace)
      window = %{window | viewport: Viewport.put_top(window.viewport, top)}
      windows = %{state.workspace.windows | map: %{window.id => window}}
      %{state | workspace: SessionState.set_windows(state.workspace, windows)}
    end

    defp folded_state(row, top) do
      {first, last} = @fold

      buffer =
        start_supervised!({BufferProcess, content: lines(0..(@folded_lines - 1))}, id: make_ref())

      BufferProcess.set_option(buffer, :wrap, false)
      state = build_state(buffer)
      window = MingaEditor.Session.State.active_window_struct(state.workspace)

      window =
        window
        |> Window.set_extension_fold_ranges([FoldRange.new!(first, last)], [])
        |> Window.fold_at(first, [])

      windows = %{state.workspace.windows | map: %{window.id => window}}
      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}
      BufferProcess.move_to(buffer, {FoldMap.visible_to_buffer(window.fold_map, row), 0})
      {at_top(state, top), buffer, window.fold_map}
    end

    defp plain_state(row, top) do
      buffer =
        start_supervised!({BufferProcess, content: lines(0..(@folded_lines - @hidden - 1))},
          id: make_ref()
        )

      BufferProcess.set_option(buffer, :wrap, false)
      BufferProcess.move_to(buffer, {row, 0})
      {at_top(build_state(buffer), top), buffer}
    end

    commands = [
      :scroll_down_line,
      :scroll_up_line,
      :scroll_center,
      :scroll_cursor_top,
      :scroll_cursor_bottom,
      {:move_to_screen, :top},
      {:move_to_screen, :middle},
      {:move_to_screen, :bottom}
    ]

    # {cursor row, viewport top}: above the fold, on its header, below it, and at the end of the buffer.
    places = [{3, 0}, {10, 2}, {12, 8}, {40, 30}, {79, 60}, {79, 70}, {30, 30}]

    for command <- commands do
      test "#{inspect(command)} moves the view and the cursor as it does over the same rows without a fold" do
        for {row, top} <- unquote(places) do
          {folded, folded_buffer, folds} = folded_state(row, top)
          {plain, plain_buffer} = plain_state(row, top)

          folded = Movement.execute(folded, unquote(Macro.escape(command)))
          plain = Movement.execute(plain, unquote(Macro.escape(command)))

          {plain_row, _col} = BufferProcess.cursor(plain_buffer)
          {folded_line, _col} = BufferProcess.cursor(folded_buffer)
          place = "cursor row #{row}, top #{top}"

          assert active_viewport(folded).top == active_viewport(plain).top, place
          assert folded_line == FoldMap.visible_to_buffer(folds, plain_row), place
        end
      end
    end
  end
end
