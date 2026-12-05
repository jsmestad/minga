defmodule MingaEditor.Agent.ConversationRestore do
  @moduledoc "Reattaches saved local or remote conversations outside the Editor mailbox."

  @behaviour MingaEditor.Effect

  alias Minga.Distribution.ConnectionManager
  alias Minga.Project.Root
  alias MingaAgent.{ModelCatalog, Session, SessionManager, SessionStore, WorkingFolder}
  alias MingaEditor.Agent.{ConversationWorkflow, UIState}
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.Remote.{EventReplay, SessionClient}
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations, Remote, Windows}
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.Window

  @type reference_key :: {String.t(), String.t() | nil}
  @type context :: %{
          manager: GenServer.server(),
          editor: pid(),
          subscriber: pid(),
          drivers: %{String.t() => Attachment.t() | nil},
          attach_request: MingaEditor.State.Remote.attach_request() | nil,
          withdrawing: Remote.withdrawals(),
          opts: keyword()
        }
  @type replay :: %{
          messages: [MingaAgent.Message.t()],
          snapshot: MingaAgent.Session.editor_snapshot(),
          events: [MingaAgent.EventLog.EventRecord.t()],
          latest_event_id: non_neg_integer()
        }
  @type attachment ::
          {Conversation.t(), {:local, String.t() | nil} | replay()}
  @type t :: %__MODULE__{
          context: context(),
          key: reference_key(),
          origin: {Window.id(), Window.Content.t()} | nil,
          last_seen: non_neg_integer(),
          tool_call: String.t() | nil,
          source: MingaEditor.Agent.ProvenanceJump.origin() | nil,
          remote_offer: {pid(), String.t()} | nil
        }
  @enforce_keys [:context, :key, :origin]
  @derive {Inspect, except: [:remote_offer]}
  defstruct [:context, :key, :origin, :tool_call, :source, :remote_offer, last_seen: 0]

  @spec context(State.t()) :: context()
  def context(state) do
    connection = state.agent_connection
    folder = WorkingFolder.at(state.workspace.file_tree.project_root)

    provider_opts =
      Keyword.merge(connection.agent_provider_opts,
        working_folder: folder,
        project_root: WorkingFolder.root(folder)
      )

    opts = [provider_opts: provider_opts, session_start_hook_enabled?: false]

    opts =
      if connection.agent_provider_module,
        do: Keyword.put(opts, :provider, connection.agent_provider_module),
        else: opts

    %{
      manager: connection.session_manager,
      editor: self(),
      subscriber: connection.agent_ingest || self(),
      drivers: Map.new(state.conversations, fn {id, entry} -> {id, entry.remote_driver} end),
      opts: opts,
      withdrawing: state.remote.withdrawing,
      attach_request: nil
    }
  end

  @spec schedule(
          State.t(),
          reference_key(),
          String.t() | nil,
          MingaEditor.Agent.ProvenanceJump.origin() | nil
        ) :: State.t()
  def schedule(%State{effect_scheduler: nil} = state, _key, _call, _source),
    do: ConversationWorkflow.unavailable(state)

  def schedule(%State{} = state, key, call, source) do
    schedule_open(state, %__MODULE__{
      context: context(state),
      key: key,
      origin: origin(state),
      tool_call: call,
      source: source
    })
  end

  @doc "Opens the exact offered remote registration without blocking the editor."
  @spec schedule_remote(State.t(), reference_key(), pid(), String.t(), non_neg_integer()) ::
          State.t()
  def schedule_remote(%State{effect_scheduler: nil} = state, _key, _pid, _token, _cursor),
    do: ConversationWorkflow.unavailable(state)

  def schedule_remote(%State{} = state, key, pid, token, cursor) do
    schedule_open(state, %__MODULE__{
      context: context(state),
      key: key,
      origin: origin(state),
      last_seen: cursor,
      remote_offer: {pid, token}
    })
  end

  @spec origin(State.t()) :: {Window.id(), Window.Content.t()} | nil
  defp origin(state) do
    case Windows.active_struct(state.workspace.windows) do
      %Window{id: id, content: content} -> {id, content}
      nil -> nil
    end
  end

  @spec schedule_open(State.t(), t()) :: State.t()
  defp schedule_open(state, %__MODULE__{origin: nil}), do: ConversationWorkflow.unavailable(state)

  defp schedule_open(state, %__MODULE__{key: {_id, nil}} = effect),
    do: admit_open(state, effect, nil)

  defp schedule_open(state, effect) do
    intent = %{
      key: effect.key,
      expected_session: offered_session(effect.remote_offer),
      origin: effect.origin,
      tool_call: effect.tool_call,
      source: effect.source
    }

    case Remote.join_open(state.remote, intent) do
      {:ok, remote} -> %{state | remote: remote}
      :different -> admit_open(state, effect, intent)
    end
  end

  @spec offered_session({pid(), String.t()} | nil) :: pid() | nil
  defp offered_session({session, _token}), do: session
  defp offered_session(nil), do: nil

  @spec admit_open(State.t(), t(), Remote.open_intent() | nil) :: State.t()
  defp admit_open(state, effect, intent) do
    remote = Remote.withdraw_open(state.remote)
    state = %{state | remote: remote}

    case intent do
      nil ->
        schedule_request(state, effect, :open_conversation, nil)

      %{key: key, expected_session: expected} ->
        state = cancel_attach(Remote.pending_request(state.remote, :open_conversation), state)

        if Remote.blocked?(remote, key, expected) and
             is_nil(Remote.recovery_fence(remote.withdrawing, key, expected)) do
          ConversationWorkflow.unavailable(state)
        else
          schedule_request(state, effect, {:open_remote_conversation, key}, intent)
        end
    end
  end

  @spec schedule_request(State.t(), t(), Request.resource(), Remote.open_intent() | nil) ::
          State.t()
  defp schedule_request(state, effect, resource, intent) do
    request = Request.new(effect, resource, Policy.latest_wins())

    case SessionClient.schedule_attachment(state, request, :context) do
      {:ok, state} when is_nil(intent) ->
        state

      {:ok, state} ->
        %{state | remote: Remote.put_open(state.remote, {resource, request.id}, intent)}

      {:error, _reason} ->
        ConversationWorkflow.unavailable(state)
    end
  end

  @doc "Cancels foreground navigation without killing an in-flight broker call."
  @spec cancel_open(State.t()) :: {:ok, State.t()} | :none
  def cancel_open(%State{remote: %{pending_open: nil}}), do: :none

  def cancel_open(%State{} = state),
    do: {:ok, %{state | remote: Remote.withdraw_open(state.remote)}}

  @doc "Cancels this session's pending open and catch-up after its driver detached."
  @spec cancel_remote(State.t(), Remote.attachment_key()) :: State.t()
  def cancel_remote(state, key) do
    state =
      if Remote.open_request(state.remote, key),
        do: %{state | remote: Remote.withdraw_open(state.remote)},
        else: state

    cancel_attach(Remote.pending_request(state.remote, {:refresh_conversation, key}), state)
  end

  @spec cancel_attach(Remote.attach_request() | nil, State.t()) :: State.t()
  defp cancel_attach(nil, state), do: state

  defp cancel_attach({_lane, ref} = key, state) do
    MingaEditor.EffectScheduler.cancel(state.effect_scheduler, ref)
    {remote, staged} = Remote.finish_attach(state.remote, key)
    for {_server, _id, _session, endpoint} <- staged, do: Attachment.retire(endpoint)
    %{state | remote: remote}
  end

  @doc "Refreshes an attached conversation from its last applied remote event without moving focus."
  @spec refresh(State.t(), RemoteSession.t()) :: State.t()
  def refresh(%State{effect_scheduler: nil} = state, %RemoteSession{}), do: state

  def refresh(%State{} = state, %RemoteSession{} = remote) do
    key = {remote.session_id, remote.server_name}

    effect = %__MODULE__{
      context: context(state),
      origin: nil,
      key: key,
      last_seen: remote.last_seen_event_id
    }

    request = Request.new(effect, {:refresh_conversation, key}, Policy.latest_wins())

    case SessionClient.schedule_attachment(state, request, :context) do
      {:ok, scheduled} -> scheduled
      {:error, _reason} -> state
    end
  end

  @impl true
  @spec run(t()) :: {:ok, attachment()} | {:error, term()}
  def run(%__MODULE__{
        context: context,
        key: {id, server},
        last_seen: cursor,
        remote_offer: {session, token}
      }),
      do: acquire_remote(context, id, server, session, token, cursor)

  def run(%__MODULE__{context: context, key: key, last_seen: cursor}),
    do: acquire(context, key, cursor)

  @spec acquire(context(), reference_key(), non_neg_integer()) ::
          {:ok, attachment()} | {:error, term()}
  def acquire(context, key, last_seen \\ 0)

  def acquire(context, {id, nil}, _last_seen) do
    with {:ok, session} <- local_session(context, id),
         # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
         :ok <- Session.subscribe(session, context.subscriber, questions?: true) do
      # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
      root = canonical_source_root(Session.source_project_root(session))

      # minga:allow-blocking — acquisition runs in the conversation or startup recovery effect worker
      title = Session.metadata(session).title
      {:ok, {Conversation.in_project(entry(id, session), root), {:local, title}}}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  def acquire(context, {id, server}, last_seen) do
    with {:ok, remote_node} <- ConnectionManager.node_for_server(server),
         {:ok, session} <- SessionClient.session_pid(remote_node, id) do
      acquire_remote(context, id, server, session, nil, last_seen)
    end
  end

  @spec canonical_source_root(String.t() | nil) :: String.t() | nil
  defp canonical_source_root(nil), do: nil

  defp canonical_source_root(root) do
    case Root.canonical_path(root) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> nil
    end
  end

  @spec acquire_remote(
          context(),
          String.t(),
          String.t(),
          pid(),
          String.t() | nil,
          non_neg_integer()
        ) ::
          {:ok, attachment()} | {:error, term()}
  defp acquire_remote(context, id, server, session, token, cursor) do
    request =
      if key = Map.get(context, :attach_request) do
        fenced = Remote.recovery_fence(context.withdrawing, {id, server}, session)
        {server, key, fenced}
      end

    with {:ok, driver, result} <-
           SessionClient.attach_editor(
             context.editor,
             id,
             session,
             token,
             cursor,
             get_in(context, [:drivers, id]),
             request
           ) do
      {entry, result} = remote_attachment(id, server, session, cursor, result)
      {:ok, {Conversation.set_remote_driver(entry, driver), result}}
    end
  end

  @spec remote_attachment(
          String.t(),
          String.t(),
          pid(),
          non_neg_integer(),
          MingaAgent.RemoteAPI.attach_result()
        ) :: attachment()
  def remote_attachment(
        id,
        server,
        session,
        cursor,
        %{events: events, latest_event_id: latest} = result
      ) do
    applied = if events == [], do: max(cursor, latest), else: cursor
    remote = RemoteSession.new(server, id, :connected, applied)

    {Conversation.set_remote_session(entry(id, session), remote),
     Map.take(result, [:messages, :snapshot, :events, :latest_event_id])}
  end

  @spec entry(String.t(), pid()) :: Conversation.t()
  defp entry(id, session),
    do: id |> Conversation.new(UIState.toggle(UIState.new())) |> Conversation.attach(session)

  @spec local_session(context(), String.t()) :: {:ok, pid()} | {:error, term()}
  defp local_session(context, id) do
    case SessionManager.get_session(context.manager, id) do
      {:ok, session} -> {:ok, session}
      {:error, :not_found} -> load_local_session(context, id)
    end
  end

  @spec load_local_session(context(), String.t()) :: {:ok, pid()} | {:error, term()}
  defp load_local_session(context, id) do
    with {:ok, _saved} <- SessionStore.load_recoverable(id, context.opts[:session_store_dir]),
         {:ok, :ready} <- load_catalog(context.opts),
         {:ok, ^id, session} <-
           SessionManager.start_or_get_session(context.manager, id, context.opts),
         # minga:allow-blocking — local hydration runs in the conversation or startup recovery effect worker
         :ok <- Session.load_session(session, id, id) do
      {:ok, session}
    end
  end

  @spec load_catalog(keyword()) :: {:ok, :ready} | {:error, term()}
  defp load_catalog(opts) do
    case opts[:provider] do
      provider when provider in [nil, MingaAgent.Providers.Native] -> ModelCatalog.load()
      _custom -> {:ok, :ready}
    end
  end

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(state, %Outcome{} = outcome) do
    {updated, result} = apply_result(state, outcome)
    {SessionClient.finish_attachment(updated, result), result}
  end

  @spec apply_result(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  defp apply_result(
         state,
         %Outcome{request: %{effect: %__MODULE__{origin: nil, key: {id, server}}}} = outcome
       ) do
    with {:ok, %Conversation{remote_session: %RemoteSession{server_name: ^server}}} <-
           Conversations.fetch(state, id),
         :connected <- Remote.server_status(state.remote, server),
         {:completed, attachment} <- outcome.value do
      if current_attachment?(state, outcome.request, attachment) do
        {state |> register(attachment) |> present(attachment), outcome}
      else
        {retire_unused(state, outcome.value), outcome}
      end
    else
      _stale_or_unavailable -> {retire_unused(state, outcome.value), outcome}
    end
  end

  defp apply_result(state, %Outcome{request: %{effect: %__MODULE__{} = effect}} = outcome) do
    intent = open_intent(state, outcome.request, effect)

    cond do
      intent && intent.origin == origin(state) && not failed_remote?(effect.key, outcome) ->
        apply_open_result(state, outcome, intent)

      is_binary(elem(effect.key, 1)) && Outcome.terminal?(outcome) ->
        settle_inactive_open(state, effect.key, outcome, intent)

      true ->
        {state, outcome}
    end
  end

  @spec open_intent(State.t(), Request.t(), t()) :: t() | Remote.open_intent() | nil
  defp open_intent(_state, _request, %__MODULE__{key: {_id, nil}} = effect), do: effect

  defp open_intent(state, request, %__MODULE__{}),
    do: Remote.requested_open(state.remote, {request.resource, request.id})

  @spec settle_inactive_open(
          State.t(),
          Remote.attachment_key(),
          Outcome.t(),
          Remote.open_intent() | nil
        ) :: {State.t(), Outcome.t()}
  defp settle_inactive_open(state, key, outcome, intent) do
    remote = if intent, do: Remote.withdraw_open(state.remote), else: state.remote
    {state, result} = settle_withdrawal(%{state | remote: remote}, key, outcome)

    if intent && intent.origin == origin(state) && match?({:failed, _}, outcome.value),
      do: {report_open_failure(state, outcome.value), result},
      else: {state, result}
  end

  @spec failed_remote?(reference_key(), Outcome.t()) :: boolean()
  defp failed_remote?({_id, server}, %Outcome{value: {status, _}}),
    do: is_binary(server) and status in [:failed, :canceled, :stale]

  defp failed_remote?(_key, _outcome), do: false

  @spec settle_withdrawal(State.t(), Remote.attachment_key(), Outcome.t()) ::
          {State.t(), Outcome.t()}
  defp settle_withdrawal(state, key, %Outcome{request: request, value: value} = outcome) do
    state =
      if Remote.withdrawn?(state.remote, key, request.id) do
        finish_withdrawn_attach(state, key, request, value)
      else
        retire_unused(state, value)
      end

    {state, outcome}
  end

  @spec finish_withdrawn_attach(State.t(), Remote.attachment_key(), Request.t(), Outcome.value()) ::
          State.t()
  defp finish_withdrawn_attach(
         state,
         {id, server} = key,
         request,
         {:completed, {%Conversation{remote_driver: %Attachment{} = driver}, _replay}}
       ) do
    req = {request.resource, request.id}
    %{pid: endpoint, session: session} = driver

    if Remote.staged?(state.remote, req, {server, id, session, driver}) do
      completion = Process.monitor(endpoint)
      remote = Remote.settling_open(state.remote, key, request.id, completion)
      Attachment.release(driver, server, completion)
      %{state | remote: remote}
    else
      %{state | remote: Remote.withdrawal_result(state.remote, key, request.id, :detached)}
    end
  end

  defp finish_withdrawn_attach(state, key, request, value) do
    staged = Remote.staged_driver(state.remote, {request.resource, request.id}, key)

    status =
      if is_nil(staged) or value in [{:failed, :not_driver}, {:failed, :invalid_event_cursor}],
        do: :detached,
        else: :uncertain

    %{state | remote: Remote.withdrawal_result(state.remote, key, request.id, status)}
  end

  @spec apply_open_result(State.t(), Outcome.t(), t() | Remote.open_intent()) ::
          {State.t(), Outcome.t()}
  defp apply_open_result(
         state,
         %Outcome{request: request, value: {:completed, {%Conversation{id: id}, _} = attach}} =
           outcome,
         intent
       ) do
    if accepts_identity?(state, intent.key) and current_attachment?(state, request, attach) do
      state =
        state
        |> register(attach)
        |> ConversationWorkflow.open(id, arrival(attach))
        |> present_opened(attach, intent)

      {state, outcome}
    else
      {ConversationWorkflow.unavailable(retire_unused(state, outcome.value)), outcome}
    end
  end

  defp apply_open_result(state, %Outcome{value: {:failed, _reason}} = outcome, _intent),
    do: {ConversationWorkflow.unavailable(state), outcome}

  defp apply_open_result(state, outcome, _intent), do: {state, outcome}

  @spec present_opened(State.t(), attachment(), t() | Remote.open_intent()) :: State.t()
  defp present_opened(state, {%Conversation{id: id}, _snapshot} = attachment, intent) do
    if Conversations.focused_id(state) == id do
      state
      |> present(attachment)
      |> MingaEditor.Commands.Agent.arm_provenance_jump(intent.tool_call, intent.source)
    else
      state
    end
  end

  @spec report_open_failure(State.t(), Outcome.value()) :: State.t()
  defp report_open_failure(state, {:failed, :legacy_retirement}),
    do:
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "Reopen the editor to reconnect this conversation"
      )

  defp report_open_failure(state, {:failed, :retirement_pending}),
    do:
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "The old connection is still closing. Open the conversation again once it has closed."
      )

  defp report_open_failure(state, _failure), do: ConversationWorkflow.unavailable(state)

  @spec arrival(attachment()) :: ConversationWorkflow.arrival()
  defp arrival({_entry, {:local, _title}}), do: :fetch
  defp arrival({_entry, _receipt}), do: :remote_snapshot

  @doc "Rejects a remote result whose prepared driver no longer belongs to the request."
  @spec current_attachment?(State.t(), Request.t(), attachment()) :: boolean()
  def current_attachment?(_state, _request, {%Conversation{remote_session: nil}, _result}),
    do: true

  def current_attachment?(
        state,
        request,
        {%Conversation{
           remote_session: %{server_name: server},
           remote_driver: %Attachment{} = driver
         }, _result}
      ) do
    SessionClient.current_attachment?(state, request, server, driver)
  end

  def current_attachment?(_state, _request, _unbound), do: false

  @spec retire_unused(State.t(), Outcome.value()) :: State.t()
  defp retire_unused(
         state,
         {:completed, {%Conversation{remote_driver: %Attachment{} = driver}, _}}
       ) do
    if SessionClient.driver(state, driver.session) != driver, do: Attachment.retire(driver)
    state
  end

  defp retire_unused(state, _value), do: state

  @doc "A session ID cannot select a record belonging to a different server."
  @spec accepts_identity?(State.t(), reference_key()) :: boolean()
  def accepts_identity?(state, {id, server}) do
    case Conversations.fetch(state, id) do
      :error -> true
      {:ok, %Conversation{remote_session: nil}} -> is_nil(server)
      {:ok, %Conversation{remote_session: %RemoteSession{server_name: owner}}} -> owner == server
    end
  end

  @spec register(State.t(), attachment()) :: State.t()
  def register(
        state,
        {%Conversation{id: id, session: session, remote_session: remote} = entry, result}
      ) do
    driver = entry.remote_driver

    case Conversations.fetch(state, id) do
      {:ok, %{remote_driver: %Attachment{} = old}} when old != driver -> Attachment.retire(old)
      _unchanged -> :ok
    end

    if driver, do: Attachment.commit(driver)

    state =
      case remote do
        %RemoteSession{server_name: server} ->
          %{state | remote: Remote.confirm_replacement(state.remote, {id, server}, session)}

        nil ->
          state
      end

    root = if is_nil(remote), do: entry.project_root, else: state.workspace.file_tree.project_root

    state
    |> Conversations.open(Conversation.in_project(entry, root))
    |> Conversations.update(id, fn current ->
      current = if is_nil(remote), do: Conversation.in_project(current, root), else: current

      current
      |> Conversation.attach(session)
      |> update_applied_remote(remote)
      |> Conversation.set_remote_driver(driver)
      |> remember_remote_replay(result)
    end)
    |> MingaEditor.Agent.TaskWorkflow.follow(session,
      session_id: id,
      title: title(result)
    )
  end

  @spec remember_remote_replay(
          Conversation.t(),
          {:local, String.t() | nil} | replay()
        ) ::
          Conversation.t()
  defp remember_remote_replay(entry, {:local, _title}), do: entry

  defp remember_remote_replay(%Conversation{} = entry, %{events: events, snapshot: snapshot}) do
    pending =
      case {entry.pending_catchup_events, events} do
        {pending, []} -> pending
        {[], events} -> events
        {pending, events} -> Enum.uniq_by(pending ++ events, & &1.id)
      end

    entry
    |> Conversation.set_pending_catchup_events(pending)
    |> project_remote_connection(snapshot)
  end

  @spec update_applied_remote(Conversation.t(), RemoteSession.t() | nil) :: Conversation.t()
  defp update_applied_remote(
         %Conversation{
           remote_session: %RemoteSession{server_name: server, last_seen_event_id: cursor},
           pending_catchup_events: [_ | _]
         } = entry,
         %RemoteSession{server_name: server} = remote
       ) do
    Conversation.set_remote_session(entry, RemoteSession.set_last_seen_event_id(remote, cursor))
  end

  defp update_applied_remote(entry, remote), do: Conversation.set_remote_session(entry, remote)

  @spec project_remote_connection(Conversation.t(), MingaAgent.Session.editor_snapshot()) ::
          Conversation.t()
  defp project_remote_connection(entry, %{
         connection: %MingaAgent.Session.ConnectionSnapshot{} = connection
       }),
       do: Conversation.set_ui(entry, UIState.project_connection(entry.ui, connection))

  defp project_remote_connection(entry, _snapshot), do: entry

  @spec title({:local, String.t() | nil} | replay()) ::
          String.t() | nil
  defp title({:local, title}), do: title
  defp title(%{snapshot: snapshot}), do: Map.get(snapshot, :conversation_title)

  @spec present(State.t(), attachment()) :: State.t()
  def present(state, {_entry, {:local, _title}}), do: state

  def present(state, {%Conversation{id: id}, _snapshot} = attachment) do
    if state.last_conversation == id and Conversations.focused_id(state) == id,
      do: present_attached(state, attachment),
      else: state
  end

  @spec present_attached(State.t(), attachment()) :: State.t()
  defp present_attached(
         state,
         {%Conversation{id: id, session: session},
          %{messages: messages, snapshot: snapshot, latest_event_id: latest}}
       ) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session, pending_catchup_events: events}} ->
        state
        |> AgentLifecycle.cache_messages(messages)
        |> EventReplay.replay_active(session, events)
        |> AgentLifecycle.apply_session_snapshot(session, snapshot)
        |> Conversations.update(id, &mark_replay_applied(&1, latest))

      _stale ->
        state
    end
  end

  @spec mark_replay_applied(Conversation.t(), non_neg_integer()) :: Conversation.t()
  defp mark_replay_applied(
         %Conversation{remote_session: remote, pending_catchup_events: events} = entry,
         latest
       ) do
    cursor = Enum.reduce(events, max(remote.last_seen_event_id, latest), &max(&1.id, &2))

    entry
    |> Conversation.set_remote_session(RemoteSession.set_last_seen_event_id(remote, cursor))
    |> Conversation.set_pending_catchup_events([])
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {tag, _}}) when tag in [:completed, :failed], do: true
  def render?(%Outcome{}), do: false
end
