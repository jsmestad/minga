defmodule MingaEditor.Commands.Movement do
  @moduledoc """
  Cursor movement commands: h/j/k/l, word motions, find-char, bracket
  matching, paragraph jumps, page scroll, and screen-relative positioning.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.CursorContext
  alias Minga.Buffer.Document
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Core.WrapMap
  alias Minga.Editing.Motion.VisualLine
  alias Minga.Parser.Manager, as: ParserManager
  alias Minga.Parser.StructuralNavResult

  alias Minga.Core.Decorations

  alias MingaEditor.Agent.SubagentPeekWorkflow
  alias MingaEditor.BufferDecorations
  alias MingaEditor.Renderer.MixedLayout
  alias MingaEditor.Renderer.SearchHighlight
  alias Minga.Core.PositionEncoding
  alias MingaEditor.RenderModel.Window.SourceOffsetMap

  alias MingaEditor.DisplayMap
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.FoldMap
  alias MingaEditor.Layout
  alias MingaEditor.Mouse.BufferScroll
  alias MingaEditor.RenderModel.Window.RowLayout
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias Minga.Mode

  @type state :: EditorState.t()
  @type structural_nav_action :: :parent | :first_child | :next_sibling | :prev_sibling

  @command_specs [
    {:move_left, "Move cursor left", true},
    {:move_right, "Move cursor right", true},
    {:move_up, "Move cursor up", true},
    {:move_down, "Move cursor down", true},
    {:move_logical_up, "Move cursor up (logical line)", true},
    {:move_logical_down, "Move cursor down (logical line)", true},
    {:move_to_logical_line_start, "Move to logical line start", true},
    {:move_to_logical_line_end, "Move to logical line end", true},
    {:move_to_line_start, "Move to line start", true},
    {:move_to_line_end, "Move to line end", true},
    {:word_forward, "Move to next word", true},
    {:word_backward, "Move to previous word", true},
    {:word_end, "Move to end of word", true},
    {:word_forward_big, "Move to next WORD", true},
    {:word_backward_big, "Move to previous WORD", true},
    {:word_end_big, "Move to end of WORD", true},
    {:move_to_first_non_blank, "Move to first non-blank character", true},
    {:move_to_document_start, "Move to document start", true},
    {:move_to_document_end, "Move to document end", true},
    {:next_line_first_non_blank, "Move to next line's first non-blank", true},
    {:prev_line_first_non_blank, "Move to previous line's first non-blank", true},
    {:repeat_find_char, "Repeat last find-char", true},
    {:repeat_find_char_reverse, "Repeat last find-char (reverse)", true},
    {:match_bracket, "Jump to matching bracket", true},
    {:nav_parent, "Move to parent AST node", true},
    {:nav_first_child, "Move to first child AST node", true},
    {:nav_next_sibling, "Move to next sibling AST node", true},
    {:nav_prev_sibling, "Move to previous sibling AST node", true},
    {:next_minga_change, "Next Minga change", true},
    {:prev_minga_change, "Previous Minga change", true},
    {:paragraph_forward, "Move to next paragraph", true},
    {:paragraph_backward, "Move to previous paragraph", true},
    {:half_page_down, "Scroll half page down", true},
    {:half_page_up, "Scroll half page up", true},
    {:page_down, "Scroll page down", true},
    {:page_up, "Scroll page up", true},
    {:scroll_down_line, "Scroll viewport down one line", true},
    {:scroll_up_line, "Scroll viewport up one line", true},
    {:scroll_center, "Center viewport on cursor (zz)", true},
    {:scroll_cursor_top, "Scroll cursor to top of viewport (zt)", true},
    {:scroll_cursor_bottom, "Scroll cursor to bottom of viewport (zb)", true},
    {:window_left, "Focus window left", false},
    {:window_right, "Focus window right", false},
    {:window_up, "Focus window up", false},
    {:window_down, "Focus window down", false},
    {:split_vertical, "Split window vertically", true},
    {:split_horizontal, "Split window horizontally", true},
    {:window_close, "Close window", true},
    {:describe_key, "Describe key binding", false}
  ]

  @spec execute(
          state(),
          Mode.command()
          | {:next_minga_change, pid(), non_neg_integer(), pos_integer(), non_neg_integer()}
        ) :: state()

  def execute(state, command) when command in [:next_minga_change, :prev_minga_change],
    do: execute(state, {command, 1})

  def execute(state, {:next_minga_change, buffer, version, revision, point}) do
    case Buffer.move_to_presented_review_change(buffer, version, revision, point) do
      {:ok, _position} -> reset_desired_col(state)
      _unchanged -> state
    end
  end

  def execute(%{workspace: %{buffers: %{active: buffer}}} = state, {command, count})
      when command in [:next_minga_change, :prev_minga_change] do
    direction = if command == :next_minga_change, do: :next, else: :previous

    case Buffer.move_to_review_change(buffer, direction, count) do
      {:ok, _position} -> reset_desired_col(state)
      :at_boundary -> state
    end
  end

  # ── h / l (mode-aware) ────────────────────────────────────────────────────

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: %{mode: mode}}} = state,
        :move_left
      ) do
    if mode in [:insert, :replace] do
      Buffer.move(buf, :left)
    else
      Buffer.move_if_possible(buf, :left)
    end

    state |> reset_desired_col() |> discard_stale_replace_history()
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: %{mode: mode}}} = state,
        :move_right
      ) do
    if mode in [:insert, :replace] do
      Buffer.move(buf, :right)
    else
      Buffer.move_if_possible(buf, :right)
    end

    state |> reset_desired_col() |> discard_stale_replace_history()
  end

  def execute(%{workspace: %{buffers: %{active: buf}, editing: editing}} = state, :move_up) do
    desired = editing.desired_col || compute_desired_col(state, buf)

    state =
      if effective_wrap_enabled?(state, buf) do
        visual_line_move(buf, state, :up, desired)
      else
        non_wrapped_vertical_move(buf, state, :up, desired)
      end

    %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            state.workspace,
            MingaEditor.VimState.set_desired_col(state.workspace.editing, desired)
          )
    }
    |> discard_stale_replace_history()
  end

  def execute(%{workspace: %{buffers: %{active: buf}, editing: editing}} = state, :move_down) do
    desired = editing.desired_col || compute_desired_col(state, buf)

    state =
      if effective_wrap_enabled?(state, buf) do
        visual_line_move(buf, state, :down, desired)
      else
        non_wrapped_vertical_move(buf, state, :down, desired)
      end

    %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            state.workspace,
            MingaEditor.VimState.set_desired_col(state.workspace.editing, desired)
          )
    }
    |> discard_stale_replace_history()
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: editing}} = state,
        :move_logical_down
      ) do
    desired = editing.desired_col || compute_desired_col(state, buf)
    state = non_wrapped_vertical_move(buf, state, :down, desired)

    %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            state.workspace,
            MingaEditor.VimState.set_desired_col(state.workspace.editing, desired)
          )
    }
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: editing}} = state,
        :move_logical_up
      ) do
    desired = editing.desired_col || compute_desired_col(state, buf)
    state = non_wrapped_vertical_move(buf, state, :up, desired)

    %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            state.workspace,
            MingaEditor.VimState.set_desired_col(state.workspace.editing, desired)
          )
    }
  end

  # ── Line start / end ──────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :move_to_line_start) do
    if effective_wrap_enabled?(state, buf) do
      visual_line_edge(buf, state, :start)
    else
      logical_line_start(buf)
      state
    end
    |> reset_desired_col()
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :move_to_line_end) do
    if effective_wrap_enabled?(state, buf) do
      visual_line_edge(buf, state, :end)
    else
      logical_line_end(buf)
      state
    end
    |> reset_desired_col()
  end

  # g0/g$ — logical line start/end (always logical, even with wrap on)
  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :move_to_logical_line_start) do
    logical_line_start(buf)
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :move_to_logical_line_end) do
    logical_line_end(buf)
    reset_desired_col(state)
  end

  # ── Word motions (small) ───────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :word_forward) do
    Helpers.apply_motion(buf, &Minga.Editing.word_forward/2)
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :word_backward) do
    Helpers.apply_motion(buf, &Minga.Editing.word_backward/2)
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :word_end) do
    Helpers.apply_motion(buf, &Minga.Editing.word_end/2)
    reset_desired_col(state)
  end

  # ── Word motions (WORD / big) ─────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :word_forward_big) do
    Helpers.apply_motion(buf, &Minga.Editing.word_forward_big/2)
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :word_backward_big) do
    Helpers.apply_motion(buf, &Minga.Editing.word_backward_big/2)
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :word_end_big) do
    Helpers.apply_motion(buf, &Minga.Editing.word_end_big/2)
    reset_desired_col(state)
  end

  # ── Line / document navigation ─────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :move_to_first_non_blank) do
    Helpers.apply_motion(buf, &Minga.Editing.first_non_blank/2)
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :move_to_document_start) do
    Buffer.apply_motion(buf, fn doc, _cursor -> Minga.Editing.document_start(doc) end)
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :move_to_document_end) do
    Buffer.apply_motion(buf, fn doc, _cursor -> Minga.Editing.document_end(doc) end)
    maybe_repin_agent_chat(state) |> reset_desired_col()
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:goto_line, line_num}) do
    target_line = max(0, line_num - 1)
    Buffer.move_to(buf, {target_line, 0})
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :next_line_first_non_blank) do
    Buffer.apply_motion(buf, fn doc, {line, _col} ->
      total = Document.line_count(doc)
      next_line = min(line + 1, total - 1)
      Minga.Editing.first_non_blank(doc, {next_line, 0})
    end)

    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :prev_line_first_non_blank) do
    Buffer.apply_motion(buf, fn doc, {line, _col} ->
      prev_line = max(line - 1, 0)
      Minga.Editing.first_non_blank(doc, {prev_line, 0})
    end)

    reset_desired_col(state)
  end

  # ── Find-char motions ─────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:find_char, dir, char, count}) do
    Helpers.apply_find_char(buf, dir, char, count, :initial)

    %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            state.workspace,
            MingaEditor.VimState.set_last_find_char(state.workspace.editing, {dir, char})
          )
    }
    |> reset_desired_col()
  end

  def execute(state, :repeat_find_char), do: execute(state, {:repeat_find_char, 1})

  def execute(state, :repeat_find_char_reverse),
    do: execute(state, {:repeat_find_char_reverse, 1})

  def execute(
        %{workspace: %{editing: %{last_find_char: {dir, char}}, buffers: %{active: buf}}} = state,
        {:repeat_find_char, count}
      ) do
    Helpers.apply_find_char(buf, dir, char, count, :repeat)
    reset_desired_col(state)
  end

  def execute(state, {:repeat_find_char, _count}), do: state

  def execute(
        %{workspace: %{editing: %{last_find_char: {dir, char}}, buffers: %{active: buf}}} = state,
        {:repeat_find_char_reverse, count}
      ) do
    reverse_dir = Helpers.reverse_find_direction(dir)
    Helpers.apply_find_char(buf, reverse_dir, char, count, :repeat)
    reset_desired_col(state)
  end

  def execute(state, {:repeat_find_char_reverse, _count}), do: state

  # ── Bracket matching ──────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :match_bracket) do
    {row, col} = Buffer.cursor(buf)

    # A successful bracket jump marks the authoritative-scroll marker (#2652) so
    # a match on the same committed top still discards a frontend-held local
    # offset; no matching bracket is a no-op and must not mark.
    state =
      case ParserManager.request_match_item(buf, row, col, state.parser.parser_manager) do
        nil ->
          state

        target ->
          Buffer.move_to(buf, target)

          %{
            state
            | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)
          }
      end

    reset_desired_col(state)
  end

  # ── Structural AST navigation ─────────────────────────────────────────────

  def execute(state, :nav_parent), do: structural_nav(state, :parent) |> reset_desired_col()

  def execute(state, :nav_first_child),
    do: structural_nav(state, :first_child) |> reset_desired_col()

  def execute(state, :nav_next_sibling),
    do: structural_nav(state, :next_sibling) |> reset_desired_col()

  def execute(state, :nav_prev_sibling),
    do: structural_nav(state, :prev_sibling) |> reset_desired_col()

  # ── Paragraph motions ─────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :paragraph_forward) do
    Helpers.apply_motion(buf, &Minga.Editing.paragraph_forward/2)
    reset_desired_col(state)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :paragraph_backward) do
    Helpers.apply_motion(buf, &Minga.Editing.paragraph_backward/2)
    reset_desired_col(state)
  end

  # ── Screen-relative motions ───────────────────────────────────────────────

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:move_to_screen, position}
      ) do
    if wrap_enabled?(buf) and
         (mixed_layout_required?(state, buf) or wrapped_viewport?(state, buf)) do
      wrapped_screen_motion(state, buf, position)
    else
      # Reads the active window's own viewport (#2661), not the stale
      # session-level fallback: that field only tracks terminal-size changes
      # (set on :ready/:resize) and never the window's scrolled position, so H/M/L
      # previously resolved against whatever line was on screen right after the
      # last resize instead of the screen the user is actually looking at.
      vp = active_viewport(state)
      {first_line, _last_line} = Viewport.visible_range(vp)
      visible_rows = Viewport.content_rows(vp)
      folds = viewport_folds(state)
      last = max(FoldMap.visible_line_count(folds, Buffer.line_count(buf)) - 1, 0)

      target =
        case position do
          :top -> first_line
          :middle -> min(first_line + div(visible_rows, 2), last)
          :bottom -> min(first_line + visible_rows - 1, last)
        end

      target_line = FoldMap.visible_to_buffer(folds, target)

      Buffer.move_to(buf, {target_line, 0})
      reset_desired_col(state)
    end
  end

  # ── Page scrolling ────────────────────────────────────────────────────────

  def execute(state, :half_page_down), do: page(state, &div(&1, 2), 1)
  def execute(state, :half_page_up), do: page(state, &div(&1, 2), -1)
  def execute(state, :page_down), do: page(state, & &1, 1)
  def execute(state, :page_up), do: page(state, & &1, -1)

  # ── Scroll-without-cursor commands ─────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :scroll_down_line) do
    vp = active_viewport(state)
    {cursor_line, cursor_col} = Buffer.cursor(buf)
    total_lines = Buffer.line_count(buf)

    source = Buffer.render_snapshot(buf, 0, 0)

    {new_vp, new_cursor} =
      if effective_wrap_enabled?(state, buf) do
        wrapped_scroll_down_line(state, buf, vp, {cursor_line, cursor_col}, source)
      else
        folds = viewport_folds(state)
        last_row = FoldMap.buffer_to_visible(folds, RenderSnapshot.last_text_line(source))

        scroll_line(state, vp, {cursor_line, cursor_col}, total_lines, fn viewport, row, rows ->
          last_top = Viewport.last_scroll_top(last_row, rows, Viewport.content_rows(viewport))
          Viewport.scroll_line_down(viewport, row, last_top)
        end)
      end

    if new_cursor != {cursor_line, cursor_col} do
      Buffer.move_to(buf, new_cursor)
    end

    # As in Vim, the view ⌃e sets stays until the cursor moves, even where the end of the file leaves the cursor
    # inside the scroll margin, so ⌃e can bring the last line of text to the top.
    state = put_active_viewport(state, new_vp)

    %{
      state
      | workspace: MingaEditor.Session.State.hold_active_view(state.workspace, Buffer.cursor(buf))
    }
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :scroll_up_line) do
    vp = active_viewport(state)
    {cursor_line, cursor_col} = Buffer.cursor(buf)
    total_lines = Buffer.line_count(buf)

    {new_vp, new_cursor} =
      if effective_wrap_enabled?(state, buf) do
        wrapped_scroll_up_line(state, buf, vp, {cursor_line, cursor_col}, total_lines)
      else
        scroll_line(state, vp, {cursor_line, cursor_col}, total_lines, &Viewport.scroll_line_up/3)
      end

    if new_cursor != {cursor_line, cursor_col} do
      Buffer.move_to(buf, new_cursor)
    end

    put_active_viewport(state, new_vp)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :scroll_center) do
    vp = active_viewport(state)
    {cursor_line, cursor_col} = Buffer.cursor(buf)
    total_lines = Buffer.line_count(buf)

    new_vp =
      if effective_wrap_enabled?(state, buf) do
        center_wrapped_viewport(
          buf,
          vp,
          cursor_line,
          cursor_col,
          content_width(state),
          total_lines,
          :center,
          width_oracle(state)
        )
      else
        {row, rows} = viewport_rows(state, cursor_line, total_lines)
        Viewport.center_on(vp, row, rows)
      end

    put_active_viewport(state, new_vp)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :scroll_cursor_top) do
    vp = active_viewport(state)
    {cursor_line, cursor_col} = Buffer.cursor(buf)
    total_lines = Buffer.line_count(buf)
    margin = scroll_margin(buf)

    new_vp =
      if effective_wrap_enabled?(state, buf) do
        center_wrapped_viewport(
          buf,
          vp,
          cursor_line,
          cursor_col,
          content_width(state),
          total_lines,
          :top,
          width_oracle(state)
        )
      else
        {row, rows} = viewport_rows(state, cursor_line, total_lines)
        Viewport.top_on(vp, row, rows, margin)
      end

    put_active_viewport(state, new_vp)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :scroll_cursor_bottom) do
    vp = active_viewport(state)
    {cursor_line, cursor_col} = Buffer.cursor(buf)
    total_lines = Buffer.line_count(buf)
    margin = scroll_margin(buf)

    new_vp =
      if effective_wrap_enabled?(state, buf) do
        center_wrapped_viewport(
          buf,
          vp,
          cursor_line,
          cursor_col,
          content_width(state),
          total_lines,
          :bottom,
          width_oracle(state)
        )
      else
        {row, rows} = viewport_rows(state, cursor_line, total_lines)
        Viewport.bottom_on(vp, row, rows, margin)
      end

    put_active_viewport(state, new_vp)
  end

  # ── Window commands ────────────────────────────────────────────────────────

  def execute(state, :window_left), do: navigate_window(state, :left)
  def execute(state, :window_right), do: navigate_window(state, :right)
  def execute(state, :window_up), do: navigate_window(state, :up)
  def execute(state, :window_down), do: navigate_window(state, :down)

  def execute(state, :split_vertical), do: split_window(state, :vertical)
  def execute(state, :split_horizontal), do: split_window(state, :horizontal)

  def execute(state, :window_close), do: close_window(state)

  def execute(state, :describe_key) do
    state =
      MingaEditor.Editing.update_mode_state(state, fn ms ->
        %{ms | describe_key: %Minga.Mode.DescribeKey{}}
      end)

    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Press key to describe:")
  end

  @spec wrapped_screen_motion(state(), pid(), :top | :middle | :bottom) :: state()
  defp wrapped_screen_motion(state, buf, position) do
    vp = active_viewport(state)
    visible_rows = Viewport.content_rows(vp)
    margin = min(scroll_margin(buf), div(visible_rows - 1, 2))
    row = wrapped_motion_row(position, visible_rows, margin)

    if mixed_layout_required?(state, buf) do
      case mixed_wrapped_position_at_row(state, buf, vp, row) do
        nil -> :ok
        {version, target} -> Buffer.move_to_if_version(buf, version, target)
      end
    else
      content_w = content_width(state)
      opts = wrap_opts(buf, width_oracle(state))

      Buffer.apply_motion(buf, fn doc, _cursor ->
        wrapped_position_at_row(doc, vp, row, content_w, opts)
      end)
    end

    reset_desired_col(state)
  end

  @spec mixed_layout_required?(state(), pid()) :: boolean()
  defp mixed_layout_required?(state, buf) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      %Window{fold_map: fold_map} = window ->
        try do
          snapshot = Buffer.render_snapshot(buf, 0, 0)
          decorations = BufferDecorations.compose_window(state, window, snapshot)

          DisplayMap.required?(fold_map, decorations) or
            Enum.any?(decorations.virtual_texts, &(&1.placement == :inline)) or
            decorations.conceal_ranges != []
        catch
          :exit, _ -> false
        end

      _ ->
        false
    end
  end

  @spec wrapped_viewport?(state(), pid()) :: boolean()
  defp wrapped_viewport?(state, buf) do
    viewport = active_viewport(state)
    opts = wrap_opts(buf, width_oracle(state))

    viewport.visual_row_offset > 0 or
      Buffer.render_snapshot(buf, viewport.top, Viewport.content_rows(viewport) + 1).lines
      |> Enum.any?(fn line -> WrapMap.count_rows(line, content_width(state), opts) > 1 end)
  catch
    :exit, _ -> false
  end

  @spec mixed_wrapped_position_at_row(state(), pid(), Viewport.t(), non_neg_integer()) ::
          {non_neg_integer(), Buffer.position()} | nil
  defp mixed_wrapped_position_at_row(state, buf, viewport, target_row) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      %Window{fold_map: fold_map} = window ->
        snapshot = Buffer.render_snapshot(buf, 0, 0)
        decorations = BufferDecorations.compose_window(state, window, snapshot)
        cursor = Buffer.cursor(buf)
        active? = window.id == state.workspace.windows.active
        preview = if active? and SearchHighlight.substitute_preview?(state), do: state
        geometry = {content_width(state), width_oracle(state), cursor}

        case MixedLayout.page(
               buf,
               snapshot,
               {fold_map, decorations},
               viewport,
               geometry,
               0,
               preview
             ) do
          {:ok, display_map, _viewport, _bottom?, _matches} ->
            entry = target_entry(display_map.entries, target_row)

            target =
              mixed_entry_position(
                display_map,
                entry,
                decorations,
                Buffer.get_option(buf, :tab_width),
                elem(cursor, 0)
              )

            versioned_target(snapshot.version, target)

          :stale ->
            nil
        end

      _ ->
        nil
    end
  catch
    :exit, _ -> nil
  end

  @spec versioned_target(non_neg_integer(), Buffer.position() | nil) ::
          {non_neg_integer(), Buffer.position()} | nil
  defp versioned_target(_version, nil), do: nil
  defp versioned_target(version, target), do: {version, target}

  @spec target_entry([DisplayMap.entry()], non_neg_integer()) :: DisplayMap.entry() | nil
  defp target_entry(entries, row), do: target_entry(entries, row, nil)

  defp target_entry([], _row, fallback), do: fallback

  defp target_entry([entry | rest], 0, fallback) do
    if source_entry?(entry), do: entry, else: first_source_entry(rest) || fallback
  end

  defp target_entry([entry | rest], row, fallback) do
    fallback = if source_entry?(entry), do: entry, else: fallback
    target_entry(rest, row - 1, fallback)
  end

  defp first_source_entry([]), do: nil

  defp first_source_entry([entry | rest]),
    do: if(source_entry?(entry), do: entry, else: first_source_entry(rest))

  defp source_entry?({_line, {:virtual_line, _}}), do: false
  defp source_entry?({_line, {:block, _, _}}), do: false
  defp source_entry?(_entry), do: true

  @spec mixed_entry_position(
          DisplayMap.t(),
          DisplayMap.entry() | nil,
          Minga.Core.Decorations.t(),
          pos_integer(),
          non_neg_integer()
        ) :: Buffer.position() | nil
  defp mixed_entry_position(_display_map, nil, _decorations, _tab_width, _cursor_line), do: nil

  defp mixed_entry_position(
         display_map,
         {line, {:wrapped, segment}},
         decorations,
         tab_width,
         cursor_line
       ) do
    {source, _offset, composed, _rows, _count} = DisplayMap.source(display_map, line)
    [row] = DisplayMap.segments(DisplayMap.source(display_map, line), segment, 1)

    decorations =
      if line == cursor_line, do: Decorations.without_conceals(decorations), else: decorations

    source_map = SourceOffsetMap.new(source, composed, decorations, line, tab_width: tab_width)

    composed_utf16 =
      PositionEncoding.to_lsp({line, row.byte_offset}, composed, :utf16)["character"]

    {line, SourceOffsetMap.composed_utf16_to_source_byte(source_map, composed_utf16, :start)}
  end

  defp mixed_entry_position(_display_map, {line, _type}, _decorations, _tab_width, _cursor_line),
    do: {line, 0}

  @spec wrapped_motion_row(
          :top | :middle | :bottom,
          pos_integer(),
          non_neg_integer()
        ) :: non_neg_integer()
  defp wrapped_motion_row(:top, _visible_rows, margin), do: margin
  defp wrapped_motion_row(:middle, visible_rows, _margin), do: div(visible_rows, 2)

  defp wrapped_motion_row(:bottom, visible_rows, margin),
    do: max(visible_rows - margin - 1, 0)

  @spec wrapped_position_at_row(
          Document.t(),
          Viewport.t(),
          non_neg_integer(),
          pos_integer(),
          keyword()
        ) :: Buffer.position()
  defp wrapped_position_at_row(doc, vp, target_row, content_w, opts) do
    line_count = Document.line_count(doc)
    top = min(vp.top, max(line_count - 1, 0))
    skip = vp.visual_row_offset

    case wrapped_position_at_row(doc, top, skip, target_row, content_w, opts, line_count) do
      {:ok, position} -> position
      :eof -> wrapped_last_position(doc, content_w, opts, line_count)
    end
  end

  @spec wrapped_last_position(Document.t(), pos_integer(), keyword(), pos_integer()) ::
          Buffer.position()

  defp wrapped_last_position(doc, content_w, opts, line_count) do
    line = line_count - 1
    [entry] = WrapMap.compute([Document.line_at(doc, line)], content_w, opts)
    {line, last_wrap_offset(entry)}
  end

  defp last_wrap_offset([row]), do: row.byte_offset
  defp last_wrap_offset([_row | rest]), do: last_wrap_offset(rest)

  @spec wrapped_position_at_row(
          Document.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          keyword(),
          pos_integer()
        ) :: {:ok, Buffer.position()} | :eof
  defp wrapped_position_at_row(_doc, _line, _skip, target_row, _content_w, _opts, _line_count)
       when target_row < 0,
       do: :eof

  defp wrapped_position_at_row(doc, line, skip, target_row, content_w, opts, line_count)
       when line < line_count do
    entry = Document.line_at(doc, line) |> then(&WrapMap.compute([&1], content_w, opts)) |> hd()
    count = length(entry)

    cond do
      skip >= count ->
        wrapped_position_at_row(
          doc,
          line + 1,
          skip - count,
          target_row,
          content_w,
          opts,
          line_count
        )

      target_row == 0 ->
        {:ok, {line, Enum.at(entry, skip).byte_offset}}

      target_row < count - skip ->
        {:ok, {line, Enum.at(entry, skip + target_row).byte_offset}}

      true ->
        wrapped_position_at_row(
          doc,
          line + 1,
          0,
          target_row - (count - skip),
          content_w,
          opts,
          line_count
        )
    end
  end

  defp wrapped_position_at_row(_doc, _line, _skip, _target_row, _content_w, _opts, _line_count),
    do: :eof

  @spec split_window(state(), WindowTree.direction()) :: state()
  defp split_window(%{workspace: %{windows: %{tree: nil}}} = state, _direction), do: state

  defp split_window(state, direction) do
    ws = state.workspace.windows
    active_id = ws.active
    {new_id, ws} = Windows.allocate_id(ws)

    case WindowTree.split(ws.tree, active_id, direction, new_id) do
      {:ok, new_tree} -> apply_split(state, ws, new_tree, active_id, new_id)
      :error -> state
    end
  end

  @spec apply_split(state(), Windows.t(), WindowTree.t(), Window.id(), Window.id()) :: state()
  defp apply_split(state, ws, new_tree, active_id, new_id) do
    case Windows.fetch(ws, active_id) do
      {:ok, %Window{content: {:buffer, buffer}}} ->
        checkpoint = Buffer.cursor_checkpoint(buffer)
        new_window = Window.new(new_id, buffer, 24, 80) |> Window.remember_cursor(checkpoint)

        new_windows =
          ws
          |> Windows.replace_window(
            active_id,
            Window.remember_cursor(Map.fetch!(ws.map, active_id), checkpoint)
          )
          |> Windows.set_tree(new_tree)
          |> Windows.add_window(new_window)

        state = %{
          state
          | workspace: MingaEditor.Session.State.set_windows(state.workspace, new_windows)
        }

        Layout.fit_windows(state)

      :error ->
        state
    end
  end

  @spec navigate_window(state(), WindowTree.nav_direction()) :: state()
  defp navigate_window(%{workspace: %{windows: %{tree: nil}}} = state, _direction), do: state

  defp navigate_window(
         %{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
         :up
       ) do
    if Drawers.focused?(shell.drawers, :output) do
      state = %{state | shell_runtime: Runtime.blur_drawer(state.shell_runtime)}
      restore_window_scope(state)
    else
      navigate_window_to_neighbor(state, :up)
    end
  end

  # When file tree is focused, navigating right unfocuses the tree
  # and restores the scope based on the active window's content type.
  defp navigate_window(state, :right) do
    if FileTreeState.focused?(state.workspace.file_tree) do
      state = update_file_tree(state, &FileTreeState.unfocus/1)
      scope = MingaEditor.Session.State.scope_for_active_window(state.workspace)

      state = %{
        state
        | workspace: MingaEditor.Session.State.set_keymap_scope(state.workspace, scope)
      }

      enter_window_from_file_tree(state, scope)
    else
      navigate_window_to_neighbor(state, :right)
    end
  end

  defp navigate_window(state, direction) do
    navigate_window_to_neighbor(state, direction)
  end

  # An Agent chat window has no buffer of its own; its composer is what takes
  # the keys back from the tree. Focusing the tree blurred it (#3955).
  @spec enter_window_from_file_tree(state(), atom()) :: state()
  defp enter_window_from_file_tree(state, :agent), do: AgentCommands.return_to_chat(state)
  defp enter_window_from_file_tree(state, _scope), do: state

  @spec navigate_window_to_neighbor(state(), WindowTree.nav_direction()) :: state()
  defp navigate_window_to_neighbor(state, direction) do
    screen = Layout.get(state).editor_area

    case WindowTree.focus_neighbor(
           state.workspace.windows.tree,
           state.workspace.windows.active,
           direction,
           screen
         ) do
      {:ok, neighbor_id} ->
        MingaEditor.WindowFocus.focus(state, neighbor_id)

      :error ->
        # No neighbor in that direction; check if an edge panel is there.
        maybe_focus_edge_panel(state, direction)
    end
  end

  @spec maybe_focus_edge_panel(state(), :left | :right | :up | :down) :: state()
  defp maybe_focus_edge_panel(
         %{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
         :down
       ) do
    # `C-w j` returns to an output or quickfix drawer below the windows, as Vim's does to its quickfix window.
    if Drawers.showing?(shell.drawers, :output) or Drawers.showing?(shell.drawers, :quickfix) do
      runtime =
        Runtime.install_traditional_state(
          state.shell_runtime,
          TraditionalState.focus_drawer(shell)
        )

      %{state | shell_runtime: runtime}
      |> update_file_tree(&FileTreeState.unfocus/1)
      |> restore_window_scope()
    else
      state
    end
  end

  defp maybe_focus_edge_panel(state, direction), do: maybe_focus_file_tree(state, direction)

  @spec restore_window_scope(state()) :: state()
  defp restore_window_scope(state) do
    scope = MingaEditor.Session.State.scope_for_active_window(state.workspace)
    %{state | workspace: MingaEditor.Session.State.set_keymap_scope(state.workspace, scope)}
  end

  @spec maybe_focus_file_tree(state(), :left | :right | :up | :down) :: state()
  defp maybe_focus_file_tree(state, :left) do
    if FileTreeState.visible?(state.workspace.file_tree) do
      MingaEditor.Commands.FileTree.focus_tree(state)
    else
      state
    end
  end

  defp maybe_focus_file_tree(state, _direction), do: state

  @spec close_window(state()) :: state()
  defp close_window(%{workspace: %{windows: %{tree: nil}}} = state), do: state

  defp close_window(state) do
    windows = state.workspace.windows

    case Windows.active_struct(windows) do
      %Window{content: {:subagent_peek, _identity}} ->
        SubagentPeekWorkflow.close(state)

      %Window{content: {:agent_chat, id}} when is_binary(id) ->
        MingaEditor.Agent.ConversationWorkflow.close_visible(state)

      %Window{id: parent, content: {:agent_chat, _conversation_id}} ->
        state |> SubagentPeekWorkflow.close_for_parent(parent) |> remove_active_window()

      %Window{id: parent} ->
        if TaskReviewWorkflow.focused(state) do
          TaskReviewWorkflow.close(state)
        else
          state |> TaskReviewWorkflow.close_for_parent(parent) |> remove_active_window()
        end

      nil ->
        state
    end
  end

  @spec remove_active_window(state()) :: state()
  defp remove_active_window(state) do
    ws = state.workspace.windows

    case Windows.remove_active_window(ws) do
      {:ok, removed_windows, survivor} ->
        state
        |> MingaEditor.WindowFocus.focus_surviving_window(removed_windows, survivor)
        |> Layout.invalidate()

      :error ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "Cannot close the last window"
        )
    end
  end

  # ── Private helpers ──────────────────────────────────────────────────────

  @spec structural_nav(state(), structural_nav_action()) :: state()
  defp structural_nav(%{workspace: %{buffers: %{active: buf}}} = state, action)
       when is_pid(buf) do
    {row, col} = Buffer.cursor(buf)

    case ParserManager.request_structural_nav(
           buf,
           row,
           col,
           structural_nav_action_code(action),
           state.parser.parser_manager
         ) do
      %StructuralNavResult{type_name: type_name} = result ->
        Buffer.move_to(buf, StructuralNavResult.start_position(result))
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "→ #{type_name}")

      nil ->
        state
    end
  end

  defp structural_nav(state, _action), do: state

  @spec structural_nav_action_code(structural_nav_action()) :: 0..3
  defp structural_nav_action_code(:parent), do: 0
  defp structural_nav_action_code(:first_child), do: 1
  defp structural_nav_action_code(:next_sibling), do: 2
  defp structural_nav_action_code(:prev_sibling), do: 3

  @spec update_file_tree(state(), (FileTreeState.t() -> FileTreeState.t())) :: state()
  defp update_file_tree(state, fun) when is_function(fun, 1) do
    %{
      state
      | workspace:
          MingaEditor.Session.State.set_file_tree(
            state.workspace,
            fun.(state.workspace.file_tree)
          )
    }
  end

  @spec visual_line_move(GenServer.server(), state(), :up | :down, non_neg_integer()) :: state()
  defp visual_line_move(buf, state, direction, desired_col) do
    content_w = content_width(state)
    opts = [{:desired_col, desired_col} | wrap_opts(buf, width_oracle(state))]

    Buffer.apply_motion(buf, fn doc, pos ->
      case direction do
        :down -> Minga.Editing.visual_line_down(doc, pos, content_w, opts)
        :up -> Minga.Editing.visual_line_up(doc, pos, content_w, opts)
      end
    end)

    state
  end

  @spec reset_desired_col(state()) :: state()
  defp reset_desired_col(state),
    do: %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            state.workspace,
            MingaEditor.VimState.set_desired_col(state.workspace.editing, nil)
          )
    }

  @spec discard_stale_replace_history(state()) :: state()
  defp discard_stale_replace_history(
         %{
           workspace: %{
             buffers: %{active: buf},
             editing: %{mode_state: %Mode.ReplaceState{history: {_, _}} = ms}
           }
         } = state
       ) do
    if Mode.ReplaceState.at_cursor?(ms, buf, Buffer.cursor(buf)) do
      state
    else
      MingaEditor.Editing.update_mode_state(state, &Mode.ReplaceState.clear_history/1)
    end
  end

  defp discard_stale_replace_history(state), do: state

  @spec compute_desired_col(state(), GenServer.server()) :: non_neg_integer()
  defp compute_desired_col(state, buf) do
    %CursorContext{byte_column: col, line_text: line_text} = Buffer.cursor_context(buf)

    if effective_wrap_enabled?(state, buf) do
      content_w = content_width(state)
      opts = wrap_opts(buf, width_oracle(state))
      wrap_entry = WrapMap.compute([line_text], content_w, opts) |> hd()
      {_vrow_idx, vrow_col} = VisualLine.source_byte_to_visual(wrap_entry, col, opts)
      vrow_col
    else
      VisualLine.display_col_at_byte(line_text, col, unwrapped_column_opts(state, buf))
    end
  end

  @spec non_wrapped_vertical_move(GenServer.server(), state(), :up | :down, non_neg_integer()) ::
          state()
  defp non_wrapped_vertical_move(buf, state, direction, desired_col) do
    column_opts = unwrapped_column_opts(state, buf)
    endpoint = if state.workspace.editing.mode == :normal, do: :grapheme, else: :caret

    Buffer.apply_motion(buf, fn doc, {line, col} ->
      target_line =
        case direction do
          :down -> min(line + 1, Document.line_count(doc) - 1)
          :up -> max(line - 1, 0)
        end

      if target_line == line do
        {line, col}
      else
        target_text = Document.line_at(doc, target_line)
        byte_col = VisualLine.byte_at_display_col(target_text, desired_col, endpoint, column_opts)
        {target_line, byte_col}
      end
    end)

    skip_folded_line(state, buf, direction)
  end

  @spec unwrapped_column_opts(state(), GenServer.server()) :: VisualLine.wrap_opts()
  defp unwrapped_column_opts(state, buf) do
    [oracle: width_oracle(state), tab_width: Buffer.get_option(buf, :tab_width)]
  end

  @spec visual_line_edge(GenServer.server(), state(), :start | :end) :: state()
  defp visual_line_edge(buf, state, edge) do
    content_w = content_width(state)
    opts = wrap_opts(buf, width_oracle(state))

    Buffer.apply_motion(buf, fn doc, pos ->
      case edge do
        :start -> Minga.Editing.visual_line_start(doc, pos, content_w, opts)
        :end -> Minga.Editing.visual_line_end(doc, pos, content_w, opts)
      end
    end)

    state
  end

  @spec logical_line_start(GenServer.server()) :: :ok
  defp logical_line_start(buf) do
    Buffer.apply_motion(buf, fn _doc, {line, _col} -> {line, 0} end)
  end

  @spec logical_line_end(GenServer.server()) :: :ok
  defp logical_line_end(buf) do
    Buffer.apply_motion(buf, &Minga.Editing.line_end/2)
  end

  @spec content_width(state()) :: pos_integer()
  defp content_width(state) do
    layout = Layout.get(state)
    content_w = Layout.active_content_width(layout, state)
    line_count = Buffer.line_count(state.workspace.buffers.active)
    gutter_w = gutter_width(state.workspace.buffers.active, line_count)

    max(content_w - gutter_w, 1)
  end

  @spec gutter_width(pid(), non_neg_integer()) :: non_neg_integer()
  defp gutter_width(buf, line_count) do
    line_number_style =
      try do
        Buffer.get_option(buf, :line_numbers)
      catch
        :exit, _ -> :absolute
      end

    line_number_w =
      if line_number_style == :none do
        0
      else
        Viewport.gutter_width(line_count)
      end

    Gutter.total_width(line_number_w)
  end

  @spec wrapped_scroll_down_line(
          state(),
          pid(),
          Viewport.t(),
          {non_neg_integer(), non_neg_integer()},
          RenderSnapshot.t()
        ) :: {Viewport.t(), {non_neg_integer(), non_neg_integer()}}
  defp wrapped_scroll_down_line(state, buf, vp, cursor, source) do
    vp = Viewport.source_rows(vp)
    content_w = content_width(state)
    oracle = width_oracle(state)
    top_rows = visual_row_count_for_line(buf, vp.top, content_w, oracle)
    current_row = cursor_visual_screen_row(buf, vp, cursor, content_w, oracle)
    last_line = RenderSnapshot.last_text_line(source)

    # The rows of the last lines are measured only once the top reaches the last line of text.
    last_top =
      if vp.top >= last_line,
        do:
          Viewport.last_visual_top(
            vp,
            last_line,
            source.line_count,
            &visual_row_count_for_line(buf, &1, content_w, oracle)
          ),
        else: {last_line, 0}

    new_vp = Viewport.scroll_visual_row_down(vp, top_rows, last_top, scroll_margin(buf))

    opts = wrap_opts(buf, oracle)

    new_cursor =
      if current_row <= 0 do
        Minga.Editing.visual_line_down(Buffer.snapshot(buf), cursor, content_w, opts)
      else
        cursor
      end

    {new_vp, new_cursor}
  end

  @spec wrapped_scroll_up_line(
          state(),
          pid(),
          Viewport.t(),
          {non_neg_integer(), non_neg_integer()},
          non_neg_integer()
        ) :: {Viewport.t(), {non_neg_integer(), non_neg_integer()}}
  defp wrapped_scroll_up_line(state, buf, vp, cursor, total_lines) do
    vp = Viewport.source_rows(vp)
    content_w = content_width(state)
    oracle = width_oracle(state)
    prev_rows = visual_row_count_for_line(buf, max(vp.top - 1, 0), content_w, oracle)
    current_row = cursor_visual_screen_row(buf, vp, cursor, content_w, oracle)
    new_vp = Viewport.scroll_visual_row_up(vp, prev_rows, total_lines, scroll_margin(buf))
    visible_rows = Viewport.content_rows(vp)

    opts = wrap_opts(buf, oracle)

    new_cursor =
      if current_row >= visible_rows - 1 do
        Minga.Editing.visual_line_up(Buffer.snapshot(buf), cursor, content_w, opts)
      else
        cursor
      end

    {new_vp, new_cursor}
  end

  @spec visual_row_count_for_line(
          pid(),
          non_neg_integer(),
          pos_integer(),
          Minga.Core.WidthOracle.t()
        ) :: pos_integer()
  defp visual_row_count_for_line(buf, line, content_w, oracle) do
    snapshot = Buffer.render_snapshot(buf, line, 1)
    text = List.first(snapshot.lines) || ""
    WrapMap.count_rows(text, content_w, wrap_opts(buf, oracle))
  catch
    :exit, _ -> 1
  end

  @spec cursor_visual_screen_row(
          pid(),
          Viewport.t(),
          {non_neg_integer(), non_neg_integer()},
          pos_integer(),
          Minga.Core.WidthOracle.t()
        ) :: integer()
  defp cursor_visual_screen_row(buf, vp, {cursor_line, cursor_col}, content_w, oracle) do
    line_count = max(cursor_line - vp.top + 1, 1)
    snapshot = Buffer.render_snapshot(buf, vp.top, line_count)
    lines = snapshot.lines
    line_idx = cursor_line - vp.top

    if line_idx < 0 or line_idx >= Enum.count(lines) do
      0
    else
      visual_row_in_lines(lines, line_idx, cursor_col, content_w, wrap_opts(buf, oracle)) -
        vp.visual_row_offset
    end
  catch
    :exit, _ -> 0
  end

  @spec visual_row_in_lines(
          [String.t()],
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          keyword()
        ) ::
          non_neg_integer()
  defp visual_row_in_lines(lines, line_idx, cursor_col, content_w, opts) do
    wrap_map = WrapMap.compute(lines, content_w, opts)
    {visual_row, _row} = WrapMap.row_at_byte(Enum.at(wrap_map, line_idx), cursor_col)
    rows_before = wrap_map |> Enum.take(line_idx) |> WrapMap.visual_row_count()
    rows_before + visual_row
  end

  @spec center_wrapped_viewport(
          pid(),
          Viewport.t(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer(),
          :center | :top | :bottom,
          Minga.Core.WidthOracle.t()
        ) :: Viewport.t()
  defp center_wrapped_viewport(
         buf,
         vp,
         cursor_line,
         cursor_col,
         content_w,
         _total_lines,
         position,
         oracle
       ) do
    snapshot = Buffer.render_snapshot(buf, cursor_line, 1)
    text = List.first(snapshot.lines) || ""
    [entry] = WrapMap.compute([text], content_w, wrap_opts(buf, oracle))
    {cursor_visual_row, _row} = WrapMap.row_at_byte(entry, cursor_col)
    visible = Viewport.content_rows(vp)

    # The target row is in the cursor's line, so it is never past the last visual row: like Neovim, `zt` on the last
    # line brings it to the top.
    target_offset = wrapped_target_offset(cursor_visual_row, visible, position)
    Viewport.put_top_visual(vp, cursor_line, target_offset, max(Enum.count(entry), 1))
  catch
    :exit, _ -> vp
  end

  @spec wrapped_target_offset(non_neg_integer(), pos_integer(), :center | :top | :bottom) ::
          non_neg_integer()
  defp wrapped_target_offset(cursor_visual_row, visible, :center) do
    max(cursor_visual_row - div(visible, 2), 0)
  end

  defp wrapped_target_offset(cursor_visual_row, _visible, :top), do: cursor_visual_row

  defp wrapped_target_offset(cursor_visual_row, visible, :bottom) do
    max(cursor_visual_row - visible + 1, 0)
  end

  @spec wrap_opts(pid(), Minga.Core.WidthOracle.t()) :: keyword()
  defp wrap_opts(buf, oracle) do
    [
      breakindent: Buffer.get_option(buf, :breakindent),
      linebreak: Buffer.get_option(buf, :linebreak),
      oracle: oracle,
      tab_width: Buffer.get_option(buf, :tab_width)
    ]
  catch
    :exit, _ -> [breakindent: true, linebreak: true, oracle: oracle, tab_width: 2]
  end

  @spec width_oracle(state()) :: Minga.Core.WidthOracle.t()
  defp width_oracle(state) do
    MingaEditor.Frontend.Capabilities.width_oracle(state.frontend.capabilities)
  end

  @spec wrap_enabled?(pid()) :: boolean()
  defp wrap_enabled?(buf) do
    Buffer.get_option(buf, :wrap)
  catch
    :exit, _ -> false
  end

  @spec effective_wrap_enabled?(state(), pid()) :: boolean()
  defp effective_wrap_enabled?(state, buf) do
    wrap_enabled?(buf) and not wrap_disabled_by_active_window?(state, buf)
  end

  @spec wrap_disabled_by_active_window?(state(), pid()) :: boolean()
  defp wrap_disabled_by_active_window?(state, buf) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      nil ->
        false

      %Window{fold_map: fold_map} = window ->
        if FoldMap.empty?(fold_map) do
          try do
            DisplayMap.required?(window.fold_map, Buffer.decorations(buf))
          catch
            :exit, _ -> false
          end
        else
          true
        end
    end
  end

  # After a buffer move, check if the cursor landed on a folded (hidden) line.
  # If so, move it to the next/prev visible line using the active window's fold map.
  @spec skip_folded_line(state(), pid(), :up | :down) :: state()
  defp skip_folded_line(state, buf, direction) do
    case active_fold_map(state) do
      nil -> state
      fm -> maybe_skip_fold(fm, buf, direction, state)
    end
  end

  # An unwrapped viewport's top counts visible lines: a closed fold is one, and the lines it hides are none. These
  # convert a buffer line and the line total to that unit before viewport arithmetic. Without folds both are unchanged.
  @spec viewport_folds(state()) :: FoldMap.t()
  defp viewport_folds(state), do: active_fold_map(state) || FoldMap.new()

  @spec viewport_rows(state(), non_neg_integer(), non_neg_integer()) ::
          {row :: non_neg_integer(), rows :: non_neg_integer()}
  defp viewport_rows(state, line, total_lines) do
    folds = viewport_folds(state)
    {FoldMap.buffer_to_visible(folds, line), FoldMap.visible_line_count(folds, total_lines)}
  end

  # Scrolls one visible line and returns the cursor the scroll leaves. The cursor moves only when the scroll pushes
  # it, and then to the line its new row shows.
  @spec scroll_line(
          state(),
          Viewport.t(),
          Buffer.position(),
          non_neg_integer(),
          (Viewport.t(), non_neg_integer(), non_neg_integer() ->
             {Viewport.t(), non_neg_integer()})
        ) :: {Viewport.t(), Buffer.position()}
  defp scroll_line(state, viewport, {line, col} = cursor, total_lines, scroll) do
    folds = viewport_folds(state)
    {row, rows} = viewport_rows(state, line, total_lines)

    case scroll.(viewport, row, rows) do
      {scrolled, ^row} ->
        {scrolled, cursor}

      {scrolled, pushed} ->
        {scrolled, {FoldMap.visible_to_buffer(folds, min(pushed, max(rows - 1, 0))), col}}
    end
  end

  @spec active_fold_map(state()) :: FoldMap.t() | nil
  defp active_fold_map(state) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      nil -> nil
      %Window{fold_map: fm} -> if FoldMap.empty?(fm), do: nil, else: fm
    end
  end

  @spec maybe_skip_fold(FoldMap.t(), pid(), :up | :down, state()) :: state()
  defp maybe_skip_fold(fm, buf, direction, state) do
    {cursor_line, _col} = Buffer.cursor(buf)

    if FoldMap.folded?(fm, cursor_line) do
      target = fold_skip_target(fm, cursor_line, direction)
      Buffer.move_to(buf, {target, 0})
    end

    state
  end

  @spec fold_skip_target(FoldMap.t(), non_neg_integer(), :up | :down) :: non_neg_integer()
  defp fold_skip_target(fm, cursor_line, :down), do: FoldMap.next_visible(fm, cursor_line - 1)
  defp fold_skip_target(fm, cursor_line, :up), do: FoldMap.prev_visible(fm, cursor_line + 1)

  # ── Viewport helpers for scroll commands ──────────────────────────────────

  # Delegates to EditorState shared helpers.
  defp active_viewport(state),
    do:
      MingaEditor.Session.State.current_viewport(
        state.workspace,
        state.frontend.terminal_viewport
      )

  defp put_active_viewport(state, new_vp),
    do: %{
      state
      | workspace: MingaEditor.Session.State.update_current_viewport(state.workspace, new_vp)
    }

  @spec scroll_margin(pid()) :: non_neg_integer()
  defp scroll_margin(buf) do
    Buffer.get_option(buf, :scroll_margin)
  catch
    :exit, _ -> 5
  end

  # Pages like Vim: the view and the cursor move the same distance, so the cursor keeps its screen row. The view moves
  # through the same resolver as a wheel scroll of that distance (`BufferScroll.advance/4`), so ⌃d and a half-page
  # wheel scroll land on the same top, and like the wheel it may go past the end until the last line is the top row.
  # At either end the view stops and the cursor goes on to the first or last line.
  #
  # The distance is in the unit the wheel moves this pane by: rows of the row layout with virtual lines or closed
  # decoration folds, screen rows when the pane wraps, and visible lines otherwise, where a closed fold is one line.
  # So the cursor never lands inside a fold, and a long wrapped line moves it as far as it moves the view.
  #
  # A wheel scroll can leave the cursor off screen. A page key then starts from the view the user scrolled to, not from
  # the cursor: the cursor first takes the nearest screen row inside the scroll margin, then pages with the view.
  @spec page(state(), (pos_integer() -> non_neg_integer()), 1 | -1) :: state()
  defp page(%{workspace: %{buffers: %{active: buf}}} = state, rows_of, direction)
       when is_pid(buf) do
    vp = active_viewport(state)
    rows = max(rows_of.(Viewport.content_rows(vp)), 1)

    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      %Window{content: {:buffer, ^buf}} = window ->
        page_window(state, window, buf, rows * direction)

      _other ->
        Helpers.page_move(buf, viewport_folds(state), page_lines(buf, rows) * direction)
        state
    end
  end

  defp page(state, _rows_of, _direction), do: state

  @spec page_window(state(), Window.t(), pid(), integer()) :: state()
  defp page_window(state, window, buf, distance) do
    vp = window.viewport
    margin = page_margin(buf, vp)

    cond do
      effective_wrap_enabled?(state, buf) ->
        page_wrapped(state, window, buf, distance, margin)

      layout = BufferScroll.row_layout(state, window, buf) ->
        {cursor_line, _col} = Buffer.cursor(buf)
        top = RowLayout.top_rank(layout, vp, window.fold_map)
        cursor = in_view(RowLayout.line_rank(layout, cursor_line), top, vp, margin)
        state = scroll_window(state, window, buf, distance)
        target = clamp_rank(cursor + distance, RowLayout.total_rows(layout))
        {line, _group_row} = RowLayout.row_at(layout, target)
        Helpers.page_move_to(buf, line)
        state

      true ->
        {cursor_line, _col} = Buffer.cursor(buf)
        folds = window.fold_map
        total = FoldMap.visible_line_count(folds, Buffer.line_count(buf))
        distance = page_lines(buf, abs(distance)) * sign(distance)
        cursor = in_view(FoldMap.buffer_to_visible(folds, cursor_line), vp.top, vp, margin)
        state = scroll_window(state, window, buf, distance)

        Helpers.page_move_to(
          buf,
          FoldMap.visible_to_buffer(folds, clamp_rank(cursor + distance, total))
        )

        state
    end
  end

  # A wrapped pane pages by screen rows: the view through the wheel resolver, the cursor by visual rows.
  @spec page_wrapped(state(), Window.t(), pid(), integer(), non_neg_integer()) :: state()
  defp page_wrapped(state, window, buf, distance, margin) do
    vp = Viewport.source_rows(window.viewport)
    content_w = content_width(state)
    oracle = width_oracle(state)
    opts = wrap_opts(buf, oracle)

    state = scroll_window(state, window, buf, distance)

    Buffer.apply_motion(buf, fn doc, cursor ->
      # An edit may have removed the top line or shortened its wrapped rows.
      top = min(vp.top, Document.line_count(doc) - 1)

      vp =
        if vp.visual_row_offset == 0 do
          Viewport.put_top(vp, top)
        else
          row_count = doc |> Document.line_at(top) |> WrapMap.count_rows(content_w, opts)
          Viewport.put_top_visual(vp, top, vp.visual_row_offset, row_count)
        end

      {start, steps} =
        case wrapped_screen_row(doc, vp, cursor, content_w, opts) do
          {:in_view, _row} ->
            {cursor, distance}

          {:off_screen, row} ->
            row = row |> max(margin) |> min(Viewport.content_rows(vp) - 1 - margin)
            {{top, 0}, vp.visual_row_offset + row + distance}
        end

      walk_visual_rows(doc, start, steps, content_w, opts)
    end)

    state
  end

  # Where the cursor sits among the view's screen rows. Off screen, the row is -1 above the view and the row count
  # below it.
  @spec wrapped_screen_row(
          Document.t(),
          Viewport.t(),
          Buffer.position(),
          pos_integer(),
          keyword()
        ) :: {:in_view | :off_screen, integer()}
  defp wrapped_screen_row(doc, vp, {line, col}, content_w, opts) do
    rows = Viewport.content_rows(vp)
    line_idx = line - vp.top

    cond do
      line_idx < 0 ->
        {:off_screen, -1}

      line_idx >= rows ->
        {:off_screen, rows}

      true ->
        lines = Document.lines(doc, vp.top, line_idx + 1)
        row = visual_row_in_lines(lines, line_idx, col, content_w, opts) - vp.visual_row_offset

        cond do
          row < 0 -> {:off_screen, -1}
          row >= rows -> {:off_screen, rows}
          true -> {:in_view, row}
        end
    end
  end

  @spec walk_visual_rows(Document.t(), Buffer.position(), integer(), pos_integer(), keyword()) ::
          Buffer.position()
  defp walk_visual_rows(_doc, pos, 0, _content_w, _opts), do: pos

  defp walk_visual_rows(doc, pos, steps, content_w, opts) when steps > 0 do
    case Minga.Editing.visual_line_down(doc, pos, content_w, opts) do
      ^pos -> pos
      next -> walk_visual_rows(doc, next, steps - 1, content_w, opts)
    end
  end

  defp walk_visual_rows(doc, pos, steps, content_w, opts) do
    case Minga.Editing.visual_line_up(doc, pos, content_w, opts) do
      ^pos -> pos
      next -> walk_visual_rows(doc, next, steps + 1, content_w, opts)
    end
  end

  # The cursor's rank, or, when it is off screen, the rank of the nearest screen row inside the scroll margin.
  @spec in_view(non_neg_integer(), non_neg_integer(), Viewport.t(), non_neg_integer()) ::
          non_neg_integer()
  defp in_view(cursor, top, vp, margin) do
    rows = Viewport.content_rows(vp)

    if cursor >= top and cursor < top + rows do
      cursor
    else
      row = (cursor - top) |> max(margin) |> min(rows - 1 - margin)
      top + row
    end
  end

  @spec page_margin(pid(), Viewport.t()) :: non_neg_integer()
  defp page_margin(buf, vp), do: min(scroll_margin(buf), div(Viewport.content_rows(vp) - 1, 2))

  @spec clamp_rank(integer(), non_neg_integer()) :: non_neg_integer()
  defp clamp_rank(rank, total), do: rank |> max(0) |> min(max(total - 1, 0))

  @spec scroll_window(state(), Window.t(), pid(), integer()) :: state()
  defp scroll_window(state, %Window{id: id} = window, buf, delta) do
    {scrolled, _cursor} = BufferScroll.advance(state, window, buf, delta)
    windows = Windows.replace_window(state.workspace.windows, id, scrolled)
    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  @spec sign(integer()) :: 1 | -1
  defp sign(n) when n < 0, do: -1
  defp sign(_n), do: 1

  # The visible lines `display_rows` rows hold below the cursor, where a block decoration takes rows of its own. Past
  # the end of the file every row is one line, because the view may scroll there.
  @spec page_lines(pid(), pos_integer()) :: pos_integer()
  defp page_lines(buf, display_rows) do
    decorations = Buffer.decorations(buf)
    {cursor_line, _} = Buffer.cursor(buf)
    total = max(Buffer.line_count(buf), cursor_line + display_rows)
    Viewport.effective_page_lines(cursor_line, display_rows, decorations, total)
  catch
    :exit, _ -> display_rows
  end

  # When G is pressed in an agent chat window, re-pin so streaming
  # auto-follows again. For normal buffer windows this is a no-op.
  @spec maybe_repin_agent_chat(state()) :: state()
  defp maybe_repin_agent_chat(state) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      %Window{id: win_id, content: {:agent_chat, _}} ->
        %{
          state
          | workspace:
              MingaEditor.Session.State.set_windows(
                state.workspace,
                MingaEditor.State.Windows.set_pinned(state.workspace.windows, win_id, true)
              )
        }

      _ ->
        state
    end
  end

  commands(@command_specs)
end
