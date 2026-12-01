defmodule MingaEditor.Input.Sidebar do
  @moduledoc """
  Generic input handler for sidebars that do not provide a specialized input handler.

  The focus tree routes mouse events with the sidebar id in the node ref. Keyboard and mouse actions then flow through `MingaEditor.Extension.Sidebar.dispatch_action/5`, which returns a new editor state synchronously and participates in the normal editor action pipeline.
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Editing
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.FocusTree.Node
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(state, codepoint, modifiers) do
    case active_sidebar(state) do
      %{input_handler: handler} when handler not in [nil, __MODULE__] ->
        {:passthrough, state}

      %{id: sidebar_id} ->
        if leader_key?(state, codepoint, modifiers) do
          {:passthrough, state}
        else
          {:handled,
           Sidebar.dispatch_action(
             Sidebar.table_for(state),
             state,
             sidebar_id,
             "key",
             %{codepoint: codepoint, modifiers: modifiers}
           )}
        end

      nil ->
        {:passthrough, state}
    end
  end

  @spec leader_key?(EditorState.t(), non_neg_integer(), non_neg_integer()) :: boolean()
  defp leader_key?(state, ?\s, 0),
    do: Editing.in_leader?(state) or Editing.binding_state(state) == :normal

  defp leader_key?(state, _codepoint, _modifiers), do: Editing.in_leader?(state)

  @impl true
  @spec handle_paste(EditorState.t(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(state, _text) do
    case active_sidebar(state) do
      nil -> {:passthrough, state}
      _sidebar -> {:handled, state}
    end
  end

  @impl true
  @spec handle_mouse_at_node(
          EditorState.t(),
          Node.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: MingaEditor.Input.Handler.result()
  def handle_mouse_at_node(
        state,
        %Node{ref: sidebar_id, rect: {top, left, _width, _height}},
        row,
        col,
        button,
        mods,
        event_type,
        click_count
      )
      when is_binary(sidebar_id) do
    context = %{
      row: row - top,
      col: col - left,
      button: button,
      modifiers: mods,
      event_type: event_type,
      click_count: click_count
    }

    {:handled,
     Sidebar.dispatch_action(
       state.extension_surfaces.sidebar_registry,
       state,
       sidebar_id,
       "mouse",
       context
     )}
  end

  def handle_mouse_at_node(state, _node, _row, _col, _button, _mods, _event_type, _click_count) do
    {:passthrough, state}
  end

  @spec active_sidebar(EditorState.t()) :: Sidebar.entry() | nil
  defp active_sidebar(state) do
    state.extension_surfaces.sidebar_registry
    |> Sidebar.active_left()
    |> focused_sidebar()
  end

  @spec focused_sidebar(Sidebar.entry() | nil) :: Sidebar.entry() | nil
  defp focused_sidebar(%{focused?: true} = sidebar), do: sidebar
  defp focused_sidebar(_sidebar), do: nil
end
