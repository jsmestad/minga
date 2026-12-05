defmodule MingaEditor.Agent.EventRoutingTest do
  @moduledoc "Verifies named conversation event ownership and active input under concurrent agent edits."

  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.DiffReview
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.Events
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Input.Router
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaAgent.Event
  alias MingaAgent.Session
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.ToolApproval.Preview, as: ApprovalPreview
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State.{Conversation, Conversations, Remote}
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias Minga.Test.ScopedInputHelpers
  alias MingaEditor.Session.State, as: SessionState

  defp event_state(agent) do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{backend: :gui, port_manager: nil},
      workspace: %SessionState{agent_ui: UIState.new()},
      shell_runtime:
        Runtime.new(
          Runtime.default_entry(),
          TraditionalState.replace_agent(%TraditionalState{}, agent)
        )
    }
  end

  defp tool_event_state(session) do
    event_state(%AgentState{})
    |> ScopedInputHelpers.mount_conversation(session, "A")
  end

  defp fake_session_pid do
    pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> if Process.alive?(pid), do: send(pid, :stop) end)
    pid
  end

  test "background status and approval retirement do not touch the foreground conversation" do
    session_a = fake_session_pid()
    session_b = fake_session_pid()
    target = ApprovalTarget.new("A", "request", "tool")

    public =
      PublicApproval.new(target, "shell", %{}, ApprovalPreview.new(:command, "Check", ["pwd"]))

    approval = PendingApproval.new(session_a, public)

    state =
      %AgentState{}
      |> AgentState.set_pending_approval(approval)
      |> event_state()
      |> ScopedInputHelpers.mount_conversation(session_a, "A")
      |> Conversations.open(
        Conversation.new("B", UIState.new())
        |> Conversation.attach(session_b)
      )

    assert {:noreply, updated} =
             MingaEditor.handle_info(
               {:agent_event, session_b, {:display_status_changed, :thinking}},
               state
             )

    assert {:ok, %Conversation{status: :thinking}} = Conversations.fetch(updated, "B")
    assert Conversations.fetch(updated, "A") == Conversations.fetch(state, "A")
    assert Conversations.focused_id(updated) == "A"

    assert {:noreply, updated} =
             MingaEditor.handle_info(
               {:agent_event, session_b, {:approval_resolved, target, :approve}},
               updated
             )

    assert TraditionalState.agent(updated.shell_runtime.state).pending_approval == approval
  end

  describe "Agent.Events.dispatch/3 model selection" do
    test "installs an accepted exact selection in the foreground panel" do
      selection =
        ModelSelectionFixture.selection(
          display_name: "Accepted Model",
          model_provider: "openai",
          reasoning: %{
            effort: "high",
            options: ["off", "low", "medium", "high"]
          }
        )

      state =
        Events.dispatch(event_state(%AgentState{}), self(), {:model_selection_changed, selection})

      assert state.workspace.agent_ui.panel.model_name == "Accepted Model"
      assert state.workspace.agent_ui.panel.provider_name == "openai"
      assert state.workspace.agent_ui.panel.thinking_level == "high"

      assert state.workspace.agent_ui.toast == %{
               message:
                 "Model activated: Accepted Model via openai/#{selection.route.execution.wire_protocol}",
               icon: "✓",
               level: :info
             }
    end

    test "does not replace the visible model when an exact selection is rejected" do
      selection = ModelSelectionFixture.selection(display_name: "Rejected Model")

      state =
        event_state(%AgentState{})
        |> then(fn state ->
          ui = UIState.set_model_name(state.workspace.agent_ui, "Active Model")
          MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
        end)
        |> Events.dispatch(
          self(),
          {:model_selection_rejected, selection, "The model is unavailable"}
        )

      assert state.workspace.agent_ui.panel.model_name == "Active Model"

      assert state.workspace.agent_ui.toast == %{
               message: "The model is unavailable",
               icon: "✗",
               level: :error
             }
    end
  end

  describe "Agent.Events.dispatch/3 tool status" do
    test "finishing the newer tool reveals the call that survived a provider error" do
      {:ok, session} = start_supervised({Session, provider_opts: []})
      :ok = Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "route tool events")
      :erlang.trace(session, true, [:receive, {:tracer, self()}])

      state = tool_event_state(session)

      Minga.Test.SessionCase.send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "alpha", args: %{}}
      )

      assert_receive {:agent_event, ^session,
                      {:tool_started,
                       %Event.ToolStart{tool_call_id: "tc1", name: "alpha", args: %{}}} = started},
                     5_000

      state = Events.dispatch(state, session, started)

      assert AgentState.active_tool_name(
               MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
             ) == "alpha"

      Minga.Test.SessionCase.send_provider_event(
        session,
        %Event.Error{kind: :tool_error, message: "A recoverable provider error"}
      )

      assert_receive {:agent_event, ^session, {:status_changed, :error} = status}, 5_000
      assert_receive {:agent_event, ^session, {:error, _message} = error}, 5_000

      state = state |> Events.dispatch(session, status) |> Events.dispatch(session, error)
      assert state.workspace.agent_ui.activity.active_action == "Running alpha"

      Minga.Test.SessionCase.send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc2", name: "beta", args: %{}}
      )

      assert_receive {:agent_event, ^session,
                      {:tool_started,
                       %Event.ToolStart{tool_call_id: "tc2", name: "beta", args: %{}}} = started},
                     5_000

      state = Events.dispatch(state, session, started)

      assert AgentState.active_tool_name(TraditionalState.agent(state.shell_runtime.state)) ==
               "beta"

      beta_end = %Event.ToolEnd{
        tool_call_id: "tc2",
        name: "beta",
        result: "output",
        outcome: :complete
      }

      Minga.Test.SessionCase.send_provider_event(session, beta_end)

      assert_receive {:agent_event, ^session,
                      {:tool_ended, %Event.ToolEnd{tool_call_id: "tc2"}} = ended},
                     5_000

      state = Events.dispatch(state, session, ended)

      assert AgentState.active_tool_name(TraditionalState.agent(state.shell_runtime.state)) ==
               "alpha"

      assert state.workspace.agent_ui.activity.active_action == "Running alpha"

      alpha_end = %Event.ToolEnd{
        tool_call_id: "tc1",
        name: "alpha",
        result: "contents",
        outcome: :complete
      }

      Minga.Test.SessionCase.send_provider_event(session, alpha_end)

      assert_receive {:agent_event, ^session,
                      {:tool_ended, %Event.ToolEnd{tool_call_id: "tc1"}} = ended},
                     5_000

      state = Events.dispatch(state, session, ended)
      assert AgentState.active_tool_name(TraditionalState.agent(state.shell_runtime.state)) == nil

      trace_barrier = :erlang.trace_delivered(session)
      assert_receive {:trace_delivered, ^session, ^trace_barrier}
      refute_received {:trace, ^session, :receive, {:"$gen_call", _from, :editor_snapshot}}
    end

    test "a crashed provider retires its exact running tool before reporting the failure" do
      session = start_supervised!({Session, provider_opts: [], provider_restart_max_attempts: 0})
      :ok = Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "run a tool")
      provider = Session.get_provider(session)
      :erlang.trace(session, true, [:receive, {:tracer, self()}])

      Minga.Test.SessionCase.send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "crashed-tool", name: "alpha", args: %{}}
      )

      assert_receive {:agent_event, ^session,
                      {:tool_started,
                       %Event.ToolStart{tool_call_id: "crashed-tool", name: "alpha", args: %{}}} =
                        started},
                     5_000

      state = Events.dispatch(tool_event_state(session), session, started)
      assert state.workspace.agent_ui.activity.active_action == "Running alpha"

      Process.exit(provider, :kill)

      assert_receive {:agent_event, ^session, {event, payload}}
                     when event == :tool_interrupted or
                            (event == :status_changed and payload == :error),
                     5_000

      assert {event, payload} == {:tool_interrupted, "crashed-tool"}
      interrupted = {event, payload}
      assert_receive {:agent_event, ^session, {:status_changed, :error} = status}, 5_000
      state = state |> Events.dispatch(session, interrupted) |> Events.dispatch(session, status)
      assert state.workspace.agent_ui.activity.active_action == ""
      assert AgentState.active_tool_name(TraditionalState.agent(state.shell_runtime.state)) == nil

      trace_barrier = :erlang.trace_delivered(session)
      assert_receive {:trace_delivered, ^session, ^trace_barrier}
      refute_received {:trace, ^session, :receive, {:"$gen_call", _from, :editor_snapshot}}
    end

    test "tool_started and tool_ended update an editor without an agent session" do
      state = event_state(%AgentState{})

      event = %Event.ToolStart{tool_call_id: "no-session-tool", name: "read_file"}
      state = Events.dispatch(state, self(), {:tool_started, event})

      assert AgentState.active_tool_name(
               MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
             ) == "read_file"

      event = %Event.ToolEnd{
        tool_call_id: "no-session-tool",
        name: "read_file",
        result: "contents",
        outcome: :complete
      }

      state = Events.dispatch(state, self(), {:tool_ended, event})

      assert AgentState.active_tool_name(
               MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
             ) == nil
    end

    test "status_changed clears active_tool_name outside tool execution" do
      agent = %AgentState{} |> AgentState.set_active_tool_name("read_file")
      state = event_state(agent)

      state = Events.dispatch(state, self(), {:status_changed, :tool_executing})

      assert AgentState.active_tool_name(
               MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
             ) == "read_file"

      state = Events.dispatch(state, self(), {:status_changed, :idle})

      assert AgentState.active_tool_name(
               MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
             ) == nil
    end

    test "context usage while busy defers auto-compaction" do
      session = fake_session_pid()
      agent = %AgentState{} |> AgentState.set_status(:thinking)

      state = event_state(agent) |> ScopedInputHelpers.mount_conversation(session, "A")

      state = Events.dispatch(state, session, {:context_usage, 95, 100, nil, :estimated})
      assert state.workspace.agent_ui.compaction.execution == {:deferred, 95}
      assert state.workspace.agent_ui.compaction.threshold == :fresh
    end
  end

  describe "background writes through Events and input routing" do
    test "the next character edits the human buffer, not the arriving diff" do
      state = background_input_state(keymap_scope: :editor)
      buffer = state.workspace.buffers.active
      BufferProcess.move_to(buffer, {0, 6})
      workspace = SessionState.transition_mode(state.workspace, :insert)
      state = %{state | workspace: workspace}

      state =
        Events.dispatch(
          state,
          self(),
          {:file_changed, "/tmp/agent-b.ex", "b0", "b1", "b1", "edit"}
        )

      assert BufferProcess.cursor(buffer) == {0, 6}

      state = Router.route_key(state, ?x, 0)

      assert BufferProcess.content(buffer) == "hello xworld"
      assert BufferProcess.cursor(buffer) == {0, 7}
      assert PromptBuffer.prompt_text(state.workspace.agent_ui) == ""
      assert_retained_review(state, "/tmp/agent-b.ex", "b0", "b1")
    end

    test "normal, working, waiting, failed and recovered writes keep typing in the draft" do
      for status <- [:idle, :thinking, :tool_executing, :error, :idle] do
        state =
          background_input_state(
            keymap_scope: :agent,
            agentic_active: true,
            panel_visible: true,
            input_focused: true
          )

        prompt = state.workspace.agent_ui.panel.prompt_buffer
        [buffer] = state.workspace.buffers.list
        BufferProcess.insert_text(prompt, "draft ")
        state = Events.dispatch(state, self(), {:status_changed, status})
        ui = UIState.scroll_down(state.workspace.agent_ui, 7)
        state = TraditionalWorkflow.install_agent_ui(state, ui)

        state =
          Events.dispatch(
            state,
            self(),
            {:file_changed, "/tmp/agent-b.ex", "b0", "b1", "b1", "edit"}
          )

        assert PromptBuffer.input_cursor(state.workspace.agent_ui) == {0, 6}
        assert state.workspace.agent_ui.panel.scroll == ui.panel.scroll
        state = Router.route_key(state, ?x, 0)
        assert PromptBuffer.prompt_text(state.workspace.agent_ui) == "draft x"
        assert BufferProcess.content(buffer) == "hello world"
        assert_retained_review(state, "/tmp/agent-b.ex", "b0", "b1")
      end
    end

    test "each file Minga's tools change becomes the task's current file, for the modeline" do
      pid = self()

      connection = %MingaAgent.Session.ConnectionSnapshot{
        target: MingaAgent.Session.ConnectionTarget.new(pid, "task-7", nil, make_ref()),
        conversation: make_ref(),
        credential_readiness: :checking,
        model_selection: nil,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }

      state = background_input_state(keymap_scope: :agent, agentic_active: true)
      ui = UIState.project_connection(state.workspace.agent_ui, connection)

      state =
        state
        |> TraditionalWorkflow.install_agent_ui(ui)
        |> Events.dispatch(pid, {:file_changed, "/tmp/agent-a.ex", "a0", "a1", "t1", "edit"})
        |> Events.dispatch(pid, {:file_changed, "/tmp/agent-b.ex", "b0", "b1", "t2", "edit"})

      task = Minga.Buffer.Author.minga("task-7")
      activity = state.workspace.agent_ui.activity
      identity = Minga.Buffer.file_identity("/tmp/agent-b.ex")
      assert Activity.current_file(activity, task) == {identity, "/tmp/agent-b.ex"}
      assert activity.task_files.author == task
      assert MingaEditor.StatusBar.Data.from_state(state).common.minga_file == "/tmp/agent-b.ex"

      # A new task on the same Session process names nothing until it edits a file of its own.
      next = %{
        connection
        | target: MingaAgent.Session.ConnectionTarget.new(pid, "task-8", nil, make_ref())
      }

      state =
        TraditionalWorkflow.install_agent_ui(
          state,
          UIState.project_connection(state.workspace.agent_ui, next)
        )

      assert MingaEditor.StatusBar.Data.from_state(state).common.minga_file == nil
    end

    test "same-process conversation restore clears the old review and ignores a queued file change" do
      pid = self()
      path = "/tmp/agent-a.ex"

      connection = %MingaAgent.Session.ConnectionSnapshot{
        target: MingaAgent.Session.ConnectionTarget.new(pid, "conversation-a", nil, make_ref()),
        conversation: make_ref(),
        credential_readiness: :checking,
        model_selection: nil,
        provider_phase: :stopped,
        operation: :idle,
        problem: nil
      }

      state = background_input_state(keymap_scope: :agent, agentic_active: true)
      ui = UIState.project_connection(state.workspace.agent_ui, connection)
      stale = {:file_changed, connection.conversation, path, "a0", "a1", "a1", "edit"}

      state =
        state
        |> TraditionalWorkflow.install_agent_ui(ui)
        |> Events.dispatch(pid, stale)

      assert_retained_review(state, path, "a0", "a1")

      restored = %{
        connection
        | target: MingaAgent.Session.ConnectionTarget.new(pid, "conversation-a", nil, make_ref()),
          conversation: make_ref()
      }

      ui = UIState.project_connection(state.workspace.agent_ui, restored)
      state = state |> TraditionalWorkflow.install_agent_ui(ui) |> Events.dispatch(pid, stale)
      assert EditTimeline.file_summaries(state.workspace.agent_ui.edit_timeline) == []
    end

    test "another file's revisions keep the retained changes while navigation stays in chat" do
      state =
        background_input_state(
          keymap_scope: :agent,
          agentic_active: true
        )
        |> Events.dispatch(self(), {:file_changed, "/tmp/agent-a.ex", "a0", "a1", "a1", "edit"})

      state =
        state
        |> Events.dispatch(self(), {:file_changed, "/tmp/agent-b.ex", "b0", "b1", "b1", "edit"})
        |> Events.dispatch(self(), {:file_changed, "/tmp/agent-b.ex", "b1", "b2", "b2", "edit"})

      assert_retained_review(state, "/tmp/agent-a.ex", "a0", "a1")
      assert_retained_review(state, "/tmp/agent-b.ex", "b0", "b2")

      assert EditTimeline.content_at(
               state.workspace.agent_ui.edit_timeline,
               "/tmp/agent-b.ex",
               0
             ) ==
               {:ok, "b1"}

      # The next navigation key still belongs to the chat being read, not the diff.
      offset = state.workspace.agent_ui.panel.scroll.offset
      state = Router.route_key(state, ?j, 0)
      assert state.workspace.agent_ui.panel.scroll.offset == offset + 1
    end

    test "a newer same-file revision is retained without redirecting input" do
      state =
        background_input_state(keymap_scope: :editor)
        |> Events.dispatch(self(), {:file_changed, "/tmp/agent-a.ex", "a0", "a1", "a1", "edit"})

      workspace = SessionState.transition_mode(state.workspace, :insert)
      state = %{state | workspace: workspace}

      state =
        Events.dispatch(
          state,
          self(),
          {:file_changed, "/tmp/agent-a.ex", "a1", "a2", "a2", "edit"}
        )

      state = Router.route_key(state, ?x, 0)
      assert BufferProcess.content(state.workspace.buffers.active) == "xhello world"
      assert_retained_review(state, "/tmp/agent-a.ex", "a0", "a2")
    end

    test "streaming a hundred changed files retains every edit while the human keeps typing" do
      state = background_input_state(keymap_scope: :editor)
      workspace = SessionState.transition_mode(state.workspace, :insert)
      state = %{state | workspace: workspace}

      state =
        Enum.reduce(1..100, state, fn index, state ->
          path = "/tmp/agent-burst-#{index}.ex"

          state =
            state
            |> Events.dispatch_batch([{:text_delta, "stream #{index}"}])
            |> Events.dispatch(
              self(),
              {:file_changed, path, "original #{index}", "first #{index}", "first-#{index}",
               "edit"}
            )
            |> Events.dispatch(
              self(),
              {:file_changed, path, "first #{index}", "latest #{index}", "latest-#{index}",
               "edit"}
            )

          Router.route_key(state, ?x, 0)
        end)

      assert BufferProcess.content(state.workspace.buffers.active) ==
               String.duplicate("x", 100) <> "hello world"

      timeline = state.workspace.agent_ui.edit_timeline
      assert length(EditTimeline.file_summaries(timeline)) == 100

      for index <- 1..100 do
        path = "/tmp/agent-burst-#{index}.ex"
        assert EditTimeline.entry_count(timeline, path) == 2
        assert EditTimeline.content_at(timeline, path, 0) == {:ok, "first #{index}"}
        assert EditTimeline.content_at(timeline, path, 1) == {:ok, "latest #{index}"}
        assert_retained_review(state, path, "original #{index}", "latest #{index}")
      end
    end

    test "a dirty remote buffer keeps the next character and retains the agent conflict for review" do
      state = background_input_state(keymap_scope: :editor)
      buffer = state.workspace.buffers.active
      BufferProcess.insert_text(buffer, "human ")
      cursor = BufferProcess.cursor(buffer)
      remote = Remote.put_buffer(state.remote, "remote-server", "/tmp/agent-remote.ex", buffer)
      workspace = SessionState.transition_mode(state.workspace, :insert)
      state = %{state | remote: remote, workspace: workspace}

      state =
        Events.dispatch(
          state,
          self(),
          {:file_changed, "/tmp/agent-remote.ex", "original", "agent edit", "remote", "edit"}
        )

      assert TraditionalState.modal(state.shell_runtime.state) == :none
      assert BufferProcess.cursor(buffer) == cursor
      assert Remote.buffer(state.remote, "remote-server", "/tmp/agent-remote.ex") == buffer

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) =~
               "Review agent changes or keep editing"

      assert_retained_review(state, "/tmp/agent-remote.ex", "original", "agent edit")

      state = Router.route_key(state, ?x, 0)
      assert BufferProcess.content(buffer) == "human xhello world"
      assert BufferProcess.dirty?(buffer)
      refute Conversations.focused_id(state)
    end

    test "approval arrival preserves the draft and intervening writes retain the bound approval" do
      state =
        background_input_state(
          keymap_scope: :agent,
          agentic_active: true,
          panel_visible: true,
          input_focused: true
        )

      approval =
        PublicApproval.new(
          ApprovalTarget.new("background-session", "admitted-request", "approval"),
          "shell",
          %{"command" => "pwd"},
          ApprovalPreview.new(:command, "pwd", ["pwd"])
        )

      state =
        Events.dispatch(
          state,
          self(),
          {:file_changed, "/tmp/agent-a.ex", "a0", "a1", "a1", "edit"}
        )

      assert state.workspace.agent_ui.panel.input_focused
      state = Events.dispatch(state, self(), {:approval_pending, approval})
      assert state.workspace.agent_ui.panel.input_focused

      state =
        Events.dispatch(
          state,
          self(),
          {:file_changed, "/tmp/agent-b.ex", "b0", "b1", "b1", "edit"}
        )

      assert state.workspace.agent_ui.panel.input_focused

      assert %PendingApproval{session_pid: session, approval: ^approval} =
               TraditionalState.agent(state.shell_runtime.state).pending_approval

      assert session == self()

      assert_retained_review(state, "/tmp/agent-a.ex", "a0", "a1")
      assert_retained_review(state, "/tmp/agent-b.ex", "b0", "b1")
    end

    test "a failed remote reload logs file context and retains the edit without diverting typing" do
      dead = spawn(fn -> :ok end)
      monitor = Process.monitor(dead)
      assert_receive {:DOWN, ^monitor, :process, ^dead, _reason}

      state = background_input_state(keymap_scope: :editor)
      remote = Remote.put_buffer(state.remote, "unavailable-server", "/tmp/agent-remote.ex", dead)
      workspace = SessionState.transition_mode(state.workspace, :insert)
      state = %{state | remote: remote, workspace: workspace}

      {state, log} =
        ExUnit.CaptureLog.with_log(fn ->
          Events.dispatch(
            state,
            self(),
            {:file_changed, "/tmp/agent-remote.ex", "old", "new", "remote", "edit"}
          )
        end)

      assert log =~ "/tmp/agent-remote.ex"

      state = Router.route_key(state, ?x, 0)
      assert BufferProcess.content(state.workspace.buffers.active) == "xhello world"
      assert_retained_review(state, "/tmp/agent-remote.ex", "old", "new")
    end
  end

  # Materialize the retained review through its public consumer contract, without
  # relying on background arrival to select it. Explicit Review UI is covered separately.
  defp retained_review(state, path) do
    timeline = state.workspace.agent_ui.edit_timeline
    index = EditTimeline.entry_count(timeline, path) - 1
    assert {:ok, content} = EditTimeline.content_at(timeline, path, index)
    DiffReview.from_hunks(path, content, EditTimeline.cumulative_hunks(timeline, path))
  end

  defp assert_retained_review(state, path, before_content, after_content) do
    review = retained_review(state, path)
    assert %DiffReview{path: ^path} = review
    assert DiffReview.original_lines(review) == String.split(before_content, "\n")
    assert DiffReview.materialized_lines(review) == String.split(after_content, "\n")
  end

  defp background_input_state(opts) do
    state = Minga.Test.ScopedInputHelpers.base_state(opts)
    # This suite drives the public input/event owners, not a live frontend.
    # The generic input fixture's self() port cannot answer renderer calls.
    %{state | frontend: %MingaEditor.State.Frontend{backend: :gui, port_manager: nil}}
  end
end
