defmodule Minga.Distribution.RemoteSessionE2ETest do
  @moduledoc """
  End-to-end verification of detachable agent sessions over Erlang distribution
  (proposal #955, Phase 1). Boots a headless runtime on a real peer node (the
  "server"), then drives the full GUI-side flow from the local node:

    * start a session on the server via cross-node call
    * subscribe to the remote session pid and receive agent events across nodes
    * read full history across nodes
    * detach (subscriber dies) and confirm the session survives on the server
    * reattach and confirm state was preserved

  This proves the distribution transport already delivers Phase 1 without any
  custom TCP protocol or remote-session-proxy.

  Tagged `:distributed` and excluded by default (it boots a real peer node and
  needs Erlang distribution / epmd). Run it explicitly:

      mix test --include distributed test/minga/distribution/remote_session_e2e_test.exs
  """
  # Boots real peer nodes and uses epmd, both global OS/distribution resources.
  use Minga.Test.DistributedCase, async: false

  import Minga.Test.EditorCase, only: [start_editor: 2, wait_until: 3, send_keys_sync: 2]

  alias Minga.Buffer
  alias Minga.Distribution.ConnectionManager
  alias Minga.Distribution.Events.{NodeConnectedEvent, NodeDisconnectedEvent}
  alias Minga.Session.{BufferEntry, Pane, Snapshot}
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.EventLog
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.SessionListing
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionMetadata
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.UIState
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Session.Capture
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.Windows
  alias MingaEditor.State.Remote
  alias MingaEditor.{Window, WindowTree}

  @moduletag :distributed

  @stub Minga.Test.StubProvider

  # Real two-node tests need epmd. Ensure it is up before any node starts, so
  # the suite is self-sufficient regardless of how the VM was launched.
  setup_all do
    System.cmd("epmd", ["-daemon"])
    :ok
  end

  setup do
    name = :"minga_server_e2e_#{System.unique_integer([:positive])}@127.0.0.1"
    {:ok, peer} = start_peer_node(name)
    on_exit(fn -> stop_peer_node(peer) end)

    # Make the peer a headless Minga "server": load app + config, point its
    # config dir at a temp location, then boot the headless supervision tree.
    config_home = Path.join(System.tmp_dir!(), "minga-e2e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(config_home, "minga"))
    on_exit(fn -> File.rm_rf(config_home) end)

    # Load the app, copy this VM's :minga config onto the peer, and point its
    # config dir at a temp location, all before starting the application.
    :erpc.call(peer.node, Application, :load, [:minga])

    :ok =
      :erpc.call(peer.node, Application, :put_all_env, [[minga: Application.get_all_env(:minga)]])

    :erpc.call(peer.node, System, :put_env, [
      [{"XDG_CONFIG_HOME", config_home}, {"XDG_DATA_HOME", Path.join(config_home, "data")}]
    ])

    # The peer never ran test_helper.exs, so seed the ETS stub tables the boot
    # path touches and silence noisy background work.
    :erpc.call(peer.node, Minga.Git.Stub, :ensure_table, [])
    :erpc.call(peer.node, Minga.Tool.Installer.Stub, :ensure_table, [])

    # Boot the full app under the application master (durable, unlike a
    # Supervisor.start_link owned by the ephemeral erpc caller). In the test
    # config start_editor? is false, so this is a headless server: Foundation +
    # Services + Agent, no Port/renderer.
    {:ok, _started} = :erpc.call(peer.node, Application, :ensure_all_started, [:minga])

    %{server: peer.node}
  end

  test "headless server runs an agent session with no GUI attached (AC1)", %{server: server} do
    {:ok, session_id, remote_pid} =
      :erpc.call(server, SessionManager, :start_session, [[provider: @stub]])

    assert is_binary(session_id)
    assert node(remote_pid) == server, "session must live on the server node, not the client"

    # No local subscriber exists. The session is fully functional anyway.
    assert :erpc.call(server, Process, :alive?, [remote_pid])
  end

  test "client subscribes across nodes and receives agent events live (AC3)", %{server: server} do
    {:ok, _id, remote_pid} =
      :erpc.call(server, SessionManager, :start_session, [[provider: @stub]])

    # The local (client) process subscribes to the remote session pid directly.
    :ok = Session.subscribe(remote_pid, self())

    # Drive an event on the server. broadcast/2 is a plain send/2 to subscriber
    # pids, which is network-transparent: the event crosses the node boundary.
    Session.add_system_message(remote_pid, "hello from the server")

    assert_receive {:agent_event, ^remote_pid, :messages_changed}, 2_000

    # Full history is readable across nodes (GenServer.call to a remote pid).
    messages = Session.messages(remote_pid)
    assert Enum.any?(messages, &match?({:system, "hello from the server", _}, &1))
  end

  test "session survives client disconnect and is still listed (AC2 + AC4)", %{server: server} do
    {:ok, session_id, remote_pid} =
      :erpc.call(server, SessionManager, :start_session, [[provider: @stub]])

    Session.add_system_message(remote_pid, "work done while you were away")

    # Simulate a GUI that subscribes, then dies (laptop closed / wifi lost).
    subscriber = spawn(fn -> receive do: (:stop -> :ok) end)
    ref = Process.monitor(subscriber)

    assert :ok = Session.subscribe(remote_pid, subscriber)
    Process.exit(subscriber, :kill)
    assert_receive {:DOWN, ^ref, :process, ^subscriber, _}, 1_000

    # The session keeps running on the server with zero subscribers...
    assert :erpc.call(server, Process, :alive?, [remote_pid])

    # ...and is still enumerable for a reconnecting GUI to find.
    sessions = :erpc.call(server, SessionManager, :list_sessions, [])

    assert Enum.any?(sessions, fn
             %SessionListing{
               id: ^session_id,
               pid: ^remote_pid,
               details: {:available, %SessionMetadata{id: ^session_id}}
             } ->
               true

             _listing ->
               false
           end)
  end

  test "brokered attach enforces one driver while viewers still receive events", %{server: server} do
    {:ok,
     %{
       session_id: session_id,
       pid: remote_pid,
       token: token,
       metadata: %SessionMetadata{id: session_id} = metadata,
       details: {:available, metadata}
     }} =
      :erpc.call(server, RemoteAPI, :start_session, [[provider: @stub]])

    assert {:ok, %{role: :driver}} =
             :erpc.call(server, RemoteAPI, :attach, [session_id, token, self(), [role: :driver]])

    assert {:error, :not_driver} =
             SessionClient.attach_editor(self(), session_id, remote_pid, token, 0)

    test_pid = self()

    viewer =
      spawn(fn ->
        attach_result =
          :erpc.call(server, RemoteAPI, :attach, [
            session_id,
            token,
            self(),
            [role: :driver]
          ])

        receive do
          {:agent_event, ^remote_pid, {:credentials_status, _configured?}} ->
            send(test_pid, {:viewer_attached, attach_result})
        end

        receive do
          {:agent_event, ^remote_pid, :messages_changed} ->
            send(test_pid, {:viewer_event, :messages_changed})
        end
      end)

    assert_receive {:viewer_attached, {:ok, %{role: :viewer}}}, 1_000

    assert {:error, :not_driver} =
             :erpc.call(server, RemoteAPI, :send_prompt, [
               session_id,
               token,
               viewer,
               "viewer prompt"
             ])

    Session.add_system_message(remote_pid, "event visible to all clients")
    assert_receive {:agent_event, ^remote_pid, :messages_changed}, 2_000
    assert_receive {:viewer_event, :messages_changed}, 2_000

    Process.exit(viewer, :kill)
  end

  test "reattach after disconnect sees preserved state (AC4)", %{server: server} do
    {:ok, _id, remote_pid} =
      :erpc.call(server, SessionManager, :start_session, [[provider: @stub]])

    Session.add_system_message(remote_pid, "message before disconnect")

    # First client attaches and detaches.
    {:ok, agent} = Agent.start_link(fn -> :ok end)
    :ok = Session.subscribe(remote_pid, agent)
    :ok = Agent.stop(agent)

    # Reconnecting client re-subscribes and snapshots history. The message
    # produced before the disconnect is still there: state lived on the server.
    :ok = Session.subscribe(remote_pid, self())
    messages = Session.messages(remote_pid)
    assert Enum.any?(messages, &match?({:system, "message before disconnect", _}, &1))

    # And the reattached client receives new live events across the node boundary.
    Session.add_system_message(remote_pid, "message after reconnect")
    assert_receive {:agent_event, ^remote_pid, :messages_changed}, 2_000

    assert Enum.any?(
             Session.messages(remote_pid),
             &match?({:system, "message after reconnect", _}, &1)
           )
  end

  for restart? <- [false, true], delivery <- [:receipt_first, :result_first] do
    @tag restart_session: restart?
    @tag reconnect_delivery: delivery
    test "inactive queue recovery after reconnect, restart=#{restart?}, delivery=#{delivery}", %{
      server: server,
      restart_session: restart?,
      reconnect_delivery: delivery
    } do
      assert {:ok, %{session_id: record, pid: session, token: token}} =
               SessionClient.start_session(server, provider: Minga.Test.SessionSlowMockProvider)

      first = attach_editor(record, session, token)
      assert :ok = SessionClient.drive(first, {:prompt, "Hold the active turn"})

      assert {:ok, {^record, _, sequence} = target} =
               :erpc.call(server, Session, :queue_target, [session, record])

      text = "Retain one queued instruction"
      submission = String.duplicate("q", 24)
      draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
      assert {:ok, 1} = SessionClient.drive(first, {:composer, {:save, 0, draft}})

      assert {:ok, receipt} =
               SessionClient.drive(
                 first,
                 {:composer, {:queue, target, :follow_up, {1, submission, [], text}, text}}
               )

      %{connection: connection} = Session.editor_snapshot(session)
      assert {:ok, ui} = PromptBuffer.restore_draft(%UIState{}, draft)
      buffer = ui.panel.prompt_buffer
      marker = Buffer.inspection_marker(buffer)
      original = make_ref()

      save =
        DraftSave.loaded(
          DraftSave.loading({session, record}, buffer, make_ref(), marker),
          1,
          marker,
          draft
        )

      assert {:ok, 1, pending} =
               DraftSave.begin_queue(
                 save,
                 original,
                 marker,
                 {sequence, submission, :follow_up},
                 text
               )

      ui = ui |> UIState.project_connection(connection) |> UIState.project_draft_save(pending)

      owner = record
      tasks = start_supervised!(Task.Supervisor)
      scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})

      state =
        record
        |> state_with_remote(session, ui, first)
        |> Map.put(:effect_scheduler, scheduler)

      assert Conversations.focused_id(state) == nil

      state =
        DraftWorkflow.handle_result(
          state,
          session,
          record,
          owner,
          original,
          {:error, {:remote_unavailable, :queue_receipt_unconfirmed}}
        )

      assert :ok = SessionClient.drive(first, :detach)

      {state, session, token, second} =
        reconnect_draft_owner(state, server, record, session, token, restart?, delivery)

      assert_receive {:composer_draft_result, ^session, ^record, {^owner, lookup},
                      {:ok, ^receipt}},
                     2_000

      assert lookup != original
      assert :ok = SessionClient.drive(second, :detach)
      state = DraftWorkflow.handle_result(state, session, record, owner, lookup, {:ok, receipt})

      assert_receive {:composer_draft_result, ^session, ^record, {^owner, lost},
                      {:error, :not_driver}},
                     2_000

      state =
        DraftWorkflow.handle_result(state, session, record, owner, lost, {:error, :not_driver})

      {state, session, token, third} =
        reconnect_draft_owner(state, server, record, session, token, restart?, delivery)

      assert_receive {:composer_draft_result, ^session, ^record, {^owner, retired}, :ok}, 2_000
      assert retired != lost
      state = DraftWorkflow.handle_result(state, session, record, owner, retired, :ok)
      assert {:ok, _state} = DraftWorkflow.before_close(state, owner)
      assert {[], [^text]} = Session.get_queued_messages(session)

      assert {:error, :queue_receipt_unconfirmed} =
               SessionClient.drive(
                 third,
                 {:composer, {:reconcile_queue, sequence, submission, 1}}
               )

      # Renew the driver before the in-flight autosave's failure reaches the Editor.
      assert :ok = SessionClient.drive(third, :detach)
      newer = "Keep new inactive draft text"
      Buffer.insert_text(buffer, newer)
      state = DraftWorkflow.edited(state, buffer)
      assert_receive {:composer_draft_due, ^owner, timer}, 1_000
      state = DraftWorkflow.due(state, owner, timer)

      assert_receive {:composer_draft_result, ^session, ^record, {^owner, write},
                      {:error, :not_driver}},
                     2_000

      {state, ^session, ^token, fourth} =
        reconnect_draft_owner(state, server, record, session, token, false, delivery)

      state =
        DraftWorkflow.handle_result(state, session, record, owner, write, {:error, :not_driver})

      assert_receive {:composer_draft_due, ^owner, retry}, 1_000
      state = DraftWorkflow.due(state, owner, retry)
      assert_receive {:composer_draft_result, ^session, ^record, {^owner, saved}, {:ok, 3}}, 2_000
      _state = DraftWorkflow.handle_result(state, session, record, owner, saved, {:ok, 3})

      assert {:ok, 3, %DraftSnapshot{text: ^newer}} =
               SessionClient.drive(fourth, {:composer, :read})

      assert {[], [^text]} = Session.get_queued_messages(session)
    end
  end

  defp reconnect_draft_owner(state, server, record, previous, token, restart?, delivery) do
    {session, token} =
      if restart? do
        assert :ok = :erpc.call(server, SessionManager, :stop_session, [record])

        assert {:ok, %{session_id: ^record, token: token, pid: replacement}} =
                 SessionClient.start_session(server,
                   session_id: record,
                   provider: Minga.Test.SessionSlowMockProvider
                 )

        refute replacement == previous
        assert :ok = :erpc.call(server, Session, :load_session, [replacement, record])
        {replacement, token}
      else
        {previous, token}
      end

    disconnected = %NodeDisconnectedEvent{
      server_name: "fixture",
      node: server,
      reason: :test_detach,
      disconnected_at: DateTime.utc_now()
    }

    state = EventDispatcher.dispatch(state, :node_disconnected, disconnected, nil)

    assert {:ok, %{remote_session: %{connection_status: :disconnected}}} =
             Conversations.fetch(state, record)

    connected = %NodeConnectedEvent{
      server_name: "fixture",
      node: server,
      connected_at: DateTime.utc_now()
    }

    state = EventDispatcher.dispatch(state, :node_connected, connected, nil)
    assert {:ok, %{remote_session: remote}} = Conversations.fetch(state, record)

    {driver, attached} =
      case delivery do
        :receipt_first ->
          assert {:ok, driver, attached} =
                   SessionClient.attach_editor(
                     self(),
                     record,
                     session,
                     token,
                     remote.last_seen_event_id
                   )

          {driver, attached}

        :result_first ->
          assert {:ok, %Attachment{pid: endpoint} = driver} =
                   Attachment.start(self(), record, session)

          assert {:ok, %{role: :driver, pid: ^session} = attached} =
                   :erpc.call(server, RemoteAPI, :attach, [
                     record,
                     token,
                     endpoint,
                     [role: :driver]
                   ])

          assert :ok = Attachment.bind(driver, session, nil)
          {driver, attached}
      end

    cursor = if delivery == :receipt_first, do: remote.last_seen_event_id, else: 0

    {entry, result} =
      ConversationRestore.remote_attachment(record, "fixture", session, cursor, attached)

    attachment = {Conversation.set_remote_driver(entry, driver), result}
    effect = %ConversationRestore{context: %{}, key: {record, "fixture"}, origin: nil}
    request = Request.new(effect, :reconnect_fixture, Policy.latest_wins())
    state = stage_attachment(state, request, driver)
    {state, _outcome} = ConversationRestore.apply(state, Outcome.completed(request, attachment))
    assert %{pid: endpoint} = driver

    if delivery == :result_first do
      assert {:error, :not_driver} = SessionClient.drive(driver, {:composer, :read})

      assert {:ok, %{role: :driver}} =
               SessionClient.attach_driver(
                 server,
                 record,
                 token,
                 remote.last_seen_event_id,
                 endpoint
               )
    end

    assert_receive {:remote_agent_authority_ready, ^endpoint, ^session} = ready, 2_000
    {:noreply, state} = MingaEditor.handle_info(ready, state)
    assert SessionClient.driver(state, session) == driver
    if restart?, do: assert(SessionClient.driver(state, previous) == nil)
    assert Conversations.focused_id(state) == nil
    {state, session, token, driver}
  end

  test "a peer without saved-composer support still accepts active-turn Send", %{server: server} do
    assert {:ok, %{session_id: record, pid: session, token: token}} =
             SessionClient.start_session(server, provider: Minga.Test.SessionSlowMockProvider)

    driver = attach_editor(record, session, token)
    assert :ok = SessionClient.drive(driver, {:prompt, "Hold the active turn"})
    assert {:ok, target} = :erpc.call(server, Session, :queue_target, [session, record])
    %{connection: connection} = Session.editor_snapshot(session)
    text = "Send through the compatible broker path"
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
    assert {:ok, ui} = PromptBuffer.restore_draft(%UIState{}, draft)
    ui = UIState.project_connection(ui, %{connection | remote_composer_drafts?: false})

    state = record |> state_with_remote(session, ui, driver) |> Conversations.remember(record)
    state = Conversations.open_in_split(state, record)

    state =
      MingaEditor.Shell.Traditional.Workflow.install_agent_state(
        state,
        AgentState.project_queue_target(%AgentState{}, session, target)
      )

    assert :ordinary = DraftWorkflow.queue(state, :steering, text)
    assert {:queued, :steering} = SessionClient.drive(driver, {:prompt, text})
    assert {[^text], []} = Session.get_queued_messages(session)
  end

  defp attach_editor(id, session, token) do
    assert {:ok, driver, _result} = SessionClient.attach_editor(self(), id, session, token, 0)
    Attachment.commit(driver)
    endpoint = driver.pid
    assert_receive {:remote_agent_authority_ready, ^endpoint, ^session}, 2_000
    driver
  end

  test "remote OAuth callback failure does not expose the pasted description", %{server: server} do
    {:ok, %{session_id: id, token: token, pid: session}} =
      SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)
    {:ok, _url, ref} = SessionClient.drive(driver, :begin_oauth)

    state = id |> state_with_remote(session, UIState.new(), driver) |> Conversations.remember(id)
    state = Conversations.open_in_split(state, id)

    callback =
      "http://localhost:1455/auth/callback?error=access_denied&error_description=callback-sentinel"

    assert {:ok, _state} = SlashCommand.execute(state, "/login --complete #{ref} #{callback}")
    assert_receive {:remote_agent_event, _, ^session, :messages_changed}, 2_000

    failures = for {:system, text, :error} <- Session.messages(session), do: text

    assert "Login failed. Start a new login and paste the callback URL from that attempt." in failures

    refute Enum.any?(failures, &String.contains?(&1, "callback-sentinel"))
  end

  test "a viewer cannot use an endpoint PID in place of editor-local authority", %{server: server} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)

    assert {:ok, %{role: :viewer}} =
             :erpc.call(server, RemoteAPI, :attach, [id, token, self(), [role: :viewer]])

    disclosed = %Attachment{pid: driver.pid, id: id, session: session, capability: make_ref()}

    draft = %DraftSnapshot{
      text: "unauthorized sentinel",
      cursor: {0, 0},
      attachments: [],
      paste_blocks: []
    }

    assert {:error, :not_driver} = SessionClient.drive(disclosed, {:composer, :read})
    assert {:error, :not_driver} = SessionClient.drive(disclosed, {:composer, {:save, 0, draft}})
    assert {:error, :not_driver} = SessionClient.drive(disclosed, :detach)
    assert {:error, :not_driver} = Attachment.bind(disclosed, session, token)
    assert {:error, :not_driver} = Attachment.catch_up(disclosed, token, 0)
    assert :ok = Attachment.commit(disclosed)
    assert :ok = Attachment.release(disclosed, "fixture", make_ref())
    assert :ok = Attachment.retire(disclosed)

    assert {:ok, 0, nil} =
             Task.async(fn -> SessionClient.drive(driver, {:composer, :read}) end)
             |> Task.await()

    assert :driver == Session.subscriber_role(session, driver.pid)
  end

  test "disconnect before staging allows a fresh exact attach to the same Session", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\n", rendering: :disabled)
    key = {id, "fixture"}
    lane = {:open_remote_conversation, key}
    request = {lane, make_ref()}
    assert {:ok, driver} = Attachment.start(editor.editor, id, session)

    state =
      :sys.replace_state(editor.editor, fn state ->
        window = Windows.active_struct(state.workspace.windows)
        {remote, []} = Remote.begin_attach(state.remote, request)

        intent = %{
          key: key,
          expected_session: session,
          origin: {window.id, window.content},
          tool_call: nil,
          source: nil
        }

        %{state | remote: Remote.put_open(remote, request, intent)}
      end)

    assert Remote.pending_request(state.remote, lane) == request

    event = %NodeDisconnectedEvent{
      server_name: "fixture",
      node: server,
      reason: :test_detach,
      disconnected_at: DateTime.utc_now()
    }

    state =
      :sys.replace_state(
        editor.editor,
        &EventDispatcher.dispatch(&1, :node_disconnected, event, nil)
      )

    assert Remote.pending_request(state.remote, lane) == nil
    refute Remote.blocked?(state.remote, key, session)

    event = %NodeConnectedEvent{
      server_name: "fixture",
      node: server,
      connected_at: DateTime.utc_now()
    }

    :sys.replace_state(editor.editor, &EventDispatcher.dispatch(&1, :node_connected, event, nil))

    assert {:error, :stale_attachment} =
             GenServer.call(
               editor.editor,
               {:stage_remote_attachment, request, {"fixture", id, session, driver}, nil}
             )

    # A prepare that arrives after withdrawal must not grant the driver role.
    assert {:ok, _reservation} =
             :erpc.call(server, RemoteAPI, :prepare_editor_attachment, [
               {id, session},
               token,
               driver.pid
             ])

    assert Session.subscriber_role(session, driver.pid) == nil

    assert :ok = Attachment.retire(driver)

    :sys.replace_state(
      editor.editor,
      &ConversationRestore.schedule_remote(&1, key, session, token, 0)
    )

    current =
      wait_until(editor, &(Conversations.focused_id(&1) == id),
        message: "expected reattach after unstaged disconnect"
      )

    assert %Attachment{session: ^session, pid: endpoint} = SessionClient.driver(current, session)
    refute endpoint == driver.pid
  end

  test "staged disconnect fences the exact endpoint before the same Session reopens", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\n", rendering: :disabled)
    key = {id, "fixture"}
    open = &ConversationRestore.schedule_remote(&1, key, session, token, 0)
    :sys.replace_state(editor.editor, &pause_at_stage(&1, open, session))
    driver = pending_driver(:sys.get_state(editor.editor), id)
    await_broker_request(editor, session, driver.pid)
    %{pid: retired} = driver
    monitor = Process.monitor(retired)

    disconnect = %NodeDisconnectedEvent{
      server_name: "fixture",
      node: server,
      reason: :test_detach,
      disconnected_at: DateTime.utc_now()
    }

    try do
      :sys.replace_state(
        editor.editor,
        &EventDispatcher.dispatch(&1, :node_disconnected, disconnect, nil)
      )

      assert Node.disconnect(server)
      assert_receive {:DOWN, ^monitor, :process, ^retired, _reason}, 1_000

      wait_until(
        editor,
        &(Remote.recovery_fence(&1.remote.withdrawing, key, session) == driver),
        timeout: 2_000,
        message: "expected the failed attach to retain its exact retired endpoint"
      )
    after
      assert Node.connect(server)
      :ok = :sys.resume(session)
    end

    connect = %NodeConnectedEvent{
      server_name: "fixture",
      node: server,
      connected_at: DateTime.utc_now()
    }

    :sys.replace_state(
      editor.editor,
      &EventDispatcher.dispatch(&1, :node_connected, connect, nil)
    )

    wait_until(editor, fn _state -> Session.subscriber_role(session, retired) == nil end,
      timeout: 2_000,
      message: "expected the Session to consume the retired endpoint's monitor"
    )

    :sys.replace_state(editor.editor, open)

    current =
      wait_until(editor, &(Conversations.focused_id(&1) == id),
        timeout: 2_000,
        message: "expected the surviving Session to reopen after its exact endpoint fence"
      )

    assert %Attachment{session: ^session, pid: endpoint} =
             fresh = SessionClient.driver(current, session)

    refute endpoint == driver.pid
    assert Session.subscriber_role(session, driver.pid) == nil
    assert {:error, :stale_attachment} = commit_reservation(server, id, session, token, driver)
    assert {:ok, _revision, _draft} = SessionClient.drive(fresh, {:composer, :read})
  end

  test "retiring one reservation cannot promote it later or release another driver", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    assert {:ok, %{pid: other_session}} =
             SessionClient.start_session(server, provider: @stub)

    old = prepare_reservation(server, id, session, token)
    fresh = prepare_reservation(server, id, session, token)

    retire = fn target, endpoint, ref ->
      :erpc.call(server, RemoteAPI, :detach, [target, token, {:editor_reservation, endpoint, ref}])
    end

    assert {:error, :stale_attachment} = commit_reservation(server, id, other_session, token, old)
    assert {:error, :stale_attachment} = retire.({id, other_session}, old.pid, old.reservation)
    assert {:error, :stale_attachment} = retire.({id, session}, fresh.pid, old.reservation)
    assert :ok = retire.({id, session}, old.pid, old.reservation)
    assert {:error, :stale_attachment} = commit_reservation(server, id, session, token, old)
    assert {:ok, %{role: :driver}} = commit_reservation(server, id, session, token, fresh)
    assert {:error, :stale_attachment} = commit_reservation(server, id, session, token, fresh)
    assert {:error, :not_driver} = retire.({id, session}, fresh.pid, fresh.reservation)
    assert :ok = retire.({id, session}, old.pid, old.reservation)
    late = prepare_reservation(server, id, session, token)
    assert {:error, :not_driver} = commit_reservation(server, id, session, token, late)
    assert Session.subscriber_role(session, late.pid) == nil
    assert Session.subscriber_role(session, fresh.pid) == :driver
  end

  test "a broker catch-up failure retires its endpoint before the same Session can reattach",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    assert {:ok, %Attachment{pid: endpoint} = staged} = Attachment.start(self(), id, session)
    monitor = Process.monitor(endpoint)
    state = state_with_remote(id, session, UIState.new(), nil)
    effect = %ConversationRestore{context: %{}, key: {id, "fixture"}, origin: nil}
    request = Request.new(effect, :failed_reconnect, Policy.latest_wins())
    state = stage_attachment(state, request, staged)

    failed =
      :erpc.call(server, RemoteAPI, :attach, [
        id,
        token,
        endpoint,
        [role: :driver, questions?: true, last_seen_event_id: -1]
      ])

    assert failed == {:error, :invalid_event_cursor}

    {state, _result} =
      ConversationRestore.apply(state, Outcome.failed(request, :invalid_event_cursor))

    assert_receive {:DOWN, ^monitor, :process, ^endpoint, _reason}, 1_000
    assert SessionClient.driver(state, session) == nil

    fresh = attach_editor(id, session, token)
    refute fresh.pid == endpoint
    assert {:error, :not_driver} = SessionClient.drive(staged, {:composer, :read})
    assert {:ok, _revision, _draft} = SessionClient.drive(fresh, {:composer, :read})
  end

  test "equivalent remote selections share one pending driver and the latest source jump",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session}} =
             SessionClient.start_session(server, provider: @stub)

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)
    send_keys_sync(editor, "j")
    key = {id, "fixture"}

    open = &ConversationRestore.schedule(&1, key, "old-call", nil)

    endpoint =
      try do
        :sys.replace_state(editor.editor, &pause_at_stage(&1, open, session))
        first = pending_editor_endpoint(editor, id, nil)
        await_broker_request(editor, session, first)

        :sys.replace_state(editor.editor, &ConversationRestore.schedule(&1, key, "new-call", nil))
        assert [^first] = broker_requests(session)
        first
      after
        :ok = :sys.resume(session)
      end

    state =
      wait_until(
        editor,
        fn state ->
          Conversations.focused_id(state) == id and
            match?(%DraftSave{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
        end,
        message: "expected the latest selection to open the shared remote driver"
      )

    assert %Attachment{pid: ^endpoint} = first = SessionClient.driver(state, session)

    assert state.workspace.agent_ui.panel.transcript.provenance_jump.target ==
             {:tool_call_id, "new-call"}

    state = send_keys_sync(editor, "q")
    assert Buffer.cursor(state.workspace.buffers.active) == {1, 0}

    :sys.replace_state(
      editor.editor,
      &MingaEditor.Commands.AgentSession.detach_current_remote_session/1
    )

    assert nil == Session.subscriber_role(session, endpoint)
    :sys.replace_state(editor.editor, &ConversationRestore.schedule(&1, key, nil, nil))

    state =
      wait_until(
        editor,
        fn state ->
          Conversations.focused_id(state) == id and
            match?(%DraftSave{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
        end,
        message: "expected the detached Session to reattach through a fresh driver"
      )

    assert %Attachment{pid: fresh} = driver = SessionClient.driver(state, session)
    refute fresh == endpoint
    assert {:error, :not_driver} = SessionClient.drive(first, {:composer, :read})
    assert {:ok, 0, nil} = SessionClient.drive(driver, {:composer, :read})
  end

  for via <- [:detach, :different_source] do
    @tag cancel_via: via
    @tag :tmp_dir
    test "pending remote cancellation through #{via} frees the seat only after broker cleanup",
         %{server: server, cancel_via: via, tmp_dir: dir} do
      assert {:ok, %{session_id: id, pid: session, token: token}} =
               SessionClient.start_session(server, provider: @stub)

      assert {:ok, %{session_id: other, pid: other_session, token: other_token}} =
               SessionClient.start_session(server, provider: @stub)

      editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)
      key = {id, "fixture"}
      open = &ConversationRestore.schedule_remote(&1, key, session, token, 0)
      :sys.replace_state(editor.editor, &pause_at_stage(&1, open, session))

      {endpoint, withdrawn} =
        try do
          endpoint = pending_editor_endpoint(editor, id, nil)
          await_broker_request(editor, session, endpoint)

          if via == :detach do
            :sys.replace_state(
              editor.editor,
              &MingaEditor.Commands.AgentSession.detach_current_remote_session/1
            )
          else
            source = Path.join(dir, "different.txt")
            File.write!(source, "under the same pane ID\n")
            assert :ok = MingaEditor.open_file(editor.editor, source)
          end

          blocked = :sys.replace_state(editor.editor, open)

          assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(blocked) ==
                   "That conversation is unavailable"

          assert Conversations.focused_id(blocked) == nil
          assert [^endpoint] = broker_requests(session)

          :sys.replace_state(editor.editor, fn state ->
            ConversationRestore.schedule_remote(
              state,
              {other, "fixture"},
              other_session,
              other_token,
              0
            )
          end)

          wait_until(editor, &(Conversations.focused_id(&1) == other),
            message: "expected the unrelated peer conversation to remain available"
          )

          {endpoint, pending_driver(:sys.get_state(editor.editor), id)}
        after
          :ok = :sys.resume(session)
        end

      monitor = Process.monitor(endpoint)
      assert_receive {:DOWN, ^monitor, :process, ^endpoint, _reason}, 2_000

      state =
        wait_until(editor, &(not Remote.blocked?(&1.remote, key, session)),
          message: "expected the exact broker detach confirmation to clear the gate"
        )

      assert nil == Session.subscriber_role(session, endpoint)
      assert Conversations.focused_id(state) == other
      assert :error = Conversations.fetch(state, id)

      assert {:error, :not_driver} = SessionClient.drive(withdrawn, {:composer, :read})

      :sys.replace_state(editor.editor, open)

      current =
        wait_until(editor, &(Conversations.focused_id(&1) == id),
          message: "expected an explicit open to acquire a fresh driver after cleanup"
        )

      assert %Attachment{pid: replacement} = SessionClient.driver(current, session)
      refute replacement == endpoint
    end
  end

  test "a withdrawn legacy endpoint with no receipt cannot authorize cleanup or poison a replacement Session",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    editor = start_editor("ordinary source\n", rendering: :disabled)

    assert {:ok, %Attachment{pid: endpoint} = driver} =
             Attachment.start(editor.editor, id, session)

    assert {:ok, %{role: :driver} = attached} =
             :erpc.call(server, RemoteAPI, :attach, [id, token, endpoint, [role: :driver]])

    assert :ok = Attachment.bind(driver, session, token)
    monitor = Process.monitor(endpoint)
    key = {id, "fixture"}
    effect = %ConversationRestore{context: %{}, key: key, origin: {1, {:empty, :semantic}}}
    request = Request.new(effect, {:open_remote_conversation, key}, Policy.latest_wins())
    {entry, replay} = ConversationRestore.remote_attachment(id, "fixture", session, 0, attached)
    result = Outcome.completed(request, {Conversation.set_remote_driver(entry, driver), replay})

    :sys.replace_state(editor.editor, fn state ->
      state = stage_attachment(state, request, driver)
      attachment_ref = {request.resource, request.id}

      intent = %{
        key: key,
        expected_session: session,
        origin: effect.origin,
        tool_call: nil,
        source: nil
      }

      remote = state.remote |> Remote.put_open(attachment_ref, intent) |> Remote.withdraw_open()
      {updated, _outcome} = ConversationRestore.apply(%{state | remote: remote}, result)
      updated
    end)

    # With no private receipt, the broker cannot affirm retirement before the
    # endpoint's actual attachment deadline.
    assert_receive {:DOWN, ^monitor, :process, ^endpoint, :normal}, 17_000

    :sys.replace_state(
      editor.editor,
      &ConversationRestore.schedule_remote(&1, key, session, token, 0)
    )

    failed =
      wait_until(
        editor,
        fn state ->
          MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
            "Reopen the editor to reconnect this conversation"
        end,
        message: "expected the older-peer recovery notice"
      )

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(failed) ==
             "Reopen the editor to reconnect this conversation"

    assert :error = Conversations.fetch(failed, id)

    assert :ok = :erpc.call(server, SessionManager, :stop_session, [id])

    assert {:ok, %{session_id: ^id, pid: replacement, token: fresh_token}} =
             SessionClient.start_session(server, session_id: id, provider: @stub)

    refute replacement == session

    :sys.replace_state(editor.editor, fn state ->
      ConversationRestore.schedule_remote(state, key, replacement, fresh_token, 0)
    end)

    current =
      wait_until(editor, &(Conversations.focused_id(&1) == id),
        message: "expected independently proven replacement Session to remain available"
      )

    assert %Attachment{session: ^replacement} = SessionClient.driver(current, replacement)
    assert nil == SessionClient.driver(current, session)
  end

  defp prepare_reservation(server, id, session, token) do
    assert {:ok, driver} = Attachment.start(self(), id, session)

    assert {:ok, ref} =
             :erpc.call(server, RemoteAPI, :prepare_editor_attachment, [
               {id, session},
               token,
               driver.pid
             ])

    Attachment.prepared(driver, ref)
  end

  defp commit_reservation(server, id, session, token, driver) do
    opts = [role: :driver, questions?: true, editor_reservation: {session, driver.reservation}]
    :erpc.call(server, RemoteAPI, :attach, [id, token, driver.pid, opts])
  end

  defp pause_at_stage(state, open, session) do
    state = open.(state)

    receive do
      {:"$gen_call", from, {:stage_remote_attachment, _request, _endpoint, _fenced} = call} ->
        :ok = :sys.suspend(session)
        {:reply, :ok, state} = MingaEditor.handle_call(call, from, state)
        GenServer.reply(from, :ok)
        state
    after
      2_000 -> flunk("worker did not stage the reserved endpoint")
    end
  end

  defp pending_editor_endpoint(editor, id, previous) do
    state =
      wait_until(editor, fn state -> pending_driver(state, id, previous) != nil end,
        message: "expected a fresh pending endpoint"
      )

    pending_driver(state, id, previous).pid
  end

  defp pending_driver(state, id, previous \\ nil) do
    Enum.find_value(state.remote.pending_attachments, fn {_lane, {_request, endpoints}} ->
      Enum.find_value(endpoints, fn
        {"fixture", ^id, _session, %Attachment{pid: endpoint} = driver}
        when endpoint != previous ->
          driver

        _other ->
          nil
      end)
    end)
  end

  defp await_broker_request(editor, session, endpoint) do
    wait_until(editor, fn _state -> endpoint in broker_requests(session) end,
      message: "expected the real broker to have attempted attachment"
    )
  end

  defp broker_requests(session) do
    {:messages, messages} = :erpc.call(node(session), Process, :info, [session, :messages])

    for {:"$gen_call", _reply, {:broker_commit_editor, endpoint, _reservation}} <- messages,
        do: endpoint
  end

  @tag :tmp_dir
  test "project recovery reopens the exact remote conversation and its saved draft beside source",
       %{server: server, tmp_dir: dir} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    assert {:ok, %{session_id: other, pid: other_session}} =
             SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)
    text = "unsent draft on the saved peer"
    draft = %DraftSnapshot{text: text, cursor: {0, 4}, attachments: [], paste_blocks: []}
    assert {:ok, 1} = SessionClient.drive(driver, {:composer, {:save, 0, draft}})
    assert :ok = SessionClient.drive(driver, :detach)

    server_name = "recovery-#{System.unique_integer([:positive])}"
    register_connected_peer(server_name, server)
    source = Path.join(dir, "source.txt")
    File.write!(source, "a source line\nsecond line here\n")
    session_dir = Path.join(dir, "project-sessions")
    source_pane = %Pane{file: source, cursor_line: 1, cursor_col: 2}
    remote_pane = %Pane{session_id: id, server_name: server_name}

    assert :ok =
             Minga.Session.save(
               %Snapshot{
                 version: 2,
                 project_root: dir,
                 buffers: [%BufferEntry{file: source, cursor_line: 1, cursor_col: 2}],
                 active_file: source,
                 active_pane: 1,
                 layout: {:split, :vertical, {:pane, source_pane}, {:pane, remote_pane}, 0}
               },
               session_dir: session_dir,
               project_root: dir
             )

    editor =
      start_editor("",
        empty: true,
        project_root: dir,
        session_dir: session_dir,
        rendering: :disabled
      )

    restored =
      wait_until(
        editor,
        fn state ->
          Conversations.focused_id(state) == id and
            PromptBuffer.input_text(state.workspace.agent_ui) == text
        end,
        message: "expected the saved peer's exact remote draft to return"
      )

    assert {:ok, %{session: ^session}} = Conversations.fetch(restored, id)
    assert :error = Conversations.fetch(restored, other)
    refute {:user, text} in Session.messages(session)
    refute {:user, text} in Session.messages(other_session)

    closed = send_keys_sync(editor, "q")
    source_buffer = closed.workspace.buffers.active
    assert Buffer.file_path(source_buffer) == source
    assert Buffer.cursor(source_buffer) == {1, 2}
  end

  @tag :tmp_dir
  test "inactive refresh preserves the saved applied cursor until the exact pane consumes replay",
       %{server: server, tmp_dir: dir} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    assert {:queued, _receipt} =
             :erpc.call(server, EventLog, :record, [id, :waiting_for_input, %{}])

    assert :ok = :erpc.call(server, EventLog, :await_idle, [])

    assert {:ok, driver, %{latest_event_id: baseline}} =
             SessionClient.attach_editor(self(), id, session, token, 0)

    Attachment.commit(driver)
    endpoint = driver.pid
    assert_receive {:remote_agent_authority_ready, ^endpoint, ^session}, 2_000
    assert baseline > 0

    assert :ok = SessionClient.drive(driver, :detach)

    assert {:queued, _receipt} =
             :erpc.call(server, EventLog, :record, [id, :message_changed, %{}])

    assert :ok = :erpc.call(server, EventLog, :await_idle, [])

    server_name = "cursor-recovery-#{System.unique_integer([:positive])}"
    register_connected_peer(server_name, server)
    source = Path.join(dir, "source.txt")
    File.write!(source, "still in source\n")
    session_dir = Path.join(dir, "project-sessions")
    opts = [session_dir: session_dir, project_root: dir]
    remote_pane = %Pane{session_id: id, server_name: server_name, last_seen_event_id: baseline}

    for {workspace_id, server, record, cursor} <- [
          {1, server_name, id, baseline},
          {2, "other-server", id, baseline + 1_000},
          {3, server_name, "other-session", baseline + 1_000}
        ] do
      {:ok, workspace} =
        MingaEditor.State.Workspace.from_persisted_map(
          %{
            "id" => workspace_id,
            "kind" => "agent",
            "remote_session" => %{
              "server_name" => server,
              "session_id" => record,
              "last_seen_event_id" => cursor
            }
          },
          dir
        )

      assert :ok = MingaEditor.State.Workspace.Persistence.write(workspace, dir)
    end

    assert :ok =
             Minga.Session.save(
               %Snapshot{
                 version: 2,
                 project_root: dir,
                 buffers: [%BufferEntry{file: source}],
                 active_file: source,
                 active_pane: 0,
                 layout:
                   {:split, :vertical, {:pane, %Pane{file: source}},
                    {:pane, %{remote_pane | last_seen_event_id: nil}}, 0}
               },
               opts
             )

    start = fn ->
      start_editor("",
        empty: true,
        project_root: dir,
        session_dir: session_dir,
        rendering: :disabled
      )
    end

    editor = start.()

    inactive =
      wait_until(
        editor,
        fn state ->
          case Conversations.fetch(state, id) do
            {:ok, %{pending_catchup_events: events}} ->
              Enum.any?(events, &(&1.event_type == :message_changed))

            :error ->
              false
          end
        end,
        message: "expected the exact peer's pending replay"
      )

    assert Conversations.focused_id(inactive) == nil
    assert Buffer.file_path(inactive.workspace.buffers.active) == source

    assert {:ok,
            %{remote_session: %{last_seen_event_id: ^baseline}, pending_catchup_events: events}} =
             Conversations.fetch(inactive, id)

    assert [marker] = Enum.filter(events, &(&1.event_type == :message_changed))
    assert marker.id > baseline
    assert remote_pane in Minga.Session.Layout.panes(Capture.snapshot(inactive).layout)

    :sys.replace_state(editor.editor, fn state ->
      state = %{state | remote: Remote.put_server_status(state.remote, server_name, :connected)}
      {:ok, entry} = Conversations.fetch(state, id)
      ConversationRestore.refresh(state, entry.remote_session)
    end)

    refreshed =
      wait_until(editor, &(&1.remote.pending_attachments == %{}),
        message: "expected the inactive refresh to settle"
      )

    assert {:ok,
            %{remote_session: %{last_seen_event_id: ^baseline}, pending_catchup_events: events}} =
             Conversations.fetch(refreshed, id)

    assert [^marker] = Enum.filter(events, &(&1.event_type == :message_changed))

    send_keys_sync(editor, " av")

    applied =
      wait_until(
        editor,
        fn state ->
          match?(
            {:ok, %{pending_catchup_events: [], remote_session: %{last_seen_event_id: n}}}
            when n >= marker.id,
            Conversations.fetch(state, id)
          )
        end,
        message: "expected the focused conversation to apply its replay"
      )

    assert Conversations.focused_id(applied) == id
    {:ok, %{remote_session: remote, remote_driver: driver}} = Conversations.fetch(applied, id)
    saved = Capture.snapshot(applied)
    assert :ok = Minga.Session.save(%{saved | active_pane: 0}, opts)
    assert {:ok, %{layout: saved_layout}} = Minga.Session.load(opts)

    assert %Pane{
             session_id: id,
             server_name: server_name,
             last_seen_event_id: remote.last_seen_event_id
           } in Minga.Session.Layout.panes(saved_layout)

    assert :ok = SessionClient.drive(driver, :detach)

    restarted = start.()

    restored =
      wait_until(restarted, &match?({:ok, %{session: ^session}}, Conversations.fetch(&1, id)),
        message: "expected the same Session to restore from the applied cursor"
      )

    refute Conversations.focused_id(restored)

    assert {:ok,
            %{remote_session: %{last_seen_event_id: cursor}, pending_catchup_events: pending}} =
             Conversations.fetch(restored, id)

    assert cursor >= remote.last_seen_event_id
    refute Enum.any?(pending, &(&1.id == marker.id))
    assert SessionClient.driver(restored, session) != driver
  end

  defp register_connected_peer(name, node) do
    assert node in Node.list()

    :sys.replace_state(ConnectionManager, fn state ->
      server = %{
        node: node,
        status: :connected,
        cookie: Node.get_cookie(),
        connected_at: DateTime.utc_now(),
        monitored?: false,
        retry_count: 0,
        retry_timer: nil
      }

      %{
        state
        | servers: Map.put(state.servers, name, server),
          node_to_server: Map.put(state.node_to_server, node, name)
      }
    end)

    on_exit(fn ->
      :sys.replace_state(ConnectionManager, fn state ->
        %{
          state
          | servers: Map.delete(state.servers, name),
            node_to_server: Map.delete(state.node_to_server, node)
        }
      end)
    end)
  end

  defp stage_attachment(state, request, %Attachment{id: id, session: session} = driver) do
    key = {request.resource, request.id}
    {remote, []} = Remote.begin_attach(state.remote, key)
    staged = %{state | remote: remote}
    caller = {self(), make_ref()}

    {:reply, :ok, staged} =
      MingaEditor.handle_call(
        {:stage_remote_attachment, key, {"fixture", id, session, driver}, nil},
        caller,
        staged
      )

    staged
  end

  defp state_with_remote(id, session, ui, driver) do
    source = Window.new_empty_state(1, 24, 80)
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => source})

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{rendering: :disabled},
      workspace: %MingaEditor.Session.State{windows: windows, agent_ui: ui}
    }

    entry =
      id
      |> Conversation.new(ui)
      |> Conversation.attach(session)
      |> Conversation.set_remote_session(RemoteSession.new("fixture", id))
      |> Conversation.set_remote_driver(driver)

    Conversations.open(state, entry)
  end
end
