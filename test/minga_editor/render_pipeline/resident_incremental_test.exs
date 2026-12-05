defmodule MingaEditor.RenderPipeline.ResidentIncrementalTest do
  @moduledoc "End-to-end checks for the incremental full-document residence build (#2658)."

  use ExUnit.Case, async: true

  alias MingaEditor.UI.Face.Registry, as: FaceRegistry
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.EditDelta
  alias Minga.Editing.Search.Index
  alias Minga.Events.BufferChangedEvent
  alias Minga.Frontend.Adapter.GUI.Caches, as: AdapterCaches
  alias Minga.Language.Highlight.Span, as: HighlightSpan
  alias Minga.Search.IndexOwner
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Layout
  alias MingaEditor.Mouse
  alias MingaEditor.Mouse.HitTest
  alias MingaEditor.Mouse.Target.Buffer, as: BufferTarget
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Mouse.TextEvent
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.Gutter.Authorship
  alias Minga.RenderModel.Window.Gutter.ResidentRows
  alias Minga.RenderModel.Window.ScrollPresentation
  alias Minga.Core.Decorations
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.BufferPrefetch
  alias MingaEditor.RenderPipeline.Classifier
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.Scroll
  alias MingaEditor.Renderer.BufferChanges
  alias Minga.Perf.ProductionGate
  alias MingaEditor.Renderer.RenderReceipt
  alias MingaEditor.Renderer.Submission
  alias MingaEditor.Renderer.State, as: RendererState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Highlighting
  alias MingaEditor.State.Parser
  alias MingaEditor.State.Render, as: EditorRender
  alias MingaEditor.GuiSearchWorkflow
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.HighlightHandler
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Search
  alias Minga.Mode.CommandState
  alias Minga.Core.WrapMap
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Renderer.WrapLayout
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.Theme
  alias Minga.Frontend.Adapter.GUI
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Test.HeadlessPort

  import MingaEditor.RenderPipeline.TestHelpers

  # Installs `spans` the way the buffer's published parse result does, as per-line records.
  # The records are for the buffer's current text and change sequence.
  defp with_spans(%Highlight{} = highlight, buffer, _version, spans) do
    {_version, sequence} = BufferProcess.sync_revision(buffer)
    lines = Minga.Test.LineSpansEncoder.encode(spans, BufferProcess.content(buffer))
    Minga.Test.HighlightFixture.put_lines(highlight, lines, sequence)
  end

  # Delivers one buffer change to the editor as the event bus does, so the highlight follows the edit.
  defp follow_edit(%{editor: editor} = state, %EditDelta{} = delta) do
    {version, sequence} = BufferProcess.sync_revision(editor.workspace.buffers.active)
    follow_edit(state, delta, {version, sequence})
  end

  # Delivers one buffer change that the buffer numbered `{version, sequence}` when it made it.
  defp follow_edit(%{editor: editor} = state, %EditDelta{} = delta, {version, sequence}) do
    buffer = editor.workspace.buffers.active

    event = %BufferChangedEvent{
      buffer: buffer,
      source: :user,
      delta: delta,
      version: version,
      sequence: sequence
    }

    {editor, _effects} = FileEventHandler.handle(editor, {:minga_event, :buffer_changed, event})
    %{state | editor: editor}
  end

  # Types `text` at the start of `line`, whose first byte is `byte`, and delivers the edit's buffer change.
  defp type_at(state, line, byte, text) do
    buffer = state.editor.workspace.buffers.active
    BufferProcess.move_to(buffer, {line, 0})
    :ok = BufferProcess.insert_text(buffer, text)
    follow_edit(state, EditDelta.insertion(byte, {line, 0}, text, {line, byte_size(text)}))
  end

  # Delivers a parse result of the buffer's current text through the highlight handler, as the buffer publishes it.
  defp deliver_parse(%{editor: editor} = state, spans) do
    buffer = editor.workspace.buffers.active
    highlight = Map.fetch!(editor.parser.highlighting.highlights, buffer)
    {_version, sequence} = BufferProcess.sync_revision(buffer)
    lines = Minga.Test.LineSpansEncoder.encode(spans, BufferProcess.content(buffer))
    names = highlight |> Highlight.capture_names() |> Tuple.to_list()

    event = %Minga.Events.BufferSyntaxEvent{
      buffer: buffer,
      syntax: Minga.Test.HighlightFixture.publication(names, lines, sequence),
      deltas: []
    }

    {editor, _effects} =
      HighlightHandler.handle(editor, {:minga_event, :buffer_syntax_changed, event})

    %{state | editor: editor}
  end

  defp scroll_input(input, layout) do
    {prefetched, input} = BufferPrefetch.prefetch_scrolls(input, layout)
    input = Input.record_frame_render_path(input, Classifier.classify(input, prefetched))
    Scroll.scroll_windows(input, layout, prefetched)
  end

  # Builds the active window's semantic model for one frame, returning the model
  # and the state carrying the updated resident build cache into the next frame.
  # Resets the per-frame rasterized counter because this helper manually enters
  # the Content stage outside `RenderPipeline.run_windows_pipeline/2`.
  defp build_frame(%EditorState{} = editor) do
    build_frame(%{
      editor: editor,
      renderer: RendererState.new(editor_pid: nil, pipeline: &RenderPipeline.run/1)
    })
  end

  defp build_frame(%{editor: editor, renderer: renderer} = state) do
    editor = MingaEditor.WindowFocus.remember_active_cursor(editor)
    intent = Intent.from_editor_state(editor)
    intent = if Map.get(state, :keyframe?, false), do: Intent.force_keyframe(intent), else: intent
    {renderer, input} = BufferChanges.prepare(renderer, intent)
    input = Content.reset_rows_rasterized(input)
    input = RenderPipeline.compute_layout(input)
    layout = Layout.get(input)

    input =
      case state do
        %{base_frame_seq: base} -> Input.with_base_frame_seq(input, base)
        _ -> input
      end

    {scrolls, input} = scroll_input(input, layout)
    {contents, cursor, output} = Content.build_content(input, scrolls)
    renderer = BufferChanges.commit(renderer, output, intent)
    receipt = RenderReceipt.from_output(output, 0, 0, 0)

    editor =
      EditorState.integrate_synchronous_renderer_receipt(
        editor,
        receipt,
        RenderReceipt.read_buffer_revisions(receipt)
      )

    model = contents |> List.first() |> Map.fetch!(:models) |> List.first()
    {model, %{editor: editor, renderer: renderer, output: output, cursor: cursor}}
  end

  # Two seed frames: a full-document keyframe, then a no-change reuse frame, so
  # the resident store and digest are warm before the assertion frame.
  defp warm(state) do
    {_model, state} = build_frame(state)
    {_model, state} = build_frame(state)
    state
  end

  # Plain text avoids asynchronous parser highlights, and these fixtures use
  # unwrapped rows so their splice budgets have exact logical-row counts.
  defp resident_state(line_count) do
    state = gui_state(content: long_content(line_count), rows: 12, cols: 60, filetype: :text)
    BufferProcess.set_option(state.workspace.buffers.active, :wrap, false)
    state
  end

  test "an unwrapped resident caret follows the tab cells in its displayed source row" do
    editor = gui_state(content: "\tX\nnext", rows: 12, cols: 40, filetype: :text)
    buffer = editor.workspace.buffers.active
    _ = BufferProcess.set_option(buffer, :wrap, false)
    _ = BufferProcess.set_option(buffer, :tab_width, 4)

    _ =
      BufferProcess.add_virtual_text(buffer, {0, 0},
        segments: [{"note", Minga.Core.Face.new()}],
        placement: :above
      )

    state = warm(editor)
    {on_tab, state} = build_frame(Map.put(state, :keyframe?, true))
    assert Enum.map(on_tab.rows, & &1.text) == ["note", "    X", "next"]
    assert %{row: 1, col: 0} = on_tab.resident_semantics.cursor

    :ok = BufferProcess.move_to(buffer, {0, 1})
    {after_tab, _state} = build_frame(state)
    assert %{row: 1, col: 4} = after_tab.resident_semantics.cursor
  end

  for {name, virtual_rows, scrollbar_width} <- [
        {"without a scrollbar", 0, 0},
        {"with virtual rows and a scrollbar", 8, 1}
      ] do
    test "cursor-only motion follows expanded tabs past the right edge and back #{name}" do
      tabs = String.duplicate("\t", 12)

      editor =
        base_state(
          content: tabs <> "X\n0123456789",
          rows: 8,
          cols: 26,
          filetype: :text,
          capabilities: %MingaEditor.Frontend.Capabilities{frontend_type: :tui, semantic_ui: true}
        )

      buffer = editor.workspace.buffers.active
      _ = BufferProcess.set_option(buffer, :wrap, false)
      _ = BufferProcess.set_option(buffer, :tab_width, 4)

      for index <- 1..unquote(virtual_rows)//1 do
        BufferProcess.add_virtual_text(buffer, {1, 0},
          segments: [{"virtual row #{index}", Minga.Core.Face.new()}],
          placement: :below
        )
      end

      {_first, state} = build_frame(editor)
      {initial, state} = build_frame(state)
      initial_presentation = ScrollPresentation.from_window(initial)

      adapter = AdapterCaches.record_window_rows(AdapterCaches.new(), initial)
      state = put_in(state.renderer.caches.adapter_gui_caches, adapter)
      state = Map.put(state, :base_frame_seq, 1)

      :ok = BufferProcess.move_to(buffer, {0, byte_size(tabs)})
      {right, state} = build_frame(state)
      expected_left = 49 - right.geometry.viewport.cols + unquote(scrollbar_width)
      assert %{row: 0, col: 48} = right.resident_semantics.cursor
      assert right.geometry.viewport.left == expected_left
      assert right.scroll_seq == initial.scroll_seq + 1
      assert right.rows == []

      {text_row, text_col, text_width, _height} = right.geometry.text_rect
      rightmost_cell = text_col + text_width - unquote(scrollbar_width) - 1
      assert %{row: ^text_row, col: ^rightmost_cell} = state.cursor

      assert %{
               anchor_left: ^expected_left,
               horizontal_pan_limit: ^expected_left,
               layout_generation: generation
             } = ScrollPresentation.from_window(right)

      assert generation == initial_presentation.layout_generation

      :ok = BufferProcess.move_to(buffer, {0, 0})
      {returned, state} = build_frame(state)
      assert %{row: 0, col: 0} = returned.resident_semantics.cursor

      assert %{anchor_left: 0, layout_generation: ^generation} =
               ScrollPresentation.from_window(returned)

      assert returned.scroll_seq == right.scroll_seq + 1
      assert %{row: ^text_row, col: ^text_col} = state.cursor
      assert returned.rows == []
    end
  end

  test "an unchanged resident pane sends full rows when it is absent from a nonzero frontend base" do
    {initial, state} = build_frame(resident_state(64))
    {_model, state} = build_frame(state)
    state = Map.put(state, :base_frame_seq, 22)

    {returning, _} = build_frame(state)
    assert Enum.map(returning.rows, & &1.text) == String.split(long_content(64), "\n")

    adapter = AdapterCaches.record_window_rows(AdapterCaches.new(), initial)
    state = put_in(state.renderer.caches.adapter_gui_caches, adapter)
    {present, _} = build_frame(state)
    assert present.rows == []
  end

  defp warm_review_pair do
    state = warm(resident_state(300))
    buffer = state.editor.workspace.buffers.active

    for {line, step} <- [{40, "first"}, {220, "second"}] do
      assert {:ok, _} =
               BufferProcess.replace_byte_range_if_version(
                 buffer,
                 BufferProcess.version(buffer),
                 {line, 0},
                 0,
                 "new ",
                 EditSource.minga("task", step)
               )
    end

    {initial, state} = build_frame(state)
    {buffer, initial, state}
  end

  @tag :tmp_dir
  test "visiting a diagnostic already under the caret brings it back into a wheel-detached view",
       %{tmp_dir: root} do
    for action <- [:next_diagnostic, :prev_diagnostic, :picker, :drawer] do
      editor = resident_state(100)
      buf = editor.workspace.buffers.active
      id = editor.workspace.windows.active
      path = Path.join(root, "#{action}.txt")
      :ok = BufferProcess.save_as(buf, path)
      uri = Minga.LSP.SyncServer.path_to_uri(path)
      state = warm(editor)
      editor = Mouse.handle_scroll_batch(state.editor, id, 34, :down)
      {away, state} = build_frame(%{state | editor: editor})
      assert away.geometry.viewport.top > 0
      refute away.cursor_visible

      # An unsuccessful jump leaves the user's scroll alone.
      editor = MingaEditor.Commands.execute(state.editor, :next_diagnostic)
      {still_away, state} = build_frame(%{state | editor: editor})
      assert still_away.geometry.viewport.top == away.geometry.viewport.top
      assert still_away.scroll_seq == away.scroll_seq

      Minga.Diagnostics.publish(:test, uri, [
        %Minga.Diagnostics.Diagnostic{
          range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 1},
          severity: :error,
          message: "only diagnostic"
        }
      ])

      on_exit(fn -> Minga.Diagnostics.clear(:test, uri) end)
      editor = visit_diagnostic(state.editor, action)
      {returned, _state} = build_frame(%{state | editor: editor})
      assert BufferProcess.cursor(buf) == {0, 0}

      assert returned.geometry.viewport.top == 0,
             "diagnostic visit via #{action} did not return to row 0"

      assert returned.cursor_visible
      assert returned.scroll_seq > away.scroll_seq
    end
  end

  defp visit_diagnostic(editor, :drawer) do
    editor
    |> MingaEditor.Commands.execute(:diagnostic_list)
    |> MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow.activate_selected()
  end

  defp visit_diagnostic(editor, :picker) do
    alias MingaEditor.UI.Picker.{Context, Sources}
    [item] = editor |> Context.from_editor_state() |> Sources.Diagnostics.candidates()
    Sources.Diagnostics.on_select(item, editor)
  end

  defp visit_diagnostic(editor, action), do: MingaEditor.Commands.execute(editor, action)

  test "horizontal wheel keeps an empty caret row detached until the caret moves" do
    editor =
      gui_state(content: "\n" <> String.duplicate("x", 80), rows: 8, cols: 26, filetype: :text)

    buffer = editor.workspace.buffers.active
    id = editor.workspace.windows.active
    assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)

    {initial, state} = build_frame(editor)
    editor = Mouse.handle_horizontal_pan(state.editor, id, 10, 1)
    {panned, state} = build_frame(%{state | editor: editor})

    assert %{top: 0, left: 10} = panned.geometry.viewport
    assert panned.scroll_seq == initial.scroll_seq

    assert %{can_pan_horizontally: true, horizontal_pan_ack: 1} =
             ScrollPresentation.from_window(panned)

    assert ScrollPresentation.from_window(panned).layout_generation ==
             ScrollPresentation.from_window(initial).layout_generation

    refute panned.cursor_visible
    assert BufferProcess.cursor(buffer) == {0, 0}

    assert :ok = BufferProcess.move_to(buffer, {1, 1})
    {following, state} = build_frame(state)
    assert %{top: 0, left: 0} = following.geometry.viewport
    assert following.scroll_seq > panned.scroll_seq
    assert following.cursor_visible

    editor = Mouse.handle_horizontal_pan(state.editor, id, -1, 2)
    {clamped, _state} = build_frame(%{state | editor: editor})
    assert %{anchor_left: 0, horizontal_pan_ack: 2} = ScrollPresentation.from_window(clamped)
  end

  test "a windowed caret keeps its source coordinate when the committed horizontal clip hides it" do
    content = String.duplicate("x", 80) <> :binary.copy("\n", 65_536)
    editor = gui_state(content: content, rows: 8, cols: 26, filetype: :text)
    buffer = editor.workspace.buffers.active
    assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
    {initial, state} = build_frame(editor)
    assert initial.row_store_mode == :windowed
    editor = Mouse.handle_horizontal_pan(state.editor, editor.workspace.windows.active, 10, 1)

    assert {%{row_store_mode: :windowed, cursor_visible: false, accessibility_cursor: {0, 0}},
            _state} = build_frame(%{state | editor: editor})
  end

  test "horizontal pan ignores long overscan rows and caps at the visible right edge" do
    long = String.duplicate("x", 80)
    content = :binary.copy("abc\n", 7) <> long <> :binary.copy("\nabc", 20)

    editor =
      base_state(
        content: content,
        rows: 8,
        cols: 26,
        filetype: :text,
        capabilities: %MingaEditor.Frontend.Capabilities{frontend_type: :tui, semantic_ui: true}
      )

    buffer = editor.workspace.buffers.active
    id = editor.workspace.windows.active
    assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
    {first, state} = build_frame(editor)
    assert Enum.any?(first.rows, &(&1.text == long))
    assert %{anchor_left: 0, horizontal_pan_limit: 0} = ScrollPresentation.from_window(first)

    editor = Mouse.handle_horizontal_pan(state.editor, id, 100, 1)
    {clamped, state} = build_frame(%{state | editor: editor})
    assert %{anchor_left: 0, horizontal_pan_ack: 1} = ScrollPresentation.from_window(clamped)

    editor = Mouse.handle_scroll_batch(state.editor, id, 7, :down)
    {wide, state} = build_frame(%{state | editor: editor})
    limit = 80 - wide.geometry.viewport.cols + 1
    assert %{horizontal_pan_limit: ^limit} = ScrollPresentation.from_window(wide)
    editor = Mouse.handle_horizontal_pan(state.editor, id, 100, 2)
    {panned, _state} = build_frame(%{state | editor: editor})
    assert %{anchor_left: ^limit, horizontal_pan_ack: 2} = ScrollPresentation.from_window(panned)
  end

  test "wrapped wheel reaches the final continuation without changing the cursor or resending rows" do
    editor =
      gui_state(content: String.duplicate("x", 256) <> "TAIL", rows: 8, cols: 26, filetype: :text)

    buffer = editor.workspace.buffers.active
    assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
    assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)
    id = editor.workspace.windows.active

    {first, state} = build_frame(editor)
    assert first.row_store_mode == :windowed
    {promoted, state} = build_frame(state)
    assert {:resident, total_rows} = promoted.row_store_mode
    fitted = promoted.geometry.viewport.rows
    assert total_rows > fitted + 1
    assert Enum.any?(promoted.rows, &String.ends_with?(&1.text, "TAIL"))

    editor = Mouse.handle_scroll_batch(state.editor, id, 1, :down)
    {advanced, state} = build_frame(%{state | editor: editor})
    assert %{top: 0, visual_row_offset: 1} = advanced.geometry.viewport
    assert advanced.scroll_seq == promoted.scroll_seq
    assert %{splices: []} = advanced.row_delta
    assert state.output.caches.frame_render_path == :patch
    assert state.output.caches.frame_rows_rasterized == 0

    editor = Mouse.handle_scroll_batch(state.editor, id, 100, :down)
    {bottom, state} = build_frame(%{state | editor: editor})

    # The only line is taller than the pane, so the wheel stops with its last row on the bottom row
    # (`Viewport.last_scroll_top/3`): going on would hide the line it is reading.
    assert %{top: 0, visual_row_offset: offset} = bottom.geometry.viewport
    assert offset == total_rows - fitted
    assert %{splices: []} = bottom.row_delta
    assert state.output.caches.frame_render_path == :full
    assert state.output.caches.frame_rows_rasterized == 0

    editor = Mouse.handle_scroll_batch(state.editor, id, -1, :up)
    {reversed, _state} = build_frame(%{state | editor: editor})
    assert reversed.geometry.viewport.visual_row_offset == total_rows - fitted - 1
    assert BufferProcess.cursor(buffer) == {0, 0}
  end

  test "thumb rank reaches a continuation and rejects an obsolete layout without moving the cursor" do
    editor = gui_state(content: String.duplicate("x", 256), rows: 5, cols: 20, filetype: :text)
    buffer = editor.workspace.buffers.active
    id = editor.workspace.windows.active
    assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
    assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)
    {_first, state} = build_frame(editor)
    {frame, state} = build_frame(state)
    renderer = RendererState.acknowledge_text_presentations(state.renderer, state.output)
    presentation = frame.text_presentation_id

    assert {:ok, renderer} =
             RendererState.text_presentation_state(renderer, id, presentation, :active)

    reader = RendererState.text_interaction_reader(renderer)

    editor = %{
      state.editor
      | render: EditorRender.connect_renderer(state.editor.render, self(), reader)
    }

    # A drag past the end stops where the wheel stops: the only line is taller than the pane, so with its last row on
    # the bottom row.
    assert {:resident, rows} = frame.row_store_mode
    bottom = rows - frame.geometry.viewport.rows
    assert bottom > 0

    assert {:ok, action} =
             MingaEditor.Frontend.Protocol.GUI.decode_gui_action(
               Minga.Protocol.Opcodes.gui_action_scroll_to_visual_rank(),
               <<id::16, presentation::64, rows::32>>
             )

    editor = GuiActionHandler.dispatch(editor, action)
    assert %{top: 0, visual_row_offset: ^bottom} = editor.workspace.windows.map[id].viewport
    {after_drag, _state} = build_frame(%{state | editor: editor})
    assert after_drag.scroll_seq == frame.scroll_seq
    assert BufferProcess.cursor(buffer) == {0, 0}

    # An authoritative request can leave the top unchanged but still supersedes
    # a drag release from the frame on screen.
    jumped = %{editor | workspace: SessionState.mark_authoritative_scroll(editor.workspace)}
    old_release = {:scroll_to_visual_rank, id, presentation, 0}
    assert GuiActionHandler.dispatch(jumped, old_release) == jumped

    {jump_frame, jump_state} = build_frame(%{state | editor: jumped})
    refute jump_frame.text_presentation_id == presentation
    RendererState.acknowledge_text_presentations(jump_state.renderer, jump_state.output)
    assert GuiActionHandler.dispatch(jumped, old_release) == jumped

    assert {:ok, :absolute} = BufferProcess.set_option(buffer, :line_numbers, :absolute)

    assert GuiActionHandler.dispatch(editor, {:scroll_to_visual_rank, id, presentation, 0}) ==
             editor

    assert BufferProcess.cursor(buffer) == {0, 0}
  end

  test "windowed wheel reuses complete wrap counts until the source or width changes" do
    # Make the source ineligible for residence without storing a giant line.
    last_line = 65_536
    tail = String.duplicate("x", 1024) <> "TAIL"

    editor =
      gui_state(
        content: :binary.copy("\n", last_line) <> tail,
        rows: 8,
        cols: 26,
        filetype: :text
      )

    buffer = editor.workspace.buffers.active
    id = editor.workspace.windows.active
    assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
    assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
    assert {:ok, :absolute} = BufferProcess.set_option(buffer, :line_numbers, :absolute)
    assert :ok = BufferProcess.move_to(buffer, {last_line, 0})

    editor = editor |> simulate_scroll(last_line) |> RenderPipeline.compute_layout()
    editor = Mouse.handle_scroll_batch(editor, id, 1, :down)
    {initial, state} = publish_windowed_frame(editor)
    assert initial.row_store_mode == :windowed

    assert %{top: ^last_line, visual_row_offset: 1, rows: fitted, cols: narrow} =
             initial.geometry.viewport

    source = BufferProcess.render_snapshot(buffer, 0, 0)
    oracle = MingaEditor.Frontend.Capabilities.width_oracle(editor.frontend.capabilities)
    basis = WrapLayout.basis(source, narrow, oracle, last_line)
    reader = state.editor.render.text_interaction_reader
    total = ceil_div(byte_size(tail), narrow)

    assert %{^last_line => ^total} =
             Reader.windowed_wrap_counts(reader, id, buffer, source.version, basis)

    session = :trace.session_create(:windowed_wheel_wraps, buffer, [])

    try do
      assert 1 = :trace.process(session, self(), true, [:call])

      state =
        Enum.reduce(2..3, state, fn expected, state ->
          {editor, editor_wraps} =
            count_wraps(session, fn -> Mouse.handle_scroll_batch(state.editor, id, 1, :down) end)

          # Missing counts for the bounded slice before the cached final line
          # are allowed; wrapping the final line again is not.
          assert editor_wraps <= fitted - 1

          {{frame, state}, renderer_wraps} =
            count_wraps(session, fn -> publish_windowed_frame(%{state | editor: editor}) end)

          assert renderer_wraps == 0
          assert %{top: ^last_line, visual_row_offset: ^expected} = frame.geometry.viewport
          refute frame.cursor_visible
          state
        end)

      editor = Mouse.handle_scroll_batch(state.editor, id, total, :down)
      {bottom, state} = publish_windowed_frame(%{state | editor: editor})

      # The last line is taller than the pane, so the wheel stops with its last row on the bottom row.
      assert bottom.geometry.viewport.visual_row_offset == total - fitted
      assert String.ends_with?(Enum.map_join(bottom.rows, & &1.text), "TAIL")
      assert BufferProcess.cursor(buffer) == {last_line, 0}

      assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)

      wide =
        narrow + Gutter.total_width(:absolute, last_line + 1) -
          Gutter.total_width(:none, last_line + 1)

      wide_bottom = ceil_div(byte_size(tail), wide) - 1

      {editor, cold_wraps} =
        count_wraps(session, fn -> Mouse.handle_scroll_batch(state.editor, id, 1, :down) end)

      assert cold_wraps > fitted - 1
      assert editor.workspace.windows.map[id].viewport.visual_row_offset == wide_bottom

      {{reflowed, state}, reflow_wraps} =
        count_wraps(session, fn -> publish_windowed_frame(%{state | editor: editor}) end)

      assert reflow_wraps >= 2
      assert reflowed.geometry.viewport.visual_row_offset == wide_bottom
      assert %{} == Reader.windowed_wrap_counts(reader, id, buffer, source.version, basis)

      shorter = String.duplicate("s", wide * (fitted + 2)) <> "END"
      assert :ok = BufferProcess.replace_lines(buffer, last_line, last_line, shorter)
      # The shorter line has `fitted + 3` rows, so its last row is offset `fitted + 2`.
      editor = Mouse.handle_scroll_batch(state.editor, id, 1, :down)
      assert editor.workspace.windows.map[id].viewport.visual_row_offset == fitted + 2

      {{edited, state}, edited_wraps} =
        count_wraps(session, fn -> publish_windowed_frame(%{state | editor: editor}) end)

      assert edited_wraps >= 2
      last_offset = fitted + 2
      assert %{top: ^last_line, visual_row_offset: ^last_offset} = edited.geometry.viewport
      assert String.ends_with?(Enum.map_join(edited.rows, & &1.text), "END")

      source = BufferProcess.render_snapshot(buffer, 0, 0)
      basis = WrapLayout.basis(source, wide, oracle, last_line)

      assert %{^last_line => _} =
               Reader.windowed_wrap_counts(reader, id, buffer, source.version, basis)

      replacement = String.duplicate("p", wide * 3) <> "PREVIEW"
      command = CommandState.new("%s/END/#{replacement}/")
      workspace = SessionState.transition_mode(state.editor.workspace, :command, command)
      editor = RenderPipeline.compute_layout(%{state.editor | workspace: workspace})
      editor = Mouse.handle_scroll_batch(editor, id, total, :down)
      assert editor.workspace.windows.map[id].viewport.visual_row_offset > 3
      {preview, _state} = publish_windowed_frame(%{state | editor: editor})
      assert String.ends_with?(Enum.map_join(preview.rows, & &1.text), "PREVIEW")
      assert Reader.windowed_wrap_counts(reader, id, buffer, source.version, basis) == %{}
    after
      :trace.session_destroy(session)
    end
  end

  defp publish_windowed_frame(input) do
    {model, %{editor: editor, renderer: renderer, output: output} = state} = build_frame(input)
    renderer = RendererState.acknowledge_text_presentations(renderer, output)
    reader = RendererState.text_interaction_reader(renderer)
    render = EditorRender.connect_renderer(editor.render, self(), reader)
    {model, %{state | editor: %{editor | render: render}, renderer: renderer}}
  end

  defp count_wraps(session, fun) do
    mfas = [{WrapMap, :compute, 3}, {WrapMap, :count_rows, 3}]

    Enum.each(mfas, fn mfa ->
      assert 1 = :trace.function(session, mfa, true, [:call_time])
    end)

    result = fun.()
    pid = self()

    count =
      Enum.reduce(mfas, 0, fn mfa, total ->
        {:call_time, calls} = :trace.info(session, mfa, :call_time)
        {^pid, count, _, _} = List.keyfind(calls, pid, 0, {pid, 0, 0, 0})
        total + count
      end)

    {result, count}
  end

  defp ceil_div(size, width), do: div(size + width - 1, width)

  test "growing a wrapped line splices its visual group and preserves the unchanged suffix" do
    editor = gui_state(content: "alpha\nbeta\ntail", rows: 6, cols: 20, filetype: :text)
    buffer = editor.workspace.buffers.active
    assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
    {_first, state} = build_frame(editor)
    {initial, state} = build_frame(state)
    assert initial.row_store_mode == {:resident, 3}
    assert [_alpha, _beta, %{row_id: tail_id, text: "tail"}] = initial.rows

    BufferProcess.insert_text(buffer, String.duplicate("x", 120))
    {edited, state} = build_frame(state)
    refute edited.full_refresh
    assert [%{start_index: 0, delete_count: 1, insert_rows: inserted}] = edited.row_delta.splices
    assert [_, _ | _] = inserted
    assert edited.row_delta.result_row_count == 2 + length(inserted)
    {recovered, _state} = build_frame(Map.put(state, :keyframe?, true))
    assert Enum.any?(recovered.rows, &match?(%{row_id: ^tail_id, text: "tail"}, &1))
  end

  describe "cursor motion classification" do
    for {style, without_retained_rows} <- [absolute: :patch, relative: :full, hybrid: :full] do
      test "#{style} line numbers preserve the frame path and zero-row reuse" do
        editor = resident_state(30)
        buffer = editor.workspace.buffers.active
        id = editor.workspace.windows.active
        style = unquote(style)
        assert {:ok, ^style} = BufferProcess.set_option(buffer, :line_numbers, style)
        assert {:ok, 0} = BufferProcess.set_option(buffer, :scroll_margin, 0)
        assert :ok = BufferProcess.move_to(buffer, {1, 0})

        {_first, state} = build_frame(editor)
        {promoted, state} = build_frame(state)
        assert promoted.row_store_mode == {:resident, 30}
        assert map_size(state.output.windows.map[id].render_cache.retained_rows) > 0

        assert :ok = BufferProcess.move_to(buffer, {2, 0})
        {stepped, state} = build_frame(state)
        assert stepped.geometry.viewport.top == promoted.geometry.viewport.top
        assert stepped.gutter.cursor_line == 2
        refute stepped.full_refresh
        assert state.output.caches.frame_render_path == :patch
        assert state.output.caches.frame_rows_rasterized == 0
        assert state.output.windows.map[id].render_cache.retained_rows == %{}

        assert :ok = BufferProcess.move_to(buffer, {3, 0})
        {stepped, state} = build_frame(state)
        assert stepped.geometry.viewport.top == promoted.geometry.viewport.top
        assert stepped.gutter.cursor_line == 3
        refute stepped.full_refresh
        assert state.output.caches.frame_render_path == unquote(without_retained_rows)
        assert state.output.caches.frame_rows_rasterized == 0
      end
    end
  end

  describe "digest consistency" do
    test "promotion replaces storage while preserving durable content identity" do
      {first, state} = build_frame(resident_state(300))
      assert first.row_store_mode == :windowed
      {promoted, state} = build_frame(state)
      assert promoted.row_store_mode == {:resident, 300}
      assert promoted.content_epoch == first.content_epoch
      assert promoted.full_refresh
      {unchanged, _state} = build_frame(state)
      assert unchanged.content_epoch == promoted.content_epoch
      refute unchanged.full_refresh
      assert unchanged.row_delta.splices == []
    end

    test "unchanged resident frames preserve gutter rows after promotion" do
      {model, _state} = build_frame(warm(resident_state(300)))

      assert model.row_delta.splices == []
      assert %ResidentRows{line_count: 300, overrides: []} = model.gutter.entries
      assert model.row_store_mode == {:resident, 300}
      presentation = ScrollPresentation.from_window(model)
      assert {presentation.overscan_start_line, presentation.overscan_end_line} == {0, 300}
    end

    test "content_digest always equals a from-scratch digest of the emitted rows" do
      # First-paint-then-promote (#2679): warm one frame so residence is promoted.
      {model, _state} = build_frame(warm(resident_state(300)))

      refute is_nil(model.content_digest)
      assert model.row_delta.splices == []
      assert model.rows == []
    end

    test "an off-screen single-line edit splices one row and the digest tracks it" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active

      {before_model, state} = build_frame(state)
      before_digest = before_model.content_digest

      # Edit an off-screen line (viewport shows the top; line 250 is resident but
      # far below the fold).
      BufferProcess.move_to(buffer, {250, 0})
      BufferProcess.insert_text(buffer, "Z")

      {after_model, state} = build_frame(state)

      # The edited resident row's content changed, and the digest moved with it,
      # so the frame-emit gate fires rather than dropping a needed frame.
      assert after_model.content_digest != before_digest

      assert [%{start_index: 250, delete_count: 1, insert_rows: [row]}] =
               after_model.row_delta.splices

      assert row.buf_line == 250
      assert after_model.row_delta.base_row_count == 300
      assert after_model.row_delta.result_row_count == 300

      resident =
        Map.fetch!(state.renderer.resident_windows, state.editor.workspace.windows.active)

      assert {:ok, %VisualRow{buf_line: 250, row: %Row{buf_line: 250} = payload_row}} =
               ResidentStore.payload_at(resident.render_cache.resident_build.store, 250)

      assert payload_row.row_id == row.row_id
      assert payload_row.content_hash == row.content_hash
    end

    test "a warm no-edit frame never fetches the full resident document" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active

      calls = trace_buffer_calls(buffer, fn -> build_frame(state) end)

      refute Enum.any?(calls.messages, fn
               {:render_lines, _version, 0, 300} -> true
               _ -> false
             end)

      assert Enum.all?(calls.messages, fn
               {:render_lines, _version, _first, count} -> count <= 12
               _ -> true
             end)
    end

    test "an ordinary resident edit uses one atomic consume snapshot and no render_lines" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active

      BufferProcess.move_to(buffer, {150, 0})
      BufferProcess.insert_text(buffer, "Z")

      calls = trace_buffer_calls(buffer, fn -> build_frame(state) end)

      assert Enum.count(calls.messages, &match?({:renderer_consume, _}, &1)) == 1
      refute Enum.any?(calls.messages, &match?({:render_lines, _, _, _}, &1))
      refute Enum.any?(calls.messages, &match?(:version, &1))
    end

    test "a pure cursor move reuses the resident rows and leaves the digest unchanged" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active

      {before_model, state} = build_frame(state)
      BufferProcess.move_to(buffer, {120, 0})
      {after_model, _state} = build_frame(state)

      assert after_model.content_digest == before_model.content_digest
      assert after_model.row_delta.splices == []
      assert after_model.rows == []
    end
  end

  describe "resident presentation oracle" do
    test "encoded partial updates display the same grid as complete frames" do
      incremental_port =
        start_supervised!(
          Supervisor.child_spec({HeadlessPort, width: 60, height: 14}, id: :incremental)
        )

      fresh_port =
        start_supervised!(
          Supervisor.child_spec({HeadlessPort, width: 60, height: 14}, id: :fresh)
        )

      state = warm(resident_state(300))

      operations = [
        :recovery,
        :unchanged,
        :scroll,
        :insert_many,
        :unchanged,
        :delete_many,
        :sign,
        :clear_sign,
        :search,
        :text_style,
        :unchanged,
        :recovery
      ]

      Enum.reduce(Enum.with_index(operations, 1), {state, Caches.new()}, fn {operation, seq},
                                                                            {state, caches} ->
        state = perform_presentation_operation(state, operation)
        {model, state} = build_frame(state)
        fresh = fresh_resident_frame(state.editor)
        caches = if operation == :recovery, do: Caches.new(), else: caches
        {commands, caches} = GUI.encode_windows([model], caches)
        {fresh_commands, _} = GUI.encode_windows([fresh], Caches.new())
        base = if operation == :recovery, do: 0, else: seq - 1
        :accepted = HeadlessPort.send_transaction(incremental_port, seq, base, 0, commands)
        :accepted = HeadlessPort.send_transaction(fresh_port, seq, 0, 0, fresh_commands)

        assert HeadlessPort.production_state(incremental_port).outcome == :accepted,
               inspect(operation)

        assert HeadlessPort.production_state(fresh_port).outcome == :accepted, inspect(operation)

        assert HeadlessPort.get_screen(incremental_port).grid ==
                 HeadlessPort.get_screen(fresh_port).grid,
               inspect(operation)

        {state, Caches.acknowledge_pending_window_deltas(caches)}
      end)
    end

    test "deep-scroll reuse resolves cursor columns from the current resident viewport" do
      content =
        Enum.join(List.duplicate("x", 40) ++ List.duplicate(String.duplicate("l", 80), 260), "\n")

      editor = gui_state(content: content, rows: 12, cols: 60, filetype: :text)
      BufferProcess.set_option(editor.workspace.buffers.active, :wrap, false)
      state = warm(editor)
      BufferProcess.move_to(editor.workspace.buffers.active, {120, 40})
      {incremental, state} = build_frame(state)
      fresh = fresh_resident_frame(state.editor)
      assert incremental.cursor_col == 40
      assert incremental.cursor_col == fresh.cursor_col
      assert incremental.row_delta.splices == []
    end

    test "partial updates match a fresh render through motion, edits, signs, and recovery" do
      state = warm(resident_state(300))
      initial = fresh_resident_frame(state.editor)

      operations = [
        :unchanged,
        :scroll,
        :insert,
        :unchanged,
        :delete,
        :sign,
        :unchanged,
        :scroll,
        :clear_sign,
        :search,
        :unchanged,
        :text_style,
        :recovery,
        :unchanged
      ]

      Enum.reduce(operations, {state, initial.rows}, fn operation, {state, rows} ->
        state = perform_presentation_operation(state, operation)
        {incremental, state} = build_frame(state)
        oracle = fresh_resident_frame(state.editor)
        rows = apply_row_update(rows, incremental)

        assert length(rows) == length(oracle.rows),
               "#{operation}: incremental #{length(rows)} rows, fresh #{length(oracle.rows)} rows"

        assert Enum.map(rows, &{&1.text, &1.spans}) == Enum.map(oracle.rows, &{&1.text, &1.spans}),
               inspect(operation)

        assert incremental.accessibility_cursor == oracle.accessibility_cursor, inspect(operation)
        assert incremental.row_store_mode == oracle.row_store_mode
        assert gutter_projection(incremental) == gutter_projection(oracle), inspect(operation)
        assert scroll_projection(incremental) == scroll_projection(oracle), inspect(operation)

        {state, rows}
      end)
    end

    test "a sign-only change and its removal update the complete resident gutter" do
      state = warm(resident_state(300))
      state = perform_presentation_operation(state, :sign)
      {signed, state} = build_frame(state)
      assert %ResidentRows{overrides: [entry]} = signed.gutter.entries
      assert signed.row_delta.splices == []
      assert {entry.buf_line, entry.sign_type, entry.sign_text} == {220, :annotation, "!"}

      {reused, state} = build_frame(state)
      assert reused.rows == []
      assert reused.gutter.entries == signed.gutter.entries

      state = perform_presentation_operation(state, :clear_sign)
      {cleared, _state} = build_frame(state)
      assert %ResidentRows{line_count: 300, overrides: []} = cleared.gutter.entries
    end

    test "windowed scrolling inside the same ribbon reuses its observed source rows" do
      editor = gui_state(content: long_content(66_000), rows: 12, cols: 60, filetype: :text)
      buffer = editor.workspace.buffers.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)

      for line <- 0..29 do
        source = EditSource.minga("task", "step-#{line}")

        assert {:ok, _} =
                 BufferProcess.replace_byte_range_if_version(
                   buffer,
                   BufferProcess.version(buffer),
                   {line, 0},
                   0,
                   "X",
                   source
                 )
      end

      assert :ok = BufferProcess.move_to(buffer, {0, 0})
      {marked, state} = build_frame(editor)
      assert marked.row_store_mode == :windowed
      assert [{:text, _unit, {0, 0}, 29}] = marks = Authorship.regions(marked.gutter.authorship)

      assert :ok = BufferProcess.move_to(buffer, {10, 0})
      editor = simulate_scroll(state.editor, 5)
      calls = trace_buffer_calls(buffer, fn -> build_frame(%{state | editor: editor}) end)
      {scrolled, _} = calls.result
      assert scrolled.row_store_mode == :windowed
      assert scrolled.geometry.viewport.top > marked.geometry.viewport.top
      assert length(scrolled.gutter.entries) == length(scrolled.rows)

      assert Enum.map(scrolled.gutter.entries, & &1.buf_line) ==
               Enum.map(scrolled.rows, & &1.buf_line)

      assert Enum.all?(scrolled.gutter.entries, &is_atom(&1.sign_type))
      assert Authorship.regions(scrolled.gutter.authorship) == marks
      refute Enum.any?(calls.messages, &match?({:render_review_regions, _, _}, &1))
    end

    test "a distant authored region and sign coexist without resending resident text on Keep" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      source = EditSource.minga("task", "step")

      assert {:ok, _} =
               BufferProcess.replace_byte_range_if_version(
                 buffer,
                 BufferProcess.version(buffer),
                 {220, 0},
                 0,
                 "fresh\nmore ",
                 source
               )

      state = perform_presentation_operation(state, :sign)
      {marked, state} = build_frame(state)
      assert [{:text, _unit, {220, 0}, 221}] = Authorship.regions(marked.gutter.authorship)
      assert %ResidentRows{overrides: [entry]} = marked.gutter.entries
      assert {entry.buf_line, entry.sign_type, entry.sign_text} == {220, :annotation, "!"}

      warm_calls = trace_buffer_calls(buffer, fn -> build_frame(state) end)
      {unchanged, state} = warm_calls.result
      assert unchanged.rows == []
      assert unchanged.gutter.authorship == marked.gutter.authorship
      refute Enum.any?(warm_calls.messages, &match?({:render_review_regions, _, _}, &1))

      assert {:ok, target, {:minga, "task"}, 1} = Minga.Buffer.prepare_review(buffer, :latest)
      assert :ok = Minga.Buffer.decide_review(buffer, target, :keep)
      keep_calls = trace_buffer_calls(buffer, fn -> build_frame(state) end)
      {kept, _state} = keep_calls.result

      assert Authorship.regions(kept.gutter.authorship) == [{:kept, {220, 0}, 221}]
      assert kept.gutter.entries == marked.gutter.entries
      assert kept.content_epoch == marked.content_epoch
      assert kept.text_presentation_id == unchanged.text_presentation_id
      assert kept.rows == []
      refute Enum.any?(keep_calls.messages, &match?({:render_lines, _, _, 301}, &1))

      assert [{:render_review_regions, _, [{219, 222}]}] =
               Enum.filter(keep_calls.messages, &match?({:render_review_regions, _, _}, &1))
    end

    test "a discarded frame does not lose disjoint Keep patches based on the last accepted frame" do
      {buffer, initial, state} = warm_review_pair()

      assert [{:text, _, {40, 0}, 40}, {:text, _, {220, 0}, 220}] =
               before = Authorship.regions(initial.gutter.authorship)

      assert {:ok, first, _, 1} =
               Minga.Buffer.prepare_review(buffer, {:step, {:minga, "task", "first"}})

      assert :ok = Minga.Buffer.decide_review(buffer, first, :keep)

      {observed, _discarded} =
        BufferChanges.prepare(state.renderer, Intent.from_editor_state(state.editor))

      assert {:ok, second, _, 1} =
               Minga.Buffer.prepare_review(buffer, {:step, {:minga, "task", "second"}})

      assert :ok = Minga.Buffer.decide_review(buffer, second, :keep)

      calls = trace_buffer_calls(buffer, fn -> build_frame(%{state | renderer: observed}) end)
      {latest, _state} = calls.result
      kept = [{:kept, {40, 0}, 40}, {:kept, {220, 0}, 220}]
      assert Authorship.regions(latest.gutter.authorship) == kept

      assert {:patch, _, _, ^kept, ^before} =
               Authorship.update(initial.gutter.authorship, latest.gutter.authorship)

      assert [{:render_review_regions, _, [{39, 41}, {219, 221}]}] =
               Enum.filter(calls.messages, &match?({:render_review_regions, _, _}, &1))
    end

    test "ordinary typing updates only the touched authored rows" do
      {buffer, initial, state} = warm_review_pair()

      assert [{:text, near, {40, 0}, 40}, {:text, far, {220, 0}, 220}] =
               Authorship.regions(initial.gutter.authorship)

      BufferProcess.move_to(buffer, {40, 0})
      BufferProcess.insert_text(buffer, "!")
      calls = trace_buffer_calls(buffer, fn -> build_frame(state) end)
      {latest, _state} = calls.result

      assert Authorship.regions(latest.gutter.authorship) == [
               {:you, {40, 0}, 40},
               {:text, near, {40, 1}, 40},
               {:text, far, {220, 0}, 220}
             ]

      assert [{:render_review_regions, _, [{39, 41}]}] =
               Enum.filter(calls.messages, &match?({:render_review_regions, _, _}, &1))

      assert {:patch, _, _, added, [{:text, ^near, {40, 0}, 40}]} =
               Authorship.update(initial.gutter.authorship, latest.gutter.authorship)

      assert MapSet.new(added) == MapSet.new([{:you, {40, 0}, 40}, {:text, near, {40, 1}, 40}])
    end

    test "a newline after a dropped Keep shifts far marks without rereading them" do
      {buffer, initial, state} = warm_review_pair()

      assert [{:text, _, {40, 0}, 40}, {:text, far, {220, 0}, 220}] =
               before = Authorship.regions(initial.gutter.authorship)

      assert {:ok, target, _, 1} =
               Minga.Buffer.prepare_review(buffer, {:step, {:minga, "task", "first"}})

      assert :ok = Minga.Buffer.decide_review(buffer, target, :keep)

      {observed, _discarded} =
        BufferChanges.prepare(state.renderer, Intent.from_editor_state(state.editor))

      BufferProcess.move_to(buffer, {10, 0})
      BufferProcess.insert_text(buffer, "\n")
      calls = trace_buffer_calls(buffer, fn -> build_frame(%{state | renderer: observed}) end)
      {latest, _state} = calls.result
      current = [{:you, {10, 0}, 10}, {:kept, {41, 0}, 41}, {:text, far, {221, 0}, 221}]
      assert Authorship.regions(latest.gutter.authorship) == current

      assert {:patch, _, _, added, ^before} =
               Authorship.update(initial.gutter.authorship, latest.gutter.authorship)

      assert MapSet.new(added) == MapSet.new(current)

      assert [{:render_review_regions, _, [{9, 12}, {40, 42}]}] =
               Enum.filter(calls.messages, &match?({:render_review_regions, _, _}, &1))
    end

    test "a text composition change fetches complete source before replacing residence" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      state = perform_presentation_operation(state, :text_style)
      calls = trace_buffer_calls(buffer, fn -> build_frame(state) end)
      assert Enum.any?(calls.messages, &match?({:render_lines, _, 0, 300}, &1))
    end

    test "offscreen search hydration uses complete context and then reuses it" do
      state = warm(resident_state(300))
      state = perform_presentation_operation(state, :scroll)
      state = perform_presentation_operation(state, :search)
      {model, state} = build_frame(state)
      fresh = fresh_resident_frame(state.editor)
      assert Enum.at(model.rows, 220).spans == Enum.at(fresh.rows, 220).spans
      assert Enum.any?(Enum.at(model.rows, 220).spans, &(&1.bg not in [nil, 0]))
      {reused, state} = build_frame(state)
      assert reused.row_delta.splices == []

      calls =
        trace_buffer_calls(state.editor.workspace.buffers.active, fn -> build_frame(state) end)

      refute Enum.any?(calls.messages, &match?({:render_lines, _, 0, 300}, &1))
    end

    test "GUI Find stays ready after an edit that moves the version but changes no text" do
      state = resident_state(300) |> install_gui_search("line 221:") |> warm()
      buffer = state.editor.workspace.buffers.active
      {_version, before} = BufferProcess.sync_revision(buffer)

      {:ok, _message} = BufferProcess.find_and_replace(buffer, "line 50:", "line 50:", :user)
      {version, sequence} = BufferProcess.sync_revision(buffer)
      assert {:ok, ^sequence, [delta]} = BufferProcess.changes_since(buffer, before)

      event = %BufferChangedEvent{
        buffer: buffer,
        source: :user,
        delta: delta,
        version: version,
        sequence: sequence
      }

      editor = GuiSearchWorkflow.buffer_changed(state.editor, event)

      assert {:ok, _generation} =
               MingaEditor.State.Search.Session.ready_generation(
                 editor.workspace.search.gui_search,
                 buffer,
                 {version, sequence}
               )
    end

    test "indexed GUI search survives an unrelated edit and a query generation replaces it" do
      state = resident_state(300) |> install_gui_search("line 221:") |> warm()
      buffer = state.editor.workspace.buffers.active

      assert resident_row_has_background?(state, 220)

      BufferProcess.move_to(buffer, {100, 0})
      :ok = BufferProcess.insert_text(buffer, "Z")
      {version, sequence} = BufferProcess.sync_revision(buffer)
      delta = EditDelta.insertion(0, {100, 0}, "Z", {100, 1})

      editor =
        GuiSearchWorkflow.buffer_changed(
          state.editor,
          %BufferChangedEvent{
            buffer: buffer,
            source: :user,
            delta: delta,
            version: version,
            sequence: sequence
          }
        )

      {edited, state} = build_frame(%{state | editor: editor})
      assert Enum.map(edited.row_delta.splices, & &1.start_index) == [100]
      assert resident_row_has_background?(state, 220)

      old_generation = state.editor.workspace.search.gui_search.result |> elem(1)
      pending = begin_gui_query(state, "line 222:")
      {_cleared, pending} = build_frame(pending)
      refute resident_row_has_background?(pending, 220)

      state = complete_gui_query(pending)
      assert IndexOwner.matches_in_range(old_generation, 220, 220) == :stale

      {recomposed, state} = build_frame(state)
      assert recomposed.row_delta == nil
      refute resident_row_has_background?(state, 220)
      assert resident_row_has_background?(state, 221)
    end

    test "hydration reapplies substitute preview to the complete source" do
      state = warm(resident_state(300))
      state = perform_presentation_operation(state, :scroll)
      mode = Minga.Mode.CommandState.new("%s/line 221:/replacement/g")

      workspace =
        MingaEditor.Session.State.transition_mode(state.editor.workspace, :command, mode)

      state = %{state | editor: %{state.editor | workspace: workspace}}
      {model, state} = build_frame(state)
      fresh = fresh_resident_frame(state.editor)
      assert Enum.at(model.rows, 220).text =~ "replacement"

      assert Enum.map(model.rows, &{&1.text, &1.spans}) ==
               Enum.map(fresh.rows, &{&1.text, &1.spans})

      {reused, _state} = build_frame(state)
      assert reused.row_delta.splices == []
    end

    for address <- [:numeric, :visual] do
      test "#{address} substitute preview does not survive an edit outside its addressed lines" do
        state = warm(resident_state(300))
        buffer = state.editor.workspace.buffers.active

        command =
          case unquote(address) do
            :numeric ->
              CommandState.new("221s/line 221:/replacement/g")

            :visual ->
              CommandState.for_visual(buffer, BufferProcess.version(buffer), 220, 220)
              |> CommandState.replace_input("'<,'>s/line 221:/replacement/g")
          end

        workspace = SessionState.transition_mode(state.editor.workspace, :command, command)
        {preview, state} = build_frame(%{state | editor: %{state.editor | workspace: workspace}})
        assert Enum.at(preview.rows, 220).text =~ "replacement"

        state = perform_presentation_operation(state, :insert)
        {incremental, state} = build_frame(state)
        rows = apply_row_update(preview.rows, incremental)
        fresh = fresh_resident_frame(state.editor)

        assert Enum.at(rows, 221).text =~ "line 221:"
        refute Enum.any?(rows, &String.contains?(&1.text, "replacement"))

        assert Enum.map(rows, &{&1.text, &1.spans}) ==
                 Enum.map(fresh.rows, &{&1.text, &1.spans})
      end
    end
  end

  describe "closed folds (#4388)" do
    # Closes the fold over `first..last` in the active window, as `zc` on its first line does.
    defp close_fold(state, first, last), do: close_folds(state, [{first, last}])

    defp close_folds(%{editor: editor} = state, folds) do
      ranges = Enum.map(folds, fn {first, last} -> Minga.Editing.Fold.Range.new!(first, last) end)

      update_active_window(state, editor, fn window ->
        Enum.reduce(
          folds,
          MingaEditor.Window.set_extension_fold_ranges(window, ranges, []),
          fn {first, _last}, window ->
            MingaEditor.Window.fold_at(window, first, [])
          end
        )
      end)
    end

    defp open_fold(%{editor: editor} = state, line),
      do: update_active_window(state, editor, &MingaEditor.Window.unfold_at(&1, line))

    defp update_active_window(state, editor, fun) do
      windows = editor.workspace.windows
      window = fun.(Map.fetch!(windows.map, windows.active))
      windows = %{windows | map: Map.put(windows.map, windows.active, window)}
      %{state | editor: %{editor | workspace: %{editor.workspace | windows: windows}}}
    end

    defp count_full_hydrations(fun) do
      test_pid = self()
      handler = {__MODULE__, :fold_hydration, make_ref()}

      :telemetry.attach(
        handler,
        [:minga, :render, :full_hydration],
        fn _event, _measurements, metadata, _config ->
          # Telemetry runs in the process that emits it; other tests hydrate concurrently.
          if self() == test_pid, do: send(test_pid, {:hydrated, metadata.reason})
        end,
        nil
      )

      result = fun.()
      :telemetry.detach(handler)
      {result, hydration_reasons([])}
    end

    defp hydration_reasons(acc) do
      receive do
        {:hydrated, reason} -> hydration_reasons([reason | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    defp splice_shapes(model),
      do:
        Enum.map(
          model.row_delta.splices,
          &{&1.start_index, &1.delete_count, length(&1.insert_rows)}
        )

    # A frontend sliding a fold shut draws its lines until the slide ends, so a press can name a row the window hides.
    # The press resolves, because the store still holds the row, but it acts on nothing.
    test "a press naming a row a fold has just hidden leaves the cursor and the fold alone" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      id = state.editor.workspace.windows.active
      :ok = BufferProcess.move_to(buffer, {10, 0})
      {model, state} = build_frame(close_fold(state, 3, 8))
      assert model.hidden_ranges == [{4, 5}]

      renderer = RendererState.acknowledge_text_presentations(state.renderer, state.output)

      assert {:ok, renderer} =
               RendererState.text_presentation_state(
                 renderer,
                 id,
                 model.text_presentation_id,
                 :active
               )

      reader = RendererState.text_interaction_reader(renderer)
      hidden_row = Enum.at(fresh_resident_frame(state.editor).rows, 5)

      for button <- [:left, :right, :middle] do
        event =
          TextEvent.new(%{
            window_id: id,
            presentation_id: model.text_presentation_id,
            row_index: 5,
            row_id: hidden_row.row_id,
            utf16_offset: 2,
            button: button,
            mods: 0,
            event_type: :press,
            click_count: 1,
            scroll_x: 0,
            scroll_y: 0
          })

        assert {:ok, %TextTarget{line: 5} = target} = Reader.resolve(reader, event)
        pressed = Mouse.handle_text_event(state.editor, event, target)

        assert BufferProcess.cursor(buffer) == {10, 0}, "after a #{button} press"
        assert BufferProcess.line_count(buffer) == 300, "after a #{button} press"
        assert MingaEditor.FoldMap.fold_start?(pressed.workspace.windows.map[id].fold_map, 3)
        assert pressed.workspace.editing.mode == :normal
      end
    end

    test "closing a fold in a resident window replaces one row, and the window stays resident" do
      state = warm(resident_state(300))
      plain_rows = fresh_resident_frame(state.editor).rows

      {{model, state}, hydrations} =
        count_full_hydrations(fn -> build_frame(close_fold(state, 100, 180)) end)

      assert hydrations == []
      assert model.row_store_mode == {:resident, 300}
      assert splice_shapes(model) == [{100, 1, 1}]
      assert model.hidden_ranges == [{101, 80}]

      [%Row{row_type: :fold_start, source_lines: 1} = header] =
        hd(model.row_delta.splices).insert_rows

      # A window fold's header ends with its capsule: it draws no count.
      assert String.ends_with?(header.text, "  ⋯ ")

      # The store holds every row it held before, with the fold's first row replaced by its header.
      folded_rows = fresh_resident_frame(state.editor).rows
      assert Enum.count(folded_rows) == 300
      assert Enum.take(folded_rows, 100) == Enum.take(plain_rows, 100)
      assert Enum.at(folded_rows, 100).row_id == header.row_id

      assert Enum.map(Enum.drop(folded_rows, 101), &{&1.row_id, &1.content_hash}) ==
               Enum.map(Enum.drop(plain_rows, 101), &{&1.row_id, &1.content_hash})
    end

    # What a frontend shows from a windowed frame: the rows it was sent, its cursor, and its gutter marks.
    defp windowed_view(model) do
      %{
        rows: Enum.map(model.rows, &{&1.buf_line, &1.row_type, &1.row_id, &1.text}),
        cursor: if(model.cursor_visible, do: {model.cursor_row, model.cursor_col}),
        gutter: Enum.map(model.gutter.entries, &{&1.buf_line, &1.display_type})
      }
    end

    # What a frontend shows from a resident frame. It holds every row, finds each row's line by adding up the
    # counts before it, skips the rows the frame's hidden ranges name, finds its top row from the committed anchor,
    # and draws a gutter mark on each row that stands for a line: the override for that line, or a plain mark.
    # Store indices (the anchor's row, the cursor's row) become visible ranks by the hidden rows before them.
    defp resident_view(model) do
      {shown, top, visible_rank} = resident_shown(model)
      overrides = Map.new(model.gutter.entries.overrides, &{&1.buf_line, &1.display_type})
      cursor = model.resident_semantics.cursor
      rows = model.geometry.viewport.rows
      cursor_rank = visible_rank.(cursor.row)

      %{
        rows: Enum.map(shown, fn {line, row} -> {line, row.row_type, row.row_id, row.text} end),
        cursor:
          if(cursor.eligible and cursor_rank >= top and cursor_rank < top + rows,
            do: {cursor_rank - top, cursor.col}
          ),
        gutter: Enum.map(shown, fn {line, _row} -> {line, Map.get(overrides, line, :normal)} end)
      }
    end

    # The rows a frontend draws from a resident frame, each with its line; the visible rank of the top row; and the
    # conversion from a store index to a visible rank.
    defp resident_shown(model) do
      {rows, _next_line} =
        Enum.map_reduce(model.rows, 0, fn row, next_line ->
          {{next_line, row}, next_line + Row.source_lines(row)}
        end)

      hidden =
        for {start, count} <- model.hidden_ranges,
            index <- start..(start + count - 1),
            into: MapSet.new(),
            do: index

      visible_rank = fn index ->
        Enum.count(0..(index - 1)//1, &(not MapSet.member?(hidden, &1)))
      end

      viewport = model.geometry.viewport
      top = rows |> resident_top(viewport) |> visible_rank.()

      visible =
        for {entry, index} <- Enum.with_index(rows), not MapSet.member?(hidden, index), do: entry

      {Enum.slice(visible, top, viewport.rows), top, visible_rank}
    end

    defp hidden_rows(model), do: Enum.sum_by(model.hidden_ranges, &elem(&1, 1))

    # The anchor names a source line and a row of its group: the group starts at the row that carries the line's
    # count, except line 0's, which starts at rank 0 (docs/GUI_PROTOCOL.md, "Resident source lines").
    defp resident_top(rows, viewport) do
      group_start =
        if viewport.top == 0,
          do: 0,
          else:
            Enum.find_index(rows, fn {line, row} ->
              line + Row.source_lines(row) > viewport.top and Row.source_lines(row) > 0
            end)

      group_start + viewport.visual_row_offset
    end

    # The first frame of a fresh state is windowed and the second is resident, for the same editor state.
    defp both_views(line_count, folds, cursor) do
      editor = resident_state(line_count)
      :ok = BufferProcess.move_to(editor.workspace.buffers.active, cursor)

      state = %{
        editor: editor,
        renderer: RendererState.new(editor_pid: nil, pipeline: &RenderPipeline.run/1)
      }

      state = close_folds(state, folds)

      {windowed, state} = build_frame(state)
      {resident, _state} = build_frame(state)
      assert windowed.row_store_mode == :windowed
      assert {:resident, _rows} = resident.row_store_mode
      {windowed_view(windowed), resident_view(resident), resident, windowed}
    end

    for {name, folds, cursors} <- [
          {"a fold in the middle", [{100, 180}], [0, 95, 100, 181, 200, 299]},
          {"a fold on the first line", [{0, 40}], [0, 41, 150]},
          {"a fold that ends on the last line", [{250, 299}], [0, 240, 250]},
          {"two folds next to each other", [{100, 120}, {121, 140}], [99, 100, 121, 141, 250]},
          {"a fold that hides one line", [{100, 101}], [99, 100, 102]}
        ],
        cursor <- cursors do
      test "#{name}, cursor on line #{cursor}: the resident frame shows what the windowed frame shows" do
        {windowed, resident, model, windowed_model} =
          both_views(300, unquote(folds), {unquote(cursor), 3})

        # The top a frontend is told is the source line of its first row, in both kinds of frame.
        {first_line, _type, _id, _text} = hd(windowed.rows)
        assert windowed_model.geometry.viewport.top == first_line
        assert model.geometry.viewport.top == first_line

        assert resident.rows == windowed.rows
        assert resident.cursor == windowed.cursor
        assert resident.gutter == windowed.gutter

        # The caret's row on screen counts the rows that show, as the windowed frame's does.
        assert model.cursor_visible == windowed_model.cursor_visible
        if model.cursor_visible, do: assert(model.cursor_row == windowed_model.cursor_row)

        # The store holds a row for every line; the rows the folds hide are named, not left out.
        hidden = Enum.sum_by(unquote(folds), fn {first, last} -> last - first end)
        assert model.row_store_mode == {:resident, 300}
        assert hidden_rows(model) == hidden
        assert model.geometry.viewport.total_lines == 300
        assert model.geometry.viewport.total_visual_rows == 300
        assert model.gutter.entries.line_count == 300
      end
    end

    # Fetches and hydrations made by this process while `fun` runs.
    defp measure_frame(fun) do
      owner = self()
      handler = {__MODULE__, :fold_gate, make_ref()}

      :ok =
        :telemetry.attach_many(
          handler,
          [[:minga, :render, :line_fetch], [:minga, :render, :full_hydration]],
          fn event, measurements, metadata, _config ->
            if self() == owner,
              do: send(owner, {:render_measurement, event, measurements, metadata})
          end,
          nil
        )

      result = fun.()
      :telemetry.detach(handler)
      measurements = drain_render_measurements([])

      {result,
       %{
         fetched: sum_measurement(measurements, [:minga, :render, :line_fetch], :lines_fetched),
         hydrations: sum_measurement(measurements, [:minga, :render, :full_hydration], :count)
       }}
    end

    defp rows_composed(model),
      do: model.row_delta.splices |> Enum.map(&length(&1.insert_rows)) |> Enum.sum()

    test "with 50 closed folds in 5,000 lines, an edit costs one row and a fold change costs one row" do
      # A 20-line fold every 100 lines: lines 10 to 29, 110 to 129, and so on.
      folds = for index <- 0..49, do: {index * 100 + 10, index * 100 + 29}
      rows = 5_000

      state = resident_state(5_000)

      state = %{
        editor: state,
        renderer: RendererState.new(editor_pid: nil, pipeline: &RenderPipeline.run/1)
      }

      state = warm(close_folds(state, folds))
      buffer = state.editor.workspace.buffers.active

      # A typed character on a visible line between two folds.
      BufferProcess.move_to(buffer, {2_555, 0})
      BufferProcess.insert_text(buffer, "Z")
      {{model, state}, cost} = measure_frame(fn -> build_frame(state) end)

      assert model.row_store_mode == {:resident, rows}
      assert cost.hydrations == 0
      assert rows_composed(model) == 1
      assert cost.fetched <= 2

      # Opening one fold builds the row of its first line; the lines it hid kept their rows.
      open = %{state | editor: open_fold(%{editor: state.editor}, 2_510).editor}
      {{model, state}, cost} = measure_frame(fn -> build_frame(open) end)

      assert model.row_store_mode == {:resident, rows}
      assert hidden_rows(model) == 49 * 19
      assert cost.hydrations == 0
      assert rows_composed(model) == 1
      assert cost.fetched <= 1 + 12

      # Closing it again builds one header.
      closed = %{state | editor: close_folds(%{editor: state.editor}, folds).editor}
      {{model, _state}, cost} = measure_frame(fn -> build_frame(closed) end)

      assert model.row_store_mode == {:resident, rows}
      assert hidden_rows(model) == 50 * 19
      assert cost.hydrations == 0
      assert rows_composed(model) == 1
      assert cost.fetched <= 1 + 12
    end

    # The budget is the 12 lines of the view, where the header line sits, plus one line: the fold's closing line, which
    # a closing header reads for its closer.
    test "closing and opening a fold over 10,000 lines composes and sends one row, and reads the view and the closing line" do
      state = warm(resident_state(10_000))

      {{model, state}, cost} = measure_frame(fn -> build_frame(close_fold(state, 1, 9_998)) end)
      assert cost.hydrations == 0
      assert splice_shapes(model) == [{1, 1, 1}]
      assert model.hidden_ranges == [{2, 9_997}]
      assert cost.fetched <= 1 + 12

      {{model, _state}, cost} = measure_frame(fn -> build_frame(open_fold(state, 1)) end)
      assert cost.hydrations == 0
      assert splice_shapes(model) == [{1, 1, 1}]
      assert model.hidden_ranges == []
      assert cost.fetched <= 1 + 12
    end

    # A warm 300-line buffer whose lines 100 to 180 are a function: its header, a body and its closing `end`.
    defp function_editor do
      lines =
        for line <- 0..299 do
          case line do
            100 -> "def merge(a, b) do"
            180 -> "end"
            _ -> "line #{line}: content here for testing"
          end
        end

      editor = gui_state(content: Enum.join(lines, "\n"), rows: 12, cols: 60, filetype: :text)

      assert {:ok, false} =
               BufferProcess.set_option(editor.workspace.buffers.active, :wrap, false)

      warm(editor)
    end

    defp function_state, do: warm(close_fold(function_editor(), 100, 180))

    defp header_text(model, line) do
      model.row_delta.splices
      |> Enum.flat_map(& &1.insert_rows)
      |> Enum.find_value(&if(&1.row_type == :fold_start and &1.buf_line == line, do: &1.text))
    end

    defp edit_line(%{editor: editor} = state, position, replacement) do
      buffer = editor.workspace.buffers.active

      assert {:ok, _} =
               BufferProcess.replace_byte_range_if_version(
                 buffer,
                 BufferProcess.version(buffer),
                 position,
                 0,
                 replacement,
                 EditSource.minga("task", "closer")
               )

      state
    end

    test "a closed fold's header shows its closing word and no count" do
      {model, _state} = build_frame(close_fold(function_editor(), 100, 180))
      assert header_text(model, 100) == "def merge(a, b) do  ⋯  end"
    end

    test "an edit of a closed fold's closing line sends the header again with the new closer, or without one" do
      state = function_state()

      {{model, state}, cost} =
        measure_frame(fn -> build_frame(edit_line(state, {180, 3}, ")")) end)

      assert cost.hydrations == 0
      assert splice_shapes(model) == [{100, 1, 1}, {180, 1, 1}]
      assert header_text(model, 100) == "def merge(a, b) do  ⋯  end)"
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest

      # Indented deeper than its header, the line no longer closes the fold, so the header ends at its capsule.
      {{model, state}, _cost} =
        measure_frame(fn -> build_frame(edit_line(state, {180, 0}, "  ")) end)

      assert splice_shapes(model) == [{100, 1, 1}, {180, 1, 1}]
      assert header_text(model, 100) == "def merge(a, b) do  ⋯ "
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "an edit inside a closed fold, not on its closing line, leaves the header alone" do
      state = function_state()

      {{model, _state}, _cost} =
        measure_frame(fn -> build_frame(edit_line(state, {150, 0}, "x")) end)

      assert splice_shapes(model) == [{150, 1, 1}]
    end

    test "closing a fold over 10,000 lines with a closing word composes one row and reads its closing line once" do
      lines = for line <- 0..9_999, do: if(line == 9_998, do: "end", else: "line #{line}")
      editor = gui_state(content: Enum.join(lines, "\n"), rows: 12, cols: 60, filetype: :text)

      assert {:ok, false} =
               BufferProcess.set_option(editor.workspace.buffers.active, :wrap, false)

      state = warm(editor)

      {{model, _state}, cost} = measure_frame(fn -> build_frame(close_fold(state, 1, 9_998)) end)
      assert cost.hydrations == 0
      assert splice_shapes(model) == [{1, 1, 1}]
      assert header_text(model, 1) == "line 1  ⋯  end"
      assert cost.fetched <= 1 + 12
    end

    test "the wheel stops with the last row at the top, counting rows, not lines" do
      state = warm(close_fold(warm(resident_state(300)), 100, 180))
      id = state.editor.workspace.windows.active

      # 300 lines show as 220 rows. A long wheel scroll stops where the 220th row, line 299, is the top row.
      editor = Mouse.handle_scroll_batch(state.editor, id, 5_000, :down)
      {model, _state} = build_frame(%{state | editor: editor})

      viewport = model.geometry.viewport
      assert viewport.total_visual_rows == 300
      assert viewport.total_visual_rows - hidden_rows(model) == 220
      assert [{299, :normal, _id, _text}] = resident_view(fresh_resident_frame(editor)).rows
    end

    test "opening the fold shows its lines again with a one-row splice" do
      state = warm(close_fold(warm(resident_state(300)), 100, 180))
      plain_rows = fresh_resident_frame(open_fold(state, 100).editor).rows

      {{model, state}, hydrations} =
        count_full_hydrations(fn -> build_frame(open_fold(state, 100)) end)

      assert hydrations == []
      assert model.row_store_mode == {:resident, 300}
      assert model.hidden_ranges == []
      assert splice_shapes(model) == [{100, 1, 1}]
      assert fresh_resident_frame(state.editor).rows == plain_rows
    end
  end

  describe "virtual lines and decoration folds (#4388)" do
    # Specs: `{:above | :below, line, text}` adds a virtual line in the `:lens` group, as code lens does, and
    # `{:fold, first, last}` closes a decoration fold.
    defp decorate(%EditorState{} = editor, specs) do
      :ok =
        BufferProcess.batch_decorations(editor.workspace.buffers.active, fn decs ->
          Enum.reduce(specs, decs, &add_decoration/2)
        end)

      editor
    end

    defp decorate(%{editor: editor} = state, specs),
      do: %{state | editor: decorate(editor, specs)}

    defp add_decoration({:fold, first, last}, decs) do
      {_id, decs} = Decorations.add_fold_region(decs, first, last, closed: true, group: :folds)
      decs
    end

    defp add_decoration({placement, line, text}, decs) do
      {_id, decs} =
        Decorations.add_virtual_text(decs, {line, 0},
          segments: [{text, Minga.Core.Face.new()}],
          placement: placement,
          group: :lens
        )

      decs
    end

    defp clear_group(%{editor: editor} = state, group) do
      :ok =
        BufferProcess.batch_decorations(
          editor.workspace.buffers.active,
          &Decorations.remove_group(&1, group)
        )

      state
    end

    defp fresh_state(editor),
      do: %{
        editor: editor,
        renderer: RendererState.new(editor_pid: nil, pipeline: &RenderPipeline.run/1)
      }

    defp tall_state(line_count) do
      editor = gui_state(content: long_content(line_count), rows: 70, cols: 60, filetype: :text)
      BufferProcess.set_option(editor.workspace.buffers.active, :wrap, false)
      fresh_state(editor)
    end

    # What a frontend shows, compared by content: each row's type, text and line count, the caret, and the gutter
    # mark of each row that stands for a line. A virtual row's line is not compared: a windowed frame sends the line
    # it is anchored on, and a resident store places it in the group of the row before it.
    # A fold header's count is not compared: a windowed header stands for every line it hides, and a resident one for
    # its own line only, because the hidden lines keep their rows. Its text names how many lines it hides.
    defp shown(rows), do: Enum.map(rows, &{&1.row_type, &1.text, shown_count(&1)})

    defp shown_count(%Row{row_type: :fold_start}), do: :header
    defp shown_count(row), do: Row.source_lines(row)

    # A windowed header stands for its own line and every line it hides, so the next row that stands for a line is
    # that many lines further on. A resident header stands for its own line only.
    defp assert_header_counts(windowed, resident) do
      counted = Enum.filter(windowed.rows, &(Row.source_lines(&1) > 0))

      for {row, next} <- Enum.zip(counted, Enum.drop(counted, 1)) do
        assert next.buf_line - row.buf_line == Row.source_lines(row)
      end

      {visible, _top, _visible_rank} = resident_shown(resident)

      for {_line, %Row{row_type: :fold_start} = row} <- visible do
        assert Row.source_lines(row) == 1
      end
    end

    # The windowed frame places its caret by counting visible lines from its top, which misses the virtual rows and
    # closed decoration folds above the caret. So the caret's row here is the row that shows the cursor's line, found
    # among the rows the windowed frame sends; its column is the column on that line.
    defp windowed_content(model, {cursor_line, cursor_col}) do
      marks =
        for {row, entry} <- Enum.zip(model.rows, model.gutter.entries),
            Row.source_lines(row) > 0 do
          {entry.buf_line, entry.display_type}
        end

      cursor_row =
        Enum.find_index(model.rows, fn row ->
          Row.source_lines(row) > 0 and cursor_line >= row.buf_line and
            cursor_line < row.buf_line + Row.source_lines(row)
        end)

      %{rows: shown(model.rows), cursor: {cursor_row, cursor_col}, gutter: marks}
    end

    defp resident_content(model) do
      {visible, top, visible_rank} = resident_shown(model)
      overrides = Map.new(model.gutter.entries.overrides, &{&1.buf_line, &1.display_type})
      cursor = model.resident_semantics.cursor
      rows = model.geometry.viewport.rows
      cursor_rank = visible_rank.(cursor.row)

      %{
        rows: shown(Enum.map(visible, &elem(&1, 1))),
        cursor:
          if(cursor.eligible and cursor_rank >= top and cursor_rank < top + rows,
            do: {cursor_rank - top, cursor.col}
          ),
        gutter:
          for {line, row} <- visible, Row.source_lines(row) > 0 do
            {line, Map.get(overrides, line, :normal)}
          end
      }
    end

    # The windowed oracle lays out only from a group's first row and follows the cursor in lines, so both frames are
    # compared on a pane tall enough to show every row from the first: neither frame scrolls.
    for {name, specs, folds, cursors} <- [
          {"virtual lines above and below the first line",
           [{:above, 0, "lens one"}, {:above, 0, "lens two"}, {:below, 0, "under the first"}], [],
           [0, 4]},
          {"virtual lines above and below the last line",
           [{:above, 29, "above the last"}, {:below, 29, "below the last"}], [], [0, 29]},
          {"a virtual line above the line after a closed fold", [{:above, 21, "after the fold"}],
           [{10, 20}], [0, 10, 21]},
          {"a virtual line below a closed fold's header", [{:below, 10, "under the header"}],
           [{10, 20}], [10, 25]},
          {"a closed decoration fold with rows around it",
           [
             {:fold, 5, 12},
             {:below, 5, "under it"},
             {:above, 13, "after it"},
             {:above, 5, "over it"}
           ], [], [0, 5, 13]},
          {"lenses on every kind of line at once",
           [
             {:above, 0, "top"},
             {:above, 3, "three"},
             {:below, 3, "three below"},
             {:fold, 15, 18},
             {:above, 19, "nineteen"},
             {:below, 29, "end"}
           ], [{6, 9}], [0, 3, 6, 15, 19, 29]}
        ],
        cursor <- cursors do
      test "#{name}, cursor on line #{cursor}: the resident frame shows what the windowed frame shows" do
        state =
          30
          |> tall_state()
          |> decorate(unquote(Macro.escape(specs)))
          |> close_folds(unquote(folds))

        :ok = BufferProcess.move_to(state.editor.workspace.buffers.active, {unquote(cursor), 3})

        {windowed, state} = build_frame(state)
        {resident, _state} = build_frame(state)
        assert windowed.row_store_mode == :windowed
        assert {:resident, rows} = resident.row_store_mode

        assert resident_content(resident) == windowed_content(windowed, {unquote(cursor), 3})
        assert_header_counts(windowed, resident)

        # The frontend holds every row, and shows those outside the hidden ranges: the windowed frame shows them all
        # from the top.
        assert rows - hidden_rows(resident) == length(windowed.rows)
        assert resident.geometry.viewport.total_visual_rows == rows
        assert resident.geometry.viewport.total_lines == 30
      end
    end

    test "a refresh that adds the same virtual lines again sends no row and rebuilds nothing" do
      specs = [{:above, 0, "lens"}, {:above, 40, "run test"}, {:below, 40, "2 references"}]
      state = 300 |> resident_state() |> fresh_state() |> decorate(specs) |> warm()
      before = fresh_resident_frame(state.editor).rows

      {{model, state}, hydrations} =
        count_full_hydrations(fn ->
          state |> clear_group(:lens) |> decorate(specs) |> build_frame()
        end)

      assert hydrations == []
      assert {:resident, _rows} = model.row_store_mode
      assert model.row_delta == nil or model.row_delta.splices == []

      assert Enum.map(fresh_resident_frame(state.editor).rows, &{&1.row_id, &1.content_hash}) ==
               Enum.map(before, &{&1.row_id, &1.content_hash})
    end

    # Rows a frame sends whose identity and content the frontend did not already hold. A splice replaces a line's
    # whole store group, so rows that only travel with a changed row are sent again unchanged.
    defp new_rows(model, before) do
      held = MapSet.new(before, &{&1.row_id, &1.content_hash})

      model.row_delta.splices
      |> Enum.flat_map(& &1.insert_rows)
      |> Enum.reject(&MapSet.member?(held, {&1.row_id, &1.content_hash}))
    end

    test "virtual-line changes splice their own rows and never rebuild the store" do
      specs = [{:above, 40, "run test"}, {:below, 40, "2 references"}, {:above, 90, "far"}]
      state = 300 |> resident_state() |> fresh_state() |> decorate(specs) |> warm()
      before = fresh_resident_frame(state.editor).rows

      # One lens changes its text: one new row.
      changed = [{:above, 40, "run test"}, {:below, 40, "3 references"}, {:above, 90, "far"}]

      {{model, state}, hydrations} =
        count_full_hydrations(fn ->
          state |> clear_group(:lens) |> decorate(changed) |> build_frame()
        end)

      assert hydrations == []
      assert [%Row{text: "3 references"}] = new_rows(model, before)
      # The splice is line 40's store group: its row and the row below it.
      assert [%{delete_count: 2}] = model.row_delta.splices

      # One lens is added: its row only.
      before = fresh_resident_frame(state.editor).rows
      added = changed ++ [{:below, 200, "new lens"}]

      {{model, state}, hydrations} =
        count_full_hydrations(fn ->
          state |> clear_group(:lens) |> decorate(added) |> build_frame()
        end)

      assert hydrations == []
      assert [%Row{text: "new lens", row_type: :virtual_line}] = new_rows(model, before)
      assert {:resident, 304} = model.row_store_mode

      # Typing on a line that is not next to a lens: the typed row only.
      before = fresh_resident_frame(state.editor).rows
      buffer = state.editor.workspace.buffers.active
      BufferProcess.move_to(buffer, {60, 0})
      BufferProcess.insert_text(buffer, "Z")
      {{model, state}, hydrations} = count_full_hydrations(fn -> build_frame(state) end)

      assert hydrations == []
      assert rows_composed(model) == 1
      assert [%Row{row_type: :normal}] = new_rows(model, before)

      # Typing on the line just above a lens: the typed row is new; the lens row above the next line travels with
      # it, unchanged.
      before = fresh_resident_frame(state.editor).rows
      BufferProcess.move_to(buffer, {89, 0})
      BufferProcess.insert_text(buffer, "Y")
      {{model, _state}, hydrations} = count_full_hydrations(fn -> build_frame(state) end)

      assert hydrations == []
      assert rows_composed(model) == 2
      assert [%Row{row_type: :normal}] = new_rows(model, before)
    end

    test "edits and lens refreshes around lenses and a closed fold splice into what a fresh frame holds" do
      specs = [
        {:above, 0, "top lens"},
        {:above, 40, "run test"},
        {:below, 40, "2 references"},
        {:above, 41, "next lens"},
        {:above, 71, "after the fold"},
        {:below, 100, "under 100"}
      ]

      state = 300 |> resident_state() |> fresh_state() |> decorate(specs) |> close_fold(60, 70)
      state = warm(state)
      buffer = state.editor.workspace.buffers.active

      # A fresh frame numbers its lines afresh, so after an edit its row ids differ from those of a store that followed
      # the edit; the property in `ResidentBuildLayoutTest` compares ids. Here every row's type, content and line
      # count, in order, must equal a fresh frame's, and no two held rows share an id.
      shape = fn rows -> Enum.map(rows, &{&1.row_type, &1.content_hash, Row.source_lines(&1)}) end

      steps = [
        # Enter at column 0 of a line with lenses above and below it.
        fn state ->
          :ok = BufferProcess.move_to(buffer, {40, 0})
          :ok = BufferProcess.insert_text(buffer, "\n")
          state
        end,
        # Delete the line after the closed fold, which has a lens above it; the line before it is hidden.
        fn state ->
          {line, _rows} =
            state.editor
            |> fresh_resident_frame()
            |> Map.fetch!(:rows)
            |> Enum.map_reduce(0, fn row, line -> {{line, row}, line + Row.source_lines(row)} end)
            |> elem(0)
            |> Enum.find(fn {_line, row} -> row.text == "after the fold" end)
            |> then(fn {line, _row} -> {line + 1, nil} end)

          :ok = BufferProcess.delete_lines(buffer, line, line)
          state
        end,
        # Enter at column 0 of line 0, under the lens above it.
        fn state ->
          :ok = BufferProcess.move_to(buffer, {0, 0})
          :ok = BufferProcess.insert_text(buffer, "\n")
          state
        end,
        # A lens refresh that changes one text and adds one lens.
        fn state ->
          state
          |> clear_group(:lens)
          |> decorate([{:above, 0, "top lens"}, {:below, 5, "new"}, {:above, 41, "3 references"}])
        end
      ]

      Enum.reduce(steps, {state, fresh_resident_frame(state.editor).rows}, fn step,
                                                                              {state, held} ->
        state = step.(state)
        {{model, state}, hydrations} = count_full_hydrations(fn -> build_frame(state) end)

        assert hydrations == []
        assert {:resident, _rows} = model.row_store_mode
        held = apply_row_update(held, model)
        assert shape.(held) == shape.(fresh_resident_frame(state.editor).rows)
        assert held |> Enum.uniq_by(& &1.row_id) |> length() == length(held)
        {state, held}
      end)
    end

    test "closing and opening a decoration fold costs one row, as a window fold does" do
      state = 300 |> resident_state() |> fresh_state() |> warm()
      plain_rows = fresh_resident_frame(state.editor).rows

      {{model, state}, hydrations} =
        count_full_hydrations(fn -> state |> decorate([{:fold, 100, 180}]) |> build_frame() end)

      assert hydrations == []
      assert model.row_store_mode == {:resident, 300}
      assert model.hidden_ranges == [{101, 80}]
      assert splice_shapes(model) == [{100, 1, 1}]

      [%Row{row_type: :fold_start, source_lines: 1, text: " ⋯  80 lines"}] =
        hd(model.row_delta.splices).insert_rows

      {{model, state}, hydrations} =
        count_full_hydrations(fn -> state |> clear_group(:folds) |> build_frame() end)

      assert hydrations == []
      assert model.row_store_mode == {:resident, 300}
      assert model.hidden_ranges == []
      assert splice_shapes(model) == [{100, 1, 1}]
      assert fresh_resident_frame(state.editor).rows == plain_rows
    end

    # A decoration fold, because only its row keeps a count.
    test "a new theme repaints a closed fold's capsule and count in its colours" do
      state = 300 |> resident_state() |> fresh_state() |> warm() |> decorate([{:fold, 100, 180}])
      {_model, state} = build_frame(state)
      held = fresh_resident_frame(state.editor).rows
      theme = Theme.OneLight.theme()
      old_colors = Theme.fold_summary_colors(state.editor.appearance.theme)
      colors = Theme.fold_summary_colors(theme)
      refute colors == old_colors

      editor =
        state.editor
        |> EditorState.apply_theme(theme)
        |> EditorState.reset_frontend_render_state()

      {model, state} = build_frame(%{state | editor: editor})
      held = apply_row_update(held, model)

      assert [%Row{spans: spans}] = Enum.filter(held, &(&1.row_type == :fold_start))
      assert [capsule, count] = Enum.take(spans, -2)

      assert {capsule.fg, capsule.bg, count.fg} ==
               {colors.capsule_fg, colors.capsule_bg, colors.count_fg}

      assert held == fresh_resident_frame(state.editor).rows
    end

    test "a block decoration makes the window windowed, and removing it makes it resident again" do
      state =
        300 |> resident_state() |> fresh_state() |> decorate([{:above, 5, "lens"}]) |> warm()

      buffer = state.editor.workspace.buffers.active
      {model, state} = build_frame(state)
      assert {:resident, 301} = model.row_store_mode

      block =
        BufferProcess.add_block_decoration(buffer, 8,
          placement: :below,
          render: fn _width -> [{"block row", Minga.Core.Face.new()}] end
        )

      {model, state} = build_frame(state)
      assert model.row_store_mode == :windowed
      assert model.full_refresh
      assert Enum.any?(model.rows, &(&1.text == "block row"))

      :ok = BufferProcess.remove_block_decoration(buffer, block)

      # The first frame without the block arms residence; the next is resident again, with a full refresh.
      {model, state} = build_frame(state)
      assert model.row_store_mode == :windowed
      {model, _state} = build_frame(state)
      assert {:resident, 301} = model.row_store_mode
      assert model.full_refresh
      assert model.row_delta == nil
    end

    test "wheel ticks move through virtual rows even past the residence limit" do
      # 65,400 lines are within the line limit; a lens above every tenth of the first 2,000 lines makes 65,600 rows.
      editor = gui_state(content: long_content(65_400), rows: 12, cols: 60, filetype: :text)
      BufferProcess.set_option(editor.workspace.buffers.active, :wrap, false)
      specs = for line <- 0..1_990//10, do: {:above, line, "lens #{line}"}
      state = editor |> fresh_state() |> decorate(specs) |> warm()

      {model, state} = build_frame(state)
      assert model.row_store_mode == :windowed
      assert [%{text: "lens 0"}, %{text: "line 1: content here for testing"} | _] = model.rows
      id = state.editor.workspace.windows.active

      Enum.reduce([{0, 1}, {1, 0}, {2, 0}], state, fn {line, offset}, state ->
        editor = Mouse.handle_scroll_batch(state.editor, id, 1, :down)
        {model, state} = build_frame(%{state | editor: editor})
        expected_text = "line #{line + 1}: content here for testing"
        assert [%{text: ^expected_text} | _] = model.rows

        viewport = state.editor.workspace.windows.map[id].viewport
        assert {viewport.top, viewport.visual_row_offset} == {line, offset}

        {row, col, _width, _height} = model.geometry.text_rect
        assert {:buffer, target} = HitTest.resolve_buffer(state.editor, row, col)
        assert BufferTarget.position(target) == {line, 0}
        state
      end)
    end

    test "a top with virtual rows above it stays where it is frame after frame" do
      # Two lenses above each of lines 10 to 40, and the cursor far below them.
      specs =
        for line <- [10, 20, 30, 40], text <- ["a", "b"], do: {:above, line, "#{text} #{line}"}

      state = 300 |> resident_state() |> fresh_state() |> decorate(specs) |> warm()
      BufferProcess.move_to(state.editor.workspace.buffers.active, {60, 0})

      # Keyframes send every row, so each frame's screen can be read from the rows it sends.
      keyframe = &build_frame(Map.put(&1, :keyframe?, true))
      {model, state} = keyframe.(state)
      assert {:resident, 308} = model.row_store_mode
      first = resident_content(model)
      anchor = {model.geometry.viewport.top, model.geometry.viewport.visual_row_offset}
      stored = MingaEditor.State.Windows.active_struct(state.editor.workspace.windows).viewport

      # The cursor's row keeps the scroll margin below it, counted in rows.
      rows = model.geometry.viewport.rows
      assert first.cursor == {rows - 1 - min(5, div(rows - 1, 2)), 0}
      assert Enum.any?(first.rows, &match?({:normal, "line 61:" <> _, 1}, &1))

      # Eight virtual rows above the top make a rank and a visible line differ by eight. A frame that wrote one
      # back where the other is read would move the top by eight rows each time.
      Enum.reduce(1..4, state, fn _frame, state ->
        {model, state} = keyframe.(state)
        assert {model.geometry.viewport.top, model.geometry.viewport.visual_row_offset} == anchor
        assert resident_content(model) == first

        assert MingaEditor.State.Windows.active_struct(state.editor.workspace.windows).viewport ==
                 stored

        state
      end)
    end
  end

  defp fresh_resident_frame(editor) do
    {_arming_frame, state} = build_frame(editor)
    {model, _state} = build_frame(Map.put(state, :keyframe?, true))
    assert model.row_delta == nil
    model
  end

  defp perform_presentation_operation(state, :unchanged), do: state
  defp perform_presentation_operation(state, :recovery), do: Map.put(state, :keyframe?, true)

  defp perform_presentation_operation(state, :scroll) do
    BufferProcess.move_to(state.editor.workspace.buffers.active, {120, 0})
    state
  end

  defp perform_presentation_operation(state, :insert) do
    buffer = state.editor.workspace.buffers.active
    BufferProcess.move_to(buffer, {50, 0})
    BufferProcess.insert_text(buffer, "inserted\n")
    state
  end

  defp perform_presentation_operation(state, :delete) do
    BufferProcess.delete_lines(state.editor.workspace.buffers.active, 50, 50)
    state
  end

  defp perform_presentation_operation(state, :insert_many) do
    buffer = state.editor.workspace.buffers.active
    BufferProcess.move_to(buffer, {50, 0})
    BufferProcess.insert_text(buffer, "first\nsecond\nthird\n")
    state
  end

  defp perform_presentation_operation(state, :delete_many) do
    BufferProcess.delete_lines(state.editor.workspace.buffers.active, 50, 52)
    state
  end

  defp perform_presentation_operation(state, :sign) do
    BufferProcess.batch_decorations(state.editor.workspace.buffers.active, fn decorations ->
      {_id, decorations} =
        Decorations.add_annotation(decorations, 220, "!",
          kind: :gutter_icon,
          group: :gutter_oracle,
          fg: 0xFF0000
        )

      decorations
    end)

    state
  end

  defp perform_presentation_operation(state, :clear_sign) do
    BufferProcess.batch_decorations(
      state.editor.workspace.buffers.active,
      &Decorations.remove_group(&1, :gutter_oracle)
    )

    state
  end

  defp perform_presentation_operation(state, :text_style) do
    BufferProcess.batch_decorations(state.editor.workspace.buffers.active, fn decorations ->
      {_id, decorations} =
        Decorations.add_highlight(decorations, {220, 0}, {220, 4},
          style: Minga.Core.Face.new(fg: 0xFF0000)
        )

      decorations
    end)

    state
  end

  defp perform_presentation_operation(state, :search) do
    search = %Minga.Mode.SearchState{input: "line 221:", direction: :forward}
    workspace = MingaEditor.Session.State.transition_mode(state.editor.workspace, :search, search)
    %{state | editor: %{state.editor | workspace: workspace}}
  end

  defp install_gui_search(editor, query) do
    buffer = editor.workspace.buffers.active

    search =
      editor.workspace.search
      |> Search.focus_gui_search(false)
      |> Search.begin_gui_build(buffer)

    {:accepted, search} =
      Search.apply_gui_search_edit(
        search,
        search.gui_search.session_id,
        1,
        query,
        true,
        false,
        false
      )

    search = Search.begin_gui_build(search, buffer)
    {version, sequence} = BufferProcess.sync_revision(buffer)
    lines = :binary.split(BufferProcess.content(buffer), "\n", [:global])
    index = Index.build(lines, query, case_sensitive: true)

    {:ok, generation} =
      IndexOwner.install(
        buffer,
        Search.gui_query_revision(search),
        version,
        sequence,
        index
      )

    {:accepted, search} =
      Search.accept_gui_generation(search, search.gui_search.revision, buffer, generation)

    %{editor | workspace: SessionState.set_search(editor.workspace, search)}
  end

  defp begin_gui_query(%{editor: editor} = state, query) do
    buffer = editor.workspace.buffers.active
    session = editor.workspace.search.gui_search

    {:accepted, search} =
      Search.apply_gui_search_edit(
        editor.workspace.search,
        session.session_id,
        session.acknowledged_edit_seq + 1,
        query,
        true,
        false,
        false
      )

    search = Search.begin_gui_build(search, buffer)

    %{state | editor: %{editor | workspace: SessionState.set_search(editor.workspace, search)}}
  end

  defp complete_gui_query(%{editor: editor} = state) do
    buffer = editor.workspace.buffers.active
    search = editor.workspace.search
    query = search.gui_search.query
    {version, sequence} = BufferProcess.sync_revision(buffer)
    lines = :binary.split(BufferProcess.content(buffer), "\n", [:global])

    {:ok, generation} =
      IndexOwner.install(
        buffer,
        Search.gui_query_revision(search),
        version,
        sequence,
        Index.build(lines, query, case_sensitive: true)
      )

    {:accepted, search} =
      Search.accept_gui_generation(search, search.gui_search.revision, buffer, generation)

    %{state | editor: %{editor | workspace: SessionState.set_search(editor.workspace, search)}}
  end

  defp resident_row_has_background?(state, row) do
    window = Map.fetch!(state.renderer.resident_windows, state.editor.workspace.windows.active)
    {:ok, payload} = ResidentStore.payload_at(window.render_cache.resident_build.store, row)
    Enum.any?(payload.row.spans, &(&1.bg not in [nil, 0]))
  end

  defp apply_row_update(_rows, %{row_delta: nil, rows: rows}), do: rows

  defp apply_row_update(rows, %{row_delta: delta}) do
    assert length(rows) == delta.base_row_count

    result =
      Enum.reduce(Enum.reverse(delta.splices), rows, fn splice, rows ->
        Enum.take(rows, splice.start_index) ++
          splice.insert_rows ++ Enum.drop(rows, splice.start_index + splice.delete_count)
      end)

    assert length(result) == delta.result_row_count
    result
  end

  defp gutter_projection(%{gutter: %{entries: %ResidentRows{} = rows} = gutter}) do
    {rows.line_count, rows.overrides, gutter.cursor_line, gutter.line_number_style,
     gutter.line_number_width, gutter.sign_col_width}
  end

  defp scroll_projection(model) do
    presentation = ScrollPresentation.from_window(model)

    {presentation.anchor_top, presentation.visible_start_line, presentation.visible_end_line,
     presentation.overscan_start_line, presentation.overscan_end_line}
  end

  test "a line opened inside a multi-line string paints as string before its result, and as a fresh frame after" do
    lines =
      for index <- 0..299 do
        cond do
          index == 10 -> "x = \"\"\""
          index in 11..19 -> "  text"
          index == 20 -> "\"\"\""
          true -> "ordinary line"
        end
      end

    content = Enum.join(lines, "\n")
    {open, 3} = :binary.match(content, "\"\"\"")
    close = lines |> Enum.take(20) |> Enum.reduce(0, &(byte_size(&1) + 1 + &2))
    editor = gui_state(content: content, rows: 30, cols: 60, filetype: :text)
    buffer = editor.workspace.buffers.active
    assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)

    syntax =
      editor.appearance.theme
      |> Highlight.from_theme()
      |> Highlight.put_names(["string"])
      |> with_spans(buffer, 1, [HighlightSpan.new(open, close + 3, 0)])

    highlighting = Highlighting.put_highlight(editor.parser.highlighting, buffer, syntax)
    editor = %{editor | parser: Parser.accept_highlighting(editor.parser, highlighting)}
    state = warm(editor)

    # o on line 12, then x: the frame is drawn before the buffer change reaches the highlight and before any result.
    at = lines |> Enum.take(13) |> Enum.reduce(0, &(byte_size(&1) + 1 + &2)) |> Kernel.-(1)
    assert :ok = BufferProcess.move_to(buffer, {12, 6})
    assert :ok = BufferProcess.insert_text(buffer, "\nx")

    typed =
      {EditDelta.insertion(at, {12, 6}, "\nx", {13, 1}), BufferProcess.sync_revision(buffer)}

    {model, state} = build_frame(state)

    string_fg =
      Highlight.from_theme(editor.appearance.theme).face_registry
      |> FaceRegistry.style_for("string")
      |> Map.fetch!(:fg)

    new_row =
      model.row_delta.splices |> Enum.flat_map(& &1.insert_rows) |> Enum.find(&(&1.text == "x"))

    assert new_row, "the opened line was not sent"
    assert Enum.any?(new_row.spans, &(&1.fg == string_fg and &1.start_col == 0))

    # The buffer change arrives, then the result for the new text: the row equals a fresh frame's.
    {delta, revision} = typed
    state = follow_edit(state, delta, revision)

    result =
      state.editor.parser.highlighting.highlights
      |> Map.fetch!(buffer)
      |> with_spans(buffer, 2, [HighlightSpan.new(open, close + 3 + 2, 0)])

    highlighting = Highlighting.put_highlight(state.editor.parser.highlighting, buffer, result)

    state =
      put_in(state.editor.parser, Parser.accept_highlighting(state.editor.parser, highlighting))

    {model, state} = build_frame(state)

    # The result restyles the row only if its hash changed; either way the row the frontend holds is a fresh frame's.
    shown =
      case model.row_delta do
        nil ->
          Enum.at(model.rows, 13)

        delta ->
          delta.splices
          |> Enum.flat_map(& &1.insert_rows)
          |> Enum.find(new_row, &(&1.text == "x"))
      end

    fresh = state.editor |> fresh_resident_frame() |> Map.fetch!(:rows) |> Enum.at(13)
    assert {shown.text, shown.spans} == {fresh.text, fresh.spans}
    assert Enum.any?(fresh.spans, &(&1.fg == string_fg))
  end

  test "Enter at column 0 above @moduledoc paints the blank line plain and the moved line as before" do
    lines =
      for index <- 0..299 do
        cond do
          index == 10 -> ~s(  @moduledoc """)
          index == 11 -> "  Docs"
          index == 12 -> ~s(  """)
          true -> "ordinary line"
        end
      end

    content = Enum.join(lines, "\n")

    line_start = fn line ->
      lines |> Enum.take(line) |> Enum.reduce(0, &(byte_size(&1) + 1 + &2))
    end

    open = line_start.(10) + byte_size("  @moduledoc ")
    doc = HighlightSpan.new(open, line_start.(12) + 5, 0)
    editor = gui_state(content: content, rows: 30, cols: 60, filetype: :text)
    buffer = editor.workspace.buffers.active
    assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)

    syntax =
      editor.appearance.theme
      |> Highlight.from_theme()
      |> Highlight.put_names(["comment.documentation"])
      |> with_spans(buffer, 1, [doc])

    highlighting = Highlighting.put_highlight(editor.parser.highlighting, buffer, syntax)
    editor = %{editor | parser: Parser.accept_highlighting(editor.parser, highlighting)}
    state = warm(editor)

    # Enter at column 0 of the @moduledoc line. The frame is drawn before the buffer change reaches the highlight
    # and before any result.
    assert :ok = BufferProcess.move_to(buffer, {10, 0})
    assert :ok = BufferProcess.insert_text(buffer, "\n")
    {model, _state} = build_frame(state)

    doc_fg =
      Highlight.from_theme(editor.appearance.theme).face_registry
      |> FaceRegistry.style_for("comment.documentation")
      |> Map.fetch!(:fg)

    rows = Enum.flat_map(model.row_delta.splices, & &1.insert_rows)
    blank = Enum.find(rows, &(&1.text == ""))
    moved = Enum.find(rows, &(&1.text == ~s(  @moduledoc """)))
    assert blank && moved, inspect(Enum.map(rows, & &1.text))

    refute Enum.any?(blank.spans, &(&1.fg == doc_fg))
    refute Enum.any?(moved.spans, &(&1.fg == doc_fg and &1.start_col < 13))
    assert Enum.any?(moved.spans, &(&1.fg == doc_fg and &1.start_col <= 13 and &1.end_col >= 16))
  end

  test "sparse edits preserve comment scope after clean multibyte source" do
    lines =
      for index <- 0..299 do
        case index do
          64 -> "é🙂"
          96 -> "# TODO keep"
          _ -> "ordinary line"
        end
      end

    offset = lines |> Enum.take(96) |> Enum.reduce(0, &(byte_size(&1) + 1 + &2))
    editor = gui_state(content: Enum.join(lines, "\n"), rows: 12, cols: 60, filetype: :text)
    buffer = editor.workspace.buffers.active
    assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)

    syntax =
      editor.appearance.theme
      |> Highlight.from_theme()
      |> Highlight.put_names(["comment"])
      |> with_spans(buffer, 1, [HighlightSpan.new(offset, offset + 11, 0)])

    highlighting = Highlighting.put_highlight(editor.parser.highlighting, buffer, syntax)
    editor = %{editor | parser: Parser.accept_highlighting(editor.parser, highlighting)}
    state = warm(editor)

    assert :ok = BufferProcess.apply_edit(buffer, 32, 0, 32, 0, "O")

    first =
      {EditDelta.insertion(32 * 14, {32, 0}, "O", {32, 1}), BufferProcess.sync_revision(buffer)}

    assert :ok = BufferProcess.apply_edit(buffer, 96, 7, 96, 7, "K")

    second =
      {EditDelta.insertion(offset + 1 + 7, {96, 7}, "K", {96, 8}),
       BufferProcess.sync_revision(buffer)}

    {model, state} = build_frame(state)

    # The frame was drawn before its buffer changes reached the highlight; the oracle is drawn after.
    state =
      Enum.reduce([first, second], state, fn {delta, revision}, state ->
        follow_edit(state, delta, revision)
      end)

    assert [
             %{start_index: 32, insert_rows: [_]},
             %{start_index: 96, insert_rows: [row]}
           ] = model.row_delta.splices

    assert row.text == "# TODO Keep"
    fresh_row = state.editor |> fresh_resident_frame() |> Map.fetch!(:rows) |> Enum.at(96)
    assert row.spans == fresh_row.spans

    todo_fg = Theme.hl_todo_faces(editor.appearance.theme).todo.fg
    assert Enum.any?(row.spans, &match?(%{start_col: 2, end_col: 6, fg: ^todo_fg}, &1))
  end

  describe "uncommitted consume retry" do
    test "two ordered edits keep their own snapshots and compose once on both rows" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active

      BufferProcess.move_to(buffer, {32, 0})
      BufferProcess.insert_text(buffer, "A")

      editor = MingaEditor.WindowFocus.remember_active_cursor(state.editor)
      intent = Intent.from_editor_state(editor)
      {renderer, stale_input} = BufferChanges.prepare(state.renderer, intent)

      BufferProcess.move_to(buffer, {96, 0})
      BufferProcess.insert_text(buffer, "B")

      stale_input = RenderPipeline.compute_layout(stale_input)
      stale_layout = Layout.get(stale_input)

      # The resident fast path owns an atomic version-qualified snapshot, so
      # this frame can finish consistently without a second buffer fetch even
      # though another edit landed after consume. We intentionally do not
      # commit it; the retry must retain its pending range and union edit B.
      {_stale_scrolls, _stale_input} = scroll_input(stale_input, stale_layout)

      {renderer, input} = BufferChanges.prepare(renderer, intent)
      input = Content.reset_rows_rasterized(input)
      input = RenderPipeline.compute_layout(input)
      layout = Layout.get(input)

      {scrolls, input} = scroll_input(input, layout)

      {contents, _cursor, output} = Content.build_content(input, scrolls)
      _renderer = BufferChanges.commit(renderer, output, intent)
      model = contents |> List.first() |> Map.fetch!(:models) |> List.first()

      assert [
               %{start_index: 32, delete_count: 1, insert_rows: [first]},
               %{start_index: 96, delete_count: 1, insert_rows: [second]}
             ] = model.row_delta.splices

      assert String.starts_with?(first.text, "Aline 33")
      assert String.starts_with?(second.text, "Bline 97")
      assert first.row_id != second.row_id
      assert model.row_delta.base_row_count == 300
      assert model.row_delta.result_row_count == 300
    end
  end

  defp trace_buffer_calls(buffer, fun) do
    :erlang.trace(buffer, true, [:receive, {:tracer, self()}])

    try do
      result = fun.()
      delivery_ref = :erlang.trace_delivered(buffer)
      assert_receive {:trace_delivered, ^buffer, ^delivery_ref}
      %{result: result, messages: drain_buffer_calls(buffer, [])}
    after
      :erlang.trace(buffer, false, [:receive])
    end
  end

  defp drain_buffer_calls(buffer, acc) do
    receive do
      {:trace, ^buffer, :receive, {:"$gen_call", _from, message}} ->
        drain_buffer_calls(buffer, [message | acc])

      {:trace, ^buffer, :receive, _message} ->
        drain_buffer_calls(buffer, acc)
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "two edits far apart in one frame (#4397)" do
    test "an insert near the top and one near the bottom send their own rows and nothing between" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      base_rows = fresh_resident_frame(state.editor).rows
      {_before_model, state} = build_frame(state)

      BufferProcess.move_to(buffer, {20, 0})
      BufferProcess.insert_text(buffer, "above a\nabove b\n")
      BufferProcess.move_to(buffer, {282, 0})
      BufferProcess.insert_text(buffer, "below\n")

      calls = trace_buffer_calls(buffer, fn -> build_frame(state) end)
      {model, state} = calls.result

      # Both splices address the 300 rows the frontend holds. The second one's rows come from two lines
      # further down, where the first insert moved them.
      assert [
               %{start_index: 20, delete_count: 1, insert_rows: [_, _, _] = top},
               %{start_index: 280, delete_count: 1, insert_rows: [_, _] = bottom}
             ] = model.row_delta.splices

      assert Enum.map(top, & &1.buf_line) == [20, 21, 22]
      assert Enum.map(bottom, & &1.buf_line) == [282, 283]
      assert String.starts_with?(hd(top).text, "above a")
      assert String.starts_with?(hd(bottom).text, "below")
      assert model.row_delta.base_row_count == 300
      assert model.row_delta.result_row_count == 303

      # One buffer call reads both ranges together with the edits. No second fetch can go stale.
      assert Enum.count(calls.messages, &match?({:renderer_consume, _}, &1)) == 1
      refute Enum.any?(calls.messages, &match?({:render_lines, _, _, _}, &1))

      # Applying the delta to the rows the frontend held gives the same rows as a fresh render.
      fresh = fresh_resident_frame(state.editor)

      assert Enum.map(apply_row_update(base_rows, model), &{&1.text, &1.spans}) ==
               Enum.map(fresh.rows, &{&1.text, &1.spans})
    end

    test "removing a block in the middle while a line is appended keeps every other row" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      base_rows = fresh_resident_frame(state.editor).rows
      {_before_model, state} = build_frame(state)

      BufferProcess.delete_lines(buffer, 100, 199)
      BufferProcess.move_to(buffer, {199, 0})
      BufferProcess.insert_text(buffer, "appended\n")

      {model, state} = build_frame(state)

      assert [
               %{start_index: 100, delete_count: 101, insert_rows: [_]},
               %{start_index: 299, delete_count: 1, insert_rows: [_, _]}
             ] = model.row_delta.splices

      assert model.row_delta.result_row_count == 201

      # Applying the delta to the rows the frontend held gives the same rows as a fresh render.
      fresh = fresh_resident_frame(state.editor)

      assert Enum.map(apply_row_update(base_rows, model), &{&1.text, &1.spans}) ==
               Enum.map(fresh.rows, &{&1.text, &1.spans})
    end

    test "search highlights reach the rows of every changed range" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      search = %Minga.Mode.SearchState{input: "line", direction: :forward}

      workspace =
        MingaEditor.Session.State.transition_mode(state.editor.workspace, :search, search)

      state = %{state | editor: %{state.editor | workspace: workspace}}
      {_searching, state} = build_frame(state)
      base_rows = fresh_resident_frame(state.editor).rows

      BufferProcess.move_to(buffer, {3, 0})
      BufferProcess.insert_text(buffer, "x")
      BufferProcess.move_to(buffer, {200, 0})
      BufferProcess.insert_text(buffer, "y")
      {model, state} = build_frame(state)

      assert [%{start_index: 3}, %{start_index: 200, insert_rows: [far]}] =
               model.row_delta.splices

      assert Enum.any?(far.spans, &(&1.bg not in [nil, 0]))

      fresh = fresh_resident_frame(state.editor)

      assert Enum.map(apply_row_update(base_rows, model), &{&1.text, &1.spans}) ==
               Enum.map(fresh.rows, &{&1.text, &1.spans})
    end

    test "the caret column is right when the cursor's line is not the first changed range" do
      for {first_edit, cursor} <- [{{2, 0}, {8, 15}}, {{20, 0}, {8, 15}}] do
        state = warm(resident_state(300))
        buffer = state.editor.workspace.buffers.active

        BufferProcess.move_to(buffer, first_edit)
        BufferProcess.insert_text(buffer, "x")
        BufferProcess.move_to(buffer, cursor)
        BufferProcess.insert_text(buffer, "y")
        {model, state} = build_frame(state)

        fresh = fresh_resident_frame(state.editor)
        assert model.accessibility_cursor == fresh.accessibility_cursor
        assert {model.cursor_row, model.cursor_col} == {fresh.cursor_row, fresh.cursor_col}
      end
    end

    test "the caret column is right when the cursor rests between two edits" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active

      BufferProcess.move_to(buffer, {2, 0})
      BufferProcess.insert_text(buffer, "x")
      BufferProcess.move_to(buffer, {40, 0})
      BufferProcess.insert_text(buffer, "y")
      BufferProcess.move_to(buffer, {10, 7})
      {model, state} = build_frame(state)

      fresh = fresh_resident_frame(state.editor)
      assert model.accessibility_cursor == fresh.accessibility_cursor
      assert {model.cursor_row, model.cursor_col} == {fresh.cursor_row, fresh.cursor_col}
    end

    test "a wrapped window grows a line near the top and one near the bottom as two splices" do
      content = Enum.map_join(0..119, "\n", &"line #{&1}")
      editor = gui_state(content: content, rows: 12, cols: 30, filetype: :text)
      buffer = editor.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      state = warm(editor)
      base_rows = fresh_resident_frame(state.editor).rows
      {before, state} = build_frame(state)
      assert before.row_store_mode == {:resident, 120}

      # Each insert makes its line wrap onto several rows, and the second also adds a line.
      BufferProcess.move_to(buffer, {5, 0})
      BufferProcess.insert_text(buffer, String.duplicate("a", 70))
      BufferProcess.move_to(buffer, {100, 0})
      BufferProcess.insert_text(buffer, String.duplicate("b", 70) <> "\nnew line\n")
      {model, state} = build_frame(state)

      assert [
               %{start_index: 5, delete_count: 1, insert_rows: [_, _ | _] = top},
               %{start_index: 100, delete_count: 1, insert_rows: [_, _, _ | _] = bottom}
             ] = model.row_delta.splices

      assert model.row_delta.base_row_count == 120
      assert model.row_delta.result_row_count == 118 + length(top) + length(bottom)

      fresh = fresh_resident_frame(state.editor)

      assert Enum.map(apply_row_update(base_rows, model), &{&1.text, &1.spans}) ==
               Enum.map(fresh.rows, &{&1.text, &1.spans})
    end

    test "neither frame replaces the whole store" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      {_before_model, state} = build_frame(state)
      test_pid = self()
      handler = {__MODULE__, :distant_edits_hydration, make_ref()}

      :telemetry.attach(
        handler,
        [:minga, :render, :full_hydration],
        fn _event, _measurements, metadata, _config ->
          # Telemetry runs in the process that emits it; other tests hydrate concurrently.
          if self() == test_pid, do: send(test_pid, {:hydrated, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      BufferProcess.move_to(buffer, {5, 3})
      BufferProcess.insert_text(buffer, "x")
      BufferProcess.move_to(buffer, {250, 0})
      BufferProcess.insert_text(buffer, "new line\n")
      {model, _state} = build_frame(state)

      assert [%{start_index: 5, delete_count: 1}, %{start_index: 250, delete_count: 1}] =
               model.row_delta.splices

      refute_received {:hydrated, _metadata}
    end
  end

  describe "undo and redo (#4433)" do
    test "undo and redo of an off-screen line insert update the store with row deltas, never a full replace" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      base_rows = fresh_resident_frame(state.editor).rows
      {_before, state} = build_frame(state)

      BufferProcess.move_to(buffer, {250, 0})
      BufferProcess.insert_text(buffer, "new line\n")
      BufferProcess.break_undo_coalescing(buffer)
      {inserted, state} = build_frame(state)
      rows_with_line = apply_row_update(base_rows, inserted)
      assert length(rows_with_line) == length(base_rows) + 1

      test_pid = self()
      handler = {__MODULE__, :undo_hydration, make_ref()}

      :telemetry.attach(
        handler,
        [:minga, :render, :full_hydration],
        fn _event, _measurements, metadata, _config ->
          # Telemetry runs in the process that emits it; other tests hydrate concurrently.
          if self() == test_pid, do: send(test_pid, {:hydrated, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert :ok = BufferProcess.undo(buffer)
      {undone, state} = build_frame(state)

      assert [%{start_index: 250, delete_count: 2, insert_rows: [_restored]}] =
               undone.row_delta.splices

      # The undo returns the store to the rows it held before the insert.
      rows_without_line = apply_row_update(rows_with_line, undone)

      assert Enum.map(rows_without_line, &{&1.text, &1.spans}) ==
               Enum.map(base_rows, &{&1.text, &1.spans})

      assert :ok = BufferProcess.redo(buffer)
      {redone, state} = build_frame(state)

      assert [%{start_index: 250, delete_count: 1, insert_rows: [_, _]}] =
               redone.row_delta.splices

      rows_redone = apply_row_update(rows_without_line, redone)

      # Checked before the fresh build below, which hydrates in this process by design.
      refute_received {:hydrated, _metadata}

      assert Enum.map(rows_redone, &{&1.text, &1.spans}) ==
               Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
    end
  end

  describe "new highlight spans on a resident buffer (#4464)" do
    # Every line is 13 bytes plus its newline, so a line's byte offset is `line * 14`.
    @line "ordinary line"
    @line_bytes byte_size(@line) + 1

    defp install_spans(%{editor: editor} = state, version, spans) do
      buffer = editor.workspace.buffers.active

      syntax =
        case Map.fetch(editor.parser.highlighting.highlights, buffer) do
          {:ok, current} ->
            current

          :error ->
            editor.appearance.theme
            |> Highlight.from_theme()
            |> Highlight.put_names(["comment", "string"])
        end
        |> with_spans(buffer, version, spans)

      highlighting = Highlighting.put_highlight(editor.parser.highlighting, buffer, syntax)

      %{
        state
        | editor: %{editor | parser: Parser.accept_highlighting(editor.parser, highlighting)}
      }
    end

    defp line_span(line, first, last, capture),
      do: HighlightSpan.new(line * @line_bytes + first, line * @line_bytes + last, capture)

    # A warm 300-line resident buffer that already shows spans on lines 10 and 40. `lines` replaces lines by number
    # with text of the same byte length, so every line's byte offset stays `line * @line_bytes`.
    defp highlighted_state(lines \\ %{}) do
      editor =
        gui_state(
          content: Enum.map_join(0..299, "\n", &Map.get(lines, &1, @line)),
          rows: 12,
          cols: 60,
          filetype: :text
        )

      assert {:ok, false} =
               BufferProcess.set_option(editor.workspace.buffers.active, :wrap, false)

      {_model, state} = build_frame(editor)
      state = install_spans(state, 1, [line_span(10, 0, 8, 0), line_span(40, 0, 8, 0)])
      warm(state)
    end

    defp count_hydrations(fun) do
      test_pid = self()
      handler = {__MODULE__, :restyle_hydration, make_ref()}

      :telemetry.attach(
        handler,
        [:minga, :render, :full_hydration],
        fn _event, _measurements, metadata, _config ->
          # Telemetry runs in the process that emits it; other tests hydrate concurrently.
          if self() == test_pid, do: send(test_pid, {:hydrated, metadata})
        end,
        nil
      )

      try do
        result = fun.()
        {result, drain_hydrations(0)}
      after
        :telemetry.detach(handler)
      end
    end

    defp drain_hydrations(count) do
      receive do
        {:hydrated, _metadata} -> drain_hydrations(count + 1)
      after
        0 -> count
      end
    end

    test "only the rows whose highlights changed are sent, and nothing hydrates" do
      state = highlighted_state()

      # Line 10 keeps its span, line 40 loses it, and line 200 gains one.
      state = install_spans(state, 2, [line_span(10, 0, 8, 0), line_span(200, 9, 13, 1)])
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0

      assert [
               %{start_index: 40, delete_count: 1, insert_rows: [_]},
               %{start_index: 200, delete_count: 1, insert_rows: [_]}
             ] =
               model.row_delta.splices

      assert model.row_delta.base_row_count == 300
      assert model.row_delta.result_row_count == 300

      fresh = fresh_resident_frame(state.editor)
      assert model.content_digest == fresh.content_digest
    end

    test "new spans on a closed fold's closing line repaint the closer on its header" do
      # Line 180 is `end`, padded to the line's byte length; the padding is trimmed from the closer.
      closing = String.pad_trailing("end", byte_size(@line))
      state = warm(close_fold(highlighted_state(%{180 => closing}), 100, 180))

      state =
        install_spans(state, 2, [
          line_span(10, 0, 8, 0),
          line_span(40, 0, 8, 0),
          line_span(180, 0, 8, 0)
        ])

      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0

      assert [%{start_index: 100, delete_count: 1}, %{start_index: 180, delete_count: 1}] =
               model.row_delta.splices

      fresh = fresh_resident_frame(state.editor)
      assert model.content_digest == fresh.content_digest

      # The closer starts after the line, one cell, the three-cell capsule and one cell, and takes the span's colour.
      [%{insert_rows: [header]} | _] = model.row_delta.splices
      assert header.text == "ordinary line  ⋯  end"
      assert Enum.any?(header.spans, &(&1.start_col == 18 and &1.end_col == 21 and &1.fg != 0))
    end

    test "the same spans arriving again send no rows" do
      state = highlighted_state()
      state = install_spans(state, 2, [line_span(10, 0, 8, 0), line_span(40, 0, 8, 0)])
      {{model, _state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0
      assert model.row_delta.splices == []
    end

    test "a span that grows across many lines restyles each line it now covers" do
      state = highlighted_state()

      # A string opened on line 20 that runs to the end of line 29.
      state =
        install_spans(state, 2, [
          line_span(10, 0, 8, 0),
          HighlightSpan.new(20 * @line_bytes, 29 * @line_bytes + 13, 1),
          line_span(40, 0, 8, 0)
        ])

      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0
      assert [%{start_index: 20, delete_count: 10, insert_rows: rows}] = model.row_delta.splices
      assert Enum.map(rows, & &1.buf_line) == Enum.to_list(20..29)
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "an edit and its new spans in one frame share one row delta" do
      state = highlighted_state() |> type_at(5, 5 * @line_bytes, "x")

      # The edit moved every later byte by one; the new spans are in the new text's offsets.
      state =
        install_spans(state, 2, [
          HighlightSpan.new(10 * @line_bytes + 1, 10 * @line_bytes + 9, 0),
          HighlightSpan.new(200 * @line_bytes + 10, 200 * @line_bytes + 14, 1)
        ])

      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0

      assert [
               %{start_index: 5, delete_count: 1},
               %{start_index: 40, delete_count: 1},
               %{start_index: 200, delete_count: 1}
             ] =
               model.row_delta.splices

      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "spans left behind by an edit are repainted when the corrected spans arrive" do
      state = highlighted_state()
      buffer = state.editor.workspace.buffers.active

      # The keystroke frame: line 5 is spliced.
      # Lines 10 and 40 keep rows painted from their own records, which the parse result then replaces.
      BufferProcess.move_to(buffer, {5, 0})
      BufferProcess.insert_text(buffer, "x")
      {_edit_frame, state} = build_frame(state)
      state = follow_edit(state, EditDelta.insertion(5 * @line_bytes, {5, 0}, "x", {5, 1}))

      # The parse result: line 10's capture moves and grows, line 40's is the same capture one byte later.
      state =
        install_spans(state, 2, [
          HighlightSpan.new(10 * @line_bytes + 4, 10 * @line_bytes + 12, 0),
          HighlightSpan.new(40 * @line_bytes + 1, 40 * @line_bytes + 9, 0)
        ])

      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0
      assert [%{start_index: 10, delete_count: 1, insert_rows: [_]}] = model.row_delta.splices
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "a new line above highlighted lines paints them from their own records until the parse result arrives" do
      state = highlighted_state()
      buffer = state.editor.workspace.buffers.active

      # The keystroke frame is drawn before the buffer change reaches the highlight.
      BufferProcess.move_to(buffer, {5, 0})
      :ok = BufferProcess.insert_text(buffer, "\n")
      {_edit_frame, state} = build_frame(state)
      state = follow_edit(state, EditDelta.insertion(5 * @line_bytes, {5, 0}, "\n", {6, 0}))

      # A frame built from scratch before the parse result paints the highlighted lines where they moved.
      rows = fresh_resident_frame(state.editor).rows
      plain = Enum.at(rows, 10).spans

      assert Enum.at(rows, 11).spans == Enum.at(rows, 41).spans
      refute Enum.at(rows, 11).spans == plain
      assert Enum.at(rows, 40).spans == plain

      # The result for the new text changes no row, and every stored row paints as a fresh frame does.
      # Row identity after an inserted line differs from a fresh frame's, so rows are compared by text and spans.
      # The new empty line 5 is one byte, so line `n` below it starts at `(n - 1) * @line_bytes + 1`.
      moved = fn line ->
        HighlightSpan.new((line - 1) * @line_bytes + 1, (line - 1) * @line_bytes + 9, 0)
      end

      state = install_spans(state, 2, [moved.(11), moved.(41)])
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0
      assert model.row_delta.splices == []

      painted =
        for %VisualRow{row: row} <- ResidentStore.payloads(wrapped_store(state)),
            do: {row.text, row.spans}

      assert painted == Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
    end

    test "new spans wait for a frame whose text the highlight describes" do
      state = highlighted_state()
      buffer = state.editor.workspace.buffers.active

      # Line 40's capture changes, then a new line is typed above it before the frame.
      state = install_spans(state, 2, [line_span(10, 0, 8, 0), line_span(40, 0, 8, 1)])
      BufferProcess.move_to(buffer, {5, 0})
      :ok = BufferProcess.insert_text(buffer, "\n")

      # The highlight has not followed the edit, so its lines are not the frame's: only the edit is spliced.
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)
      assert hydrations == 0
      assert [%{start_index: 5, delete_count: 1, insert_rows: [_, _]}] = model.row_delta.splices

      # Once it has, the new capture is painted where line 40 moved, and every row paints as a fresh frame does.
      state = follow_edit(state, EditDelta.insertion(5 * @line_bytes, {5, 0}, "\n", {6, 0}))
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)
      assert hydrations == 0
      assert Enum.map(model.row_delta.splices, & &1.start_index) == [41]

      painted =
        for %VisualRow{row: row} <- ResidentStore.payloads(wrapped_store(state)),
            do: {row.text, row.spans}

      assert painted == Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
    end

    test "ten typed characters, each followed by its parse result, never hydrate" do
      state = highlighted_state()
      buffer = state.editor.workspace.buffers.active

      {_result, hydrations} =
        count_hydrations(fn ->
          Enum.reduce(1..10, state, fn typed, state ->
            # The keystroke frame, drawn before the buffer change reaches the highlight.
            BufferProcess.move_to(buffer, {5, 0})
            BufferProcess.insert_text(buffer, "x")
            {_model, state} = build_frame(state)
            state = follow_edit(state, EditDelta.insertion(5 * @line_bytes, {5, 0}, "x", {5, 1}))

            # The parse result, delivered the way the parser manager delivers it.
            # `typed` bytes now precede these lines. The capture also moves along its line each time, so every
            # result paints both lines differently from the one before.
            first = typed + rem(typed, 3) + 1

            spans = [
              HighlightSpan.new(10 * @line_bytes + first, 10 * @line_bytes + first + 6, 0),
              HighlightSpan.new(40 * @line_bytes + first, 40 * @line_bytes + first + 6, 0)
            ]

            {model, state} = state |> deliver_parse(spans) |> build_frame()
            # The spans were installed and painted: both highlighted lines are replaced in place.
            assert [%{start_index: 10, delete_count: 1}, %{start_index: 40, delete_count: 1}] =
                     model.row_delta.splices

            state
          end)
        end)

      assert hydrations == 0
    end

    test "a TODO marker outside the new comment spans loses its face" do
      lines = List.replace_at(List.duplicate(@line, 300), 3, "# TODO buy mi")
      editor = gui_state(content: Enum.join(lines, "\n"), rows: 12, cols: 60, filetype: :text)

      assert {:ok, false} =
               BufferProcess.set_option(editor.workspace.buffers.active, :wrap, false)

      {_model, state} = build_frame(editor)

      # With no spans every marker is in scope. Once spans exist, a marker is painted only inside a comment.
      state = state |> install_spans(1, []) |> warm()
      state = install_spans(state, 2, [line_span(200, 0, 8, 1)])
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0
      assert Enum.map(model.row_delta.splices, & &1.start_index) == [3, 200]
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end
  end

  describe "frames drawn before the highlight follows the edits (#4475)" do
    # Every line is one letter, painted with the capture of that letter, so a row painted from another line's
    # records shows a different color.
    @letters ["a", "b", "c"]

    defp lettered_state(wrap?, opts \\ []) do
      count = Keyword.get(opts, :lines, 300)
      width = Keyword.get(opts, :width, 1)

      content =
        Enum.map_join(
          0..(count - 1),
          "\n",
          &String.duplicate(Enum.at(@letters, rem(&1, 3)), width)
        )

      editor = gui_state(content: content, rows: 12, cols: 60, filetype: :text)
      buffer = editor.workspace.buffers.active
      assert {:ok, ^wrap?} = BufferProcess.set_option(buffer, :wrap, wrap?)
      editor = fold(editor, Keyword.get(opts, :fold))
      {_model, state} = build_frame(editor)

      highlight =
        editor.appearance.theme
        |> Highlight.from_theme()
        |> Highlight.put_names(["comment", "string", "keyword"])
        |> with_spans(buffer, 1, letter_spans(content))

      highlighting =
        Highlighting.put_highlight(state.editor.parser.highlighting, buffer, highlight)

      editor = %{
        state.editor
        | parser: Parser.accept_highlighting(state.editor.parser, highlighting)
      }

      warm(%{state | editor: editor})
    end

    defp letter_spans(text) do
      {spans, _offset} =
        text
        |> String.split("\n")
        |> Enum.flat_map_reduce(0, fn line, offset ->
          spans =
            case lettered(line) do
              nil -> []
              capture -> [HighlightSpan.new(offset, offset + byte_size(line), capture)]
            end

          {spans, offset + byte_size(line) + 1}
        end)

      spans
    end

    # A line of one repeated letter takes that letter's capture.
    defp lettered(<<letter::binary-size(1), rest::binary>>) do
      if rest == String.duplicate(letter, byte_size(rest)),
        do: Enum.find_index(@letters, &(&1 == letter))
    end

    defp lettered(""), do: nil

    defp fold(editor, nil), do: editor

    defp fold(editor, {first, last}) do
      id = editor.workspace.windows.active

      window =
        editor.workspace.windows.map
        |> Map.fetch!(id)
        |> MingaEditor.Window.set_extension_fold_ranges(
          [Minga.Editing.Fold.Range.new!(first, last)],
          []
        )
        |> MingaEditor.Window.fold_at(first, [])

      windows = MingaEditor.State.Windows.replace_window(editor.workspace.windows, id, window)
      %{editor | workspace: SessionState.set_windows(editor.workspace, windows)}
    end

    # Inserts a new line at the start of each line, highest first, and returns each edit's delta with the revision
    # the buffer gave it.
    defp insert_lines(state, lines) do
      buffer = state.editor.workspace.buffers.active

      for line <- lines do
        offset =
          BufferProcess.content(buffer)
          |> String.split("\n")
          |> Enum.take(line)
          |> Enum.reduce(0, &(byte_size(&1) + 1 + &2))

        BufferProcess.move_to(buffer, {line, 0})
        :ok = BufferProcess.insert_text(buffer, "\n")

        {EditDelta.insertion(offset, {line, 0}, "\n", {line + 1, 0}),
         BufferProcess.sync_revision(buffer)}
      end
    end

    defp follow_edits(state, edits),
      do:
        Enum.reduce(edits, state, fn {delta, revision}, state ->
          follow_edit(state, delta, revision)
        end)

    defp parse_current_text(state) do
      text = BufferProcess.content(state.editor.workspace.buffers.active)
      deliver_parse(state, letter_spans(text))
    end

    defp stored_rows(state),
      do:
        for(
          %VisualRow{row: row} <- ResidentStore.payloads(wrapped_store(state)),
          do: {row.text, row.spans}
        )

    defp fresh_rows(state),
      do: Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})

    defp settled_rows(state) do
      {_model, state} = state |> parse_current_text() |> build_frame()
      {_model, state} = build_frame(state)
      state
    end

    @eighteen Enum.to_list(190..20//-10)

    test "more separate edits than one frame splices exactly, drawn before their buffer changes, are repainted" do
      state = lettered_state(false)
      edits = insert_lines(state, @eighteen)

      assert {_splices, :widened} =
               EditDelta.line_splices_with_coverage(Enum.map(edits, &elem(&1, 0)))

      {_edit_frame, state} = build_frame(state)
      state = state |> follow_edits(edits) |> settled_rows()

      assert stored_rows(state) == fresh_rows(state)
    end

    for {name, lines} <- [
          {"above the fold", [5]},
          {"below the fold", [20]},
          {"on both sides of it", [20, 5]}
        ] do
      test "a folded window: an edit #{name} drawn before its buffer change paints every row as a fresh frame does" do
        state = lettered_state(false, fold: {8, 10})
        edits = insert_lines(state, unquote(lines))

        {edit_frame, state} = build_frame(state)
        assert {:resident, _rows} = edit_frame.row_store_mode

        state = state |> follow_edits(edits) |> settled_rows()
        assert stored_rows(state) == fresh_rows(state)
      end
    end

    test "the same edits drawn after their buffer changes paint every row as a fresh frame does" do
      state = lettered_state(false)
      edits = insert_lines(state, @eighteen)
      state = follow_edits(state, edits)
      {_edit_frame, state} = build_frame(state)
      state = settled_rows(state)

      assert stored_rows(state) == fresh_rows(state)
    end

    test "ten edits drawn before their buffer changes are spliced exactly and keep the compare to candidates" do
      state = lettered_state(false)
      edits = insert_lines(state, Enum.to_list(190..100//-10))

      assert {_splices, :exact} =
               EditDelta.line_splices_with_coverage(Enum.map(edits, &elem(&1, 0)))

      {_edit_frame, state} = build_frame(state)
      state = follow_edits(state, edits)
      {model, state} = state |> parse_current_text() |> build_frame()

      # Only the lines the edits touched are repainted: the n-th lowest edit's two lines moved down by n.
      touched =
        100..190//10
        |> Enum.with_index()
        |> MapSet.new(fn {line, moved} -> line + moved + 1 end)

      assert Enum.all?(model.row_delta.splices, &MapSet.member?(touched, &1.start_index))
      assert stored_rows(state) == fresh_rows(state)
    end

    test "a hydration drawn before the buffer change paints every row from its own records" do
      state = lettered_state(false)
      [edit] = insert_lines(state, [5])

      # Turning wrapping on rebuilds every row while the highlight still holds the lines before the edit.
      assert {:ok, true} =
               BufferProcess.set_option(state.editor.workspace.buffers.active, :wrap, true)

      {{_model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)
      assert hydrations == 1
      hydrated = stored_rows(state)

      # The rows were right already, and stay right once the buffer change arrives, with no parse result.
      state = follow_edits(state, [edit])
      assert hydrated == fresh_rows(state)
      {_model, state} = build_frame(state)
      assert stored_rows(state) == fresh_rows(state)
    end

    test "replacing the text with the same text keeps every row's colors" do
      state = lettered_state(false)
      buffer = state.editor.workspace.buffers.active
      before = stored_rows(state)

      # A format on save of text that was already formatted.
      version = BufferProcess.version(buffer)
      content = BufferProcess.content(buffer)

      assert {:ok, ^version} =
               BufferProcess.replace_content_if_version(buffer, version, content, :user)

      {{_model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)
      assert hydrations == 0
      assert stored_rows(state) == before
      assert Enum.any?(before, fn {_text, spans} -> Enum.any?(spans, &(&1.fg != nil)) end)
    end

    # Edits at {1, 2}, each with the lines it leaves changed in the new text.
    @windowed_edits [
      {"a new line", {1, 2, 1, 2, "\n\n"}, 1..3},
      {"a joined line", {1, 4, 2, 0, ""}, 1..1},
      {"a pasted block", {1, 2, 1, 2, "x\ny\nz"}, 1..3}
    ]

    # Each window the windowed path paints: past the residence limit, and folded with wrapping. An unwrapped
    # folded window is resident (#4388); its case is with the resident ones above.
    @windowed_windows [
      {"a buffer too large for residence", [lines: 65_600, width: 4], false},
      {"a folded wrapped window", [width: 4, fold: {8, 10}], true}
    ]

    for {window_name, opts, wrap?} <- @windowed_windows,
        {edit_name, edit, changed} <- @windowed_edits do
      test "#{window_name}: #{edit_name} drawn before its buffer change keeps every other line's colors" do
        state = lettered_state(unquote(wrap?), unquote(opts))
        {_model, state} = build_frame(state)
        buffer = state.editor.workspace.buffers.active
        {l1, c1, l2, c2, text} = unquote(Macro.escape(edit))
        delta = edit_delta(buffer, {l1, c1}, {l2, c2}, text)
        assert :ok = BufferProcess.apply_edit(buffer, l1, c1, l2, c2, text)
        revision = BufferProcess.sync_revision(buffer)

        {keystroke, state} = build_frame(state)
        assert keystroke.row_store_mode == :windowed

        state = follow_edit(state, delta, revision)
        fresh = windowed_rows(fresh_frame(state.editor))
        changed = unquote(Macro.escape(changed))

        # Folds follow the edit only with its buffer change, so rows are compared where both frames show the same
        # text on the same line.
        unchanged =
          for {{_type, line, _index} = key, {text, spans}} <- windowed_rows(keystroke),
              line not in changed,
              {^text, _fresh_spans} <- [Map.get(fresh, key)],
              do: {key, spans}

        assert Enum.count_until(unchanged, 6) == 6

        assert Enum.all?(unchanged, fn {key, spans} ->
                 elem(Map.fetch!(fresh, key), 1) == spans
               end)
      end
    end

    defp edit_delta(buffer, {l1, c1}, {l2, c2}, text) do
      lines = buffer |> BufferProcess.content() |> String.split("\n")

      byte = fn line, col ->
        (lines |> Enum.take(line) |> Enum.reduce(0, &(byte_size(&1) + 1 + &2))) + col
      end

      new_end =
        case text |> String.split("\n") |> Enum.reverse() do
          [only] -> {l1, c1 + byte_size(only)}
          [last | earlier] -> {l1 + length(earlier), byte_size(last)}
        end

      %EditDelta{
        start_byte: byte.(l1, c1),
        old_end_byte: byte.(l2, c2),
        new_end_byte: byte.(l1, c1) + byte_size(text),
        start_position: {l1, c1},
        old_end_position: {l2, c2},
        new_end_position: new_end,
        inserted_text: text
      }
    end

    defp fresh_frame(editor) do
      {_arming_frame, state} = build_frame(editor)
      {model, _state} = build_frame(Map.put(state, :keyframe?, true))
      model
    end

    defp windowed_rows(model),
      do: Map.new(model.rows, &{{&1.row_type, &1.buf_line, &1.visual_index}, {&1.text, &1.spans}})
  end

  describe "semantic tokens on a resident buffer (#4475)" do
    # Delivers a semantic token response for the buffer's current text through the LSP event handler.
    # The tokens have length 4 at `{line, column}`, of type `variable` or `function`.
    # A server sends tokens in document order, which the relative encoding needs.
    defp deliver_tokens(state, tokens),
      do: deliver_token_response(state, {:ok, %{"data" => token_data(tokens)}})

    # Announces that the language server holds the buffer's current text, as the language client does.
    # Then answers the request that follows with `result`.
    # The buffer's process converts a usable answer, and the Editor, which this test process stands in for, installs it.
    defp deliver_token_response(state, result) do
      {state, ref} = announce_sync(state)
      answer_request(state, ref, result)
    end

    # The language server's copy of the buffer advanced to its current text.
    # The Editor requests tokens for it from the buffer's client, the test process.
    # Returns the request's reference.
    defp announce_sync(%{editor: editor} = state) do
      buffer = editor.workspace.buffers.active
      [client] = Minga.LSP.SyncServer.clients_for_buffer(buffer)
      snapshot = BufferProcess.text_snapshot(buffer)

      context = %Minga.LSP.DocumentContext{
        client: client,
        buffer: buffer,
        uri: "file:///tmp/resident-semantic.ex",
        buffer_revision: snapshot.version,
        buffer_sequence: snapshot.sequence,
        lsp_version: System.unique_integer([:positive]),
        encoding: :utf16
      }

      synced = %Minga.LSP.DocumentSyncedEvent{
        context: context,
        semantic_token_legend: {["variable", "function"], []}
      }

      editor = MingaEditor.SemanticTokenSync.document_synced(editor, synced)
      assert_receive {:"$gen_cast", {:semantic_tokens_request, ^context, _caller, ref}}
      {%{state | editor: editor}, ref}
    end

    defp answer_request(%{editor: editor} = state, ref, result) do
      {editor, _effects} =
        MingaEditor.Handlers.LspEventHandler.handle(editor, {:lsp_response, ref, result})

      %{state | editor: install_converted_tokens(editor, ref, result)}
    end

    # Encodes tokens of length 4 at `{line, column}`, of type `variable` or `function`, in document order.
    defp token_data(tokens) do
      {data, _previous} =
        Enum.flat_map_reduce(Enum.sort(tokens), {0, 0}, fn {line, column, type},
                                                           {previous_line, previous_column} ->
          start = if line == previous_line, do: column - previous_column, else: column
          {[line - previous_line, start, 4, type, 0], {line, column}}
        end)

      data
    end

    defp install_converted_tokens(editor, ref, {:ok, %{"data" => data}}) when is_list(data) do
      assert_receive {:buffer_lines, {:semantic_tokens, ^ref}, _lines} = converted
      {editor, _effects} = MingaEditor.Handlers.LspEventHandler.handle(editor, converted)
      editor
    end

    defp install_converted_tokens(editor, _ref, _nil_or_error), do: editor

    # Counts the candidate lines the restyles of `fun`'s frames hashed, and the full hydrations.
    defp count_candidates(fun) do
      test_pid = self()
      handler = {__MODULE__, :semantic_candidates, make_ref()}

      :telemetry.attach(
        handler,
        [:minga, :render, :stage, :stop],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid and metadata[:stage] == :restyle_candidates,
            do: send(test_pid, {:candidates, metadata.count})
        end,
        nil
      )

      try do
        {result, hydrations} = count_hydrations(fun)
        {result, drain_candidates([]), hydrations}
      after
        :telemetry.detach(handler)
      end
    end

    defp drain_candidates(counts) do
      receive do
        {:candidates, count} -> drain_candidates([count | counts])
      after
        0 -> Enum.reverse(counts)
      end
    end

    # The highlighted 300-line buffer with a language server's tokens on lines 5, 10, 100 and 150.
    defp semantic_state do
      state = highlighted_state()
      buffer = state.editor.workspace.buffers.active

      # No request is sent: the test answers as the buffer's language client, so the test process stands in for it.
      Minga.LSP.SyncServer.put_clients(buffer, [self()])
      on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)

      state
      |> deliver_tokens([{5, 0, 0}, {10, 2, 1}, {100, 4, 0}, {150, 0, 1}])
      |> warm()
    end

    defp painted(state),
      do:
        for(
          %VisualRow{row: row} <- ResidentStore.payloads(wrapped_store(state)),
          do: {row.text, row.spans}
        )

    test "a token response that changes the tokens of two lines hashes and repaints only those rows" do
      state = semantic_state()

      # Line 100 loses its token and line 200 gains one; the others are the same.
      state = deliver_tokens(state, [{5, 0, 0}, {10, 2, 1}, {150, 0, 1}, {200, 4, 0}])
      {{model, state}, candidates, hydrations} = count_candidates(fn -> build_frame(state) end)

      assert hydrations == 0
      assert candidates == [2]

      assert Enum.map(model.row_delta.splices, &{&1.start_index, &1.delete_count}) == [
               {100, 1},
               {200, 1}
             ]

      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "the same tokens arriving again hash no line and send no row" do
      state = semantic_state()
      state = deliver_tokens(state, [{5, 0, 0}, {10, 2, 1}, {100, 4, 0}, {150, 0, 1}])
      {{model, _state}, candidates, hydrations} = count_candidates(fn -> build_frame(state) end)

      assert hydrations == 0
      assert candidates == [0]
      assert model.row_delta.splices == []
    end

    test "an edit keeps the semantic colors of the lines it did not touch, and the next response paints as a fresh frame" do
      state = semantic_state()
      buffer = state.editor.workspace.buffers.active
      before = painted(state)

      # The keystroke frame is drawn before the buffer change reaches the highlight and the tokens.
      BufferProcess.move_to(buffer, {5, 0})
      :ok = BufferProcess.insert_text(buffer, "\n")

      {{edit_frame, state}, _candidates, hydrations} =
        count_candidates(fn -> build_frame(state) end)

      assert hydrations == 0

      assert [%{start_index: 5, delete_count: 1, insert_rows: [_, _]}] =
               edit_frame.row_delta.splices

      # Every line below the new one still paints with its tokens, moved with it.
      after_edit = painted(state)
      assert Enum.at(after_edit, 101) == Enum.at(before, 100)
      assert Enum.at(after_edit, 151) == Enum.at(before, 150)
      assert Enum.at(after_edit, 11) == Enum.at(before, 10)

      # The buffer change reaches the highlight and the tokens; nothing is repainted for it.
      state = follow_edit(state, EditDelta.insertion(5 * @line_bytes, {5, 0}, "\n", {6, 0}))
      {{model, state}, _candidates, hydrations} = count_candidates(fn -> build_frame(state) end)
      assert hydrations == 0
      assert model.row_delta.splices == []

      # The server answers for the new text. Line 5 was split at its start, which the tokens followed exactly, so
      # only the two lines the split stamped are hashed and no row changes.
      state = deliver_tokens(state, [{6, 0, 0}, {11, 2, 1}, {101, 4, 0}, {151, 0, 1}])
      {{model, state}, candidates, hydrations} = count_candidates(fn -> build_frame(state) end)
      assert hydrations == 0
      assert candidates == [2]
      assert model.row_delta.splices == []

      assert painted(state) ==
               Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})

      # A character typed before the token on line 101 leaves the token's columns as they were until the answer,
      # as the parser's records do; the answer moves it and repaints that row alone.
      BufferProcess.move_to(buffer, {101, 0})
      :ok = BufferProcess.insert_text(buffer, "x")
      {{edit_frame, state}, _candidates, 0} = count_candidates(fn -> build_frame(state) end)
      assert [%{start_index: 101, delete_count: 1}] = edit_frame.row_delta.splices

      state =
        follow_edit(state, EditDelta.insertion(100 * @line_bytes + 1, {101, 0}, "x", {101, 1}))

      state = deliver_tokens(state, [{6, 0, 0}, {11, 2, 1}, {101, 5, 0}, {151, 0, 1}])
      {{model, state}, candidates, hydrations} = count_candidates(fn -> build_frame(state) end)
      assert hydrations == 0
      assert candidates == [1]
      assert Enum.map(model.row_delta.splices, & &1.start_index) == [101]

      assert painted(state) ==
               Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
    end

    # The first row of #4483's temporal matrix, through the real pipeline.
    # The frames between an edit and the token answer for the text after it keep the old tokens on their characters.
    # The answer repaints only its rows.
    test "an edit, its parse result, the server's sync and the token answer repaint only the edited row once" do
      state = semantic_state()
      buffer = state.editor.workspace.buffers.active
      before = painted(state)

      # A character typed before the token on line 100.
      BufferProcess.move_to(buffer, {100, 0})
      :ok = BufferProcess.insert_text(buffer, "x")
      {{edit_frame, state}, _candidates, 0} = count_candidates(fn -> build_frame(state) end)
      assert [%{start_index: 100, delete_count: 1}] = edit_frame.row_delta.splices

      state = follow_edit(state, EditDelta.insertion(100 * @line_bytes, {100, 0}, "x", {100, 1}))
      state = deliver_parse(state, [line_span(10, 0, 8, 0), line_span(40, 0, 8, 0)])
      {{model, state}, _candidates, 0} = count_candidates(fn -> build_frame(state) end)
      assert model.row_delta.splices == []

      # The server receives the change and the Editor asks it for the new text's tokens: no frame changes.
      revisions = state.editor.lsp.semantic_token_revisions
      {state, ref} = announce_sync(state)
      assert state.editor.lsp.semantic_token_revisions == revisions
      {{model, state}, _candidates, 0} = count_candidates(fn -> build_frame(state) end)
      assert model.row_delta.splices == []

      # Every row but the edited one still paints as it did before the edit, its tokens on the same characters.
      throughout = painted(state)

      for line <- Enum.to_list(0..299) -- [100],
          do: assert(Enum.at(throughout, line) == Enum.at(before, line), "row #{line} changed")

      # The answer moves the token on line 100 by the typed character, and repaints that row alone, once.
      tokens = [{5, 0, 0}, {10, 2, 1}, {100, 5, 0}, {150, 0, 1}]
      state = answer_request(state, ref, {:ok, %{"data" => token_data(tokens)}})
      {{model, state}, candidates, 0} = count_candidates(fn -> build_frame(state) end)
      assert candidates == [1]
      assert Enum.map(model.row_delta.splices, & &1.start_index) == [100]

      {{model, state}, _candidates, 0} = count_candidates(fn -> build_frame(state) end)
      assert model.row_delta.splices == []

      assert painted(state) ==
               Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
    end

    @semantic_tokens [{5, 0, 0}, {10, 2, 1}, {100, 4, 0}, {150, 0, 1}]

    # The buffer's own unknown change for a content replacement, delivered to the editor as the event bus does.
    # Every change the buffer published up to its current sequence, described or unknown, in order.
    defp deliver_replacement_change(state, buffer) do
      {_version, sequence} = BufferProcess.sync_revision(buffer)
      deliver_changes_until(state, buffer, sequence)
    end

    defp deliver_changes_until(%{editor: editor} = state, buffer, sequence) do
      assert_receive {:minga_event, :buffer_changed, %BufferChangedEvent{buffer: ^buffer} = event}
      {editor, _effects} = FileEventHandler.handle(editor, {:minga_event, :buffer_changed, event})
      state = %{state | editor: editor}

      if event.sequence < sequence,
        do: deliver_changes_until(state, buffer, sequence),
        else: state
    end

    # The semantic state with its buffer bound to a file of the same text, so a reload can replace it.
    defp file_semantic_state do
      state = semantic_state()
      buffer = state.editor.workspace.buffers.active

      path =
        Path.join(System.tmp_dir!(), "semantic-reload-#{System.unique_integer([:positive])}.txt")

      File.write!(path, BufferProcess.content(buffer))
      on_exit(fn -> File.rm(path) end)
      Minga.Events.subscribe(:buffer_changed)
      :ok = BufferProcess.open(buffer, path)

      state
      |> deliver_replacement_change(buffer)
      |> deliver_parse([line_span(10, 0, 8, 0), line_span(40, 0, 8, 0)])
      |> deliver_tokens(@semantic_tokens)
      |> warm()
      |> Map.put(:path, path)
    end

    defp replace_content(state, buffer, :reload, text) do
      File.write!(state.path, text)
      :ok = BufferProcess.reload(buffer)
    end

    defp replace_content(_state, buffer, :replace_generated_content, text),
      do: :ok = BufferProcess.replace_generated_content(buffer, text)

    defp replace_content(_state, buffer, :replace_content_with_decorations, text),
      do: :ok = BufferProcess.replace_content_with_decorations(buffer, text, & &1)

    defp replace_content(_state, buffer, :accept_saved_content, text),
      do: :ok = BufferProcess.accept_saved_content(buffer, text)

    defp answer(state, :result), do: deliver_tokens(state, [{60, 0, 1} | @semantic_tokens])
    defp answer(state, :nil_result), do: deliver_token_response(state, {:ok, nil})
    defp answer(state, :error), do: deliver_token_response(state, {:error, :content_modified})
    defp answer(state, :never), do: state

    for producer <- [
          :replace_generated_content,
          :replace_content_with_decorations,
          :accept_saved_content,
          :reload
        ],
        response <- [:result, :nil_result, :error, :never] do
      test "after #{producer}, rows paint as a fresh frame once the parse result arrives, with the token answer #{response}" do
        state = if unquote(producer) == :reload, do: file_semantic_state(), else: semantic_state()
        buffer = state.editor.workspace.buffers.active
        Minga.Events.subscribe(:buffer_changed)

        # Line 60 changes: the old tokens and highlights describe the old text.
        text =
          BufferProcess.content(buffer)
          |> String.split("\n")
          |> List.replace_at(60, "changed text!")
          |> Enum.join("\n")

        replace_content(state, buffer, unquote(producer), text)

        state = deliver_replacement_change(state, buffer)
        {_replacement_frame, state} = build_frame(state)

        state =
          state
          |> deliver_parse([
            line_span(10, 0, 8, 0),
            line_span(40, 0, 8, 0),
            line_span(60, 0, 7, 1)
          ])
          |> answer(unquote(response))

        {_model, state} = build_frame(state)
        {_model, state} = build_frame(state)

        assert painted(state) ==
                 Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
      end
    end

    for producer <- [:accept_saved_content, :reload] do
      test "#{producer} changing one line repaints that row alone and keeps every other row's syntax and tokens" do
        state = if unquote(producer) == :reload, do: file_semantic_state(), else: semantic_state()
        buffer = state.editor.workspace.buffers.active
        Minga.Events.subscribe(:buffer_changed)
        before = painted(state)
        plain = before |> Enum.at(20) |> elem(1)

        text =
          BufferProcess.content(buffer)
          |> String.split("\n")
          |> List.replace_at(60, "changed text!")
          |> Enum.join("\n")

        replace_content(state, buffer, unquote(producer), text)

        # The frame drawn before the change reaches the highlight and the tokens: only line 60 is rebuilt, and
        # every other row keeps the syntax and semantic faces it had.
        {{model, state}, _candidates, hydrations} = count_candidates(fn -> build_frame(state) end)
        assert hydrations == 0
        assert Enum.map(model.row_delta.splices, &{&1.start_index, &1.delete_count}) == [{60, 1}]
        after_write = painted(state)

        for line <- Enum.to_list(0..299) -- [60],
            do: assert(Enum.at(after_write, line) == Enum.at(before, line), "row #{line} changed")

        for line <- [5, 10, 40, 100, 150],
            do:
              refute(Enum.at(after_write, line) |> elem(1) == plain, "row #{line} lost its faces")

        # The change reaches the highlight and the tokens: they follow it, nothing is repainted.
        state = deliver_replacement_change(state, buffer)
        {{model, state}, _candidates, 0} = count_candidates(fn -> build_frame(state) end)
        assert model.row_delta.splices == []

        # The parse result and the token answer for the new text restyle line 60 alone.
        state =
          state
          |> deliver_parse([
            line_span(10, 0, 8, 0),
            line_span(40, 0, 8, 0),
            line_span(60, 0, 7, 1)
          ])
          |> deliver_tokens([{60, 0, 1} | @semantic_tokens])

        {{model, state}, candidates, hydrations} = count_candidates(fn -> build_frame(state) end)
        assert hydrations == 0
        assert candidates == [1]
        assert Enum.map(model.row_delta.splices, & &1.start_index) == [60]

        assert painted(state) ==
                 Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
      end
    end

    test "an unknown change the tokens never hear of still repaints the parser's result: the stale layer is left out" do
      state = semantic_state()
      buffer = state.editor.workspace.buffers.active

      text =
        BufferProcess.content(buffer)
        |> String.split("\n")
        |> List.replace_at(60, "changed text!")
        |> Enum.join("\n")

      # Opening another file is an unknown change: no edit leads from the tokens' text to this one.
      path =
        Path.join(System.tmp_dir!(), "semantic-open-#{System.unique_integer([:positive])}.txt")

      File.write!(path, text)
      on_exit(fn -> File.rm(path) end)
      :ok = BufferProcess.open(buffer, path)

      # The unknown change reaches the parser's store before the parse result the buffer publishes after it. The
      # tokens never hear of it: the layer stays behind.
      {_replacement_frame, state} = build_frame(state)
      {_version, sequence} = BufferProcess.sync_revision(buffer)

      highlighting =
        Highlighting.put_highlight(
          state.editor.parser.highlighting,
          buffer,
          state.editor.parser.highlighting.highlights
          |> Map.fetch!(buffer)
          |> Highlight.apply_buffer_change(nil, sequence)
        )

      state = %{
        state
        | editor: %{
            state.editor
            | parser: Parser.accept_highlighting(state.editor.parser, highlighting)
          }
      }

      state =
        deliver_parse(state, [
          line_span(10, 0, 8, 0),
          line_span(40, 0, 8, 0),
          line_span(60, 0, 7, 1)
        ])

      {_model, state} = build_frame(state)
      {model, state} = build_frame(state)

      assert model.row_delta.splices == []
      rows = Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
      assert painted(state) == rows
      plain = Enum.at(rows, 20) |> elem(1)
      refute Enum.at(rows, 60) |> elem(1) == plain
    end

    test "a buffer whose syntax the parser withdrew still paints and hydrates its tokens" do
      state = semantic_state()
      buffer = state.editor.workspace.buffers.active
      highlight = Map.fetch!(state.editor.parser.highlighting.highlights, buffer)
      cleared = Minga.Test.HighlightFixture.withdraw(highlight)
      highlighting = Highlighting.put_highlight(state.editor.parser.highlighting, buffer, cleared)

      editor = %{
        state.editor
        | parser: Parser.accept_highlighting(state.editor.parser, highlighting)
      }

      state = %{state | editor: editor}

      {{model, state}, _candidates, hydrations} = count_candidates(fn -> build_frame(state) end)
      assert hydrations == 0
      fresh = fresh_resident_frame(state.editor)
      assert model.content_digest == fresh.content_digest

      plain = Enum.at(fresh.rows, 20).spans
      refute Enum.at(fresh.rows, 100).spans == plain
      assert Enum.at(fresh.rows, 40).spans == plain
    end
  end

  describe "scrolling during and after a parse result (#4456)" do
    # Each line is a letter and its five-digit number, such as "c00005", painted with that letter's capture.
    # A row painted from another line's records shows another color.
    # A row shown at the wrong place shows another number.
    # Every line is 6 bytes plus its newline, so line `n` starts at byte `n * 7`.
    @scroll_line_bytes 7

    defp scroll_line(n),
      do: Enum.at(@letters, rem(n, 3)) <> String.pad_leading(Integer.to_string(n), 5, "0")

    # The spans a parse of `text` returns: a line of a letter and digits takes that letter's capture.
    defp scroll_spans(text) do
      for [{offset, size}] <- Regex.scan(~r/^[abc][0-9]+$/m, text, return: :index) do
        HighlightSpan.new(offset, offset + size, :binary.at(text, offset) - ?a)
      end
    end

    defp scroll_capture(text) do
      case Regex.run(~r/\A([abc])\d+\z/, text) do
        [_text, letter] -> Enum.find_index(@letters, &(&1 == letter))
        nil -> nil
      end
    end

    # A warm highlighted buffer and a headless frontend that holds every frame from a keyframe on.
    defp scroll_state(opts \\ []) do
      count = Keyword.get(opts, :lines, 400)
      wrap? = Keyword.get(opts, :wrap, false)
      numbered_lines = min(count, 400)
      numbered = Enum.map_join(0..(numbered_lines - 1), "\n", &scroll_line/1)

      # The test scrolls among the numbered lines. A plain tail can cross the
      # residence ceiling without synthesizing highlights for unvisited rows.
      content = numbered <> :binary.copy("\n", count - numbered_lines)
      editor = gui_state(content: content, rows: 12, cols: 60, filetype: :text)
      buffer = editor.workspace.buffers.active
      assert {:ok, ^wrap?} = BufferProcess.set_option(buffer, :wrap, wrap?)
      editor = fold(editor, Keyword.get(opts, :fold))
      {_model, state} = build_frame(editor)

      highlight =
        editor.appearance.theme
        |> Highlight.from_theme()
        |> Highlight.put_names(["comment", "string", "keyword"])
        |> with_spans(buffer, 1, scroll_spans(content))

      highlighting =
        Highlighting.put_highlight(state.editor.parser.highlighting, buffer, highlight)

      editor = %{
        state.editor
        | parser: Parser.accept_highlighting(state.editor.parser, highlighting)
      }

      %{state | editor: editor} |> warm() |> attach_frontend()
    end

    # Starts the frontend under test and the one the oracle frames go to, and sends the first frame as a keyframe.
    defp attach_frontend(state) do
      [port, fresh_port] =
        for role <- [:incremental, :fresh] do
          start_supervised!(
            Supervisor.child_spec({HeadlessPort, width: 60, height: 14}, id: {role, make_ref()})
          )
        end

      frontend = %{port: port, fresh_port: fresh_port, caches: Caches.new(), seq: 0, mode: nil}

      {_model, state} =
        state |> Map.put(:frontend, frontend) |> Map.put(:keyframe?, true) |> present()

      state
    end

    # Builds one frame and sends it to the frontend, which applies it by the rules the Swift and Go frontends follow.
    # A row delta applies to the frame it holds, its row references must be retained, and its row revision must match.
    defp present(%{frontend: frontend} = state) do
      keyframe? = Map.get(state, :keyframe?, false)
      {model, built} = build_frame(state)
      caches = if keyframe?, do: Caches.new(), else: frontend.caches
      {commands, caches} = GUI.encode_windows([model], caches)
      seq = frontend.seq + 1
      base = if keyframe?, do: 0, else: frontend.seq

      assert :accepted = HeadlessPort.send_transaction(frontend.port, seq, base, 0, commands)
      assert HeadlessPort.production_state(frontend.port).outcome == :accepted

      frontend = %{
        frontend
        | caches: Caches.acknowledge_pending_window_deltas(caches),
          seq: seq,
          mode: model.row_store_mode
      }

      {model, Map.put(built, :frontend, frontend)}
    end

    # The window the frontend holds.
    defp held(state),
      do: HeadlessPort.window(state.frontend.port, state.editor.workspace.windows.active)

    # The window a frontend holds after a fresh frame of the same state, the oracle.
    defp oracle(state) do
      model = fresh_frame(state.editor)
      {commands, _caches} = GUI.encode_windows([model], Caches.new())
      port = state.frontend.fresh_port
      assert :accepted = HeadlessPort.send_transaction(port, 1, 0, 0, commands)
      assert HeadlessPort.production_state(port).outcome == :accepted
      HeadlessPort.window(port, model.window_id)
    end

    # Each held row with the source line it stands for.
    # A resident row's line is the sum of the counts before its group (docs/GUI_PROTOCOL.md, "Resident source lines").
    # Its embedded `buf_line` may be historical.
    defp held_lines(%{rows: rows}, :windowed), do: Enum.map(rows, &{&1.buf_line, &1})

    defp held_lines(%{rows: rows}, {:resident, _count}) do
      {lines, _next} =
        Enum.map_reduce(rows, 0, fn row, next ->
          case row.source_lines do
            0 -> {{max(next - 1, 0), row}, next}
            count -> {{next, row}, next + count}
          end
        end)

      lines
    end

    # The held rows the viewport shows, from the committed anchor down.
    defp visible_rows(state) do
      window = held(state)
      %{top: top, visual_row_offset: offset, rows: rows} = window.geometry.viewport

      window
      |> held_lines(state.frontend.mode)
      |> Enum.drop_while(fn {line, _row} -> line < top end)
      |> Enum.slice(offset, rows)
    end

    defp identity(rows), do: Enum.map(rows, &{&1.row_id, &1.content_hash, &1.text})

    defp rows_sent(%{row_delta: delta}),
      do: Enum.sum_by(delta.splices, &length(&1.insert_rows))

    defp splice_ranges(%{row_delta: delta}),
      do: Enum.map(delta.splices, &{&1.start_index, &1.delete_count, length(&1.insert_rows)})

    # Fails unless every normal row the frontend holds shows its own line's text, naming the first rows that do not.
    defp assert_no_blank_rows(state) do
      rows = held_lines(held(state), state.frontend.mode)
      buffer = state.editor.workspace.buffers.active

      line_count =
        Enum.reduce(rows, 0, fn
          {line, %{row_type: :normal}}, count -> max(count, line + 1)
          _row, count -> count
        end)

      # Keep the oracle independent of the renderer's cached line offsets.
      lines =
        buffer
        |> BufferProcess.content()
        |> String.splitter("\n")
        |> Enum.take(line_count)
        |> List.to_tuple()

      wrong =
        for {{line, %{row_type: :normal} = row}, rank} <- Enum.with_index(rows),
            text = elem(lines, line),
            row.text != text,
            do:
              "row #{rank} (line #{line}) shows #{inspect(row.text)} with spans #{inspect(row.spans)}, " <>
                "but the buffer has #{inspect(text)}"

      assert wrong == [], "blank or misplaced rows:\n" <> Enum.join(Enum.take(wrong, 5), "\n")
    end

    # Fails unless the frontend holds the rows a fresh frame of the same state does, naming the first rows that differ.
    # A resident row's id and `buf_line` may differ from a fresh frame's after lines move, so they are not compared.
    defp assert_no_stale_rows(state) do
      held = held(state)
      fresh = oracle(state)
      shown = Enum.map(held.rows, &stale_key(&1, state.frontend.mode))
      expected = Enum.map(fresh.rows, &stale_key(&1, state.frontend.mode))

      assert Map.take(held.geometry.viewport, [:top, :visual_row_offset]) ==
               Map.take(fresh.geometry.viewport, [:top, :visual_row_offset])

      assert Enum.count(shown) == Enum.count(expected),
             "the frontend holds #{Enum.count(shown)} rows, a fresh frame #{Enum.count(expected)}"

      stale =
        for {{actual, wanted}, rank} <- Enum.with_index(Enum.zip(shown, expected)),
            actual != wanted,
            do:
              "row #{rank}: a fresh frame has #{inspect(wanted)}, the frontend holds #{inspect(actual)}"

      assert stale == [], "stale rows:\n" <> Enum.join(Enum.take(stale, 5), "\n")
    end

    defp stale_key(row, :windowed), do: {row.row_type, row.buf_line, row.text, shown_spans(row)}
    defp stale_key(row, {:resident, _count}), do: {row.row_type, row.text, shown_spans(row)}

    # A row's spans as both of the frontend's row decoders give them: a row a delta sends carries no font fields.
    defp shown_spans(row),
      do: Enum.map(row.spans, &Map.take(&1, [:start_col, :end_col, :fg, :bg, :attrs]))

    # The foreground each letter's capture paints, from the theme, independent of the painter under test.
    defp letter_fgs(state) do
      registry = Highlight.from_theme(state.editor.appearance.theme).face_registry

      Map.new(Enum.with_index(["comment", "string", "keyword"]), fn {name, capture} ->
        {capture, registry |> FaceRegistry.style_for(name) |> Map.fetch!(:fg)}
      end)
    end

    defp painted_with?(row, fg),
      do:
        Enum.any?(
          row.spans,
          &(&1.fg == fg and &1.start_col == 0 and &1.end_col >= byte_size(row.text))
        )

    # Fails unless every lettered row the frontend holds has its own letter's color, naming those that do not.
    # A row whose text is not a letter and digits has no color to check.
    defp assert_own_colors(state) do
      fgs = letter_fgs(state)

      wrong =
        for {line, %{row_type: :normal} = row} <- held_lines(held(state), state.frontend.mode),
            capture = scroll_capture(row.text),
            capture != nil,
            not painted_with?(row, Map.fetch!(fgs, capture)),
            do:
              "line #{line} #{inspect(row.text)} wants fg #{Map.fetch!(fgs, capture)}: #{inspect(row.spans)}"

      assert wrong == [],
             "rows painted with another line's colors:\n" <> Enum.join(Enum.take(wrong, 5), "\n")
    end

    # Moves the viewport so `line` is on screen: the wheel commits an anchor at `line`, the cursor scrolls to it.
    defp scroll_to(state, :wheel, line) do
      id = state.editor.workspace.windows.active
      delta = line - Map.fetch!(state.editor.workspace.windows.map, id).viewport.top
      direction = if delta < 0, do: :up, else: :down
      %{state | editor: Mouse.handle_scroll_batch(state.editor, id, delta, direction)}
    end

    defp scroll_to(state, :cursor, line) do
      assert :ok = BufferProcess.move_to(state.editor.workspace.buffers.active, {line, 0})
      state
    end

    # Fails unless the frontend's committed anchor shows `line`.
    # A windowed top counts the lines a fold leaves.
    defp assert_shows(%{frontend: %{mode: :windowed}} = state, line) do
      window = held(state)
      %{top: top, rows: rows} = window.geometry.viewport
      assert line in top..(top + rows - 1)//1 or Enum.any?(window.rows, &(&1.buf_line == line))
      assert top in (line - rows - 2)..line//1, "line #{line} is not on screen at top #{top}"
    end

    defp assert_shows(state, line) do
      %{top: top, rows: rows} = held(state).geometry.viewport
      assert line in top..(top + rows - 1)//1, "line #{line} is not on screen at top #{top}"
      assert [{^top, _row} | _rows] = visible_rows(state)
    end

    # Replaces the half-open range from `{l1, c1}` to `{l2, c2}` with `text`.
    # Returns the edit's buffer change, which the highlight has not followed yet.
    defp scroll_edit(state, {l1, c1, l2, c2, text}) do
      buffer = state.editor.workspace.buffers.active
      delta = edit_delta(buffer, {l1, c1}, {l2, c2}, text)
      length = delta.old_end_byte - delta.start_byte
      version = BufferProcess.version(buffer)

      assert {:ok, _version} =
               BufferProcess.replace_byte_range_if_version(
                 buffer,
                 version,
                 {l1, c1},
                 length,
                 text
               )

      {delta, BufferProcess.sync_revision(buffer)}
    end

    defp parse_scroll_text(state) do
      text = BufferProcess.content(state.editor.workspace.buffers.active)
      deliver_parse(state, scroll_spans(text))
    end

    # Line 5 is "c00005"; the edit makes it "a00005", which its result paints in another color.
    @recolor {5, 0, 5, 1, "a"}

    for method <- [:wheel, :cursor],
        {timing_name, timing} <- [
          {"before the result arrives", :before_the_result},
          {"in the result's frame", :in_the_results_frame}
        ] do
      test "#{method} scroll #{timing_name}: other rows keep their identity, and scrolling back paints fresh" do
        method = unquote(method)
        state = scroll_state()
        fgs = letter_fgs(state)
        {delta, revision} = scroll_edit(state, @recolor)
        {_edit_frame, state} = state |> follow_edit(delta, revision) |> present()

        # The edit repainted line 5 from its old records; only its result paints it as an "a" line.
        [{5, row}] =
          held(state) |> held_lines(state.frontend.mode) |> Enum.filter(&(elem(&1, 0) == 5))

        assert row.text == "a00005"
        refute painted_with?(row, Map.fetch!(fgs, 0))

        {before, model, state} =
          case unquote(timing) do
            :before_the_result ->
              {scrolled, state} = state |> scroll_to(method, 200) |> present()
              assert scrolled.row_delta.splices == []
              assert_shows(state, 200)
              before = held(state)
              {model, state} = state |> parse_scroll_text() |> present()
              {before, model, state}

            :in_the_results_frame ->
              before = held(state)
              {model, state} = state |> scroll_to(method, 200) |> parse_scroll_text() |> present()
              {before, model, state}
          end

        # The result changed line 5 alone: one row is sent, and every other row is the one the frontend held.
        assert_shows(state, 200)
        assert splice_ranges(model) == [{5, 1, 1}]
        after_result = held(state)

        assert identity(List.delete_at(after_result.rows, 5)) ==
                 identity(List.delete_at(before.rows, 5))

        assert_own_colors(state)

        {back, state} = state |> scroll_to(method, 0) |> present()
        assert back.row_delta.splices == []
        assert_shows(state, 0)
        assert_own_colors(state)
        assert_no_blank_rows(state)
        assert_no_stale_rows(state)
      end
    end

    # A new line at line 5's start moves every later line down; deleting line 5 moves them up.
    @moving_edits [
      {"a new line", {5, 0, 5, 0, "\n"}},
      {"a deleted line", {5, 0, 6, 0, ""}}
    ]

    for method <- [:wheel, :cursor], {edit_name, edit} <- @moving_edits do
      test "#{method} scroll around #{edit_name} before its buffer change: rows paint their own lines' colors" do
        method = unquote(method)
        state = scroll_state()
        {delta, revision} = scroll_edit(state, unquote(Macro.escape(edit)))

        # Drawn before the buffer change reaches the highlight: the frame paints from the records the edit moved.
        {_unsynced, state} = state |> scroll_to(method, 100) |> present()
        assert_shows(state, 100)
        assert_own_colors(state)
        assert_no_blank_rows(state)

        # Drawn after the buffer change, before the result.
        state = follow_edit(state, delta, revision)
        {_followed, state} = state |> scroll_to(method, 200) |> present()
        assert_shows(state, 200)
        assert_own_colors(state)
        assert_no_blank_rows(state)

        # The edit moved records but changed no line's colors, so its result sends no row.
        {result, state} = state |> parse_scroll_text() |> present()
        assert splice_ranges(result) == []

        {_back, state} = state |> scroll_to(method, 0) |> present()
        assert_shows(state, 0)
        assert_own_colors(state)
        assert_no_blank_rows(state)
        assert_no_stale_rows(state)
      end
    end

    test "a string opened at line 5 restyles the lines below it, sending those rows alone while the view scrolls" do
      state = scroll_state()
      string_fg = Map.fetch!(letter_fgs(state), 1)
      {delta, revision} = scroll_edit(state, {5, 0, 5, 1, "\""})
      {_edit_frame, state} = state |> follow_edit(delta, revision) |> present()
      {_scrolled, state} = state |> scroll_to(:wheel, 200) |> present()
      before = held(state)

      # The result paints lines 5 to 60 as one string, and every other line as before.
      text = BufferProcess.content(state.editor.workspace.buffers.active)

      spans =
        text
        |> scroll_spans()
        |> Enum.reject(
          &(&1.start_byte >= 5 * @scroll_line_bytes and &1.start_byte < 61 * @scroll_line_bytes)
        )
        |> Kernel.++([HighlightSpan.new(5 * @scroll_line_bytes, 60 * @scroll_line_bytes + 6, 1)])
        |> Enum.sort_by(& &1.start_byte)

      # The result and a scroll into the restyled region land before one frame.
      {model, state} = state |> deliver_parse(spans) |> scroll_to(:wheel, 30) |> present()
      assert_shows(state, 30)
      fresh = oracle(state)

      changed =
        for {{held_row, fresh_row}, rank} <- Enum.with_index(Enum.zip(before.rows, fresh.rows)),
            stale_key(held_row, state.frontend.mode) != stale_key(fresh_row, state.frontend.mode),
            do: rank

      # Every line of 5 to 60 that was not already a string line changed, and no other.
      assert changed == Enum.reject(5..60, &(rem(&1, 3) == 1))

      sent =
        Enum.flat_map(model.row_delta.splices, fn splice ->
          Enum.to_list(splice.start_index..(splice.start_index + splice.delete_count - 1)//1)
        end)

      assert sent == changed
      assert rows_sent(model) == Enum.count(changed)

      kept = fn rows -> rows |> Enum.with_index() |> Enum.reject(&(elem(&1, 1) in changed)) end

      assert identity(Enum.map(kept.(held(state).rows), &elem(&1, 0))) ==
               identity(Enum.map(kept.(before.rows), &elem(&1, 0)))

      # The rows that came into view are the restyled ones.
      assert Enum.all?(visible_rows(state), fn {_line, row} -> painted_with?(row, string_fg) end)
      assert_no_stale_rows(state)

      {back, state} = state |> scroll_to(:wheel, 0) |> present()
      assert back.row_delta.splices == []
      assert_no_blank_rows(state)
      assert_no_stale_rows(state)
    end

    test "three lines inserted above a far viewport keep its rows' identity, and scrolling up paints as fresh" do
      state = scroll_state()
      {_scrolled, state} = state |> scroll_to(:wheel, 200) |> present()
      assert_shows(state, 200)
      before = held(state)

      # The edit stands for one made elsewhere, which leaves this pane's cursor where the wheel left it.
      # A typed edit moves the cursor to the edit, and the view follows the cursor there instead.
      buffer = state.editor.workspace.buffers.active
      cursor = BufferProcess.cursor(buffer)
      {delta, revision} = scroll_edit(state, {5, 0, 5, 0, "x\ny\nz\n"})
      assert :ok = BufferProcess.move_to(buffer, cursor)
      {edit_frame, state} = state |> follow_edit(delta, revision) |> present()

      # The edit replaces line 5's row with four rows.
      # Every later row is the row the frontend held, three ranks on.
      assert splice_ranges(edit_frame) == [{5, 1, 4}]
      held_rows = held(state).rows
      assert identity(Enum.drop(held_rows, 8)) == identity(Enum.drop(before.rows, 5))

      # The rows on screen moved by position: each is a row the frontend held before the edit, none sent again.
      # Which text the anchor shows after lines are inserted above it is the anchor's policy, not this row's.
      shown = Enum.map(visible_rows(state), &elem(&1, 1))
      held_before = MapSet.new(identity(before.rows))
      assert Enum.all?(identity(shown), &MapSet.member?(held_before, &1))
      assert_no_blank_rows(state)

      # The result for the new text changes no line's colors, so it sends no row and the view keeps its rows.
      {result, state} = state |> parse_scroll_text() |> present()
      assert splice_ranges(result) == []
      assert identity(Enum.map(visible_rows(state), &elem(&1, 1))) == identity(shown)

      {_back, state} = state |> scroll_to(:wheel, 0) |> present()
      assert_shows(state, 0)
      assert_own_colors(state)
      assert_no_blank_rows(state)
      assert_no_stale_rows(state)
    end

    @windowed_scroll_windows [
      {"a buffer too large for residence", [lines: 65_537]},
      {"a folded wrapped window", [wrap: true, fold: {8, 10}]}
    ]

    for {window_name, opts} <- @windowed_scroll_windows do
      test "#{window_name}: a result for a region off screen paints it as a fresh frame when it scrolls in" do
        state = scroll_state(unquote(opts))
        assert state.frontend.mode == :windowed
        {delta, revision} = scroll_edit(state, @recolor)
        {_edit_frame, state} = state |> follow_edit(delta, revision) |> present()
        {_scrolled, state} = state |> scroll_to(:wheel, 200) |> present()
        assert_shows(state, 200)
        {_result, state} = state |> parse_scroll_text() |> present()
        assert_no_stale_rows(state)

        {back, state} = state |> scroll_to(:wheel, 0) |> present()
        assert back.row_store_mode == :windowed
        assert_shows(state, 0)
        assert_own_colors(state)
        assert_no_blank_rows(state)
        assert_no_stale_rows(state)
      end

      test "#{window_name}: scrolls around a new line before its buffer change paint each line's own colors" do
        state = scroll_state(unquote(opts))
        assert state.frontend.mode == :windowed
        {delta, revision} = scroll_edit(state, {5, 0, 5, 0, "\n"})
        {_unsynced, state} = state |> scroll_to(:wheel, 100) |> present()
        assert_shows(state, 100)
        assert_own_colors(state)
        assert_no_blank_rows(state)

        state = follow_edit(state, delta, revision)
        {_followed, state} = state |> scroll_to(:wheel, 200) |> present()
        assert_own_colors(state)
        assert_no_blank_rows(state)

        {_result, state} = state |> parse_scroll_text() |> present()
        {_back, state} = state |> scroll_to(:wheel, 0) |> present()
        assert_shows(state, 0)
        assert_own_colors(state)
        assert_no_blank_rows(state)
        assert_no_stale_rows(state)
      end
    end

    test "a token answer that arrives while the view is far away repaints its rows alone, and they scroll in fresh" do
      state = semantic_state() |> attach_frontend()
      {_scrolled, state} = state |> scroll_to(:wheel, 200) |> present()
      assert_shows(state, 200)
      before = held(state)

      # Line 5's token moves and becomes a function, and line 20 gains one; lines 10, 100 and 150 keep theirs.
      state = deliver_tokens(state, [{5, 4, 1}, {10, 2, 1}, {20, 0, 0}, {100, 4, 0}, {150, 0, 1}])
      {model, state} = present(state)
      assert splice_ranges(model) == [{5, 1, 1}, {20, 1, 1}]
      assert_shows(state, 200)
      unchanged = fn rows -> rows |> List.delete_at(20) |> List.delete_at(5) |> identity() end
      assert unchanged.(held(state).rows) == unchanged.(before.rows)

      {back, state} = state |> scroll_to(:wheel, 0) |> present()
      assert back.row_delta.splices == []
      assert_shows(state, 0)

      # Line 5's token moved from columns 0 to 4 to columns 4 to 8; the row shows its styled range there.
      styled = fn row ->
        for %{fg: fg} = span <- row.spans, fg != 0, do: {span.start_col, span.end_col}
      end

      assert styled.(Enum.at(before.rows, 5)) == [{0, 4}]
      assert styled.(Enum.at(held(state).rows, 5)) == [{4, 8}]

      # The token is painted in the color the theme resolves for its capture name.
      function_fg =
        Highlight.from_theme(state.editor.appearance.theme).face_registry
        |> FaceRegistry.style_for("@lsp.type.function")
        |> Map.fetch!(:fg)

      row = Enum.at(held(state).rows, 5)
      assert Enum.any?(row.spans, &match?(%{start_col: 4, end_col: 8, fg: ^function_fg}, &1))

      assert_no_blank_rows(state)
      assert_no_stale_rows(state)
    end
  end

  describe "new highlight spans on a wrapped resident buffer (#4473)" do
    # 140 bytes wrap onto three rows at the fixture's content width, with room for ten typed bytes before a line
    # gains a row. Word breaks are off, so every line of the same length wraps onto the same rows.
    @wrapped String.duplicate("w", 140)
    @wrapped_bytes byte_size(@wrapped) + 1

    defp wrapped_span(line, first, last, capture),
      do:
        HighlightSpan.new(
          line * @wrapped_bytes + first,
          line * @wrapped_bytes + last,
          capture
        )

    # A warm 300-line wrapped resident buffer that already shows spans on lines 10 and 40, and the number of rows
    # each of its lines wraps onto.
    defp wrapped_highlighted_state(lines \\ List.duplicate(@wrapped, 300), spans \\ nil) do
      editor = gui_state(content: Enum.join(lines, "\n"), rows: 12, cols: 60, filetype: :text)
      buffer = editor.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      {_model, state} = build_frame(editor)
      spans = spans || [wrapped_span(10, 0, 8, 0), wrapped_span(40, 0, 8, 0)]
      state = state |> install_spans(1, spans) |> warm()
      {model, state} = build_frame(state)
      assert {:resident, row_count} = model.row_store_mode
      rows_per_line = div(row_count, 300)
      assert rows_per_line >= 2 and row_count == rows_per_line * 300
      {state, rows_per_line}
    end

    defp wrapped_store(state) do
      window = Map.fetch!(state.renderer.resident_windows, state.editor.workspace.windows.active)
      window.render_cache.resident_build.store
    end

    defp splice_shape(splice),
      do: {splice.start_index, splice.delete_count, length(splice.insert_rows)}

    defp row_identity(rows), do: Enum.map(rows, &{&1.row_id, &1.text, &1.spans})

    test "only the rows of lines whose highlights changed are sent, in place, and nothing hydrates" do
      {state, k} = wrapped_highlighted_state()
      base_rows = fresh_resident_frame(state.editor).rows

      # Line 10 keeps its span, line 40 loses it, and line 200 gains one.
      state = install_spans(state, 2, [wrapped_span(10, 0, 8, 0), wrapped_span(200, 9, 13, 1)])
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0

      assert Enum.map(model.row_delta.splices, &splice_shape/1) == [
               {40 * k, k, k},
               {200 * k, k, k}
             ]

      assert {model.row_delta.base_row_count, model.row_delta.result_row_count} ==
               {300 * k, 300 * k}

      # In place: each replaced row keeps its identity and takes its new spans.
      for splice <- model.row_delta.splices do
        replaced = Enum.slice(base_rows, splice.start_index, splice.delete_count)
        assert Enum.map(splice.insert_rows, & &1.row_id) == Enum.map(replaced, & &1.row_id)
        refute Enum.map(splice.insert_rows, & &1.spans) == Enum.map(replaced, & &1.spans)
      end

      fresh = fresh_resident_frame(state.editor)
      assert model.content_digest == fresh.content_digest
      assert row_identity(apply_row_update(base_rows, model)) == row_identity(fresh.rows)
    end

    test "the same spans arriving again send no rows" do
      {state, _k} = wrapped_highlighted_state()
      state = install_spans(state, 2, [wrapped_span(10, 0, 8, 0), wrapped_span(40, 0, 8, 0)])
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0
      assert model.row_delta.splices == []
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "lines that gain and lose a wrap row are replaced by their new rows, and later rows keep their identity" do
      {state, k} = wrapped_highlighted_state()
      buffer = state.editor.workspace.buffers.active
      base_rows = fresh_resident_frame(state.editor).rows
      base_store = wrapped_store(state)

      # Line 5 grows by 60 bytes and line 7 shrinks by 60, so the bytes after line 7 do not move. The new spans move
      # line 40's capture and leave line 10's alone.
      state = type_at(state, 5, 5 * @wrapped_bytes, String.duplicate("g", 60))
      BufferProcess.delete_range(buffer, {7, 0}, {7, 59})

      deleted =
        EditDelta.deletion(7 * @wrapped_bytes + 60, 7 * @wrapped_bytes + 120, {7, 0}, {7, 60})

      state = follow_edit(state, deleted)
      assert [200, _, 80] = buffer |> BufferProcess.lines(5, 3) |> Enum.map(&byte_size/1)
      state = install_spans(state, 2, [wrapped_span(10, 0, 8, 0), wrapped_span(40, 4, 12, 0)])
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0

      assert [
               {start_5, ^k, grown},
               {start_7, ^k, shrunk},
               {start_40, ^k, ^k}
             ] = Enum.map(model.row_delta.splices, &splice_shape/1)

      assert {start_5, start_7, start_40} == {5 * k, 7 * k, 40 * k}
      assert grown > k and shrunk < k
      assert model.row_delta.result_row_count == 300 * k + grown + shrunk - 2 * k

      # Every row after the changed lines is the stored entry it was, at its shifted rank.
      shift = grown + shrunk - 2 * k
      store = wrapped_store(state)

      for rank <- [8 * k, 40 * k - 1, 40 * k + k, 300 * k - 1] do
        assert ResidentStore.entry_at(base_store, rank) ==
                 ResidentStore.entry_at(store, rank + shift)
      end

      fresh = fresh_resident_frame(state.editor)
      assert model.content_digest == fresh.content_digest
      assert row_identity(apply_row_update(base_rows, model)) == row_identity(fresh.rows)
    end

    test "an edit and its new spans in one frame share one row delta" do
      {state, k} = wrapped_highlighted_state()
      state = type_at(state, 5, 5 * @wrapped_bytes, "x")

      # The edit moved every later byte by one; the new spans are in the new text's offsets.
      state =
        install_spans(state, 2, [
          wrapped_span(10, 1, 9, 0),
          wrapped_span(200, 10, 14, 1)
        ])

      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0

      assert Enum.map(model.row_delta.splices, &splice_shape/1) ==
               [{5 * k, k, k}, {40 * k, k, k}, {200 * k, k, k}]

      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "ten typed characters, each followed by its parse result, never hydrate" do
      {state, k} = wrapped_highlighted_state()
      buffer = state.editor.workspace.buffers.active

      {{model, state}, hydrations} =
        count_hydrations(fn ->
          1..10
          |> Enum.reduce(state, &type_and_parse_wrapped(&1, &2, buffer, k))
          |> build_frame()
        end)

      assert hydrations == 0
      assert model.row_delta.splices == []
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "a TODO marker outside the new comment spans loses its face" do
      todo = "# TODO " <> String.duplicate("m", byte_size(@wrapped) - 7)
      lines = List.replace_at(List.duplicate(@wrapped, 300), 3, todo)

      # With no spans every marker is in scope. Once spans exist, a marker is painted only inside a comment.
      {state, k} = wrapped_highlighted_state(lines, [])
      state = install_spans(state, 2, [wrapped_span(200, 0, 8, 1)])
      {{model, state}, hydrations} = count_hydrations(fn -> build_frame(state) end)

      assert hydrations == 0
      assert Enum.map(model.row_delta.splices, & &1.start_index) == [3 * k, 200 * k]
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "a new wrap width hydrates, even when new spans arrive in the same frame" do
      {state, k} = wrapped_highlighted_state()
      state = install_spans(state, 2, [wrapped_span(200, 0, 8, 1)])
      editor = EditorState.resize_frontend(state.editor, MingaEditor.Viewport.new(12, 90))

      # Residence may be re-measured after a resize, so the frames that follow it are counted too.
      {{model, state}, hydrations} =
        count_hydrations(fn ->
          {_model, state} = build_frame(%{state | editor: editor})
          build_frame(state)
        end)

      assert hydrations >= 1
      assert {:resident, row_count} = model.row_store_mode
      assert row_count < 300 * k
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "turning wrapping off hydrates, even when new spans arrive in the same frame" do
      {state, _k} = wrapped_highlighted_state()

      assert {:ok, false} =
               BufferProcess.set_option(state.editor.workspace.buffers.active, :wrap, false)

      state = install_spans(state, 2, [wrapped_span(200, 0, 8, 1)])

      {{model, state}, hydrations} =
        count_hydrations(fn ->
          {_model, state} = build_frame(state)
          build_frame(state)
        end)

      assert hydrations >= 1
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end
  end

  # One keystroke on line 5 of a wrapped buffer, then its parse result delivered through the highlight handler.
  defp type_and_parse_wrapped(typed, state, buffer, k) do
    BufferProcess.move_to(buffer, {5, 0})
    BufferProcess.insert_text(buffer, "x")
    {_model, state} = build_frame(state)
    state = follow_edit(state, EditDelta.insertion(5 * @wrapped_bytes, {5, 0}, "x", {5, 1}))

    # `typed` bytes now precede these lines. The capture also moves along its line each time, so every result
    # paints both lines differently from the one before.
    first = typed + rem(typed, 3) + 1

    spans = [
      HighlightSpan.new(10 * @wrapped_bytes + first, 10 * @wrapped_bytes + first + 6, 0),
      HighlightSpan.new(40 * @wrapped_bytes + first, 40 * @wrapped_bytes + first + 6, 0)
    ]

    {model, state} = state |> deliver_parse(spans) |> build_frame()

    # The spans were installed and painted: the rows of both highlighted lines are replaced in place.
    assert Enum.map(model.row_delta.splices, &{&1.start_index, &1.delete_count}) ==
             [{10 * k, k}, {40 * k, k}]

    state
  end

  describe "content replacement (#4433)" do
    test "a replacement that changes one line and adds another updates the store with row deltas, as a formatter's save does" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      base_rows = fresh_resident_frame(state.editor).rows
      {_before, state} = build_frame(state)

      formatted =
        buffer
        |> BufferProcess.content()
        |> String.split("\n")
        |> List.update_at(40, &(&1 <> "  # tidied"))
        |> List.insert_at(250, "added by the formatter")
        |> Enum.join("\n")

      test_pid = self()
      handler = {__MODULE__, :replace_hydration, make_ref()}

      :telemetry.attach(
        handler,
        [:minga, :render, :full_hydration],
        fn _event, _measurements, metadata, _config ->
          # Telemetry runs in the process that emits it; other tests hydrate concurrently.
          if self() == test_pid, do: send(test_pid, {:hydrated, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert :ok = BufferProcess.replace_content(buffer, formatted)
      {model, state} = build_frame(state)

      assert [%{start_index: 40}, %{start_index: 250}] =
               model.row_delta.splices

      rows = apply_row_update(base_rows, model)

      # Checked before the fresh build below, which hydrates in this process by design.
      refute_received {:hydrated, _metadata}

      assert Enum.map(rows, &{&1.text, &1.spans}) ==
               Enum.map(fresh_resident_frame(state.editor).rows, &{&1.text, &1.spans})
    end
  end

  describe "AC 3: row insertion and deletion" do
    test "inserting a line off-screen grows the resident set and moves the digest without dropping or duplicating a row" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active

      {before_model, state} = build_frame(state)

      # Insert a whole new line off-screen (row count changes → full rebuild path).
      BufferProcess.move_to(buffer, {250, 0})
      BufferProcess.insert_text(buffer, "new line\n")

      {after_model, _state} = build_frame(state)

      assert after_model.content_digest != before_model.content_digest
      assert after_model.row_delta.base_row_count == 300
      assert after_model.row_delta.result_row_count == 301

      assert [%{start_index: 250, delete_count: 1, insert_rows: rows}] =
               after_model.row_delta.splices

      assert [_, _] = rows
      assert Enum.uniq_by(rows, & &1.row_id) == rows
    end

    test "deleting a line off-screen shrinks the resident set and keeps the digest faithful" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active

      {before_model, state} = build_frame(state)

      # Remove a whole off-screen line (row count changes → full rebuild path).
      BufferProcess.delete_lines(buffer, 250, 250)

      {after_model, _state} = build_frame(state)

      assert after_model.content_digest != before_model.content_digest
      assert after_model.row_delta.base_row_count == 300
      assert after_model.row_delta.result_row_count == 299

      assert [%{start_index: 250, delete_count: 2, insert_rows: [_]}] =
               after_model.row_delta.splices
    end
  end

  describe "appended command output (#4062)" do
    test "a chunk splices the line it continues and the lines it adds, and keeps every other row" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      {before_model, state} = build_frame(state)

      :ok = BufferProcess.append(buffer, " and more\nfirst new line\nsecond new")

      {model, state} = build_frame(state)

      assert model.content_digest != before_model.content_digest
      assert model.row_delta.base_row_count == 300
      assert model.row_delta.result_row_count == 302

      assert [%{start_index: 299, delete_count: 1, insert_rows: [continued, first, second]}] =
               model.row_delta.splices

      assert continued.text == "line 300: content here for testing and more"
      assert {first.text, second.text} == {"first new line", "second new"}

      # The chunk ended inside a line: the next chunk completes that row and adds one, in one splice.
      :ok = BufferProcess.append(buffer, " line\nthird")
      {model, _state} = build_frame(state)

      assert [%{start_index: 301, delete_count: 1, insert_rows: [completed, third]}] =
               model.row_delta.splices

      assert {completed.text, third.text} == {"second new line", "third"}
      assert completed.row_id == second.row_id
      assert model.row_delta.result_row_count == 303
    end

    test "chunks that arrive between two frames are one splice" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      {_model, state} = build_frame(state)

      for chunk <- ["\none", " two\nthr", "ee\n"], do: :ok = BufferProcess.append(buffer, chunk)

      {model, _state} = build_frame(state)

      assert [%{start_index: 299, delete_count: 1, insert_rows: rows}] = model.row_delta.splices

      assert Enum.map(rows, & &1.text) ==
               ["line 300: content here for testing", "one two", "three", ""]

      assert model.row_delta.result_row_count == 303
    end

    test "more chunks between two frames than the change log keeps replace the rows once, then splice again" do
      state = warm(resident_state(300))
      buffer = state.editor.workspace.buffers.active
      {_model, state} = build_frame(state)

      for i <- 1..1_001, do: :ok = BufferProcess.append(buffer, "\nburst #{i}")
      {replaced, state} = build_frame(state)

      assert replaced.row_delta == nil
      assert Enum.count(replaced.rows) == 1_301

      :ok = BufferProcess.append(buffer, "\nafter the burst")
      {model, _state} = build_frame(state)

      assert [%{start_index: 1_300, delete_count: 1, insert_rows: [_last, added]}] =
               model.row_delta.splices

      assert added.text == "after the burst"
    end

    test "a log too long to be resident draws only the row a chunk changed" do
      editor = gui_state(content: long_content(66_000), rows: 12, cols: 60, filetype: :text)
      buffer = editor.workspace.buffers.active
      BufferProcess.set_option(buffer, :wrap, false)
      :ok = BufferProcess.append(buffer, "\n")
      state = warm(editor)
      {before_model, state} = build_frame(state)
      assert before_model.row_store_mode == :windowed
      assert state.output.caches.frame_rows_rasterized == 0

      :ok = BufferProcess.append(buffer, "one more line\n")
      {model, state} = build_frame(state)

      assert model.row_store_mode == :windowed
      assert Enum.any?(model.rows, &(&1.text == "one more line"))
      assert state.output.caches.frame_rows_rasterized == 1
    end
  end

  describe "AC 1/5: edit-frame build cost is flat across resident sizes" do
    @describetag :perf
    # Operation-count assertion (not wall-clock, per the test strategy): a single
    # off-screen in-place edit rasterizes exactly one row no matter how many rows
    # are resident, so edit-frame build stays O(changed) rather than O(document).
    @tag :perf
    test "RenderIntent and RenderReceipt sizes do not scale with resident content" do
      {small_request, small_receipt} = boundary_sizes(5_000)
      {large_request, large_receipt} = boundary_sizes(65_536)

      assert abs(large_request - small_request) <= 64
      assert abs(large_receipt - small_receipt) <= 64
      assert large_request <= 256 * 1024
      assert large_receipt <= 256 * 1024
    end

    for line_count <- [500, 5_000, 65_536] do
      test "a single-line edit rasterizes exactly one row at #{line_count} resident lines" do
        line_count = unquote(line_count)
        state = warm(resident_state(line_count))
        buffer = state.editor.workspace.buffers.active
        handler_id = {__MODULE__, line_count, make_ref()}
        owner = self()

        events = [
          [:minga, :render, :line_fetch],
          [:minga, :render, :buffer_deltas],
          [:minga, :render, :full_hydration],
          [:minga, :render, :decorations]
        ]

        :ok =
          :telemetry.attach_many(
            handler_id,
            events,
            fn event, measurements, metadata, _config ->
              if self() == owner do
                send(owner, {:render_measurement, event, measurements, metadata})
              end
            end,
            nil
          )

        on_exit(fn -> :telemetry.detach(handler_id) end)

        Task.async(fn ->
          Minga.Telemetry.execute(
            [:minga, :render, :buffer_deltas],
            %{deltas_consumed: 1, changelog_consumes: 1},
            %{buffer: buffer, version: 0, reset_required?: false}
          )
        end)
        |> Task.await()

        refute_received {:render_measurement, [:minga, :render, :buffer_deltas], _, _}

        edit_line = if line_count == 65_536, do: 32_768, else: div(line_count, 2)
        BufferProcess.move_to(buffer, {edit_line, 0})
        BufferProcess.insert_text(buffer, "Z")
        intent = Intent.from_editor_state(state.editor, 1)

        {model, state} = build_frame(state)

        measurements = drain_render_measurements([])
        fetched = sum_measurement(measurements, [:minga, :render, :line_fetch], :lines_fetched)

        consumes =
          sum_measurement(measurements, [:minga, :render, :buffer_deltas], :changelog_consumes)

        resets = sum_measurement(measurements, [:minga, :render, :full_hydration], :count)

        decorations =
          sum_measurement(measurements, [:minga, :render, :decorations], :decorations_visited)

        assert fetched == 1
        assert consumes == 1
        assert resets == 0
        assert is_integer(decorations)

        assert Enum.any?(measurements, fn {event, _measurements, metadata} ->
                 event == [:minga, :render, :line_fetch] and metadata.full_residence? == true
               end)

        assert model.row_delta.base_row_count == line_count
        assert model.row_delta.result_row_count == line_count
        assert Enum.count_until(model.rows, 2) <= 1
        rows_composed = model.row_delta.splices |> Enum.map(&length(&1.insert_rows)) |> Enum.sum()
        assert rows_composed == 1

        receipt =
          MingaEditor.Renderer.RenderReceipt.from_output(
            state.output,
            1,
            System.monotonic_time(),
            intent.revision
          )

        request_bytes = :erlang.external_size(Submission.full(intent))
        receipt_bytes = :erlang.external_size(receipt)

        measurement = %{
          full_resets: resets,
          changelog_consumes: consumes,
          lines_fetched: fetched,
          rows_composed: rows_composed,
          swift_chunks_touched: 0,
          editor_rows_visited: 0,
          visible_rows: 0,
          overscan_rows: 0,
          decorations_visited: decorations,
          request_bytes: request_bytes,
          receipt_bytes: receipt_bytes
        }

        assert ProductionGate.beam_failures(measurement) == []
        assert ProductionGate.boundary_failures(measurement) == []
        assert request_bytes < 100_000
        assert receipt_bytes < 10_000
      end
    end
  end

  defp boundary_sizes(line_count) do
    state = warm(resident_state(line_count))
    buffer = state.editor.workspace.buffers.active
    BufferProcess.move_to(buffer, {div(line_count, 2), 0})
    BufferProcess.insert_text(buffer, "Z")
    intent = Intent.from_editor_state(state.editor, 1)
    {_model, state} = build_frame(state)

    receipt =
      MingaEditor.Renderer.RenderReceipt.from_output(
        state.output,
        1,
        System.monotonic_time(),
        intent.revision
      )

    {:erlang.external_size(Submission.full(intent)), :erlang.external_size(receipt)}
  end

  defp drain_render_measurements(acc) do
    receive do
      {:render_measurement, event, measurements, metadata} ->
        drain_render_measurements([{event, measurements, metadata} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp sum_measurement(measurements, event, key) do
    Enum.reduce(measurements, 0, fn
      {^event, values, _metadata}, total -> total + Map.get(values, key, 0)
      _, total -> total
    end)
  end

  describe "semantic tokens on a pane with virtual lines and a decoration fold (#4388, #4475)" do
    # The semantic fixture with a lens above line 0 and line 100, a row below line 150, and lines 21 to 30 folded.
    # So store indices and line numbers differ: line 100 is row 102. The folded lines keep their rows.
    defp decorated_semantic_state do
      semantic_state()
      |> decorate([
        {:above, 0, "lens zero"},
        {:above, 100, "lens hundred"},
        {:below, 150, "under"},
        {:fold, 20, 30}
      ])
      |> warm()
    end

    defp shown_with_spans(rows),
      do: Enum.map(rows, &{&1.row_type, &1.text, &1.spans, Row.source_lines(&1)})

    defp resident_rows_of(state),
      do: for(%VisualRow{row: row} <- ResidentStore.payloads(wrapped_store(state)), do: row)

    test "a token change repaints the row of each line it changes, a line a fold hides included" do
      state = decorated_semantic_state()

      # Line 100 loses its token, line 200 gains one, and line 25, inside the fold, gains one.
      state = deliver_tokens(state, [{5, 0, 0}, {10, 2, 1}, {25, 0, 1}, {150, 0, 1}, {200, 4, 0}])
      {{model, state}, candidates, hydrations} = count_candidates(fn -> build_frame(state) end)

      assert hydrations == 0
      assert candidates == [3]

      # Line 25's row (hidden), line 100's row after its lens, and line 200's row after three virtual rows.
      assert Enum.map(model.row_delta.splices, &splice_shape/1) == [
               {26, 1, 1},
               {102, 1, 1},
               {203, 1, 1}
             ]

      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "a token change, a lens change and a fold opening in one frame draw as a fresh frame does" do
      state = decorated_semantic_state()

      state =
        state
        |> clear_group(:lens)
        |> clear_group(:folds)
        |> decorate([
          {:above, 0, "lens zero changed"},
          {:above, 101, "lens moved"},
          {:below, 150, "under"}
        ])
        |> deliver_tokens([{5, 0, 0}, {22, 0, 1}, {100, 4, 0}, {150, 0, 1}])

      {{model, state}, _candidates, hydrations} = count_candidates(fn -> build_frame(state) end)

      assert hydrations == 0
      assert model.content_digest == fresh_resident_frame(state.editor).content_digest
    end

    test "an edit above the lenses and the token answer for the new text draw as a fresh frame does" do
      state = decorated_semantic_state()
      buffer = state.editor.workspace.buffers.active

      BufferProcess.move_to(buffer, {5, 0})
      :ok = BufferProcess.insert_text(buffer, "\n")
      {{_edit_frame, state}, _candidates, 0} = count_candidates(fn -> build_frame(state) end)

      state = follow_edit(state, EditDelta.insertion(5 * @line_bytes, {5, 0}, "\n", {6, 0}))
      {{_model, state}, _candidates, 0} = count_candidates(fn -> build_frame(state) end)

      # The answer moves every token down a line and adds one on line 0, whose row sits under a lens.
      state = deliver_tokens(state, [{0, 0, 1}, {6, 0, 0}, {11, 2, 1}, {101, 4, 0}, {151, 0, 1}])
      {{_model, state}, candidates, hydrations} = count_candidates(fn -> build_frame(state) end)

      assert hydrations == 0
      assert candidates == [3]

      # An inserted line has a new identity, so rows are compared by what they show.
      assert shown_with_spans(resident_rows_of(state)) ==
               shown_with_spans(fresh_resident_frame(state.editor).rows)
    end
  end
end
