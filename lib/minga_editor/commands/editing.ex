defmodule MingaEditor.Commands.Editing do
  @moduledoc """
  Single-key and multi-key editing commands: insert/delete, join, replace,
  case toggle, indent/dedent, undo/redo, and paste.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.Cursor
  alias Minga.Buffer.Document
  alias Minga.Buffer.Operation
  alias Minga.Buffer.Position
  alias Minga.Language
  alias Minga.Editing.Motion.Char
  alias Minga.Parser.Manager, as: ParserManager

  alias MingaEditor.ChangeTracking
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.Indent
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.UI.Highlight
  alias MingaEditor.State.Registers

  alias Minga.Mode
  alias Minga.Mode.ReplaceState
  alias Minga.Mode.VisualState

  @type state :: EditorState.t()

  @typep line_range :: {non_neg_integer(), non_neg_integer()}
  @typep line_target :: {state(), pid(), line_range() | nil}
  @typep char_line_action :: :indent_motion | :dedent_motion | :reindent_motion | :comment_motion
  @typep char_search ::
           {:char_search, Char.direction(), String.t(), pos_integer(), Char.search_kind()}

  @command_specs [
    {:delete_before, "Delete character before cursor (backspace)", true},
    {:delete_at, "Delete character at cursor (delete)", true},
    {:insert_newline, "Insert a newline at cursor", true},
    {:insert_tab, "Insert indentation at cursor", true},
    {:insert_line_below, "Insert line below", true},
    {:insert_line_above, "Insert line above", true},
    {:join_lines, "Join lines", true},
    {:toggle_case, "Toggle character case", true},
    {:replace_restore, "Restore replaced character", true},
    {:undo, "Undo the last change", true},
    {:redo, "Redo the last undone change", true},
    {:undo_agent_session, "Reject all changes from the latest Minga task in this buffer", true},
    {:keep_blocking_change, "Keep the Minga change blocking your undo", true},
    {:reject_blocking_change, "Reject the Minga change blocking your undo", true},
    {:keep_minga_change, "Keep the Minga change at the cursor or in the selection", true},
    {:reject_minga_change, "Reject the Minga change at the cursor or in the selection", true},
    {:act_menu, "Act on the current target", false},
    {:result_list_visit, "Visit result list row", true},
    {:result_list_close, "Close result list", true},
    {:paste_before, "Paste before cursor", true},
    {:paste_after, "Paste after cursor", true},
    {:indent_line, "Indent line", true},
    {:dedent_line, "Dedent line", true},
    {:comment_line, "Toggle comment on line", true},
    {:comment_visual_selection, "Toggle comment on selection", true},
    {:indent_visual_selection, "Indent visual selection", true},
    {:dedent_visual_selection, "Dedent visual selection", true},
    {:reindent_visual_selection, "Re-indent visual selection", true},
    {:cmd_copy, "Copy to system clipboard (Cmd+C)", true},
    {:cmd_cut, "Cut to system clipboard (Cmd+X)", true}
  ]

  @spec execute(state(), Mode.command()) :: state()

  def execute(state, :act_menu), do: ActMenuWorkflow.open(state)
  def execute(state, :result_list_visit), do: ResultListWorkflow.visit_cursor(state)
  def execute(state, :result_list_close), do: ResultListWorkflow.close(state)

  # ── Deletion ──────────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :delete_before) do
    if Buffer.get_option(buf, :autopair) do
      execute_autopair_delete(state, buf)
    else
      Buffer.delete_before(buf)
      state
    end
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :delete_at) do
    Buffer.delete_at(buf)
    state
  end

  # Normal-mode x: deletes count character(s) at cursor and yanks them into the register.
  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:delete_chars_at, count})
      when is_integer(count) and count > 0 do
    deleted = collect_chars_at(buf, count)

    if deleted != "" do
      Helpers.put_register(state, deleted, :delete)
    else
      state
    end
  end

  # Normal-mode X: deletes count character(s) before cursor and yanks them into the register.
  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:delete_chars_before, count})
      when is_integer(count) and count > 0 do
    deleted = collect_chars_before(buf, count)

    if deleted != "" do
      Helpers.put_register(state, deleted, :delete)
    else
      state
    end
  end

  # ── Insertion ─────────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :insert_newline) do
    {line, col} = Buffer.cursor(buf)
    block_closing = block_closing_for_enter(state, buf, line, col)
    separator = Buffer.line_separator_for_insert(buf, line)
    Buffer.insert_text(buf, separator)

    indent = Indent.compute_for_line(buf, line + 1, indent_opts(state, buf))
    indent = block_inner_indent(buf, indent, block_closing)
    insert_indent(buf, indent)
    insert_block_closing(buf, indent, block_closing, separator)

    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:insert_char, char})
      when is_binary(char) do
    if Buffer.get_option(buf, :autopair) do
      execute_autopair_insert(state, buf, char)
    else
      Buffer.insert_char(buf, char)
    end

    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :insert_tab) do
    Buffer.insert_text(buf, tab_text_at_cursor(buf))
    state
  end

  # ── Open lines ────────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :insert_line_below) do
    {line, _col} = Buffer.cursor(buf)

    Buffer.insert_lines_below(buf, Buffer.line_separator_for_insert(buf, line))

    indent = Indent.compute_for_line(buf, line + 1, indent_opts(state, buf))
    insert_indent(buf, indent)

    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :insert_line_above) do
    {line, _col} = Buffer.cursor(buf)
    fallback_indent = copy_indent_for_line_above(buf, line)

    Buffer.insert_lines_above(buf, Buffer.line_separator_for_insert(buf, line))

    opts = Keyword.put(indent_opts(state, buf), :fallback, fallback_indent)
    indent = Indent.compute_for_line(buf, line, opts)
    insert_indent(buf, indent)

    state
  end

  # ── Single-key editing ────────────────────────────────────────────────────

  def execute(state, :join_lines), do: execute(state, {:join_lines, 2})

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:join_lines, count}) do
    {version, {line, _col}} = Buffer.inspection_marker(buf)
    join_next_rows(buf, version, line, max(count - 1, 1))
    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:replace_char, char}) do
    {line, col} = position = Buffer.cursor(buf)

    if Buffer.apply_edit(buf, line, col, line, col, char) == :ok,
      do: Buffer.move_to(buf, position)

    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :toggle_case) do
    {line, col} = Buffer.cursor(buf)

    case Buffer.lines(buf, line, 1) do
      [text] when col < byte_size(text) ->
        # Extract grapheme at byte_col
        rest = binary_part(text, col, byte_size(text) - col)

        case String.next_grapheme(rest) do
          {char, _} ->
            toggled = Helpers.toggle_char_case(char)
            Buffer.delete_at(buf)
            Buffer.insert_char(buf, toggled)

          nil ->
            :ok
        end

      _ ->
        :ok
    end

    state
  end

  # ── Replace mode ──────────────────────────────────────────────────────────

  def execute(
        %{workspace: %{editing: %{mode_state: %ReplaceState{} = ms}, buffers: %{active: buf}}} =
          state,
        {:replace_overwrite, char}
      ) do
    new_ms =
      case Buffer.overwrite_at_cursor(buf, char) do
        {:ok, before, committed, receipt} ->
          receipts = ReplaceState.receipts_at(ms, {buf, before})
          ReplaceState.save_history(ms, {buf, committed}, [receipt | receipts])

        {:error, :read_only} ->
          ReplaceState.clear_history(ms)
      end

    MingaEditor.Editing.update_mode_state(state, fn _ -> new_ms end)
  end

  def execute(state, {:replace_overwrite, _char}), do: state

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode_state: %ReplaceState{history: {{buf, marker}, [receipt | rest]}} = ms}
          }
        } = state,
        :replace_restore
      ) do
    new_ms =
      case Buffer.restore_overwrite(buf, marker, receipt) do
        {:ok, committed} ->
          ReplaceState.save_history(ms, {buf, committed}, rest)

        {:error, _reason} ->
          ReplaceState.clear_history(ms)
      end

    MingaEditor.Editing.update_mode_state(state, fn _ -> new_ms end)
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %ReplaceState{history: {_, _}}}}} = state,
        :replace_restore
      ),
      do: MingaEditor.Editing.update_mode_state(state, &ReplaceState.clear_history/1)

  def execute(state, :replace_restore), do: state

  # ── Undo / redo ───────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, operation)
      when operation in [:undo, :redo],
      do: BlockedReviewWorkflow.move_history(state, buf, operation)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :keep_blocking_change),
    do: BlockedReviewWorkflow.decide(state, buf, :keep)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :reject_blocking_change),
    do: BlockedReviewWorkflow.decide(state, buf, :reject)

  def execute(state, command) when command in [:keep_minga_change, :reject_minga_change],
    do: execute(state, {command, nil})

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {command, count})
      when command in [:keep_minga_change, :reject_minga_change] do
    decision = if command == :keep_minga_change, do: :keep, else: :reject

    cond do
      count == nil and BlockedReviewWorkflow.offered_for?(state, buf) ->
        BlockedReviewWorkflow.decide(state, buf, decision)

      decision == :reject ->
        RejectWorkflow.reject_change(state, buf, {{:cursor, count || 1}, {:normal, count}})

      true ->
        InFileReview.decide(state, buf, {:cursor, count || 1}, decision, {:normal, count})
    end
  end

  def execute(
        %{
          workspace: %{
            buffers: %{active: buffer},
            editing: %{mode_state: %VisualState{} = visual}
          }
        } =
          state,
        {:review_visual, buffer, version, command}
      ) do
    decision = if command == :keep_minga_change, do: :keep, else: :reject
    cursor = Buffer.cursor(buffer)
    selection = {:visual, visual.visual_type, visual.visual_anchor, cursor, version}

    if decision == :reject,
      do: RejectWorkflow.reject_change(state, buffer, {selection, {:visual, visual, cursor}}),
      else: InFileReview.decide(state, buffer, selection, decision, {:visual, visual, cursor})
  end

  def execute(state, {:review_visual, _buffer, _version, _command}), do: state

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :undo_agent_session),
    do: RejectWorkflow.reject_task(state, buf)

  # ── Paste ─────────────────────────────────────────────────────────────────

  def execute(state, :paste_before), do: execute(state, {:paste_before, 1})

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:paste_before, count}
      )
      when is_integer(count) and count > 0 do
    paste_from_register(state, buf, :before, count)
  end

  def execute(state, :paste_after), do: execute(state, {:paste_after, 1})

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:paste_after, count}
      )
      when is_integer(count) and count > 0 do
    paste_from_register(state, buf, :after, count)
  end

  # ── Indent / dedent (single line) ────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :indent_line) do
    {indent, indent_bytes} = indent_string(buf)
    {line, col} = Buffer.cursor(buf)
    Buffer.move_to(buf, {line, 0})
    Buffer.insert_text(buf, indent)
    Buffer.move_to(buf, {line, col + indent_bytes})
    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :dedent_line) do
    {line, col} = Buffer.cursor(buf)

    case Buffer.lines(buf, line, 1) do
      [text] -> dedent_single_line(buf, line, col, text)
      _ -> :ok
    end

    state
  end

  # ── Indent / dedent (multiple lines via count or motion) ─────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:indent_lines, n}) do
    state |> counted_line_target(buf, n) |> indent_range()
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:dedent_lines, n}) do
    state |> counted_line_target(buf, n) |> dedent_range()
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {name, {:char_search, _, _, _, _} = search}
      )
      when name in [:indent_motion, :dedent_motion, :reindent_motion, :comment_motion] do
    case apply_char_line_operator(buf, state, search, name) do
      {:ok, state} -> state
      {:error, state} -> state
    end
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:indent_motion, motion}) do
    state |> motion_line_target(buf, motion) |> indent_range()
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:dedent_motion, motion}) do
    state |> motion_line_target(buf, motion) |> dedent_range()
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}, buffers: %{active: buf}}} =
          state,
        :indent_visual_selection
      ) do
    state |> visual_line_target(buf, ms) |> indent_range(:visual)
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}, buffers: %{active: buf}}} =
          state,
        :dedent_visual_selection
      ) do
    state |> visual_line_target(buf, ms) |> dedent_range(:visual)
  end

  # ── Reindent (= operator) ──────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:reindent_lines, n}) do
    state |> counted_line_target(buf, n) |> reindent_range()
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:reindent_motion, motion}) do
    state |> motion_line_target(buf, motion) |> reindent_range()
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}, buffers: %{active: buf}}} =
          state,
        :reindent_visual_selection
      ) do
    state |> visual_line_target(buf, ms) |> reindent_range()
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:reindent_text_object, modifier, spec}
      )
      when is_pid(buf) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)

    range =
      Helpers.compute_text_object_range(
        gb,
        cursor,
        modifier,
        spec,
        buf,
        state.parser.parser_manager
      )

    case range do
      nil ->
        state

      {start_pos, end_pos} when start_pos > end_pos ->
        state

      {{start_line, _}, {end_line, _}} ->
        reindent_range({state, buf, {start_line, end_line}})
    end
  end

  # ── Comment toggling ────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :comment_line) when is_pid(buf) do
    {line, _col} = Buffer.cursor(buf)
    toggle_comment_range({state, buf, {line, line}})
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:comment_motion, motion})
      when is_pid(buf) do
    state |> motion_line_target(buf, motion) |> toggle_comment_range()
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}, buffers: %{active: buf}}} =
          state,
        :comment_visual_selection
      ) do
    state |> visual_line_target(buf, ms) |> toggle_comment_range()
  end

  # ── Menu bar copy/cut (Cmd+C / Cmd+X) ─────────────────────────────────────

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode: :visual, mode_state: %VisualState{} = ms}
          }
        } = state,
        :cmd_copy
      ) do
    cursor = Buffer.cursor(buf)
    {yanked, reg_type} = cmd_visual_yank_text(buf, ms, cursor)
    state = Helpers.put_register_and_sync(state, yanked, :yank, reg_type)
    %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)}
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :cmd_copy) when is_pid(buf) do
    {line, _col} = Buffer.cursor(buf)
    yanked = Buffer.linewise_register_text(buf, line, line)
    Helpers.put_register_and_sync(state, yanked, :yank, :linewise)
  end

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode: :visual, mode_state: %VisualState{} = ms}
          }
        } = state,
        :cmd_cut
      ) do
    if Buffer.read_only?(buf) do
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")
    else
      cursor = Buffer.cursor(buf)
      {yanked, reg_type} = cmd_visual_delete_text(buf, ms, cursor)
      state = Helpers.put_register_and_sync(state, yanked, :delete, reg_type)
      %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)}
    end
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :cmd_cut) when is_pid(buf) do
    if Buffer.read_only?(buf) do
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")
    else
      {line, _col} = Buffer.cursor(buf)
      yanked = Buffer.linewise_register_text(buf, line, line)
      Buffer.delete_lines(buf, line, line)
      Helpers.put_register_and_sync(state, yanked, :delete, :linewise)
    end
  end

  def execute(state, :cmd_copy), do: state
  def execute(state, :cmd_cut), do: state

  # ── Private comment helpers ──────────────────────────────────────────────

  @spec toggle_comment_range(line_target()) :: state()
  defp toggle_comment_range({state, _buf, nil}), do: state

  defp toggle_comment_range({state, buf, {start_line, end_line}}) do
    prefix = comment_prefix_for_line(buf, start_line)

    raw = Buffer.content_on_lines(buf, start_line, end_line)
    lines = String.split(raw, "\n")

    edits = Minga.Editing.Comment.compute_toggle_edits(lines, prefix, start_line)

    case apply_comment_edits(buf, edits) do
      :ok -> state
      {:error, reason} -> edit_failed_notice(state, "Comment toggle", reason)
    end
  end

  @spec comment_prefix_for_line(pid(), non_neg_integer()) :: String.t()
  defp comment_prefix_for_line(buf, line) do
    # The buffer answers from its injected regions, carried through edits since its last parse.
    Minga.Editing.Comment.comment_prefix_in(
      language_comment_token(Buffer.filetype(buf)),
      Buffer.language_at_line(buf, line),
      &language_comment_token/1
    )
  end

  # Stops at the first rejected edit; the buffer leaves that edit unapplied.
  @spec apply_comment_edits(pid(), [Minga.Editing.Comment.edit()]) ::
          :ok | {:error, :read_only | Minga.Buffer.Operation.edit_error()}
  defp apply_comment_edits(_buf, []), do: :ok

  defp apply_comment_edits(buf, [edit | rest]) do
    case apply_comment_edit(buf, edit) do
      :ok -> apply_comment_edits(buf, rest)
      {:error, _reason} = error -> error
    end
  end

  @spec edit_failed_notice(state(), String.t(), term()) :: state()
  defp edit_failed_notice(state, action, reason) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "#{action} failed: #{inspect(reason)}"
    )
  end

  @spec language_comment_token(atom()) :: String.t() | nil
  defp language_comment_token(filetype) do
    case Minga.Language.get(filetype) do
      %{comment_token: token} when is_binary(token) -> token
      _ -> nil
    end
  end

  @spec apply_comment_edit(pid(), Minga.Editing.Comment.edit()) ::
          :ok | {:error, :read_only | Minga.Buffer.Operation.edit_error()}
  defp apply_comment_edit(buf, {:insert, line, col, text}) do
    Buffer.move_to(buf, {line, col})
    Buffer.insert_text(buf, text)
  end

  defp apply_comment_edit(buf, {:delete, line, col, len}) do
    Buffer.apply_edit(buf, line, col, line, col + len - 1, "")
  end

  # ── Private block-pair helpers ────────────────────────────────────────────

  @typep block_closing :: {indent :: String.t(), closing :: String.t()}

  @spec block_closing_for_enter(state(), pid(), non_neg_integer(), non_neg_integer()) ::
          block_closing() | nil
  defp block_closing_for_enter(state, buf, line, col) do
    if Buffer.get_option(buf, :autopair_block) == true do
      with [line_text] <- Buffer.lines(buf, line, 1),
           closing when is_binary(closing) <- block_closing_keyword(buf, line_text, col),
           :code <- scope_at_position(state, buf, {line, block_scope_col(col)}) do
        {Indent.extract_leading_ws(line_text), closing}
      else
        _ -> nil
      end
    end
  end

  @spec block_scope_col(non_neg_integer()) :: non_neg_integer()
  defp block_scope_col(0), do: 0
  defp block_scope_col(col), do: col - 1

  @spec line_prefix(String.t(), non_neg_integer()) :: String.t()
  defp line_prefix(line_text, col) do
    binary_part(line_text, 0, min(col, byte_size(line_text)))
  end

  @spec block_suffix_allowed?(String.t(), non_neg_integer()) :: boolean()
  defp block_suffix_allowed?(line_text, col) do
    suffix_start = min(col, byte_size(line_text))
    suffix = binary_part(line_text, suffix_start, byte_size(line_text) - suffix_start)
    String.trim(suffix) == ""
  end

  @spec block_closing_keyword(pid(), String.t(), non_neg_integer()) :: String.t() | nil
  defp block_closing_keyword(buf, line_text, col) do
    if block_suffix_allowed?(line_text, col) do
      buf
      |> Buffer.filetype()
      |> Language.block_pairs()
      |> Minga.Editing.block_closing_for(line_prefix(line_text, col))
    end
  end

  @spec block_inner_indent(pid(), String.t(), block_closing() | nil) :: String.t()
  defp block_inner_indent(_buf, indent, nil), do: indent

  defp block_inner_indent(buf, indent, {closing_indent, _closing}) do
    if byte_size(indent) > byte_size(closing_indent) do
      indent
    else
      closing_indent <> indent_unit(buf)
    end
  end

  @spec indent_unit(pid()) :: String.t()
  defp indent_unit(buf) do
    {unit, _width} = indent_string(buf)
    unit
  end

  @spec insert_block_closing(pid(), String.t(), block_closing() | nil, String.t()) :: :ok
  defp insert_block_closing(_buf, _inner_indent, nil, _separator), do: :ok

  defp insert_block_closing(buf, inner_indent, {closing_indent, closing}, separator) do
    Buffer.insert_text(buf, separator <> closing_indent <> closing)
    {cursor_line, _cursor_col} = Buffer.cursor(buf)
    Buffer.move_to(buf, {cursor_line - 1, byte_size(inner_indent)})
    :ok
  end

  @spec scope_at_position(state(), pid(), Document.position()) :: Highlight.scope()
  defp scope_at_position(state, buf, position) do
    case highlight_for_buffer(state, buf) do
      %Highlight{} = highlight -> scope_at_highlight(highlight, buf, position)
      nil -> :code
    end
  end

  # A comment capture reads the lines its span covers, from one snapshot of the buffer.
  @spec scope_at_highlight(Highlight.t(), pid(), Document.position()) :: Highlight.scope()
  defp scope_at_highlight(highlight, buf, {line, col} = position) do
    snapshot = Buffer.snapshot(buf)
    line_text = &Minga.Buffer.Lines.fetch(snapshot, &1)
    scope = Highlight.scope_at(highlight, position, line_text)
    scope_at_highlight(scope, highlight, buf, line_text, line, col)
  end

  @spec scope_at_highlight(
          Highlight.scope(),
          Highlight.t(),
          pid(),
          Highlight.line_text(),
          non_neg_integer(),
          non_neg_integer()
        ) :: Highlight.scope()
  defp scope_at_highlight(:code, highlight, buf, line_text, line, col) do
    if line_comment_scope_at_eol?(highlight, buf, line_text, line, col),
      do: :comment,
      else: :code
  end

  defp scope_at_highlight(scope, _highlight, _buf, _line_text, _line, _col), do: scope

  @line_comment_block_prefixes ["/*", "<!--", "<%!--", "{-", "(*"]

  @spec line_comment_scope_at_eol?(
          Highlight.t(),
          pid(),
          Highlight.line_text(),
          non_neg_integer(),
          non_neg_integer()
        ) :: boolean()
  defp line_comment_scope_at_eol?(highlight, buf, line_text, line, col) do
    with text when is_binary(text) and col == byte_size(text) <- line_text.(line),
         token when is_binary(token) <- language_comment_token(Buffer.filetype(buf)) do
      line_comment_token?(token) and
        line_comment_scope_before_cursor?(highlight, line_text, line, text)
    else
      _ -> false
    end
  end

  @spec line_comment_token?(String.t()) :: boolean()
  defp line_comment_token?(token) do
    not Enum.any?(@line_comment_block_prefixes, &String.starts_with?(token, &1))
  end

  @spec line_comment_scope_before_cursor?(
          Highlight.t(),
          Highlight.line_text(),
          non_neg_integer(),
          String.t()
        ) :: boolean()
  defp line_comment_scope_before_cursor?(_highlight, _line_text, _line, ""), do: false

  defp line_comment_scope_before_cursor?(highlight, line_text, line, text) do
    trimmed_col = text |> String.trim_trailing() |> byte_size()

    if trimmed_col == 0 do
      false
    else
      Highlight.scope_at(highlight, {line, trimmed_col - 1}, line_text) == :comment
    end
  end

  @spec highlight_for_buffer(state(), pid()) :: Highlight.t() | nil
  defp highlight_for_buffer(%{parser: %{highlighting: %{highlights: highlights}}}, buf)
       when is_map(highlights) do
    Map.get(highlights, buf)
  end

  defp highlight_for_buffer(_state, _buf), do: nil

  # ── Private autopair helpers ──────────────────────────────────────────────

  @spec execute_autopair_delete(state(), pid()) :: state()
  defp execute_autopair_delete(state, buf) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)

    case Minga.Editing.backspace_with_pairs(gb, cursor) do
      :delete_pair ->
        Buffer.delete_before(buf)
        Buffer.delete_at(buf)

      :passthrough ->
        Buffer.delete_before(buf)
    end

    state
  end

  @spec execute_autopair_insert(state(), pid(), String.t()) :: :ok
  defp execute_autopair_insert(state, buf, char) do
    doc = Buffer.snapshot(buf)
    cursor = Document.cursor(doc)

    case Minga.Editing.insert_with_pairs(doc, cursor, char) do
      {:pair, open, close} ->
        if scope_at_position(state, buf, cursor) == :code do
          Buffer.insert_char(buf, open)
          Buffer.insert_char(buf, close)
          Buffer.move(buf, :left)
        else
          Buffer.insert_char(buf, char)
        end

      {:skip, _char} ->
        Buffer.move(buf, :right)

      {:passthrough, char} ->
        Buffer.insert_char(buf, char)
    end

    :ok
  end

  # ── Private line target helpers ──────────────────────────────────────────

  @spec counted_line_target(state(), pid(), pos_integer()) :: line_target()
  defp counted_line_target(state, buf, count) do
    {cursor_line, _} = Buffer.cursor(buf)
    total = Buffer.line_count(buf)
    end_line = min(cursor_line + count - 1, total - 1)
    {state, buf, {cursor_line, end_line}}
  end

  @spec motion_line_target(state(), pid(), atom()) :: line_target()

  defp motion_line_target(state, buf, motion) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)

    case Helpers.resolve_motion_target(gb, cursor, motion, buf, state.parser.parser_manager) do
      nil -> {state, buf, nil}
      target -> {state, buf, ordered_line_range(cursor, target)}
    end
  end

  @spec visual_line_target(state(), pid(), VisualState.t()) :: line_target()
  defp visual_line_target(state, buf, %VisualState{visual_anchor: anchor}) do
    {state, buf, ordered_line_range(anchor, Buffer.cursor(buf))}
  end

  @spec ordered_line_range(Document.position(), Document.position()) :: line_range()
  defp ordered_line_range({line_a, _}, {line_b, _}) do
    {min(line_a, line_b), max(line_a, line_b)}
  end

  @doc "Captures a character-search line after advice and commits one checked edit."
  @spec apply_char_line_operator(pid(), state(), char_search(), char_line_action()) ::
          {:ok, state()} | {:error, state()}
  def apply_char_line_operator(buf, state, {:char_search, dir, char, count, kind}, action) do
    with {:ok, target, cursor, text} <-
           Buffer.capture_char_line_target(buf, dir, char, count, kind),
         :ok <-
           Buffer.commit_char_line_edit(
             buf,
             target,
             char_line_edit(buf, state, cursor, text, action)
           ) do
      {:ok, state}
    else
      :no_motion -> {:error, state}
      {:error, reason} -> {:error, edit_failed_notice(state, "Character line operator", reason)}
    end
  end

  @spec char_line_edit(pid(), state(), Buffer.position(), String.t(), char_line_action()) ::
          Minga.Buffer.Process.char_line_edit()
  defp char_line_edit(buf, _state, {_line, col}, _text, :indent_motion) do
    {indent, bytes} = indent_string(buf)
    encode_line_edit(0, 0, indent, 0, col + bytes)
  end

  defp char_line_edit(buf, _state, {_line, col}, text, :dedent_motion) do
    removed = dedent_amount(buf, text)
    encode_line_edit(0, removed, "", 0, max(0, col - removed))
  end

  defp char_line_edit(buf, state, {line, col}, text, :reindent_motion) do
    current = Indent.extract_leading_ws(text)
    desired = Indent.compute_for_line(buf, line, indent_opts(state, buf))
    new_col = byte_size(desired)

    if current == desired do
      encode_line_edit(0, 0, "", col, new_col)
    else
      undo_col = if current == "", do: 0, else: col
      encode_line_edit(0, byte_size(current), desired, undo_col, new_col)
    end
  end

  defp char_line_edit(buf, _state, {line, col}, text, :comment_motion) do
    prefix = comment_prefix_for_line(buf, line)

    case Minga.Editing.Comment.compute_toggle_edits([text], prefix, line) do
      [] ->
        encode_line_edit(0, 0, "", col, col)

      [{:insert, ^line, start, text}] ->
        encode_line_edit(start, 0, text, start, start + byte_size(text))

      [{:delete, ^line, start, length}] ->
        encode_line_edit(start, length, "", col, start)
    end
  end

  @spec encode_line_edit(
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          Minga.Buffer.Process.char_line_edit()
  defp encode_line_edit(start_col, remove_bytes, replacement, undo_col, cursor_col) do
    %{
      start_col: start_col,
      remove_bytes: remove_bytes,
      replacement: replacement,
      undo_col: undo_col,
      cursor_col: cursor_col
    }
  end

  # ── Private reindent helpers ──────────────────────────────────────────────

  @keystroke_indent_timeout_ms 200

  @spec indent_opts(state(), pid()) :: [Indent.compute_opt()]
  defp indent_opts(state, _buf) do
    parser_manager = state.parser.parser_manager
    [request_indent: &request_indent_on_keystroke(&1, &2, parser_manager)]
  end

  @spec copy_indent_for_line_above(pid(), non_neg_integer()) :: String.t()
  defp copy_indent_for_line_above(buf, 0), do: copy_line_indent(buf, 0)
  defp copy_indent_for_line_above(buf, line), do: copy_line_indent(buf, line - 1)

  @spec copy_line_indent(pid(), non_neg_integer()) :: String.t()
  defp copy_line_indent(buf, line) do
    case Buffer.lines(buf, line, 1) do
      [text] -> Indent.extract_leading_ws(text)
      [] -> ""
    end
  end

  @spec request_indent_on_keystroke(pid(), non_neg_integer(), GenServer.server()) ::
          integer() | nil
  defp request_indent_on_keystroke(buffer_pid, line, parser_manager) do
    ParserManager.request_indent(buffer_pid, line, parser_manager, @keystroke_indent_timeout_ms)
  end

  @spec insert_indent(pid(), String.t()) :: :ok | {:error, :read_only}
  defp insert_indent(_buf, ""), do: :ok
  defp insert_indent(buf, indent), do: Buffer.insert_text(buf, indent)

  @spec reindent_range(line_target()) :: state()
  defp reindent_range({state, _buf, nil}), do: state

  defp reindent_range({state, buf, {start_line, end_line}}) do
    {cursor_line, _} = Buffer.cursor(buf)
    opts = indent_opts(state, buf)

    result =
      Enum.reduce_while(start_line..end_line, :ok, fn line, :ok ->
        case reindent_single_line(buf, line, opts) do
          :ok -> {:cont, :ok}
          {:error, _reason} = error -> {:halt, error}
        end
      end)

    # Move cursor to first non-blank on cursor line
    case Buffer.lines(buf, cursor_line, 1) do
      [text] ->
        first_non_blank = Indent.first_non_blank_col(text)
        Buffer.move_to(buf, {cursor_line, first_non_blank})

      [] ->
        Buffer.move_to(buf, {cursor_line, 0})
    end

    case result do
      :ok -> state
      {:error, reason} -> edit_failed_notice(state, "Re-indent", reason)
    end
  end

  @spec reindent_single_line(pid(), non_neg_integer(), [Indent.compute_opt()]) ::
          :ok | {:error, :read_only | Minga.Buffer.Operation.edit_error()}
  defp reindent_single_line(buf, line, opts) do
    desired_indent = Indent.compute_for_line(buf, line, opts)

    # Get current line text and its existing indent
    case Buffer.lines(buf, line, 1) do
      [text] ->
        current_indent = Indent.extract_leading_ws(text)

        if current_indent != desired_indent,
          do: apply_indent_change(buf, line, current_indent, desired_indent),
          else: :ok

      [] ->
        :ok
    end
  end

  @spec apply_indent_change(pid(), non_neg_integer(), String.t(), String.t()) ::
          :ok | {:error, :read_only | Minga.Buffer.Operation.edit_error()}
  defp apply_indent_change(buf, line, "", desired_indent) do
    Buffer.move_to(buf, {line, 0})
    insert_indent(buf, desired_indent)
  end

  defp apply_indent_change(buf, line, current_indent, desired_indent) do
    indent_end_col = byte_size(current_indent) - 1
    Buffer.apply_edit(buf, line, 0, line, indent_end_col, desired_indent)
  end

  # ── Private indent helpers ────────────────────────────────────────────────

  @spec indent_range(line_target(), :normal | :visual) :: state()
  defp indent_range(target, repeat \\ :normal)
  defp indent_range({state, _buf, nil}, _repeat), do: state

  # The cursor moves to the first shifted line before the edit so that undo
  # restores it there, as it does for every line-shift.
  defp indent_range({state, buf, {start_line, end_line}}, repeat) do
    {indent, indent_bytes} = indent_string(buf)
    {cursor_line, cursor_col} = Buffer.cursor(buf)

    Buffer.move_to(buf, {start_line, 0})
    result = Buffer.shift_lines(buf, start_line, end_line, {:indent, indent})

    new_col =
      if cursor_line >= start_line and cursor_line <= end_line,
        do: cursor_col + indent_bytes,
        else: cursor_col

    Buffer.move_to(buf, {cursor_line, new_col})
    record_shift_repeat(state, result, repeat, :indent, end_line - start_line + 1)
  end

  @spec dedent_range(line_target(), :normal | :visual) :: state()
  defp dedent_range(target, repeat \\ :normal)
  defp dedent_range({state, _buf, nil}, _repeat), do: state

  defp dedent_range({state, buf, {start_line, end_line}}, repeat) do
    {cursor_line, cursor_col} = Buffer.cursor(buf)
    cursor_removed = cursor_line_chars_to_remove(buf, cursor_line, start_line, end_line)

    Buffer.move_to(buf, {start_line, 0})
    result = Buffer.shift_lines(buf, start_line, end_line, {:dedent, tab_width(buf)})

    new_col = max(0, cursor_col - cursor_removed)
    Buffer.move_to(buf, {cursor_line, new_col})
    record_shift_repeat(state, result, repeat, :dedent, end_line - start_line + 1)
  end

  @spec record_shift_repeat(
          state(),
          :ok | {:error, :read_only},
          :normal | :visual,
          :indent | :dedent,
          pos_integer()
        ) :: state()
  defp record_shift_repeat(state, :ok, :visual, direction, line_count),
    do: ChangeTracking.record_visual_shift(state, direction, line_count)

  defp record_shift_repeat(state, _result, _repeat, _direction, _line_count), do: state

  @spec cursor_line_chars_to_remove(
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: non_neg_integer()
  defp cursor_line_chars_to_remove(buf, cursor_line, start_line, end_line) do
    if cursor_line >= start_line and cursor_line <= end_line do
      case Buffer.lines(buf, cursor_line, 1) do
        [text] -> dedent_amount(buf, text)
        _ -> 0
      end
    else
      0
    end
  end

  @spec dedent_single_line(pid(), non_neg_integer(), non_neg_integer(), String.t()) :: :ok
  defp dedent_single_line(buf, line, col, text) do
    to_remove = dedent_amount(buf, text)
    remove_leading_indent(buf, line, to_remove)
    if to_remove > 0, do: Buffer.move_to(buf, {line, max(0, col - to_remove)})
    :ok
  end

  # Leading indentation is ASCII, so the bytes one dedent level removes are
  # also the columns it removes.
  @spec dedent_amount(pid(), String.t()) :: non_neg_integer()
  defp dedent_amount(buf, text), do: Operation.dedent_bytes(text, tab_width(buf))

  @spec remove_leading_indent(pid(), non_neg_integer(), non_neg_integer()) :: :ok
  defp remove_leading_indent(_buf, _line, 0), do: :ok

  defp remove_leading_indent(buf, line, n) when n > 0 do
    Buffer.move_to(buf, {line, 0})
    for _ <- 1..n, do: Buffer.delete_at(buf)
    :ok
  end

  @spec tab_text_at_cursor(pid()) :: String.t()
  defp tab_text_at_cursor(buf) do
    if uses_tabs?(buf) do
      "\t"
    else
      {_line, col} = Buffer.cursor(buf)
      width = tab_width(buf)
      spaces = width - rem(col, width)
      String.duplicate(" ", spaces)
    end
  end

  # Returns {indent_string, byte_size} for one indent level.
  @spec indent_string(pid()) :: {String.t(), pos_integer()}
  defp indent_string(buf) do
    if uses_tabs?(buf) do
      {"\t", 1}
    else
      tw = tab_width(buf)
      {String.duplicate(" ", tw), tw}
    end
  end

  @spec uses_tabs?(pid()) :: boolean()
  defp uses_tabs?(buf) do
    Buffer.get_option(buf, :indent_with) == :tabs
  catch
    :exit, _ -> false
  end

  @spec tab_width(pid()) :: pos_integer()
  defp tab_width(buf) when is_pid(buf) do
    Buffer.get_option(buf, :tab_width)
  catch
    :exit, _ -> 2
  end

  @spec paste_from_register(state(), pid(), :before | :after, pos_integer()) :: state()
  defp paste_from_register(state, buf, direction, count) do
    {text, reg_type, state} = Helpers.get_register(state)

    case text do
      nil ->
        state

      text when reg_type == :linewise ->
        paste_linewise(buf, text, direction, count)
        state

      text ->
        repeated_text = if count == 1, do: text, else: String.duplicate(text, count)
        paste_charwise(buf, repeated_text, direction, Minga.Editing.binding_state(state))
        state
    end
  end

  @spec join_next_rows(pid(), non_neg_integer(), non_neg_integer(), non_neg_integer()) :: :ok
  defp join_next_rows(_buf, _version, _line, 0), do: :ok

  defp join_next_rows(buf, version, line, remaining) do
    next_terminated? = line + 2 < Buffer.line_count(buf)

    case Buffer.lines(buf, line, 2) do
      # A trailing terminator creates an empty cursor row, not another file line.
      [first, second] when second != "" or next_terminated? ->
        left = String.replace_suffix(first, "\r", "")
        right = if next_terminated?, do: String.replace_suffix(second, "\r", ""), else: second

        case join_rows(buf, version, line, left, byte_size(first) - byte_size(left) + 1, right) do
          {:ok, joined_version} -> join_next_rows(buf, joined_version, line, remaining - 1)
          {:error, _reason} -> :ok
        end

      _no_next_line ->
        :ok
    end
  end

  @spec join_rows(pid(), non_neg_integer(), non_neg_integer(), binary(), 1 | 2, binary()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  defp join_rows(buf, version, line, left, terminator_size, right) do
    remainder = trim_join_indent(right)
    col = byte_size(left)
    removed = terminator_size + byte_size(right) - byte_size(remainder)
    separator = join_separator(left, remainder)

    with {:ok, joined_version} <-
           Buffer.replace_byte_range_if_version(buf, version, {line, col}, removed, separator),
         cursor_col = if(remainder == "", do: Document.last_grapheme_byte_offset(left), else: col),
         {:ok, _position} <-
           move_to_join_if_version(
             buf,
             joined_version,
             {line, cursor_col},
             left,
             separator,
             remainder
           ) do
      {:ok, joined_version}
    end
  end

  @spec move_to_join_if_version(
          pid(),
          non_neg_integer(),
          Document.position(),
          binary(),
          binary(),
          binary()
        ) :: {:ok, Document.position()} | {:error, :stale | :position_out_of_range}
  defp move_to_join_if_version(buf, version, {line, col} = position, left, separator, remainder) do
    case Buffer.move_to_if_version(buf, version, position) do
      {:error, :position_out_of_range} ->
        # Joining can merge graphemes across the former newline. Normalize the seam against
        # the committed text only then, and retain the same version guard for the placement.
        column = Cursor.caret_column(left <> separator <> remainder, col)
        Buffer.move_to_if_version(buf, version, {line, column})

      result ->
        result
    end
  end

  @spec trim_join_indent(binary()) :: binary()
  defp trim_join_indent(<<char, rest::binary>>) when char in [?\s, ?\t],
    do: trim_join_indent(rest)

  defp trim_join_indent(text), do: text

  @spec join_separator(binary(), binary()) :: binary()
  defp join_separator("", _), do: ""
  defp join_separator(_, ""), do: ""
  defp join_separator(_, <<?), _::binary>>), do: ""
  defp join_separator(left, _right), do: if(:binary.last(left) in [?\s, ?\t], do: "", else: " ")

  # ── Paste helpers ──────────────────────────────────────────────────────────

  @spec paste_charwise(pid(), String.t(), :before | :after, atom()) :: :ok
  defp paste_charwise(_buf, "", _direction, :normal), do: :ok

  defp paste_charwise(buf, text, direction, :normal) do
    if direction == :after do
      {line, col} = Buffer.cursor(buf)
      [line_text] = Buffer.lines(buf, line, 1)

      # Place on the same line even when its raw text includes a CRLF terminator.
      Buffer.move_to(buf, {line, Position.after_character_at(line_text, col)})
    end

    put_charwise(buf, text)
  end

  defp paste_charwise(buf, text, direction, _mode) do
    if direction == :after, do: Buffer.move(buf, :right)
    Buffer.insert_text(buf, text)

    :ok
  end

  # Normal-mode puts select the final character of a single-line insertion,
  # but the first inserted character of a multiline insertion.
  @spec put_charwise(pid(), String.t()) :: :ok
  defp put_charwise(buf, text) do
    case :binary.match(text, ["\r\n", "\n"]) do
      :nomatch ->
        if Buffer.insert_text(buf, text) == :ok, do: Buffer.move(buf, :left)

      {newline, _length} ->
        {line, col} = Buffer.cursor(buf)

        # A leading newline leaves no inserted character on this line.
        # Moving to the preceding byte resolves to its last grapheme.
        column = if newline == 0, do: max(col - 1, 0), else: col

        if Buffer.insert_text(buf, text) == :ok, do: Buffer.move_to(buf, {line, column})
    end

    :ok
  end

  @spec paste_linewise(pid(), String.t(), :before | :after, pos_integer()) :: :ok
  defp paste_linewise(buf, text, direction, count) do
    # Remove only the separator added after the final yanked line. Additional
    # trailing newlines represent meaningful empty rows in the register.
    content =
      if String.ends_with?(text, "\n") do
        binary_part(text, 0, byte_size(text) - 1)
      else
        text
      end

    {line, _col} = Buffer.cursor(buf)
    separator = Buffer.line_separator_for_insert(buf, line)

    content =
      if separator == "\n",
        do: content,
        else: :binary.replace(content, "\n", separator, [:global])

    case direction do
      :after ->
        Buffer.insert_lines_below(buf, String.duplicate(separator <> content, count))
        move_to_first_nonblank(buf)

      :before ->
        Buffer.insert_lines_above(buf, String.duplicate(content <> separator, count))
        move_to_first_nonblank(buf)
    end

    :ok
  end

  # Moves cursor to the first non-whitespace character on the current line.
  @spec move_to_first_nonblank(pid()) :: :ok
  defp move_to_first_nonblank(buf) do
    {line, _col} = Buffer.cursor(buf)
    line_text = Buffer.lines(buf, line, 1) |> List.first() |> then(&(&1 || ""))
    indent = byte_size(line_text) - byte_size(String.trim_leading(line_text))
    Buffer.move_to(buf, {line, indent})
    :ok
  end

  # Deletes `count` characters at the cursor, returning the concatenated deleted text.
  @spec collect_chars_at(pid(), pos_integer()) :: String.t()
  defp collect_chars_at(buf, count) do
    Enum.reduce(1..count, "", fn _, acc ->
      case grapheme_at_cursor(buf) do
        "" ->
          acc

        grapheme ->
          Buffer.delete_at(buf)
          acc <> grapheme
      end
    end)
  end

  # Deletes `count` characters before the cursor, returning the concatenated
  # deleted text in forward (reading) order.
  @spec collect_chars_before(pid(), pos_integer()) :: String.t()
  defp collect_chars_before(buf, count) do
    Enum.reduce(1..count, "", fn _, acc ->
      case grapheme_before_cursor(buf) do
        "" ->
          acc

        grapheme ->
          Buffer.delete_before(buf)
          # Prepend because we're deleting right-to-left
          grapheme <> acc
      end
    end)
  end

  # Returns the single grapheme at the cursor position, or "" if at end of line.
  @spec grapheme_at_cursor(pid()) :: String.t()
  defp grapheme_at_cursor(buf) do
    {line, col} = Buffer.cursor(buf)
    line_text = Buffer.lines(buf, line, 1) |> List.first() |> then(&(&1 || ""))

    if col >= byte_size(line_text) do
      ""
    else
      line_text
      |> binary_part(col, byte_size(line_text) - col)
      |> String.graphemes()
      |> List.first()
      |> then(&(&1 || ""))
    end
  end

  # ── Private cmd_copy/cmd_cut helpers ──────────────────────────────────────

  @spec cmd_visual_yank_text(pid(), VisualState.t(), {non_neg_integer(), non_neg_integer()}) ::
          {String.t(), Registers.reg_type()}
  defp cmd_visual_yank_text(buf, ms, cursor) do
    case ms.visual_type do
      :char ->
        {Buffer.text_between_inclusive(buf, ms.visual_anchor, cursor), :charwise}

      :line ->
        {anchor_line, _} = ms.visual_anchor
        {cursor_line, _} = cursor
        start_line = min(anchor_line, cursor_line)
        end_line = max(anchor_line, cursor_line)
        {Buffer.linewise_register_text(buf, start_line, end_line), :linewise}
    end
  end

  @spec cmd_visual_delete_text(pid(), VisualState.t(), {non_neg_integer(), non_neg_integer()}) ::
          {String.t(), Registers.reg_type()}
  defp cmd_visual_delete_text(buf, ms, cursor) do
    case ms.visual_type do
      :char ->
        text = Buffer.text_between_inclusive(buf, ms.visual_anchor, cursor)
        Buffer.delete_range(buf, ms.visual_anchor, cursor)
        {text, :charwise}

      :line ->
        {anchor_line, _} = ms.visual_anchor
        {cursor_line, _} = cursor
        start_line = min(anchor_line, cursor_line)
        end_line = max(anchor_line, cursor_line)
        text = Buffer.linewise_register_text(buf, start_line, end_line)
        Buffer.delete_lines(buf, start_line, end_line)
        {text, :linewise}
    end
  end

  # Returns the single grapheme before the cursor position, or "" if at col 0.
  @spec grapheme_before_cursor(pid()) :: String.t()
  defp grapheme_before_cursor(buf) do
    {line, col} = Buffer.cursor(buf)

    if col == 0 do
      ""
    else
      line_text = Buffer.lines(buf, line, 1) |> List.first() |> then(&(&1 || ""))
      before = binary_part(line_text, 0, col)
      before |> String.graphemes() |> Enum.at(-1) |> then(&(&1 || ""))
    end
  end

  commands(@command_specs)

  command(:toggle_comment_line, "Toggle comment on line",
    requires_buffer: true,
    execute: fn state -> execute(state, :comment_line) end
  )

  command(:toggle_comment_selection, "Toggle comment on selection",
    requires_buffer: true,
    execute: fn state -> execute(state, :comment_visual_selection) end
  )

  command(:delete_chars_at, "Delete character(s) at cursor and yank (x)",
    requires_buffer: true,
    execute: fn state -> execute(state, {:delete_chars_at, 1}) end
  )

  command(:delete_chars_before, "Delete character(s) before cursor and yank (X)",
    requires_buffer: true,
    execute: fn state -> execute(state, {:delete_chars_before, 1}) end
  )
end
