defmodule MingaEditor.Input.OutputDrawer do
  @moduledoc "Routes list keys while output owns the keyboard; global chords and the leader pass through."

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias MingaEditor.FocusOwner
  alias MingaEditor.Input
  alias MingaEditor.Input.CUA.TUISpaceLeader
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow, as: Drawer
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State

  @impl true
  @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) :: Input.Handler.result()
  def handle_key(state, cp, mods) do
    if focused?(state) and not Input.key_sequence_pending?(state) do
      dispatch_with_space_leader(state, cp, mods, Editing.binding_state(state))
    else
      {:passthrough, state}
    end
  end

  @impl true
  @spec handle_paste(State.t(), String.t()) :: Input.Handler.result()
  def handle_paste(state, _text) do
    if focused?(state),
      do: {:handled, state},
      else: {:passthrough, state}
  end

  @spec focused?(State.t()) :: boolean()
  defp focused?(%State{shell_runtime: %{state: %ShellState{drawers: drawers}}} = state),
    do: Drawers.focused?(drawers, :output) and FocusOwner.derive(state).surface == :output

  defp focused?(%State{}), do: false

  @spec dispatch_with_space_leader(State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch_with_space_leader(state, cp, mods, :cua) do
    if (cp == ?\s and mods == 0) or TUISpaceLeader.pending?(state) do
      case TUISpaceLeader.handle_key(state, cp, mods) do
        {:handled, _state} = handled -> handled
        {:passthrough, next} when cp == ?\s and mods == 0 -> {:handled, next}
        {:passthrough, next} -> dispatch(next, cp, mods, :cua)
      end
    else
      dispatch(state, cp, mods, :cua)
    end
  end

  defp dispatch_with_space_leader(state, cp, mods, mode), do: dispatch(state, cp, mods, mode)

  @spec dispatch(State.t(), non_neg_integer(), non_neg_integer(), atom()) ::
          Input.Handler.result()
  defp dispatch(state, ?q, 0, _mode), do: {:handled, Drawer.key(state, :close)}
  defp dispatch(state, 27, 0, :cua), do: {:handled, Drawer.key(state, :close)}

  defp dispatch(state, cp, 0, _mode) when cp in [?j, 57_353, 0xF701],
    do: {:handled, Drawer.key(state, {:move, :next})}

  defp dispatch(state, cp, 0, _mode) when cp in [?k, 57_352, 0xF700],
    do: {:handled, Drawer.key(state, {:move, :previous})}

  defp dispatch(state, cp, 0, _mode) when cp in [10, 13],
    do: {:handled, Drawer.key(state, :visit)}

  defp dispatch(state, ?G, 0, _mode), do: {:handled, Drawer.key(state, :latest)}
  defp dispatch(state, ?H, 0, _mode), do: {:handled, Drawer.key(state, :hold)}

  defp dispatch(state, cp, 0, _mode) when cp in [?r, ?R],
    do: {:handled, Drawer.key(state, :reset_filters)}

  defp dispatch(state, ?+, 0, _mode), do: {:handled, Drawer.key(state, {:resize_by, 5})}
  defp dispatch(state, ?-, 0, _mode), do: {:handled, Drawer.key(state, {:resize_by, -5})}
  defp dispatch(state, ?/, 0, _mode), do: {:handled, Drawer.key(state, :open_query)}
  defp dispatch(state, ?l, 0, _mode), do: {:handled, Drawer.key(state, :open_levels)}
  defp dispatch(state, ?s, 0, _mode), do: {:handled, Drawer.key(state, :open_subsystems)}
  defp dispatch(state, ?:, 0, :normal), do: {:passthrough, state}
  defp dispatch(state, ?\s, 0, :normal), do: {:passthrough, state}
  defp dispatch(state, _cp, 0, _mode), do: {:handled, state}
  defp dispatch(state, _cp, _mods, _mode), do: {:passthrough, state}
end
