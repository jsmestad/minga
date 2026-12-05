defmodule MingaEditor.RenderModel.Window.Builder do
  @moduledoc """
  Builds a `RenderWindow` from the same data the Content stage uses.

  Called during `build_window_content/2` when the frontend has GUI
  capabilities. Captures the pre-resolved semantic data that the GUI
  needs, without duplicating the draw logic.

  The builder reads from:
  - `WindowScroll` (viewport, lines, cursor, fold map, visible_line_map)
  - `Context.t()` (visual selection, search matches, highlight, decorations)
  - Buffer diagnostics (for inline ranges)

  All positions are converted to display coordinates (relative to the
  window's content rect, with fold/wrap adjustments applied).
  """

  alias Minga.Buffer
  alias Minga.Buffer.RendererConsume
  alias Minga.Buffer.ReviewDamage
  alias Minga.Config
  alias Minga.Core.Decorations
  alias Minga.Core.Decorations.BlockDecoration
  alias Minga.Core.Decorations.FoldRegion
  alias Minga.Core.Decorations.HighlightRange
  alias Minga.Core.HlTodo
  alias Minga.Core.IndentGuide
  alias Minga.Core.Unicode
  alias Minga.Core.WrapMap
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Editing
  alias MingaEditor.Agent.TaskReview.SourceProjection
  alias MingaEditor.DisplayMap
  alias MingaEditor.FoldMap
  alias MingaEditor.HoverPopup
  alias MingaEditor.Layout
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.RowLayout
  alias MingaEditor.RenderModel.Window.SourceOffsetMap
  alias MingaEditor.RenderPipeline.Scroll.WindowScroll
  alias MingaEditor.RenderPipeline.ContentHelpers
  alias MingaEditor.Renderer.Composition
  alias MingaEditor.Renderer.Context
  alias MingaEditor.Renderer.RenderWindow, as: RendererWindow
  alias Minga.RenderModel.Window, as: RenderWindow
  alias Minga.RenderModel.Window.ContentDigest
  alias MingaEditor.RenderModel.Window.BuildResult
  alias MingaEditor.RenderModel.Window.FoldSummary
  alias MingaEditor.RenderModel.Window.ParallelRows
  alias MingaEditor.RenderModel.Window.ResidentBuild
  alias MingaEditor.RenderModel.Window.ResidentSemanticState
  alias MingaEditor.Renderer.SearchHighlight
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.Renderer.WrapLayout
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.RenderModel.Window.WindowDiagnostics
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias Minga.RenderModel.Window.Annotation
  alias Minga.RenderModel.Window.Cursorline
  alias Minga.RenderModel.Window.DiagnosticRange
  alias Minga.RenderModel.Window.DocumentHighlight
  alias Minga.RenderModel.Window.Gutter
  alias Minga.RenderModel.Window.Gutter.Authorship
  alias Minga.RenderModel.Window.Gutter.ResidentRows
  alias Minga.RenderModel.Window.GutterEntry
  alias Minga.RenderModel.Window.GutterMetrics
  alias Minga.RenderModel.Window.HitRegion
  alias Minga.RenderModel.Window.IndentGuides
  alias Minga.RenderModel.Window.LineIdentity
  alias Minga.RenderModel.Window.PaneGeometry
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowSlotAllocator
  alias Minga.RenderModel.Window.RowSlotExhaustedError
  alias Minga.RenderModel.Window.SearchMatch
  alias Minga.RenderModel.Window.Selection
  alias Minga.RenderModel.Window.Span
  alias Minga.RenderModel.Window.Viewport, as: RenderViewport
  alias MingaEditor.Renderer.Gutter, as: EditorGutter
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Viewport
  alias MingaEditor.WindowTree
  alias MingaEditor.UI.Highlight
  alias MingaEditor.UI.FontRegistry

  @type state :: EditorState.t() | MingaEditor.RenderPipeline.Input.t()
  @typep visual_row_entry :: VisualRow.t()
  @type build_stats :: BuildResult.t()

  # Threaded through the visual-entry builders to drive upstream row reuse
  # (#2287). `prev` is the previous frame's per-visual-row retained-row map;
  # `prev_wrap` is the previous frame's per-logical-line wrapped-line cache;
  # `compose_fp` is a cheap fingerprint of the composition-relevant context
  # shared by every row.
  @typep retain_ctx :: %{
           prev: %{optional(non_neg_integer()) => {non_neg_integer(), Row.t()}},
           prev_wrap: %{optional(non_neg_integer()) => {non_neg_integer(), [visual_row_entry()]}},
           compose_fp: non_neg_integer(),
           compose_base_fp: non_neg_integer(),
           line_identity: LineIdentity.t() | nil,
           decoration_slots: %{optional(term()) => Row.row_slot()}
         }

  @typep folded_source :: {String.t(), non_neg_integer(), [Highlight.styled_segment()] | nil}

  @typep folded_source_ctx :: %{
           source: (non_neg_integer() -> {String.t(), non_neg_integer()}),
           closer_source: closer_lookup(),
           highlighted_by_line: %{non_neg_integer() => folded_source()}
         }

  # The closing line, with its text, of the window fold a header at a line hides `hidden` lines from, or nil when the
  # frame holds no such line.
  @typep closer_lookup :: (non_neg_integer(), pos_integer() -> closer_source() | nil)

  @doc """
  Builds a `RenderWindow` for one editor window.

  Called from the Content stage with the same `WindowScroll` and
  `Context` that drive the draw-based rendering.
  """
  @spec build(state(), WindowScroll.t(), Context.t(), FontRegistry.t(), keyword()) ::
          {RenderWindow.t(), FontRegistry.t()}
  def build(state, scroll, ctx, font_registry, opts \\ []) do
    {window, _stats, font_registry} = build_with_stats(state, scroll, ctx, font_registry, opts)
    {window, font_registry}
  end

  @doc """
  Builds a `RenderWindow` and reports retained-row statistics (#2287).

  Identical output to `build/4` but also returns how many rows were freshly
  rasterized and the retained-row map to carry into the next frame. Pass the
  previous frame's retained rows via the `:retained_rows` option so unchanged
  rows are reused verbatim instead of being recomposed.
  """
  @spec build_with_stats(state(), WindowScroll.t(), Context.t(), FontRegistry.t(), keyword()) ::
          {RenderWindow.t(), build_stats(), FontRegistry.t()}
  def build_with_stats(state, scroll, ctx, %FontRegistry{} = font_registry, opts \\ []) do
    %WindowScroll{
      is_active: is_active,
      viewport: viewport,
      cursor_line: cursor_line,
      cursor_byte_col: cursor_byte_col,
      cursor_col: cursor_col,
      first_line: first_line,
      snapshot: snapshot,
      window: window,
      win_layout: win_layout,
      visible_line_map: visible_line_map,
      wrap_on: wrap_on
    } = scroll

    win_id = scroll.window.id

    visible_row_count = Viewport.content_rows(viewport)
    content_kind = Keyword.get(opts, :content_kind, :buffer)
    rect = win_layout.content
    {content_row, _content_col, _content_width, _content_height} = rect

    {decoration_slots, row_slot_allocator} =
      allocate_decoration_slots(
        Keyword.get(opts, :row_slot_allocator, RowSlotAllocator.new()),
        scroll.content_epoch,
        scroll.line_identity,
        visible_line_map
      )

    retain_ctx =
      retain_ctx(
        composition_base_fingerprint(ctx, wrap_on, snapshot.options, scroll.full_residence),
        ctx,
        Keyword.get(opts, :retained_rows, %{}),
        Keyword.get(opts, :retained_wrap_lines, %{}),
        scroll.line_identity,
        decoration_slots
      )

    # Build visual rows from the same data the draw path uses. Unchanged rows
    # are reused from the retained-row cache (no recompose) when their cheap
    # input fingerprint matches; only composed rows count as rasterized (#2287).
    #
    # Full residence composes only the dirty logical line groups. The treap
    # retains untouched visual rows and indexes both coordinate systems.
    materialize? = scroll.full_residence and full_window_snapshot?(state, win_id)

    {all_visual_entries, resident_result, mixed_builds, font_registry} =
      build_window_entries(materialize?, scroll, ctx, retain_ctx, opts, font_registry)

    include_forward? = not wrap_on and is_nil(visible_line_map)

    {scroll, viewport, visible_row_start_index} = presentation_anchor(scroll, resident_result)
    payload_overscan_before = max(scroll.visible_row_start_index - viewport.visual_row_offset, 0)

    resident_context_start = resident_field(resident_result, :context_start, 0)

    local_visible_start = max(visible_row_start_index - resident_context_start, 0)

    visual_entries =
      trim_visual_entries(all_visual_entries, local_visible_start, visible_row_count)

    resident_entries =
      retained_presentation_entries(
        resident_result,
        all_visual_entries,
        local_visible_start,
        visible_row_count,
        payload_overscan_before,
        include_forward?
      )

    authorship_entries =
      authorship_presentation_entries(
        include_forward?,
        resident_result,
        resident_entries,
        all_visual_entries,
        local_visible_start,
        visible_row_count,
        payload_overscan_before
      )

    {new_retained, rasterized, content_digest, resident_build_state, resident_rows_spliced} =
      resolve_retained_and_digest(resident_result, resident_entries, retain_ctx)

    new_retained_wrap = retained_window_wrap_lines(scroll, all_visual_entries)

    presentation_rows = Enum.map(resident_entries, & &1.row)
    committed_rows = Enum.map(visual_entries, & &1.row)
    wrapped_coordinates? = wrapped_coordinates?(scroll)
    row_store_mode = row_store_mode(resident_build_state)

    resident_cursor =
      resident_cursor(
        resident_build_state,
        wrapped_coordinates?,
        {cursor_line, cursor_byte_col},
        fn -> Decorations.buf_col_to_display_col(ctx.decorations, cursor_line, cursor_col) end
      )

    aperture =
      horizontal_aperture(
        scroll,
        resident_build_state,
        content_kind,
        state.intent.frame.capabilities
      )

    scroll = follow_resident_column(scroll, resident_cursor, aperture)
    viewport = scroll.viewport

    # The committed viewport names the source line at its top. Row arithmetic for an unwrapped resident window
    # needs the top as a rank, which differs from that line once a fold is closed above it.
    row_viewport =
      row_viewport(viewport, resident_result, wrapped_coordinates?, visible_row_start_index)

    {display_cursor_row, display_cursor_col, cursor_on_screen?} =
      case resident_cursor do
        {index, col} ->
          row = resident_visible_rank(resident_build_state, index) - visible_row_start_index
          {max(row, 0), col, row >= 0 and row < visible_row_count}

        nil ->
          compute_display_cursor(
            scroll,
            row_viewport,
            ctx.decorations,
            visual_entries,
            visible_row_count,
            wrapped_coordinates?
          )
      end

    cursor_shape = active_cursor_shape(state, is_active)
    cursor_eligible = cursor_eligible?(state, is_active)

    display_cursor_col =
      adjust_cursor_col_for_shape(
        display_cursor_row,
        display_cursor_col,
        cursor_shape,
        committed_rows
      )

    # Hide the editor cursor when the minibuffer has focus (command, search,
    # eval, search_prompt modes). The native SwiftUI minibuffer shows its
    # own cursor; having two cursors visible is confusing. Also hide it when the
    # cursor has scrolled off-viewport (#2684).
    {cursor_visible, retain_cursor_source?} =
      cursor_presentation_visibility(
        cursor_eligible,
        cursor_on_screen?,
        display_cursor_col,
        ctx.content_w,
        scroll,
        row_store_mode,
        content_kind
      )

    raw_selection =
      ContentHelpers.visual_selection_bounds(state, {cursor_line, scroll.cursor_byte_col})

    selection_source =
      selection_coordinates(raw_selection, ctx.visual_selection, wrapped_coordinates?)

    # Selection in display coordinates
    selection =
      build_selection(
        selection_source,
        viewport,
        visible_row_count,
        visual_entries,
        wrapped_coordinates?
      )

    {absolute_cursor_row, absolute_cursor_col} =
      resident_cursor ||
        {resident_cursor_rank(resident_build_state, cursor_line),
         Decorations.buf_col_to_display_col(ctx.decorations, cursor_line, cursor_col)}

    accessibility_selection_ranges = accessibility_selection_ranges(raw_selection, visual_entries)

    accessibility_cursor =
      accessibility_cursor(
        retain_cursor_source?,
        {display_cursor_row, display_cursor_col},
        {cursor_line, scroll.cursor_byte_col},
        Enum.find(visual_entries, &(&1.display_row == display_cursor_row))
      )

    # Search matches in display coordinates
    viewport_bottom = viewport.top + visible_row_count

    search_matches =
      build_search_matches(
        ctx.search_matches,
        ctx.confirm_match,
        viewport,
        viewport_bottom,
        visual_entries,
        wrapped_coordinates?
      )

    # Diagnostic inline ranges in display coordinates
    diagnostic_ranges =
      build_diagnostic_ranges(
        ctx.diagnostics,
        viewport,
        visible_row_count,
        visual_entries,
        wrapped_coordinates?,
        diagnostic_source(scroll),
        first_line,
        resident_build_state
      )

    doc_highlights =
      build_window_highlights(
        state,
        scroll,
        row_store_mode,
        viewport_bottom,
        visual_entries,
        wrapped_coordinates?
      )

    # Line annotations in display coordinates
    annotations =
      build_annotations(
        ctx.decorations,
        viewport.top,
        viewport_bottom,
        visual_entries,
        wrapped_coordinates?
      )

    geometry = build_geometry(state, scroll, content_kind, row_store_mode)

    horizontal_pan_limit = horizontal_pan_limit(visual_entries, aperture)

    text_rows = text_presentation_rows(resident_build_state, resident_entries)

    text_store_identity =
      text_store_identity(row_store_mode, visible_row_start_index, resident_entries)

    text_identity =
      {
        snapshot.version,
        retain_ctx.compose_fp,
        content_digest,
        window.fold_map,
        ctx.content_w,
        ctx.wrap_on,
        Minga.Core.WidthOracle.fingerprint(ctx.width_oracle),
        scroll.content_epoch,
        rect,
        viewport.top,
        viewport.left,
        viewport.visual_row_offset,
        text_store_identity
      }

    text_identity =
      scroll_text_identity(
        state,
        scroll,
        resident_build_state,
        new_retained_wrap,
        mixed_builds,
        text_identity,
        window.authoritative_scroll_seq
      )

    {:buffer, buffer} = window.content

    text_presentation =
      TextPresentation.retain(
        RendererWindow.text_presentation(window),
        win_id,
        buffer,
        snapshot.version,
        text_identity,
        text_rows,
        if(is_integer(state.frame_seq),
          do: state.frame_seq + 1,
          else: System.unique_integer([:positive, :monotonic])
        )
      )

    {resident_semantic_state, resident_semantics} =
      build_resident_semantics(
        Keyword.get(opts, :resident_semantic_state),
        resident_build_state,
        resident_result,
        %{
          window_id: win_id,
          content_epoch: scroll.content_epoch,
          keyframe?: materialize?,
          cursor_eligible: cursor_eligible,
          cursor_row: absolute_cursor_row,
          cursor_col: absolute_cursor_col,
          cursorline_bg: ctx.cursorline_bg,
          selection: if(wrapped_coordinates?, do: raw_selection, else: ctx.visual_selection),
          wrapped?: wrapped_coordinates?,
          diagnostics_snapshot: WindowDiagnostics.snapshot(ctx.diagnostics),
          annotations_revision: ctx.decorations.annotation_version,
          decorations: ctx.decorations,
          tab_width: ctx.tab_width,
          guides_enabled?: indent_guides_enabled?()
        }
      )

    render_window = %RenderWindow{
      window_id: win_id,
      text_presentation_id: text_presentation.presentation_id,
      content_kind: content_kind,
      accessibility_label: accessibility_label(snapshot),
      file_identity: file_identity(state, buffer, scroll, win_id),
      review_source:
        TaskReviewWorkflow.source_header(state.workspace.review_source, win_id, buffer, snapshot),
      review_frame:
        review_frame(win_layout, Map.get(state.workspace.review_frames, win_id), is_active),
      accessibility_generation: window.accessibility_generation,
      accessibility_cursor: accessibility_cursor,
      accessibility_selection_ranges: accessibility_selection_ranges,
      rect: rect,
      rows: presentation_rows,
      cursor_row: display_cursor_row,
      cursor_col: display_cursor_col,
      cursor_shape: cursor_shape,
      cursor_visible: cursor_visible,
      scroll_left: viewport.left,
      selection: selection,
      search_matches: search_matches,
      diagnostic_ranges: diagnostic_ranges,
      document_highlights: doc_highlights,
      annotations: annotations,
      gutter:
        build_gutter(
          scroll,
          ctx,
          content_kind,
          resident_entries,
          row_store_mode,
          state.frame_seq,
          authorship_entries,
          review_marks(
            state.workspace.review_projection,
            scroll,
            ctx,
            row_store_mode,
            {resident_entries, retain_ctx}
          )
        ),
      cursorline:
        build_cursorline(content_row, display_cursor_row, is_active, cursor_on_screen?, ctx),
      indent_guides: build_indent_guides(scroll, ctx, content_kind, visual_entries),
      geometry: geometry,
      content_epoch: scroll.content_epoch,
      full_refresh: scroll.full_refresh,
      scroll_seq: scroll.scroll_seq,
      horizontal_pan_ack: window.horizontal_pan_ack,
      horizontal_pan_limit: horizontal_pan_limit,
      # Non-wrapped, non-folded windows emit consecutive :normal buffer lines, so
      # ScrollPresentation can derive the resident line range arithmetically.
      contiguous_rows: is_nil(visible_line_map) and not wrap_on,
      wrapped: scroll.wrap_on,
      # Set only on the residence path; the GUI adapter gates the content
      # frame-emit on it instead of hashing the full rows list (#2658).
      content_digest: content_digest,
      row_delta: resident_field(resident_result, :row_delta, nil),
      row_store_mode: row_store_mode,
      hidden_ranges: hidden_ranges(resident_build_state, wrapped_coordinates?),
      resident_semantics: resident_semantics
    }

    {render_window,
     %BuildResult{
       rasterized: rasterized,
       retained_rows: new_retained,
       retained_wrap_lines: new_retained_wrap,
       resident_build: resident_build_state,
       resident_semantic_state: resident_semantic_state,
       resident_rows_spliced: resident_rows_spliced,
       row_slot_allocator: row_slot_allocator,
       text_presentation: text_presentation
     }, font_registry}
  end

  defp build_window_entries(
         materialize?,
         %{full_residence: true} = scroll,
         ctx,
         retain_ctx,
         opts,
         registry
       ) do
    {entries, result, registry} =
      build_resident_entries(
        scroll,
        scroll.lines,
        scroll.first_line,
        ctx,
        scroll.snapshot,
        retain_ctx,
        Keyword.put(opts, :keyframe?, materialize?),
        registry
      )

    {entries, result, %{}, registry}
  end

  defp build_window_entries(
         _materialize?,
         %WindowScroll{wrap_on: true, visible_line_map: %DisplayMap{} = page} = scroll,
         ctx,
         retain_ctx,
         _opts,
         registry
       ) do
    {:buffer, buffer} = scroll.window.content

    {_, builds} =
      TextPresentation.matching_mixed_wrap(
        RendererWindow.text_presentation(scroll.window),
        buffer,
        scroll.snapshot.version,
        page.wrap_basis
      )

    source = fn line ->
      {text, offset, _, _, _} = DisplayMap.source(page, line)
      {text, offset}
    end

    # A page measures only the lines that show, so a fold's closing line is always one fetched for its header.
    closer_source = fn line, hidden ->
      case DisplayMap.closing_line(line, hidden, scroll.snapshot.line_count) do
        nil -> nil
        closing -> fetched_closer({}, 0, closing, ctx.fold_closers)
      end
    end

    builds = Map.take(builds, Map.keys(page.sources))

    {entries, builds, registry} =
      build_folded_entries(
        page.entries,
        {source, closer_source},
        page,
        ctx,
        retain_ctx,
        registry,
        builds
      )

    {entries, nil, builds, registry}
  end

  defp build_window_entries(_materialize?, scroll, ctx, retain_ctx, _opts, registry) do
    {entries, registry} =
      build_visual_entries(
        scroll.lines,
        scroll.first_line,
        scroll.visible_line_map,
        scroll.wrap_on,
        ctx,
        scroll.snapshot,
        retain_ctx,
        registry
      )

    {entries, nil, %{}, registry}
  end

  defp resident_field(nil, _key, default), do: default
  defp resident_field(result, key, _default), do: Map.fetch!(result, key)

  defp retained_window_wrap_lines(
         %WindowScroll{full_residence: false, visible_line_map: nil} = scroll,
         entries
       ),
       do: retained_wrap_lines(entries, wrapped_coordinates?(scroll))

  defp retained_window_wrap_lines(%WindowScroll{}, _entries), do: %{}

  defp retained_presentation_entries(
         nil,
         entries,
         first,
         count,
         overscan,
         include_forward?
       ),
       do: presentation_visual_entries(entries, first, count, overscan, include_forward?)

  defp retained_presentation_entries(
         result,
         _entries,
         _first,
         _count,
         _overscan,
         _include_forward?
       ),
       do: result.payloads

  @spec review_frame(map(), TaskReviewWorkflow.frame_labels() | nil, boolean()) ::
          RenderWindow.review_frame() | nil
  defp review_frame(%{review_frame: true}, {title, footer, keys}, focused),
    do: %{title: title, footer: footer, keys: keys, focused: focused}

  defp review_frame(_layout, _labels, _focused), do: nil

  @spec authorship_presentation_entries(
          boolean(),
          map() | nil,
          [visual_row_entry()],
          [visual_row_entry()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: [visual_row_entry()]
  defp authorship_presentation_entries(
         true,
         nil,
         _resident_entries,
         all_entries,
         visible_start,
         visible_count,
         overscan_before
       ),
       do:
         presentation_visual_entries(
           all_entries,
           visible_start,
           visible_count,
           overscan_before,
           false
         )

  defp authorship_presentation_entries(
         _include_forward?,
         _resident_result,
         resident_entries,
         _all_entries,
         _visible_start,
         _visible_count,
         _overscan_before
       ),
       do: resident_entries

  defp wrapped_coordinates?(%WindowScroll{wrap_on: true, visible_line_map: nil}), do: true

  defp wrapped_coordinates?(%WindowScroll{wrap_on: true, visible_line_map: %DisplayMap{}}),
    do: true

  defp wrapped_coordinates?(%WindowScroll{}), do: false

  @spec build_resident_semantics(
          ResidentSemanticState.t() | nil,
          ResidentBuild.t() | nil,
          map() | nil,
          map()
        ) ::
          {ResidentSemanticState.t() | nil, Minga.RenderModel.Window.ResidentSemantics.t() | nil}
  defp build_resident_semantics(_previous, nil, _result, _input), do: {nil, nil}

  defp build_resident_semantics(previous, %ResidentBuild{} = resident, result, input) do
    ResidentSemanticState.build(
      previous,
      Map.merge(input, %{resident_build: resident, resident_result: result})
    )
  end

  @spec file_identity(state(), pid(), WindowScroll.t(), non_neg_integer()) ::
          RenderWindow.file_identity() | nil
  # Review has its own semantic heading, not a focused file identity.
  defp file_identity(%{workspace: %{task_review: %{window_id: id}}}, _buffer, _scroll, id),
    do: nil

  defp file_identity(state, buffer, scroll, _id) do
    case state.workspace.file_identities[buffer] do
      %{basename: basename, directory: directory, qualifier: qualifier} ->
        %{
          basename: basename,
          directory: directory,
          qualifier: qualifier,
          focused: scroll.is_active,
          modified: scroll.snapshot.dirty,
          label_visible: Map.has_key?(scroll.win_layout, :file_label)
        }

      nil ->
        nil
    end
  end

  @spec accessibility_label(Minga.Buffer.RenderSnapshot.t()) :: String.t()
  defp accessibility_label(%{name: name, read_only: read_only}) when is_binary(name) do
    append_read_only_label(name, read_only)
  end

  defp accessibility_label(%{file_path: path, read_only: read_only}) when is_binary(path) do
    append_read_only_label(Path.basename(path), read_only)
  end

  defp accessibility_label(_snapshot), do: "[no file]"

  @spec append_read_only_label(String.t(), boolean()) :: String.t()
  defp append_read_only_label(label, true), do: label <> " [RO]"
  defp append_read_only_label(label, false), do: label

  @spec full_window_snapshot?(map(), non_neg_integer()) :: boolean()
  defp full_window_snapshot?(state, window_id) do
    base = Map.get(state, :base_frame_seq)
    adapter = state.caches.adapter_gui_caches

    base == 0 or state.intent.frame.force_keyframe? or
      MapSet.member?(adapter.pending_window_delta_ids, window_id) or
      (is_integer(base) and not Map.has_key?(adapter.last_window_content_epochs, window_id))
  end

  # The cursor's store index and display column in a resident store. A wrapped line's caret row is found from its
  # byte. An unwrapped line shows on the row that carries its count, which virtual rows above it and the rows of
  # lines before it move away from its line number, so its index comes from the store and not from the viewport's
  # line arithmetic. A line a closed fold hides shows on the fold's header.
  @spec resident_cursor(
          ResidentBuild.t() | nil,
          boolean(),
          {non_neg_integer(), non_neg_integer()},
          (-> non_neg_integer())
        ) :: {non_neg_integer(), non_neg_integer()} | nil
  defp resident_cursor(%ResidentBuild{store: store}, true, {line, byte}, _display_col),
    do: ResidentStore.source_position(store, line, byte, :start)

  defp resident_cursor(
         %ResidentBuild{store: store, layout: layout},
         false,
         {line, byte},
         display_col
       ) do
    shown_line = RowLayout.shown_line(layout, line)
    index = RowLayout.store_line_index(layout, shown_line)

    col =
      if shown_line == line do
        resident_caret_col(store, index, byte, display_col)
      else
        display_col.()
      end

    {index, col}
  end

  defp resident_cursor(nil, _wrapped?, _position, _display_col), do: nil

  @spec resident_caret_col(
          ResidentStore.t(),
          non_neg_integer(),
          non_neg_integer(),
          (-> non_neg_integer())
        ) :: non_neg_integer()
  defp resident_caret_col(store, index, byte, uncomposed_col) do
    case ResidentStore.payload_at(store, index) do
      {:ok, %VisualRow{source_offset_map: %{spans: [{:source, 0, _, 0, _}]}}} ->
        uncomposed_col.()

      {:ok, %VisualRow{} = entry} ->
        VisualRow.display_col_at_composed(entry, cursor_composed_utf16(entry, byte))

      :error ->
        uncomposed_col.()
    end
  end

  @spec follow_resident_column(
          WindowScroll.t(),
          {non_neg_integer(), non_neg_integer()} | nil,
          pos_integer() | nil
        ) :: WindowScroll.t()
  defp follow_resident_column(
         %WindowScroll{follow_resident_column?: true} = scroll,
         {_, col},
         width
       )
       when is_integer(width) do
    %{scroll | viewport: Viewport.follow_column(scroll.viewport, col, width)}
  end

  defp follow_resident_column(scroll, _cursor, _capabilities), do: scroll

  # ── Full-document residence incremental build (#2658) ──────────────────────

  @doc "Resolves the resident composition plan from the same context used by the builder."
  @spec plan_resident_build(WindowScroll.t(), Context.t()) :: ResidentBuild.plan() | :windowed
  def plan_resident_build(%WindowScroll{full_residence: false}, _ctx), do: :windowed

  def plan_resident_build(%WindowScroll{} = scroll, ctx) do
    window = scroll.window

    compose_base_fp =
      composition_base_fingerprint(ctx, scroll.wrap_on, scroll.snapshot.options, true)

    %{
      compose_fp: composition_fingerprint(compose_base_fp, ctx),
      compose_base_fp: compose_base_fp,
      highlight_pending?: highlight_pending?(ctx.highlight, scroll.snapshot),
      highlight_fp: highlight_content_fingerprint(ctx.highlight),
      palette_fp: fn -> highlight_palette_fingerprint(ctx.highlight) end,
      highlight_synced?: highlight_synced?(ctx.highlight, scroll.snapshot),
      reset?: scroll.full_refresh,
      hydration_reason: RendererWindow.hydration_reason(window),
      edit_deltas: RendererWindow.pending_edit_deltas(window),
      line_count: scroll.snapshot.line_count
    }
    |> with_layout(scroll)
    |> then(&ResidentBuild.plan(RendererWindow.resident_build(window), &1))
  end

  # An unwrapped resident store is laid out from the frame's row layout, the one the scroll stage admitted, anchored
  # and clamped the window with. A wrapped store has one row group per line and no layout.
  @spec with_layout(map(), WindowScroll.t()) :: map()
  defp with_layout(inputs, %WindowScroll{wrap_on: false, row_layout: %RowLayout{} = layout}),
    do: Map.put(inputs, :layout, layout)

  defp with_layout(inputs, %WindowScroll{wrap_on: true}), do: inputs

  defp with_layout(_inputs, %WindowScroll{}),
    do: raise(ArgumentError, "an unwrapped resident window needs the frame's row layout")

  # The frame's row layout of a window, for its gutter: a wrapped window shows one group per line.
  @spec frame_layout(WindowScroll.t()) :: RowLayout.t()
  defp frame_layout(%WindowScroll{wrap_on: false, row_layout: %RowLayout{} = layout}), do: layout
  defp frame_layout(%WindowScroll{}), do: RowLayout.none()

  # Hydration and splices compose with the same wrapped or sequential line
  # path. Presentation only reads the resulting viewport-sized context.
  @spec build_resident_entries(
          WindowScroll.t(),
          [String.t()],
          non_neg_integer(),
          Context.t(),
          map(),
          retain_ctx(),
          keyword(),
          FontRegistry.t()
        ) :: {[visual_row_entry()], map(), FontRegistry.t()}
  defp build_resident_entries(
         scroll,
         lines,
         first_line,
         ctx,
         snapshot,
         retain_ctx,
         opts,
         font_registry
       ) do
    layout = frame_layout(scroll)

    inputs = %{
      source: resident_source(first_line, lines, snapshot.line_count, scroll.extra_sources),
      line_count: snapshot.line_count,
      compose_fp: retain_ctx.compose_fp,
      compose_base_fp: retain_ctx.compose_base_fp,
      highlight_pending?: highlight_pending?(ctx.highlight, snapshot),
      highlight_fp: highlight_content_fingerprint(ctx.highlight),
      palette_fp: fn -> highlight_palette_fingerprint(ctx.highlight) end,
      highlight_cursor: highlight_cursor(ctx.highlight),
      highlight_synced?: highlight_synced?(ctx.highlight, snapshot),
      candidate_hashes: fn cursor ->
        Minga.Telemetry.span_with_stop_metadata(
          [:minga, :render, :stage],
          %{stage: :restyle_candidates},
          fn ->
            hashes =
              resident_candidate_hashes(lines, scroll.wrap_on, ctx, snapshot, retain_ctx, cursor)

            {hashes, %{count: length(hashes)}}
          end
        )
      end,
      reset?: scroll.full_refresh,
      hydration_reason: Keyword.get(opts, :hydration_reason),
      keyframe?: Keyword.get(opts, :keyframe?, false),
      retained_rows: retain_ctx.prev,
      edit_deltas: Keyword.get(opts, :edit_deltas, []),
      font_registry: font_registry,
      build_all: fn registry ->
        # Hydration is the one path where BufferPrefetch explicitly supplied the
        # whole bounded line range. No retained Document is sliced here.
        build_all_resident_entries(
          layout,
          lines,
          first_line,
          scroll.wrap_on,
          ctx,
          snapshot,
          retain_ctx,
          registry
        )
      end,
      build_dirty: fn dirty, registry ->
        build_dirty_entries(
          dirty,
          [{first_line, snapshot.first_line_byte_offset, lines} | scroll.extra_sources],
          {scroll.wrap_on, layout},
          ctx,
          snapshot,
          retain_ctx,
          registry
        )
      end
    }

    inputs = with_layout(inputs, scroll)

    plan =
      Keyword.get_lazy(opts, :resident_plan, fn ->
        ResidentBuild.plan(Keyword.get(opts, :resident_build), inputs)
      end)

    inputs = Map.put(inputs, :plan, plan)

    {state, result, font_registry} =
      ResidentBuild.run(Keyword.get(opts, :resident_build), inputs)

    {visible_start, anchor} = resident_anchor(state.store, scroll)
    context_before = 8
    context_start = max(visible_start - context_before, 0)
    context_count = Viewport.content_rows(scroll.viewport) + context_before * 2
    context_payloads = shown_payloads(state.store, scroll, context_start, context_count)

    {context_payloads,
     Map.merge(result, %{
       state: state,
       context_start: context_start,
       visible_start: visible_start,
       anchor: anchor
     }), font_registry}
  end

  # The rows that show at visible ranks `start..start + count - 1`, in order. An unwrapped store skips the rows its
  # closed folds hide; a wrapped store shows every row it holds, so its ranks are its store indices.
  @spec shown_payloads(ResidentStore.t(), WindowScroll.t(), non_neg_integer(), non_neg_integer()) ::
          [visual_row_entry()]
  defp shown_payloads(store, %WindowScroll{wrap_on: false, row_layout: layout}, start, count) do
    layout
    |> RowLayout.store_runs(start, count)
    |> Enum.flat_map(fn {first, run} -> ResidentStore.payload_range(store, first, run) end)
  end

  defp shown_payloads(store, %WindowScroll{}, start, count),
    do: ResidentStore.payload_range(store, start, count)

  defp resident_anchor(%ResidentStore{size: 0}, _scroll), do: {0, {0, 0}}

  # An unwrapped viewport names a visible line and a row of its display group; the frame's layout turns that into the
  # visible rank of the top row, clamped by the rows that show. The anchor a frontend is told is that row's place in
  # its store group, read from the store at the row's store index. The row after a closed fold's last line can sit in
  # the group of that hidden line; the anchor then names the hidden line, and the row it names still shows.
  defp resident_anchor(store, %WindowScroll{wrap_on: false, viewport: viewport} = scroll) do
    layout = scroll.row_layout
    last = max(RowLayout.total_rows(layout) - 1, 0)
    rank = min(RowLayout.top_rank(layout, viewport, scroll.window.fold_map), last)
    {rank, ResidentStore.anchor_at(store, RowLayout.store_index(layout, rank))}
  end

  # A wrapped viewport names a source line and a row within it. The scroll stage already stopped a followed cursor with
  # the last row on the bottom row, and a scroll at the first row of the last line of text at the top
  # (`Viewport.last_scroll_top/3`); a top that following the cursor left further down still names a row of the store.
  defp resident_anchor(store, %WindowScroll{wrap_on: true, viewport: viewport}) do
    line = min(viewport.top, ResidentStore.line_count(store) - 1)
    {first, count} = ResidentStore.line_extent(store, line)
    last = max(ResidentStore.size(store) - 1, 0)
    rank = min(first + min(viewport.visual_row_offset, count - 1), last)
    {rank, ResidentStore.anchor_at(store, rank)}
  end

  @spec row_viewport(Viewport.t(), map() | nil, boolean(), non_neg_integer()) :: Viewport.t()
  defp row_viewport(viewport, nil, _wrapped?, _visible_start), do: viewport
  defp row_viewport(viewport, _result, true, _visible_start), do: viewport

  defp row_viewport(viewport, _result, false, visible_start),
    do: Viewport.put_top(viewport, visible_start)

  # The store index of the row the cursor's line shows on: the row that carries the count of the line that shows it.
  # A line inside a closed fold shows on the fold's header, and rows above the line come before it.
  @spec resident_cursor_rank(ResidentBuild.t() | nil, non_neg_integer()) :: non_neg_integer()
  defp resident_cursor_rank(%ResidentBuild{store: store, layout: layout}, line),
    do: ResidentStore.count_row_rank(store, RowLayout.shown_line(layout, line)) || line

  defp resident_cursor_rank(nil, line), do: line

  # The visible rank of a resident row that shows, from its store index. A wrapped store hides no row.
  @spec resident_visible_rank(ResidentBuild.t(), non_neg_integer()) :: non_neg_integer()
  defp resident_visible_rank(%ResidentBuild{layout: layout}, index),
    do: RowLayout.visible_rank(layout, index)

  # The rows an unwrapped resident store hides, by store index. Every other window hides none.
  @spec hidden_ranges(ResidentBuild.t() | nil, boolean()) :: [RowLayout.store_run()]
  defp hidden_ranges(%ResidentBuild{layout: layout}, false), do: RowLayout.hidden_ranges(layout)
  defp hidden_ranges(_resident, _wrapped?), do: []

  # DisplayMap already selected the visible rows, including a partial source group at the top.
  defp presentation_anchor(%WindowScroll{visible_line_map: visible_line_map} = scroll, nil)
       when visible_line_map != nil,
       do: {scroll, scroll.viewport, 0}

  defp presentation_anchor(scroll, nil),
    do:
      {scroll, scroll.viewport,
       scroll.visible_row_start_index + scroll.viewport.visual_row_offset}

  defp presentation_anchor(scroll, %{visible_start: rank, anchor: {line, offset}}) do
    viewport = Viewport.put_top_visual(scroll.viewport, line, offset, offset + 1)

    {%{scroll | viewport: viewport}, viewport, rank}
  end

  defp scroll_text_identity(
         _state,
         %{wrap_on: true} = scroll,
         %ResidentBuild{},
         _groups,
         _mixed_builds,
         identity,
         authoritative_seq
       ) do
    basis =
      WrapLayout.basis(scroll.snapshot, scroll.content_w, scroll.width_oracle, scroll.cursor_line)

    {:wrapped_resident, basis, authoritative_seq, identity}
  end

  defp scroll_text_identity(
         _state,
         %{wrap_on: true, visible_line_map: %DisplayMap{wrap_basis: basis} = page},
         nil,
         _groups,
         builds,
         identity,
         _explicit_request
       )
       when is_tuple(basis) do
    TextPresentation.mixed_wrap_identity(page, builds, identity)
  end

  defp scroll_text_identity(
         state,
         %{wrap_on: true, visible_line_map: nil} = scroll,
         nil,
         groups,
         _mixed_builds,
         identity,
         _authoritative_seq
       )
       when map_size(groups) > 0 do
    if scroll.is_active and SearchHighlight.substitute_preview?(state) do
      identity
    else
      basis =
        WrapLayout.basis(
          scroll.snapshot,
          scroll.content_w,
          scroll.width_oracle,
          scroll.cursor_line
        )

      counts =
        Map.new(groups, fn {_row_id, {_hash, [%VisualRow{buf_line: line} | _] = rows}} ->
          {line, length(rows)}
        end)

      {:wrapped_windowed, basis, counts, identity}
    end
  end

  defp scroll_text_identity(
         _state,
         _scroll,
         _resident,
         _groups,
         _builds,
         identity,
         _explicit_request
       ),
       do: identity

  @spec row_store_mode(ResidentBuild.t() | nil) :: :windowed | {:resident, non_neg_integer()}
  defp row_store_mode(%ResidentBuild{store: store}), do: {:resident, ResidentStore.size(store)}
  defp row_store_mode(nil), do: :windowed

  @spec resident_source(
          non_neg_integer(),
          [String.t()],
          non_neg_integer(),
          [Minga.Buffer.RenderSnapshot.extra_range()]
        ) :: ResidentBuild.source()
  defp resident_source(0, lines, count, extra_sources) do
    case length(lines) do
      ^count -> {:complete, lines}
      _ -> source_ranges(0, lines, extra_sources)
    end
  end

  defp resident_source(first, lines, _count, extra_sources),
    do: source_ranges(first, lines, extra_sources)

  defp source_ranges(first, lines, extra_sources) do
    extras =
      for {extra_first, _offset, extra_lines} <- extra_sources, do: {extra_first, extra_lines}

    {:ranges, [{first, lines} | extras]}
  end

  # A whole-document build. With no closed fold it is the sequential or wrapped build it always was. With closed
  # folds, every line, hidden or not, is built through the same per-line path a splice uses, so a fold's header and
  # the lines it hides come out the same in a full build and in a splice.
  # A full rebuild of at least this many unwrapped lines is built in parallel chunks (build_entries_in_parallel/6).
  @parallel_rebuild_min_lines 1024
  @parallel_rebuild_min_chunk 256

  defp build_all_resident_entries(
         layout,
         lines,
         first_line,
         wrapped?,
         ctx,
         snapshot,
         retain_ctx,
         registry
       ) do
    if RowLayout.uniform?(layout) do
      if length(lines) >= @parallel_rebuild_min_lines do
        build_entries_in_parallel(
          lines,
          first_line,
          wrapped?,
          ctx,
          snapshot,
          retain_ctx,
          registry
        )
      else
        build_visual_entries(
          lines,
          first_line,
          nil,
          wrapped?,
          ctx,
          snapshot,
          retain_ctx,
          registry
        )
      end
    else
      last_line = first_line + length(lines) - 1
      every_line = MapSet.new(first_line..last_line//1)

      {groups, registry} =
        build_dirty_entries(
          every_line,
          [{first_line, snapshot.first_line_byte_offset, lines}],
          {wrapped?, layout},
          ctx,
          snapshot,
          retain_ctx,
          registry
        )

      {Enum.flat_map(first_line..last_line//1, &Map.fetch!(groups, &1)), registry}
    end
  end

  # A full rebuild of a large document composes its lines in chunks on every scheduler (ParallelRows).
  # Each logical line composes and wraps alone from its text, highlight segments and buffer line.
  # So the chunks' rows are the rows one run gives.
  # Only the font registry carries from line to line.
  # A chunk that registers a new font family could number it differently, so then the document is built in one run.
  @spec build_entries_in_parallel(
          [String.t()],
          non_neg_integer(),
          boolean(),
          Context.t(),
          map(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {[visual_row_entry()], FontRegistry.t()}
  defp build_entries_in_parallel(lines, first_line, wrapped?, ctx, snapshot, retain_ctx, registry) do
    results =
      ParallelRows.map_chunks(
        lines,
        first_line,
        snapshot.first_line_byte_offset,
        @parallel_rebuild_min_chunk,
        fn {chunk, chunk_line, chunk_byte} ->
          build_visual_entries(
            chunk,
            chunk_line,
            nil,
            wrapped?,
            ctx,
            %{snapshot | first_line_byte_offset: chunk_byte},
            retain_ctx,
            registry
          )
        end
      )

    if Enum.all?(results, fn {_entries, chunk_registry} -> chunk_registry == registry end) do
      {Enum.flat_map(results, &elem(&1, 0)), registry}
    else
      build_visual_entries(lines, first_line, nil, wrapped?, ctx, snapshot, retain_ctx, registry)
    end
  end

  # Composes complete visual groups only for dirty logical lines. A closed window fold's header also reads its closing
  # line, from the sources or from the closing lines the frame fetched for it (`Context.fold_closers`).
  @spec build_dirty_entries(
          MapSet.t(non_neg_integer()),
          [Minga.Buffer.RenderSnapshot.extra_range()],
          {wrapped? :: boolean(), RowLayout.t()},
          Context.t(),
          map(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {%{non_neg_integer() => [visual_row_entry()]}, FontRegistry.t()}
  defp build_dirty_entries(
         dirty,
         sources,
         {wrapped?, layout},
         ctx,
         snapshot,
         retain_ctx,
         font_registry
       ) do
    wrap_opts = if wrapped?, do: wrap_options(ctx, snapshot.options), else: nil
    closers = header_closers(RowLayout.closing_lines(layout, dirty), sources, ctx.fold_closers)

    # Each source range is a separate run of the document, so byte offsets and highlight walks restart in it.
    Enum.reduce(sources, {%{}, font_registry}, fn {first_line, first_byte_off, lines}, acc ->
      last_line = first_line + length(lines) - 1
      in_range = Enum.filter(dirty, &(&1 >= first_line and &1 <= last_line))

      build_dirty_in_source(
        in_range,
        {first_line, first_byte_off, lines},
        {wrap_opts, layout, closers},
        ctx,
        retain_ctx,
        acc
      )
    end)
  end

  @typep closer_source :: {line :: non_neg_integer(), text :: String.t()}

  # Each header's closing line with its text, read from the sources or from the lines fetched for it. A header whose
  # closing line the frame holds nowhere is left out, and draws without a closer.
  @spec header_closers(
          %{non_neg_integer() => non_neg_integer()},
          [Minga.Buffer.RenderSnapshot.extra_range()],
          %{non_neg_integer() => String.t()}
        ) :: %{non_neg_integer() => closer_source()}
  defp header_closers(closing, _sources, _fetched) when map_size(closing) == 0, do: %{}

  defp header_closers(closing, sources, fetched) do
    wanted = closing |> Map.values() |> MapSet.new()
    last_wanted = Enum.max(wanted)

    texts =
      Enum.reduce(sources, fetched, fn {first_line, _offset, lines}, texts ->
        pick_lines(lines, first_line, {wanted, last_wanted}, texts)
      end)

    for {header, line} <- closing,
        {:ok, text} <- [Map.fetch(texts, line)],
        into: %{},
        do: {header, {line, text}}
  end

  defp pick_lines([], _line, _wanted, texts), do: texts
  defp pick_lines(_lines, line, {_set, last}, texts) when line > last, do: texts

  defp pick_lines([text | rest], line, {set, _last} = wanted, texts) do
    texts = if MapSet.member?(set, line), do: Map.put(texts, line, text), else: texts
    pick_lines(rest, line + 1, wanted, texts)
  end

  defp build_dirty_in_source([], _source, _layout, _ctx, _retain_ctx, acc), do: acc

  defp build_dirty_in_source(
         dirty,
         {first_line, first_byte_off, lines},
         group_layout,
         ctx,
         retain_ctx,
         acc
       ) do
    local_dirty = MapSet.new(dirty, &(&1 - first_line))
    offsets = dirty_line_offsets(lines, first_byte_off, local_dirty)
    masked = masked_highlight_by_index(ctx.highlight, first_line, offsets)

    Enum.reduce(dirty, acc, fn absolute_index, {acc, registry} ->
      local_index = absolute_index - first_line
      {line_text, line_byte_offset} = Map.fetch!(offsets, local_index)

      {entry, registry} =
        compose_dirty_group(
          absolute_index,
          line_text,
          Map.get(masked, local_index),
          line_byte_offset,
          group_layout,
          ctx,
          retain_ctx,
          registry
        )

      {Map.put(acc, absolute_index, entry), registry}
    end)
  end

  # An unwrapped line's rows in its store group (`RowLayout.store_wire_group/2`): the leading run for line 0, its own
  # row or fold header, the virtual lines below it, and the virtual lines above the next line. A line a closed fold
  # hides has its group too. Virtual rows are built from the layout, the same value the scroll stage counted, never
  # from the content stage's decorations.
  defp compose_dirty_group(
         line,
         text,
         segments,
         offset,
         {nil, layout, closers},
         ctx,
         retain_ctx,
         registry
       ) do
    {leading, head, below, next} = RowLayout.store_wire_group(layout, line)

    {head_entry, registry} =
      compose_head_entry(
        head,
        {line, text, segments, offset},
        Map.get(closers, line),
        ctx,
        retain_ctx,
        registry
      )

    {leading_rows, registry} =
      compose_virtual_rows({0, :above, 0}, leading, ctx, retain_ctx, registry)

    {below_rows, registry} =
      compose_virtual_rows(
        {line, :below, above_count(layout, below, line)},
        below,
        ctx,
        retain_ctx,
        registry
      )

    {next_rows, registry} =
      case next do
        nil ->
          {[], registry}

        {next_line, above} ->
          compose_virtual_rows({next_line, :above, 0}, above, ctx, retain_ctx, registry)
      end

    {leading_rows ++ [head_entry | below_rows] ++ next_rows, registry}
  end

  defp compose_dirty_group(
         line,
         text,
         segments,
         offset,
         {opts, _layout, _closers},
         ctx,
         retain_ctx,
         registry
       ) do
    build_wrapped_logical_line(
      %{
        line_text: text,
        line_byte_offset: offset,
        hl_segments: segments,
        buf_line: line,
        content_width: Keyword.fetch!(opts, :content_width),
        wrap_opts: opts,
        ctx: ctx,
        retain_ctx: retain_ctx
      },
      registry
    )
  end

  @typep line_source ::
           {non_neg_integer(), String.t(), [Highlight.styled_segment()] | nil, non_neg_integer()}

  @spec compose_head_entry(
          RowLayout.head(),
          line_source(),
          closer_source() | nil,
          Context.t(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {visual_row_entry(), FontRegistry.t()}
  defp compose_head_entry(
         :line,
         {line, text, segments, offset},
         _closer,
         ctx,
         retain_ctx,
         registry
       ),
       do: compose_sequential_entry(line, text, segments, offset, ctx, retain_ctx, registry)

  defp compose_head_entry(
         {:window_fold, hidden},
         {line, text, segments, offset},
         closer,
         ctx,
         retain_ctx,
         registry
       ),
       do:
         compose_fold_header_entry(
           line,
           {hidden, closer},
           {text, segments, offset},
           ctx,
           retain_ctx,
           registry
         )

  defp compose_head_entry(
         {:decoration_fold, hidden},
         {line, text, segments, offset},
         _closer,
         ctx,
         retain_ctx,
         registry
       ) do
    {compose_decoration_fold_header_entry(
       line,
       hidden,
       {text, segments, offset},
       ctx,
       retain_ctx
     ), registry}
  end

  # A closed decoration fold's header in a resident store: the summary the windowed path draws for it, with the id a
  # window fold's header over the same line has. It stands for its own line only, because the lines it hides keep
  # their rows. Its text reads nothing from the line, so it is never restyled; it carries its line's hash so a
  # restyle compares it as the line it sits on, as a window fold's header does.
  @spec compose_decoration_fold_header_entry(
          non_neg_integer(),
          pos_integer(),
          {String.t(), [Highlight.styled_segment()] | nil, non_neg_integer()},
          Context.t(),
          retain_ctx()
        ) :: visual_row_entry()
  defp compose_decoration_fold_header_entry(
         buf_line,
         hidden,
         {line_text, hl_segments, _line_byte_offset},
         ctx,
         retain_ctx
       ) do
    {text, spans} = FoldSummary.decoration(hidden, ctx.fold_summary_colors)
    line_key = sequential_row_key(buf_line, line_text, hl_segments, ctx)

    %Row{
      row_id: Row.stable_id(:fold_start, durable_source_id(retain_ctx, buf_line)),
      row_type: :fold_start,
      buf_line: buf_line,
      text: text,
      spans: spans,
      source_lines: 1,
      content_hash: Row.compute_fold_hash(text, spans, 1)
    }
    |> visual_entry(line_text, ctx, 0, Unicode.display_width(text), 0)
    |> VisualRow.with_retention(
      row_input_hash(retain_ctx, {:decoration_fold, hidden, ctx.fold_summary_colors}),
      false
    )
    |> VisualRow.with_wrap_line_hash(row_input_hash(retain_ctx, line_key))
  end

  # The virtual rows of one placement on one line, as the windowed path draws them. A row is known by its anchor
  # line, its placement and its place among that placement's rows, never by its decoration's id, so the same text
  # added again with a new id is the same row. `first_index` is the row's place among all of the line's virtual rows,
  # which the windowed path also records.
  @spec compose_virtual_rows(
          {non_neg_integer(), :above | :below, non_neg_integer()},
          [Decorations.VirtualText.t()],
          Context.t(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {[visual_row_entry()], FontRegistry.t()}
  defp compose_virtual_rows(_anchor, [], _ctx, _retain_ctx, registry), do: {[], registry}

  defp compose_virtual_rows(
         {line, placement, first_index},
         virtual_texts,
         ctx,
         retain_ctx,
         registry
       ) do
    source_id = durable_source_id(retain_ctx, line)

    {entries, registry} =
      virtual_texts
      |> Enum.with_index()
      |> Enum.map_reduce(registry, fn {virtual_text, ordinal}, registry ->
        text = virtual_text_to_string(virtual_text)
        {spans, registry} = virtual_text_spans(virtual_text, registry)
        spans = paint_virtual_row(spans, virtual_text, ctx.content_w)

        row = %Row{
          row_id:
            Row.stable_decoration_id(:virtual_line, source_id, virtual_slot(placement, ordinal)),
          row_type: :virtual_line,
          buf_line: line,
          visual_index: first_index + ordinal,
          text: text,
          spans: spans,
          content_hash: Row.compute_hash(text, spans)
        }

        entry =
          row
          |> visual_entry(text, ctx, 0, Unicode.display_width(text), 0)
          |> VisualRow.with_retention(
            row_input_hash(retain_ctx, {:virtual_line, row.content_hash}),
            false
          )

        {entry, registry}
      end)

    {entries, registry}
  end

  # A virtual row's slot names its placement in the top bit and its place among that placement's rows below it.
  @virtual_below_bit 0x0800_0000

  @spec virtual_slot(:above | :below, non_neg_integer()) :: Row.row_slot()
  defp virtual_slot(:above, ordinal) when ordinal < @virtual_below_bit, do: ordinal

  defp virtual_slot(:below, ordinal) when ordinal < @virtual_below_bit,
    do: @virtual_below_bit + ordinal

  # The number of virtual rows above `line`, which the rows below it are numbered after.
  @spec above_count(RowLayout.t(), [Decorations.VirtualText.t()], non_neg_integer()) ::
          non_neg_integer()
  defp above_count(_layout, [], _line), do: 0

  defp above_count(layout, _below, line) do
    {above, _below} = RowLayout.virtual_lines(layout, line)
    length(above)
  end

  @spec dirty_line_offsets([String.t()], non_neg_integer(), MapSet.t(non_neg_integer())) ::
          %{non_neg_integer() => {String.t(), non_neg_integer()}}
  defp dirty_line_offsets(lines, first_byte_off, dirty),
    do: dirty_line_offsets(lines, 0, first_byte_off, dirty, %{})

  defp dirty_line_offsets([], _index, _offset, _dirty, offsets), do: offsets

  defp dirty_line_offsets([line | rest], index, offset, dirty, offsets) do
    offsets =
      if MapSet.member?(dirty, index), do: Map.put(offsets, index, {line, offset}), else: offsets

    dirty_line_offsets(rest, index + 1, offset + byte_size(line) + 1, dirty, offsets)
  end

  # Highlight segments for exactly the dirty lines, keyed by their index in the source range.
  # Each line is painted from its own records, so no other line is read (#2658, #4475).
  @spec masked_highlight_by_index(
          Highlight.t() | nil,
          non_neg_integer(),
          %{non_neg_integer() => {String.t(), non_neg_integer()}}
        ) :: %{non_neg_integer() => [Highlight.styled_segment()]}
  defp masked_highlight_by_index(nil, _first_line, _offsets), do: %{}

  defp masked_highlight_by_index(%Highlight{} = hl, first_line, offsets) do
    Map.new(offsets, fn {index, {line_text, _line_byte_offset}} ->
      {index, Highlight.styles_for_line(hl, first_line + index, line_text, nil)}
    end)
  end

  @spec highlight_content_fingerprint(Highlight.t() | nil) :: integer() | nil
  defp highlight_content_fingerprint(nil), do: nil
  defp highlight_content_fingerprint(%Highlight{} = hl), do: Highlight.fingerprint(hl)

  @spec highlight_palette_fingerprint(Highlight.t() | nil) :: integer() | nil
  defp highlight_palette_fingerprint(nil), do: nil
  defp highlight_palette_fingerprint(%Highlight{} = hl), do: Highlight.palette_fingerprint(hl)

  @spec highlight_cursor(Highlight.t() | nil) :: Highlight.cursor() | nil
  defp highlight_cursor(nil), do: nil
  defp highlight_cursor(%Highlight{} = hl), do: Highlight.cursor(hl)

  # Whether the highlight's line store describes the snapshot's text.
  # A snapshot without a change sequence cannot tell, and is taken to match.
  @spec highlight_synced?(Highlight.t() | nil, map()) :: boolean()
  defp highlight_synced?(%Highlight{} = hl, %{change_sequence: sequence})
       when is_integer(sequence),
       do: Highlight.matches?(hl, sequence)

  defp highlight_synced?(_highlight, _snapshot), do: true

  # A present highlight that cannot paint this text yet: it describes other text, or its first parse is still running.
  @spec highlight_pending?(Highlight.t() | nil, map()) :: boolean()
  defp highlight_pending?(nil, _snapshot), do: false

  defp highlight_pending?(%Highlight{} = hl, snapshot),
    do: not highlight_synced?(hl, snapshot) or Highlight.awaiting_parse?(hl)

  # One hash per candidate line of a complete source, without composing any row.
  # A hash is the row input hash of an unwrapped line, or the wrap hash of a wrapped line.
  # The candidates are the lines the highlight reports changed since `cursor`.
  # The resident build compares these with the hashes its stored rows were painted from.
  @spec resident_candidate_hashes(
          [String.t()],
          boolean(),
          Context.t(),
          map(),
          retain_ctx(),
          Highlight.cursor() | nil
        ) :: [ResidentBuild.candidate_hash()]
  defp resident_candidate_hashes(lines, wrapped?, ctx, snapshot, retain_ctx, cursor) do
    content_width = if wrapped?, do: wrap_content_width(ctx, snapshot.options)
    candidates = candidate_lines(ctx.highlight, cursor)

    for {line, line_text} <- candidate_sources(lines, candidates) do
      hl_segments = line_segments(ctx.highlight, line, line_text)
      key = resident_line_key(content_width, line, line_text, hl_segments, ctx)
      {line, row_input_hash(retain_ctx, key)}
    end
  end

  @spec candidate_lines(Highlight.t() | nil, Highlight.cursor() | nil) ::
          [non_neg_integer()] | :all
  defp candidate_lines(nil, _cursor), do: :all
  defp candidate_lines(%Highlight{} = hl, cursor), do: Highlight.lines_changed_since(hl, cursor)

  # The candidate lines of a source that starts at line zero, with their text, ascending.
  @spec candidate_sources([String.t()], [non_neg_integer()] | :all) ::
          [{non_neg_integer(), String.t()}]
  defp candidate_sources(lines, :all),
    do: lines |> Enum.with_index() |> Enum.map(fn {line_text, line} -> {line, line_text} end)

  defp candidate_sources(lines, candidates), do: pick_sources(lines, 0, candidates, [])

  defp pick_sources(_lines, _line, [], acc), do: Enum.reverse(acc)
  defp pick_sources([], _line, _candidates, acc), do: Enum.reverse(acc)

  defp pick_sources([text | lines], line, [line | candidates], acc),
    do: pick_sources(lines, line + 1, candidates, [{line, text} | acc])

  defp pick_sources([_text | lines], line, candidates, acc),
    do: pick_sources(lines, line + 1, candidates, acc)

  @spec line_segments(Highlight.t() | nil, non_neg_integer(), String.t()) ::
          [Highlight.styled_segment()] | nil
  defp line_segments(nil, _line, _line_text), do: nil

  defp line_segments(%Highlight{} = hl, line, line_text),
    do: Highlight.styles_for_line(hl, line, line_text, nil)

  @spec resident_line_key(
          pos_integer() | nil,
          non_neg_integer(),
          String.t(),
          [Highlight.styled_segment()] | nil,
          Context.t()
        ) :: term()
  defp resident_line_key(nil, buf_line, line_text, hl_segments, ctx),
    do: sequential_row_key(buf_line, line_text, hl_segments, ctx)

  defp resident_line_key(content_width, buf_line, line_text, hl_segments, ctx),
    do: wrapped_line_key(buf_line, line_text, hl_segments, content_width, ctx)

  # What a sequential row is painted from.
  # `compose_sequential_entry/7` and `resident_candidate_hashes/6` must agree.
  #
  # A TODO marker is painted only inside a comment, and the line's records, not its segments, say which bytes are.
  # The markers in scope are therefore part of the key.
  @spec sequential_row_key(
          non_neg_integer(),
          String.t(),
          [Highlight.styled_segment()] | nil,
          Context.t()
        ) :: term()
  defp sequential_row_key(buf_line, line_text, hl_segments, ctx) do
    {:seq, line_text, hl_segments, todo_matches_in_scope(line_text, ctx, buf_line)}
  end

  @spec resolve_retained_and_digest(map() | nil, [visual_row_entry()], retain_ctx()) ::
          {%{optional(non_neg_integer()) => {non_neg_integer(), Row.t()}}, non_neg_integer(),
           ContentDigest.t() | nil, ResidentBuild.t() | nil, non_neg_integer()}
  defp resolve_retained_and_digest(nil, resident_entries, retain_ctx) do
    {new_retained, rasterized} = retained_stats(resident_entries, retain_ctx)
    {new_retained, rasterized, nil, nil, 0}
  end

  defp resolve_retained_and_digest(%{} = result, _resident_entries, _retain_ctx) do
    {result.retained_rows, result.rasterized, result.digest, result.state, result.spliced}
  end

  # ── Upstream row retention (#2287) ─────────────────────────────────────────

  # A row may be reused only when nothing the composition reads has changed.
  # `compose_fp` folds the composition-relevant context (decorations, invisible
  # rendering, tab width, todo faces, and — only when conceals exist — the
  # cursor line) into one hash. A retained row is reused when both its stored
  # input fingerprint AND this frame's compose_fp match, so any context change
  # conservatively forces a full recompose.
  @spec retain_ctx(
          non_neg_integer(),
          Context.t(),
          %{optional(non_neg_integer()) => {non_neg_integer(), Row.t()}},
          %{optional(non_neg_integer()) => {non_neg_integer(), [visual_row_entry()]}},
          LineIdentity.t() | nil,
          map()
        ) :: retain_ctx()
  defp retain_ctx(compose_base_fp, ctx, prev, prev_wrap, line_identity, decoration_slots)
       when is_map(prev) and is_map(prev_wrap) and is_map(decoration_slots) do
    %{
      prev: prev,
      prev_wrap: prev_wrap,
      compose_fp: composition_fingerprint(compose_base_fp, ctx),
      compose_base_fp: compose_base_fp,
      line_identity: line_identity,
      decoration_slots: decoration_slots
    }
  end

  # What every row of a frame is painted from. A resident store follows virtual lines and fold regions with row
  # splices (`ResidentBuild`), so its fingerprint reads only the decorations that paint rows in place; a windowed
  # frame lays its rows out again and reads them all.
  # The base fingerprint is computed once per frame; the full one adds only whether a highlight is present.
  @spec composition_fingerprint(non_neg_integer(), Context.t()) :: non_neg_integer()
  defp composition_fingerprint(compose_base_fp, ctx),
    do: :erlang.phash2({compose_base_fp, ctx.highlight != nil})

  # Everything the composition fingerprint covers except whether a highlight is present. The resident build compares
  # it to tell a highlight that just appeared, and has nothing to paint yet, from any other composition change.
  @spec composition_base_fingerprint(Context.t(), boolean(), map(), boolean()) ::
          non_neg_integer()
  defp composition_base_fingerprint(ctx, wrapped?, options, resident?) do
    conceal_cursor =
      if Decorations.has_conceal_ranges?(ctx.decorations), do: ctx.cursor_line, else: nil

    wrap_geometry =
      if wrapped? do
        opts = wrap_options(ctx, options)
        {Keyword.delete(opts, :oracle), Minga.Core.WidthOracle.fingerprint(ctx.width_oracle)}
      end

    band_width =
      if Decorations.generated_row_backgrounds?(ctx.decorations) or
           Enum.any?(ctx.decorations.virtual_texts, &(&1.group == :task_review_source)),
         do: ctx.content_w

    :erlang.phash2({
      decoration_composition_key(ctx, resident?),
      ctx.show_invisible,
      ctx.tab_width,
      ctx.whitespace_face,
      ctx.hl_todo_faces,
      wrap_geometry,
      band_width,
      conceal_cursor
    })
  end

  @spec decoration_composition_key(Context.t(), boolean()) :: tuple()
  defp decoration_composition_key(ctx, true),
    do: ctx.paint_composition_key || Decorations.paint_composition_key(ctx.decorations)

  defp decoration_composition_key(ctx, false),
    do: ctx.composition_key || Decorations.text_composition_key(ctx.decorations)

  # Cheap per-row input fingerprint: the line text, its highlight segments, and
  # the shared compose fingerprint. When this matches the retained row's stored
  # fingerprint, the previously composed Row is reused without recomposing.
  @spec row_input_hash(retain_ctx(), term()) :: non_neg_integer()
  defp row_input_hash(%{compose_fp: compose_fp}, key) do
    :erlang.phash2({key, compose_fp})
  end

  @spec durable_source_id(map(), non_neg_integer()) :: non_neg_integer()
  defp durable_source_id(%{line_identity: identity}, buf_line) when identity != nil do
    case LineIdentity.source_id(identity, buf_line) do
      {:ok, source_id} -> source_id
      :error -> raise ArgumentError, "missing durable identity for buffer line #{buf_line}"
    end
  end

  defp durable_source_id(_context, buf_line) do
    raise ArgumentError, "missing line identity for buffer line #{buf_line}"
  end

  @spec allocate_decoration_slots(
          RowSlotAllocator.t(),
          non_neg_integer(),
          LineIdentity.t() | nil,
          DisplayMap.t() | [DisplayMap.entry()] | nil
        ) :: {map(), RowSlotAllocator.t()}
  defp allocate_decoration_slots(allocator, _epoch, _identity, nil), do: {%{}, allocator}

  defp allocate_decoration_slots(
         allocator,
         epoch,
         identity,
         %DisplayMap{entries: entries}
       )
       when identity != nil do
    allocate_decoration_slots(allocator, epoch, identity, entries)
  end

  defp allocate_decoration_slots(allocator, epoch, identity, entries)
       when identity != nil and is_list(entries) do
    Enum.reduce(entries, {%{}, allocator}, fn entry, accumulator ->
      reserve_decoration_slot(decoration_slot_key(entry), accumulator, epoch, identity)
    end)
  end

  defp allocate_decoration_slots(_allocator, _epoch, nil, visible_line_map)
       when visible_line_map != nil do
    raise ArgumentError, "decoration rows require durable line identity"
  end

  @spec reserve_decoration_slot(
          {non_neg_integer(), atom(), term()} | nil,
          {map(), RowSlotAllocator.t()},
          non_neg_integer(),
          LineIdentity.t()
        ) :: {map(), RowSlotAllocator.t()}
  defp reserve_decoration_slot(nil, accumulator, _epoch, _identity), do: accumulator

  defp reserve_decoration_slot(
         {buf_line, kind, key},
         {slots, allocator},
         epoch,
         identity
       ) do
    source_id = durable_source_id(%{line_identity: identity}, buf_line)
    scope = {epoch, source_id, kind}

    put_allocated_decoration_slot(RowSlotAllocator.allocate(allocator, scope, key), slots, {
      buf_line,
      kind,
      key
    })
  end

  @spec put_allocated_decoration_slot(
          {:ok, Row.row_slot(), RowSlotAllocator.t()} | :reset_required,
          map(),
          term()
        ) :: {map(), RowSlotAllocator.t()}
  defp put_allocated_decoration_slot({:ok, slot, allocator}, slots, key),
    do: {Map.put(slots, key, slot), allocator}

  defp put_allocated_decoration_slot(:reset_required, _slots, _key),
    do: raise(RowSlotExhaustedError)

  @spec decoration_slot_key(DisplayMap.entry()) ::
          {non_neg_integer(), atom(), term()} | nil
  defp decoration_slot_key({buf_line, {:virtual_line, virtual_text}}),
    do: {buf_line, :virtual_line, virtual_text.id}

  defp decoration_slot_key({buf_line, {:block, block, line_index}}),
    do: {buf_line, :block, {block.id, line_index}}

  defp decoration_slot_key({buf_line, {:decoration_fold, fold}}),
    do: {buf_line, :decoration_fold, fold.id}

  defp decoration_slot_key(_entry), do: nil

  @spec decoration_slot(map(), non_neg_integer(), atom(), term()) :: Row.row_slot()
  defp decoration_slot(%{decoration_slots: slots}, buf_line, kind, key) do
    Map.fetch!(slots, {buf_line, kind, key})
  end

  # Returns the composed Row for a visual row, reusing the retained Row when the
  # input fingerprint is unchanged. The returned entry carries `:input_hash` and
  # `:reused?` so the build can report rasterized counts and refresh the cache.
  @spec compose_or_reuse(
          retain_ctx(),
          non_neg_integer(),
          term(),
          FontRegistry.t(),
          (FontRegistry.t() -> {Row.t(), FontRegistry.t()})
        ) :: {Row.t(), non_neg_integer(), boolean(), FontRegistry.t()}
  defp compose_or_reuse(
         %{prev: prev} = retain_ctx,
         row_id,
         key,
         font_registry,
         compose_fun
       ) do
    input_hash = row_input_hash(retain_ctx, key)

    case Map.get(prev, row_id) do
      {^input_hash, %Row{} = cached} ->
        {cached, input_hash, true, font_registry}

      _ ->
        {row, font_registry} = compose_fun.(font_registry)
        {row, input_hash, false, font_registry}
    end
  end

  @spec presentation_visual_entries(
          [visual_row_entry()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          boolean()
        ) :: [visual_row_entry()]
  defp presentation_visual_entries(
         entries,
         visible_start,
         visible_count,
         overscan_before,
         include_forward?
       ) do
    before_count = min(visible_start, overscan_before)
    start = visible_start - before_count

    count =
      if include_forward?,
        do: max(length(entries) - start, 1),
        else: visible_count + before_count + 1

    trim_visual_entries(entries, start, count)
  end

  @spec retained_stats([visual_row_entry()], retain_ctx()) ::
          {%{optional(non_neg_integer()) => {non_neg_integer(), Row.t()}}, non_neg_integer()}
  defp retained_stats(visual_entries, _retain_ctx) do
    Enum.reduce(visual_entries, {%{}, 0}, fn entry, {map, rasterized} ->
      {row_id, retained} = VisualRow.retained_row(entry)
      rasterized = if VisualRow.reused?(entry), do: rasterized, else: rasterized + 1
      {Map.put(map, row_id, retained), rasterized}
    end)
  end

  # Cache complete logical lines before viewport trimming, including continuation rows outside the current presentation.
  # Reused entries reset display_row so the next viewport positions them independently.
  @spec retained_wrap_lines([visual_row_entry()], boolean()) ::
          %{optional(non_neg_integer()) => {non_neg_integer(), [visual_row_entry()]}}
  defp retained_wrap_lines(_visual_entries, false), do: %{}

  defp retained_wrap_lines(visual_entries, true) do
    visual_entries
    |> Enum.group_by(& &1.buf_line)
    |> Enum.reduce(%{}, fn {_buf_line, entries}, acc ->
      case wrap_line_cache_entry(entries) do
        nil -> acc
        {row_id, cached} -> Map.put(acc, row_id, cached)
      end
    end)
  end

  # A logical line is cacheable only when its full visual-row set is present
  # (first row is visual_index 0) and every row shares one wrap-line fingerprint.
  @spec wrap_line_cache_entry([visual_row_entry()]) ::
          {non_neg_integer(), {non_neg_integer(), [visual_row_entry()]}} | nil
  defp wrap_line_cache_entry([%VisualRow{visual_index: 0} = first | _] = entries) do
    case first.wrap_line_hash do
      nil ->
        nil

      hash ->
        normalized = Enum.map(entries, &VisualRow.with_display_row(&1, 0))
        {first.row.row_id, {hash, normalized}}
    end
  end

  defp wrap_line_cache_entry(_entries), do: nil

  @doc "Returns the source buffer position for a click in wrapped composed rows."
  @spec wrapped_source_position(
          [String.t()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          Context.t(),
          map()
        ) :: {:ok, non_neg_integer(), non_neg_integer()} | :error
  def wrapped_source_position(
        lines,
        first_line,
        visual_row,
        display_col,
        %Context{} = ctx,
        options
      )
      when is_list(lines) and is_integer(first_line) and is_integer(visual_row) and
             is_integer(display_col) and is_map(options) do
    lines
    |> build_visual_entries_wrapped(
      first_line,
      ctx,
      %{first_line_byte_offset: 0, options: options},
      no_retain(LineIdentity.new(first_line + length(lines))),
      FontRegistry.new()
    )
    |> elem(0)
    |> Enum.at(visual_row)
    |> source_position_from_visual_entry(display_col)
  end

  @doc "Maps a hit in a measured mixed-layout segment back to its source position."
  @spec mixed_source_position(
          DisplayMap.source(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          Context.t()
        ) :: {:ok, non_neg_integer(), non_neg_integer()} | :error
  def mixed_source_position(
        {text, _offset, composed, _rows, _count} = source,
        line,
        index,
        display_col,
        ctx
      ) do
    rows = DisplayMap.segments(source, index, 1)
    [entry] = project_wrapped_entries(rows, index, composed, text, [], {line, line}, ctx)
    source_position_from_visual_entry(entry, display_col)
  end

  @spec source_position_from_visual_entry(visual_row_entry() | nil, non_neg_integer()) ::
          {:ok, non_neg_integer(), non_neg_integer()} | :error
  defp source_position_from_visual_entry(nil, _display_col), do: :error

  defp source_position_from_visual_entry(entry, display_col) do
    row_local_utf16 = utf16_at_display_col(entry.row.text, display_col)

    case VisualRow.source_position(entry, row_local_utf16) do
      {:ok, {line, source_byte}} -> {:ok, line, source_byte}
      :not_source_backed -> :error
    end
  end

  # ── Visual row building ────────────────────────────────────────────────

  @spec build_visual_entries(
          [String.t()],
          non_neg_integer(),
          [DisplayMap.entry()] | nil,
          boolean(),
          Context.t(),
          map(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {[visual_row_entry()], FontRegistry.t()}
  defp build_visual_entries(
         lines,
         first_line,
         visible_line_map,
         wrap_on,
         ctx,
         snapshot,
         retain_ctx,
         font_registry
       ) do
    build_visual_entries_for_mode(
      lines,
      first_line,
      visible_line_map,
      wrap_on,
      ctx,
      snapshot,
      retain_ctx,
      font_registry
    )
  end

  # Click hit-testing builds entries without retention (no previous-frame cache).
  @spec no_retain(LineIdentity.t()) :: retain_ctx()
  defp no_retain(line_identity),
    do: %{
      prev: %{},
      prev_wrap: %{},
      compose_fp: 0,
      compose_base_fp: 0,
      line_identity: line_identity,
      decoration_slots: %{}
    }

  @spec build_visual_entries_for_mode(
          [String.t()],
          non_neg_integer(),
          [DisplayMap.entry()] | nil,
          boolean(),
          Context.t(),
          map(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {[visual_row_entry()], FontRegistry.t()}
  defp build_visual_entries_for_mode(
         lines,
         first_line,
         visible_line_map,
         _wrap_on,
         ctx,
         snapshot,
         retain_ctx,
         font_registry
       )
       when is_list(visible_line_map) do
    build_visual_entries_folded(
      lines,
      first_line,
      visible_line_map,
      ctx,
      snapshot,
      retain_ctx,
      font_registry
    )
  end

  defp build_visual_entries_for_mode(
         lines,
         first_line,
         nil,
         true,
         ctx,
         snapshot,
         retain_ctx,
         font_registry
       ) do
    build_visual_entries_wrapped(lines, first_line, ctx, snapshot, retain_ctx, font_registry)
  end

  defp build_visual_entries_for_mode(
         lines,
         first_line,
         nil,
         false,
         ctx,
         snapshot,
         retain_ctx,
         font_registry
       ) do
    build_visual_entries_sequential(lines, first_line, ctx, snapshot, retain_ctx, font_registry)
  end

  # Sequential path (no folds): one visual row per line.
  @spec build_visual_entries_sequential(
          [String.t()],
          non_neg_integer(),
          Context.t(),
          map(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {[visual_row_entry()], FontRegistry.t()}
  defp build_visual_entries_sequential(
         lines,
         first_line,
         ctx,
         snapshot,
         retain_ctx,
         font_registry
       ) do
    first_byte_off = snapshot.first_line_byte_offset

    lines_with_offsets = build_lines_with_offsets(lines, first_byte_off)
    highlight_segments_list = visible_line_segments(ctx.highlight, first_line, lines)

    lines_with_offsets
    |> Enum.zip(highlight_segments_list)
    |> Enum.with_index()
    |> Enum.map_reduce(font_registry, fn
      {{{line_text, line_byte_offset}, hl_segments}, idx}, registry ->
        compose_sequential_entry(
          first_line + idx,
          line_text,
          hl_segments,
          line_byte_offset,
          ctx,
          retain_ctx,
          registry
        )
    end)
  end

  # A closed fold's header in a resident store. It shows what the windowed path draws for the fold, but stands for its
  # own line only, because the lines it hides keep their rows. It is retained on what its line is painted from, the
  # number of lines it hides and the closer it shows, and it carries its line's own hash, so a restyle compares it as
  # the line it sits on. A restyle or an edit of its closing line replaces it too (`RowLayout.closer_header_lines/3`).
  @spec compose_fold_header_entry(
          non_neg_integer(),
          {pos_integer(), closer_source() | nil},
          {String.t(), [Highlight.styled_segment()] | nil, non_neg_integer()},
          Context.t(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {visual_row_entry(), FontRegistry.t()}
  defp compose_fold_header_entry(
         buf_line,
         {hidden, closer_source},
         {line_text, hl_segments, line_byte_offset},
         ctx,
         retain_ctx,
         font_registry
       ) do
    row_id = Row.stable_id(:fold_start, durable_source_id(retain_ctx, buf_line))
    line_key = sequential_row_key(buf_line, line_text, hl_segments, ctx)
    closer = fold_closer(line_text, closer_source, ctx)

    {row, input_hash, reused?, font_registry} =
      compose_or_reuse(
        retain_ctx,
        row_id,
        {:fold_header, line_key, hidden, ctx.fold_summary_colors, closer},
        font_registry,
        fn registry ->
          build_visual_row_entry(
            buf_line,
            {:fold_start, hidden, 1, closer},
            ctx,
            {line_text, line_byte_offset, hl_segments},
            0,
            retain_ctx,
            registry
          )
        end
      )

    entry =
      row
      |> Row.reposition(buf_line)
      |> visual_entry(line_text, ctx, 0, Unicode.display_width(row.text), 0)
      |> VisualRow.with_retention(input_hash, reused?)
      |> VisualRow.with_wrap_line_hash(row_input_hash(retain_ctx, line_key))

    {entry, font_registry}
  end

  # The closer a window fold's header shows, cut from its closing line's own highlight segments, or nil when the fold
  # has none (`FoldSummary.closer/2`). The closing line's segments are read only for a line that closes the fold.
  @spec fold_closer(String.t(), closer_source() | nil, Context.t()) ::
          [Highlight.styled_segment()] | nil
  defp fold_closer(_header_text, nil, _ctx), do: nil

  defp fold_closer(header_text, {line, text}, ctx) do
    case FoldSummary.closer(header_text, text) do
      nil ->
        nil

      _word ->
        FoldSummary.closer_segments(header_text, text, line_segments(ctx.highlight, line, text))
    end
  end

  # The closer's text and spans as its header draws them: whitespace shown as on any line, faces resolved to spans.
  @spec compose_closer([Highlight.styled_segment()] | nil, Context.t(), FontRegistry.t()) ::
          {FoldSummary.closer() | nil, FontRegistry.t()}
  defp compose_closer(nil, _ctx, font_registry), do: {nil, font_registry}

  defp compose_closer(segments, ctx, font_registry) do
    {text, spans, font_registry} =
      segments
      |> Composition.present_whitespace(ctx.tab_width, ctx.show_invisible, ctx.whitespace_face)
      |> Composition.segments_to_text_and_spans(ctx.editor_bg, font_registry)

    {{text, spans}, font_registry}
  end

  # Composes (or reuses) the single visual-row entry for one sequential line.
  # Shared by the full sequential build and the residence dirty-line splice
  # (#2658) so both produce byte-identical entries for the same inputs.
  @spec compose_sequential_entry(
          non_neg_integer(),
          String.t(),
          [Highlight.styled_segment()] | nil,
          non_neg_integer(),
          Context.t(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {visual_row_entry(), FontRegistry.t()}
  defp compose_sequential_entry(
         buf_line,
         line_text,
         hl_segments,
         _line_byte_offset,
         ctx,
         retain_ctx,
         font_registry
       ) do
    row_id = Row.stable_id(:normal, durable_source_id(retain_ctx, buf_line))

    {row, input_hash, reused?, font_registry} =
      compose_or_reuse(
        retain_ctx,
        row_id,
        sequential_row_key(buf_line, line_text, hl_segments, ctx),
        font_registry,
        fn registry ->
          {composed_text, spans, registry} =
            compose_line(line_text, hl_segments, ctx, buf_line, registry)

          spans = paint_generated_row(spans, buf_line, ctx.decorations, ctx.content_w)

          {%Row{
             row_id: row_id,
             row_type: :normal,
             buf_line: buf_line,
             text: composed_text,
             spans: spans,
             content_hash: Row.compute_hash(composed_text, spans)
           }, registry}
        end
      )

    entry =
      row
      |> Row.reposition(buf_line)
      |> visual_entry(line_text, ctx, 0, Unicode.display_width(row.text), 0)
      |> VisualRow.with_retention(input_hash, reused?)

    {entry, font_registry}
  end

  @spec build_visual_entries_wrapped(
          [String.t()],
          non_neg_integer(),
          Context.t(),
          map(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {[visual_row_entry()], FontRegistry.t()}
  defp build_visual_entries_wrapped(
         lines,
         first_line,
         ctx,
         snapshot,
         retain_ctx,
         font_registry
       ) do
    first_byte_off = snapshot.first_line_byte_offset
    lines_with_offsets = build_lines_with_offsets(lines, first_byte_off)
    highlight_segments_list = visible_line_segments(ctx.highlight, first_line, lines)

    wrap_opts = wrap_options(ctx, snapshot.options)
    content_width = Keyword.fetch!(wrap_opts, :content_width)

    lines_with_offsets
    |> Enum.zip(highlight_segments_list)
    |> Enum.with_index()
    |> Enum.flat_map_reduce(font_registry, fn
      {{{line_text, line_byte_offset}, hl_segments}, idx}, registry ->
        build_wrapped_logical_line(
          %{
            line_text: line_text,
            line_byte_offset: line_byte_offset,
            hl_segments: hl_segments,
            buf_line: first_line + idx,
            content_width: content_width,
            wrap_opts: wrap_opts,
            ctx: ctx,
            retain_ctx: retain_ctx
          },
          registry
        )
    end)
  end

  # Builds (or replays) the full visual-row set for one wrapped logical line.
  #
  # True logical-line reuse: when the line's full input fingerprint (text,
  # highlight segments, shared compose context, AND content width, since wrap
  # points depend on width) matches the cached logical line, the entire
  # visual-row set is replayed verbatim, skipping both compose_line and the wrap
  # computation. Otherwise the line is composed and re-wrapped from scratch (#2287).
  @spec build_wrapped_logical_line(map(), FontRegistry.t()) ::
          {[visual_row_entry()], FontRegistry.t()}
  defp build_wrapped_logical_line(params, font_registry) do
    %{
      line_text: line_text,
      hl_segments: hl_segments,
      buf_line: buf_line,
      content_width: content_width,
      ctx: ctx,
      retain_ctx: retain_ctx
    } = params

    wrap_line_hash =
      row_input_hash(
        retain_ctx,
        wrapped_line_key(buf_line, line_text, hl_segments, content_width, ctx)
      )

    source_id = durable_source_id(retain_ctx, buf_line)

    case reuse_wrapped_line(retain_ctx, source_id, buf_line, wrap_line_hash) do
      {:reuse, entries} -> {entries, font_registry}
      :miss -> compose_wrapped_logical_line(params, wrap_line_hash, font_registry)
    end
  end

  # What a wrapped line is painted from.
  # `build_wrapped_logical_line/2` and `resident_candidate_hashes/6` must agree.
  #
  # Wrap points depend on the content width, so it is part of the key.
  # As in `sequential_row_key/5`, the TODO markers in scope are part of it too.
  @spec wrapped_line_key(
          non_neg_integer(),
          String.t(),
          [Highlight.styled_segment()] | nil,
          pos_integer(),
          Context.t()
        ) :: term()
  defp wrapped_line_key(buf_line, line_text, hl_segments, content_width, ctx) do
    {:wrap_line, line_text, hl_segments, content_width,
     todo_matches_in_scope(line_text, ctx, buf_line)}
  end

  # Segments for consecutive buffer lines from `first_line`, painted from each line's own records.
  @spec visible_line_segments(Highlight.t() | nil, non_neg_integer(), [String.t()]) ::
          [[Highlight.styled_segment()] | nil]
  defp visible_line_segments(nil, _first_line, lines), do: List.duplicate(nil, length(lines))

  defp visible_line_segments(%Highlight{} = hl, first_line, lines),
    do: Highlight.styles_for_visible_lines(hl, first_line, lines, nil)

  @spec compose_wrapped_logical_line(map(), non_neg_integer(), FontRegistry.t()) ::
          {[visual_row_entry()], FontRegistry.t()}
  defp compose_wrapped_logical_line(params, wrap_line_hash, font_registry) do
    %{
      line_text: line_text,
      hl_segments: hl_segments,
      buf_line: buf_line,
      wrap_opts: wrap_opts,
      ctx: ctx
    } = params

    {composed_text, spans, font_registry} =
      compose_line(line_text, hl_segments, ctx, buf_line, font_registry)

    entries =
      wrap_composed_entries(
        composed_text,
        line_text,
        spans,
        buf_line,
        durable_source_id(params.retain_ctx, buf_line),
        ctx,
        wrap_opts
      )
      |> Enum.map(&stamp_wrapped_entry(&1, wrap_line_hash))

    {entries, font_registry}
  end

  @spec stamp_wrapped_entry(visual_row_entry(), non_neg_integer()) :: visual_row_entry()
  defp stamp_wrapped_entry(entry, wrap_line_hash) do
    entry
    |> VisualRow.with_retention(wrap_line_hash, false)
    |> VisualRow.with_wrap_line_hash(wrap_line_hash)
  end

  # Replays a cached wrapped logical line when its fingerprint is unchanged. The
  # cached entries already carry their Rows (ids, text, spans, hashes) and wrap
  # metadata, so reuse reproduces the exact visual-row set with no recomposition.
  @spec reuse_wrapped_line(
          retain_ctx(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {:reuse, [visual_row_entry()]} | :miss
  defp reuse_wrapped_line(%{prev_wrap: prev_wrap}, source_id, buf_line, wrap_line_hash) do
    row_id = Row.stable_id(:normal, source_id)

    case Map.get(prev_wrap, row_id) do
      {^wrap_line_hash, entries} when is_list(entries) ->
        {:reuse, Enum.map(entries, &mark_wrapped_reused(&1, buf_line, wrap_line_hash))}

      _ ->
        :miss
    end
  end

  @spec mark_wrapped_reused(visual_row_entry(), non_neg_integer(), non_neg_integer()) ::
          visual_row_entry()
  defp mark_wrapped_reused(entry, buf_line, wrap_line_hash) do
    entry
    |> VisualRow.reposition(buf_line)
    |> VisualRow.with_retention(wrap_line_hash, true)
    |> VisualRow.with_wrap_line_hash(wrap_line_hash)
  end

  @spec wrap_composed_entries(
          String.t(),
          String.t(),
          [Span.t()],
          non_neg_integer(),
          non_neg_integer(),
          Context.t(),
          keyword()
        ) :: [visual_row_entry()]
  defp wrap_composed_entries(composed_text, source_text, spans, buf_line, source_id, ctx, opts) do
    [visual_rows] = WrapMap.compute([composed_text], Keyword.fetch!(opts, :content_width), opts)

    project_wrapped_entries(
      visual_rows,
      0,
      composed_text,
      source_text,
      spans,
      {buf_line, source_id},
      ctx
    )
  end

  defp project_wrapped_entries(
         visual_rows,
         first_index,
         composed_text,
         source_text,
         spans,
         {buf_line, source_id},
         ctx
       ) do
    decorations = composition_decorations(ctx, buf_line)

    {rows, offsets, width} =
      measure_wrapped_rows(visual_rows, composed_text, source_text, decorations, buf_line, ctx)

    project_measured_rows(
      rows,
      first_index,
      spans,
      {buf_line, source_id},
      {offsets, width, decorations, ctx.content_w}
    )
  end

  defp measure_wrapped_rows(
         [%{byte_offset: first_byte} | _] = visual_rows,
         composed_text,
         source_text,
         decorations,
         buf_line,
         ctx
       ) do
    source_offset_map =
      SourceOffsetMap.new(source_text, composed_text, decorations, buf_line,
        tab_width: ctx.tab_width
      )

    source_line_width = Unicode.display_width(source_text)

    prefix = binary_part(composed_text, 0, first_byte)
    start_utf16 = utf16_offset(prefix, first_byte)
    start_col = Unicode.display_width(prefix)

    {visual_rows_with_offsets, _} =
      Enum.map_reduce(visual_rows, {start_utf16, start_col}, fn %{source_text: text} = row,
                                                                {utf16, col} ->
        next_utf16 = utf16 + utf16_offset(text, byte_size(text))
        next_col = col + Unicode.display_width(text)
        {{row, utf16, next_utf16, col, next_col}, {next_utf16, next_col}}
      end)

    composed_boundaries =
      visual_rows_with_offsets
      |> Enum.flat_map(fn {_row, composed_start_utf16, composed_end_utf16, _start, _end} ->
        [{composed_start_utf16, :start}, {composed_end_utf16, :end}]
      end)

    source_bytes =
      SourceOffsetMap.composed_utf16_to_source_bytes(source_offset_map, composed_boundaries)

    rows = with_source_bytes(visual_rows_with_offsets, source_bytes, [])
    {rows, source_offset_map, source_line_width}
  end

  defp with_source_bytes([], [], acc), do: Enum.reverse(acc)

  defp with_source_bytes(
         [{row, utf16_start, utf16_end, col_start, col_end} | rows],
         [byte_start, byte_end | bytes],
         acc
       ) do
    measured = {row, utf16_start, utf16_end, col_start, col_end, byte_start, byte_end}
    with_source_bytes(rows, bytes, [measured | acc])
  end

  defp project_measured_rows(
         rows,
         first_index,
         spans,
         {buf_line, source_id},
         {source_offset_map, source_line_width, decorations, aperture}
       ) do
    background = Decorations.generated_row_background(decorations, buf_line)

    rows
    |> Enum.with_index(first_index)
    |> Enum.map_reduce(spans, fn
      {{visual_row, composed_start_utf16, composed_end_utf16, source_start, source_end,
        source_start_byte, source_end_byte}, visual_index},
      pending_spans ->
        text = WrapMap.display_text(visual_row)
        row_type = if visual_index == 0, do: :normal, else: :wrap_continuation
        indent_width = visual_row.indent_width

        {row_spans, pending_spans} =
          spans_for_visual_row(pending_spans, source_start, source_end, indent_width, [])

        row_spans = paint_row_background(row_spans, background, aperture)

        source_start_col =
          Decorations.display_col_to_buf_col(
            decorations,
            buf_line,
            source_start,
            source_line_width
          )

        source_end_col =
          Decorations.display_col_to_buf_col(
            decorations,
            buf_line,
            source_end,
            source_line_width
          )

        source_offset_map =
          SourceOffsetMap.slice(
            source_offset_map,
            source_start_byte,
            source_end_byte,
            composed_start_utf16,
            composed_end_utf16
          )

        row = %Row{
          row_id: Row.stable_id(row_type, source_id, visual_index),
          row_type: row_type,
          buf_line: buf_line,
          visual_index: visual_index,
          text: text,
          spans: row_spans,
          content_hash: Row.compute_hash(text, row_spans)
        }

        entry =
          VisualRow.new(
            row,
            source_offset_map,
            source_start_col,
            source_end_col,
            indent_width
          )

        {entry, pending_spans}
    end)
    |> elem(0)
  end

  @spec wrap_options(Context.t(), map()) :: keyword()
  defp wrap_options(%Context{} = ctx, options),
    do: WrapLayout.options(ctx.content_w, ctx.width_oracle, options)

  @spec wrap_content_width(Context.t(), map()) :: pos_integer()
  defp wrap_content_width(%Context{} = ctx, options),
    do: ctx |> wrap_options(options) |> Keyword.fetch!(:content_width)

  @spec trim_visual_entries([visual_row_entry()], non_neg_integer(), non_neg_integer()) :: [
          visual_row_entry()
        ]
  defp trim_visual_entries(entries, offset, row_count) do
    entries
    |> drop_visual_entry_offset(offset)
    |> Enum.take(row_count)
    |> Enum.with_index()
    |> Enum.map(fn {entry, display_row} -> VisualRow.with_display_row(entry, display_row) end)
  end

  @spec drop_visual_entry_offset([visual_row_entry()], non_neg_integer()) :: [visual_row_entry()]
  defp drop_visual_entry_offset(entries, 0), do: entries

  defp drop_visual_entry_offset(entries, offset) do
    case Enum.drop(entries, offset) do
      [] -> entries |> Enum.at(-1) |> List.wrap()
      visible -> visible
    end
  end

  @spec visual_entry(
          Row.t(),
          String.t(),
          Context.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          visual_row_entry()
  defp visual_entry(
         %Row{} = row,
         source_text,
         %Context{} = ctx,
         source_start_col,
         source_end_col,
         indent_width
       ) do
    decorations = composition_decorations(ctx, row.buf_line)

    VisualRow.new(
      row,
      SourceOffsetMap.new(source_text, row.text, decorations, row.buf_line,
        tab_width: ctx.tab_width
      ),
      source_start_col,
      source_end_col,
      indent_width
    )
  end

  @spec composition_decorations(Context.t(), non_neg_integer()) :: Decorations.t()
  defp composition_decorations(%Context{} = ctx, buf_line) do
    ctx
    |> maybe_reveal_conceals(buf_line)
    |> Map.fetch!(:decorations)
  end

  # Composition emits ordered, disjoint spans. A long span can cross several
  # rows; details behind the current row can never be needed again.
  defp spans_for_visual_row([%Span{end_col: last} | rest], first, last_col, indent, acc)
       when last <= first,
       do: spans_for_visual_row(rest, first, last_col, indent, acc)

  defp spans_for_visual_row(
         [%Span{start_col: start} = span | rest] = spans,
         first,
         last,
         indent,
         acc
       )
       when start < last do
    updated = Enum.reverse(Span.rebase_to_visual_row(span, first, last, indent), acc)

    if span.end_col > last,
      do: {Enum.reverse(updated), spans},
      else: spans_for_visual_row(rest, first, last, indent, updated)
  end

  defp spans_for_visual_row(spans, _first, _last, _indent, acc), do: {Enum.reverse(acc), spans}

  # Fold-aware path: walks visible_line_map entries.
  @spec build_visual_entries_folded(
          [String.t()],
          non_neg_integer(),
          [DisplayMap.entry()],
          Context.t(),
          map(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {[visual_row_entry()], FontRegistry.t()}
  defp build_visual_entries_folded(
         lines,
         first_line,
         visible_line_map,
         ctx,
         snapshot,
         retain_ctx,
         font_registry
       ) do
    pairs = lines |> build_lines_with_offsets(snapshot.first_line_byte_offset) |> List.to_tuple()

    source = fn buf_line ->
      index = buf_line - first_line
      if index >= 0 and index < tuple_size(pairs), do: elem(pairs, index), else: {"", 0}
    end

    # A fold's closing line is in the fetched lines when a line after the fold shows, else one fetched for its header.
    closer_source = fn line, hidden ->
      case DisplayMap.closing_line(line, hidden, snapshot.line_count) do
        nil -> nil
        closing -> fetched_closer(pairs, closing - first_line, closing, ctx.fold_closers)
      end
    end

    {entries, _, registry} =
      build_folded_entries(
        visible_line_map,
        {source, closer_source},
        nil,
        ctx,
        retain_ctx,
        font_registry,
        %{}
      )

    {entries, registry}
  end

  @spec fetched_closer(tuple(), integer(), non_neg_integer(), %{non_neg_integer() => String.t()}) ::
          closer_source() | nil
  defp fetched_closer(pairs, index, closing, _fold_closers)
       when index >= 0 and index < tuple_size(pairs),
       do: {closing, elem(elem(pairs, index), 0)}

  defp fetched_closer(_pairs, _index, closing, fold_closers) do
    case Map.fetch(fold_closers, closing) do
      {:ok, text} -> {closing, text}
      :error -> nil
    end
  end

  defp build_folded_entries(
         entries,
         {source, closer_source},
         page,
         ctx,
         retain_ctx,
         registry,
         builds
       ) do
    source_ctx = %{
      source: source,
      closer_source: closer_source,
      highlighted_by_line: build_highlighted_source_by_line(entries, source, ctx.highlight)
    }

    style_key = mixed_style_key(page, ctx)

    build_folded_rows(
      entries,
      page,
      ctx,
      source_ctx,
      retain_ctx,
      {style_key, builds, %{}, registry, []}
    )
  end

  # The cursor is part of the key so a build painted before the highlight followed an edit is not reused after it has.
  defp mixed_style_key(%DisplayMap{wrap_basis: basis}, ctx) when is_tuple(basis) do
    {ctx.whitespace_face, ctx.hl_todo_faces,
     if(ctx.highlight,
       do: {Highlight.fingerprint(ctx.highlight), Highlight.cursor(ctx.highlight)}
     )}
  end

  defp mixed_style_key(_page, _ctx), do: nil

  defp build_folded_rows(
         [],
         _page,
         _ctx,
         _source,
         _retain,
         {_key, builds, _counters, registry, acc}
       ),
       do: {Enum.reverse(acc), builds, registry}

  defp build_folded_rows(
         [{line, {:wrapped, first}} | rest],
         %DisplayMap{} = page,
         ctx,
         source_ctx,
         retain,
         {style_key, builds, counters, registry, acc}
       ) do
    {rest, count} = take_wrap_run(rest, line, 1)
    address = {line, durable_source_id(retain, line)}

    {entries, builds, registry} =
      project_mixed_run(page, {first, count}, address, ctx, {style_key, builds, registry})

    acc =
      Enum.reduce(entries, acc, fn entry, rows ->
        hash = row_input_hash(retain, {:mixed_wrap, entry.row.row_id, entry.row.content_hash})
        [VisualRow.with_retention(entry, hash, false) | rows]
      end)

    build_folded_rows(
      rest,
      page,
      ctx,
      source_ctx,
      retain,
      {style_key, builds, counters, registry, acc}
    )
  end

  defp build_folded_rows(
         [{line, kind} | rest],
         page,
         ctx,
         source_ctx,
         retain,
         {style_key, builds, counters, registry, acc}
       ) do
    {index, counters} = next_visual_identity(line, kind, counters)
    row_source = folded_row_source({line, kind}, source_ctx)
    kind = with_fold_closer(kind, line, row_source, source_ctx, ctx)

    {row, input_hash, reused?, registry} =
      build_visual_row_entry_retained(line, kind, ctx, row_source, index, retain, registry)

    source_text =
      case row_source do
        {text, _, _} -> text
        nil -> row.text
      end

    entry =
      row
      |> visual_entry(source_text, ctx, 0, Unicode.display_width(row.text), 0)
      |> retain_block_click(kind)
      |> VisualRow.with_retention(input_hash, reused?)

    build_folded_rows(
      rest,
      page,
      ctx,
      source_ctx,
      retain,
      {style_key, builds, counters, registry, [entry | acc]}
    )
  end

  # A windowed fold header stands for its line and every line it hides, and shows the closer its closing line gives it.
  @spec with_fold_closer(
          term(),
          non_neg_integer(),
          folded_source() | nil,
          folded_source_ctx(),
          Context.t()
        ) ::
          term()
  defp with_fold_closer({:fold_start, hidden}, line, {text, _offset, _segments}, source_ctx, ctx) do
    closer = fold_closer(text, source_ctx.closer_source.(line, hidden), ctx)
    {:fold_start, hidden, hidden + 1, closer}
  end

  defp with_fold_closer(kind, _line, _row_source, _source_ctx, _ctx), do: kind

  @spec retain_block_click(VisualRow.t(), term()) :: VisualRow.t()
  defp retain_block_click(row, {:block, block, line}),
    do: VisualRow.with_block_click(row, block.on_click, line)

  defp retain_block_click(row, _kind), do: row

  defp project_mixed_run(
         %DisplayMap{wrap_basis: nil} = page,
         {first, count},
         {line, _} = address,
         ctx,
         {_style_key, builds, registry}
       ) do
    {text, _, composed, _, _} = source = DisplayMap.source(page, line)
    {spans, registry} = compose_mixed_spans(source, line, ctx, registry)
    rows = DisplayMap.segments(source, first, count)
    entries = project_wrapped_entries(rows, first, composed, text, spans, address, ctx)
    {entries, builds, registry}
  end

  defp project_mixed_run(page, {first, count}, {line, _} = address, ctx, {key, builds, registry}) do
    source = DisplayMap.source(page, line)
    decorations = composition_decorations(ctx, line)

    # Transient blocks receive fresh IDs on every frame. Only source-line
    # highlights affect these spans, and their decorative IDs are not styling.
    highlights =
      decorations
      |> Decorations.highlights_for_line(line)
      |> Enum.map(fn range -> {range.start, range.end_, range.style, range.priority} end)

    key = {key, highlights}

    {build, registry} =
      mixed_line_build(Map.get(builds, line), source, line, key, decorations, ctx, registry)

    {metrics, offsets, width, _, spans} = build
    last = first + count - 1
    spans = mixed_run_spans(spans, elem(elem(metrics, first), 3), elem(elem(metrics, last), 4))
    rows = for index <- first..last, do: elem(metrics, index)

    entries =
      project_measured_rows(
        rows,
        first,
        spans,
        address,
        {offsets, width, decorations, ctx.content_w}
      )

    {entries, Map.put(builds, line, build), registry}
  end

  # Keep source geometry and styles indexed per measured line. Only the
  # visible portion is turned into Rows or placed in the interaction index.
  defp mixed_line_build(
         {_, _, _, {style_key, families}, _} = build,
         _source,
         _line,
         style_key,
         _decorations,
         _ctx,
         %FontRegistry{families: families} = registry
       ),
       do: {build, registry}

  defp mixed_line_build(previous, source, line, style_key, decorations, ctx, registry) do
    {text, _, composed, _, count} = source

    {metrics, offsets, width} =
      case previous do
        {metrics, offsets, width, _, _} ->
          {metrics, offsets, width}

        nil ->
          {rows, offsets, width} =
            source
            |> DisplayMap.segments(0, count)
            |> measure_wrapped_rows(composed, text, decorations, line, ctx)

          {List.to_tuple(rows), offsets, width}
      end

    {spans, registry} = compose_mixed_spans(source, line, ctx, registry)
    {{metrics, offsets, width, {style_key, registry.families}, List.to_tuple(spans)}, registry}
  end

  defp compose_mixed_spans({text, _offset, _, _, _}, line, ctx, registry) do
    hl = line_segments(ctx.highlight, line, text)

    {_styled_text, spans, registry} = compose_line(text, hl, ctx, line, registry)
    {spans, registry}
  end

  defp mixed_run_spans(spans, first, last) do
    size = tuple_size(spans)
    first_index = first_intersecting_span(spans, first, 0, size)
    take_intersecting_spans(spans, first_index, size, last, [])
  end

  defp first_intersecting_span(_spans, _column, index, index), do: index

  defp first_intersecting_span(spans, column, low, high) do
    mid = div(low + high, 2)
    span = elem(spans, mid)

    if span.end_col <= column do
      first_intersecting_span(spans, column, mid + 1, high)
    else
      first_intersecting_span(spans, column, low, mid)
    end
  end

  defp take_intersecting_spans(_spans, size, size, _last, acc), do: Enum.reverse(acc)

  defp take_intersecting_spans(spans, index, size, last, acc) do
    case elem(spans, index) do
      %Span{start_col: first} = span when first < last ->
        take_intersecting_spans(spans, index + 1, size, last, [span | acc])

      _ ->
        Enum.reverse(acc)
    end
  end

  defp take_wrap_run([{line, {:wrapped, _}} | rest], line, count),
    do: take_wrap_run(rest, line, count + 1)

  defp take_wrap_run(rest, _line, count), do: {rest, count}

  @spec build_highlighted_source_by_line(
          [DisplayMap.entry()],
          (non_neg_integer() -> {String.t(), non_neg_integer()}),
          Highlight.t() | nil
        ) :: %{non_neg_integer() => folded_source()}
  defp build_highlighted_source_by_line(_entries, _source, nil), do: %{}

  defp build_highlighted_source_by_line(entries, source, %Highlight{} = hl) do
    # The display maps emit at most one normal or window-fold row per source line,
    # in source order. Mixed wrapped runs are styled separately.
    source_lines =
      for {line, kind} <- entries, kind == :normal or match?({:fold_start, _}, kind) do
        {line, source.(line)}
      end

    Map.new(source_lines, fn {line, {text, offset}} ->
      {line, {text, offset, Highlight.styles_for_line(hl, line, text, nil)}}
    end)
  end

  @spec folded_row_source(DisplayMap.entry(), folded_source_ctx()) :: folded_source() | nil
  defp folded_row_source({line, kind}, %{source: source, highlighted_by_line: highlighted})
       when kind == :normal or elem(kind, 0) == :fold_start do
    case highlighted do
      %{^line => row_source} -> row_source
      %{} -> unstyled_folded_source(line, source)
    end
  end

  # The decoration summary is unstyled, but its hit map still uses source text.
  defp folded_row_source({line, {:decoration_fold, _fold}}, %{source: source}),
    do: unstyled_folded_source(line, source)

  defp folded_row_source(_entry, _source_ctx), do: nil

  @spec unstyled_folded_source(
          non_neg_integer(),
          (non_neg_integer() -> {String.t(), non_neg_integer()})
        ) :: folded_source()
  defp unstyled_folded_source(line, source) do
    {text, offset} = source.(line)
    {text, offset, nil}
  end

  # Reuse only plain folded `:normal` rows; decoration-driven rows (folds,
  # virtual lines, blocks) recompose every frame to stay conservative (#2287).
  @spec build_visual_row_entry_retained(
          non_neg_integer(),
          term(),
          Context.t(),
          folded_source() | nil,
          non_neg_integer(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {Row.t(), non_neg_integer(), boolean(), FontRegistry.t()}
  defp build_visual_row_entry_retained(
         buf_line,
         :normal,
         ctx,
         {line_text, _offset, hl_segments} = row_source,
         _index,
         retain_ctx,
         font_registry
       ) do
    row_id = Row.stable_id(:normal, durable_source_id(retain_ctx, buf_line))

    {row, input_hash, reused?, font_registry} =
      compose_or_reuse(
        retain_ctx,
        row_id,
        {:fold_normal, line_text, hl_segments},
        font_registry,
        &compose_folded_normal_row(row_id, buf_line, row_source, ctx, &1)
      )

    {Row.reposition(row, buf_line), input_hash, reused?, font_registry}
  end

  defp build_visual_row_entry_retained(
         buf_line,
         entry_type,
         ctx,
         row_source,
         index,
         retain_ctx,
         font_registry
       ) do
    {row, font_registry} =
      build_visual_row_entry(
        buf_line,
        entry_type,
        ctx,
        row_source,
        index,
        retain_ctx,
        font_registry
      )

    {row, row_input_hash(retain_ctx, {:fold_other, row.row_id, row.content_hash}), false,
     font_registry}
  end

  @spec next_visual_identity(non_neg_integer(), term(), map()) :: {non_neg_integer(), map()}
  defp next_visual_identity(buf_line, entry_type, counters) do
    case visual_identity_key(buf_line, entry_type) do
      nil ->
        {0, counters}

      key ->
        index = Map.get(counters, key, 0)
        {index, Map.put(counters, key, index + 1)}
    end
  end

  @spec visual_identity_key(non_neg_integer(), term()) :: term() | nil
  defp visual_identity_key(buf_line, {:virtual_line, _vt}), do: {buf_line, :virtual_line}
  defp visual_identity_key(buf_line, {:block, _block, _line_idx}), do: {buf_line, :block}
  defp visual_identity_key(_buf_line, _entry_type), do: nil

  @spec compose_folded_normal_row(
          non_neg_integer(),
          non_neg_integer(),
          folded_source(),
          Context.t(),
          FontRegistry.t()
        ) :: {Row.t(), FontRegistry.t()}
  defp compose_folded_normal_row(
         row_id,
         buf_line,
         {line_text, _line_byte_offset, hl_segments},
         ctx,
         font_registry
       ) do
    {composed, spans, font_registry} =
      compose_line(line_text, hl_segments, ctx, buf_line, font_registry)

    spans = paint_generated_row(spans, buf_line, ctx.decorations, ctx.content_w)

    {%Row{
       row_id: row_id,
       row_type: :normal,
       buf_line: buf_line,
       text: composed,
       spans: spans,
       content_hash: Row.compute_hash(composed, spans)
     }, font_registry}
  end

  # A fold header, `{:fold_start, hidden, source_lines, closer}`, shows its line, then its fold's tail with the closer
  # its closing line gives it (`fold_closer/3`). A windowed header stands for its line and every line it hides; a
  # resident one for its own line only, because the lines it hides keep their rows.
  @spec build_visual_row_entry(
          non_neg_integer(),
          term(),
          Context.t(),
          folded_source() | nil,
          non_neg_integer(),
          retain_ctx(),
          FontRegistry.t()
        ) :: {Row.t(), FontRegistry.t()}
  defp build_visual_row_entry(
         buf_line,
         {:fold_start, _hidden_count, source_lines, closer},
         ctx,
         {line_text, _line_byte_offset, hl_segments},
         _index,
         retain_ctx,
         font_registry
       ) do
    {composed, spans, font_registry} =
      compose_line(line_text, hl_segments, ctx, buf_line, font_registry)

    {closer, font_registry} = compose_closer(closer, ctx, font_registry)

    {composed, spans} =
      FoldSummary.append(composed, spans, ctx.fold_summary_colors, closer)

    spans = paint_generated_row(spans, buf_line, ctx.decorations, ctx.content_w)

    {%Row{
       row_id: Row.stable_id(:fold_start, durable_source_id(retain_ctx, buf_line)),
       row_type: :fold_start,
       buf_line: buf_line,
       text: composed,
       spans: spans,
       source_lines: source_lines,
       content_hash: Row.compute_fold_hash(composed, spans, source_lines)
     }, font_registry}
  end

  defp build_visual_row_entry(
         buf_line,
         {:virtual_line, vt},
         ctx,
         _row_source,
         visual_identity_index,
         retain_ctx,
         font_registry
       ) do
    text = virtual_text_to_string(vt)

    {spans, font_registry} = virtual_text_spans(vt, font_registry)
    spans = paint_virtual_row(spans, vt, ctx.content_w)

    {%Row{
       row_id:
         Row.stable_decoration_id(
           :virtual_line,
           durable_source_id(retain_ctx, buf_line),
           decoration_slot(retain_ctx, buf_line, :virtual_line, vt.id)
         ),
       row_type: :virtual_line,
       buf_line: buf_line,
       visual_index: visual_identity_index,
       text: text,
       spans: spans,
       content_hash: Row.compute_hash(text, spans)
     }, font_registry}
  end

  defp build_visual_row_entry(
         buf_line,
         {:block, block, line_idx},
         ctx,
         _row_source,
         visual_identity_index,
         retain_ctx,
         font_registry
       ) do
    # Block decorations render via callback; capture the rendered text using the same text width as the draw path.
    rendered_lines = block.render.(ctx.content_w)
    normalized = BlockDecoration.normalize_render_result(rendered_lines)
    segments = Enum.at(normalized, line_idx, [])
    text = Enum.map_join(segments, fn {t, _style} -> t end)
    {spans, font_registry} = segments_to_spans(segments, font_registry)

    {%Row{
       row_id:
         Row.stable_decoration_id(
           :block,
           durable_source_id(retain_ctx, buf_line),
           decoration_slot(retain_ctx, buf_line, :block, {block.id, line_idx})
         ),
       row_type: :block,
       buf_line: buf_line,
       visual_index: visual_identity_index,
       text: text,
       spans: spans,
       content_hash: Row.compute_hash(text, spans)
     }, font_registry}
  end

  defp build_visual_row_entry(
         buf_line,
         {:decoration_fold, fold},
         ctx,
         _row_source,
         _index,
         retain_ctx,
         font_registry
       ) do
    hidden = FoldRegion.hidden_count(fold)
    {text, spans} = FoldSummary.decoration(hidden, ctx.fold_summary_colors)

    {%Row{
       row_id:
         Row.stable_decoration_id(
           :fold_start,
           durable_source_id(retain_ctx, buf_line),
           decoration_slot(retain_ctx, buf_line, :decoration_fold, fold.id)
         ),
       row_type: :fold_start,
       buf_line: buf_line,
       text: text,
       spans: spans,
       source_lines: hidden + 1,
       content_hash: Row.compute_fold_hash(text, spans, hidden + 1)
     }, font_registry}
  end

  # ── Line composition ───────────────────────────────────────────────────

  @spec paint_generated_row([Span.t()], non_neg_integer(), Decorations.t(), pos_integer()) ::
          [Span.t()]
  defp paint_generated_row(spans, line, decorations, aperture) do
    paint_row_background(spans, Decorations.generated_row_background(decorations, line), aperture)
  end

  # Row bands never extend the source text or hit geometry. Their trailing
  # span paints only the empty part of this physical row, as in Diff Review.
  @spec paint_row_background([Span.t()], non_neg_integer() | nil, pos_integer()) :: [Span.t()]
  defp paint_row_background(spans, nil, _aperture), do: spans

  defp paint_row_background(spans, bg, aperture),
    do: fill_row_background(spans, bg, aperture, 0, [])

  @spec fill_row_background([Span.t()], non_neg_integer(), pos_integer(), non_neg_integer(), [
          Span.t()
        ]) :: [Span.t()]
  defp fill_row_background([], bg, aperture, col, acc) do
    Enum.reverse(maybe_fill_row_gap(acc, col, aperture, bg))
  end

  defp fill_row_background([span | spans], bg, aperture, col, acc) do
    acc = maybe_fill_row_gap(acc, col, span.start_col, bg)
    span = if span.bg == 0, do: %{span | bg: bg}, else: span
    fill_row_background(spans, bg, aperture, span.end_col, [span | acc])
  end

  @spec maybe_fill_row_gap([Span.t()], non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          [Span.t()]
  defp maybe_fill_row_gap(acc, first, last, bg) when first < last,
    do: [%Span{start_col: first, end_col: last, fg: 0, bg: bg, attrs: 0} | acc]

  defp maybe_fill_row_gap(acc, _first, _last, _bg), do: acc

  # Composes the final display text and highlight spans for a line.
  #
  # Runs the shared composition pipeline: highlight segments are merged
  # with decorations, conceals are applied, and inline virtual text is
  # spliced in. The resulting segments are then converted to composed
  # text + Span structs.
  #
  # Both the draw path (Line.ex) and the semantic path (this builder)
  # use the same composition functions from Renderer.Composition,
  # guaranteeing identical output for the same input.
  @spec compose_line(
          String.t(),
          [Highlight.styled_segment()] | nil,
          Context.t(),
          non_neg_integer(),
          FontRegistry.t()
        ) :: {String.t(), [Span.t()], FontRegistry.t()}
  defp compose_line(line_text, hl_segments, ctx, buf_line, font_registry) do
    ctx = maybe_reveal_conceals(ctx, buf_line)

    # Start with highlight segments or plain text
    segments =
      case hl_segments do
        nil -> [{line_text, Minga.Core.Face.new()}]
        segs -> segs
      end

    # Merge decoration highlights (search matches, etc.)
    line_highlights = Decorations.highlights_for_line(ctx.decorations, buf_line)

    line_highlights =
      line_highlights ++ todo_highlight_ranges(line_text, buf_line, ctx)

    segments = Decorations.merge_highlights(segments, line_highlights, buf_line)

    # Apply conceals and inject inline virtual text (shared pipeline)
    segments = Composition.compose_segments(segments, ctx.decorations, buf_line)

    segments =
      Composition.present_whitespace(
        segments,
        ctx.tab_width,
        ctx.show_invisible,
        ctx.whitespace_face
      )

    # Convert to composed text + spans
    Composition.segments_to_text_and_spans(segments, ctx.editor_bg, font_registry)
  end

  @spec maybe_reveal_conceals(Context.t(), non_neg_integer()) :: Context.t()
  defp maybe_reveal_conceals(
         %Context{cursor_line: buf_line, decorations: decorations} = ctx,
         buf_line
       ) do
    if Decorations.has_conceal_ranges?(decorations) do
      Context.with_decorations(ctx, Decorations.without_conceals(decorations))
    else
      ctx
    end
  end

  defp maybe_reveal_conceals(%Context{} = ctx, _buf_line), do: ctx

  @spec todo_highlight_ranges(String.t(), non_neg_integer(), Context.t()) :: [HighlightRange.t()]
  defp todo_highlight_ranges(line_text, buf_line, ctx) do
    line_text
    |> todo_matches_in_scope(ctx, buf_line)
    |> Enum.map(&todo_highlight_range(&1, buf_line, ctx, line_text))
  end

  @spec todo_matches_in_scope(String.t(), Context.t(), non_neg_integer()) :: [HlTodo.match()]
  defp todo_matches_in_scope(line_text, ctx, buf_line) do
    line_text
    |> HlTodo.scan_line()
    |> Enum.filter(&todo_match_in_scope?(&1, ctx, buf_line, line_text))
  end

  @spec todo_match_in_scope?(HlTodo.match(), Context.t(), non_neg_integer(), String.t()) ::
          boolean()
  defp todo_match_in_scope?(_match, %{highlight: nil}, _buf_line, _line_text), do: true

  defp todo_match_in_scope?(
         {start_byte, end_byte, _keyword},
         %{highlight: highlight},
         buf_line,
         line_text
       ) do
    if Highlight.has_line_spans?(highlight) do
      highlight
      |> Highlight.comment_ranges_for_line(buf_line, line_text)
      |> Enum.any?(fn {comment_start, comment_end} ->
        start_byte >= comment_start and end_byte <= comment_end
      end)
    else
      true
    end
  end

  @spec todo_highlight_range(HlTodo.match(), non_neg_integer(), Context.t(), String.t()) ::
          HighlightRange.t()
  defp todo_highlight_range({start_byte, end_byte, keyword}, buf_line, ctx, line_text) do
    %HighlightRange{
      id: make_ref(),
      start: {buf_line, byte_offset_to_grapheme_index(line_text, start_byte)},
      end_: {buf_line, byte_offset_to_grapheme_index(line_text, end_byte)},
      style: Map.get(ctx.hl_todo_faces, keyword, Minga.Core.Face.new(bold: true)),
      priority: 10,
      group: :hl_todo
    }
  end

  @spec byte_offset_to_grapheme_index(String.t(), non_neg_integer()) :: non_neg_integer()
  defp byte_offset_to_grapheme_index(text, byte_offset) do
    text
    |> binary_part(0, min(byte_offset, byte_size(text)))
    |> String.length()
  rescue
    ArgumentError -> String.length(text)
  end

  # ── Cursor display coordinates ─────────────────────────────────────────

  @spec text_presentation_rows(ResidentBuild.t() | nil, [visual_row_entry()]) ::
          TextPresentation.rows()
  defp text_presentation_rows(%ResidentBuild{store: store}, _entries), do: {:resident, store}
  defp text_presentation_rows(nil, entries), do: {:windowed, List.to_tuple(entries)}

  @spec text_store_identity(:windowed | {:resident, non_neg_integer()}, non_neg_integer(), [
          visual_row_entry()
        ]) :: tuple()
  defp text_store_identity({:resident, count}, _start, _entries), do: {:resident, count}
  defp text_store_identity(:windowed, start, entries), do: {:windowed, start, length(entries)}

  @spec selection_coordinates(
          ContentHelpers.visual_selection(),
          ContentHelpers.visual_selection(),
          boolean()
        ) :: ContentHelpers.visual_selection()
  defp selection_coordinates(nil, display_selection, true), do: display_selection
  defp selection_coordinates(source_selection, _display_selection, true), do: source_selection
  defp selection_coordinates(_source_selection, display_selection, false), do: display_selection

  @spec compute_display_cursor(
          WindowScroll.t(),
          Viewport.t(),
          Decorations.t(),
          [visual_row_entry()],
          non_neg_integer(),
          boolean()
        ) :: {non_neg_integer(), non_neg_integer(), boolean()}
  defp compute_display_cursor(
         %WindowScroll{cursor_line: line, cursor_byte_col: byte},
         _viewport,
         _decorations,
         entries,
         _visible_rows,
         true
       ) do
    # A continuation of the cursor line can be visible without containing the cursor.
    case wrapped_cursor_entry(entries, line, byte) do
      {entry, offset} ->
        {entry.display_row, VisualRow.display_col_at_composed(entry, offset), true}

      nil ->
        {0, 0, false}
    end
  end

  defp compute_display_cursor(
         %WindowScroll{cursor_line: line, cursor_col: col, visible_line_map: visible_line_map},
         _viewport,
         decorations,
         entries,
         _visible_rows,
         false
       )
       when is_list(visible_line_map) do
    col = Decorations.buf_col_to_display_col(decorations, line, col)

    case Enum.find(entries, fn entry ->
           source_lines = Row.source_lines(entry.row)
           line >= entry.buf_line and line < entry.buf_line + source_lines
         end) do
      %VisualRow{display_row: row} -> {row, col, true}
      nil -> {0, col, false}
    end
  end

  defp compute_display_cursor(
         %WindowScroll{cursor_line: line, cursor_col: col, window: %{fold_map: folds}},
         viewport,
         decorations,
         _entries,
         visible_rows,
         false
       ) do
    col = Decorations.buf_col_to_display_col(decorations, line, col)
    row = FoldMap.buffer_to_visible(folds, line) - viewport.top
    {max(row, 0), col, row >= 0 and row < visible_rows}
  end

  defp wrapped_cursor_entry(entries, line, byte) do
    case Enum.filter(entries, &source_selection_entry?(&1, line, line)) do
      [] ->
        nil

      [first | _] = entries ->
        map = first.source_offset_map
        offset = cursor_composed_utf16(first, byte)
        line_end = composed_line_end(map.spans)

        matching =
          Enum.find(entries, fn entry ->
            offset >= entry.composed_start_utf16 and
              (offset < entry.composed_end_utf16 or
                 (offset == line_end and offset == entry.composed_end_utf16))
          end)

        if matching, do: {matching, offset}
    end
  end

  defp composed_line_end([]), do: 0
  defp composed_line_end(spans), do: spans |> List.last() |> elem(4)

  defp cursor_composed_utf16(
         %VisualRow{row: %Row{row_type: :fold_start}, source_text: text, source_offset_map: map},
         byte
       )
       when byte == byte_size(text),
       do: SourceOffsetMap.source_to_composed_utf16(map, byte, :end)

  defp cursor_composed_utf16(%VisualRow{source_offset_map: map}, byte),
    do: SourceOffsetMap.source_to_composed_utf16(map, byte, :start)

  @spec visual_entry_for_source_byte([visual_row_entry()], non_neg_integer()) ::
          visual_row_entry() | nil
  defp visual_entry_for_source_byte([], _cursor_byte), do: nil

  defp visual_entry_for_source_byte(entries, cursor_byte) do
    Enum.find(entries, fn entry ->
      cursor_byte >= entry.source_start_byte and cursor_byte < entry.source_end_byte
    end)
  end

  @spec adjust_cursor_col_for_shape(
          non_neg_integer(),
          non_neg_integer(),
          RenderWindow.cursor_shape(),
          [Row.t()]
        ) :: non_neg_integer()
  defp active_cursor_shape(state, true), do: Editing.cursor_shape(state)
  defp active_cursor_shape(_state, false), do: :block

  defp cursor_eligible?(state, true), do: not Editing.minibuffer_mode?(state)
  defp cursor_eligible?(_state, false), do: false

  @spec cursor_presentation_visibility(
          boolean(),
          boolean(),
          non_neg_integer(),
          non_neg_integer(),
          WindowScroll.t(),
          :windowed | {:resident, non_neg_integer()},
          RenderWindow.content_kind()
        ) :: {boolean(), boolean()}
  defp cursor_presentation_visibility(true, true, col, width, scroll, store_mode, content_kind) do
    visible =
      wrapped_coordinates?(scroll) or Viewport.includes_column?(scroll.viewport, col, width)

    # A local pan can reveal a windowed caret before the BEAM commits its new clip.
    retain_source =
      visible or (store_mode == :windowed and content_kind == :buffer and not scroll.wrap_on)

    {visible, retain_source}
  end

  defp cursor_presentation_visibility(
         _eligible,
         _on_screen,
         _col,
         _width,
         _scroll,
         _store_mode,
         _content_kind
       ),
       do: {false, false}

  defp adjust_cursor_col_for_shape(row, col, :block, visual_rows) do
    row_width = visual_rows |> Enum.at(row) |> visual_row_width()

    if row_width > 0 and col >= row_width do
      row_width - 1
    else
      col
    end
  end

  defp adjust_cursor_col_for_shape(_row, col, _shape, _visual_rows), do: col

  @spec visual_row_width(Row.t() | nil) :: non_neg_integer()
  defp visual_row_width(nil), do: 0
  defp visual_row_width(%Row{text: text}), do: Unicode.display_width(text)

  # ── Gutter ─────────────────────────────────────────────────────────────

  @spec build_gutter(
          WindowScroll.t(),
          Context.t(),
          RenderWindow.content_kind(),
          [visual_row_entry()],
          :windowed | {:resident, non_neg_integer()},
          non_neg_integer() | nil,
          [visual_row_entry()],
          %{optional(Row.row_id()) => :added | :removed}
        ) :: Gutter.t() | nil
  defp build_gutter(
         %WindowScroll{} = scroll,
         %Context{} = ctx,
         content_kind,
         visual_entries,
         row_store_mode,
         frame_seq,
         authorship_entries,
         review_marks
       )
       when content_kind in [:buffer, :agent_chat] do
    %WindowScroll{
      win_layout: %{content: {content_row, content_col, full_width, content_height}},
      cursor_line: cursor_line,
      snapshot: snapshot,
      content_w: _content_w,
      line_number_style: line_number_style,
      is_active: is_active
    } = scroll

    win_id = scroll.window.id

    line_count = max(snapshot.line_count, 0)

    metrics = gutter_metrics(scroll, :buffer)
    line_number_width = metrics.line_number_width
    sign_col_width = metrics.sign_col_width

    %Gutter{
      window_id: win_id,
      content_row: content_row,
      content_col: content_col,
      content_height: content_height,
      is_active: is_active,
      content_width: full_width,
      cursor_line: max(cursor_line, 0),
      cursor_diagnostic:
        if(is_active and content_kind == :buffer,
          do: WindowDiagnostics.cursor_message(ctx.diagnostics, max(cursor_line, 0))
        ),
      diagnostic_overview: diagnostic_overview(ctx.diagnostics, content_kind),
      line_number_style: line_number_style,
      line_number_width: line_number_width,
      sign_col_width: sign_col_width,
      entries: build_gutter_entries(scroll, ctx, line_count, visual_entries, row_store_mode),
      review_marks: review_marks,
      authorship:
        gutter_authorship(scroll, content_kind, authorship_entries, row_store_mode, frame_seq)
    }
  end

  defp build_gutter(
         _scroll,
         _ctx,
         _content_kind,
         _visual_entries,
         _mode,
         _frame_seq,
         _authorship_entries,
         _review_marks
       ),
       do: nil

  # Selected marks are sparse. Derive the retained resident IDs from the very
  # same line identity and placement slots as compose_virtual_rows/5, not from
  # visible-line ranks or a second slot allocator. Windowed marks use the
  # exact allocated slots and row payload of this frame.
  @spec review_marks(
          SourceProjection.t() | nil,
          WindowScroll.t(),
          Context.t(),
          :windowed | {:resident, non_neg_integer()},
          {[visual_row_entry()], retain_ctx()}
        ) :: %{optional(Row.row_id()) => :added | :removed}
  defp review_marks(projection, scroll, ctx, mode, {entries, retain_ctx}) do
    if SourceProjection.observed?(projection, scroll.window, scroll.snapshot) do
      case mode do
        {:resident, _} ->
          resident_review_marks(projection, frame_layout(scroll), retain_ctx)

        :windowed ->
          windowed_review_marks(projection, ctx.decorations, entries, retain_ctx)
      end
    else
      %{}
    end
  end

  @spec resident_review_marks(SourceProjection.t(), RowLayout.t(), retain_ctx()) :: map()
  defp resident_review_marks(projection, layout, retain_ctx) do
    marks =
      Map.new(projection.added, fn line ->
        {_, head, _, _} = RowLayout.store_wire_group(layout, line)
        kind = if head == :line, do: :normal, else: :fold_start
        {Row.stable_id(kind, durable_source_id(retain_ctx, line)), :added}
      end)

    anchors = MapSet.new(projection.removed, fn %{anchor: {line, _}} -> line end)

    Enum.reduce(anchors, marks, fn line, marks ->
      {above, below} = RowLayout.virtual_lines(layout, line)
      source_id = durable_source_id(retain_ctx, line)

      for {placement, rows} <- [above: above, below: below],
          {%{group: :task_review_source}, ordinal} <- Enum.with_index(rows),
          reduce: marks do
        marks ->
          row_id =
            Row.stable_decoration_id(:virtual_line, source_id, virtual_slot(placement, ordinal))

          Map.put(marks, row_id, :removed)
      end
    end)
  end

  @spec windowed_review_marks(
          SourceProjection.t(),
          Decorations.t(),
          [visual_row_entry()],
          retain_ctx()
        ) ::
          map()
  defp windowed_review_marks(projection, decorations, entries, retain_ctx) do
    added = MapSet.new(projection.added)

    removed =
      for %{group: :task_review_source, anchor: {line, _}, id: id} <- decorations.virtual_texts,
          {:ok, slot} <- [Map.fetch(retain_ctx.decoration_slots, {line, :virtual_line, id})],
          into: MapSet.new() do
        Row.stable_decoration_id(:virtual_line, durable_source_id(retain_ctx, line), slot)
      end

    Enum.reduce(entries, %{}, fn %{row: row}, marks ->
      cond do
        MapSet.member?(removed, row.row_id) ->
          Map.put(marks, row.row_id, :removed)

        row.row_type in [:normal, :fold_start] and MapSet.member?(added, row.buf_line) ->
          Map.put(marks, row.row_id, :added)

        true ->
          marks
      end
    end)
  end

  # Diagnostics stay out of the gutter's columns (docs/design/marks.md); the gutter
  # carries the whole document's marks only for the frontend's scrollbar overview.
  @spec diagnostic_overview(WindowDiagnostics.t(), RenderWindow.content_kind()) ::
          Gutter.diagnostic_overview()
  defp diagnostic_overview(%WindowDiagnostics{overview: []}, _content_kind), do: nil

  defp diagnostic_overview(%WindowDiagnostics{revision: revision, overview: marks}, :buffer),
    do: {revision, marks}

  defp diagnostic_overview(_diagnostics, _content_kind), do: nil

  @spec gutter_authorship(
          WindowScroll.t(),
          RenderWindow.content_kind(),
          [visual_row_entry()],
          term(),
          non_neg_integer() | nil
        ) ::
          Authorship.t() | nil
  defp gutter_authorship(
         %WindowScroll{
           window: %{render_cache: %{review_lease: {buffer, version, _} = lease} = cache},
           snapshot: %{version: version, line_count: line_count}
         },
         :buffer,
         visual_entries,
         row_store_mode,
         frame_seq
       ) do
    ranges = authorship_ranges(row_store_mode, visual_entries, line_count)
    coverage = if match?({:resident, _}, row_store_mode), do: :resident, else: :windowed

    case {cache.gutter_authorship, cache.pending_review_damage, coverage} do
      {%Authorship{lease: ^lease, ranges: ^ranges, coverage: ^coverage} = authorship, _, _} ->
        authorship

      {%Authorship{lease: base, coverage: :resident} = previous, {:since, base, semantic},
       :resident} ->
        deltas = cache.pending_edit_deltas
        damage = ReviewDamage.merge_ranges(semantic, ReviewDamage.topology_ranges(deltas))

        {damage, observed} = fetch_gutter_repairs!(buffer, lease, damage, version)

        Authorship.patch(
          previous,
          {gutter_revision(frame_seq), lease, ranges},
          damage,
          observed,
          deltas
        )

      {%Authorship{lease: ^lease, coverage: :windowed} = previous, _, :windowed} ->
        reuse_windowed_authorship(previous, buffer, ranges, version, frame_seq)

      {_, _, :windowed} ->
        {covered, regions} = fetch_gutter_repairs!(buffer, lease, ranges, version)
        Authorship.new(gutter_revision(frame_seq), lease, covered, regions, :windowed)

      _reset_or_windowed ->
        regions = fetch_gutter_authorship!(buffer, lease, ranges, version)

        Authorship.new(
          gutter_revision(frame_seq),
          lease,
          ranges,
          regions,
          coverage
        )
    end
  end

  defp gutter_authorship(_scroll, _content_kind, _visual_entries, _mode, _frame_seq), do: nil

  # Like the text presentation, an authored projection belongs to one renderer submission.
  @spec gutter_revision(non_neg_integer() | nil) :: pos_integer()
  defp gutter_revision(nil), do: System.unique_integer([:positive, :monotonic])
  defp gutter_revision(frame_seq), do: frame_seq + 1

  @spec reuse_windowed_authorship(
          Authorship.t(),
          pid(),
          [RendererConsume.line_range()],
          non_neg_integer(),
          non_neg_integer() | nil
        ) :: Authorship.t()
  defp reuse_windowed_authorship(previous, buffer, ranges, version, frame_seq) do
    case ReviewDamage.missing_ranges(ranges, previous.ranges) do
      [] ->
        previous

      missing ->
        {fresh_ranges, fresh} = fetch_gutter_repairs!(buffer, previous.lease, missing, version)
        cached = Authorship.overlapping(previous, ranges)
        retained = ReviewDamage.merge_ranges(pending_extents(cached), fresh_ranges)
        covered = ReviewDamage.merge_ranges(ranges, retained)
        regions = Enum.uniq(fresh ++ Authorship.overlapping(previous, covered))
        Authorship.new(gutter_revision(frame_seq), previous.lease, covered, regions, :windowed)
    end
  end

  @spec pending_extents([RendererConsume.review_region()]) :: [RendererConsume.line_range()]
  defp pending_extents(regions),
    do: for({:text, _unit, {first, _}, last} <- regions, do: {first, last})

  @spec fetch_gutter_repairs!(
          pid(),
          RendererConsume.review_lease(),
          [RendererConsume.line_range()],
          non_neg_integer()
        ) :: {[RendererConsume.line_range()], [RendererConsume.review_region()]}
  defp fetch_gutter_repairs!(_buffer, _lease, [], _version), do: {[], []}

  defp fetch_gutter_repairs!(buffer, lease, damage, version) do
    observed = fetch_gutter_authorship!(buffer, lease, damage, version)
    expanded = ReviewDamage.merge_ranges(damage, pending_extents(observed))

    if expanded == damage,
      do: {damage, observed},
      else: fetch_gutter_repairs!(buffer, lease, expanded, version)
  end

  @spec fetch_gutter_authorship!(
          pid(),
          RendererConsume.review_lease(),
          [RendererConsume.line_range()],
          non_neg_integer()
        ) :: [RendererConsume.review_region()]
  defp fetch_gutter_authorship!(buffer, lease, ranges, version) do
    case Buffer.render_review_regions(buffer, lease, ranges) do
      {:ok, regions} ->
        regions

      :stale ->
        raise MingaEditor.Renderer.StaleBufferError, buffer: buffer, expected_version: version
    end
  catch
    :exit, {reason, {GenServer, :call, _}} when reason != :timeout ->
      raise MingaEditor.Renderer.StaleBufferError, buffer: buffer, expected_version: version
  end

  @spec authorship_ranges(term(), [visual_row_entry()], pos_integer()) ::
          [RendererConsume.line_range()]
  defp authorship_ranges({:resident, _count}, _entries, line_count), do: [{0, line_count - 1}]

  defp authorship_ranges(:windowed, visual_entries, _line_count) do
    visual_entries
    |> Enum.reduce([], fn
      %{row: %{row_type: kind}}, ranges when kind in [:virtual_line, :block] ->
        ranges

      %{buf_line: line}, ranges ->
        case ranges do
          [{first, last} | rest] when line <= last + 1 ->
            [{first, max(last, line)} | rest]

          _ ->
            [{line, line} | ranges]
        end
    end)
    |> Enum.reverse()
  end

  @spec build_geometry(state(), WindowScroll.t(), RenderWindow.content_kind(), term()) ::
          PaneGeometry.t()
  defp build_geometry(state, %WindowScroll{} = scroll, content_kind, mode) do
    metrics = gutter_metrics(scroll, content_kind)
    gutter_width = GutterMetrics.total_width(metrics)
    content_rect = scroll.win_layout.content
    total_rect = Map.get(scroll.win_layout, :total, content_rect)
    {row, col, width, height} = content_rect
    gutter_rect = {row, col, min(gutter_width, width), height}
    text_col = col + min(gutter_width, width)
    text_width = max(width - gutter_width, 0)
    text_rect = {row, text_col, text_width, height}

    %PaneGeometry{
      window_id: scroll.window.id,
      total_rect: total_rect,
      content_rect: content_rect,
      text_rect: text_rect,
      gutter_rect: gutter_rect,
      clip_rect: text_rect,
      viewport: viewport_summary(scroll, text_width, mode),
      gutter_metrics: metrics,
      hit_regions: hit_regions(state, scroll, text_rect, gutter_rect, metrics)
    }
  end

  @spec horizontal_pan_limit([VisualRow.t()], pos_integer() | nil) :: non_neg_integer()
  defp horizontal_pan_limit(_rows, nil), do: 0

  defp horizontal_pan_limit(rows, width) do
    widest = Enum.reduce(rows, 0, fn row, acc -> max(row.row_width, acc) end)
    min(max(widest - width, 0), 0xFFFF)
  end

  @spec horizontal_aperture(
          WindowScroll.t(),
          ResidentBuild.t() | nil,
          RenderWindow.content_kind(),
          term()
        ) :: pos_integer() | nil
  defp horizontal_aperture(
         %WindowScroll{wrap_on: false, content_w: width} = scroll,
         resident,
         :buffer,
         %{frontend_type: :tui}
       )
       when width > 1 do
    # Go fits its scrollbar against the number of rows that show, rather than
    # the number of source lines. A resident store can add or hide rows.
    total_rows =
      case resident do
        %ResidentBuild{layout: layout} -> RowLayout.total_rows(layout)
        nil -> scroll.snapshot.line_count
      end

    if total_rows > Viewport.content_rows(scroll.viewport), do: width - 1, else: width
  end

  defp horizontal_aperture(%WindowScroll{wrap_on: false, content_w: width}, _, :buffer, _),
    do: width

  defp horizontal_aperture(_scroll, _resident, _content_kind, _capabilities), do: nil

  @spec gutter_metrics(WindowScroll.t(), RenderWindow.content_kind()) :: GutterMetrics.t()
  defp gutter_metrics(%WindowScroll{win_layout: %{review_text: true}}, _content_kind),
    do: %GutterMetrics{line_number_width: 0, sign_col_width: 0}

  defp gutter_metrics(%WindowScroll{} = scroll, content_kind)
       when content_kind in [:buffer, :agent_chat] do
    line_count = max(scroll.snapshot.line_count, 0)

    line_number_width =
      if scroll.line_number_style == :none, do: 0, else: Viewport.gutter_width(line_count)

    %GutterMetrics{
      line_number_width: line_number_width,
      sign_col_width: EditorGutter.sign_column_width() + EditorGutter.fold_column_width()
    }
  end

  defp gutter_metrics(_scroll, _content_kind) do
    %GutterMetrics{line_number_width: 0, sign_col_width: 0}
  end

  @spec viewport_summary(WindowScroll.t(), non_neg_integer(), term()) :: RenderViewport.t()
  defp viewport_summary(%WindowScroll{} = scroll, text_width, mode) do
    %RenderViewport{
      top: published_top(scroll),
      left: scroll.viewport.left,
      rows: Viewport.content_rows(scroll.viewport),
      cols: text_width,
      total_lines: max(scroll.snapshot.line_count, 0),
      visual_row_offset: presentation_offset(scroll),
      total_visual_rows: total_visual_rows(scroll, mode)
    }
  end

  # The top a frontend is told is a source line. A windowed pane that reads a display map keeps its own top as a
  # count of visible lines, so it publishes the first source line it shows. Every other pane's top is already a
  # line: a resident pane's was converted from its rank, and a wrapped pane names a line.
  @spec published_top(WindowScroll.t()) :: non_neg_integer()
  defp published_top(%WindowScroll{wrap_on: false, visible_line_map: [{line, _kind} | _]}),
    do: line

  defp published_top(%WindowScroll{} = scroll), do: scroll.viewport.top

  # A display-map payload starts at the viewport itself, not at the start of its first group.
  # Keep the group offset in the editor viewport for the next scroll and hit test, but don't ask
  # frontends to skip rows the display map already removed.
  defp presentation_offset(%WindowScroll{visible_line_map: visible_line_map})
       when visible_line_map != nil,
       do: 0

  defp presentation_offset(scroll), do: scroll.viewport.visual_row_offset

  @spec total_visual_rows(WindowScroll.t(), term()) :: non_neg_integer()
  defp total_visual_rows(_scroll, {:resident, total}), do: total

  defp total_visual_rows(%WindowScroll{total_visual_rows: total}, :windowed)
       when is_integer(total) and total > 0, do: total

  defp total_visual_rows(
         %WindowScroll{visible_line_map: %DisplayMap{}, snapshot: snapshot},
         :windowed
       ),
       do: max(snapshot.line_count, 0)

  defp total_visual_rows(%WindowScroll{wrap_on: false, snapshot: snapshot}, :windowed),
    do: max(snapshot.line_count, 0)

  defp total_visual_rows(%WindowScroll{}, :windowed), do: 0

  @spec hit_regions(
          state(),
          WindowScroll.t(),
          PaneGeometry.rect(),
          PaneGeometry.rect(),
          GutterMetrics.t()
        ) :: [HitRegion.t()]
  defp hit_regions(state, scroll, text_rect, gutter_rect, %GutterMetrics{} = metrics) do
    window_id = scroll.window.id

    [text_hit_region(window_id, text_rect)] ++
      gutter_hit_regions(window_id, gutter_rect, metrics) ++
      file_label_hit_regions(scroll.win_layout, window_id) ++
      status_bar_hit_regions(state, window_id) ++
      divider_hit_regions(state, window_id)
  end

  @spec file_label_hit_regions(Layout.window_layout(), non_neg_integer()) :: [HitRegion.t()]
  defp file_label_hit_regions(%{file_label: rect}, window_id) do
    [
      %HitRegion{
        kind: :file_label,
        rect: rect,
        window_id: window_id,
        target: %{window_id: window_id}
      }
    ]
  end

  defp file_label_hit_regions(_layout, _window_id), do: []

  @spec text_hit_region(non_neg_integer(), PaneGeometry.rect()) :: HitRegion.t()
  defp text_hit_region(window_id, rect) do
    %HitRegion{kind: :text, rect: rect, window_id: window_id, target: %{window_id: window_id}}
  end

  @spec gutter_hit_regions(non_neg_integer(), PaneGeometry.rect(), GutterMetrics.t()) :: [
          HitRegion.t()
        ]
  defp gutter_hit_regions(_window_id, {_row, _col, 0, _height}, _metrics), do: []

  defp gutter_hit_regions(
         window_id,
         {row, col, width, height} = gutter_rect,
         %GutterMetrics{} = metrics
       ) do
    # The gutter reads number, sign, fold mark: the fold control is the last sign-and-fold cell, after the number.
    fold_col = col + metrics.line_number_width + max(metrics.sign_col_width - 1, 0)
    fold_width = if metrics.sign_col_width > 0 and fold_col < col + width, do: 1, else: 0

    [
      %HitRegion{
        kind: :gutter,
        rect: gutter_rect,
        window_id: window_id,
        target: %{window_id: window_id}
      },
      %HitRegion{
        kind: :fold_control,
        rect: {row, fold_col, fold_width, height},
        window_id: window_id,
        target: %{window_id: window_id}
      }
    ]
    |> Enum.reject(fn %HitRegion{rect: {_row, _col, region_width, region_height}} ->
      region_width == 0 or region_height == 0
    end)
  end

  @spec status_bar_hit_regions(state(), non_neg_integer()) :: [HitRegion.t()]
  defp status_bar_hit_regions(state, window_id) do
    case Layout.get(state).status_bar do
      nil ->
        []

      rect ->
        [
          %HitRegion{
            kind: :status_bar,
            rect: rect,
            window_id: window_id,
            target: %{window_id: window_id}
          }
        ]
    end
  end

  @spec divider_hit_regions(state(), non_neg_integer()) :: [HitRegion.t()]
  defp divider_hit_regions(state, window_id) do
    layout = Layout.get(state)
    windows = state.windows

    verticals =
      if windows.tree == nil do
        []
      else
        collect_vertical_dividers(windows.tree, layout.editor_area)
      end

    horizontals =
      Enum.map(layout.horizontal_separators, fn {row, col, width} ->
        {row, col, width, 1}
      end)

    Enum.map(verticals ++ horizontals, fn rect ->
      %HitRegion{
        kind: :divider,
        rect: rect,
        window_id: window_id,
        target: %{window_id: window_id}
      }
    end)
  end

  @spec collect_vertical_dividers(WindowTree.t(), Layout.rect()) :: [PaneGeometry.rect()]
  defp collect_vertical_dividers({:leaf, _id}, _rect), do: []

  defp collect_vertical_dividers(
         {:split, :vertical, left, right, size},
         {row, col, width, height}
       ) do
    usable = width - 1
    left_width = WindowTree.clamp_size(size, usable)
    right_width = max(usable - left_width, 1)
    separator_col = col + left_width

    [{row, separator_col, 1, height}] ++
      collect_vertical_dividers(left, {row, col, left_width, height}) ++
      collect_vertical_dividers(right, {row, separator_col + 1, right_width, height})
  end

  defp collect_vertical_dividers(
         {:split, :horizontal, top, bottom, size},
         {row, col, width, height}
       ) do
    top_height = WindowTree.clamp_size(size, height)
    bottom_height = max(height - top_height, 1)

    collect_vertical_dividers(top, {row, col, width, top_height}) ++
      collect_vertical_dividers(bottom, {row + top_height, col, width, bottom_height})
  end

  # A closed fold's first line shows the closed-fold control, as its row does in a windowed pane.
  @spec resident_gutter_kind(RowLayout.role()) :: :normal | {:fold_start, pos_integer()}
  defp resident_gutter_kind({:header, hidden}), do: {:fold_start, hidden}
  defp resident_gutter_kind(_role), do: :normal

  @spec build_gutter_entries(
          WindowScroll.t(),
          Context.t(),
          non_neg_integer(),
          [visual_row_entry()],
          :windowed | {:resident, non_neg_integer()}
        ) :: [GutterEntry.t()] | ResidentRows.t()

  defp build_gutter_entries(scroll, ctx, line_count, _entries, {:resident, _visual_count}) do
    fold_ranges = scroll.window.fold_ranges
    fold_start_lines = MapSet.new(fold_ranges, & &1.start_line)
    fold_end_by_start = Map.new(fold_ranges, &{&1.start_line, &1.end_line})
    layout = frame_layout(scroll)
    closed_fold_lines = for {first, _last} <- RowLayout.folds(layout), do: first

    # Normal rows have no sign by default; only semantic exceptions need stored entries.
    annotation_lines =
      for annotation <- ctx.decorations.annotations,
          annotation.kind == :gutter_icon,
          do: annotation.line

    overrides =
      (Map.keys(ctx.git_signs) ++
         MapSet.to_list(fold_start_lines) ++ closed_fold_lines ++ annotation_lines)
      |> Enum.uniq()
      |> Enum.filter(&(&1 >= 0 and &1 < line_count))
      |> Enum.sort()
      |> Enum.map(fn line ->
        resolve_gutter_entry(
          {line, resident_gutter_kind(RowLayout.role(layout, line))},
          fold_start_lines,
          fold_end_by_start,
          ctx,
          line_count
        )
      end)

    %ResidentRows{
      content_epoch: scroll.content_epoch,
      line_count: line_count,
      overrides: overrides
    }
  end

  defp build_gutter_entries(_scroll, _ctx, 0, _visual_entries, :windowed), do: []

  defp build_gutter_entries(
         %WindowScroll{} = scroll,
         %Context{} = ctx,
         line_count,
         visual_entries,
         :windowed
       ) do
    fold_ranges = scroll.window.fold_ranges
    fold_start_lines = MapSet.new(fold_ranges, & &1.start_line)
    fold_end_by_start = Map.new(fold_ranges, fn range -> {range.start_line, range.end_line} end)

    Enum.map(visual_entries, fn entry ->
      entry
      |> visual_gutter_entry()
      |> resolve_gutter_entry(fold_start_lines, fold_end_by_start, ctx, line_count)
    end)
  end

  @spec visual_gutter_entry(visual_row_entry()) :: {non_neg_integer(), term()}
  defp visual_gutter_entry(%{buf_line: buf_line, row: %Row{row_type: row_type}}),
    do: {buf_line, row_type}

  @spec resolve_gutter_entry(
          {non_neg_integer(), term()},
          MapSet.t(non_neg_integer()),
          %{non_neg_integer() => non_neg_integer()},
          Context.t(),
          non_neg_integer()
        ) :: GutterEntry.t()
  defp resolve_gutter_entry(
         {buf_line, :wrap_continuation},
         _fold_start_lines,
         _fold_end_by_start,
         _ctx,
         _line_count
       ) do
    blank_gutter_entry(buf_line, :wrap_continuation)
  end

  defp resolve_gutter_entry(
         {buf_line, row_type},
         _fold_start_lines,
         _fold_end_by_start,
         _ctx,
         _line_count
       )
       when row_type in [:virtual_line, :block] do
    blank_gutter_entry(buf_line, :blank)
  end

  defp resolve_gutter_entry(
         {buf_line, row_type},
         fold_start_lines,
         fold_end_by_start,
         ctx,
         line_count
       )
       when buf_line < line_count do
    sign_type = resolve_git_sign(buf_line, ctx.git_signs)
    display_type = resolve_display_type(row_type, fold_start_lines, buf_line)
    fold_end_line = Map.get(fold_end_by_start, buf_line, 0xFFFF_FFFF)

    case sign_type do
      :none ->
        resolve_annotation_entry(buf_line, display_type, fold_end_line, ctx.decorations)

      _ ->
        %GutterEntry{
          buf_line: buf_line,
          display_type: display_type,
          sign_type: sign_type,
          fold_end_line: fold_end_line
        }
    end
  end

  defp resolve_gutter_entry(
         {buf_line, _row_type},
         _fold_start_lines,
         _fold_end_by_start,
         _ctx,
         _line_count
       ) do
    blank_gutter_entry(buf_line, :normal)
  end

  @spec blank_gutter_entry(non_neg_integer(), GutterEntry.display_type()) :: GutterEntry.t()
  defp blank_gutter_entry(buf_line, display_type) do
    %GutterEntry{
      buf_line: buf_line,
      display_type: display_type,
      sign_type: :none,
      fold_end_line: 0xFFFF_FFFF
    }
  end

  @spec resolve_display_type(term(), MapSet.t(non_neg_integer()), non_neg_integer()) ::
          GutterEntry.display_type()
  defp resolve_display_type(:fold_start, _fold_start_lines, _buf_line), do: :fold_start
  defp resolve_display_type({:fold_start, _hidden}, _fold_start_lines, _buf_line), do: :fold_start

  defp resolve_display_type({:decoration_fold, _fold}, _fold_start_lines, _buf_line),
    do: :fold_start

  defp resolve_display_type(:normal, fold_start_lines, buf_line) do
    if MapSet.member?(fold_start_lines, buf_line), do: :fold_open, else: :normal
  end

  defp resolve_display_type(_row_type, _fold_start_lines, _buf_line), do: :normal

  @spec resolve_annotation_entry(
          non_neg_integer(),
          GutterEntry.display_type(),
          non_neg_integer(),
          Decorations.t()
        ) :: GutterEntry.t()
  defp resolve_annotation_entry(
         buf_line,
         display_type,
         fold_end_line,
         %Decorations{} = decorations
       ) do
    decorations
    |> Decorations.annotations_for_line(buf_line)
    |> Enum.filter(fn ann -> ann.kind == :gutter_icon end)
    |> annotation_gutter_entry(buf_line, display_type, fold_end_line)
  end

  @spec annotation_gutter_entry(
          [Decorations.LineAnnotation.t()],
          non_neg_integer(),
          GutterEntry.display_type(),
          non_neg_integer()
        ) :: GutterEntry.t()
  defp annotation_gutter_entry([], buf_line, display_type, fold_end_line) do
    %GutterEntry{
      buf_line: buf_line,
      display_type: display_type,
      sign_type: :none,
      fold_end_line: fold_end_line
    }
  end

  defp annotation_gutter_entry([ann | _], buf_line, display_type, fold_end_line) do
    %GutterEntry{
      buf_line: buf_line,
      display_type: display_type,
      sign_type: :annotation,
      fold_end_line: fold_end_line,
      sign_fg: ann.fg,
      sign_text: String.slice(ann.text, 0, 2)
    }
  end

  # Only Git takes the sign cell. Diagnostics never replace it: they are underlines in the
  # text and marks on the scrollbar overview (docs/design/marks.md, "Diagnostics").
  @spec resolve_git_sign(non_neg_integer(), %{non_neg_integer() => atom()}) ::
          GutterEntry.sign_type()
  defp resolve_git_sign(buf_line, git_signs) do
    case Map.get(git_signs, buf_line) do
      :added -> :git_added
      :modified -> :git_modified
      :removed -> :git_removed
      :deleted -> :git_deleted
      _ -> :none
    end
  end

  # ── Cursorline ─────────────────────────────────────────────────────────

  @spec build_cursorline(non_neg_integer(), non_neg_integer(), boolean(), boolean(), Context.t()) ::
          Cursorline.t() | nil
  defp build_cursorline(_content_row, _cursor_row, false, _on_screen?, _ctx), do: nil

  # The cursor has scrolled off-viewport (#2684): no cursorline, so it disappears
  # with its line instead of ghosting at the edge row, and returns on scroll-back.
  defp build_cursorline(_content_row, _cursor_row, true, false, _ctx), do: nil

  defp build_cursorline(content_row, cursor_row, true, true, %Context{cursorline_bg: bg})
       when is_integer(bg), do: %Cursorline{row: content_row + cursor_row, bg_rgb: bg}

  defp build_cursorline(_content_row, _cursor_row, true, true, %Context{}),
    do: Cursorline.disabled()

  # ── Indent guides ──────────────────────────────────────────────────────

  @spec build_indent_guides(WindowScroll.t(), Context.t(), RenderWindow.content_kind(), [
          visual_row_entry()
        ]) ::
          IndentGuides.t()
  defp build_indent_guides(%WindowScroll{} = scroll, _ctx, content_kind, _entries)
       when content_kind != :buffer,
       do: IndentGuides.empty(scroll.window.id)

  defp build_indent_guides(%WindowScroll{} = scroll, %Context{} = ctx, :buffer, entries) do
    if indent_guides_enabled?() do
      lines = Enum.map(entries, &VisualRow.guide_source_line/1)

      {guides, levels} = IndentGuide.compute_with_levels(lines, ctx.tab_width, ctx.cursor_col)
      indent_guides_from_guides(scroll.window.id, ctx.tab_width, guides, levels)
    else
      IndentGuides.empty(scroll.window.id)
    end
  end

  @spec indent_guides_enabled?() :: boolean()
  defp indent_guides_enabled? do
    Config.get(:indent_guides)
  catch
    :exit, _ -> true
  end

  @spec indent_guides_from_guides(non_neg_integer(), pos_integer(), [IndentGuide.guide()], [
          non_neg_integer()
        ]) :: IndentGuides.t()
  defp indent_guides_from_guides(win_id, tab_width, [], _levels),
    do: %IndentGuides{
      window_id: win_id,
      tab_width: tab_width,
      active_guide_col: 0xFFFF,
      guide_cols: [],
      line_indent_levels: []
    }

  defp indent_guides_from_guides(win_id, tab_width, guides, levels) do
    active_guide = Enum.find(guides, fn guide -> guide.active end)
    active_col = if active_guide, do: active_guide.col, else: 0xFFFF

    %IndentGuides{
      window_id: win_id,
      tab_width: tab_width,
      active_guide_col: active_col,
      guide_cols: Enum.map(guides, & &1.col),
      line_indent_levels: levels
    }
  end

  # ── Overlays ───────────────────────────────────────────────────────────

  @spec build_selection(
          Selection.visual_selection(),
          Viewport.t(),
          pos_integer(),
          [visual_row_entry()],
          boolean()
        ) :: Selection.t() | nil
  defp build_selection(selection, viewport, visible_rows, _visual_entries, false) do
    Selection.from_visual_selection(
      selection,
      viewport.top,
      visible_rows,
      viewport.left,
      viewport.cols
    )
  end

  defp build_selection(nil, _viewport, _visible_rows, _visual_entries, true), do: nil

  defp build_selection(
         {:char, {sl, sc}, {el, ec}},
         _viewport,
         _visible_rows,
         visual_entries,
         true
       ) do
    build_wrapped_char_selection(sl, sc, el, ec, visual_entries)
  end

  defp build_selection(
         {:line, start_line, end_line},
         _viewport,
         _visible_rows,
         visual_entries,
         true
       ) do
    build_wrapped_line_selection(start_line, end_line, visual_entries)
  end

  @spec accessibility_selection_ranges(
          Selection.visual_selection(),
          [visual_row_entry()]
        ) :: [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  defp accessibility_selection_ranges(nil, _entries), do: []

  defp accessibility_selection_ranges(
         {:char, {start_line, start_byte}, {end_line, end_byte}},
         entries
       ) do
    # If the endpoint source line is not visible, all selected visible lines
    # end at their own source boundary.
    end_exclusive =
      case Enum.find(entries, &(&1.buf_line == end_line)) do
        nil -> end_byte
        entry -> VisualRow.source_character_end(entry, end_byte)
      end

    entries
    |> Enum.filter(&source_selection_entry?(&1, start_line, end_line))
    |> Enum.flat_map(fn entry ->
      accessibility_char_range(entry, start_line, start_byte, end_line, end_exclusive)
    end)
  end

  defp accessibility_selection_ranges({:line, start_line, end_line}, entries) do
    entries
    |> Enum.filter(&source_selection_entry?(&1, start_line, end_line))
    |> Enum.map(fn entry ->
      {entry.display_row, 0, utf16_offset(entry.row.text, byte_size(entry.row.text))}
    end)
  end

  @spec source_selection_entry?(visual_row_entry(), non_neg_integer(), non_neg_integer()) ::
          boolean()
  defp source_selection_entry?(%VisualRow{row: %Row{row_type: row_type}}, _start, _end)
       when row_type in [:virtual_line, :block],
       do: false

  defp source_selection_entry?(%VisualRow{buf_line: line}, start_line, end_line),
    do: line >= start_line and line <= end_line

  @spec accessibility_char_range(
          visual_row_entry(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  defp accessibility_char_range(entry, start_line, start_byte, end_line, end_exclusive) do
    range_start = if entry.buf_line == start_line, do: start_byte, else: entry.source_start_byte
    range_end = if entry.buf_line == end_line, do: end_exclusive, else: entry.source_end_byte
    selected_start = max(range_start, entry.source_start_byte)
    selected_end = min(range_end, entry.source_end_byte)
    start_clipped = entry.buf_line != start_line or range_start < entry.source_start_byte
    end_clipped = entry.buf_line != end_line or range_end > entry.source_end_byte

    accessibility_entry_utf16_range(
      entry,
      selected_start,
      selected_end,
      start_clipped,
      end_clipped
    )
  end

  @spec accessibility_entry_utf16_range(
          visual_row_entry(),
          non_neg_integer(),
          non_neg_integer(),
          boolean(),
          boolean()
        ) :: [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  defp accessibility_entry_utf16_range(_entry, start_byte, end_byte, _start_clipped, _end_clipped)
       when end_byte <= start_byte,
       do: []

  defp accessibility_entry_utf16_range(
         entry,
         start_byte,
         end_byte,
         start_clipped,
         end_clipped
       ) do
    row_utf16 = utf16_offset(entry.row.text, byte_size(entry.row.text))
    indent_utf16 = max(row_utf16 - (entry.composed_end_utf16 - entry.composed_start_utf16), 0)

    start_utf16 =
      accessibility_composed_utf16(entry, start_byte, :start, indent_utf16, start_clipped)

    end_utf16 =
      accessibility_composed_utf16(entry, end_byte, :end, indent_utf16, end_clipped)

    if end_utf16 > start_utf16 do
      [{entry.display_row, min(start_utf16, row_utf16), min(end_utf16, row_utf16)}]
    else
      []
    end
  end

  @spec accessibility_composed_utf16(
          visual_row_entry(),
          non_neg_integer(),
          SourceOffsetMap.affinity(),
          non_neg_integer(),
          boolean()
        ) :: non_neg_integer()
  defp accessibility_composed_utf16(_entry, _source_byte, :start, _indent_utf16, true), do: 0

  defp accessibility_composed_utf16(entry, _source_byte, :end, _indent_utf16, true) do
    utf16_offset(entry.row.text, byte_size(entry.row.text))
  end

  defp accessibility_composed_utf16(entry, source_byte, affinity, indent_utf16, false) do
    composed_utf16 =
      SourceOffsetMap.source_to_composed_utf16(entry.source_offset_map, source_byte, affinity)

    composed_utf16
    |> Kernel.-(entry.composed_start_utf16)
    |> Kernel.+(indent_utf16)
    |> max(0)
    |> min(utf16_offset(entry.row.text, byte_size(entry.row.text)))
  end

  @spec accessibility_cursor(
          boolean(),
          {non_neg_integer(), non_neg_integer()},
          {non_neg_integer(), non_neg_integer()},
          visual_row_entry() | nil
        ) :: {non_neg_integer(), non_neg_integer()} | nil
  defp accessibility_cursor(false, _display, _source_position, _entry),
    do: nil

  defp accessibility_cursor(
         true,
         {row_index, _display_col},
         {_cursor_line, cursor_byte},
         %VisualRow{} = entry
       ) do
    row_utf16 = utf16_offset(entry.row.text, byte_size(entry.row.text))
    indent_utf16 = max(row_utf16 - (entry.composed_end_utf16 - entry.composed_start_utf16), 0)

    cursor_utf16 =
      entry
      |> cursor_composed_utf16(cursor_byte)
      |> Kernel.-(entry.composed_start_utf16)
      |> Kernel.+(indent_utf16)
      |> max(0)
      |> min(row_utf16)

    {row_index, cursor_utf16}
  end

  defp accessibility_cursor(true, _display, _source_position, nil), do: nil

  @spec utf16_offset(String.t(), non_neg_integer()) :: non_neg_integer()
  defp utf16_offset(text, byte_offset) do
    text
    |> binary_part(0, min(byte_offset, byte_size(text)))
    |> utf16_units(0)
  end

  defp utf16_units(<<>>, units), do: units

  defp utf16_units(<<cp::utf8, rest::binary>>, units),
    do: utf16_units(rest, units + if(cp > 0xFFFF, do: 2, else: 1))

  @spec build_search_matches(
          [Minga.Editing.Search.Match.t()],
          Minga.Editing.Search.Match.t() | nil,
          Viewport.t(),
          non_neg_integer(),
          [visual_row_entry()],
          boolean()
        ) :: [SearchMatch.t()]
  defp build_search_matches(
         matches,
         confirm_match,
         viewport,
         viewport_bottom,
         _visual_entries,
         false
       ) do
    SearchMatch.from_context_matches(matches, confirm_match, viewport.top, viewport_bottom)
  end

  defp build_search_matches(
         matches,
         confirm_match,
         _viewport,
         _viewport_bottom,
         visual_entries,
         true
       ) do
    Enum.flat_map(matches, fn %{line: line, col: col, length: len} = match ->
      project_byte_range(line, col, line, col + len, visual_entries, fn row,
                                                                        start_col,
                                                                        _end_row,
                                                                        end_col ->
        %SearchMatch{
          row: row,
          start_col: start_col,
          end_col: end_col,
          is_current: confirm_match != nil and match == confirm_match
        }
      end)
    end)
  end

  @spec build_diagnostic_ranges(
          WindowDiagnostics.t(),
          Viewport.t(),
          non_neg_integer(),
          [visual_row_entry()],
          boolean(),
          [String.t()] | DisplayMap.t(),
          non_neg_integer(),
          ResidentBuild.t() | nil
        ) :: [DiagnosticRange.t()]
  # Resident windows publish diagnostics through their resident semantic
  # layer. Per-frame overlay ranges are neither encoded nor fingerprinted for
  # them, so building those ranges would only repeat whole-URI work each frame.
  defp build_diagnostic_ranges(
         _diags,
         _viewport,
         _rows,
         _entries,
         _wrapped?,
         _lines,
         _first,
         %ResidentBuild{}
       ),
       do: []

  defp build_diagnostic_ranges(
         %WindowDiagnostics{} = diagnostics,
         viewport,
         visible_rows,
         visual_entries,
         wrapped?,
         lines,
         first_line,
         nil
       ) do
    {first_visible, last_visible} =
      visible_source_lines(viewport, visible_rows, visual_entries, wrapped?)

    case WindowDiagnostics.visible(diagnostics, first_visible, last_visible) do
      [] ->
        []

      visible ->
        line_cache = diagnostic_line_cache(visible, lines, first_line)

        if wrapped? do
          Enum.flat_map(visible, &diagnostic_to_wrapped_ranges(&1, visual_entries, line_cache))
        else
          viewport_bottom = viewport.top + visible_rows
          DiagnosticRange.from_diagnostics(visible, viewport.top, viewport_bottom, line_cache)
        end
    end
  end

  # Source lines a projection can touch. Unwrapped rows cover the viewport
  # lines; wrapped rows cover the visual entries' source lines.
  @spec visible_source_lines(Viewport.t(), non_neg_integer(), [visual_row_entry()], boolean()) ::
          {non_neg_integer(), integer()}
  defp visible_source_lines(viewport, visible_rows, _visual_entries, false),
    do: {viewport.top, viewport.top + max(visible_rows - 1, 0)}

  defp visible_source_lines(_viewport, _visible_rows, [], true), do: {0, -1}

  defp visible_source_lines(_viewport, _visible_rows, visual_entries, true) do
    visual_entries
    |> Enum.map(& &1.buf_line)
    |> Enum.min_max()
  end

  defp diagnostic_source(%WindowScroll{visible_line_map: %DisplayMap{} = page}), do: page
  defp diagnostic_source(%WindowScroll{lines: lines}), do: lines

  @spec diagnostic_line_cache(
          [Diagnostic.t()],
          [String.t()] | DisplayMap.t(),
          non_neg_integer()
        ) :: %{non_neg_integer() => String.t()}
  defp diagnostic_line_cache(diagnostics, lines, first_line) do
    diagnostics
    |> Enum.flat_map(fn diag -> [diag.range.start_line, diag.range.end_line] end)
    |> Enum.uniq()
    |> Map.new(fn line -> {line, diagnostic_source_line(line, lines, first_line)} end)
  end

  @spec diagnostic_source_line(
          non_neg_integer(),
          [String.t()] | DisplayMap.t(),
          non_neg_integer()
        ) ::
          String.t()
  defp diagnostic_source_line(line, %DisplayMap{} = page, _first_line),
    do: DisplayMap.source_text(page, line)

  defp diagnostic_source_line(line, lines, first_line), do: line_at(lines, line, first_line)

  @spec diagnostic_to_wrapped_ranges(Diagnostic.t(), [visual_row_entry()], %{
          non_neg_integer() => String.t()
        }) :: [DiagnosticRange.t()]
  defp diagnostic_to_wrapped_ranges(%Diagnostic{} = diag, visual_entries, line_cache) do
    {start_line, start_byte} =
      Diagnostic.start_position(diag, Map.get(line_cache, diag.range.start_line, ""))

    {end_line, end_byte} =
      Diagnostic.end_position(diag, Map.get(line_cache, diag.range.end_line, ""))

    project_byte_range(
      start_line,
      start_byte,
      end_line,
      end_byte,
      visual_entries,
      fn start_row, start_col, end_row, end_col ->
        %DiagnosticRange{
          start_row: start_row,
          start_col: start_col,
          end_row: end_row,
          end_col: end_col,
          severity: diag.severity
        }
      end
    )
  end

  # ── Document highlights ─────────────────────────────────────────────────

  @spec build_window_highlights(
          state(),
          WindowScroll.t(),
          :windowed | {:resident, non_neg_integer()},
          non_neg_integer(),
          [visual_row_entry()],
          boolean()
        ) :: [DocumentHighlight.t()]
  defp build_window_highlights(state, scroll, mode, bottom, entries, wrapped?) do
    hover = build_hover_highlights(state, scroll, entries)

    case mode do
      {:resident, _count} ->
        hover

      :windowed ->
        highlights = state.workspace.document_highlights
        build_document_highlights(highlights, scroll.viewport, bottom, entries, wrapped?) ++ hover
    end
  end

  @spec build_document_highlights(
          [Minga.LSP.DocumentHighlight.t()] | nil,
          Viewport.t(),
          non_neg_integer(),
          [visual_row_entry()],
          boolean()
        ) :: [DocumentHighlight.t()]
  defp build_document_highlights(nil, _viewport, _bottom, _visual_entries, _wrapped?), do: []
  defp build_document_highlights([], _viewport, _bottom, _visual_entries, _wrapped?), do: []

  defp build_document_highlights(highlights, viewport, viewport_bottom, _visual_entries, false) do
    highlights
    |> Enum.filter(fn hl ->
      hl.start_line < viewport_bottom and hl.end_line >= viewport.top
    end)
    |> Enum.map(fn hl ->
      %DocumentHighlight{
        start_row: hl.start_line - viewport.top,
        start_col: hl.start_col,
        end_row: hl.end_line - viewport.top,
        end_col: hl.end_col,
        kind: hl.kind
      }
    end)
  end

  defp build_document_highlights(highlights, _viewport, _viewport_bottom, visual_entries, true) do
    Enum.flat_map(highlights, fn hl ->
      project_range(
        hl.start_line,
        hl.start_col,
        hl.end_line,
        hl.end_col,
        visual_entries,
        fn start_row, start_col, end_row, end_col ->
          %DocumentHighlight{
            start_row: start_row,
            start_col: start_col,
            end_row: end_row,
            end_col: end_col,
            kind: hl.kind
          }
        end
      )
    end)
  end

  @spec build_hover_highlights(state(), WindowScroll.t(), [visual_row_entry()]) ::
          [DocumentHighlight.t()]
  defp build_hover_highlights(
         %{
           intent: %{
             frame: %{
               shell_state: %{
                 hover_popup: %HoverPopup{
                   code_source: %{window: window, buffer: buffer, version: version},
                   code_range: {{_, _}, {_, _}} = range,
                   pending_code: pending
                 }
               }
             }
           }
         },
         %{window: %{id: window, content: {:buffer, buffer}}, snapshot: %{version: version}},
         entries
       ) do
    case pending do
      {_ref, {[], []}} ->
        []

      _ ->
        project_hover_highlights(entries, range)
    end
  end

  defp build_hover_highlights(_state, _scroll, _entries), do: []

  @spec project_hover_highlights([visual_row_entry()], HoverPopup.code_range()) ::
          [DocumentHighlight.t()]
  defp project_hover_highlights(entries, {{start_line, start_byte}, {end_line, end_byte}}) do
    entries
    |> visual_entries_for_line_range(start_line, end_line)
    |> Enum.flat_map(fn entry ->
      {first, last} = entry_byte_bounds(entry, start_line, start_byte, end_line, end_byte)

      Enum.map(VisualRow.source_display_ranges(entry, first, last), fn {col, stop} ->
        %DocumentHighlight{
          start_row: entry.display_row,
          end_row: entry.display_row,
          start_col: col,
          end_col: stop,
          kind: :hover
        }
      end)
    end)
  end

  # ── Line annotations ──────────────────────────────────────────────────

  @spec build_annotations(
          Decorations.t(),
          non_neg_integer(),
          non_neg_integer(),
          [visual_row_entry()],
          boolean()
        ) :: [Annotation.t()]
  defp build_annotations(
         %Decorations{annotations: []},
         _top,
         _bottom,
         _visual_entries,
         _wrapped?
       ),
       do: []

  defp build_annotations(
         %Decorations{} = decorations,
         viewport_top,
         viewport_bottom,
         _visual_entries,
         false
       ) do
    decorations.annotations
    |> Enum.filter(fn ann ->
      ann.line >= viewport_top and ann.line < viewport_bottom
    end)
    |> Enum.sort_by(fn ann -> {ann.line, ann.priority} end)
    |> Enum.map(fn ann ->
      %Annotation{
        row: ann.line - viewport_top,
        kind: ann.kind,
        fg: ann.fg,
        bg: ann.bg,
        text: ann.text
      }
    end)
  end

  defp build_annotations(
         %Decorations{} = decorations,
         _viewport_top,
         _viewport_bottom,
         visual_entries,
         true
       ) do
    decorations.annotations
    |> Enum.sort_by(fn ann -> {ann.line, ann.priority} end)
    |> Enum.flat_map(fn ann ->
      case first_visual_entry_for_line(visual_entries, ann.line) do
        nil ->
          []

        entry ->
          [
            %Annotation{
              row: entry.display_row,
              kind: ann.kind,
              fg: ann.fg,
              bg: ann.bg,
              text: ann.text
            }
          ]
      end
    end)
  end

  @spec build_wrapped_char_selection(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [visual_row_entry()]
        ) :: Selection.t() | nil
  defp build_wrapped_char_selection(start_line, start_byte, end_line, end_byte, visual_entries) do
    selected_entries = visual_entries_for_line_range(visual_entries, start_line, end_line)

    with [_ | _] <- selected_entries,
         {start_entry, projected_start_byte} <-
           selection_start_entry(selected_entries, start_line, start_byte),
         {end_entry, projected_end_byte} <-
           selection_end_entry(selected_entries, end_line, end_byte) do
      %Selection{
        type: :char,
        start_row: start_entry.display_row,
        start_col: selection_visual_col(start_entry, projected_start_byte, :start),
        end_row: end_entry.display_row,
        end_col: selection_visual_col(end_entry, projected_end_byte, :end)
      }
    else
      _ -> nil
    end
  end

  @spec build_wrapped_line_selection(non_neg_integer(), non_neg_integer(), [visual_row_entry()]) ::
          Selection.t() | nil
  defp build_wrapped_line_selection(start_line, end_line, visual_entries) do
    case visual_entries_for_line_range(visual_entries, start_line, end_line) do
      [] ->
        nil

      entries ->
        start_entry = hd(entries)
        end_entry = Enum.at(entries, -1)

        %Selection{
          type: :line,
          start_row: start_entry.display_row,
          start_col: 0,
          end_row: end_entry.display_row,
          end_col: 0
        }
    end
  end

  @spec selection_start_entry(
          [visual_row_entry()],
          non_neg_integer(),
          non_neg_integer()
        ) :: {visual_row_entry(), non_neg_integer()}
  defp selection_start_entry(entries, line, source_byte) do
    line_entries = Enum.filter(entries, &(&1.buf_line == line))

    case visual_entry_for_source_byte(line_entries, source_byte) do
      nil ->
        entry = endpoint_fallback(entries, :first)
        {entry, entry.source_start_byte}

      entry ->
        {entry, source_byte}
    end
  end

  @spec selection_end_entry(
          [visual_row_entry()],
          non_neg_integer(),
          non_neg_integer()
        ) :: {visual_row_entry(), non_neg_integer()}
  defp selection_end_entry(entries, line, source_byte) do
    line_entries = Enum.filter(entries, &(&1.buf_line == line))

    case line_entries do
      [] ->
        entry = endpoint_fallback(entries, :last)
        {entry, entry.source_end_byte}

      [first | _] ->
        source_end = Unicode.next_grapheme_byte_offset(first.source_text, source_byte)
        entry = last_entry_intersecting_source(line_entries, source_byte, source_end)
        entry = entry || endpoint_fallback(line_entries, :last)
        {entry, min(source_end, entry.source_end_byte)}
    end
  end

  @spec last_entry_intersecting_source(
          [visual_row_entry()],
          non_neg_integer(),
          non_neg_integer()
        ) :: visual_row_entry() | nil
  defp last_entry_intersecting_source(entries, source_start, source_end) do
    entries
    |> Enum.filter(fn entry ->
      entry.source_start_byte < source_end and entry.source_end_byte > source_start
    end)
    |> Enum.at(-1)
  end

  @spec endpoint_fallback([visual_row_entry()], :first | :last) :: visual_row_entry()
  defp endpoint_fallback(entries, :first), do: hd(entries)
  defp endpoint_fallback(entries, :last), do: Enum.at(entries, -1)

  @spec visual_entries_for_line_range([visual_row_entry()], non_neg_integer(), non_neg_integer()) ::
          [
            visual_row_entry()
          ]
  defp visual_entries_for_line_range(visual_entries, start_line, end_line) do
    Enum.filter(visual_entries, &source_selection_entry?(&1, start_line, end_line))
  end

  @spec first_visual_entry_for_line([visual_row_entry()], non_neg_integer()) ::
          visual_row_entry() | nil
  defp first_visual_entry_for_line(visual_entries, line) do
    Enum.find(visual_entries, &source_selection_entry?(&1, line, line))
  end

  @spec project_range(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [visual_row_entry()],
          (non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer() -> term())
        ) :: [term()]
  defp project_range(start_line, start_col, end_line, end_col, visual_entries, build_range) do
    visual_entries
    |> visual_entries_for_line_range(start_line, end_line)
    |> Enum.flat_map(
      &project_entry_range(&1, start_line, start_col, end_line, end_col, build_range)
    )
  end

  @spec project_entry_range(
          visual_row_entry(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          (non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer() -> term())
        ) :: [term()]
  defp project_entry_range(entry, start_line, start_col, end_line, end_col, build_range) do
    range_start =
      if entry.buf_line == start_line,
        do: max(start_col, entry.source_start_col),
        else: entry.source_start_col

    range_end =
      if entry.buf_line == end_line,
        do: min(end_col, entry.source_end_col),
        else: entry.source_end_col

    if range_end > range_start do
      [
        build_range.(
          entry.display_row,
          visual_col_for_source_col(entry, range_start),
          entry.display_row,
          visual_col_for_source_col(entry, range_end)
        )
      ]
    else
      []
    end
  end

  @spec project_byte_range(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [visual_row_entry()],
          (non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer() -> term())
        ) :: [term()]
  defp project_byte_range(start_line, start_byte, end_line, end_byte, visual_entries, build_range) do
    visual_entries
    |> visual_entries_for_line_range(start_line, end_line)
    |> Enum.flat_map(
      &project_entry_byte_range(&1, start_line, start_byte, end_line, end_byte, build_range)
    )
  end

  @spec project_entry_byte_range(
          visual_row_entry(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          (non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer() -> term())
        ) :: [term()]
  defp project_entry_byte_range(entry, start_line, start_byte, end_line, end_byte, build_range) do
    {range_start, range_end} =
      entry_byte_bounds(entry, start_line, start_byte, end_line, end_byte)

    if range_end > range_start do
      [
        build_range.(
          entry.display_row,
          visual_col_for_source_byte(entry, range_start, :start),
          entry.display_row,
          visual_col_for_source_byte(entry, range_end, :end)
        )
      ]
    else
      []
    end
  end

  @spec entry_byte_bounds(
          visual_row_entry(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {non_neg_integer(), non_neg_integer()}
  defp entry_byte_bounds(entry, start_line, start_byte, end_line, end_byte) do
    range_start =
      if entry.buf_line == start_line,
        do: max(start_byte, entry.source_start_byte),
        else: entry.source_start_byte

    range_end =
      if entry.buf_line == end_line,
        do: min(end_byte, entry.source_end_byte),
        else: entry.source_end_byte

    {range_start, range_end}
  end

  @spec selection_visual_col(visual_row_entry(), non_neg_integer(), :start | :end) ::
          non_neg_integer()
  defp selection_visual_col(entry, source_byte, :start)
       when source_byte <= entry.source_start_byte,
       do: 0

  defp selection_visual_col(entry, source_byte, :end)
       when source_byte >= entry.source_end_byte,
       do: entry.row_width

  defp selection_visual_col(entry, source_byte, affinity) do
    visual_col_for_source_byte(entry, source_byte, affinity)
  end

  @spec visual_col_for_source_byte(
          visual_row_entry(),
          non_neg_integer(),
          SourceOffsetMap.affinity()
        ) :: non_neg_integer()
  defp visual_col_for_source_byte(entry, source_byte, affinity) do
    VisualRow.display_col(entry, source_byte, affinity)
  end

  @spec visual_col_for_source_col(visual_row_entry(), non_neg_integer()) :: non_neg_integer()
  defp visual_col_for_source_col(entry, source_col) do
    source_col
    |> min(entry.source_end_col)
    |> max(entry.source_start_col)
    |> Kernel.-(entry.source_start_col)
    |> Kernel.+(entry.indent_width)
  end

  @spec utf16_at_display_col(String.t(), non_neg_integer()) :: non_neg_integer()
  defp utf16_at_display_col(text, display_col) do
    do_utf16_at_display_col(text, display_col, 0, 0)
  end

  @spec do_utf16_at_display_col(
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: non_neg_integer()
  defp do_utf16_at_display_col("", _target_col, _current_col, utf16), do: utf16

  defp do_utf16_at_display_col(text, target_col, current_col, utf16) do
    case String.next_grapheme(text) do
      {grapheme, rest} ->
        next_col = current_col + Unicode.grapheme_width(grapheme)

        if next_col > target_col do
          utf16
        else
          do_utf16_at_display_col(
            rest,
            target_col,
            next_col,
            utf16 + utf16_offset(grapheme, byte_size(grapheme))
          )
        end

      nil ->
        utf16
    end
  end

  # ── Helpers ────────────────────────────────────────────────────────────

  @spec line_at([String.t()], non_neg_integer(), non_neg_integer()) :: String.t()
  defp line_at(lines, buf_line, first_line) do
    idx = buf_line - first_line

    if idx >= 0 and idx < length(lines) do
      Enum.at(lines, idx, "")
    else
      ""
    end
  end

  @spec build_lines_with_offsets([String.t()], non_neg_integer()) ::
          [{String.t(), non_neg_integer()}]
  defp build_lines_with_offsets(lines, first_byte_off) do
    {pairs_rev, _} =
      Enum.reduce(lines, {[], first_byte_off}, fn line, {acc, off} ->
        {[{line, off} | acc], off + byte_size(line) + 1}
      end)

    Enum.reverse(pairs_rev)
  end

  @spec virtual_text_to_string(Decorations.VirtualText.t()) :: String.t()
  defp virtual_text_to_string(%{segments: segments}) do
    Enum.map_join(segments, fn {text, _style} -> text end)
  end

  @spec virtual_text_spans(Decorations.VirtualText.t(), FontRegistry.t()) ::
          {[Span.t()], FontRegistry.t()}
  defp virtual_text_spans(%{segments: segments}, %FontRegistry{} = font_registry) do
    segments_to_spans(segments, font_registry)
  end

  @spec paint_virtual_row([Span.t()], Decorations.VirtualText.t(), pos_integer()) :: [Span.t()]
  defp paint_virtual_row(spans, %{group: :task_review_source, segments: [{_, face}]}, aperture),
    do: paint_row_background(spans, face.bg, aperture)

  defp paint_virtual_row(spans, _virtual_text, _aperture), do: spans

  @spec segments_to_spans([{String.t(), Minga.Core.Face.t()}], FontRegistry.t()) ::
          {[Span.t()], FontRegistry.t()}
  defp segments_to_spans(segments, %FontRegistry{} = font_registry) do
    {spans, _col, font_registry} =
      Enum.reduce(segments, {[], 0, font_registry}, fn
        {text, style}, {acc, col, registry} ->
          width = Unicode.display_width(text)

          if width > 0 do
            {font_id, registry} = font_id_for_face(style, registry)
            span = Span.from_face(style, col, col + width, font_id)
            {[span | acc], col + width, registry}
          else
            {acc, col, registry}
          end
      end)

    {Enum.reverse(spans), font_registry}
  end

  @spec font_id_for_face(Minga.Core.Face.t(), FontRegistry.t()) ::
          {non_neg_integer(), FontRegistry.t()}
  defp font_id_for_face(%Minga.Core.Face{font_family: nil}, %FontRegistry{} = registry),
    do: {0, registry}

  defp font_id_for_face(
         %Minga.Core.Face{font_family: family},
         %FontRegistry{} = registry
       )
       when is_binary(family) do
    {font_id, updated_registry, _new?} = FontRegistry.get_or_register(registry, family)
    {font_id, updated_registry}
  end
end
