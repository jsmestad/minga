defmodule MingaEditor.State.Conversations do
  @moduledoc "Editor-owned conversations, keyed only by their durable session IDs."

  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @type t :: %{Conversation.id() => Conversation.t()}

  @doc "Registers a conversation; an existing entry keeps its presentation and draft."
  @spec open(EditorState.t(), Conversation.t()) :: EditorState.t()
  def open(%EditorState{conversations: conversations} = state, %Conversation{id: id} = entry) do
    %{state | conversations: Map.put_new(conversations, id, entry)}
  end

  @spec fetch(EditorState.t(), Conversation.id()) :: {:ok, Conversation.t()} | :error
  def fetch(%EditorState{conversations: conversations}, id), do: Map.fetch(conversations, id)

  @doc "Resolves an attached pid to its presentation identity at the event boundary."
  @spec id_for_session(EditorState.t(), pid() | nil) :: Conversation.id() | nil
  def id_for_session(%EditorState{}, nil), do: nil

  def id_for_session(%EditorState{conversations: conversations}, session) when is_pid(session) do
    Enum.find_value(conversations, fn
      {id, %Conversation{session: ^session}} -> id
      _entry -> nil
    end)
  end

  @spec update(EditorState.t(), Conversation.id(), (Conversation.t() -> Conversation.t())) ::
          EditorState.t()
  def update(%EditorState{conversations: conversations} = state, id, transition) do
    case Map.fetch(conversations, id) do
      {:ok, entry} -> %{state | conversations: Map.put(conversations, id, transition.(entry))}
      :error -> state
    end
  end

  @spec ended(EditorState.t(), Conversation.id(), :idle | :error) :: EditorState.t()
  def ended(%EditorState{} = state, id, status),
    do: update(state, id, &Conversation.session_ended(&1, status))

  @spec close(EditorState.t(), Conversation.id()) :: EditorState.t()
  def close(%EditorState{conversations: conversations, last_conversation: last} = state, id) do
    %{state | conversations: Map.delete(conversations, id), last_conversation: without(last, id)}
  end

  @spec without(Conversation.id() | nil, Conversation.id()) :: Conversation.id() | nil
  defp without(id, id), do: nil
  defp without(last, _id), do: last

  @spec remember(EditorState.t(), Conversation.id()) :: EditorState.t()
  def remember(%EditorState{} = state, id) when is_binary(id),
    do: %{state | last_conversation: id}

  @spec focused_id(EditorState.t()) :: Conversation.id() | nil
  def focused_id(%EditorState{workspace: %{windows: windows}}) do
    case Windows.active_struct(windows) do
      %Window{content: {:agent_chat, id}} when is_binary(id) -> id
      %Window{content: {:subagent_peek, {parent, _identity}}} -> window_id(windows, parent)
      _ordinary -> nil
    end
  end

  @spec window_id(Windows.t(), Window.id()) :: Conversation.id() | nil
  def window_id(%Windows{} = windows, window) do
    case Windows.fetch(windows, window) do
      {:ok, %Window{content: {:agent_chat, id}}} when is_binary(id) -> id
      _other -> nil
    end
  end

  @spec session(EditorState.t() | %{shell_runtime: MingaEditor.Shell.Runtime.t()}) ::
          pid() | nil
  def session(%EditorState{last_conversation: id} = state) when is_binary(id) do
    case fetch(state, id) do
      {:ok, %Conversation{session: session}} -> session
      :error -> nil
    end
  end

  def session(%{shell_runtime: runtime}), do: MingaEditor.Shell.Runtime.active_session(runtime)

  @spec put_ui(EditorState.t(), Conversation.id(), UIState.t()) :: EditorState.t()
  def put_ui(%EditorState{} = state, id, %UIState{} = ui),
    do: update(state, id, &Conversation.set_ui(&1, ui))

  @spec retire_prompt_buffer(EditorState.t(), pid()) :: EditorState.t()
  def retire_prompt_buffer(%EditorState{conversations: conversations} = state, buffer) do
    Enum.reduce(conversations, state, fn
      {id, %Conversation{ui: %{panel: %{prompt_buffer: ^buffer}}}}, acc ->
        update(acc, id, &Conversation.retire_prompt_buffer(&1, buffer))

      _entry, acc ->
        acc
    end)
  end

  @spec open_in_split(EditorState.t(), Conversation.id()) :: EditorState.t()
  def open_in_split(%EditorState{} = state, id) when is_binary(id),
    do: ConversationWorkflow.open(state, id)
end
