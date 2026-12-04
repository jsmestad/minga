defmodule MingaEditor.Agent.SessionFollowUp do
  @moduledoc """
  Work the Editor sent to an Agent session and has not seen answered.

  After a session binds, the Editor can submit its first task or seed an answered Inline Ask. The Sessions picker can also request an explicit import. These operations send requests without blocking input and monitor the exact Session until it answers.
  """

  alias MingaAgent.Session
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.SessionStart
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Commands.InlineAsk
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.UI.Picker.AgentSessionSource

  @timeout_ms 15_000

  @typedoc "Work a session start can carry until the session binds. `{:prompt, goal}` starts a task from the tasks drawer."
  @type work ::
          {:seed, [{:user | :assistant, String.t()}]}
          | {:prompt, String.t(), reference()}
          | {:task_prompt, String.t(), reference(), String.t(), WorkingFolder.launch_selection()}

  @typedoc "An explicit copy of a legacy saved record, leaving the current conversation intact."
  @type import_request :: {:import, String.t()}

  @typedoc "Work in flight."
  @type pending :: work() | import_request()

  @typedoc "`{:awaiting, timer}` until the reply or the deadline; `:overdue` after the deadline reported it."
  @type phase :: {:awaiting, reference()} | :overdue

  @type t :: %__MODULE__{
          token: reference(),
          request: :gen_server.request_id(),
          conversation: String.t(),
          session: pid(),
          work: pending(),
          phase: phase()
        }

  @enforce_keys [:token, :request, :conversation, :session, :work, :phase]
  defstruct @enforce_keys

  @doc """
  Sends `work` to the exact attached Session and returns at once. A remote Session cannot accept local startup or import work.
  """
  @spec run(
          EditorState.t(),
          String.t(),
          pid(),
          SessionStart.follow_up() | import_request()
        ) ::
          EditorState.t()
  def run(state, _workspace_id, _session, nil), do: state

  def run(state, workspace_id, session, {:seed, messages} = work)
      when is_pid(session) and node(session) == node(),
      do:
        track(
          state,
          workspace_id,
          session,
          work,
          Session.request_seed_messages(session, messages)
        )

  def run(state, workspace_id, session, {:prompt, goal, id} = work)
      when is_pid(session) and node(session) == node() do
    state
    |> TaskWorkflow.bound(id, session)
    |> track(workspace_id, session, work, Session.request_send_prompt(session, goal))
  end

  def run(state, conversation, session, {:task_prompt, goal, id, handle, launch} = work)
      when is_pid(session) and node(session) == node() do
    if TaskWorkflow.in_launch_scope?(state, launch) do
      case TaskWorkflow.watch_receipt(state, handle, session) do
        {:ok, state} ->
          request = Session.request_task_prompt(session, goal, handle, launch)
          state |> TaskWorkflow.bound(id, session) |> track(conversation, session, work, request)

        :stale ->
          state
      end
    else
      TaskWorkflow.start_failed(state, work, "The editor no longer has the launch checkout open.")
    end
  end

  def run(state, id, session, {:import, source_id} = work)
      when is_pid(session) and node(session) == node() do
    request = Session.request_copy_legacy_session(session, source_id, id)
    track(state, id, session, work, request)
  end

  def run(state, _, session, {:task_prompt, _, _, _, _} = work) when is_pid(session),
    do: TaskWorkflow.start_failed(state, work, "A task starts only in a local Agent session.")

  def run(state, _workspace_id, session, work) when is_pid(session),
    do: NoticeWorkflow.publish(state, remote_message(work))

  @doc "Handles a follow-up reply or request monitor without intercepting unrelated messages."
  @spec response(EditorState.t(), term()) :: {:handled, EditorState.t()} | :unrelated
  def response(%EditorState{agent_connection: %{session_follow_ups: follow_ups}} = state, message) do
    Enum.find_value(follow_ups, :unrelated, fn {_token, follow_up} ->
      case :gen_server.check_response(message, follow_up.request) do
        :no_reply -> nil
        reply -> {:handled, settle(state, follow_up, reply)}
      end
    end)
  end

  @doc "Reports a follow-up the session has not answered by its deadline; a later reply still settles it."
  @spec timeout(EditorState.t(), reference()) :: EditorState.t()
  def timeout(%EditorState{agent_connection: %{session_follow_ups: follow_ups}} = state, token) do
    case Map.get(follow_ups, token) do
      %__MODULE__{phase: {:awaiting, _timer}} = follow_up ->
        state
        |> EditorState.track_agent_session_follow_up(%{follow_up | phase: :overdue})
        |> NoticeWorkflow.publish(overdue_message(follow_up.work))

      _settled_or_overdue ->
        state
    end
  end

  @spec track(
          EditorState.t(),
          String.t(),
          pid(),
          pending(),
          :gen_server.request_id()
        ) ::
          EditorState.t()
  defp track(state, workspace_id, session, work, request) do
    token = make_ref()
    timer = Process.send_after(self(), {:agent_session_follow_up_timeout, token}, @timeout_ms)

    EditorState.track_agent_session_follow_up(state, %__MODULE__{
      token: token,
      request: request,
      conversation: workspace_id,
      session: session,
      work: work,
      phase: {:awaiting, timer}
    })
  end

  @spec settle(EditorState.t(), t(), {:reply, term()} | {:error, {term(), term()}}) ::
          EditorState.t()
  defp settle(state, follow_up, reply) do
    cancel_timer(follow_up.phase)
    state = EditorState.finish_agent_session_follow_up(state, follow_up.token)

    case reply do
      {:reply, result} ->
        answered(state, follow_up, result)

      {:error, {_reason, _session}} ->
        exited(state, follow_up)
    end
  end

  @spec exited(EditorState.t(), t()) :: EditorState.t()
  defp exited(state, %__MODULE__{work: {:import, _source_id}}),
    do: AgentSessionSource.imported(state, {:error, :stale_session})

  defp exited(state, %__MODULE__{work: {:task_prompt, _goal, _id, handle, _launch}}),
    do:
      TaskWorkflow.refuse_receipt(
        state,
        handle,
        :failed,
        "The session exited before accepting the task."
      )

  defp exited(state, %__MODULE__{work: work}),
    do: NoticeWorkflow.publish(state, exited_message(work))

  @spec answered(EditorState.t(), t(), term()) :: EditorState.t()
  defp answered(state, %__MODULE__{work: {:import, _source_id}} = follow_up, {:ok, id}) do
    if shown?(state, follow_up),
      do: MingaEditor.Commands.Agent.open_session(state, id),
      else: NoticeWorkflow.publish(state, "Imported conversation saved in Sessions.")
  end

  defp answered(state, %__MODULE__{work: {:import, _source_id}}, {:error, _} = error),
    do: AgentSessionSource.imported(state, error)

  defp answered(state, %__MODULE__{work: {:prompt, _goal, _id}}, :ok), do: state

  defp answered(state, %__MODULE__{work: {:prompt, _goal, _id}}, {:queued, _kind}), do: state
  defp answered(state, %__MODULE__{work: {:task_prompt, _, _, _, _}}, :ok), do: state

  defp answered(state, %__MODULE__{work: {:task_prompt, _, _, _, _}}, {:sent, _target}), do: state

  defp answered(
         state,
         %__MODULE__{work: {:task_prompt, _, _, handle, _}},
         {:error, :task_stopped}
       ),
       do:
         TaskWorkflow.refuse_receipt(
           state,
           handle,
           :stopped,
           "The task was stopped before it started."
         )

  defp answered(
         state,
         %__MODULE__{work: {:task_prompt, _, _, handle, _}, session: session},
         {:error, reason}
       ) do
    message = "did not start: #{prompt_error(reason)}"

    state
    |> TaskWorkflow.refuse_receipt(handle, :failed, message)
    |> TaskWorkflow.observe(session, {:error, message})
  end

  # The task's row says why it did not start, so the drawer never shows a task that is quietly doing nothing.
  defp answered(state, %__MODULE__{work: {:prompt, _goal, _id}} = follow_up, {:error, reason}) do
    message = "did not start: #{prompt_error(reason)}"

    state
    |> MingaEditor.Agent.TaskWorkflow.observe(follow_up.session, {:error, message})
    |> NoticeWorkflow.publish("The new task " <> message)
  end

  defp answered(state, %__MODULE__{work: {:seed, _messages}} = follow_up, :ok),
    do: InlineAsk.show_seeded_session(state, follow_up.session)

  defp answered(state, %__MODULE__{work: {:seed, _messages}} = follow_up, {:error, reason}),
    do: report_in_session(state, follow_up.session, InlineAsk.seed_failure_message(reason))

  # The failure appears in the conversation that asked for the work.
  @spec report_in_session(EditorState.t(), pid(), String.t()) :: EditorState.t()
  defp report_in_session(state, session, message) do
    Minga.Log.warning(:agent, "[Agent] #{message}")
    Session.add_system_message(session, message, :error)
    state
  end

  @spec shown?(EditorState.t(), t()) :: boolean()
  defp shown?(state, %__MODULE__{conversation: id, session: session}) do
    Conversations.focused_id(state) == id and
      match?({:ok, %Conversation{session: ^session}}, Conversations.fetch(state, id))
  end

  @spec overdue_message(pending()) :: String.t()
  defp overdue_message({:import, _source_id}),
    do: "Could not confirm that the legacy conversation was imported."

  defp overdue_message({:seed, _messages}),
    do: "Inline Ask history has not been added to the agent session after 15 seconds."

  defp overdue_message({:prompt, _, _}), do: "The session has not yet answered the new task."

  defp overdue_message({:task_prompt, _, _, _, _}),
    do: "The session has not yet answered the new task."

  @spec remote_message(work() | import_request()) :: String.t()
  defp remote_message({:prompt, _goal, _id}),
    do: "A task starts only in a local Agent session."

  defp remote_message({:seed, _messages}),
    do: "Inline Ask history can be added only to a local Agent session."

  defp remote_message({:import, _source_id}),
    do: "Legacy sessions can be imported only from a local conversation."

  @spec exited_message(work()) :: String.t()

  defp exited_message({:seed, _messages}),
    do: "The agent session stopped before Inline Ask history was added."

  defp exited_message({:prompt, _goal, _id}),
    do: "The agent session stopped before the new task started."

  @spec prompt_error(term()) :: String.t()
  defp prompt_error(reason) when is_binary(reason), do: reason
  defp prompt_error(:credentials_not_configured), do: "no model is set up (SPC a S m picks one)"
  defp prompt_error(:credentials_pending), do: "sign-in has not finished"
  defp prompt_error(:provider_not_ready), do: "the model was still starting"
  defp prompt_error(:project_mismatch), do: "the working folder did not match the launch checkout"
  defp prompt_error(:task_session_busy), do: "the conversation already had an active turn"
  defp prompt_error({:hook_veto, message}), do: message

  defp prompt_error(reason) do
    Minga.Log.warning(:agent, "[Agent] new task prompt refused: #{inspect(reason)}")
    "the session refused the prompt"
  end

  @spec cancel_timer(phase()) :: :ok
  defp cancel_timer({:awaiting, timer}) do
    Process.cancel_timer(timer, async: true, info: false)
    :ok
  end

  defp cancel_timer(:overdue), do: :ok
end
