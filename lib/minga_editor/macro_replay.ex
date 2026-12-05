defmodule MingaEditor.MacroReplay do
  @moduledoc """
  Macro recording and replay helpers for the Editor.

  Manages the `MacroRecorder` state during key presses and handles
  macro replay by feeding recorded keys back through the Editor's
  key dispatch.
  """

  alias MingaEditor.Editing
  alias MingaEditor.KeyDispatch
  alias MingaEditor.MacroRecorder
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.State, as: EditorState
  alias Minga.Mode

  @type state :: EditorState.t()

  @doc """
  Records a key press into the active macro register, unless replaying.

  Skips the `q` key that stops recording to avoid including it in
  the recorded macro.
  """
  @spec maybe_record_key(
          state(),
          {non_neg_integer(), non_neg_integer()},
          [Mode.command()]
        ) :: state()
  def maybe_record_key(state, key, commands) do
    if Enum.any?(commands, &match?(:toggle_macro_recording, &1)),
      do: state,
      else: record_step(state, key)
  end

  @doc "Records an input handoff that cancels a sequence without sending a key."
  @spec record_cancellation(state()) :: state()
  def record_cancellation(state), do: record_step(state, :cancel_pending)

  @spec record_step(state(), MacroRecorder.step()) :: state()
  defp record_step(state, step) do
    recorder = Editing.macro_recorder(state)

    case MacroRecorder.record_step(recorder, step) do
      ^recorder -> state
      next -> Editing.set_macro_recorder(state, next)
    end
  end

  @doc """
  Replays a macro from the given register.

  Keys enter the editor through normal input dispatch. An input handoff
  reapplies cancellation without sending Escape to a different input owner.
  """
  @spec replay(state(), String.t(), pos_integer()) :: state()
  def replay(state, register, count) do
    rec = Editing.macro_recorder(state)

    case MacroRecorder.get_macro(rec, register) do
      nil ->
        state

      steps ->
        rec = MacroRecorder.start_replay(rec)
        state = Editing.set_macro_recorder(state, rec)

        state = Enum.reduce_while(1..count, state, fn _, acc -> replay_iteration(steps, acc) end)

        rec = MacroRecorder.stop_replay(Editing.macro_recorder(state))
        Editing.set_macro_recorder(state, rec)
    end
  end

  @spec replay_iteration([MacroRecorder.step()], state()) :: {:cont | :halt, state()}
  defp replay_iteration(steps, state) do
    next =
      Enum.reduce_while(steps, state, fn step, acc ->
        acc = replay_step(step, acc)
        if aborted?(acc), do: {:halt, acc}, else: {:cont, acc}
      end)

    if aborted?(next), do: {:halt, next}, else: {:cont, next}
  end

  @spec aborted?(state()) :: boolean()
  defp aborted?(state), do: MacroRecorder.replay_aborted?(Editing.macro_recorder(state))

  @doc "Aborts active playback after a command cannot perform its motion."
  @spec abort(state()) :: state()
  def abort(state) do
    Editing.set_macro_recorder(state, MacroRecorder.abort_replay(Editing.macro_recorder(state)))
  end

  @spec replay_step(MacroRecorder.step(), state()) :: state()
  defp replay_step({codepoint, modifiers}, state),
    do: MingaEditor.do_handle_key(state, codepoint, modifiers)

  defp replay_step(:cancel_pending, state) do
    state
    |> WhichKeyWorkflow.dismiss()
    |> KeyDispatch.cancel_pending()
  end
end
