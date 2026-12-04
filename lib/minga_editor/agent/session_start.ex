defmodule MingaEditor.Agent.SessionStart do
  @moduledoc """
  A local Agent session start that the Editor requested and has not finished.

  The Editor never waits for a session to start. It sends one `:gen_server.send_request/2` to `MingaAgent.SessionManager` and keeps this record until the reply arrives. The request names the Editor's subscriber (Ingest, or the Editor when Ingest is down) as an initial subscriber, so the session attaches it inside `init/1` and no subscribe call waits behind provider start or SessionStart hooks.

  The session's first event through that subscriber is `{:session_start_attached, token}`. It is ordered ahead of every other event from the session, so the Editor binds the session at the earlier of that event and the manager's reply, and never drops an event from a session it has not bound yet. The starting tab stays in the `:starting` chat state until the session's connection reports a running provider.

  The manager's error reply, the manager's exit, or the start deadline marks the starting tab failed and keeps its draft. A start that succeeds after its deadline is stopped when its reply arrives. These functions return the next state; the Editor schedules the render.
  """

  alias MingaAgent.ProjectView
  alias MingaAgent.SessionManager
  alias MingaEditor.Agent.SessionFollowUp
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.StartRequest
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}

  @timeout_ms 15_000

  @typedoc "Work that needs the started session, run once it is bound to its workspace."
  @type follow_up :: nil | SessionFollowUp.work()

  @typedoc """
  `{:awaiting, timer}` until the session binds or fails; `{:bound, pid}` after the attach event bound it ahead of the reply; `:abandoned` after the deadline marked the tab failed.
  `:retiring` holds the ownership of an abandoned external start until the manager has removed its late session.
  """
  @type phase :: {:awaiting, reference()} | {:bound, pid()} | :abandoned | :retiring

  @type t :: %__MODULE__{
          token: reference(),
          request: :gen_server.request_id(),
          workspace: String.t(),
          project_view: ProjectView.t() | nil,
          created_project_view?: boolean(),
          start_request: StartRequest.t(),
          phase: phase(),
          folder_notice: String.t() | nil
        }

  @enforce_keys [
    :token,
    :request,
    :workspace,
    :project_view,
    :created_project_view?,
    :start_request,
    :phase
  ]
  defstruct @enforce_keys ++ [:folder_notice]

  @doc """
  Sends the start request for the agent workspace `workspace_id` and returns at once.

  `session_opts` are the Session start options. The project view travels with the request so the session never needs a second call to learn it. `start_request` is kept so a failed start can offer to run again unchanged; its follow-up runs only once the session binds.
  """
  @spec request(
          EditorState.t(),
          String.t(),
          keyword(),
          {ProjectView.t() | nil, boolean()},
          StartRequest.t()
        ) :: EditorState.t()
  def request(
        state,
        workspace_id,
        session_opts,
        {project_view, created?},
        %StartRequest{} = start_request
      ) do
    token = make_ref()

    opts =
      session_opts
      |> Keyword.put(:subscribers, [{subscriber(state), [questions?: true]}])
      |> Keyword.put(:start_token, token)

    request = SessionManager.request_start_session(state.agent_connection.session_manager, opts)
    timer = Process.send_after(self(), {:agent_session_start_timeout, token}, @timeout_ms)

    EditorState.track_agent_session_start(state, %__MODULE__{
      token: token,
      request: request,
      workspace: workspace_id,
      project_view: project_view,
      created_project_view?: created?,
      start_request: start_request,
      phase: {:awaiting, timer},
      folder_notice: folder_notice(session_opts, start_request)
    })
  end

  @doc "Tells whether `workspace_id` already has a start in flight, so a second open does not start another session."
  @spec pending?(EditorState.t(), String.t() | nil) :: boolean()
  def pending?(%EditorState{agent_connection: %{session_starts: starts}}, workspace_id) do
    Enum.any?(starts, fn {_token, start} ->
      start.workspace == workspace_id and
        (match?({:awaiting, _timer}, start.phase) or
           (start.phase in [:abandoned, :retiring] and managed_task_view?(start)))
    end)
  end

  @doc "Finishes a stopped managed conversation, including an external start retired after its deadline."
  @spec task_view_released(EditorState.t(), String.t(), reference()) :: EditorState.t()
  def task_view_released(state, id, slot) do
    if TaskWorkflow.live_token(state, id) == slot do
      release_task_view(state, id, slot)
    else
      state
    end
  end

  @spec release_task_view(EditorState.t(), String.t(), reference()) :: EditorState.t()
  defp release_task_view(state, id, slot) do
    case Enum.find(state.agent_connection.session_starts, fn {_token, start} ->
           start.workspace == id and start.phase == :retiring
         end) do
      {token, _start} ->
        state
        |> EditorState.finish_agent_session_start(token)
        |> TaskWorkflow.retire_refused_start(id)

      nil ->
        TaskWorkflow.release_live(state, id, slot)
    end
  end

  @doc "Binds the session named by the first event in its ordered stream."
  @spec attached(EditorState.t(), pid(), reference()) :: EditorState.t()
  def attached(%EditorState{agent_connection: %{session_starts: starts}} = state, session, token)
      when is_pid(session) do
    case Map.get(starts, token) do
      %__MODULE__{phase: {:awaiting, timer}} = start ->
        cancel_timer(timer)

        state
        |> EditorState.track_agent_session_start(%{start | phase: {:bound, session}})
        |> bind(start, session)

      _settled ->
        state
    end
  end

  @doc "Handles a start reply or request monitor without intercepting unrelated messages."
  @spec response(EditorState.t(), term()) :: {:handled, EditorState.t()} | :unrelated
  def response(%EditorState{agent_connection: %{session_starts: starts}} = state, message) do
    Enum.find_value(starts, :unrelated, fn {_token, start} ->
      case :gen_server.check_response(message, start.request) do
        :no_reply -> nil
        reply -> {:handled, settle(state, start, reply)}
      end
    end)
  end

  @doc "Shows a failure in the starting tab once the start deadline passes."
  @spec timeout(EditorState.t(), reference()) :: EditorState.t()
  def timeout(%EditorState{agent_connection: %{session_starts: starts}} = state, token) do
    case Map.get(starts, token) do
      %__MODULE__{phase: {:awaiting, _timer}} = start ->
        state
        |> EditorState.track_agent_session_start(%{start | phase: :abandoned})
        |> fail(start, StartFailure.timed_out(start.start_request), :timeout)

      _settled ->
        state
    end
  end

  @spec settle(EditorState.t(), t(), term()) :: EditorState.t()
  defp settle(state, %__MODULE__{phase: {:awaiting, timer}} = start, reply) do
    cancel_timer(timer)
    state = EditorState.finish_agent_session_start(state, start.token)

    case reply do
      {:reply, {:ok, _session_id, session}} ->
        bind(state, start, session)

      {:reply, {:error, reason}} ->
        refused_start(state, start, reason)

      {:error, {:noproc, _manager}} ->
        refused_start(state, start, :noproc)

      {:error, {reason, _manager}} ->
        session_error(state, start, reason)
    end
  end

  defp settle(state, %__MODULE__{phase: :abandoned} = start, {:reply, {:ok, _id, session}}) do
    stop_orphan(state, session)

    if managed_task_view?(start),
      do: EditorState.track_agent_session_start(state, %{start | phase: :retiring}),
      else: EditorState.finish_agent_session_start(state, start.token)
  end

  defp settle(state, %__MODULE__{phase: :abandoned} = start, {:error, {:noproc, _manager}}),
    do: settle(state, start, {:reply, {:error, :noproc}})

  defp settle(state, %__MODULE__{phase: :abandoned} = start, {:reply, {:error, _reason}}) do
    state
    |> EditorState.finish_agent_session_start(start.token)
    |> retire_unstarted(start)
  end

  defp settle(state, %__MODULE__{} = start, _reply),
    do: EditorState.finish_agent_session_start(state, start.token)

  @spec refused_start(EditorState.t(), t(), term()) :: EditorState.t()
  defp refused_start(state, start, reason) do
    state
    |> session_error(start, reason)
    |> retire_unstarted(start)
  end

  @spec retire_unstarted(EditorState.t(), t()) :: EditorState.t()
  defp retire_unstarted(state, %__MODULE__{workspace: id} = start) do
    if managed_task_view?(start) do
      close_project_view(start)
      TaskWorkflow.retire_refused_start(state, id)
    else
      state
    end
  end

  @spec bind(EditorState.t(), t(), pid()) :: EditorState.t()
  defp bind(state, %__MODULE__{workspace: id} = start, session) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{remote_session: nil}} ->
        post_folder_notice(session, start.folder_notice)

        state
        |> Conversations.update(id, &Conversation.attach(&1, session))
        |> MingaEditor.Agent.TaskWorkflow.follow(session, session_id: id)
        |> install_conversation_cache(id, session)
        |> run_follow_up(start, session)

      _gone_or_remote ->
        unless managed_task_view?(start), do: close_project_view(start)
        stop_orphan(state, session)

        MingaEditor.Agent.TaskWorkflow.start_failed(
          state,
          start.start_request.follow_up,
          "The conversation no longer accepts this task."
        )
    end
  end

  # A new conversation outside a detected project says once where Minga works, or that it has no folder.
  # A restored conversation already carries the line from the start that created it.
  @spec folder_notice(keyword(), StartRequest.t()) :: String.t() | nil
  defp folder_notice(_session_opts, %StartRequest{follow_up: {:restore, _, _, _, _}}), do: nil

  defp folder_notice(session_opts, %StartRequest{}) do
    case get_in(session_opts, [:provider_opts, :working_folder]) do
      nil -> nil
      working_folder -> MingaAgent.WorkingFolder.notice(working_folder)
    end
  end

  @spec post_folder_notice(pid(), String.t() | nil) :: :ok
  defp post_folder_notice(_session, nil), do: :ok
  defp post_folder_notice(session, line), do: MingaAgent.Session.add_system_message(session, line)

  @spec install_conversation_cache(EditorState.t(), String.t(), pid()) :: EditorState.t()
  defp install_conversation_cache(%EditorState{last_conversation: id} = state, id, session) do
    agent =
      state.shell_runtime.state
      |> TraditionalState.agent()
      |> AgentState.apply_session_snapshot(session, :idle, nil, nil, nil)

    Workflow.install_agent_state(state, agent)
  end

  defp install_conversation_cache(state, _id, _session), do: state

  @spec run_follow_up(EditorState.t(), t(), pid()) :: EditorState.t()
  defp run_follow_up(
         state,
         %__MODULE__{start_request: %StartRequest{follow_up: follow_up}} = start,
         session
       ),
       do: SessionFollowUp.run(state, start.workspace, session, follow_up)

  # The raw reason is logged here; the tab shows only the failure's plain sentence.
  @spec session_error(EditorState.t(), t(), term()) :: EditorState.t()
  defp session_error(state, start, :launch_folder_changed) do
    fail(
      state,
      start,
      StartFailure.launch_folder_changed(start.start_request),
      :launch_folder_changed
    )
  end

  defp session_error(state, start, reason),
    do: fail(state, start, StartFailure.session_error(reason, start.start_request), reason)

  @spec fail(EditorState.t(), t(), StartFailure.t(), term()) :: EditorState.t()
  defp fail(state, start, %StartFailure{} = failure, reason) do
    Minga.Log.error(:agent, "[Agent] #{failure.message} (#{inspect(reason)})")
    unless managed_task_view?(start), do: close_project_view(start)

    state =
      MingaEditor.Agent.TaskWorkflow.start_failed(
        state,
        start.start_request.follow_up,
        failure.headline
      )

    install_failure(state, start.workspace, failure)
  end

  @spec install_failure(EditorState.t(), String.t(), StartFailure.t()) ::
          EditorState.t()
  defp install_failure(state, id, failure) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{ui: ui}} ->
        ui = UIState.fail_start(ui, failure)

        if state.last_conversation == id,
          do: Workflow.install_agent_ui(state, ui),
          else: Conversations.put_ui(state, id, ui)

      :error ->
        state
    end
  end

  @spec subscriber(EditorState.t()) :: pid()
  defp subscriber(%EditorState{agent_connection: %{agent_ingest: ingest}}) when is_pid(ingest),
    do: ingest

  defp subscriber(%EditorState{}), do: self()

  @spec close_project_view(t()) :: :ok | {:error, term()}
  defp close_project_view(%__MODULE__{
         project_view: %ProjectView{} = view,
         created_project_view?: true
       }),
       do: ProjectView.close(view)

  defp close_project_view(%__MODULE__{}), do: :ok

  @spec managed_task_view?(t()) :: boolean()
  defp managed_task_view?(%__MODULE__{start_request: %StartRequest{follow_up: work}}),
    do: match?({:task_prompt, _, _, _, _}, work)

  # A session nobody displays is stopped off the Editor; the manager may be
  # busy starting another session.
  @spec stop_orphan(EditorState.t(), pid()) :: :ok
  defp stop_orphan(%{agent_connection: %{session_manager: manager}}, session) do
    Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
      SessionManager.stop_session_by_pid(manager, session)
    end)

    :ok
  catch
    :exit, _ -> :ok
  end

  @spec cancel_timer(reference()) :: :ok
  defp cancel_timer(timer) do
    Process.cancel_timer(timer, async: true, info: false)
    :ok
  end
end
