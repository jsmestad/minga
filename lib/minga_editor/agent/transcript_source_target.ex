defmodule MingaEditor.Agent.TranscriptSourceTarget do
  @moduledoc "A source action tied to one verified local transcript occurrence."

  alias Minga.Project
  alias Minga.Project.{FileRef, Root, WorkspaceSnapshot}
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations, Windows}

  @type project_scope :: {String.t(), WorkspaceSnapshot.activation_id()}
  @type scope :: {{Conversation.id(), reference(), reference()}, project_scope()}
  @type offer :: <<_::128>>
  @type link :: {offer(), String.t()}

  @enforce_keys [:offer, :message_id]
  defstruct [:offer, :message_id]
  @type t :: %__MODULE__{offer: offer(), message_id: pos_integer()}

  @spec new(offer(), pos_integer()) :: t()
  def new(offer, message_id), do: %__MODULE__{offer: offer, message_id: message_id}

  @doc "Captures the displayed local conversation's immutable source scope for rendering or step selection."
  @spec scope(State.t()) :: scope() | nil
  def scope(%State{workspace: %{agent_ui: ui, windows: windows}} = state) do
    with %{target: %ConnectionTarget{session_id: conversation} = target} <- ui.connection,
         {_window_id, _window} <- Windows.find_conversation(windows, conversation),
         {:ok, _owner} <- ConnectionAction.owner(state, target) do
      local_scope(state, target, ui.panel.transcript.generation)
    else
      _unavailable -> nil
    end
  end

  @spec local_scope(State.t(), ConnectionTarget.t(), reference() | nil) :: scope() | nil
  defp local_scope(
         state,
         %ConnectionTarget{session_id: id, session: session, epoch: epoch},
         generation
       )
       when node(session) == node() and is_reference(generation) do
    with {:ok,
          %Conversation{
            session: ^session,
            remote_session: nil,
            remote_driver: nil,
            project_root: root
          }}
         when is_binary(root) <- Conversations.fetch(state, id),
         {project_root, activation} when is_binary(project_root) <-
           Project.workspace_identity(state.interaction.project_server),
         true <- same_project_root?(root, project_root) do
      {{id, epoch, generation}, {project_root, activation}}
    else
      _unavailable -> nil
    end
  catch
    :exit, _reason -> nil
  end

  defp local_scope(_state, _target, _generation), do: nil

  @spec same_project_root?(String.t(), String.t()) :: boolean()
  defp same_project_root?(root, root), do: true

  defp same_project_root?(conversation_root, project_root),
    do: Root.canonical_path(conversation_root) == {:ok, project_root}

  @doc "Projects a filename and opaque offer from the admitted source receipt, not tool arguments or output."
  @spec offer(scope() | nil, pos_integer(), ToolCall.t()) :: link() | nil
  def offer({_, {root, _activation}} = scope, id, %ToolCall{
        status: :complete,
        invocation_key: identity,
        source: %{identity: identity, path: path}
      }) do
    with :absolute <- Path.type(path),
         {:ok, %FileRef{relative_path: relative, display_name: label}} <-
           FileRef.from_path(root, path),
         ^path <- Path.join(root, relative) do
      offer =
        :sha256
        |> :crypto.hash(:erlang.term_to_binary({scope, id, identity, path}))
        |> binary_part(0, 16)

      {offer, label}
    else
      _unavailable -> nil
    end
  end

  def offer(_scope, _id, _tool), do: nil

  @doc "Resolves the unchanged visible occurrence. No frontend path or current tool-call-ID lookup can select a file."
  @spec resolve(State.t(), t()) ::
          {:ok, String.t(), project_scope(), Conversation.id()} | {:error, :stale_source}
  def resolve(state, %__MODULE__{offer: offer, message_id: id}) do
    with {:ok, conversation, %{target: %ConnectionTarget{} = target}} <-
           ConnectionAction.origin(state),
         {:ok, %{panel: %{transcript: projection}}} <- ConnectionAction.owner(state, target),
         {_, project} = scope <- local_scope(state, target, projection.generation),
         {^id, {:tool_call, %ToolCall{source: %{path: path}} = tool}} <-
           TranscriptProjection.visible_pair(projection, id),
         {^offer, _label} <- offer(scope, id, tool) do
      {:ok, path, project, conversation}
    else
      _stale -> {:error, :stale_source}
    end
  end

  @doc "Opens the offered exact local file, refusing stale or unsafe navigation without changing focus."
  @spec open(State.t(), t()) :: State.t()
  def open(state, %__MODULE__{} = target) do
    with {:ok, path, scope, conversation} <- resolve(state, target),
         {:ok, ^path} <- Root.canonical_path(path),
         {:ok, opened} <- BufferRegistry.open_verified_source(state, path, scope, conversation) do
      opened
    else
      {:error, returned, :source_pane_unavailable} ->
        NoticeWorkflow.publish(
          returned,
          "Cannot open this source without replacing an unsaved or unavailable pane."
        )

      {:error, returned, _reason} ->
        NoticeWorkflow.publish(returned, "The displayed source file is no longer available.")

      _stale_or_missing ->
        NoticeWorkflow.publish(
          state,
          "The displayed source file changed or is no longer available."
        )
    end
  end
end
