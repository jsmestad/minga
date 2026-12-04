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

  # An answer is a letter pressed without Control, Alt or Command.
  @chord_mods 0x0E

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(
        %{shell_runtime: %{state: %{modal: {:conflict, %{buffer: buf}}}}} = state,
        ?r,
        mods
      )
      when is_pid(buf) and band(mods, @chord_mods) == 0 do
    name = Path.basename(Buffer.file_path(buf) || "buffer")

    case Buffer.reload(buf) do
      :ok ->
        {:handled,
         state
         |> MingaEditor.Shell.Traditional.ModalWorkflow.dismiss()
         |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
           "#{name} reloaded (changed on disk)"
         )}

      {:error, reason} ->
        {:handled,
         MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
           state,
           "#{name} reload failed: #{inspect(reason)}"
         )}
    end
  end

  def handle_key(
        %{shell_runtime: %{state: %{modal: {:conflict, %{buffer: buf}}}}} = state,
        ?k,
        mods
      )
      when is_pid(buf) and band(mods, @chord_mods) == 0 do
    Buffer.acknowledge_disk_change(buf)

    {:handled,
     state
     |> MingaEditor.Shell.Traditional.ModalWorkflow.dismiss()
     |> MingaEditor.Shell.Traditional.NoticeWorkflow.dismiss()}
  end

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
end
