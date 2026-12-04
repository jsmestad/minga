defmodule MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow do
  @moduledoc """
  Shows the editor's shared quickfix list in the `*quickfix*` bottom drawer and applies the drawer's keys and clicks.

  The drawer never owns the list. Producers publish through `show/2`, which installs the list and opens the drawer; visits go through `MingaEditor.QuickfixWorkflow`, the same path `]q` / `[q` take, so the list keeps working after the drawer closes. A row is addressed by the list identity the frontend was shown and its index, so a click on a list that was replaced since does nothing.
  """

  alias MingaEditor.Quickfix
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.QuickfixDrawer
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @typedoc "A frontend click: close the drawer, or visit the row at an index of the list it was shown."
  @type action :: :close | {:visit, non_neg_integer()}

  @doc """
  Installs `list` as the shared quickfix list and shows it in the drawer with the keyboard.

  An empty list closes the drawer if it is showing and says the list is empty, so the drawer never shows a list with no rows.
  """
  @spec show(EditorState.t(), Quickfix.t()) :: EditorState.t()
  def show(%EditorState{} = state, %Quickfix{} = list) do
    state = EditorState.put_quickfix(state, list)

    case Quickfix.size(list) do
      0 -> state |> close() |> NoticeWorkflow.publish("The quickfix list is empty")
      _rows -> update(state, &TraditionalState.open_quickfix_drawer/1)
    end
  end

  @doc "Whether the quickfix drawer is on screen and has the keyboard."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: shell |> TraditionalState.drawers() |> Drawers.focused?(:quickfix)

  def focused?(%EditorState{}), do: false

  @doc "Closes the drawer and brings back the drawer it covered. The list stays for `]q` / `[q`."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state) do
    offer = OutputDrawerWorkflow.offer_on_uncover(shell, :quickfix)
    update(state, &TraditionalState.close_quickfix_drawer(&1, offer))
  end

  def close(%EditorState{} = state), do: state

  @doc "Moves the drawer's highlight one row."
  @spec move(EditorState.t(), :next | :previous) :: EditorState.t()
  def move(%EditorState{} = state, direction) do
    list = state.interaction.quickfix
    update(state, &TraditionalState.move_quickfix_selection(&1, list, direction))
  end

  @doc "Visits the highlighted row; the drawer stays on screen and the keyboard goes to the file."
  @spec activate_selected(EditorState.t()) :: EditorState.t()
  def activate_selected(%EditorState{} = state) do
    list = state.interaction.quickfix

    with drawer when drawer != nil <- current(state),
         index when is_integer(index) <- QuickfixDrawer.selected(drawer, list) do
      visit(state, list.id, index)
    else
      _nothing -> state
    end
  end

  @doc """
  `]q` / `[q` from the drawer: steps the list like the editor does and hands the keyboard to the file.

  When the list is empty or the location is unavailable the keyboard stays in the drawer, beside the notice that says why.
  """
  @spec step(EditorState.t(), :next | :previous) :: EditorState.t()
  def step(%EditorState{} = state, direction) do
    case QuickfixWorkflow.step_result(state, direction) do
      {:ok, visited} ->
        update(visited, fn shell ->
          shell |> TraditionalState.clear_quickfix_selection() |> TraditionalState.blur_drawer()
        end)
      {:error, unvisited} -> unvisited
    end
  end

  @doc "Applies a click only to the list the frontend showed, while the drawer is on screen."
  @spec click(EditorState.t(), Quickfix.id(), action()) :: EditorState.t()
  def click(%EditorState{} = state, offer, action) do
    with drawer when drawer != nil <- current(state),
         %Quickfix{id: ^offer} <- state.interaction.quickfix do
      case action do
        :close -> close(state)
        {:visit, index} -> visit(state, offer, index)
      end
    else
      _stale -> state
    end
  end

  @doc "The start of a two-key drawer binding (`]q`) the drawer is waiting to finish, or nil."
  @spec awaited_key(EditorState.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.drawers(shell).prefix

  def awaited_key(%EditorState{}), do: nil

  @doc "Remembers the start of a two-key drawer binding, or clears it with nil."
  @spec await_key(EditorState.t(), Minga.Keymap.Bindings.node_t() | nil) :: EditorState.t()
  def await_key(%EditorState{} = state, prefix),
    do: update(state, &TraditionalState.await_drawer_key(&1, prefix))

  @spec visit(EditorState.t(), Quickfix.id(), non_neg_integer()) :: EditorState.t()
  defp visit(state, id, index) do
    case QuickfixWorkflow.jump(state, id, index) do
      {:ok, visited} -> update(visited, &TraditionalState.blur_drawer/1)
      {:error, unvisited} -> unvisited
      :stale -> state
    end
  end

  @spec current(EditorState.t()) :: QuickfixDrawer.t() | nil
  defp current(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.quickfix_drawer(shell)

  defp current(%EditorState{}), do: nil

  @spec update(EditorState.t(), (TraditionalState.t() -> TraditionalState.t())) ::
          EditorState.t()
  defp update(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
         fun
       ),
       do: %{
         state
         | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, fun.(shell))
       }

  defp update(%EditorState{} = state, _fun), do: state
end
