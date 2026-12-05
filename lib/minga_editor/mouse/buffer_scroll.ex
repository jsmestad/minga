defmodule MingaEditor.Mouse.BufferScroll do
  @moduledoc "Resolves wheel movement against the target buffer pane without moving the cursor."

  alias Minga.Buffer
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Core.Decorations
  alias Minga.Core.WidthOracle
  alias MingaEditor.BufferDecorations
  alias MingaEditor.DisplayMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Layout
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.Renderer.MixedLayout
  alias MingaEditor.Renderer.SearchHighlight
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Renderer.WrapLayout
  alias MingaEditor.RenderModel.Window.RowLayout
  alias MingaEditor.RenderPipeline.BufferPrefetch
  alias MingaEditor.State
  alias MingaEditor.Viewport
  alias MingaEditor.Window

  @spec advance(State.t(), Window.t(), pid(), integer()) :: {Window.t(), Buffer.position()}
  def advance(state, window, buffer, delta) do
    {scrolled, live_cursor} =
      case Buffer.get_option(buffer, :wrap) do
        true -> advance_wrapped(state, window, buffer, delta)
        _ -> advance_unwrapped(state, window, buffer, delta)
      end

    {scrolled, pane_cursor(window, window.id == state.workspace.windows.active, live_cursor)}
  end

  @doc "Commits a scrollbar target in source-line coordinates."
  @spec seek_line(State.t(), Window.t(), non_neg_integer(), integer()) :: Window.t()
  def seek_line(state, %Window{content: {:buffer, buffer}} = window, line, now_ms)
      when is_pid(buffer) do
    top =
      if MingaEditor.FoldMap.empty?(window.fold_map) or Buffer.get_option(buffer, :wrap) == true,
        do: line,
        else: MingaEditor.FoldMap.buffer_to_visible(window.fold_map, line)

    cursor = pane_cursor(window, window.id == state.workspace.windows.active)

    window
    |> Window.set_viewport(Viewport.put_top(window.viewport, top))
    |> Window.mark_scroll_echo()
    |> Window.record_scroll_event(now_ms, cursor)
  end

  def seek_line(_state, %Window{} = window, line, _now_ms) do
    window
    |> Window.set_viewport(Viewport.put_top(window.viewport, line))
    |> Window.mark_scroll_echo()
  end

  # The live buffer cursor belongs to the focused pane. A parked pane must
  # detach from its own cursor, even if both panes show the same buffer.
  @spec pane_cursor(Window.t(), boolean(), Buffer.position() | nil) :: Buffer.position()
  defp pane_cursor(window, active?, live_cursor \\ nil)
  defp pane_cursor(window, false, _live_cursor), do: window.cursor
  defp pane_cursor(%Window{content: {:buffer, buffer}}, true, nil), do: Buffer.cursor(buffer)
  defp pane_cursor(_window, true, live_cursor), do: live_cursor

  @doc "Installs a visual scrollbar target only when its displayed layout is still current."
  @spec seek_resident(State.t(), Window.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, Window.t()} | :error
  def seek_resident(
        %{render: %{text_interaction_reader: reader}} = state,
        %Window{content: {:buffer, buffer}} = window,
        presentation_id,
        rank
      )
      when is_pid(buffer) and not is_nil(reader) do
    snapshot = Buffer.render_snapshot(buffer, 0, 0)
    active? = window.id == state.workspace.windows.active
    decorations = BufferDecorations.compose_window(state, window, snapshot)

    if Map.get(snapshot.options, :wrap) and not DisplayMap.required?(window.fold_map, decorations) and
         not (active? and SearchHighlight.substitute_preview?(state)) do
      seek_wrapped_rank(state, window, presentation_id, rank, reader, buffer, snapshot, active?)
    else
      :error
    end
  end

  def seek_resident(_state, _window, _presentation_id, _rank), do: :error

  @spec seek_wrapped_rank(
          State.t(),
          Window.t(),
          non_neg_integer(),
          non_neg_integer(),
          Reader.t(),
          pid(),
          RenderSnapshot.t(),
          boolean()
        ) :: {:ok, Window.t()} | :error
  defp seek_wrapped_rank(state, window, presentation_id, rank, reader, buffer, snapshot, active?) do
    viewport = pane_viewport(Layout.get(state), window)
    oracle = Capabilities.width_oracle(state.frontend.capabilities)
    cursor = pane_cursor(window, active?, snapshot.cursor)
    basis = WrapLayout.basis(snapshot, text_width(viewport, snapshot), oracle, elem(cursor, 0))
    fitted = Viewport.content_rows(viewport)

    case Reader.seek_scroll_rank(
           reader,
           window.id,
           presentation_id,
           {buffer, snapshot.version, basis, Window.authoritative_scroll_seq(window)},
           rank,
           {fitted, RenderSnapshot.last_text_line(snapshot)}
         ) do
      {:ok, {top, offset}, at_bottom?} ->
        viewport = Viewport.put_top_visual(viewport, top, offset, offset + 1)

        window =
          window
          |> Window.set_viewport(viewport)
          |> Window.set_pinned(at_bottom?)
          |> Window.mark_scroll_echo()
          |> Window.record_scroll_event(System.monotonic_time(:millisecond), cursor)

        {:ok, window}

      :error ->
        :error
    end
  end

  # Resident panes with virtual lines or decoration folds use the resident row layout.
  # Windowed decorated panes use the display map that also projects their render and hit pages.
  @spec advance_unwrapped(State.t(), Window.t(), pid(), integer()) ::
          {Window.t(), Buffer.position()}
  defp advance_unwrapped(_state, window, buffer, 0), do: {window, Buffer.cursor(buffer)}

  defp advance_unwrapped(state, window, buffer, delta) do
    source = Buffer.render_snapshot(buffer, 0, 0)
    decorations = BufferDecorations.compose_window(state, window, source)

    case resident_layout(window, buffer, decorations, source) do
      %RowLayout{} = layout ->
        advance_rows(window, layout, source, delta)

      nil ->
        if Decorations.has_block_decorations?(decorations) or row_layout?(decorations) do
          viewport = pane_viewport(Layout.get(state), window)
          width = text_width(viewport, source)

          {viewport, at_bottom?} =
            DisplayMap.unwrapped_scroll(
              {window.fold_map, decorations},
              viewport,
              {source.line_count, width},
              {delta, RenderSnapshot.last_text_line(source)}
            )

          {install_viewport(window, viewport, delta, at_bottom?), source.cursor}
        else
          advance_logical(window, source, delta)
        end
    end
  end

  @doc """
  The row layout a scroll of this unwrapped pane moves by, or nil when it moves by visible lines or wraps.

  It is the layout of a resident pane whose rows and visible lines differ beyond its own folds: virtual lines or closed
  decoration folds. Page motions use it so the view and the cursor move by the same rows.
  """
  @spec row_layout(State.t(), Window.t(), pid()) :: RowLayout.t() | nil
  def row_layout(state, window, buffer) do
    if Buffer.get_option(buffer, :wrap) == true do
      nil
    else
      source = Buffer.render_snapshot(buffer, 0, 0)
      decorations = BufferDecorations.compose_window(state, window, source)
      resident_layout(window, buffer, decorations, source)
    end
  end

  # The row layout of a resident pane whose rows and visible lines differ beyond its own folds, or nil.
  @spec resident_layout(Window.t(), pid(), Decorations.t(), RenderSnapshot.t()) ::
          RowLayout.t() | nil
  defp resident_layout(window, buffer, decorations, source) do
    if row_layout?(decorations) do
      layout = RowLayout.new(window.fold_map, decorations, source.line_count)
      if BufferPrefetch.unwrapped_residence?(buffer, layout), do: layout
    end
  end

  @spec advance_logical(Window.t(), RenderSnapshot.t(), integer()) ::
          {Window.t(), Buffer.position()}
  defp advance_logical(window, source, delta) do
    # A closed fold shows one row for all the lines it covers.
    folds = window.fold_map
    rows = MingaEditor.FoldMap.visible_line_count(folds, source.line_count)
    last_row = MingaEditor.FoldMap.buffer_to_visible(folds, RenderSnapshot.last_text_line(source))
    last_top = Viewport.last_scroll_top(last_row, rows, Viewport.content_rows(window.viewport))
    {Window.scroll_buffer_viewport(window, delta, rows, last_top), source.cursor}
  end

  @spec advance_rows(Window.t(), RowLayout.t(), RenderSnapshot.t(), integer()) ::
          {Window.t(), Buffer.position()}
  defp advance_rows(window, layout, source, delta) do
    viewport = window.viewport
    total = RowLayout.total_rows(layout)
    visible = Viewport.content_rows(viewport)
    bottom_page = max(total - visible, 0)
    rank = RowLayout.top_rank(layout, viewport, window.fold_map)
    last_row = RowLayout.line_rank(layout, RenderSnapshot.last_text_line(source))
    target = Viewport.scroll_top(rank, delta, Viewport.last_scroll_top(last_row, total, visible))

    viewport = RowLayout.put_top_rank(layout, viewport, window.fold_map, target)
    {install_viewport(window, viewport, delta, target >= bottom_page), source.cursor}
  end

  # True when rows and visible lines differ beyond the window's own folds, and the pane is not windowed by a block.
  @spec row_layout?(Decorations.t()) :: boolean()
  defp row_layout?(decorations) do
    not Decorations.has_block_decorations?(decorations) and
      (Decorations.closed_fold_regions(decorations) != [] or
         Enum.any?(decorations.virtual_texts, &(&1.placement in [:above, :below])))
  end

  @spec advance_wrapped(State.t(), Window.t(), pid(), integer()) ::
          {Window.t(), Buffer.position()}
  defp advance_wrapped(state, window, buffer, delta) do
    advance_wrapped(state, window, buffer, delta, Buffer.render_snapshot(buffer, 0, 0), true)
  end

  defp advance_wrapped(state, window, buffer, delta, source, retry?) do
    decorations = BufferDecorations.compose_window(state, window, source)
    viewport = pane_viewport(Layout.get(state), window)
    oracle = Capabilities.width_oracle(state.frontend.capabilities)
    width = text_width(viewport, source)
    active? = window.id == state.workspace.windows.active
    cursor = pane_cursor(window, active?, source.cursor)
    preview = if active? and SearchHighlight.substitute_preview?(state), do: state

    if DisplayMap.required?(window.fold_map, decorations) do
      case MixedLayout.scroll(
             buffer,
             source,
             {window.fold_map, decorations},
             viewport,
             {width, oracle, cursor},
             delta,
             preview,
             {state.render.text_interaction_reader, window.id}
           ) do
        {:ok, viewport, at_bottom?} ->
          {install_viewport(window, viewport, delta, at_bottom?), source.cursor}

        {:layout_changed, snapshot} when retry? ->
          advance_wrapped(state, window, buffer, delta, snapshot, false)

        {:layout_changed, snapshot} ->
          {window, snapshot.cursor}

        :stale ->
          {window, source.cursor}
      end
    else
      viewport = Viewport.source_rows(viewport)
      reader = if is_nil(preview), do: state.render.text_interaction_reader
      rows = Viewport.content_rows(viewport)
      anchor = Viewport.vertical_anchor(viewport)
      cursor_line = elem(cursor, 0)
      geometry = {oracle, active?}
      basis = WrapLayout.basis(source, width, oracle, cursor_line)

      case resident_anchor(
             reader,
             window.id,
             {buffer, source.version, basis},
             anchor,
             delta,
             {rows, RenderSnapshot.last_text_line(source)}
           ) do
        {:ok, {top, offset}, at_bottom?} ->
          viewport = Viewport.put_top_visual(viewport, top, offset, offset + 1)
          {install_viewport(window, viewport, delta, at_bottom?), source.cursor}

        :error ->
          advance_windowed(
            window,
            buffer,
            viewport,
            source,
            geometry,
            delta,
            rows,
            {preview, reader}
          )
      end
    end
  end

  @spec pane_viewport(Layout.t(), Window.t()) :: Viewport.t()
  defp pane_viewport(layout, window) do
    case Map.get(layout.window_layouts, window.id) do
      %{content: {_row, _col, width, height}} ->
        Window.fit_content(window, width, height)

      nil ->
        window.viewport
    end
  end

  @spec text_width(Viewport.t(), RenderSnapshot.t()) :: pos_integer()
  defp text_width(viewport, snapshot) do
    gutter = Gutter.total_width(Map.get(snapshot.options, :line_numbers), snapshot.line_count)
    max(viewport.cols - gutter, 1)
  end

  @spec resident_anchor(
          Reader.t() | nil,
          Window.id(),
          {pid(), non_neg_integer(), tuple()},
          {non_neg_integer(), non_neg_integer()},
          integer(),
          {pos_integer(), non_neg_integer()}
        ) ::
          {:ok, {non_neg_integer(), non_neg_integer()}, boolean()} | :error
  defp resident_anchor(nil, _id, _source, _anchor, _delta, _rows), do: :error

  defp resident_anchor(reader, id, {buffer, version, basis}, anchor, delta, {rows, last_line}) do
    Reader.scroll_anchor(reader, id, {buffer, version, basis}, anchor, delta, {rows, last_line})
  end

  @spec advance_windowed(
          Window.t(),
          pid(),
          Viewport.t(),
          RenderSnapshot.t(),
          {WidthOracle.t(), boolean()},
          integer(),
          pos_integer(),
          {State.t() | nil, Reader.t() | nil}
        ) :: {Window.t(), Buffer.position()}
  defp advance_windowed(
         window,
         buffer,
         viewport,
         source,
         {oracle, active?},
         delta,
         rows,
         {preview, reader}
       ) do
    top = min(viewport.top, source.line_count - 1)
    first = max(top + min(delta, 0) - rows + 1, 0)
    last = min(top + max(delta, 0) + rows, source.line_count - 1)

    case Buffer.render_lines(buffer, source.version, first, last - first + 1) do
      {:ok, snapshot} ->
        width = text_width(viewport, snapshot)
        cursor_line = elem(pane_cursor(window, active?, snapshot.cursor), 0)
        basis = WrapLayout.basis(snapshot, width, oracle, cursor_line)

        retained_counts =
          Reader.windowed_wrap_counts(reader, window.id, buffer, snapshot.version, basis)

        {lines, _matches} =
          SearchHighlight.maybe_substitute_preview(preview, snapshot.lines, first, snapshot)

        counts =
          snapshot
          |> WrapLayout.row_counts(width, oracle, cursor_line, lines, retained_counts)
          |> List.to_tuple()

        {viewport, at_bottom?} =
          Viewport.scroll_visual_rows(
            viewport,
            delta,
            snapshot.line_count,
            fn line -> elem(counts, line - first) end,
            {RenderSnapshot.last_text_line(snapshot), 0}
          )

        {install_viewport(window, viewport, delta, at_bottom?), snapshot.cursor}

      :stale ->
        {window, source.cursor}
    end
  end

  @spec install_viewport(Window.t(), Viewport.t(), integer(), boolean()) :: Window.t()
  defp install_viewport(window, viewport, delta, at_bottom?) do
    window |> Window.set_viewport(viewport) |> Window.set_pinned(delta > 0 and at_bottom?)
  end
end
