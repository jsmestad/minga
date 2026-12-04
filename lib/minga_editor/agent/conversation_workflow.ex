defmodule MingaEditor.Agent.ConversationWorkflow do
  @moduledoc "Opens and closes a named conversation without replacing the editor's source tree."

  alias MingaEditor.Agent.{Arrival, ConversationRestore, PromptBuffer, SubagentPeekWorkflow}
  alias MingaEditor.Commands.Agent
  alias MingaEditor.Layout
  alias MingaEditor.LayoutPreset
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, Workflow}
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.{Window, WindowFocus}

  @type arrival :: :fetch | :remote_snapshot

  @spec open(EditorState.t(), Conversation.id(), arrival()) :: EditorState.t()
  def open(%EditorState{} = state, id, arrival \\ :fetch) do
    with {:ok, _conversation} <- Conversations.fetch(state, id),
         {mounted, {window, _}} <- find_or_split(state, id),
         {:ok, focused} <- WindowFocus.focus_result(mounted, window, arrival) do
      activate(focused, id, arrival)
    else
      _unavailable -> unavailable(state)
    end
  end

  @spec find_or_split(EditorState.t(), Conversation.id()) ::
          {EditorState.t(), {Window.id(), Window.t()} | nil}
  defp find_or_split(state, id) do
    case Windows.find_conversation(state.workspace.windows, id) do
      nil ->
        # The semantic transcript and composer have one presentation. Swap only
        # that pane when another conversation is chosen; never rebuild the source tree.
        state = close_visible(state, :replace)
        state = state |> LayoutPreset.apply(:agent_right, id) |> Layout.fit_windows()
        {state, Windows.find_conversation(state.workspace.windows, id)}

      found ->
        {state, found}
    end
  end

  @doc "Installs the focused conversation's presentation and starts its ordered arrival."
  @spec activate(EditorState.t(), Conversation.id(), arrival()) :: EditorState.t()
  def activate(state, id, arrival \\ :fetch)

  def activate(%EditorState{last_conversation: id} = state, id, _arrival), do: state

  def activate(%EditorState{} = state, id, arrival) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: session, ui: ui, remote_session: remote}} ->
        state =
          state
          |> Arrival.cancel()
          |> Workflow.install_agent_spinner_stop()
          |> Workflow.install_agent_cache_reset()
          |> Conversations.remember(id)
          |> Workflow.install_agent_ui(PromptBuffer.ensure(ui))

        cond do
          arrival == :remote_snapshot -> state
          remote != nil -> ConversationRestore.refresh(state, remote)
          is_pid(session) -> Arrival.start(state, id, session)
          true -> state
        end

      :error ->
        state
    end
  end

  @doc "Rejoins the conversation named by a restored window, if it has focus."
  @spec rejoin_focused(EditorState.t()) :: EditorState.t()
  def rejoin_focused(%EditorState{} = state) do
    case Conversations.focused_id(state) do
      nil -> state
      id -> activate(state, id)
    end
    |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
  end

  @spec close_visible(EditorState.t()) :: EditorState.t()
  def close_visible(%EditorState{} = state), do: close_visible(state, :close)

  @spec close_visible(EditorState.t(), :close | :replace) :: EditorState.t()
  defp close_visible(%EditorState{last_conversation: id} = state, intent) when is_binary(id) do
    case Windows.find_conversation(state.workspace.windows, id) do
      {window_id, window} -> close_window(state, window_id, window.launched_from, intent)
      nil -> state
    end
  end

  defp close_visible(%EditorState{} = state, _intent), do: state

  @spec close_window(EditorState.t(), Window.id(), Window.id() | nil, :close | :replace) ::
          EditorState.t()
  defp close_window(state, window_id, launching_id, intent) do
    state = SubagentPeekWorkflow.close_for_parent(state, window_id)

    case state.workspace.windows.active do
      ^window_id ->
        state |> Agent.scope_unfocus_input() |> return_and_remove(window_id, launching_id)

      _source when intent == :replace ->
        # An explicit switch opens the next conversation from the currently focused pane.
        remove(state, window_id)

      _source ->
        return_and_remove(state, window_id, launching_id)
    end
  end

  @spec return_and_remove(EditorState.t(), Window.id(), Window.id() | nil) :: EditorState.t()
  defp return_and_remove(state, window_id, launching_id) do
    case return_window(state.workspace.windows, launching_id) do
      nil ->
        state = %{state | workspace: SessionState.enter_home(state.workspace, [])}
        MingaEditor.Agent.ConnectionSetup.retire_prompt(state)

      source ->
        case WindowFocus.focus_result(state, source) do
          {:ok, focused} -> remove(focused, window_id)
          {:error, _reason} -> state
        end
    end
  end

  @doc "Focuses the conversation's source without closing the conversation or moving its cursor."
  @spec focus_source(EditorState.t()) :: EditorState.t()
  def focus_source(%EditorState{last_conversation: id, workspace: %{windows: windows}} = state)
      when is_binary(id) do
    with {_id, window} <- Windows.find_conversation(windows, id),
         source when is_integer(source) <- return_window(windows, window.launched_from) do
      state |> Agent.scope_unfocus_input() |> WindowFocus.focus(source)
    else
      _missing -> state
    end
  end

  def focus_source(%EditorState{} = state), do: state

  @doc "Chooses the recorded launcher if it is ordinary, or the first ordinary pane."
  @spec return_window(Windows.t(), Window.id() | nil) :: Window.id() | nil
  def return_window(windows, launching_id) do
    case Windows.fetch(windows, launching_id) do
      {:ok, window} ->
        if Windows.ordinary?(window), do: launching_id, else: Windows.first_ordinary(windows)

      :error ->
        Windows.first_ordinary(windows)
    end
  end

  @spec remove(EditorState.t(), Window.id()) :: EditorState.t()
  defp remove(state, window) do
    case Windows.remove_window(state.workspace.windows, window) do
      {:ok, windows} ->
        %{state | workspace: SessionState.set_windows(state.workspace, windows)}
        |> Layout.fit_windows()

      :error ->
        state
    end
  end

  @spec unavailable(EditorState.t()) :: EditorState.t()
  def unavailable(%EditorState{} = state),
    do: NoticeWorkflow.publish(state, "That conversation is unavailable")
end
