defmodule MingaEditor.Input.DiagnosticsDrawer do
  @moduledoc "Claims list keys while the Diagnostics drawer has focus."

  @behaviour MingaEditor.Input.Handler

  alias Minga.{Editing, Keymap}
  alias MingaEditor.Input
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow, as: Drawer
  alias MingaEditor.State

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    mode = Editing.binding_state(state)

    if Drawer.focused?(state) and not Input.key_sequence_pending?(state) do
      binding_mode = if mode == :cua, do: :cua, else: :normal

      binding =
        Keymap.resolve_scoped_key(:diagnostics, binding_mode, {cp, mods},
          keymap_server: state.interaction.keymap_server
        )

      dispatch(state, binding, cp, mods, mode)
    else
      {:passthrough, state}
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, _text) do
    if MingaEditor.FocusOwner.derive(state).surface == :diagnostics,
      do: {:handled, state},
      else: {:passthrough, state}
  end

  @spec dispatch(State.t(), term(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch(state, {:command, :diagnostics_next}, _cp, _mods, _mode),
    do: {:handled, Drawer.move(state, :next)}

  defp dispatch(state, {:command, :diagnostics_previous}, _cp, _mods, _mode),
    do: {:handled, Drawer.move(state, :previous)}

  defp dispatch(state, {:command, :diagnostics_visit}, _cp, _mods, _mode),
    do: {:handled, Drawer.activate_selected(state)}

  defp dispatch(state, {:command, :diagnostics_first_remedy}, _cp, _mods, _mode),
    do: {:handled, Drawer.restart_server(state)}

  defp dispatch(state, {:command, :diagnostics_close}, _cp, _mods, _mode),
    do: {:handled, Drawer.close(state)}

  defp dispatch(state, {:command, command}, _cp, _mods, _mode),
    do: {:handled, MingaEditor.Commands.execute(state, command)}

  defp dispatch(state, _unbound, ?:, 0, :normal), do: {:passthrough, state}

  defp dispatch(state, _unbound, _cp, _mods, mode) when mode not in [:normal, :cua],
    do: {:handled, state}

  defp dispatch(state, _unbound, cp, 0, _mode) when cp != ?\s, do: {:handled, state}
  defp dispatch(state, _unbound, _cp, _mods, _mode), do: {:passthrough, state}
end
