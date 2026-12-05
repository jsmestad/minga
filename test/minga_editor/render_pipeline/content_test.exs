defmodule MingaEditor.RenderPipeline.ContentTest do
  @moduledoc """
  Tests for the Content stage of the render pipeline.
  """

  use ExUnit.Case, async: true

  alias MingaEditor.Session.State, as: SessionState
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.Face
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.Test.GUIWindowDecoder
  alias Minga.Core.WrapMap
  alias Minga.RenderModel.Cursor
  alias MingaEditor.Agent.UIState
  alias Minga.Test.TranscriptFixture
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.View.PromptRenderWindow
  alias MingaEditor.Agent.ViewContext
  alias MingaEditor.RenderPipeline.WindowContent
  alias MingaEditor.Layout
  alias MingaEditor.Mouse.HitTest
  alias MingaEditor.Mouse.Target.Buffer, as: BufferTarget
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Renderer.BufferChanges
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.Renderer.State, as: RendererState
  alias MingaEditor.Viewport
  alias MingaEditor.Window

  import MingaEditor.RenderPipeline.TestHelpers

  # Helper to run through scroll and get {scrolls, state}
  defp run_through_scroll(state) do
    state = MingaEditor.WindowFocus.remember_active_cursor(state)
    state = RenderPipeline.compute_layout(state)
    layout = Layout.get(state)
    {scrolls, state} = run_scroll_stage(state, layout)
    {scrolls, state, layout}
  end

  defp observe_window(state, rendered, buffer) do
    windows = state.workspace.windows

    window =
      windows.map[rendered.id]
      |> Window.set_cursor(BufferProcess.cursor(buffer))
      |> Window.observe_render(rendered.viewport, BufferProcess.version(buffer))

    windows = %{windows | map: Map.put(windows.map, window.id, window)}
    %{state | workspace: SessionState.set_windows(state.workspace, windows)}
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

  describe "build_content/2" do
    test "returns {WindowContents, cursor_info, state}" do
      state = base_state()
      {scrolls, state, _layout} = run_through_scroll(state)

      {contents, cursor_info, state} = Content.build_content(state, scrolls)

      assert [%WindowContent{models: [%Minga.RenderModel.Window{} | _]} | _] = contents
      assert %Cursor{row: row, col: col, shape: shape} = cursor_info
      assert is_integer(row)
      assert is_integer(col)
      assert shape in [:block, :beam, :underline]
      assert %Input{} = state
    end

    test "window content carries the semantic window model" do
      state = base_state(content: "hello world")
      {scrolls, state, _layout} = run_through_scroll(state)

      {[content], _cursor, _state} = Content.build_content(state, scrolls)

      assert [%Minga.RenderModel.Window{content_kind: :buffer} = model] = content.models
      assert Enum.any?(model.rows, fn row -> String.contains?(row.text, "hello world") end)
    end

    test "mixed rows preserve decoration order, fold summaries, cursor placement, and hits" do
      head = String.duplicate("a", 42)
      state = gui_state(rows: 24, cols: 24, content: head <> "\nfolded\nhidden\ntail")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, :absolute} = BufferProcess.set_option(buffer, :line_numbers, :absolute)
      face = Face.new()

      BufferProcess.add_block_decoration(buffer, 0,
        placement: :above,
        render: fn _width -> [{"block above", face}] end
      )

      BufferProcess.add_virtual_text(buffer, {0, 0},
        placement: :above,
        segments: [{"virtual above", face}]
      )

      BufferProcess.add_virtual_text(buffer, {0, 0},
        placement: :below,
        segments: [{"virtual below", face}]
      )

      BufferProcess.add_block_decoration(buffer, 0,
        placement: :below,
        height: :dynamic,
        render: fn _width -> [[{"block first", face}], [{"block second", face}]] end,
        on_click: fn row, col -> {:command, {:clicked, row, col}} end
      )

      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)
      window = Window.set_extension_fold_ranges(window, [Minga.Editing.Fold.Range.new!(1, 2)], [])
      window = Window.fold_at(window, 1, [])

      state = %{
        state
        | workspace:
            SessionState.set_windows(state.workspace, %{
              state.workspace.windows
              | map: Map.put(state.workspace.windows.map, id, window)
            })
      }

      state = RenderPipeline.compute_layout(state)
      width = wrapped_content_width(state, buffer)
      :ok = BufferProcess.move_to(buffer, {0, width + 1})
      [wraps] = WrapMap.compute([head], width, linebreak: false)
      wrap_text = Enum.map(wraps, &WrapMap.display_text/1)

      {scrolls, input, layout} = run_through_scroll(state)

      assert {[%WindowContent{models: [model]}], %Cursor{} = cursor, _input} =
               Content.build_content(input, scrolls)

      assert Enum.map(model.rows, & &1.text) ==
               ["block above", "virtual above"] ++
                 wrap_text ++
                 ["virtual below", "block first", "block second", "folded  ⋯ ", "tail"]

      assert Enum.map(model.gutter.entries, & &1.display_type) ==
               [:blank, :blank, :normal] ++
                 List.duplicate(:wrap_continuation, length(wraps) - 1) ++
                 [:blank, :blank, :blank, :fold_start, :normal]

      %{content: {row, col, _width, _height}} = layout.window_layouts[id]
      text_col = col + scrolls[id].gutter_w
      assert {model.cursor_row, model.cursor_col} == {3, 1}
      assert {cursor.row, cursor.col} == {row + 3, text_col + 1}
      assert {:buffer, target} = HitTest.resolve_buffer(state, row + 3, text_col + 1)
      assert BufferTarget.position(target) == {0, width + 1}
      assert HitTest.resolve_buffer(state, row + 1, text_col) == :miss

      second_block = row + 4 + length(wraps)

      assert HitTest.resolve_buffer(state, second_block, text_col + 1) ==
               {:command, {:clicked, 1, 1}}

      assert {:buffer, target} = HitTest.resolve_buffer(state, second_block + 1, text_col)
      assert BufferTarget.position(target) == {1, 0}
    end

    test "an unwrapped window places the cursor on the source row after a block above it" do
      state = gui_state(content: "head\ntarget\ntail")
      buffer = state.workspace.buffers.active
      id = state.workspace.windows.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
      assert {:ok, :absolute} = BufferProcess.set_option(buffer, :line_numbers, :absolute)
      face = Face.new()

      BufferProcess.add_block_decoration(buffer, 0,
        placement: :above,
        render: fn _width -> [{"block above", face}] end
      )

      :ok = BufferProcess.move_to(buffer, {1, 1})
      {scrolls, input, layout} = run_through_scroll(state)

      assert {[%WindowContent{models: [model]}], %Cursor{} = cursor, _input} =
               Content.build_content(input, scrolls)

      assert Enum.map(model.rows, & &1.text) == ["block above", "head", "target", "tail"]
      %{content: {row, col, _width, _height}} = layout.window_layouts[id]
      text_col = col + scrolls[id].gutter_w
      assert {:buffer, target} = HitTest.resolve_buffer(state, row + 2, text_col + 1)
      assert BufferTarget.position(target) == {1, 1}

      assert {model.cursor_row, model.cursor_col, cursor.row, cursor.col} ==
               {2, 1, row + 2, text_col + 1}
    end

    test "following the cursor past a block commits the same top for rendering and hits" do
      state = gui_state(rows: 2, content: "head\ntarget\ntail\nlast")
      buffer = state.workspace.buffers.active
      id = state.workspace.windows.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
      assert {:ok, 0} = BufferProcess.set_option(buffer, :scroll_margin, 0)
      face = Face.new()

      BufferProcess.add_block_decoration(buffer, 0,
        placement: :above,
        render: fn _width -> [{"block above", face}] end
      )

      :ok = BufferProcess.move_to(buffer, {1, 1})
      {scrolls, input, layout} = run_through_scroll(state)
      {[content], cursor, output} = Content.build_content(input, scrolls)
      [model] = content.models
      assert Enum.map(model.rows, & &1.text) == ["head", "target"]

      rendered_window = output.windows.map[id]
      assert {model.geometry.viewport.top, rendered_window.viewport.top} == {0, 0}
      assert rendered_window.viewport.visual_row_offset == 1

      # The native renderer must start at the first row of this already-sliced payload.
      decoded = model |> WindowEncoder.encode_window_content() |> GUIWindowDecoder.decode()
      assert %{anchor_top: 0, anchor_visual_row_offset: 0} = decoded.scroll_presentation

      state = observe_window(state, rendered_window, buffer)
      %{content: {row, col, _width, _height}} = layout.window_layouts[id]
      text_col = col + scrolls[id].gutter_w
      assert {:buffer, target} = HitTest.resolve_buffer(state, row + 1, text_col + 1)
      assert BufferTarget.position(target) == {1, 1}

      assert {model.cursor_row, model.cursor_col, cursor.row, cursor.col} ==
               {1, 1, row + 1, text_col + 1}

      state = MingaEditor.Mouse.handle_scroll_batch(state, id, 2, :down)
      {scrolls, input, _layout} = run_through_scroll(state)
      {[%WindowContent{models: [model]}], nil, _output} = Content.build_content(input, scrolls)
      assert Enum.map(model.rows, & &1.text) == ["tail", "last"]
      refute model.cursor_visible
    end

    test "a block that fills the pane cannot hide the active caret" do
      state = gui_state(rows: 2, content: "target\ntail\nlast")
      buffer = state.workspace.buffers.active
      id = state.workspace.windows.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
      assert {:ok, 0} = BufferProcess.set_option(buffer, :scroll_margin, 0)
      face = Face.new()

      BufferProcess.add_block_decoration(buffer, 0,
        placement: :above,
        height: :dynamic,
        render: fn _width -> [[{"block first", face}], [{"block second", face}]] end
      )

      :ok = BufferProcess.move_to(buffer, {0, 1})
      {scrolls, input, layout} = run_through_scroll(state)
      {[%WindowContent{models: [model]}], cursor, output} = Content.build_content(input, scrolls)

      assert Enum.map(model.rows, & &1.text) == ["block second", "target"]
      %{content: {row, col, _width, _height}} = layout.window_layouts[id]
      text_col = col + scrolls[id].gutter_w
      assert {model.cursor_row, cursor.row, cursor.col} == {1, row + 1, text_col + 1}
      state = observe_window(state, output.windows.map[id], buffer)
      assert {:buffer, target} = HitTest.resolve_buffer(state, row + 1, text_col + 1)
      assert BufferTarget.position(target) == {0, 1}
    end

    test "following the caret past a block and a window fold skips the hidden source lines" do
      source = Enum.map_join(0..12, "\n", &"line #{&1}")
      state = gui_state(rows: 2, content: source)
      buffer = state.workspace.buffers.active
      windows = state.workspace.windows
      id = windows.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
      assert {:ok, 0} = BufferProcess.set_option(buffer, :scroll_margin, 0)
      face = Face.new()

      window =
        windows.map[id]
        |> Window.set_extension_fold_ranges([Minga.Editing.Fold.Range.new!(0, 10)], [])
        |> Window.fold_at(0, [])

      windows = %{windows | map: Map.put(windows.map, id, window)}
      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

      BufferProcess.add_block_decoration(buffer, 0,
        placement: :above,
        render: fn _width -> [{"block above", face}] end
      )

      :ok = BufferProcess.move_to(buffer, {11, 1})
      {scrolls, input, layout} = run_through_scroll(state)
      {[%WindowContent{models: [model]}], cursor, output} = Content.build_content(input, scrolls)

      assert [%{row_type: :fold_start, buf_line: 0}, %{text: "line 11"}] = model.rows
      %{content: {row, col, _width, _height}} = layout.window_layouts[id]
      text_col = col + scrolls[id].gutter_w
      assert {model.cursor_row, cursor.row, cursor.col} == {1, row + 1, text_col + 1}
      state = observe_window(state, output.windows.map[id], buffer)
      assert {:buffer, target} = HitTest.resolve_buffer(state, row + 1, text_col + 1)
      assert BufferTarget.position(target) == {11, 1}
    end

    test "single wheel ticks progress through a decorated fold across render receipts" do
      state = gui_state(rows: 2, content: "head\nhidden one\nhidden two\ntail\nlast")
      buffer = state.workspace.buffers.active
      id = state.workspace.windows.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
      face = Face.new()

      :ok =
        BufferProcess.batch_decorations(buffer, fn decorations ->
          {_id, decorations} =
            Minga.Core.Decorations.add_fold_region(decorations, 0, 2, closed: true)

          decorations
        end)

      BufferProcess.add_block_decoration(buffer, 0,
        placement: :above,
        render: fn _width -> [{"block above", face}] end
      )

      {scrolls, input, _layout} = run_through_scroll(state)
      {[%WindowContent{models: [model]}], _cursor, output} = Content.build_content(input, scrolls)
      assert Enum.map(model.rows, & &1.text) == ["block above", " ⋯  2 lines"]
      state = observe_window(state, output.windows.map[id], buffer)

      state = MingaEditor.Mouse.handle_scroll_batch(state, id, 1, :down)
      {scrolls, input, _layout} = run_through_scroll(state)
      {[%WindowContent{models: [model]}], _cursor, output} = Content.build_content(input, scrolls)
      assert Enum.map(model.rows, & &1.text) == [" ⋯  2 lines", "tail"]
      state = observe_window(state, output.windows.map[id], buffer)

      state = MingaEditor.Mouse.handle_scroll_batch(state, id, 1, :down)
      {scrolls, input, layout} = run_through_scroll(state)
      {[%WindowContent{models: [model]}], nil, output} = Content.build_content(input, scrolls)
      assert Enum.map(model.rows, & &1.text) == ["tail", "last"]
      state = observe_window(state, output.windows.map[id], buffer)
      %{content: {row, col, _width, _height}} = layout.window_layouts[id]
      assert {:buffer, target} = HitTest.resolve_buffer(state, row, col + scrolls[id].gutter_w)
      assert BufferTarget.position(target) == {3, 0}
    end

    test "updates window tracking fields after render" do
      state = base_state()
      {scrolls, state, _layout} = run_through_scroll(state)

      {_frames, _cursor, state} = Content.build_content(state, scrolls)

      [{_win_id, window}] = Map.to_list(state.windows.map)

      refute window.render_cache.fully_dirty?

      # Tracking fields should be set (no longer sentinels)
      assert window.render_cache.last_viewport_top >= 0
      assert window.render_cache.last_viewport_cache_key >= 0
      assert window.render_cache.last_gutter_w >= 0
      assert window.render_cache.last_line_count > 0
      assert window.render_cache.last_buf_version >= 0
    end

    test "a missing composer logs one warning with the Agent window identity across frames" do
      state = gui_state(content: "regular buffer")
      win_id = state.workspace.windows.active

      window =
        Window.new_agent_chat(win_id, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)

      windows = %{state.workspace.windows | map: %{win_id => window}}
      state = %{state | workspace: %{state.workspace | windows: windows, agent_ui: UIState.new()}}
      intent = Intent.from_editor_state(state)
      renderer = RendererState.new(editor_pid: nil, pipeline: &RenderPipeline.run/1)
      {_renderer, input} = BufferChanges.prepare(renderer, intent)
      layout = Layout.put(input) |> Layout.get()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {[], nil, next} = Content.build_agent_chat_content(input, layout)
          assert {[], nil, _state} = Content.build_agent_chat_content(next, layout)
        end)

      warning = "Agent composer unavailable for window #{win_id}: missing"
      assert length(:binary.matches(log, warning)) == 1
    end

    test "agent prompt publishes its source lease and canonical text geometry without forcing refresh" do
      state = gui_state(content: "regular buffer")
      win_id = state.workspace.windows.active

      window =
        Window.new_agent_chat(win_id, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)

      windows = %{state.workspace.windows | map: %{win_id => window}}
      agent_ui = UIState.new() |> MingaEditor.Agent.PromptBuffer.ensure()

      projection = TranscriptFixture.projection([{:assistant, "line one\nline two\nline three"}])
      panel = Panel.install_transcript(agent_ui.panel, projection, :keep)
      agent_ui = UIState.replace_panel(agent_ui, panel)
      state = %{state | workspace: %{state.workspace | windows: windows, agent_ui: agent_ui}}
      intent = Intent.from_editor_state(state)
      renderer = RendererState.new(editor_pid: nil, pipeline: &RenderPipeline.run/1)
      {_renderer, input} = BufferChanges.prepare(renderer, intent)
      layout = Layout.put(input) |> Layout.get()

      {[content], _cursor, output} = Content.build_agent_chat_content(input, layout)

      [prompt_model] = content.models
      updated_window = Map.fetch!(output.windows.map, win_id)

      {content_row, _content_col, _content_width, _content_height} =
        layout.window_layouts[win_id].content

      {prompt_row, _prompt_col, _prompt_width, _prompt_height} = prompt_model.rect

      {_row, _col, chat_width, _height} =
        Layout.add_sidebar(layout.window_layouts[win_id]).content

      assert updated_window.viewport.rows == prompt_row - content_row - 2
      assert updated_window.viewport.cols == chat_width
      assert updated_window.viewport.reserved == 0

      assert output.workspace.agent_ui.panel.scroll.metrics == %{
               total_lines: 3,
               visible_height: updated_window.viewport.rows
             }

      default_prompt =
        PromptRenderWindow.build(
          ViewContext.from_editor_state(state),
          prompt_model.geometry.viewport.cols,
          prompt_model.rect
        )

      assert prompt_model.full_refresh == false
      assert output.prompt.window == prompt_model
      assert output.prompt.projection.visible_rows == prompt_model.geometry.viewport.rows
      assert output.prompt.presentation.presentation_id == prompt_model.text_presentation_id
      assert output.prompt.presentation.buffer == agent_ui.panel.prompt_buffer
      refute Map.has_key?(output.windows.map, PromptRenderWindow.prompt_window_id())
      assert prompt_model.content_epoch == default_prompt.content_epoch
    end

    test "visual_row_offset resolves the cursor position within the continuation slice" do
      line = "    alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu"
      # Layout.GUI reserves only the minibuffer row, so a smaller viewport is
      # needed for the wrapped line to still overflow the editor area.
      state = base_state(content: line, rows: 3, cols: 24)
      buffer = state.workspace.buffers.active

      _ = BufferProcess.set_option(buffer, :wrap, true)
      _ = BufferProcess.set_option(buffer, :breakindent, true)
      _ = BufferProcess.set_option(buffer, :linebreak, true)

      content_width = wrapped_content_width(state, buffer)

      wrap_entry =
        WrapMap.compute([line], content_width,
          breakindent: true,
          linebreak: true,
          tab_width: 2
        )
        |> hd()

      assert Enum.count(wrap_entry) > 2

      target_idx = 2
      target_row = Enum.at(wrap_entry, target_idx)
      BufferProcess.move_to(buffer, {0, target_row.byte_offset})

      {scrolls, state, _layout} = run_through_scroll(state)
      [{_win_id, scroll}] = Map.to_list(scrolls)
      assert scroll.viewport.visual_row_offset > 0

      {[_content], cursor_info, _state} = Content.build_content(state, scrolls)

      # The active window's cursor row accounts for the visual-row offset so the
      # cursor lands on the on-screen continuation slice, not the logical line top.
      assert %Cursor{row: row, col: col} = cursor_info
      assert row == target_idx - scroll.viewport.visual_row_offset
      assert col == scroll.gutter_w + target_row.indent_width
    end
  end
end
