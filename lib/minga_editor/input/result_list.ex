defmodule MingaEditor.Input.ResultList do
  @moduledoc "Resolves result-list keys only in a focused exported picker buffer."
  @behaviour MingaEditor.Input.Handler

  alias Minga.Keymap
  alias MingaEditor.{BottomPanel, FocusOwner, Input, ResultListWorkflow, State}

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    with {_, _, _, _} <- ResultListWorkflow.focused(state),
         false <- Input.key_sequence_pending?(state),
         false <- Input.CUA.TUISpaceLeader.pending?(state),
         false <- BottomPanel.focused?(state.shell_runtime.state.bottom_panel),
         %{surface: :editor} <- FocusOwner.derive(state),
         mode <- Minga.Editing.binding_state(state),
         {:command, command} <-
           Keymap.resolve_scoped_key(:result_list, mode, {cp, mods},
             keymap_server: state.interaction.keymap_server
           ) do
      {:handled, MingaEditor.dispatch_command(state, command)}
    else
      _other -> {:passthrough, state}
    end
  end
end
