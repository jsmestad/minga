defmodule MingaEditor.RenderModel.Window.BuilderTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Session.State, as: SessionState
  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.Decorations
  alias Minga.Core.Unicode
  alias Minga.Core.Face
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Editing.Search.Match
  alias Minga.Language.Highlight.Span, as: HighlightSpan
  alias Minga.LSP.SyncServer
  alias Minga.RenderModel.Window.Gutter.Authorship
  alias MingaEditor.Layout
  alias MingaEditor.RenderModel.Window.Builder
  alias MingaEditor.RenderModel.Window.BuildResult
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.RenderModel.Window.WindowDiagnostics
  alias MingaEditor.RenderPipeline.BufferPrefetch
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Scroll
  alias MingaEditor.Renderer.Context
  alias MingaEditor.Renderer.RenderWindow
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Highlighting
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.Window, as: EditorWindow
  alias MingaEditor.WindowTree
  alias MingaEditor.UI.FontRegistry
  alias MingaEditor.UI.Highlight
  alias Minga.RenderModel.Window
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowSlotAllocator
  alias Minga.RenderModel.Window.ScrollPresentation

  import MingaEditor.RenderPipeline.TestHelpers

  # Runs the Content stage and reshapes each WindowContent carrier into a map
  # exposing the primary window model, any additional models, and the cursor,
  # so these builder tests can assert against the window model directly.
  defp build_content(%EditorState{} = state) do
    state = MingaEditor.WindowFocus.remember_active_cursor(state)
    state = MingaEditor.RenderPipeline.compute_layout(state)
    layout = Layout.get(state)
    {scrolls, input} = run_scroll_stage(state, layout)
    finish_content(input, scrolls)
  end

  defp build_content(%Input{} = input) do
    input = prepare_renderer_windows(input)
    input = MingaEditor.RenderPipeline.compute_layout(input)
    layout = Layout.get(input)
    {scrolls, input} = scroll_input(input, layout)
    finish_content(input, scrolls)
  end

  defp finish_content(input, scrolls) do
    {contents, cursor, input} = Content.build_content(input, scrolls)
    {Enum.map(contents, &to_window_view/1), cursor, input}
  end

  defp scroll_input(input, layout) do
    {prefetched, input} = BufferPrefetch.prefetch_scrolls(input, layout)
    Scroll.scroll_windows(input, layout, prefetched)
  end

  defp prepare_renderer_windows(%Input{} = input) do
    buffer = input.workspace.buffers.active

    if is_pid(buffer) do
      consumed = Buffer.renderer_consume(buffer)

      map =
        Map.new(input.windows.map, fn entry ->
          update_renderer_window(entry, buffer, consumed)
        end)

      windows = %{input.windows | map: map}
      %{input | windows: windows}
    else
      input
    end
  end

  defp update_renderer_window(
         {id, %{content: {:buffer, buffer}} = window},
         buffer,
         consumed
       ) do
    cache = update_renderer_cache(window.render_cache, buffer, consumed)
    {id, %{window | render_cache: cache}}
  end

  defp update_renderer_window(entry, _buffer, _consumed), do: entry

  defp update_renderer_cache(existing, buffer, consumed) do
    cache = renderer_cache(existing)

    case consumed.changes do
      {:ok, deltas} -> WindowCache.apply_edit_deltas(cache, buffer, deltas, consumed.snapshot)
      :reset_required -> WindowCache.mark_identity_reset(cache)
    end
    |> WindowCache.with_fetch_version(consumed.version)
    |> WindowCache.with_review_lease(
      consumed.review_lease,
      consumed.review_damage,
      consumed.changes
    )
  end

  defp renderer_cache(%WindowCache{} = cache), do: cache
  defp renderer_cache(_editor_cache), do: WindowCache.reset()

  defp to_window_view(%MingaEditor.RenderPipeline.WindowContent{models: models, cursor: cursor}) do
    %{
      window_model: List.first(models),
      additional_window_models: Enum.drop(models, 1),
      cursor: cursor
    }
  end

  defp add_conceal(decs, start_pos, end_pos) do
    {_id, decs} = Decorations.add_conceal(decs, start_pos, end_pos, group: :test)
    decs
  end

  # The capsule span of a fold header whose capsule starts at `capsule_start`.
  defp expected_capsule_span(state, capsule_start) do
    colors = MingaEditor.UI.Theme.fold_summary_colors(state.appearance.theme)

    Window.Span.from_face(
      Face.new(fg: colors.capsule_fg, bg: colors.capsule_bg),
      capsule_start,
      capsule_start + 3
    )
  end

  # A decoration fold's spans: its capsule from column 0, then its count of `lines`, which the row needs because it has
  # no other text.
  defp expected_decoration_spans(state, count) do
    colors = MingaEditor.UI.Theme.fold_summary_colors(state.appearance.theme)

    [
      expected_capsule_span(state, 0),
      Window.Span.from_face(Face.new(fg: colors.count_fg), 4, 4 + String.length(count))
    ]
  end

  # A window fold header ends with its capsule when it has no closer.
  defp last_span(%Row{spans: spans}), do: List.last(spans)

  defp has_span?(%Row{spans: spans}, start_col, end_col) do
    Enum.any?(spans, fn span ->
      span.start_col == start_col and span.end_col == end_col and span.fg != 0
    end)
  end

  # Detaches the active window's viewport from the cursor at `top` (as a wheel
  # free-scroll does): sets the scrolled top and marks `scroll_detach_cursor` to
  # the current cursor so the pipeline leaves the viewport where the user put it.
  defp detach_scroll(state, top) do
    win_id = state.workspace.windows.active
    window = Map.fetch!(state.workspace.windows.map, win_id)
    cursor = BufferProcess.cursor(state.workspace.buffers.active)

    window =
      window
      |> EditorWindow.set_viewport(Viewport.put_top(window.viewport, top))
      |> Map.put(:scroll_detach_cursor, cursor)

    windows =
      Windows.set_map(
        state.workspace.windows,
        Map.put(state.workspace.windows.map, win_id, window)
      )

    %{state | workspace: %{state.workspace | windows: windows}}
  end

  defp build_window_model(%EditorState{} = state, ctx_overrides) do
    state = MingaEditor.WindowFocus.remember_active_cursor(state)
    state = MingaEditor.RenderPipeline.compute_layout(state)
    layout = Layout.get(state)
    {scrolls, input} = run_scroll_stage(state, layout)
    finish_window_model(input, scrolls, ctx_overrides)
  end

  defp build_window_model(%Input{} = input, ctx_overrides) do
    input = prepare_renderer_windows(input)
    input = MingaEditor.RenderPipeline.compute_layout(input)
    layout = Layout.get(input)
    {scrolls, input} = scroll_input(input, layout)
    finish_window_model(input, scrolls, ctx_overrides)
  end

  defp finish_window_model(input, scrolls, ctx_overrides) do
    scroll = scrolls |> Map.values() |> hd()

    ctx =
      struct!(
        Context,
        Keyword.merge(
          [
            viewport: scroll.viewport,
            gutter_w: scroll.gutter_w,
            content_w: scroll.content_w,
            wrap_on: scroll.wrap_on,
            line_number_style: scroll.line_number_style,
            width_oracle: scroll.width_oracle
          ],
          ctx_overrides
        )
      )

    {window, _font_registry} = Builder.build(input, scroll, ctx, input.font_registry)
    window
  end

  defp build_window_with_stats(%EditorState{} = state, ctx_overrides, opts) do
    state = MingaEditor.WindowFocus.remember_active_cursor(state)
    state = MingaEditor.RenderPipeline.compute_layout(state)
    layout = Layout.get(state)
    {scrolls, input} = run_scroll_stage(state, layout)
    scroll = scrolls |> Map.values() |> hd()

    ctx =
      struct!(
        Context,
        Keyword.merge(
          [
            viewport: scroll.viewport,
            gutter_w: scroll.gutter_w,
            content_w: scroll.content_w,
            wrap_on: scroll.wrap_on,
            line_number_style: scroll.line_number_style,
            width_oracle: scroll.width_oracle
          ],
          ctx_overrides
        )
      )

    {window, build_result, _font_registry} =
      Builder.build_with_stats(input, scroll, ctx, input.font_registry, opts)

    {window, build_result}
  end

  describe "GUI content stage" do
    test "resident guides use displayed source on warm and partial edit frames" do
      lines =
        Enum.map(0..119, fn n -> String.duplicate("  ", rem(n, 5)) <> "value_#{n} = #{n}" end)

      state = gui_state(rows: 12, content: Enum.join(lines, "\n")) |> detach_scroll(34)
      buffer = state.workspace.buffers.active
      assert {:ok, 2} = BufferProcess.set_option(buffer, :tab_width, 2)
      :ok = BufferProcess.move_to(buffer, {38, 0})
      state = detach_scroll(state, 34)
      {[arming], _, state} = build_content(state)
      assert_guide_source(arming.window_model, buffer)
      {[hydrated], _, state} = build_content(state)
      assert_guide_source(hydrated.window_model, buffer)
      {[warm], _, state} = build_content(state)
      assert_guide_source(warm.window_model, buffer)
      :ok = BufferProcess.insert_text(buffer, "x")
      {[edited], _, state} = build_content(state)
      assert_guide_source(edited.window_model, buffer)
      {[idle], _, state} = build_content(state)
      assert_guide_source(idle.window_model, buffer)
      :ok = BufferProcess.insert_text(buffer, "\n  pasted\n    pasted")
      {[pasted], _, state} = build_content(state)
      assert_guide_source(pasted.window_model, buffer)
      :ok = BufferProcess.undo(buffer)
      {[undone], _, state} = build_content(state)
      assert_guide_source(undone.window_model, buffer)
      :ok = BufferProcess.redo(buffer)
      {[redone], _, _state} = build_content(state)
      assert_guide_source(redone.window_model, buffer)
    end

    @tag :tmp_dir
    test "resident diagnostics retain encoded endpoints on unrelated edit frames", %{
      tmp_dir: tmp_dir
    } do
      for {encoding, start_col, end_col} <- [{:utf8, 8, 11}, {:utf16, 5, 8}, {:utf32, 4, 7}] do
        lines = List.duplicate("  😀évalue", 120)
        state = gui_state(rows: 12, content: Enum.join(lines, "\n"))
        buffer = state.workspace.buffers.active
        path = Path.join(tmp_dir, "#{encoding}.txt")
        :ok = Buffer.save_as(buffer, path)
        assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
        uri = SyncServer.path_to_uri(path)

        Diagnostics.publish(:builder_test, uri, [
          %Diagnostic{
            range: %{start_line: 3, start_col: start_col, end_line: 4, end_col: end_col},
            severity: :warning,
            message: "encoded",
            encoding: encoding
          }
        ])

        on_exit(fn -> Diagnostics.clear(:builder_test, uri) end)
        {[_arming], _, state} = build_content(state)
        {[hydrated], _, state} = build_content(state)
        # Resident windows carry diagnostics only in the resident semantic layer.
        assert {:replace, [%{start_row: 3, start_col: 8, end_row: 4, end_col: 11}]} =
                 hydrated.window_model.resident_semantics.diagnostics

        assert hydrated.window_model.diagnostic_ranges == []
        :ok = BufferProcess.move_to(buffer, {8, 0})
        :ok = BufferProcess.insert_text(buffer, "x")
        {[edited], _, state} = build_content(state)
        assert edited.window_model.resident_semantics.diagnostics == :retain
        {[idle], _, _state} = build_content(state)
        assert retained_diagnostics?(idle.window_model.resident_semantics)
      end
    end

    @tag :tmp_dir
    test "diagnostics leave the gutter's signs and fill the scrollbar overview", %{
      tmp_dir: tmp_dir
    } do
      state = gui_state(rows: 12, content: Enum.map_join(1..120, "\n", &"line #{&1}"))
      buffer = state.workspace.buffers.active
      path = Path.join(tmp_dir, "severity.txt")
      :ok = Buffer.save_as(buffer, path)
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
      uri = SyncServer.path_to_uri(path)
      severities = [:error, :warning, :info, :hint]

      diagnostics =
        for {severity, line} <- Enum.with_index(severities) do
          %Diagnostic{
            range: %{start_line: line, start_col: 0, end_line: line, end_col: 1},
            severity: severity,
            message: "#{severity}\ndetails",
            source: "fixture"
          }
        end

      Diagnostics.publish(:builder_test, uri, diagnostics)
      on_exit(fn -> Diagnostics.clear(:builder_test, uri) end)

      {[_arming], _, state} = build_content(state)
      {[hydrated], _, state} = build_content(state)

      assert %{overrides: []} = hydrated.window_model.gutter.entries

      assert {revision, [{0, :error}, {1, :warning}, {2, :info}, {3, :hint}]} =
               hydrated.window_model.gutter.diagnostic_overview

      assert revision == Diagnostics.revision(uri)

      assert {:replace, underlines} = hydrated.window_model.resident_semantics.diagnostics
      assert Enum.map(underlines, & &1.start_row) == [0, 1, 2, 3]

      assert hydrated.window_model.gutter.cursor_diagnostic == "fixture: error"
      :ok = BufferProcess.move_to(buffer, {1, 0})
      {[moved], _, state} = build_content(state)
      assert moved.window_model.gutter.cursor_diagnostic == "fixture: warning"
      :ok = BufferProcess.move_to(buffer, {4, 0})
      {[clean], _, _state} = build_content(state)
      assert clean.window_model.gutter.cursor_diagnostic == nil
    end

    test "ordinary and virtual rows share one explicit font registry in encounter order" do
      state = gui_state(content: "hello")
      buffer = state.workspace.buffers.active

      BufferProcess.add_virtual_text(buffer, {0, 0},
        segments: [{"above", Face.new(font_family: "Virtual Fallback")}],
        placement: :above,
        priority: 0
      )

      BufferProcess.add_virtual_text(buffer, {0, 1},
        segments: [{"inline", Face.new(font_family: "Inline Fallback")}],
        placement: :inline,
        priority: 0
      )

      {[view], _cursor, input} = build_content(state)
      [virtual_row, ordinary_row] = view.window_model.rows

      assert virtual_row.row_type == :virtual_line
      assert Enum.map(virtual_row.spans, & &1.font_id) == [1]
      assert ordinary_row.row_type == :normal
      assert Enum.map(ordinary_row.spans, & &1.font_id) == [0, 2, 0]

      assert FontRegistry.pending_registrations(input.font_registry) == [
               {1, "Virtual Fallback"},
               {2, "Inline Fallback"}
             ]
    end

    test "builds a canonical window model" do
      state = gui_state(content: "hello\nworld")
      {[wf], _cursor, _state} = build_content(state)

      assert %Window{} = wf.window_model
      assert wf.window_model.content_kind == :buffer
      assert wf.window_model.accessibility_label == "[no file]"
      assert Enum.map(wf.window_model.rows, & &1.text) == ["hello", "world"]
    end

    test "preserves surviving row identities across top insertion and deletion" do
      state = gui_state(content: "duplicate\nduplicate\ntail")
      {[_arming], _cursor, state} = build_content(state)
      {[first], _cursor, state} = build_content(state)

      original =
        Map.new(first.window_model.rows, &{&1.text <> Integer.to_string(&1.buf_line), &1.row_id})

      buffer = state.workspace.buffers.active

      :ok = BufferProcess.insert_text(buffer, "new\n")
      {[inserted], _cursor, state} = build_content(state)
      [new_row | _changed_rows] = inserted.window_model.rows
      assert new_row.text == "new"

      inserted_ids = resident_row_ids(state)

      assert Enum.slice(inserted_ids, 1, 3) == [
               original["duplicate0"],
               original["duplicate1"],
               original["tail2"]
             ]

      :ok = BufferProcess.delete_lines(buffer, 0, 0)
      {[_restored], _cursor, state} = build_content(state)

      assert resident_row_ids(state) == [
               original["duplicate0"],
               original["duplicate1"],
               original["tail2"]
             ]
    end

    test "includes pane geometry and content epoch for GUI windows" do
      state = gui_state(content: "hello\nworld")
      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model

      assert model.geometry.window_id == state.workspace.windows.active
      assert model.geometry.total_rect == {0, 0, 80, 24}
      assert model.geometry.content_rect == {0, 0, 80, 24}
      assert model.geometry.gutter_rect == {0, 0, 6, 24}
      assert model.geometry.text_rect == {0, 6, 74, 24}
      assert model.geometry.viewport.rows == 24
      assert model.geometry.gutter_metrics.line_number_width == 3
      assert model.geometry.gutter_metrics.sign_col_width == 3

      # Number (3 cells), sign (2 cells), then the fold control in the gutter's last cell.
      assert Enum.find(model.geometry.hit_regions, &(&1.kind == :fold_control)).rect ==
               {0, 5, 1, 24}

      assert Enum.map(model.geometry.hit_regions, & &1.kind) == [:text, :gutter, :fold_control]
      assert is_integer(model.content_epoch)
      assert model.full_refresh == true
    end

    test "with line numbers off the fold control is still the gutter's last cell" do
      state = gui_state(content: "hello\nworld")

      assert {:ok, :none} =
               BufferProcess.set_option(state.workspace.buffers.active, :line_numbers, :none)

      {[wf], _cursor, _state} = build_content(state)

      assert wf.window_model.geometry.gutter_rect == {0, 0, 3, 24}

      assert Enum.find(wf.window_model.geometry.hit_regions, &(&1.kind == :fold_control)).rect ==
               {0, 2, 1, 24}
    end

    test "split pane geometry includes divider hit regions" do
      state = gui_state(content: "left\nright")
      buffer = state.workspace.buffers.active
      {:ok, tree} = WindowTree.split(state.workspace.windows.tree, 1, :vertical, 2)
      second = EditorWindow.new(2, buffer, 24, 80)

      windows = %Windows{
        state.workspace.windows
        | tree: tree,
          map: Map.put(state.workspace.windows.map, 2, second),
          next_id: 3
      }

      state = %{state | workspace: %{state.workspace | windows: windows}}

      {[left, right], _cursor, _state} = build_content(state)

      divider_regions =
        [left.window_model, right.window_model]
        |> Enum.flat_map(& &1.geometry.hit_regions)
        |> Enum.filter(&(&1.kind == :divider))

      assert Enum.any?(divider_regions, &(&1.rect == {0, 39, 1, 24}))
    end

    @tag :tmp_dir
    test "split windows share one retained diagnostic view that unchanged frames reuse",
         %{tmp_dir: tmp_dir} do
      state = gui_state(rows: 10, cols: 40, content: long_content(200))
      buffer = state.workspace.buffers.active
      path = Path.join(tmp_dir, "shared.txt")
      :ok = Buffer.save_as(buffer, path)
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      uri = SyncServer.path_to_uri(path)

      visible = %Diagnostic{
        range: %{start_line: 1, start_col: 0, end_line: 1, end_col: 4},
        severity: :warning,
        message: "visible"
      }

      offscreen = %Diagnostic{visible | range: %{visible.range | start_line: 150, end_line: 150}}
      Diagnostics.publish(:builder_test, uri, [visible, offscreen])
      on_exit(fn -> Diagnostics.clear(:builder_test, uri) end)

      {:ok, tree} = WindowTree.split(state.workspace.windows.tree, 1, :vertical, 2)
      second = EditorWindow.new(2, buffer, 10, 40)

      windows = %Windows{
        state.workspace.windows
        | tree: tree,
          map: Map.put(state.workspace.windows.map, 2, second),
          next_id: 3
      }

      state = %{state | workspace: %{state.workspace | windows: windows}}

      {[left, right], _cursor, input} = build_content(state)
      assert %{^path => first_view} = input.caches.diagnostics
      assert map_size(input.caches.diagnostics) == 1
      assert first_view.revision == Diagnostics.revision(uri)

      # Only the visible match is projected, in both splits.
      for view <- [left, right] do
        assert [%{start_col: 0, end_col: 4, severity: :warning}] =
                 view.window_model.diagnostic_ranges
      end

      {[_left, _right], _cursor, input} = build_content(input)
      assert :erts_debug.same(input.caches.diagnostics[path], first_view)

      Diagnostics.publish(:builder_test, uri, [offscreen])
      {[left, _right], _cursor, input} = build_content(input)
      assert input.caches.diagnostics[path].diagnostics == [offscreen]
      assert left.window_model.diagnostic_ranges == []
    end

    test "inactive GUI windows hide their cursor" do
      state = gui_state(content: "left\nright")
      buffer = state.workspace.buffers.active
      {:ok, tree} = WindowTree.split(state.workspace.windows.tree, 1, :vertical, 2)
      second = EditorWindow.new(2, buffer, 24, 80)

      windows = %Windows{
        state.workspace.windows
        | tree: tree,
          map: Map.put(state.workspace.windows.map, 2, second),
          next_id: 3
      }

      state = %{state | workspace: %{state.workspace | windows: windows}}

      {[left, right], _cursor, _state} = build_content(state)

      assert left.window_model.cursor_visible == true
      assert right.window_model.cursor_visible == false
    end

    # VSCode-style wheel free-scroll (#2684) can leave the cursor off-viewport
    # without moving it. When that happens the caret and cursorline must
    # disappear rather than ghost at the edge row; they return on scroll-back.
    # A window whose `scroll_detach_cursor` matches the (unmoved) cursor keeps
    # its scrolled top through the pipeline, reproducing the detached state.
    test "omits the caret and cursorline when the cursor is scrolled above the viewport" do
      content = Enum.map_join(0..49, "\n", &"line #{&1}")
      state = gui_state(rows: 5, cols: 20, content: content)
      :ok = BufferProcess.move_to(state.workspace.buffers.active, {0, 0})

      model = build_window_model(detach_scroll(state, 30), cursorline_bg: 0x223344)

      assert model.cursor_visible == false
      assert model.cursorline == nil
    end

    test "omits the caret and cursorline when the cursor is scrolled below the viewport" do
      content = Enum.map_join(0..49, "\n", &"line #{&1}")
      state = gui_state(rows: 5, cols: 20, content: content)
      # Cursor on the last line; scroll the viewport back to the top so the
      # cursor sits past the bottom bound. Guards the upper bound strictly:
      # a `<` -> `<=` regression in cursor_on_screen? would fail here.
      :ok = BufferProcess.move_to(state.workspace.buffers.active, {49, 0})

      model = build_window_model(detach_scroll(state, 0), cursorline_bg: 0x223344)

      assert model.cursor_visible == false
      assert model.cursorline == nil
    end

    test "bottom bound is strict: last visible row shows the caret, one past hides it" do
      content = Enum.map_join(0..49, "\n", &"line #{&1}")
      # Probe the visible-row boundary instead of hardcoding chrome height:
      # walk the cursor down from the top until visibility flips, then assert
      # the flip is exactly one row wide. A `<` -> `<=` regression in
      # cursor_on_screen? moves the flip and fails the paired assertions.
      state = gui_state(rows: 8, cols: 20, content: content)
      buffer = state.workspace.buffers.active

      visible_at? = fn line ->
        :ok = BufferProcess.move_to(buffer, {line, 0})
        build_window_model(detach_scroll(state, 0), cursorline_bg: 0x223344).cursor_visible
      end

      first_hidden = Enum.find(1..49, fn line -> not visible_at?.(line) end)

      assert is_integer(first_hidden),
             "expected the cursor to leave the viewport within the buffer"

      last_visible = first_hidden - 1
      :ok = BufferProcess.move_to(buffer, {last_visible, 0})
      model = build_window_model(detach_scroll(state, 0), cursorline_bg: 0x223344)
      assert model.cursor_visible == true
      assert %Window.Cursorline{row: ^last_visible} = model.cursorline
    end

    test "restores the caret and cursorline when scrolled back onto the cursor" do
      content = Enum.map_join(0..49, "\n", &"line #{&1}")
      state = gui_state(rows: 5, cols: 20, content: content)
      :ok = BufferProcess.move_to(state.workspace.buffers.active, {0, 0})

      off = build_window_model(detach_scroll(state, 30), cursorline_bg: 0x223344)
      assert off.cursorline == nil

      back = build_window_model(detach_scroll(state, 0), cursorline_bg: 0x223344)
      assert back.cursor_visible == true
      assert %Window.Cursorline{row: 0, bg_rgb: 0x223344} = back.cursorline
    end

    test "wrapped buffer hides cursor when scrolled off-viewport" do
      content = Enum.map_join(0..49, "\n", &"line #{&1} with enough text to wrap")
      state = gui_state(rows: 5, cols: 20, content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      :ok = BufferProcess.move_to(buffer, {0, 0})

      model = build_window_model(detach_scroll(state, 30), cursorline_bg: 0x223344)

      assert model.cursor_visible == false
      assert model.cursorline == nil
    end

    test "wrapped buffer restores cursor when scrolled back into view" do
      content = Enum.map_join(0..49, "\n", &"line #{&1} with enough text to wrap")
      state = gui_state(rows: 5, cols: 20, content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      :ok = BufferProcess.move_to(buffer, {0, 0})

      off = build_window_model(detach_scroll(state, 30), cursorline_bg: 0x223344)
      assert off.cursor_visible == false

      back = build_window_model(detach_scroll(state, 0), cursorline_bg: 0x223344)
      assert back.cursor_visible == true
      assert %Window.Cursorline{bg_rgb: 0x223344} = back.cursorline
    end

    test "folded buffer hides cursor when scrolled off-viewport" do
      content = Enum.map_join(0..49, "\n", &"line #{&1}")
      state = gui_state(rows: 5, cols: 20, content: content)
      buffer = state.workspace.buffers.active
      :ok = BufferProcess.move_to(buffer, {0, 0})

      win_id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, win_id)
      window = EditorWindow.set_extension_fold_ranges(window, [FoldRange.new!(5, 20)], [])
      window = EditorWindow.fold_at(window, 5, [])

      state =
        %{
          state
          | workspace:
              SessionState.set_windows(state.workspace, %{
                state.workspace.windows
                | map: Map.put(state.workspace.windows.map, win_id, window)
              })
        }

      model = build_window_model(detach_scroll(state, 25), cursorline_bg: 0x223344)

      assert model.cursor_visible == false
      assert model.cursorline == nil
    end

    test "folded buffer restores cursor when scrolled back into view" do
      content = Enum.map_join(0..49, "\n", &"line #{&1}")
      state = gui_state(rows: 5, cols: 20, content: content)
      buffer = state.workspace.buffers.active
      :ok = BufferProcess.move_to(buffer, {0, 0})

      win_id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, win_id)
      window = EditorWindow.set_extension_fold_ranges(window, [FoldRange.new!(5, 20)], [])
      window = EditorWindow.fold_at(window, 5, [])

      state =
        %{
          state
          | workspace:
              SessionState.set_windows(state.workspace, %{
                state.workspace.windows
                | map: Map.put(state.workspace.windows.map, win_id, window)
              })
        }

      off = build_window_model(detach_scroll(state, 25), cursorline_bg: 0x223344)
      assert off.cursor_visible == false

      back = build_window_model(detach_scroll(state, 0), cursorline_bg: 0x223344)
      assert back.cursor_visible == true
      assert %Window.Cursorline{row: 0, bg_rgb: 0x223344} = back.cursorline
    end

    test "ordinary buffer edits change row hashes without bumping content epoch or forcing refresh" do
      state = gui_state(content: "hello")
      # First-paint-then-promote (#2679): frame 1 renders windowed (arming), frame 2
      # promotes to residence with a full refresh. Settle both before measuring
      # edit-epoch stability so the edit frame is the only variable.
      {[_wf], _cursor, state} = build_content(state)
      {[wf], _cursor, state} = build_content(state)
      epoch = wf.window_model.content_epoch
      old_hash = hd(wf.window_model.rows).content_hash
      assert wf.window_model.full_refresh == true

      :ok = BufferProcess.insert_text(state.workspace.buffers.active, "!")
      {[wf], _cursor, _state} = build_content(state)

      assert wf.window_model.content_epoch == epoch
      assert wf.window_model.full_refresh == false
      assert hd(wf.window_model.rows).content_hash != old_hash
    end

    test "resize invalidates layout while preserving content epoch and row identity" do
      state = gui_state(content: "hello")
      {[wf], _cursor, state} = build_content(state)
      epoch = wf.window_model.content_epoch
      row_id = hd(wf.window_model.rows).row_id

      resized = %{
        state
        | intent: %{
            state.intent
            | frame: %{state.intent.frame | terminal_viewport: Viewport.new(24, 100)}
          }
      }

      {[wf], _cursor, _state} = build_content(resized)

      assert wf.window_model.content_epoch == epoch
      assert hd(wf.window_model.rows).row_id == row_id
      assert wf.window_model.full_refresh == true
    end

    test "a diagnostic never replaces the Git sign on its line" do
      state = gui_state(content: "added\nmodified\nclean")

      diagnostics =
        WindowDiagnostics.apply_change(
          WindowDiagnostics.empty(),
          {:changed, 5,
           for {severity, line} <- [error: 0, warning: 1, error: 2] do
             %Diagnostic{
               range: %{start_line: line, start_col: 0, end_line: line, end_col: 1},
               severity: severity,
               message: "m"
             }
           end, %{}}
        )

      model =
        build_window_model(state,
          git_signs: %{0 => :added, 1 => :modified},
          diagnostics: diagnostics
        )

      assert Enum.map(model.gutter.entries, & &1.sign_type) == [:git_added, :git_modified, :none]

      assert model.gutter.diagnostic_overview ==
               {5, [{0, :error}, {1, :warning}, {2, :error}]}
    end

    test "removed diff signs survive in gutter entries" do
      state = gui_state(content: "removed\nkept")
      model = build_window_model(state, git_signs: %{0 => :removed})

      [entry | _] = model.gutter.entries
      assert entry.sign_type == :git_removed
    end

    test "wrapped lines produce continuation rows and cursor coordinates inside the visual row" do
      state = gui_state(cols: 20, content: "abcdefghijABCDEFGHIJ")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      :ok = BufferProcess.move_to(buffer, {0, 12})

      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model

      assert Enum.map(model.rows, & &1.row_type) == [:normal, :wrap_continuation]
      assert Enum.map(model.rows, & &1.visual_index) == [0, 1]

      assert Enum.map(model.rows, & &1.row_id) == [
               Row.stable_id(:normal, 0),
               Row.stable_id(:wrap_continuation, 0, 1)
             ]

      assert Enum.map(model.rows, & &1.text) == ["abcdefghijABCD", "EFGHIJ"]
      assert Enum.map(model.gutter.entries, & &1.display_type) == [:normal, :wrap_continuation]
      assert model.cursor_row == 0
      assert model.cursor_col == 12
    end

    test "generated paint fills short, empty, and wrapped rows through the resized text edge" do
      state = gui_state(cols: 20, content: "é\n\nabcdefghijABCDEFGHIJ\nplain")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = Buffer.set_option(buffer, :wrap, true)
      assert {:ok, false} = Buffer.set_option(buffer, :linebreak, false)
      bg = 0xABBCCD

      assert :ok =
               Buffer.batch_decorations(buffer, fn decorations ->
                 Decorations.put_generated_row_backgrounds(decorations, %{
                   0 => bg,
                   1 => bg,
                   2 => bg
                 })
               end)

      {[first], _cursor, state} = build_content(state)
      initial = first.window_model

      resized = %{
        state
        | intent: %{
            state.intent
            | frame: %{state.intent.frame | terminal_viewport: Viewport.new(24, 45)}
          }
      }

      {[wider], _cursor, _state} = build_content(resized)
      expanded = wider.window_model

      for model <- [initial, expanded] do
        {_, _, width, _} = model.geometry.text_rect
        [short, empty | rest] = model.rows
        assert short.text == "é"
        assert empty.text == ""
        assert [%{start_col: 0, end_col: ^width, bg: ^bg}] = empty.spans
        assert %{start_col: 1, end_col: ^width, fg: 0, bg: ^bg} = List.last(short.spans)

        assert Enum.all?(Enum.drop(rest, -1), fn row ->
                 Enum.all?(row.spans, &(&1.bg == bg)) and List.last(row.spans).end_col == width
               end)

        refute Enum.any?(List.last(rest).spans, &(&1.bg == bg))
      end

      assert Enum.any?(initial.rows, &(&1.row_type == :wrap_continuation))
      refute Enum.any?(expanded.rows, &(&1.row_type == :wrap_continuation))
    end

    test "a large document's rows built in parallel chunks equal the rows one run builds" do
      lines =
        Enum.map(0..1199, fn n ->
          Enum.at(["def é_#{n}", "\tindent #{n}", "🙂 emoji #{n}", "", "plain #{n}"], rem(n, 5))
        end)

      parallel = hydrated_rows_with_keywords(lines, false)
      one_run = hydrated_rows_with_keywords(Enum.take(lines, 1000), false)

      assert Enum.take(parallel, 1000) == one_run
      assert {_hash, %{row: %{text: "plain 1199"}}} = Enum.at(parallel, 1199)
      assert Enum.at(parallel, 1200) == nil

      assert Enum.all?(Enum.take_every(parallel, 5), fn {_hash, entry} ->
               has_span?(entry.row, 0, 3)
             end)

      assert {_hash, %{row: %{text: "def é_1100"}}} = Enum.at(parallel, 1100)
    end

    test "a large wrapped document's visual rows built in parallel chunks equal the rows one run builds" do
      lines =
        Enum.map(0..1199, fn n ->
          if rem(n, 3) == 0,
            do: "def wrapped line #{n} " <> String.duplicate("é🙂 ", 12),
            else: "short #{n}"
        end)

      parallel = hydrated_rows_with_keywords(lines, true)
      one_run = hydrated_rows_with_keywords(Enum.take(lines, 1000), true)

      assert Enum.count_until(parallel, 1201) > 1200
      assert Enum.take(parallel, length(one_run)) == one_run
    end

    test "wrapped resident promotion retains whole source groups and splices visual rows" do
      state = gui_state(rows: 8, cols: 20, content: "abcdefghijABCDEFGHIJ\nstable\nend")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)

      :ok =
        BufferProcess.batch_decorations(buffer, fn decorations ->
          {_id, decorations} = Decorations.add_annotation(decorations, 1, "stable note")
          decorations
        end)

      {[arming], _, state} = build_content(state)
      assert arming.window_model.row_store_mode == :windowed

      {[hydrated], _, state} = build_content(state)
      model = hydrated.window_model
      assert model.wrapped
      assert model.row_store_mode == {:resident, 4}
      assert model.geometry.viewport.total_visual_rows == 4
      assert model.geometry.viewport.total_lines == 3
      assert model.gutter.entries.line_count == 3
      assert {:replace, [%{row: 2, text: "stable note"}]} = model.resident_semantics.annotations
      [_, _, suffix_id, end_id] = resident_row_ids(state)

      :ok = BufferProcess.insert_text(buffer, "abcdefghijklmn")
      {[edited], _, state} = build_content(state)
      model = edited.window_model

      assert model.row_store_mode == {:resident, 5}
      assert model.geometry.viewport.total_lines == 3
      assert model.resident_semantics.header.last_row_id == end_id
      assert %{base_row_count: 4, result_row_count: 5, splices: [splice]} = model.row_delta
      assert %{start_index: 0, delete_count: 2, insert_rows: [_, _, _]} = splice

      assert [%{start_row: 0, delete_count: 2, insert_count: 3}] =
               model.resident_semantics.row_splices

      assert [_, _, _, ^suffix_id, ^end_id] = resident_row_ids(state)

      :ok =
        BufferProcess.batch_decorations(buffer, fn decorations ->
          {_id, decorations} = Decorations.add_annotation(decorations, 0, "head note")
          decorations
        end)

      {[annotated], _, state} = build_content(state)
      assert %{splices: []} = annotated.window_model.row_delta

      assert {:replace, [%{row: 0, text: "head note"}, %{row: 3, text: "stable note"}]} =
               annotated.window_model.resident_semantics.annotations

      assert [_, _, _, ^suffix_id, ^end_id] = resident_row_ids(state)
    end

    test "wrapped cursor projection uses source bytes across a multibyte boundary" do
      content = String.duplicate("é", 14) <> "z"
      state = gui_state(cols: 20, content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      :ok = BufferProcess.move_to(buffer, {0, 28})

      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model

      assert Enum.map(model.rows, & &1.text) == [String.duplicate("é", 14), "z"]
      assert model.cursor_row == 1
      assert model.cursor_col == 0
      assert model.accessibility_cursor == {1, 0}
    end

    test "insert caret stays before the window-fold summary in a wrapped pane" do
      state = gui_state(content: "x\nfolded\nalso folded\nlast")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert :ok = BufferProcess.move_to(buffer, {0, 1})

      id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, id)

      window =
        window
        |> EditorWindow.set_extension_fold_ranges([FoldRange.new!(0, 2)], [])
        |> EditorWindow.fold_at(0, [])

      windows = %{state.workspace.windows | map: Map.put(state.workspace.windows.map, id, window)}

      workspace =
        state.workspace
        |> SessionState.set_windows(windows)
        |> SessionState.transition_mode(:insert)

      {[wf], _cursor, _state} = build_content(%{state | workspace: workspace})
      assert [%{row_type: :fold_start, text: "x  ⋯ "} | _] = wf.window_model.rows

      assert wf.window_model.cursor_col == 1
      assert wf.window_model.accessibility_cursor == {0, 1}
    end

    test "a windowed fold header whose closing line is past every line that shows still shows its closer" do
      # A block decoration keeps the unwrapped pane windowed. The fold runs to the last line, so no line after it
      # shows and the frame's own fetch ends at the header; the closing line is read for the header alone.
      lines = for line <- 0..30, do: if(line == 5, do: "def a do", else: "  line #{line}")
      content = lines |> List.replace_at(30, "end") |> Enum.join("\n")
      state = gui_state(content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)

      BufferProcess.add_block_decoration(buffer, 0,
        placement: :above,
        render: fn _width -> [{"block above", Face.new()}] end
      )

      id = state.workspace.windows.active

      window =
        state.workspace.windows.map
        |> Map.fetch!(id)
        |> EditorWindow.set_extension_fold_ranges([FoldRange.new!(5, 30)], [])
        |> EditorWindow.fold_at(5, [])

      windows = %{state.workspace.windows | map: Map.put(state.workspace.windows.map, id, window)}
      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

      {[wf], _cursor, input} = build_content(state)

      assert %{text: "def a do  ⋯  end"} =
               header = Enum.find(wf.window_model.rows, &(&1.row_type == :fold_start))

      # A hit on the closer (column 14) or at the row's end after it (column 16), after the capsule, opens the fold.
      presentation = RenderWindow.text_presentation(Map.fetch!(input.windows.map, id))
      index = Enum.find_index(wf.window_model.rows, &(&1 == header))

      for offset <- [14, 16] do
        assert {:ok, {:fold_capsule, %{line: 5}}} =
                 TextPresentation.resolve(presentation, index, header.row_id, offset)
      end
    end

    test "wrapped cursor projection follows a tab presentation split across rows" do
      content = String.duplicate("a", 13) <> "\tb"
      state = gui_state(cols: 20, content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, 4} = BufferProcess.set_option(buffer, :tab_width, 4)
      :ok = BufferProcess.move_to(buffer, {0, 14})

      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model

      assert Enum.map(model.rows, & &1.text) == [String.duplicate("a", 13) <> " ", "  b"]
      assert model.cursor_row == 1
      assert model.cursor_col == 2
      assert model.accessibility_cursor == {1, 2}
    end

    test "wrapped selection projects one source tab across both visual rows" do
      content = String.duplicate("a", 13) <> "\tb"
      state = gui_state(cols: 20, content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, 4} = BufferProcess.set_option(buffer, :tab_width, 4)
      :ok = BufferProcess.move_to(buffer, {0, 13})

      workspace =
        SessionState.transition_mode(state.workspace, :visual, %Minga.Mode.VisualState{
          visual_type: :char,
          visual_anchor: {0, 13}
        })

      {[wf], _cursor, _state} = build_content(%{state | workspace: workspace})
      model = wf.window_model

      assert model.selection == %Window.Selection{
               type: :char,
               start_row: 0,
               start_col: 13,
               end_row: 1,
               end_col: 2
             }
    end

    test "accessibility offsets include the selected tab presentation as UTF-16" do
      state = gui_state(content: "\ta🙂b")
      buffer = state.workspace.buffers.active
      :ok = BufferProcess.move_to(buffer, {0, 0})

      workspace =
        SessionState.transition_mode(state.workspace, :visual, %Minga.Mode.VisualState{
          visual_type: :char,
          visual_anchor: {0, 0}
        })

      {[wf], _cursor, _state} = build_content(%{state | workspace: workspace})
      model = wf.window_model

      assert hd(model.rows).text == "  a🙂b"

      assert model.selection == %Window.Selection{
               type: :char,
               start_row: 0,
               start_col: 0,
               end_row: 0,
               end_col: 0
             }

      assert model.accessibility_cursor == {0, 0}
      assert model.accessibility_selection_ranges == [{0, 0, 2}]
    end

    test "accessibility offsets map buffer bytes past inline virtual text" do
      state = gui_state(content: "abc")
      buffer = state.workspace.buffers.active

      _virtual_id =
        BufferProcess.add_virtual_text(buffer, {0, 0},
          segments: [{"X", Face.new()}],
          placement: :inline
        )

      :ok = BufferProcess.move_to(buffer, {0, 0})

      workspace =
        SessionState.transition_mode(state.workspace, :visual, %Minga.Mode.VisualState{
          visual_type: :char,
          visual_anchor: {0, 0}
        })

      {[wf], _cursor, _state} = build_content(%{state | workspace: workspace})
      model = wf.window_model

      assert hd(model.rows).text == "Xabc"
      assert model.selection.start_col == 1
      assert model.selection.end_col == 2
      assert model.accessibility_selection_ranges == [{0, 1, 2}]
    end

    test "hover source excludes inline inlays inside its byte range" do
      state = gui_state(content: "ab")
      buffer = state.workspace.buffers.active
      window = SessionState.active_window_struct(state.workspace)

      _virtual_id =
        BufferProcess.add_virtual_text(buffer, {0, 1},
          segments: [{"XY", Face.new()}],
          placement: :inline
        )

      source = %{
        trigger: :cursor,
        tab: nil,
        window: window.id,
        viewport: window.viewport,
        buffer: buffer,
        version: Buffer.version(buffer),
        position: {0, 0},
        anchor: {0, 0},
        path: nil
      }

      popup =
        MingaEditor.HoverPopup.new("Reference", 0, 0)
        |> MingaEditor.HoverPopup.bind_code(source)
        |> MingaEditor.HoverPopup.highlight_code({{0, 0}, {0, 2}})

      state = MingaEditor.Shell.Traditional.HoverPopupWorkflow.show(state, popup)
      {[wf], _cursor, _state} = build_content(state)
      assert hd(wf.window_model.rows).text == "aXYb"

      assert [
               %{kind: :hover, start_col: 0, end_col: 1},
               %{kind: :hover, start_col: 3, end_col: 4}
             ] =
               wf.window_model.document_highlights
    end

    test "accessibility cursor maps source bytes past a tab and inline virtual text" do
      state = gui_state(content: "\tab")
      buffer = state.workspace.buffers.active

      _virtual_id =
        BufferProcess.add_virtual_text(buffer, {0, 0},
          segments: [{"X", Face.new()}],
          placement: :inline
        )

      :ok = BufferProcess.move_to(buffer, {0, 1})

      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model

      assert hd(model.rows).text == "X ab"
      assert model.accessibility_cursor == {0, 2}
    end

    test "accessibility offsets map original bytes across concealed text" do
      state = gui_state(content: "abc\nz")
      buffer = state.workspace.buffers.active

      BufferProcess.batch_decorations(buffer, fn decorations ->
        add_conceal(decorations, {0, 0}, {0, 1})
      end)

      :ok = BufferProcess.move_to(buffer, {1, 0})

      workspace =
        SessionState.transition_mode(state.workspace, :visual, %Minga.Mode.VisualState{
          visual_type: :char,
          visual_anchor: {0, 1}
        })

      {[wf], _cursor, _state} = build_content(%{state | workspace: workspace})
      model = wf.window_model

      assert Enum.map(model.rows, & &1.text) |> Enum.take(2) == ["bc", "z"]
      assert model.selection.start_col == 0
      assert model.accessibility_selection_ranges == [{0, 0, 2}, {1, 0, 1}]
    end

    test "accessibility offsets use the cursor-line conceal reveal" do
      state = gui_state(content: "abc")
      buffer = state.workspace.buffers.active

      BufferProcess.batch_decorations(buffer, fn decorations ->
        add_conceal(decorations, {0, 0}, {0, 1})
      end)

      :ok = BufferProcess.move_to(buffer, {0, 0})

      workspace =
        SessionState.transition_mode(state.workspace, :visual, %Minga.Mode.VisualState{
          visual_type: :char,
          visual_anchor: {0, 0}
        })

      {[wf], _cursor, _state} = build_content(%{state | workspace: workspace})
      model = wf.window_model

      assert hd(model.rows).text == "abc"
      assert model.accessibility_selection_ranges == [{0, 0, 1}]
    end

    test "accessibility selection skips a virtual row anchored above its buffer line" do
      state = gui_state(content: "zero\none")
      buffer = state.workspace.buffers.active

      _virtual_id =
        BufferProcess.add_virtual_text(buffer, {0, 0},
          segments: [{"virtual", Face.new()}],
          placement: :above
        )

      :ok = BufferProcess.move_to(buffer, {0, 0})

      workspace =
        SessionState.transition_mode(state.workspace, :visual, %Minga.Mode.VisualState{
          visual_type: :char,
          visual_anchor: {0, 0}
        })

      {[wf], _cursor, _state} = build_content(%{state | workspace: workspace})
      model = wf.window_model

      assert Enum.map(model.rows, &{&1.row_type, &1.buf_line, &1.text}) |> Enum.take(2) == [
               {:virtual_line, 0, "virtual"},
               {:normal, 0, "zero"}
             ]

      assert model.accessibility_selection_ranges == [{1, 0, 1}]
    end

    test "accessibility selection follows wrapped rows after vertical viewport clipping" do
      content = "\tabcdef界ghijABCDEFGHIJ"
      state = gui_state(rows: 2, cols: 18, content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, 4} = BufferProcess.set_option(buffer, :tab_width, 4)
      :ok = BufferProcess.move_to(buffer, {0, 16})

      workspace =
        SessionState.transition_mode(state.workspace, :visual, %Minga.Mode.VisualState{
          visual_type: :char,
          visual_anchor: {0, 0}
        })

      win_id = workspace.windows.active
      window = Map.fetch!(workspace.windows.map, win_id)
      viewport = Viewport.put_top_visual(window.viewport, 0, 1, 3)
      window = EditorWindow.set_viewport(window, viewport)
      windows = Windows.set_map(workspace.windows, Map.put(workspace.windows.map, win_id, window))
      state = %{state | workspace: %{workspace | windows: windows}}

      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model

      assert hd(model.rows).row_type == :wrap_continuation
      assert [{0, 0, first_end} | _] = model.accessibility_selection_ranges
      assert first_end > 0

      assert Enum.all?(model.accessibility_selection_ranges, fn {row, start, finish} ->
               row < length(model.rows) and finish > start
             end)
    end

    test "wrapped build stats retain typed VisualRows and replay them on reuse" do
      state = gui_state(cols: 20, content: "abcdefghijABCDEFGHIJ")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)

      {first_model, %BuildResult{} = first_result} = build_window_with_stats(state, [], [])

      assert %BuildResult{
               rasterized: 2,
               retained_rows: retained_rows,
               retained_wrap_lines: retained_wrap_lines,
               resident_build: nil,
               resident_rows_spliced: 0,
               row_slot_allocator: %RowSlotAllocator{}
             } = first_result

      assert map_size(retained_rows) == 2
      assert [{wrap_hash, entries}] = Map.values(retained_wrap_lines)
      assert [%VisualRow{} = first_entry, %VisualRow{} = second_entry] = entries
      assert Enum.map(entries, & &1.row) == first_model.rows

      assert first_entry.buf_line == 0
      assert first_entry.visual_index == 0
      assert first_entry.display_row == 0
      assert first_entry.source_start_byte == 0
      assert first_entry.source_start_col == 0
      assert first_entry.source_end_byte >= first_entry.source_start_byte
      assert first_entry.source_end_col >= first_entry.source_start_col
      assert first_entry.row_width == Unicode.display_width(first_entry.row.text)
      assert first_entry.input_hash == wrap_hash
      assert first_entry.wrap_line_hash == wrap_hash
      assert first_entry.reused? == false
      assert second_entry.display_row == 0

      {second_model, %BuildResult{} = second_result} =
        build_window_with_stats(state, [],
          retained_rows: first_result.retained_rows,
          retained_wrap_lines: first_result.retained_wrap_lines,
          row_slot_allocator: first_result.row_slot_allocator
        )

      assert Enum.map(second_model.rows, & &1.row_id) == Enum.map(first_model.rows, & &1.row_id)

      assert Enum.map(second_model.rows, & &1.content_hash) ==
               Enum.map(first_model.rows, & &1.content_hash)

      assert [{^wrap_hash, reused_entries}] = Map.values(second_result.retained_wrap_lines)
      assert Enum.all?(reused_entries, &match?(%VisualRow{reused?: true}, &1))
      assert Enum.map(reused_entries, & &1.row) == second_model.rows
    end

    test "modal clicks and drags at the wrap edge stay on the displayed row" do
      state = gui_state(rows: 6, cols: 20, content: "abcdefghijABCDEFGHIJ")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      {model, result} = build_window_with_stats(state, [], [])
      [first_row | _] = model.rows
      assert first_row.text == "abcdefghijABCD"
      presentation = result.text_presentation

      event =
        MingaEditor.Mouse.TextEvent.new(%{
          window_id: presentation.window_id,
          presentation_id: presentation.presentation_id,
          row_index: 0,
          row_id: first_row.row_id,
          utf16_offset: 14,
          button: :left,
          mods: 0,
          event_type: :press,
          click_count: 1,
          scroll_x: 0,
          scroll_y: 0
        })

      assert {:ok, target} =
               MingaEditor.Renderer.TextPresentation.resolve(
                 presentation,
                 0,
                 first_row.row_id,
                 14
               )

      assert target.byte == 13

      workspace =
        SessionState.transition_mode(state.workspace, :insert)

      clicked =
        MingaEditor.Mouse.handle_text_event(%{state | workspace: workspace}, event, target)

      assert clicked.workspace.editing.mode == :normal
      assert BufferProcess.cursor(buffer) == {0, 13}
      clicked_model = build_window_model(clicked, [])
      assert clicked_model.cursor_row == 0

      assert {:ok, start_target} =
               MingaEditor.Renderer.TextPresentation.resolve(presentation, 0, first_row.row_id, 0)

      pressed =
        MingaEditor.Mouse.handle_text_event(state, %{event | utf16_offset: 0}, start_target)

      dragged = MingaEditor.Mouse.handle_text_event(pressed, %{event | event_type: :drag}, target)
      assert BufferProcess.cursor(buffer) == {0, 13}
      assert dragged.workspace.editing.mode == :visual
      dragged_model = build_window_model(dragged, [])
      assert dragged_model.cursor_row == 0
      assert dragged_model.accessibility_selection_ranges == [{0, 0, 14}]
    end

    test "wrapped cache preserves a logical line clipped by the bottom of the viewport" do
      long_line = String.duplicate("abcdefghij", 12)
      state = gui_state(rows: 6, cols: 20, content: "top\n" <> long_line <> "\nnext")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)

      {first_model, first_result} = build_window_with_stats(state, [], [])

      visible_text =
        first_model.rows |> Enum.filter(&(&1.buf_line == 1)) |> Enum.map_join(& &1.text)

      assert byte_size(visible_text) < byte_size(long_line)

      :ok = BufferProcess.move_to(buffer, {1, 90})
      {cold_model, _cold_result} = build_window_with_stats(state, [], [])

      {reused_model, _reused_result} =
        build_window_with_stats(state, [],
          retained_rows: first_result.retained_rows,
          retained_wrap_lines: first_result.retained_wrap_lines,
          row_slot_allocator: first_result.row_slot_allocator
        )

      assert Enum.map(reused_model.rows, &{&1.buf_line, &1.visual_index, &1.text}) ==
               Enum.map(cold_model.rows, &{&1.buf_line, &1.visual_index, &1.text})

      assert reused_model.cursor_row == cold_model.cursor_row
    end

    test "wrapped row IDs follow their durable source when a line is inserted above" do
      state = gui_state(cols: 20, content: "top\nabcdefghijABCDEFGHIJ")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)

      {[before], _cursor, state} = build_content(state)

      wrapped_ids =
        before.window_model.rows
        |> Enum.filter(&(&1.buf_line == 1))
        |> Enum.map(& &1.row_id)

      :ok = BufferProcess.move_to(buffer, {0, 0})
      :ok = BufferProcess.insert_text(buffer, "new\n")
      {[after_insert], _cursor, _state} = build_content(state)

      assert after_insert.window_model.rows
             |> Enum.filter(&(&1.buf_line == 2))
             |> Enum.map(& &1.row_id) == wrapped_ids
    end

    test "virtual and block row IDs follow their durable source across structural edits" do
      state = gui_state(content: "top\nanchor\ntail")
      buffer = state.workspace.buffers.active

      _virtual_id =
        BufferProcess.add_virtual_text(buffer, {1, 0},
          segments: [{"virtual", Face.new()}],
          placement: :above
        )

      _block_id =
        BufferProcess.add_block_decoration(buffer, 1,
          placement: :below,
          render: fn _width -> [{"block", Face.new()}] end
        )

      {[before], _cursor, state} = build_content(state)

      decoration_ids =
        before.window_model.rows
        |> Enum.filter(&(&1.row_type in [:virtual_line, :block]))
        |> Enum.map(& &1.row_id)

      :ok = BufferProcess.move_to(buffer, {0, 0})
      :ok = BufferProcess.insert_text(buffer, "new\n")
      {[after_insert], _cursor, _state} = build_content(state)

      assert after_insert.window_model.rows
             |> Enum.filter(&(&1.row_type in [:virtual_line, :block]))
             |> Enum.map(& &1.row_id) == decoration_ids
    end

    # Decoration row slots belong to the windowed path. An unwrapped window with virtual lines becomes resident on its
    # second frame and names its virtual rows by position (#4388), so these windows wrap, which keeps them windowed.
    test "row-slot exhaustion resets content epoch before rebuilding decoration identities" do
      state = gui_state(content: "line")
      buffer = state.workspace.buffers.active
      {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)

      _id =
        BufferProcess.add_virtual_text(buffer, {0, 0},
          segments: [{"virtual", Face.new()}],
          placement: :above
        )

      {[warm], _cursor, input} = build_content(state)
      win_id = input.windows.active
      window = Map.fetch!(input.windows.map, win_id)

      exhausted = %RowSlotAllocator{
        slots: %{},
        next: %{{warm.window_model.content_epoch, 0, :virtual_line} => 0x1000_0000}
      }

      renderer_cache = WindowCache.put_row_slot_allocator(window.render_cache, exhausted)
      window = %{window | render_cache: renderer_cache}

      windows = %{
        input.windows
        | map: Map.put(input.windows.map, win_id, window)
      }

      input = %{input | windows: windows}

      {[wf], _cursor, _state} = build_content(input)

      assert wf.window_model.content_epoch > warm.window_model.content_epoch
      assert wf.window_model.full_refresh == true
      assert Enum.any?(wf.window_model.rows, &(&1.row_type == :virtual_line))
    end

    test "virtual line row IDs stay stable when earlier siblings are removed" do
      state = gui_state(content: "line\nnext")
      buffer = state.workspace.buffers.active
      {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)

      first_id =
        BufferProcess.add_virtual_text(buffer, {0, 0},
          segments: [{"first virtual", Face.new()}],
          placement: :above,
          priority: 0
        )

      _second_id =
        BufferProcess.add_virtual_text(buffer, {0, 0},
          segments: [{"second virtual", Face.new()}],
          placement: :above,
          priority: 1
        )

      {[wf], _cursor, state} = build_content(state)

      virtual_rows = Enum.filter(wf.window_model.rows, &(&1.row_type == :virtual_line))
      assert Enum.map(virtual_rows, & &1.text) == ["first virtual", "second virtual"]

      virtual_gutters = Enum.take(wf.window_model.gutter.entries, 2)
      assert Enum.map(virtual_gutters, & &1.display_type) == [:blank, :blank]
      assert Enum.map(virtual_gutters, & &1.sign_type) == [:none, :none]

      [first_row_id, second_row_id] = Enum.map(virtual_rows, & &1.row_id)
      refute first_row_id == second_row_id

      :ok = BufferProcess.remove_virtual_text(buffer, first_id)

      {[wf], _cursor, _state} = build_content(state)

      [remaining] = Enum.filter(wf.window_model.rows, &(&1.row_type == :virtual_line))
      assert remaining.text == "second virtual"
      assert remaining.row_id == second_row_id
    end

    test "block decoration row IDs stay stable when earlier siblings are removed" do
      state = gui_state(content: "line\nnext")
      buffer = state.workspace.buffers.active

      first_id =
        BufferProcess.add_block_decoration(buffer, 0,
          placement: :above,
          render: fn _width -> [{"first block", Face.new()}] end,
          priority: 0
        )

      _second_id =
        BufferProcess.add_block_decoration(buffer, 0,
          placement: :above,
          render: fn _width -> [{"second block", Face.new()}] end,
          priority: 1
        )

      {[wf], _cursor, state} = build_content(state)

      block_rows = Enum.filter(wf.window_model.rows, &(&1.row_type == :block))
      assert Enum.map(block_rows, & &1.text) == ["first block", "second block"]

      block_gutters = Enum.take(wf.window_model.gutter.entries, 2)
      assert Enum.map(block_gutters, & &1.display_type) == [:blank, :blank]
      assert Enum.map(block_gutters, & &1.sign_type) == [:none, :none]

      [first_row_id, second_row_id] = Enum.map(block_rows, & &1.row_id)
      refute first_row_id == second_row_id

      :ok = BufferProcess.remove_block_decoration(buffer, first_id)

      {[wf], _cursor, _state} = build_content(state)

      [remaining] = Enum.filter(wf.window_model.rows, &(&1.row_type == :block))
      assert remaining.text == "second block"
      assert remaining.row_id == second_row_id
    end

    test "fold-start rows use stable ids for window folds" do
      state = gui_state(content: "line 1\nline 2\nline 3")
      window = Map.fetch!(state.workspace.windows.map, state.workspace.windows.active)
      window = EditorWindow.set_extension_fold_ranges(window, [FoldRange.new!(0, 2)], [])
      window = EditorWindow.fold_at(window, 0, [])

      windows =
        Windows.set_map(
          state.workspace.windows,
          Map.put(state.workspace.windows.map, state.workspace.windows.active, window)
        )

      state = %{state | workspace: %{state.workspace | windows: windows}}

      {[wf], _cursor, _state} = build_content(state)

      [fold_row] = Enum.filter(wf.window_model.rows, &(&1.row_type == :fold_start))
      [fold_gutter] = Enum.filter(wf.window_model.gutter.entries, &(&1.buf_line == 0))
      assert fold_row.row_id == Row.stable_id(:fold_start, 0)
      assert fold_gutter.display_type == :fold_start
    end

    test "closed folds exclude authored regions wholly inside them" do
      state = gui_state(content: "head\nhidden one\nhidden two\ntail")
      buffer = state.workspace.buffers.active
      active = state.workspace.windows.active

      for {line, id} <- [{1, "hidden"}, {3, "visible"}] do
        source = Minga.Buffer.EditSource.minga(id, "step")
        assert :ok = Buffer.apply_edit(buffer, line, 0, line, 0, "!", source)
      end

      window =
        state.workspace.windows.map
        |> Map.fetch!(active)
        |> EditorWindow.set_extension_fold_ranges([FoldRange.new!(0, 2)], [])
        |> EditorWindow.fold_at(0, [])

      windows =
        Windows.set_map(
          state.workspace.windows,
          Map.put(state.workspace.windows.map, active, window)
        )

      state = %{state | workspace: %{state.workspace | windows: windows}}

      {[view], _cursor, _state} = build_content(state)
      assert view.window_model.row_store_mode == :windowed
      assert [{:text, _unit, {3, 0}, 3}] = Authorship.regions(view.window_model.gutter.authorship)
    end

    test "linewise accessibility selection maps to the committed fold row" do
      state = gui_state(content: "line 1\nline 2\nline 3")
      buffer = state.workspace.buffers.active
      window = Map.fetch!(state.workspace.windows.map, state.workspace.windows.active)
      window = EditorWindow.set_extension_fold_ranges(window, [FoldRange.new!(0, 2)], [])
      window = EditorWindow.fold_at(window, 0, [])

      windows =
        Windows.set_map(
          state.workspace.windows,
          Map.put(state.workspace.windows.map, state.workspace.windows.active, window)
        )

      :ok = BufferProcess.move_to(buffer, {0, 0})

      workspace =
        state.workspace
        |> Map.put(:windows, windows)
        |> SessionState.transition_mode(:visual, %Minga.Mode.VisualState{
          visual_type: :line,
          visual_anchor: {0, 0}
        })

      {[wf], _cursor, _state} = build_content(%{state | workspace: workspace})
      model = wf.window_model
      fold_row = Enum.find(model.rows, &(&1.row_type == :fold_start))
      fold_index = Enum.find_index(model.rows, &(&1.row_type == :fold_start))

      assert model.accessibility_selection_ranges == [
               {fold_index, 0, String.length(fold_row.text)}
             ]
    end

    test "scrolled unwrapped fold rows preserve absolute syntax offsets and source hits" do
      content = "é\ndef f\n🙂\nx\nclass X\n"
      state = gui_state(content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)
      assert :ok = BufferProcess.move_to(buffer, {1, 0})
      {_version, sequence} = BufferProcess.sync_revision(buffer)
      spans = [HighlightSpan.new(3, 6, 0), HighlightSpan.new(16, 21, 0)]

      highlight =
        state.appearance.theme
        |> Highlight.from_theme()
        |> Highlight.put_names(["keyword"])
        |> Minga.Test.HighlightFixture.put_lines(
          Minga.Test.LineSpansEncoder.encode(spans, content),
          sequence
        )

      state =
        %{
          state
          | parser:
              MingaEditor.State.Parser.accept_highlighting(
                state.parser,
                Highlighting.set_highlights(%Highlighting{}, %{buffer => highlight})
              )
        }

      win_id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, win_id)
      window = EditorWindow.set_extension_fold_ranges(window, [FoldRange.new!(1, 3)], [])
      window = EditorWindow.fold_at(window, 1, [])

      windows =
        Windows.set_map(
          state.workspace.windows,
          Map.put(state.workspace.windows.map, win_id, window)
        )

      state =
        %{state | workspace: SessionState.set_windows(state.workspace, windows)}
        |> detach_scroll(1)
        |> MingaEditor.WindowFocus.remember_active_cursor()
        |> MingaEditor.RenderPipeline.compute_layout()

      {scrolls, input} = run_scroll_stage(state, Layout.get(state))

      assert %{first_line: 1, wrap_on: false, snapshot: %{first_line_byte_offset: 3}} =
               Map.fetch!(scrolls, win_id)

      {[wf], _cursor, input} = finish_content(input, scrolls)

      [fold_row, visible_row | _rest] = wf.window_model.rows
      assert fold_row.row_type == :fold_start
      assert fold_row.buf_line == 1
      assert fold_row.row_id == Row.stable_id(:fold_start, 1)
      assert fold_row.text == "def f  ⋯ "
      assert Enum.any?(fold_row.spans, &match?(%{start_col: 0, end_col: 3, bg: 0}, &1))
      assert last_span(fold_row) == expected_capsule_span(state, 6)

      assert visible_row.buf_line == 4
      assert visible_row.row_id == Row.stable_id(:normal, 4)
      assert visible_row.text == "class X"
      assert has_span?(visible_row, 0, 5)

      presentation = RenderWindow.text_presentation(Map.fetch!(input.windows.map, win_id))

      # The capsule starts at column 6: a hit there opens the fold, a hit on the line's text places the cursor.
      assert {:ok, {:fold_capsule, %{line: 1, byte: 5}}} =
               TextPresentation.resolve(presentation, 0, fold_row.row_id, 8)

      assert {:ok, {:fold_capsule, %{line: 1}}} =
               TextPresentation.resolve(presentation, 0, fold_row.row_id, 6)

      assert {:ok, %TextTarget{line: 1, byte: 5}} =
               TextPresentation.resolve(presentation, 0, fold_row.row_id, 5)

      assert {:ok, %TextTarget{line: 1, byte: 2}} =
               TextPresentation.resolve(presentation, 0, fold_row.row_id, 2)
    end

    test "decoration fold rows keep stable ids and map summary hits to the source line" do
      state = gui_state(content: "line 1\nline 2\nline 3")
      buffer = state.workspace.buffers.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)

      :ok =
        BufferProcess.batch_decorations(buffer, fn decs ->
          {_id, decs} = Decorations.add_fold_region(decs, 0, 2, closed: true)
          decs
        end)

      {[wf], _cursor, input} = build_content(state)

      [fold_row] = Enum.filter(wf.window_model.rows, &(&1.row_type == :fold_start))
      [fold_gutter] = Enum.filter(wf.window_model.gutter.entries, &(&1.buf_line == 0))
      assert fold_row.row_id == Row.stable_id(:decoration_fold, 0, 0)
      assert fold_row.text == " ⋯  2 lines"
      assert fold_row.spans == expected_decoration_spans(state, "2 lines")
      assert fold_gutter.display_type == :fold_start

      win_id = state.workspace.windows.active
      presentation = RenderWindow.text_presentation(Map.fetch!(input.windows.map, win_id))

      # A decoration fold's row starts with its capsule, so every hit on it opens the fold.
      assert {:ok, {:fold_capsule, %{line: 0, byte: 6}}} =
               TextPresentation.resolve(presentation, 0, fold_row.row_id, 8)

      assert {:ok, {:fold_capsule, %{line: 0}}} =
               TextPresentation.resolve(presentation, 0, fold_row.row_id, 0)
    end

    test "a window fold on an empty line keeps the line's cell, so only the capsule opens it" do
      state = gui_state(content: "top\n\n  body\n  more\nend")
      assert {:ok, false} = BufferProcess.set_option(state.workspace.buffers.active, :wrap, false)
      win_id = state.workspace.windows.active

      window =
        state.workspace.windows.map
        |> Map.fetch!(win_id)
        |> EditorWindow.set_extension_fold_ranges([FoldRange.new!(1, 3)], [])
        |> EditorWindow.fold_at(1, [])

      windows =
        Windows.set_map(
          state.workspace.windows,
          Map.put(state.workspace.windows.map, win_id, window)
        )

      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}
      {[wf], _cursor, input} = build_content(state)

      [fold_row] = Enum.filter(wf.window_model.rows, &(&1.row_type == :fold_start))
      assert fold_row.text == "  ⋯ "
      assert last_span(fold_row) == expected_capsule_span(state, 1)

      presentation = RenderWindow.text_presentation(Map.fetch!(input.windows.map, win_id))

      assert {:ok, %TextTarget{line: 1, byte: 0}} =
               TextPresentation.resolve(presentation, 1, fold_row.row_id, 0)

      assert {:ok, {:fold_capsule, %{line: 1}}} =
               TextPresentation.resolve(presentation, 1, fold_row.row_id, 1)
    end

    test "a decoration fold that hides one line names one line" do
      state = gui_state(content: "line 1\nline 2\nline 3")
      buffer = state.workspace.buffers.active
      assert {:ok, false} = BufferProcess.set_option(buffer, :wrap, false)

      :ok =
        BufferProcess.batch_decorations(buffer, fn decs ->
          {_id, decs} = Decorations.add_fold_region(decs, 0, 1, closed: true)
          decs
        end)

      {[wf], _cursor, _input} = build_content(state)

      [fold_row] = Enum.filter(wf.window_model.rows, &(&1.row_type == :fold_start))
      assert fold_row.text == " ⋯  1 line"
    end

    test "first windowed wrapped paint does not advertise an exact document extent" do
      content = Enum.map_join(1..10, "\n", fn _idx -> "abcdefghijABCDEFGHIJ" end)
      state = gui_state(rows: 4, cols: 20, content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)

      {[wf], _cursor, _state} = build_content(state)

      assert wf.window_model.row_store_mode == :windowed
      assert wf.window_model.geometry.viewport.total_visual_rows == 0
    end

    test "wrapped presentation payload keeps document visual offset separate from payload overscan" do
      state =
        gui_state(rows: 3, cols: 20, content: "abcdefghijABCDEFGHIJklmnopqrstKLMNOPQRST\ntail")

      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      :ok = BufferProcess.move_to(buffer, {0, 16})

      win_id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, win_id)
      viewport = Viewport.put_top_visual(window.viewport, 0, 1, 3)
      window = EditorWindow.set_viewport(window, viewport)

      windows =
        Windows.set_map(
          state.workspace.windows,
          Map.put(state.workspace.windows.map, win_id, window)
        )

      state = %{state | workspace: %{state.workspace | windows: windows}}

      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model
      presentation = ScrollPresentation.from_window(model)

      assert Enum.map(model.rows, & &1.text) == ["EFGHIJklmnopqr", "stKLMNOPQRST", "tail"]
      assert Enum.map(model.rows, & &1.visual_index) == [1, 2, 0]
      assert model.geometry.viewport.visual_row_offset == 1
      assert model.indent_guides.guide_cols == []
      assert presentation.anchor_visual_row_offset == 0
      assert presentation.visible_start_line == 0
      assert presentation.overscan_start_line == 0
      assert presentation.visible_end_line == 2
      assert presentation.overscan_end_line == 2
    end

    test "cursor line reveals conceals while other model rows stay concealed" do
      state = gui_state(content: "**bold**\n**italic**")
      buffer = state.workspace.buffers.active

      BufferProcess.batch_decorations(buffer, fn decs ->
        decs
        |> add_conceal({0, 0}, {0, 2})
        |> add_conceal({0, 6}, {0, 8})
        |> add_conceal({1, 0}, {1, 2})
        |> add_conceal({1, 8}, {1, 10})
      end)

      :ok = BufferProcess.move_to(buffer, {0, 0})
      {[wf], _cursor, _state} = build_content(state)

      assert Enum.map(wf.window_model.rows, & &1.text) |> Enum.take(2) == [
               "**bold**",
               "italic"
             ]
    end

    test "wrapped selection starts at the pane edge when visual row offset hides its start" do
      content = "\tabcdef界ghijABCDEFGHIJ"
      # rows: 2 yields a 2-row content area. Before #2693 this needed rows: 3
      # because the GUI layout stole one row for a phantom minibuffer reservation;
      # now the editor fills the full viewport, so 2 reported rows == 2 content rows.
      state = gui_state(rows: 2, cols: 18, content: content)
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)
      assert {:ok, 4} = BufferProcess.set_option(buffer, :tab_width, 4)
      :ok = BufferProcess.move_to(buffer, {0, 16})

      win_id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, win_id)
      viewport = Viewport.put_top_visual(window.viewport, 0, 1, 3)
      window = EditorWindow.set_viewport(window, viewport)

      windows =
        Windows.set_map(
          state.workspace.windows,
          Map.put(state.workspace.windows.map, win_id, window)
        )

      state = %{state | workspace: %{state.workspace | windows: windows}}

      model = build_window_model(state, visual_selection: {:char, {0, 0}, {0, 17}})

      assert model.indent_guides.guide_cols == [2]
      assert model.indent_guides.line_indent_levels == [1, 1]

      assert hd(model.rows).row_type == :wrap_continuation
      assert model.selection.start_row == 0
      assert model.selection.start_col == 0
      assert model.selection.end_row >= 0
      assert model.selection.end_col > model.selection.start_col
    end

    test "wrapped overlay coordinates use visual rows and byte columns after previous wraps" do
      state = gui_state(cols: 20, content: "abcdefghijABCDEFGHIJ\nétarget")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, false} = BufferProcess.set_option(buffer, :linebreak, false)

      model =
        build_window_model(
          state,
          search_matches: [Match.new(1, 2, 6)],
          visual_selection: {:char, {1, 0}, {1, 7}}
        )

      assert Enum.map(model.rows, & &1.text) == ["abcdefghijABCD", "EFGHIJ", "étarget"]
      assert [%{row: 2, start_col: 1, end_col: 7}] = model.search_matches
      assert model.selection.start_row == 2
      assert model.selection.end_row == 2
      assert model.selection.end_col == 7
    end

    test "wrapped search coordinates follow tabs and inline virtual text" do
      state = gui_state(cols: 20, content: "\tfoo tail")
      buffer = state.workspace.buffers.active
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)
      assert {:ok, 4} = BufferProcess.set_option(buffer, :tab_width, 4)

      BufferProcess.add_virtual_text(buffer, {0, 1},
        segments: [{"VV", Face.new()}],
        placement: :inline
      )

      model =
        build_window_model(state,
          search_matches: [Match.new(0, 1, 3)],
          decorations: BufferProcess.decorations(buffer),
          tab_width: 4
        )

      assert hd(model.rows).text == "    fVVoo tail"
      assert [%{row: 0, start_col: 4, end_col: 9}] = model.search_matches
    end

    @tag :tmp_dir
    test "wrapped diagnostic coordinates follow tabs after concealed source", %{tmp_dir: tmp_dir} do
      state = gui_state(cols: 20, content: "xx\tfoo\ncursor")
      buffer = state.workspace.buffers.active
      path = Path.join(tmp_dir, "wrapped-diagnostic.txt")
      :ok = Buffer.save_as(buffer, path)
      assert {:ok, true} = BufferProcess.set_option(buffer, :wrap, true)
      assert {:ok, :none} = BufferProcess.set_option(buffer, :line_numbers, :none)
      assert {:ok, 4} = BufferProcess.set_option(buffer, :tab_width, 4)
      :ok = BufferProcess.move_to(buffer, {1, 0})

      BufferProcess.batch_decorations(buffer, fn decorations ->
        add_conceal(decorations, {0, 0}, {0, 2})
      end)

      uri = SyncServer.path_to_uri(path)

      Diagnostics.publish(:builder_test, uri, [
        %Diagnostic{
          range: %{start_line: 0, start_col: 3, end_line: 0, end_col: 6},
          severity: :warning,
          message: "wrapped diagnostic"
        }
      ])

      on_exit(fn -> Diagnostics.clear(:builder_test, uri) end)

      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model

      assert hd(model.rows).text == "    foo"

      assert [
               %{start_row: 0, start_col: 4, end_row: 0, end_col: 7, severity: :warning}
             ] = model.diagnostic_ranges
    end

    test "scrolled simple window keeps overscan rows and matching scroll presentation metadata" do
      state =
        gui_state(rows: 5, cols: 20, content: "def foo do\n  if x do\n    :ok\n  end\nend\n:tail")

      buffer = state.workspace.buffers.active
      :ok = BufferProcess.move_to(buffer, {2, 4})

      win_id = state.workspace.windows.active
      window = Map.fetch!(state.workspace.windows.map, win_id)
      window = EditorWindow.set_viewport(window, Viewport.put_top(window.viewport, 1))

      windows =
        Windows.set_map(
          state.workspace.windows,
          Map.put(state.workspace.windows.map, win_id, window)
        )

      state = %{state | workspace: %{state.workspace | windows: windows}}

      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model
      presentation = ScrollPresentation.from_window(model)

      assert Enum.map(model.rows, & &1.text) == [
               "def foo do",
               "  if x do",
               "    :ok",
               "  end",
               "end",
               ":tail"
             ]

      assert model.indent_guides.line_indent_levels == [0, 1, 2, 1, 0]
      assert presentation != nil
      assert presentation.window_id == model.window_id
      # With the minibuffer no longer stealing a row, the 5-row viewport now fits
      # one more line, so the EOF clamp pulls the top back to line 0 and the whole
      # 6-line file is visible (#2693 interaction: EOF clamp sees the taller area).
      assert presentation.visible_start_line == 0
      assert presentation.visible_end_line == 5
      assert presentation.overscan_start_line == 0
      assert presentation.overscan_end_line == 6
      assert presentation.content_epoch == model.content_epoch
      assert presentation.reset_required == model.full_refresh
      assert is_integer(presentation.layout_generation)
    end

    test "contiguous line_range arithmetic matches the fold result for sequential rows" do
      # ScrollPresentation derives the resident line range by arithmetic when the
      # window's rows are contiguous non-wrapped buffer lines. It must produce the
      # same range as folding over every row (the wrap/fold path).
      state = gui_state(rows: 8, cols: 40, content: long_content(40))
      {[wf], _cursor, _state} = build_content(state)
      model = wf.window_model

      assert model.contiguous_rows

      arithmetic = ScrollPresentation.from_window(model)
      folded = ScrollPresentation.from_window(%{model | contiguous_rows: false})

      assert arithmetic.overscan_start_line == folded.overscan_start_line
      assert arithmetic.overscan_end_line == folded.overscan_end_line
    end

    test "includes gutter and indent guide models built from current-frame data" do
      state = gui_state(content: "def a do\n  :ok\nend")
      {[wf], _cursor, _state} = build_content(state)

      assert wf.window_model.gutter.window_id == state.workspace.windows.active
      assert wf.window_model.gutter.entries != []
      assert wf.window_model.indent_guides.window_id == state.workspace.windows.active
    end
  end

  # An idle frame either sends no semantic update or retains the diagnostic layer.
  defp retained_diagnostics?(nil), do: true
  defp retained_diagnostics?(semantics), do: semantics.diagnostics == :retain

  defp assert_guide_source(model, buffer) do
    viewport = model.geometry.viewport
    source = BufferProcess.lines(buffer, viewport.top, viewport.rows)
    {guides, levels} = Minga.Core.IndentGuide.compute_with_levels(source, 2, 0)
    assert model.indent_guides.line_indent_levels == levels
    assert model.indent_guides.guide_cols == Enum.map(guides, & &1.col)
  end

  # Hydrates a resident store for `lines`, wrapped or not, with a keyword span over the first three bytes of each line.
  # Returns each row's content hash and row in document order.
  defp hydrated_rows_with_keywords(lines, wrap?) do
    content = Enum.join(lines, "\n")
    state = gui_state(rows: 12, cols: 40, content: content)
    buffer = state.workspace.buffers.active
    assert {:ok, ^wrap?} = BufferProcess.set_option(buffer, :wrap, wrap?)
    {_version, sequence} = BufferProcess.sync_revision(buffer)

    {spans, _offset} =
      Enum.map_reduce(lines, 0, fn line, offset ->
        {HighlightSpan.new(offset, offset + min(3, byte_size(line)), 0),
         offset + byte_size(line) + 1}
      end)

    highlight =
      state.appearance.theme
      |> Highlight.from_theme()
      |> Highlight.put_names(["keyword"])
      |> Minga.Test.HighlightFixture.put_lines(
        Minga.Test.LineSpansEncoder.encode(
          Enum.reject(spans, &(&1.start_byte == &1.end_byte)),
          content
        ),
        sequence
      )

    state = %{
      state
      | parser:
          MingaEditor.State.Parser.accept_highlighting(
            state.parser,
            Highlighting.set_highlights(%Highlighting{}, %{buffer => highlight})
          )
    }

    {_arming, _, state} = build_content(state)
    {[hydrated], _, input} = build_content(state)
    assert {:resident, _rows} = hydrated.window_model.row_store_mode

    MingaEditor.State.Windows.active_struct(input.windows).render_cache.resident_build.store
    |> ResidentStore.entries()
    |> Enum.map(&{&1.content_hash, &1.payload})
  end

  defp resident_row_ids(%Input{windows: windows}) do
    window = MingaEditor.State.Windows.active_struct(windows)

    window.render_cache.resident_build.store
    |> ResidentStore.entries()
    |> Enum.map(& &1.id)
  end
end
