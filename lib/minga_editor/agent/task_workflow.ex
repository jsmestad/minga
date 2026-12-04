defmodule MingaEditor.Agent.TaskWorkflow do
  @moduledoc """
  Keeps the editor's tasks (`MingaEditor.Agent.Tasks`) in step with the sessions it follows, and answers a task's approval from wherever it is shown.

  The Editor calls `observe/3` for every session event before routing it, so a background task's approval and state are kept even though only the active conversation renders them. Session starts, background subagents, restarts and stops arrive through the other entry points.

  `answer/3` is the one way to answer a task's approval from outside its conversation (the tasks drawer, a notification). The session decides: an approval it already resolved, answered elsewhere, is refused, and the editor then says "Already answered in Minga".

  ## The "needs you" alert

  The editor is the one place that decides to alert you. A task that starts needing you (an approval or a question became pending) while the frontend reports that Minga is in the background asks `MingaAgent.Notifier` to post one alert, and the task keeps its identity. A task that keeps needing you does not alert again. When the task stops needing you, wherever it was answered, the alert is withdrawn, so the macOS notification goes away. A session that stops takes its alert with it: the frontend manager watches the session.

  An `:unknown` foreground counts as the foreground: until the frontend says where it is (and a terminal without focus reporting never says), nothing is posted. A notification that is not sent is the safe side.
  """

  alias MingaAgent.Notifier
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.WorkingFolder
  alias MingaAgent.Session.TaskTurn
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.TaskReceipts
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Frontend
  alias MingaEditor.State.{Conversation, Conversations, Windows}

  @typedoc "How an approval is answered: once, for the session, for the turn, or denied."
  @type decision :: MingaAgent.Session.approval_decision()

  @already_answered "Already answered in Minga"

  @doc "The words shown when an approval was answered somewhere else first."
  @spec already_answered() :: String.t()
  def already_answered, do: @already_answered

  @doc "Applies one session event to its task, and alerts or withdraws the alert when the task starts or stops needing you."
  @spec observe(EditorState.t(), pid(), term()) :: EditorState.t()
  def observe(%EditorState{} = state, session, event) when is_pid(session) do
    before = state.agent_connection.tasks

    state
    |> EditorState.observe_agent_task_event(session, event, task_time(state, event))
    |> alert(before, session)
  end

  @doc "Follows a session the editor started or attached to, named by its goal when known."
  @spec follow(EditorState.t(), pid(), keyword()) :: EditorState.t()
  def follow(%EditorState{} = state, session, opts \\ []) when is_pid(session),
    do: EditorState.follow_agent_task(state, session, task_time(state), opts)

  @doc "Follows a background subagent beneath the task that started it."
  @spec follow_subagent(EditorState.t(), Handle.t()) :: EditorState.t()
  def follow_subagent(%EditorState{} = state, %Handle{} = handle) do
    opts = [session_id: handle.session_id, title: handle.task]
    opts = if handle.parent_pid, do: [{:parent, handle.parent_pid} | opts], else: opts
    follow(state, handle.pid, opts)
  end

  @doc "Admits a named task and its background conversation without changing presentation."
  @spec admit(EditorState.t(), String.t(), keyword()) :: {EditorState.t(), String.t(), String.t()}
  def admit(%EditorState{} = state, goal, opts) when is_binary(goal) do
    id = make_ref()
    {state, seq} = EditorState.start_agent_task(state, id, goal, task_time(state))

    follow_up =
      case Keyword.fetch(opts, :receipt) do
        {:ok, {handle, launch}} -> {:task_prompt, goal, id, handle, launch}
        :error -> {:prompt, goal, id}
      end

    {state, conversation} =
      AgentSession.start_background_conversation(state, Keyword.put(opts, :follow_up, follow_up))

    {state, "t#{seq}", conversation}
  end

  @doc "Checks the launch scope against the editor's current local project, without a fallback root."
  @spec in_launch_scope?(EditorState.t(), WorkingFolder.launch_selection()) :: boolean()
  def in_launch_scope?(state, launch) do
    with {:ok, {:project, checkout}} <- WorkingFolder.validate_launch(launch),
         root when is_binary(root) <- state.workspace.file_tree.project_root,
         {:ok, ^checkout} <- Minga.Project.Root.canonical_path(root) do
      case Conversations.fetch(state, Conversations.focused_id(state)) do
        {:ok, %Conversation{remote_session: nil}} -> true
        {:ok, %Conversation{}} -> false
        :error -> true
      end
    else
      _unavailable -> false
    end
  end

  @doc "Admits an external goal once within this generation's pinned project."
  @spec submit(EditorState.t(), WorkingFolder.launch_selection(), term(), term(), integer()) ::
          {{:ok, TaskReceipts.reply()} | {:error, atom()}, EditorState.t()}
  def submit(state, launch, goal, submission_id, deadline) do
    with :ok <- before_deadline(deadline),
         :ok <- validate_launch_scope(state, launch) do
      case TaskReceipts.submit(state.agent_connection.task_receipts, goal, submission_id) do
        {:new, handle, receipts} ->
          admit_before_deadline(state, goal, {handle, launch}, receipts, deadline)

        {:existing, handle} ->
          {read(state, handle), state}

        {:error, _reason} = error ->
          {error, state}
      end
    else
      {:error, _reason} = error -> {error, state}
    end
  end

  @spec validate_launch_scope(EditorState.t(), WorkingFolder.launch_selection()) ::
          :ok | {:error, :project_mismatch}
  defp validate_launch_scope(state, launch) do
    if in_launch_scope?(state, launch), do: :ok, else: {:error, :project_mismatch}
  end

  @spec admit_before_deadline(
          EditorState.t(),
          String.t(),
          {TaskReceipts.handle(), WorkingFolder.launch_selection()},
          TaskReceipts.t(),
          integer()
        ) :: {{:ok, TaskReceipts.reply()} | {:error, :submission_expired}, EditorState.t()}
  defp admit_before_deadline(state, goal, {handle, _launch} = receipt, receipts, deadline) do
    case before_deadline(deadline) do
      :ok ->
        {state, _row, _conversation} =
          state
          |> install_receipts(receipts)
          |> admit(goal, receipt: receipt)

        {{:ok, %{handle: handle, state: :starting}}, state}

      {:error, :submission_expired} = error ->
        {error, state}
    end
  end

  @spec before_deadline(integer()) :: :ok | {:error, :submission_expired}
  defp before_deadline(deadline) do
    if System.monotonic_time(:millisecond) < deadline,
      do: :ok,
      else: {:error, :submission_expired}
  end

  @spec reserve_live(EditorState.t(), String.t(), term()) ::
          {:ok, EditorState.t()} | {:error, :live_capacity}
  def reserve_live(state, id, {:task_prompt, _, _, _, _}) do
    case TaskReceipts.reserve_live(state.agent_connection.task_receipts, id) do
      {:ok, receipts} -> {:ok, install_receipts(state, receipts)}
      :already_reserved -> {:ok, state}
      {:error, :live_capacity} = error -> error
    end
  end

  def reserve_live(state, _id, _ordinary), do: {:ok, state}

  @spec live_token(EditorState.t(), String.t()) :: reference() | nil
  def live_token(state, id), do: Map.get(state.agent_connection.task_receipts.live, id)

  @spec release_live(EditorState.t(), String.t(), reference() | nil) :: EditorState.t()
  def release_live(state, _id, nil), do: state

  def release_live(state, id, token) do
    install_receipts(
      state,
      TaskReceipts.release_live(state.agent_connection.task_receipts, id, token)
    )
  end

  @doc "Retires a definitely refused external start only if it never acquired a presentation or draft."
  @spec retire_refused_start(EditorState.t(), String.t()) :: EditorState.t()
  def retire_refused_start(state, id) do
    case live_token(state, id) do
      nil ->
        state

      token ->
        if untouched_start?(state, id) do
          state
          |> Conversations.close(id)
          |> release_live(id, token)
        else
          state
        end
    end
  end

  @spec untouched_start?(EditorState.t(), String.t()) :: boolean()
  defp untouched_start?(state, id) do
    case Conversations.fetch(state, id) do
      :error ->
        true

      {:ok,
       %Conversation{
         session: nil,
         remote_session: nil,
         ui: %UIState{draft_save: nil, panel: %{prompt_buffer: nil, pasted_blocks: []}}
       }} ->
        state.last_conversation != id and
          is_nil(Windows.find_conversation(state.workspace.windows, id))

      {:ok, _retained} ->
        false
    end
  end

  @doc "Returns an exact submitted-turn receipt, consulting Tasks only for live attention."
  @spec read(EditorState.t(), term()) ::
          {:ok, TaskReceipts.reply()} | {:error, :unknown_or_expired}
  def read(state, handle) do
    with {:ok, record} <- TaskReceipts.fetch(state.agent_connection.task_receipts, handle) do
      result = receipt_result(record, state.agent_connection.tasks)
      {:ok, Map.put(result, :handle, handle)}
    end
  end

  @spec receipt_result(TaskReceipts.receipt(), Tasks.t()) :: map()
  defp receipt_result(%{terminal: {:done, text, tools, checks, truncated}}, _tasks) do
    %{
      state: :done,
      result: text,
      observed_tools: tools,
      observed_checks: checks,
      truncated: truncated
    }
  end

  defp receipt_result(%{terminal: {status, text, truncated}}, _tasks),
    do: %{state: status, reason: text, truncated: truncated}

  defp receipt_result(%{request: nil}, _tasks), do: %{state: :starting}

  defp receipt_result(%{session: session}, tasks) do
    %{state: if(Tasks.needs_you?(tasks, session), do: :needs_you, else: :working)}
  end

  @spec watch_receipt(EditorState.t(), TaskReceipts.handle(), pid()) ::
          {:ok, EditorState.t()} | :stale
  def watch_receipt(state, handle, session) do
    with {:ok, receipts} <-
           TaskReceipts.watch(state.agent_connection.task_receipts, handle, session),
         do: {:ok, install_receipts(state, receipts)}
  end

  @spec accept_receipt(EditorState.t(), TaskReceipts.handle(), pid(), String.t()) ::
          EditorState.t()
  def accept_receipt(state, handle, session, request),
    do:
      install_receipts(
        state,
        TaskReceipts.accepted(state.agent_connection.task_receipts, handle, session, request)
      )

  @spec settle_receipt(
          EditorState.t(),
          TaskReceipts.handle(),
          pid(),
          String.t(),
          TaskTurn.result()
        ) ::
          EditorState.t()
  def settle_receipt(state, handle, session, request, result),
    do:
      install_receipts(
        state,
        TaskReceipts.completed(
          state.agent_connection.task_receipts,
          handle,
          session,
          request,
          result
        )
      )

  @spec refuse_receipt(EditorState.t(), TaskReceipts.handle(), :failed | :stopped, String.t()) ::
          EditorState.t()
  def refuse_receipt(state, handle, status, message),
    do:
      install_receipts(
        state,
        TaskReceipts.refused(state.agent_connection.task_receipts, handle, status, message)
      )

  @spec receipt_down(EditorState.t(), term()) :: {:handled, EditorState.t()} | :unrelated
  def receipt_down(state, {:DOWN, ref, :process, session, reason}) do
    case TaskReceipts.down(state.agent_connection.task_receipts, ref, session, reason) do
      {:ok, receipts} -> {:handled, install_receipts(state, receipts)}
      :unrelated -> :unrelated
    end
  end

  def receipt_down(_state, _message), do: :unrelated

  @spec install_receipts(EditorState.t(), TaskReceipts.t()) :: EditorState.t()
  defp install_receipts(state, receipts),
    do: EditorState.put_task_receipts(state, receipts)

  @doc "Turns a starting task into the task of the session that bound for it."
  @spec bound(EditorState.t(), reference(), pid()) :: EditorState.t()
  def bound(%EditorState{} = state, id, session) when is_pid(session),
    do: EditorState.bind_agent_task(state, id, session, task_time(state))

  @doc "Shows that a drawer-started task could not start, for a start whose follow-up was that task's goal."
  @spec start_failed(EditorState.t(), term(), String.t()) :: EditorState.t()
  def start_failed(%EditorState{} = state, {:prompt, _goal, id}, message) when is_reference(id),
    do: EditorState.fail_agent_task_start(state, id, message)

  def start_failed(%EditorState{} = state, {:task_prompt, _goal, id, handle, _launch}, message) do
    state
    |> EditorState.fail_agent_task_start(id, message)
    |> refuse_receipt(handle, :failed, message)
  end

  def start_failed(%EditorState{} = state, _follow_up, _message), do: state

  @doc "Carries a task over to the session that replaced its crashed one."
  @spec restarted(EditorState.t(), pid(), pid()) :: EditorState.t()
  def restarted(%EditorState{} = state, old, new) when is_pid(old) and is_pid(new),
    do: EditorState.replace_agent_task_session(state, old, new, task_time(state))

  @doc "Stops following a session that ended or was detached, withdrawing its alert first: a detached session lives on."
  @spec stopped(EditorState.t(), pid()) :: EditorState.t()
  def stopped(%EditorState{} = state, session) when is_pid(session) do
    state
    |> withdraw_alert(session)
    |> EditorState.forget_agent_task(session)
  end

  @doc "Stops following every task on a remote node that disconnected."
  @spec node_disconnected(EditorState.t(), node()) :: EditorState.t()
  def node_disconnected(%EditorState{} = state, node) when is_atom(node),
    do: EditorState.forget_agent_node_tasks(state, node)

  @doc """
  Answers the approval task `session` is waiting on.

  The session resolves the exact request the task showed. When it is no longer pending, because it was answered in the conversation, the drawer or a notification, the task's copy is cleared and the echo area says "Already answered in Minga".
  """
  @spec answer(EditorState.t(), pid(), decision()) :: EditorState.t()
  def answer(%EditorState{} = state, session, decision) when is_pid(session) do
    case Tasks.approval(state.agent_connection.tasks, session) do
      %PendingApproval{approval: %PublicApproval{target: target}} ->
        state
        |> AgentSession.respond_to_approval_pid(session, target, decision)
        |> answered(state, session, target)

      nil ->
        NoticeWorkflow.publish(state, @already_answered)
    end
  end

  @doc "Answers only the exact pending request captured by a task menu."
  @spec answer_presented(EditorState.t(), pid(), MingaAgent.ToolApproval.Target.t(), decision()) ::
          EditorState.t()
  def answer_presented(%EditorState{} = state, session, target, decision) do
    case Tasks.approval(state.agent_connection.tasks, session) do
      %PendingApproval{approval: %PublicApproval{target: ^target}} ->
        state
        |> AgentSession.respond_to_approval_pid(session, target, decision)
        |> answered(state, session, target)

      _changed ->
        NoticeWorkflow.publish(state, @already_answered)
    end
  end

  @spec answered(
          :ok | {:error, term()},
          EditorState.t(),
          pid(),
          MingaAgent.ToolApproval.Target.t()
        ) ::
          EditorState.t()
  defp answered(:ok, state, session, target), do: resolved(state, session, target)

  defp answered({:error, reason}, state, session, target)
       when reason in [:no_pending_approval, :approval_not_found] do
    state
    |> resolved(session, target)
    |> NoticeWorkflow.publish(@already_answered)
  end

  defp answered({:error, reason}, state, _session, _target) do
    Minga.Log.warning(:agent, "[Agent] task approval answer failed: #{inspect(reason)}")
    NoticeWorkflow.publish(state, "Could not answer the approval: #{inspect(reason)}")
  end

  @doc """
  Clears an approval its session resolved, answered here or said to be gone, from the task and the conversation, and withdraws the task's alert.

  The task's copy and the conversation's copy are cleared together, so neither shows a request the session resolved.
  """
  @spec resolved(EditorState.t(), pid(), MingaAgent.ToolApproval.Target.t()) :: EditorState.t()
  def resolved(%EditorState{} = state, session, target) when is_pid(session) do
    before = state.agent_connection.tasks

    state
    |> EditorState.resolve_agent_task_approval(session, target)
    |> TraditionalWorkflow.resolve_agent_approval(target, session)
    |> alert(before, session)
  end

  @spec alert(EditorState.t(), Tasks.t(), pid()) :: EditorState.t()
  defp alert(state, before, session) do
    case Tasks.attention(before, state.agent_connection.tasks, session) do
      :started -> post_alert(state, session, Frontend.foreground(state.frontend))
      :ended -> withdraw_alert(state, session)
      :unchanged -> state
    end
  end

  @spec post_alert(EditorState.t(), pid(), Frontend.foreground_status()) :: EditorState.t()
  defp post_alert(state, session, :background) do
    id = :crypto.strong_rand_bytes(16)

    case Notifier.needs_you(session, id, notifier_opts(state)) do
      :posted -> EditorState.post_agent_task_alert(state, session, id)
      :off -> state
    end
  end

  # You are looking at Minga, or Minga cannot tell.
  defp post_alert(state, _session, foreground) when foreground in [:foreground, :unknown],
    do: state

  @spec withdraw_alert(EditorState.t(), pid()) :: EditorState.t()
  defp withdraw_alert(state, session) do
    case Tasks.posted_alert(state.agent_connection.tasks, session) do
      nil ->
        state

      id ->
        :ok = Notifier.withdraw(session, id, notifier_opts(state))
        EditorState.withdraw_agent_task_alert(state, session)
    end
  end

  @spec notifier_opts(EditorState.t()) :: [Notifier.opt()]
  defp notifier_opts(state) do
    [
      frontend:
        if(MingaEditor.Frontend.gui?(state.frontend.capabilities), do: :native, else: :terminal),
      options: state.interaction.options_server,
      registry: state.extension_surfaces.events_registry
    ]
  end

  @doc "Samples the editor's task clock for an observation or a current elapsed-time read."
  @spec task_time(EditorState.t(), term()) :: integer()
  def task_time(state, sample \\ :current)

  def task_time(%EditorState{agent_connection: %{task_clock: nil}}, _sample),
    do: System.os_time(:millisecond)

  def task_time(%EditorState{agent_connection: %{task_clock: clock}}, sample),
    do: clock.(sample)
end
