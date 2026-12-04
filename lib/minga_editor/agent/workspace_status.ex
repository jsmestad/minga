defmodule MingaEditor.Agent.WorkspaceStatus do
  @moduledoc "Derives the chat and modeline status from the conversation being presented."

  alias MingaEditor.Agent.{PendingQuestion, Tasks, UIState}
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}

  @type t :: AgentState.display_status() | :needs_you

  @spec active(EditorState.t()) :: t()
  def active(%EditorState{last_conversation: id} = state) do
    live = live_agent(state.shell_runtime.state)

    case Conversations.fetch(state, id) do
      {:ok, %Conversation{ui: %UIState{chat_lifecycle: {:failed, _failure}}}} ->
        :needs_you

      {:ok, %Conversation{session: pid}} when not is_pid(pid) ->
        :idle

      {:ok, %Conversation{session: pid} = conversation} ->
        if Conversations.focused_id(state) == id and match?(%AgentState{session: ^pid}, live),
          do: live_status(live, conversation.ui),
          else: conversation.status

      :error ->
        :idle
    end
  end

  @spec working(EditorState.t()) :: [String.t()]
  def working(%EditorState{agent_connection: %{tasks: tasks}}) do
    for %{item: %Tasks.Entry{title: title} = entry} <- Tasks.tree(tasks),
        Tasks.Entry.state(entry) == :working,
        do: title || "a task"
  end

  @spec live_agent(term()) :: AgentState.t() | nil
  def live_agent(%TraditionalState{} = shell_state), do: TraditionalState.agent(shell_state)
  def live_agent(_shell_state), do: nil

  @spec live_status(AgentState.t() | nil, UIState.t() | nil) :: t()
  def live_status(_live, %UIState{chat_lifecycle: {:failed, _failure}}), do: :needs_you
  def live_status(%AgentState{pending_question: %PendingQuestion{}}, _ui), do: :needs_you
  def live_status(%AgentState{} = live, _ui), do: AgentState.display_status(live)
  def live_status(nil, _ui), do: :idle
end
