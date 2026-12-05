defmodule MingaEditor.ChangeTracking do
  @moduledoc """
  Change recording and dot-repeat helpers for the Editor.

  Manages the `ChangeRecorder` state during mode transitions and key
  presses. Dot repeat feeds recorded keys back through key dispatch, resolves
  a fresh in-file review target, or shifts a recorded number of lines.
  """

  alias Minga.Buffer
  alias MingaEditor.ChangeRecorder
  alias MingaEditor.Editing
  alias MingaEditor.KeyDispatch
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias Minga.Mode

  @type state :: EditorState.t()

  @doc """
  Records a key press for dot repeat, unless currently replaying.
  """
  @spec maybe_record_change(
          state(),
          Mode.mode(),
          Mode.mode(),
          [Mode.command()],
          {non_neg_integer(), non_neg_integer()}
        ) :: state()
  def maybe_record_change(state, old_mode, new_mode, commands, key) do
    rec = Editing.change_recorder(state)

    if ChangeRecorder.replaying?(rec) do
      state
    else
      rec = update_recorder(rec, old_mode, new_mode, commands, key)
      Editing.set_change_recorder(state, rec)
    end
  end

  @doc "Records the extent of a completed visual line shift for dot repeat."
  @spec record_visual_shift(state(), ChangeRecorder.shift_direction(), pos_integer()) :: state()
  def record_visual_shift(state, direction, line_count) do
    rec = Editing.change_recorder(state)

    if ChangeRecorder.replaying?(rec) do
      state
    else
      Editing.set_change_recorder(
        state,
        ChangeRecorder.record_visual_shift(rec, direction, line_count)
      )
    end
  end

  @doc """
  Replays the last recorded change, optionally with a new count.

  Suppresses recording while replaying raw keys. A review decision resolves new units, never the original range or revision.
  """
  @spec replay_last_change(state(), non_neg_integer() | nil) :: state()
  def replay_last_change(state, count) do
    rec = Editing.change_recorder(state)

    case ChangeRecorder.get_last_change(rec) do
      nil ->
        state

      {:review, decision, previous_count} ->
        case state.workspace.buffers.active do
          nil ->
            state

          buffer ->
            InFileReview.decide(state, buffer, {:cursor, count || previous_count}, decision)
        end

      {:visual_shift, direction, line_count} ->
        replay_visual_shift(state, direction, line_count)

      keys ->
        replay_keys(state, rec, ChangeRecorder.replace_count(keys, count))
    end
  end

  # A repeat of a resolved visual extent is one semantic command, not typed
  # input. A macro recording the dot must not also capture synthetic shift keys.
  @spec replay_visual_shift(state(), ChangeRecorder.shift_direction(), pos_integer()) :: state()
  defp replay_visual_shift(%{workspace: %{buffers: %{active: nil}}} = state, _direction, _count),
    do: state

  defp replay_visual_shift(%{workspace: %{buffers: %{active: buf}}} = state, direction, count) do
    if Buffer.read_only?(buf) do
      NoticeWorkflow.publish(state, "Buffer is read-only")
    else
      # The usual operator-mode transition separates normal shifts from the
      # preceding edit. A semantic repeat needs the same undo boundary.
      Buffer.break_undo_coalescing(buf)
      command = if direction == :indent, do: :indent_lines, else: :dedent_lines
      KeyDispatch.dispatch_command(state, {command, count})
    end
  end

  @spec replay_keys(state(), ChangeRecorder.t(), [ChangeRecorder.key()]) :: state()
  defp replay_keys(state, rec, keys) do
    state = Editing.set_change_recorder(state, ChangeRecorder.start_replay(rec))
    state = Enum.reduce_while(keys, state, &replay_key/2)
    rec = ChangeRecorder.stop_replay(Editing.change_recorder(state))
    Editing.set_change_recorder(state, rec)
  end

  @spec replay_key(ChangeRecorder.key(), state()) :: {:cont | :halt, state()}
  defp replay_key({codepoint, modifiers}, state) do
    state = MingaEditor.do_handle_key(state, codepoint, modifiers)

    if ChangeRecorder.replay_aborted?(Editing.change_recorder(state)),
      do: {:halt, state},
      else: {:cont, state}
  end

  @doc "Stops replay when an attempted edit cannot reach its target."
  @spec abort_replay(state()) :: state()
  def abort_replay(state) do
    Editing.set_change_recorder(
      state,
      ChangeRecorder.abort_replay(Editing.change_recorder(state))
    )
  end

  # ── Recorder state machine ──────────────────────────────────────────────

  # Already recording: record key and check for change end.
  @spec update_recorder(
          ChangeRecorder.t(),
          Mode.mode(),
          Mode.mode(),
          [Mode.command()],
          ChangeRecorder.key()
        ) :: ChangeRecorder.t()
  defp update_recorder(rec, old_mode, :normal, _commands, key)
       when old_mode in [:insert, :replace] do
    if ChangeRecorder.recording?(rec) do
      rec |> ChangeRecorder.record_key(key) |> ChangeRecorder.stop_recording()
    else
      rec
    end
  end

  # From Normal: mode transition starts recording.
  defp update_recorder(rec, :normal, new_mode, _commands, key)
       when new_mode in [:insert, :replace, :operator_pending] do
    rec |> ChangeRecorder.start_recording() |> ChangeRecorder.record_key(key)
  end

  # From Normal: single-key edit stays in Normal.
  defp update_recorder(rec, :normal, :normal, commands, key) do
    do_update_normal_to_normal(rec, commands, key)
  end

  # A cancelled operator (for example counted line-end on the final line)
  # must not replace the previous dot-repeat recording.
  defp update_recorder(rec, :operator_pending, :normal, [], _key),
    do: ChangeRecorder.cancel_recording(rec)

  # A successful yank is not an edit; keep the prior dot-repeat recording.
  defp update_recorder(rec, :operator_pending, :normal, [command | _], _key)
       when elem(command, 0) in [
              :yank_motion,
              :yank_motion_counted,
              :yank_lines_counted,
              :yank_text_object
            ],
       do: ChangeRecorder.cancel_recording(rec)

  defp update_recorder(rec, :operator_pending, :normal, _commands, key) do
    rec
    |> ChangeRecorder.start_recording_if_not()
    |> ChangeRecorder.record_key(key)
    |> ChangeRecorder.stop_recording()
  end

  defp update_recorder(rec, :operator_pending, :insert, _commands, key) do
    rec
    |> ChangeRecorder.start_recording_if_not()
    |> ChangeRecorder.record_key(key)
  end

  defp update_recorder(rec, :operator_pending, :operator_pending, _commands, key) do
    rec
    |> ChangeRecorder.start_recording_if_not()
    |> ChangeRecorder.record_key(key)
  end

  defp update_recorder(rec, :operator_pending, _new_mode, _commands, _key) do
    ChangeRecorder.cancel_recording(rec)
  end

  defp update_recorder(rec, _old_mode, _new_mode, _commands, key) do
    if ChangeRecorder.recording?(rec) do
      ChangeRecorder.record_key(rec, key)
    else
      rec
    end
  end

  # Handle Normal → Normal: detect edits, pending keys, or motions.
  @spec do_update_normal_to_normal(ChangeRecorder.t(), [Mode.command()], ChangeRecorder.key()) ::
          ChangeRecorder.t()
  defp do_update_normal_to_normal(rec, [], key) do
    ChangeRecorder.buffer_pending_key(rec, key)
  end

  # Register selection is an edit prefix, not a completed command.
  defp do_update_normal_to_normal(rec, [{:select_register, _name}], {codepoint, _} = key)
       when codepoint != 27 do
    ChangeRecorder.buffer_pending_key(rec, key)
  end

  defp do_update_normal_to_normal(rec, commands, key) do
    if Enum.any?(commands, &editing_command?/1) do
      rec
      |> ChangeRecorder.start_recording()
      |> ChangeRecorder.record_key(key)
      |> ChangeRecorder.stop_recording()
    else
      ChangeRecorder.clear_pending(rec)
    end
  end

  @spec editing_command?(Mode.command()) :: boolean()
  defp editing_command?(:delete_at), do: true
  defp editing_command?(:delete_before), do: true
  defp editing_command?({:delete_chars_at, _}), do: true
  defp editing_command?({:delete_chars_before, _}), do: true
  defp editing_command?(:delete_line), do: true
  defp editing_command?({:delete_lines_counted, _}), do: true
  defp editing_command?(:change_line), do: true
  defp editing_command?({:change_lines_counted, _}), do: true
  defp editing_command?(:join_lines), do: true
  defp editing_command?({:join_lines, _}), do: true
  defp editing_command?(:toggle_case), do: true
  defp editing_command?(:indent_line), do: true
  defp editing_command?(:dedent_line), do: true
  defp editing_command?(:paste_after), do: true
  defp editing_command?({:paste_after, _}), do: true
  defp editing_command?({:paste_before, _}), do: true
  defp editing_command?(:paste_before), do: true
  defp editing_command?({:replace_char, _}), do: true
  defp editing_command?({:delete_motion, _}), do: true
  defp editing_command?({:delete_motion_counted, _, _}), do: true
  defp editing_command?({:change_motion_counted, _, _}), do: true
  defp editing_command?({:indent_lines, _}), do: true
  defp editing_command?({:dedent_lines, _}), do: true
  defp editing_command?(_), do: false
end
