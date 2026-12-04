defmodule MingaEditor.Agent.ConcurrentSessionsTest do
  @moduledoc "Checks that opening another named conversation does not switch the ownership of live work or resident presentation."

  use ExUnit.Case, async: true

  alias MingaEditor.Agent.Ingest
  alias Minga.Test.TranscriptFixture
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaAgent.Event.ToolStart
  alias MingaAgent.Session
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.Session.Transcript, as: SourceTranscript
  alias MingaAgent.Session.Transcript.Cursor
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.Target
  alias Minga.Test.TranscriptSyncDriver
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.FocusOwner
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Windows
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias Minga.Test.StubServer

  @transcript_sync [:minga, :agent, :transcript_sync]

  defp observe_sync do
    id = make_ref()
    test_pid = self()

    :ok =
      :telemetry.attach(
        id,
        @transcript_sync,
        &record_sync/4,
        test_pid
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp record_sync(_event, measurements, metadata, observer) when self() == observer do
    send(observer, {:transcript_sync, metadata.outcome, measurements.entries_read})
    record_switch_calls(observer, metadata.outcome, measurements)
  end

  defp record_sync(_event, _measurements, _metadata, _observer), do: :ok

  defp record_switch_calls(observer, outcome, %{session_calls: calls}),
    do: send(observer, {:switch_calls, outcome, calls})

  defp record_switch_calls(_observer, _outcome, _measurements), do: :ok

  defp connect_arrivals(state, sessions) do
    ingest = start_supervised!({Ingest, editor: self()})
    Enum.each(sessions, fn session -> :ok = Session.subscribe(session, ingest) end)
    %{state | agent_connection: AgentConnection.connect_ingest(state.agent_connection, ingest)}
  end

  defp arrive(state, _slot, session) do
    state = switch_conversation(state, session)

    assert_receive {:agent_event, ^session, {:editor_arrival_ready, _token, _capture}} = fence,
                   1000

    {:noreply, state} = MingaEditor.handle_info(fence, state)
    state
  end

  defp approval_for(session, request, call) do
    ToolApproval.new(name: "read_file", tool_call_id: call)
    |> ToolApproval.public(Target.new(session, request, call))
  end

  defp handle(state, msg) do
    {:noreply, updated} = MingaEditor.handle_info(msg, state)
    updated
  end

  defp drawer_with_inactive_parent do
    incoming = start_supervised!({StubServer, messages: [{:user, "Inspect delegated work"}]})

    state =
      [fixture_conversation(2, incoming, "inspect-parent")]
      |> base_state(1)
      |> connect_arrivals([incoming])

    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(incoming, "inspect-parent", nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    start = %ToolStart{
      name: "subagent",
      tool_call_id: "child",
      invocation_key: {"request", "batch", "child"},
      args: %{"task" => "Read the examples"}
    }

    state =
      state
      |> TaskWorkflow.follow(incoming, title: "Review the draft")
      |> TaskWorkflow.observe(incoming, {:connection_changed, connection})
      |> TaskWorkflow.observe(incoming, {:tool_started, start})
      |> TasksDrawerWorkflow.open()

    [_parent, child] = TasksDrawerBuilder.row_ids(state.agent_connection.tasks)
    {state, child, incoming, connection}
  end

  defp tool_end(id, name) do
    %MingaAgent.Event.ToolEnd{tool_call_id: id, name: name, result: "done", outcome: :complete}
  end

  defp start_session(id) do
    start_supervised!(
      {Session, provider: Minga.Test.StubProvider, persist?: false, hooks_enabled?: false},
      id: id
    )
  end

  defp base_state(conversations, active_slot) do
    source = Window.new_empty_state(1, 24, 80)
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => source})

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{rendering: :disabled},
      workspace: %MingaEditor.Session.State{
        editing: VimState.new(),
        windows: windows
      }
    }

    state =
      Enum.reduce(conversations, state, fn {_slot, id, session}, state ->
        entry = Conversation.new(id, UIState.new())
        entry = if is_pid(session), do: Conversation.attach(entry, session), else: entry
        Conversations.open(state, entry)
      end)

    case List.keyfind(conversations, active_slot, 0) do
      {^active_slot, id, _session} ->
        state |> Conversations.remember(id) |> Conversations.open_in_split(id)

      nil ->
        state
    end
  end

  defp fixture_conversation(slot, session, id), do: {slot, id, session}

  defp named_fixture(slot, _title, session),
    do: fixture_conversation(slot, session, fixture_id(slot))

  defp fixture_id(slot), do: "fixture-conversation-#{slot}"

  defp switch_conversation(state, slot) when is_integer(slot),
    do: Conversations.open_in_split(state, fixture_id(slot))

  defp switch_conversation(state, session) when is_pid(session),
    do: Conversations.open_in_split(state, Conversations.id_for_session(state, session))

  describe "opening another named conversation" do
    test "switching retains the outgoing Session and exactly reopens it" do
      a = start_supervised!({StubServer, []}, id: :outgoing)
      b = start_supervised!({StubServer, []}, id: :incoming)
      {_, a_id, _} = first = named_fixture(1, "A", a)
      {_, b_id, _} = second = named_fixture(2, "B", b)

      state = [first, second] |> base_state(1) |> connect_arrivals([a, b])
      switched = arrive(state, 2, b)

      assert Conversations.focused_id(switched) == b_id
      assert {:ok, %Conversation{session: ^a}} = Conversations.fetch(switched, a_id)
      assert GenServer.call(a, :status) == :idle
      assert GenServer.call(b, :status) == :idle

      returned = arrive(switched, 1, a)
      assert Conversations.focused_id(returned) == a_id
      assert Conversations.session(returned) == a
    end

    test "opening another conversation repopulates the rendering cache from its exact Session" do
      {:ok, session_a} = StubServer.start_link()

      {:ok, session_b} =
        StubServer.start_link(status: :tool_executing, active_tool_name: "read_file")

      tabs = [
        named_fixture(1, "A", session_a),
        named_fixture(2, "B", session_b)
      ]

      state = base_state(tabs, 1)

      # Pre-stale the cache so we can prove the rebuild happened: set a
      # bogus error string. After switching tabs, rebuild_agent_from_session/2
      # should overwrite it from session_b's snapshot (StubServer returns
      # error: nil).
      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_state(
          state,
          (fn a ->
             %{a | error: "stale error from previous render"}
           end).(MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state))
        )

      switched = state |> connect_arrivals([session_b]) |> arrive(2, session_b)
      cache = MingaEditor.Shell.Traditional.State.agent(switched.shell_runtime.state)

      assert cache.error == nil
      assert cache.runtime.status == :tool_executing
      assert cache.runtime.active_tool_name == "read_file"
      assert cache.pending_approval == nil
    end

    test "an arrival timeout publishes the incoming conversation without live controls" do
      a =
        start_supervised!({StubServer, messages: [{:user, "outgoing conversation A"}]},
          id: :outgoing
        )

      b =
        start_supervised!({StubServer, messages: [{:user, "retained conversation B"}]}, id: :busy)

      pa = approval_for("session-a", "turn-a", "call-a")
      tabs = [named_fixture(1, "A", a), named_fixture(2, "B", b)]
      state = tabs |> base_state(1) |> connect_arrivals([a, b]) |> arrive(2, b) |> arrive(1, a)
      baseline = Minga.Test.AgentWorkflowDriver.chat_model(state)
      refute {1, {:user, "retained conversation B"}} in baseline.resident_messages

      state =
        AgentLifecycle.apply_session_snapshot(state, a, %{pending_approval: pa, error: "A only"})

      observe_sync()
      :ok = :sys.suspend(b)

      arrived =
        try do
          switch_conversation(state, 2)
        after
          :ok = :sys.resume(b)
        end

      assert_receive {:switch_calls, :unavailable, 1}

      assert %{
               lifecycle: :unavailable,
               resident_messages: messages,
               transcript_epoch: epoch,
               pending_question: nil,
               stop_target: nil,
               queue_target: nil
             } = Minga.Test.AgentWorkflowDriver.chat_model(arrived)

      assert {1, {:user, "retained conversation B"}} in messages
      refute {1, {:user, "outgoing conversation A"}} in messages
      assert epoch != baseline.transcript_epoch

      assert %{pending_approval: nil, error: nil} =
               TraditionalState.agent(arrived.shell_runtime.state)

      assert TranscriptFixture.messages(arrived.workspace.agent_ui.panel.transcript) == [
               {:user, "retained conversation B"}
             ]

      assert_receive {_, %{status: :idle}} = snapshot_reply, 1000
      pending = handle(arrived, snapshot_reply)
      assert_receive {:agent_event, ^b, {:editor_arrival_ready, _, _}} = fence, 1000
      recovered = handle(pending, fence)

      assert_receive {:switch_calls, :unchanged, 2}

      assert %{lifecycle: :conversation, transcript_epoch: ^epoch, resident_messages: ^messages} =
               Minga.Test.AgentWorkflowDriver.chat_model(recovered)

      assert recovered.workspace.agent_ui.panel.transcript ===
               arrived.workspace.agent_ui.panel.transcript
    end

    test "a delayed conversation capture keeps and then reattaches its exact restored child" do
      incoming = start_supervised!({StubServer, messages: [{:user, "Inspect delegated work"}]})
      record = "retained-peek-parent"
      identity = {record, {"request", "batch", "child"}}
      state = [fixture_conversation(2, incoming, record)] |> base_state(nil)
      viewport = Windows.active_struct(state.workspace.windows).viewport
      source = state.workspace.windows
      parent = Window.new_agent_chat(2, record, viewport, 1)
      peek = Window.new_subagent_peek(3, {2, identity}, viewport)
      {:ok, tree} = WindowTree.split(source.tree, 1, :vertical, 2)
      {:ok, tree} = WindowTree.split(tree, 2, :vertical, 3)
      windows = Windows.new(tree, 3, 4, Map.merge(source.map, %{2 => parent, 3 => peek}))
      state = put_in(state.workspace.windows, windows) |> connect_arrivals([incoming])

      :ok = :sys.suspend(incoming)

      waiting =
        try do
          state
          |> MingaEditor.Agent.ConversationWorkflow.rejoin_focused()
          |> MingaEditor.Agent.SubagentPeekWorkflow.resume_in_workspace()
        after
          :ok = :sys.resume(incoming)
        end

      assert {:ok, %{content: {:subagent_peek, {2, ^identity}}}} =
               Windows.fetch(waiting.workspace.windows, 3)

      assert waiting.workspace.windows.active == 2

      assert_receive {_, %{status: :idle}} = snapshot_reply, 1_000
      pending = handle(waiting, snapshot_reply)

      assert_receive {:agent_event, ^incoming, {:editor_arrival_ready, token, {snapshot, text}}},
                     1_000

      connection = %ConnectionSnapshot{
        target: ConnectionTarget.new(incoming, record, nil, make_ref()),
        credential_readiness: :checking,
        model_selection: nil,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      recovered =
        handle(
          pending,
          {:agent_event, incoming,
           {:editor_arrival_ready, token, {%{snapshot | connection: connection}, text}}}
        )

      assert recovered.agent_connection.peek_session.identity == identity

      assert {:ok, %{content: {:subagent_peek, {2, ^identity}}}} =
               Windows.fetch(recovered.workspace.windows, 3)
    end

    test "a queued click from a closed drawer does not navigate to a surviving child" do
      {state, child, _session, _connection} = drawer_with_inactive_parent()
      closed = TasksDrawerWorkflow.run(state, :tasks_back)
      assert Conversations.focused_id(closed) == nil

      next = TasksDrawerWorkflow.click(closed, child, "i")
      assert Conversations.focused_id(next) == nil
      refute TasksDrawerWorkflow.focused?(next)
    end

    for interruption <- [:reopen_drawer, :new_task_prompt] do
      test "an exact child activation cannot take focus from #{interruption} after its parent arrives" do
        {state, child, session, connection} = drawer_with_inactive_parent()
        pending = TasksDrawerWorkflow.click(state, child, "i")

        assert_receive {:agent_event, ^session, {:editor_arrival_ready, token, {snapshot, text}}},
                       1_000

        state =
          case unquote(interruption) do
            :reopen_drawer ->
              pending |> TasksDrawerWorkflow.run(:tasks_back) |> TasksDrawerWorkflow.open()

            :new_task_prompt ->
              TasksDrawerWorkflow.run(pending, :tasks_new)
          end

        expected_surface = if unquote(interruption) == :reopen_drawer, do: :tasks, else: :prompt

        recovered =
          handle(
            state,
            {:agent_event, session,
             {:editor_arrival_ready, token, {%{snapshot | connection: connection}, text}}}
          )

        assert %{surface: ^expected_surface} = FocusOwner.derive(recovered)

        assert Conversations.focused_id(recovered) == "inspect-parent"
      end
    end

    test "a delayed Ingest capture releases the frame at the original deadline" do
      a = start_supervised!({StubServer, []}, id: :outgoing)
      approval = approval_for("session-b", "turn-b", "call-b")

      b =
        start_supervised!(
          {StubServer, pending_approval: approval, display_status: :approval_waiting},
          id: :incoming
        )

      state =
        [named_fixture(1, "A", a), named_fixture(2, "B", b)]
        |> base_state(1)
        |> connect_arrivals([a, b])

      observe_sync()
      pending = switch_conversation(state, 2)
      assert_receive {:agent_event, ^b, {:editor_arrival_ready, token, _}} = capture, 1_000
      assert_receive {:agent_arrival_deadline, ^token} = deadline, 1_000

      waiting = handle(pending, deadline)
      assert_receive {:switch_calls, :unavailable, 2}
      assert %{lifecycle: :unavailable} = Minga.Test.AgentWorkflowDriver.chat_model(waiting)
      assert %{pending_approval: nil} = TraditionalState.agent(waiting.shell_runtime.state)

      recovered = handle(waiting, capture)
      assert %{lifecycle: :conversation} = Minga.Test.AgentWorkflowDriver.chat_model(recovered)

      assert %{pending_approval: %{approval: ^approval}} =
               TraditionalState.agent(recovered.shell_runtime.state)

      assert handle(recovered, deadline) === recovered
    end

    test "a late capture cannot update another conversation or a later visit to the same one" do
      a = start_supervised!({StubServer, []}, id: :outgoing)
      b = start_supervised!({StubServer, arrival_observer: self()}, id: :busy)
      p = approval_for("session-b", "turn-b", "call-p")
      q = approval_for("session-b", "turn-b", "call-q")

      state =
        [named_fixture(1, "A", a), named_fixture(2, "B", b)]
        |> base_state(1)
        |> connect_arrivals([a, b])

      observe_sync()
      first_visit = switch_conversation(state, 2)
      assert_receive {:capture_requested, ^b, old_token}
      assert_receive {:switch_calls, :unavailable, 2}
      assert %{lifecycle: :unavailable} = Minga.Test.AgentWorkflowDriver.chat_model(first_visit)

      away = arrive(first_visit, 1, a)
      assert_receive {:switch_calls, :changed, 2}
      :ok = GenServer.call(b, {:release_capture, %{pending_approval: p, error: "old error"}, []})
      assert_receive {:agent_event, ^b, {:editor_arrival_ready, ^old_token, _}} = old, 1000
      assert handle(away, old) === away

      returning = switch_conversation(away, 2)
      assert_receive {:capture_requested, ^b, new_token}
      refute new_token == old_token
      assert handle(returning, old) === returning

      pre_fence = [
        {:approval_pending, p},
        {:approval_resolved, p.target, :approve},
        {:approval_pending, q}
      ]

      snapshot = %{pending_approval: q, error: "current error", display_status: :approval_waiting}
      :ok = GenServer.call(b, {:release_capture, snapshot, pre_fence})

      for event <- pre_fence do
        assert_receive {:agent_event, ^b, ^event} = message, 1000

        assert %{pending_approval: nil, error: nil} =
                 TraditionalState.agent(handle(returning, message).shell_runtime.state)
      end

      assert_receive {:agent_event, ^b, {:editor_arrival_ready, ^new_token, _}} = current, 1000
      recovered = handle(returning, current)
      displayed = TraditionalState.agent(recovered.shell_runtime.state)
      assert displayed.pending_approval.approval == q
      assert displayed.error == "current error"
      assert_receive {:switch_calls, :changed, 2}
      retired = handle(recovered, {:agent_event, b, {:approval_resolved, q.target, :approve}})
      assert TraditionalState.agent(retired.shell_runtime.state).pending_approval == nil
    end

    test "a turn that finishes in the background shows idle on return and the next turn counts from zero" do
      a = start_supervised!({StubServer, []}, id: :foreground)
      b = start_supervised!({StubServer, []}, id: :background)

      state =
        [named_fixture(1, "A", a), named_fixture(2, "B", b)]
        |> base_state(1)
        |> connect_arrivals([a, b])
        |> arrive(2, b)
        |> handle({:agent_event, b, {:status_changed, :thinking}})
        |> handle(
          {:agent_event, b,
           {:tool_started, %MingaAgent.Event.ToolStart{tool_call_id: "read-1", name: "read_file"}}}
        )

      assert %{active_action: "Reading", tool_count: 1} =
               state.workspace.agent_ui.activity

      returned =
        state
        |> arrive(1, a)
        |> handle({:agent_event, b, {:tool_ended, tool_end("read-1", "read_file")}})
        |> handle({:agent_event, b, {:status_changed, :idle}})
        |> arrive(2, b)

      assert %{active_action: "", running_tools: running} =
               returned.workspace.agent_ui.activity

      assert map_size(running) == 0

      next = handle(returned, {:agent_event, b, {:status_changed, :thinking}})

      assert %{active_action: "Thinking", tool_count: 0} = next.workspace.agent_ui.activity
    end

    test "error recall stays with the volatile conversation after leaving a busy arrival" do
      a = start_supervised!({StubServer, []}, id: :outgoing)

      b =
        start_supervised!(
          {Session,
           provider: Minga.Test.SessionSlowMockProvider,
           provider_opts: [test_pid: self()],
           persist?: false,
           hooks_enabled?: false}
        )

      assert :ok = Session.send_prompt(b, "active turn")
      assert {:queued, :follow_up} = Session.queue_follow_up(b, "next turn")

      state =
        [named_fixture(1, "A", a), fixture_conversation(2, b, Session.session_id(b))]
        |> base_state(1)
        |> connect_arrivals([a, b])
        |> arrive(2, b)

      ui = MingaEditor.Agent.PromptBuffer.set_prompt_text(state.workspace.agent_ui, "draft B")
      state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
      state = arrive(state, 1, a)
      assert :ok = :sys.suspend(b)

      away =
        try do
          state
          |> switch_conversation(b)
          |> handle({:agent_event, b, {:error, "provider unavailable"}})
          |> arrive(1, a)
        after
          assert :ok = :sys.resume(b)
        end

      assert_receive {:volatile_queue_recalled, ^b, _, _, ["next turn"]} = recall, 1_000
      updated = handle(away, recall)
      assert MingaEditor.Agent.PromptBuffer.prompt_text(updated.workspace.agent_ui) == ""
      returned = arrive(updated, 2, b)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(returned.workspace.agent_ui) ==
               "next turn\n\ndraft B"

      assert Session.get_queued_messages(b) == {[], []}
    end

    test "a manual authorization offer survives an arrival and its canonical capture" do
      id = "record-b"
      b = start_supervised!({StubServer, arrival_observer: self()}, id: :busy)
      source = Window.new_empty_state(1, 24, 80)
      windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => source})

      state =
        []
        |> base_state(1)
        |> then(&put_in(&1.workspace.windows, windows))
        |> connect_arrivals([b])
        |> Conversations.open(Conversation.attach(Conversation.new(id, UIState.new()), b))
        |> Conversations.open_in_split(id)

      assert_receive {:capture_requested, ^b, token}
      target = Session.ConnectionTarget.new(b, id, nil, make_ref())
      operation = make_ref()

      connection = %Session.ConnectionSnapshot{
        target: target,
        conversation: make_ref(),
        credential_readiness: :unconfigured,
        model_selection: nil,
        provider_phase: :stopped,
        operation: {:connecting, operation},
        problem: nil
      }

      offer = %MingaAgent.OAuth.ManualReady{
        target: target,
        operation_ref: operation,
        worker: self(),
        flow_ref: make_ref(),
        url: "https://example.invalid/agent-authorization"
      }

      state = handle(state, {:agent_event, b, {:connection_changed, connection}})
      state = handle(state, {:agent_event, b, {:oauth_manual_requested, id, offer}})
      assert %{lifecycle: :unavailable} = Minga.Test.AgentWorkflowDriver.chat_model(state)

      assert %{authorization_url: url, target: ^target} =
               state.workspace.agent_ui.connection_prompt

      assert url == offer.url

      :ok = GenServer.call(b, {:release_capture, %{connection: connection}, []})
      assert_receive {:agent_event, ^b, {:editor_arrival_ready, ^token, _}} = fence, 1_000
      recovered = handle(state, fence)

      assert %{lifecycle: :conversation} = Minga.Test.AgentWorkflowDriver.chat_model(recovered)

      assert %{authorization_url: ^url, target: ^target} =
               recovered.workspace.agent_ui.connection_prompt
    end

    for count <- [100, 10_000] do
      test "local switch reads zero of #{count} unchanged entries and only changes made while away" do
        count = unquote(count)
        session_a = start_session(:session_a)
        session_b = start_session(:session_b)
        messages = for index <- 1..count, do: {:user, "B entry #{index}"}

        :sys.replace_state(session_b, fn source ->
          %{source | transcript: SourceTranscript.new(messages, DateTime.utc_now(), make_ref())}
        end)

        tabs = [
          fixture_conversation(1, session_a, Session.session_id(session_a)),
          fixture_conversation(2, session_b, Session.session_id(session_b))
        ]

        observe_sync()

        state =
          tabs
          |> base_state(1)
          |> connect_arrivals([session_a, session_b])
          |> arrive(2, session_b)

        assert_receive {:transcript_sync, :changed, ^count}
        retained = state.workspace.agent_ui.panel.transcript
        valid_cursor = retained.source_cursor
        assert valid_cursor != nil

        away = arrive(state, 1, session_a)
        assert_receive {:transcript_sync, :changed, _}

        back = arrive(away, 2, session_b)
        assert_receive {:transcript_sync, :unchanged, 0}
        assert back.workspace.agent_ui.panel.transcript === retained

        away = arrive(back, 1, session_a)
        assert_receive {:transcript_sync, :unchanged, 0}
        Session.add_system_message(session_b, "B received this while hidden")
        updated = arrive(away, 2, session_b)
        assert_receive {:transcript_sync, :changed, 1}
        assert updated.workspace.agent_ui.panel.transcript.source_cursor != valid_cursor

        assert {:system, "B received this while hidden", :info} in TranscriptFixture.messages(
                 updated.workspace.agent_ui.panel.transcript
               )
      end
    end

    test "metadata-only changes restyle from retained entries and strong source changes rebuild" do
      session = start_session(:primary)
      :ok = Session.send_prompt(session, "Only in the original conversation")
      observe_sync()

      state = base_state([named_fixture(1, "Agent", session)], 1)
      state = AgentLifecycle.sync_transcript(state) |> TranscriptSyncDriver.settle()
      assert_receive {:transcript_sync, :changed, count}
      original = state.workspace.agent_ui.panel.transcript

      :sys.replace_state(session, fn source ->
        Map.update!(source, :transcript, &SourceTranscript.touch(&1, DateTime.utc_now()))
      end)

      theme = state.appearance.theme
      theme = %{theme | syntax: Map.put(theme.syntax, :test_theme_marker, true)}
      state = state |> EditorState.apply_theme(theme) |> AgentLifecycle.restyle_transcript()
      refute_received {:transcript_sync, _, _}
      state = AgentLifecycle.sync_transcript(state) |> TranscriptSyncDriver.settle()
      assert_receive {:transcript_sync, :unchanged, 0}
      after_touch = state.workspace.agent_ui.panel.transcript
      assert after_touch.source_cursor != original.source_cursor
      assert after_touch.syntax == theme.syntax
      assert TranscriptFixture.messages(after_touch) == TranscriptFixture.messages(original)

      invalid = %Cursor{incarnation: nil, generation: 0, revision: 0}

      panel =
        Panel.install_transcript(
          state.workspace.agent_ui.panel,
          TranscriptProjection.advance_source_cursor(after_touch, invalid),
          :keep
        )

      state =
        state
        |> MingaEditor.Shell.Traditional.Workflow.install_agent_panel(panel)
        |> AgentLifecycle.sync_transcript()
        |> TranscriptSyncDriver.settle()

      assert_receive {:transcript_sync, :reset, ^count}

      assert TranscriptFixture.messages(state.workspace.agent_ui.panel.transcript) ==
               TranscriptFixture.messages(original)

      :ok = Session.new_session(session)
      :ok = Session.send_prompt(session, "Only in the replacement conversation")
      replaced = AgentLifecycle.sync_transcript(state) |> TranscriptSyncDriver.settle()
      assert_receive {:transcript_sync, :reset, _}
      messages = TranscriptFixture.messages(replaced.workspace.agent_ui.panel.transcript)
      assert {:user, "Only in the replacement conversation"} in messages
      refute {:user, "Only in the original conversation"} in messages

      :ok = stop_supervised(:primary)

      assert AgentLifecycle.sync_transcript(replaced) |> TranscriptSyncDriver.settle() ===
               replaced

      refute_received {:transcript_sync, _, _}
    end

    test "failed arriving snapshot never displays the outgoing Session's live state" do
      session_a = start_supervised!({StubServer, []})
      dead_session = spawn(fn -> :ok end)
      ref = Process.monitor(dead_session)
      assert_receive {:DOWN, ^ref, :process, ^dead_session, _}

      state =
        [named_fixture(1, "A", session_a), named_fixture(2, "B", dead_session)]
        |> base_state(1)
        |> connect_arrivals([session_a])

      observe_sync()
      target = Target.new("session-a", "request-a", "call-a")

      approval =
        ToolApproval.new(name: "read_file", tool_call_id: "call-a") |> ToolApproval.public(target)

      state =
        AgentLifecycle.apply_session_snapshot(state, session_a, %{
          status: :tool_executing,
          pending_approval: approval,
          error: "Only session A's error",
          active_tool_name: "read_file"
        })

      assert TraditionalState.agent(state.shell_runtime.state).pending_approval != nil
      arrived = switch_conversation(state, 2)
      displayed = TraditionalState.agent(arrived.shell_runtime.state)

      assert AgentState.status(displayed) == :idle
      assert is_nil(displayed.pending_approval)
      assert is_nil(displayed.error)
      assert is_nil(displayed.runtime.active_tool_name)
      assert_receive {:switch_calls, :unavailable, 1}
      assert %{lifecycle: :unavailable} = Minga.Test.AgentWorkflowDriver.chat_model(arrived)
    end

    test "sync_transcript preserves cached transcript when the session dies before cleanup" do
      pid = spawn(fn -> :ok end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      stale_message = {:assistant, "keep visible until cleanup"}

      state =
        [named_fixture(1, "Agent", pid)]
        |> base_state(1)
        |> install_fixture(
          TranscriptFixture.projection([stale_message], message_ids: [{7, stale_message}])
        )

      preserved = AgentLifecycle.sync_transcript(state) |> TranscriptSyncDriver.settle()
      projection = preserved.workspace.agent_ui.panel.transcript
      assert TranscriptProjection.line_at(projection, 0) == {7, stale_message, 0, :text}
      assert TranscriptProjection.visible_pair(projection, 7) == {7, stale_message}
    end

    test "an empty supplied remote transcript clears the prior display" do
      stale = TranscriptFixture.projection([{:assistant, "stale answer"}], display_start_index: 3)
      state = base_state([named_fixture(1, "Agent", nil)], 1) |> install_fixture(stale)
      cleared = AgentLifecycle.cache_messages(state, [])
      projection = cleared.workspace.agent_ui.panel.transcript

      assert TranscriptProjection.presentation(projection) == []
      assert projection.display_start == 0
    end

    test "an empty live remote attachment publishes setup guidance as credential readiness changes" do
      session = start_supervised!({StubServer, []})
      remote = named_fixture(2, "Remote", session)
      state = [remote] |> base_state(nil) |> connect_arrivals([session]) |> arrive(2, session)
      panel = state.workspace.agent_ui.panel

      state =
        state
        |> MingaEditor.Shell.Traditional.Workflow.install_agent_panel(
          Panel.set_credential_readiness(panel, :checking)
        )
        |> AgentLifecycle.cache_messages([])

      assert %{lifecycle: :conversation, resident_messages: checking} =
               Minga.Test.AgentWorkflowDriver.chat_model(state)

      setup_prompt = "Checking agent credentials and model availability..."
      assert Enum.any?(checking, &match?({_, {:system, ^setup_prompt, :info}}, &1))

      panel =
        state.workspace.agent_ui.panel
        |> Panel.set_model_name("unknown")
        |> Panel.set_credential_readiness(:unconfigured)

      updated =
        state
        |> MingaEditor.Shell.Traditional.Workflow.install_agent_panel(panel)
        |> AgentLifecycle.restyle_transcript()

      assert %{resident_messages: guidance} = Minga.Test.AgentWorkflowDriver.chat_model(updated)
      assert Enum.any?(guidance, &match?({_, {:system, "Pick a model" <> _, :info}}, &1))
    end

    test "restyling a retained answer uses the new palette without reading the Session" do
      message = {:assistant, "plain answer"}
      session = start_supervised!({StubServer, messages: [message]})

      state =
        base_state([named_fixture(1, "Agent", session)], 1)
        |> AgentLifecycle.sync_transcript()
        |> TranscriptSyncDriver.settle()

      theme = state.appearance.theme
      theme = %{theme | syntax: Map.put(theme.syntax, "variable", fg: 0x123456)}
      observe_sync()

      updated = state |> EditorState.apply_theme(theme) |> AgentLifecycle.restyle_transcript()

      assert [{1, ^message, {:markdown_blocks, [%{lines: [[{"plain answer", 0x123456, 0, 0}]]}]}}] =
               TranscriptProjection.presentation(updated.workspace.agent_ui.panel.transcript)

      refute_received {:transcript_sync, _, _}
    end

    test "an empty assistant message keeps its semantic spacer" do
      {:ok, session} = StubServer.start_link(messages: [{:assistant, ""}])
      state = base_state([named_fixture(1, "Agent", session)], 1)

      updated = AgentLifecycle.sync_transcript(state) |> TranscriptSyncDriver.settle()

      assert [{1, {:assistant, ""}, {:markdown_blocks, [%{kind: :spacer}]}}] =
               TranscriptProjection.presentation(updated.workspace.agent_ui.panel.transcript)
    end

    test "opening a conversation replaces the outgoing spinner and transcript presentation" do
      {:ok, incoming_session} =
        StubServer.start_link(
          status: :tool_executing,
          active_tool_name: "read_file",
          messages: [{:user, "incoming question"}, {:assistant, "incoming answer"}]
        )

      {_, id, _} = incoming = named_fixture(2, "Incoming", incoming_session)

      state =
        [incoming]
        |> base_state(nil)
        |> install_fixture(TranscriptFixture.projection([{:assistant, "Previous conversation"}]))

      outgoing_agent =
        %AgentState{}
        |> AgentState.set_status(:thinking)
        |> AgentState.start_spinner_timer()

      outgoing_spinner = outgoing_agent.spinner_timer

      shell_state =
        state.shell_runtime.state
        |> TraditionalState.replace_agent(outgoing_agent)

      state = %{
        state
        | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)
      }

      switched = state |> connect_arrivals([incoming_session]) |> arrive(2, incoming_session)
      agent = TraditionalState.agent(switched.shell_runtime.state)

      assert agent.spinner_timer != nil
      assert agent.spinner_timer != outgoing_spinner
      assert AgentState.status(agent) == :tool_executing
      assert agent.runtime.active_tool_name == "read_file"

      assert TranscriptFixture.messages(switched.workspace.agent_ui.panel.transcript) == [
               {:user, "incoming question"},
               {:assistant, "incoming answer"}
             ]

      _cleaned =
        MingaEditor.Shell.Traditional.Workflow.install_agent_spinner_stop(switched)

      drain_spinner_ticks()
      refute_receive :agent_spinner_tick, 150

      switched_away = MingaEditor.Agent.ConversationWorkflow.close_visible(switched)
      assert {:ok, %Conversation{ui: stashed}} = Conversations.fetch(switched_away, id)

      assert TranscriptFixture.messages(stashed.panel.transcript) == [
               {:user, "incoming question"},
               {:assistant, "incoming answer"}
             ]
    end

    test "opening a background conversation rebuilds its semantic transcript cache" do
      {:ok, background_session} =
        StubServer.start_link(
          messages: [
            {:user, "inspect background session"},
            {:assistant, "unique background answer"}
          ]
        )

      {_, id, _} = background = named_fixture(2, "Background", background_session)

      state =
        [background]
        |> base_state(nil)
        |> install_fixture(TranscriptFixture.projection([{:assistant, "stale answer"}]))

      switched = state |> connect_arrivals([background_session]) |> arrive(2, background_session)

      active_window =
        Map.fetch!(switched.workspace.windows.map, switched.workspace.windows.active)

      assert Conversations.session(switched) == background_session
      assert {:agent_chat, ^id} = active_window.content

      assert TranscriptFixture.messages(switched.workspace.agent_ui.panel.transcript) == [
               {:user, "inspect background session"},
               {:assistant, "unique background answer"}
             ]

      assert %{visible?: true, lifecycle: :conversation, prompt: ""} =
               Minga.Test.AgentWorkflowDriver.chat_model(switched)
    end
  end

  defp install_fixture(state, projection) do
    panel = Panel.install_transcript(state.workspace.agent_ui.panel, projection, :keep)
    MingaEditor.Shell.Traditional.Workflow.install_agent_panel(state, panel)
  end

  @spec drain_spinner_ticks() :: :ok
  defp drain_spinner_ticks do
    receive do
      :agent_spinner_tick -> drain_spinner_ticks()
    after
      0 -> :ok
    end
  end
end
