defmodule MingaEditor.Commands.Visual do
  @moduledoc """
  Visual selection commands: delete, yank, and wrap (auto-pair) the current
  visual selection.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.VimState
  alias Minga.Mode
  alias Minga.Mode.VisualState

  @type state :: EditorState.t()

  @command_specs [
    {:delete_visual_selection, "Delete visual selection", true},
    {:change_visual_selection, "Change visual selection", true},
    {:yank_visual_selection, "Yank visual selection", true},
    {:select_all, "Select all", true}
  ]

  command(:copy_or_interrupt, "Copy selection or interrupt", requires_buffer: false)

  @spec execute(state(), Mode.command()) :: state()

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{}}}} = state,
        :copy_or_interrupt
      ) do
    execute(state, :yank_visual_selection)
  end

  def execute(state, :copy_or_interrupt) do
    MingaEditor.Input.Interrupt.interrupt(state)
  end

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode_state: %VisualState{visual_type: :line} = ms}
          }
        } = state,
        :change_visual_selection
      ) do
    if Buffer.read_only?(buf) do
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")
    else
      {anchor_line, _} = ms.visual_anchor
      {cursor_line, _} = Buffer.cursor(buf)
      first_line = min(anchor_line, cursor_line)
      last_line = max(anchor_line, cursor_line)
      {:ok, text} = Buffer.change_lines(buf, first_line, last_line)
      put_register(state, text, :delete, :linewise)
    end
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{visual_type: :char}}}} = state,
        :change_visual_selection
      ) do
    execute(state, :delete_visual_selection)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: %{mode_state: %VisualState{} = ms}}} =
          state,
        :delete_visual_selection
      ) do
    anchor = ms.visual_anchor
    visual_type = ms.visual_type
    cursor = Buffer.cursor(buf)

    {yanked, reg_type} =
      case visual_type do
        :char ->
          text = Buffer.text_between_inclusive(buf, anchor, cursor)
          Buffer.delete_range(buf, anchor, cursor)
          {text, :charwise}

        :line ->
          {anchor_line, _} = anchor
          {cursor_line, _} = cursor
          start_line = min(anchor_line, cursor_line)
          end_line = max(anchor_line, cursor_line)
          text = Buffer.linewise_register_text(buf, start_line, end_line)
          Buffer.delete_lines(buf, start_line, end_line)
          {text, :linewise}
      end

    put_register(state, yanked, :delete, reg_type)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: %{mode_state: %VisualState{} = ms}}} =
          state,
        :yank_visual_selection
      ) do
    anchor = ms.visual_anchor
    visual_type = ms.visual_type
    cursor = Buffer.cursor(buf)

    {yanked, reg_type} =
      case visual_type do
        :char ->
          {Buffer.text_between_inclusive(buf, anchor, cursor), :charwise}

        :line ->
          {anchor_line, _} = anchor
          {cursor_line, _} = cursor
          start_line = min(anchor_line, cursor_line)
          end_line = max(anchor_line, cursor_line)
          {Buffer.linewise_register_text(buf, start_line, end_line), :linewise}
      end

    state = put_register(state, yanked, :yank, reg_type)

    {flash_start, flash_end} =
      case visual_type do
        :char ->
          Helpers.sort_positions(anchor, cursor)

        :line ->
          {anchor_line, _} = anchor
          {cursor_line, _} = cursor
          {{min(anchor_line, cursor_line), 0}, {max(anchor_line, cursor_line), 0}}
      end

    Helpers.maybe_start_yank_flash(state, buf, flash_start, flash_end, reg_type)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: %{mode_state: %VisualState{} = ms}}} =
          state,
        {:wrap_visual_selection, open, close}
      ) do
    anchor = ms.visual_anchor
    cursor = Buffer.cursor(buf)
    {start_pos, end_pos} = Helpers.sort_positions(anchor, cursor)
    {end_line, end_col} = end_pos
    {start_line, start_col} = start_pos

    Buffer.move_to(buf, {end_line, end_col + 1})
    Buffer.insert_char(buf, close)
    Buffer.move_to(buf, {start_line, start_col})
    Buffer.insert_char(buf, open)
    Buffer.move_to(buf, {start_line, start_col})
    state
  end

  def execute(
        %{
          workspace: %{buffers: %{active: buf}, editing: %{mode_state: %VisualState{} = ms} = vim}
        } =
          state,
        {:visual_text_object, modifier, :minga_change}
      ) do
    case Buffer.review_text_object(buf, modifier, :select) do
      {:selected, kind, start} ->
        type = if kind == :linewise, do: :line, else: :char
        set_object_selection(state, vim, ms, start, type)

      :empty ->
        state
    end
  end

  def execute(
        %{
          workspace: %{buffers: %{active: buf}, editing: %{mode_state: %VisualState{} = ms} = vim}
        } =
          state,
        {:visual_text_object, modifier, spec}
      ) do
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

      {start_pos, end_pos} ->
        # Move the cursor to the end, then install the visual anchor.
        Buffer.move_to(buf, end_pos)

        set_object_selection(state, vim, ms, start_pos, visual_type_for_text_object(spec))
    end
  end

  # ── Select all ─────────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :select_all) when is_pid(buf) do
    line_count = Buffer.line_count(buf)
    last_line = max(line_count - 1, 0)

    last_col =
      case Buffer.lines(buf, last_line, 1) do
        [text] -> Minga.Buffer.Position.last_character_on_line(text)
        _ -> 0
      end

    # Enter visual line mode with anchor at start, cursor at end
    Buffer.move_to(buf, {last_line, last_col})

    visual_state = %VisualState{
      visual_anchor: {0, 0},
      visual_type: :line
    }

    %{
      state
      | workspace:
          MingaEditor.Session.State.transition_mode(state.workspace, :visual, visual_state)
    }
  end

  @spec set_object_selection(
          state(),
          VimState.t(),
          VisualState.t(),
          Document.position(),
          :char | :line
        ) ::
          state()
  defp set_object_selection(state, vim, mode, anchor, type) do
    mode = %{mode | visual_anchor: anchor, visual_type: type}

    %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            state.workspace,
            VimState.set_mode_state(vim, mode)
          )
    }
  end

  @spec visual_type_for_text_object(term()) :: :char | :line
  defp visual_type_for_text_object(:paragraph), do: :line
  defp visual_type_for_text_object(_spec), do: :char

  commands(@command_specs)

  # Copies from the agent chat are explicitly system clipboard operations.
  @spec put_register(state(), String.t(), :yank | :delete, MingaEditor.State.Registers.reg_type()) ::
          state()
  defp put_register(state, text, kind, reg_type) do
    if agent_chat_window?(state) do
      Helpers.put_register_and_sync(state, text, kind, reg_type)
    else
      Helpers.put_register(state, text, kind, reg_type)
    end
  end

  # Checks if the active window is an agent chat window by inspecting
  # the window's content field (structural check, no GenServer call).
  defp agent_chat_window?(state) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      %{content: {:agent_chat, _}} -> true
      _ -> false
    end
  end
end
