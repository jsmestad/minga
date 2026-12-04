defmodule MingaEditor.Agent.FolderRecovery do
  @moduledoc "Opens an explicitly chosen working folder from a blocked transcript row without changing the old conversation."

  alias Minga.Project
  alias Minga.Project.Root
  alias MingaAgent.ToolCall
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.RetainedOutputTarget
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.{PickerUI, State}
  alias MingaEditor.State.{Conversations, Windows}
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.UI.Picker.{FolderRecoverySource, Item}
  alias MingaEditor.UI.Prompt.FolderRecovery, as: FolderPrompt

  @label "New conversation in folder…"
  @stale "That tool step changed. Choose the action again."

  @enforce_keys [:offer, :message_id]
  defstruct [:offer, :message_id]

  @type t :: %__MODULE__{offer: <<_::128>>, message_id: pos_integer()}
  @type selection :: WorkingFolder.launch_selection()

  @doc "The same action label for the transcript row and the keyboard picker."
  @spec label() :: String.t()
  def label, do: @label

  @doc "Decodes the identity of one displayed recovery action."
  @spec new(<<_::128>>, pos_integer()) :: t()
  def new(offer, message_id), do: %__MODULE__{offer: offer, message_id: message_id}

  @doc "Offers recovery only for a tool stopped by the working-folder gate."
  @spec offer(RetainedOutputTarget.scope() | nil, pos_integer(), ToolCall.t()) :: <<_::128>> | nil
  def offer({_, _, _} = scope, id, %ToolCall{
        id: call,
        status: :denied,
        terminal_reason: :no_working_folder
      }) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary({:folder_recovery, scope, id, call}))
    |> binary_part(0, 16)
  end

  def offer(_scope, _id, _tool), do: nil

  @doc "Lets the keyboard pick the same exact blocked occurrence that a pointer can click."
  @spec choose_step(State.t()) :: State.t()
  def choose_step(state) do
    case origin(state) do
      {:ok, scope, projection} ->
        case choices(scope, projection) do
          [] ->
            NoticeWorkflow.publish(
              state,
              "No file work is blocked by a missing folder in this conversation."
            )

          items ->
            PickerUI.open(state, FolderRecoverySource, %{items: items})
        end

      :stale ->
        NoticeWorkflow.publish(state, "Open the conversation with the blocked tool step first.")
    end
  end

  @doc "Opens folder choice for an unchanged row of the displayed conversation."
  @spec open(State.t(), t()) :: State.t()
  def open(%State{shell_runtime: %{state: %{modal: modal}}} = state, _target)
      when modal != :none,
      do: state

  def open(state, target) do
    case resolve(state, target) do
      {:ok, {id, _, _}, _draft} ->
        state |> ConversationWorkflow.open(id) |> FolderPrompt.open(target)

      :stale ->
        NoticeWorkflow.publish(state, @stale)
    end
  end

  @doc "Resolves the explicitly chosen directory without silently widening it to a parent project."
  @spec choose_folder(State.t(), t(), String.t()) :: State.t()
  def choose_folder(state, target, path) do
    with {:ok, _scope, _draft} <- resolve(state, target),
         {:ok, selection, working_root} <- select_folder(path) do
      FolderPrompt.review(state, target, selection, working_root)
    else
      :stale ->
        NoticeWorkflow.publish(state, @stale)

      {:error, reason} ->
        state |> FolderPrompt.open(target, path) |> NoticeWorkflow.publish(reason)
    end
  end

  @doc "Starts a fresh conversation only after rechecking both the offer and the confirmed folder."
  @spec confirm(State.t(), t(), selection()) :: State.t()
  def confirm(state, target, selection) do
    with {:ok, _scope, draft} <- resolve(state, target),
         {:ok, {_kind, _root}} <- WorkingFolder.validate_launch(selection) do
      AgentSession.start_in_folder(state, selection, draft)
    else
      :stale ->
        NoticeWorkflow.publish(state, @stale)

      :folder_changed ->
        state
        |> FolderPrompt.open(target)
        |> NoticeWorkflow.publish("The working folder changed. Choose it again.")
    end
  end

  @spec choices(RetainedOutputTarget.scope(), TranscriptProjection.t()) :: [Item.t()]
  defp choices(scope, projection) do
    for {id, {:tool_call, %ToolCall{} = call}, _style} <-
          TranscriptProjection.presentation(projection),
        token = offer(scope, id, call),
        token != nil do
      request = ToolCall.recovery_text(call) || ""
      summary = request |> String.split("\n", parts: 2) |> hd() |> String.slice(0, 100)

      %Item{
        id: new(token, id),
        label: if(summary == "", do: "Blocked #{call.name} step", else: summary)
      }
    end
  end

  @spec resolve(State.t(), t()) :: {:ok, RetainedOutputTarget.scope(), String.t()} | :stale
  defp resolve(state, %__MODULE__{offer: token, message_id: id}) do
    with {:ok, scope, projection} <- origin(state),
         {^id, {:tool_call, %ToolCall{} = call}} <-
           TranscriptProjection.visible_pair(projection, id),
         ^token <- offer(scope, id, call) do
      {:ok, scope, ToolCall.recovery_text(call) || ""}
    else
      _stale -> :stale
    end
  end

  @spec origin(State.t()) ::
          {:ok, RetainedOutputTarget.scope(), TranscriptProjection.t()} | :stale
  defp origin(%State{last_conversation: id, workspace: %{windows: windows}} = state)
       when is_binary(id) do
    with {_window_id, _window} <- Windows.find_conversation(windows, id),
         {:ok,
          %{
            session: pid,
            ui: %{
              connection: %{target: %{session: pid, session_id: ^id, epoch: epoch}},
              panel: %{transcript: %TranscriptProjection{generation: generation} = projection}
            }
          }}
         when is_pid(pid) and is_reference(generation) <- Conversations.fetch(state, id) do
      {:ok, {id, epoch, generation}, projection}
    else
      _stale -> :stale
    end
  end

  defp origin(_state), do: :stale

  @spec select_folder(String.t()) :: {:ok, selection(), String.t()} | {:error, String.t()}
  defp select_folder(input) do
    path =
      if input == "~" or String.starts_with?(input, "~/"),
        do: Project.expand_home(input),
        else: input

    with :absolute <- Path.type(path),
         {:ok, canonical} <- Root.canonical_path(path) do
      canonical
      |> WorkingFolder.at()
      |> pin_folder()
    else
      _invalid -> {:error, "Enter an existing folder using an absolute path or ~/…"}
    end
  end

  @spec pin_folder(WorkingFolder.t()) :: {:ok, selection(), String.t()} | {:error, String.t()}
  defp pin_folder({:unavailable, {:too_broad, path}}),
    do: {:error, "#{Project.collapse_home(path)} is too broad. Choose a folder inside it."}

  defp pin_folder(folder) do
    case WorkingFolder.pin_launch(folder) do
      {{_, root}, {:ok, pinned, _identity}} = selection when root == pinned ->
        {:ok, selection, pinned}

      _unavailable ->
        {:error, "That folder is unavailable. Choose an existing folder."}
    end
  end
end
