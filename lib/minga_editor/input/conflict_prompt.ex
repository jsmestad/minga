defmodule MingaEditor.Input.ConflictPrompt do
  @moduledoc """
  Input handler for the file-changed-on-disk conflict prompt.

  When a buffer's file has been modified externally and the user hasn't
  responded yet, this handler intercepts all keys. `r` reloads the buffer
  from disk, `k` keeps the local version, and all other keys are swallowed.

  The conflict prompt lives on `state.shell_runtime.state.modal` as
  `{:conflict, %ModalOverlay.Conflict{}}`. While active, the gate's
  conflict-sticky rule prevents other modals from opening on top.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  import Bitwise

  alias Minga.Buffer
  alias MingaEditor.State.ModalOverlay.Conflict

  # An answer is a letter pressed without Control, Alt or Command.
  @chord_mods 0x0E

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(%{shell_runtime: %{state: %{modal: {:conflict, %Conflict{}}}}} = state, ?r, mods)
      when band(mods, @chord_mods) == 0,
      do: {:handled, answer(state, :reload)}

  def handle_key(%{shell_runtime: %{state: %{modal: {:conflict, %Conflict{}}}}} = state, ?k, mods)
      when band(mods, @chord_mods) == 0,
      do: {:handled, answer(state, :keep)}

  def handle_key(%{shell_runtime: %{state: %{modal: {:conflict, _}}}} = state, _cp, _mods) do
    # Swallow all other keys while conflict prompt is active
    {:handled, state}
  end

  def handle_key(state, _cp, _mods) do
    {:passthrough, state}
  end

  @impl true
  @spec handle_paste(state(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(%{shell_runtime: %{state: %{modal: {:conflict, _}}}} = state, _text),
    do: {:handled, state}

  def handle_paste(state, _text), do: {:passthrough, state}

  @doc "Applies an answered choice from the keyboard or the current semantic prompt."
  @spec answer(state(), Conflict.choice()) :: state()
  def answer(
        %{shell_runtime: %{state: %{modal: {:conflict, %Conflict{buffer: buf}}}}} = state,
        :reload
      ) do
    name = Path.basename(Buffer.file_path(buf) || "buffer")

    case Buffer.reload(buf) do
      :ok ->
        state
        |> MingaEditor.Shell.Traditional.ModalWorkflow.dismiss()
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          "#{name} reloaded (changed on disk)"
        )

      {:error, reason} ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "#{name} reload failed: #{inspect(reason)}"
        )
    end
  end

  def answer(
        %{shell_runtime: %{state: %{modal: {:conflict, %Conflict{buffer: buf}}}}} = state,
        :keep
      ) do
    Buffer.acknowledge_disk_change(buf)

    state
    |> MingaEditor.Shell.Traditional.ModalWorkflow.dismiss()
    |> MingaEditor.Shell.Traditional.NoticeWorkflow.dismiss()
  end
end
