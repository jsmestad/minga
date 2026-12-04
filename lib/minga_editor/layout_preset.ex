defmodule MingaEditor.LayoutPreset do
  @moduledoc "Mounts a named conversation beside an ordinary pane without rebuilding the source tree."

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @spec apply(EditorState.t(), :agent_right, String.t()) :: EditorState.t()
  def apply(state, :agent_right, conversation_id) when is_binary(conversation_id) do
    windows = state.workspace.windows

    launching =
      case Windows.active_struct(windows) do
        %Window{id: id} = window ->
          if Windows.ordinary?(window), do: id, else: Windows.first_ordinary(windows)

        nil ->
          nil
      end

    if launching do
      {id, windows} = Windows.allocate_id(windows)
      viewport = state.frontend.terminal_viewport
      window = Window.new_agent_chat(id, conversation_id, viewport, launching)

      case WindowTree.split(windows.tree, launching, :vertical, id) do
        {:ok, tree} ->
          windows = windows |> Windows.set_tree(tree) |> Windows.add_window(window)
          %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}

        :error ->
          state
      end
    else
      state
    end
  end
end
