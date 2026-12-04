defmodule MingaEditor.Agent.FocusedEventWorkflowsTest do
  use Minga.Test.SessionCase, async: true

  alias Minga.Test.TranscriptSyncDriver
  alias MingaEditor.Agent.Compaction
  alias Minga.Git
  alias Minga.Test.{ScopedInputHelpers, TranscriptFixture}
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.FileChange
  alias MingaEditor.Agent.FileEventWorkflow
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.SessionEventWorkflow
  alias MingaEditor.Agent.StatusEventWorkflow
  alias MingaEditor.Agent.StreamEventWorkflow
  alias MingaEditor.Agent.ToolEventWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Compaction, as: CompactionState
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Shell.Registry, as: ShellRegistry
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.Session.State, as: SessionState
  alias MingaAgent.Session
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaEditor.Test.FakeShell

  test "status workflow preserves an unpinned transcript before installing a render" do
    state =
      event_state()
      |> TraditionalWorkflow.install_agent_ui(UIState.new() |> UIState.scroll_down(7))

    state = StatusEventWorkflow.status_changed(state, :thinking)

    assert TraditionalState.agent(state.shell_runtime.state).runtime.status == :thinking
    refute state.workspace.agent_ui.panel.scroll.pinned
    assert state.workspace.agent_ui.panel.scroll.offset == 7
    assert state.workspace.agent_ui.activity.active_action == "Thinking"
    assert RenderCorrelation.scheduled?(state.render.render_correlation)
  end

  test "context usage remains shell-generic when the active shell is not Traditional" do
    entry = Entry.builtin!(:fake, FakeShell, "Fake", "Fake shell", false)
    shell_state = Map.put(FakeShell.init([]), :session, self())
    state = %{event_state() | shell_runtime: Runtime.new(entry, shell_state)}

    updated = StatusEventWorkflow.context_usage(state, 90, 100)

    assert updated.workspace.agent_ui.panel.context_estimate == 90
    assert RenderCorrelation.scheduled?(updated.render.render_correlation)
    assert Runtime.state(updated.shell_runtime) == shell_state
  end

  test "stream workflow applies one bounded batch transition and one render" do
    state = event_state()

    state =
      StreamEventWorkflow.batch(state, [
        {:text_delta, "one"},
        {:thinking_delta, "two"},
        {:tool_update, "tc", "shell", "partial"}
      ])

    assert state.workspace.agent_ui.panel.transcript.version == 1
    assert RenderCorrelation.scheduled?(state.render.render_correlation)
  end

  test "live-session stream batches synchronize the transcript once" do
    {:ok, session} = start_supervised({Session, provider_opts: []})
    :ok = Session.seed_messages(session, [{:assistant, "Live streamed answer"}])
    state = event_state(session)

    state =
      StreamEventWorkflow.batch(state, [{:text_delta, "Live streamed answer"}])
      |> TranscriptSyncDriver.settle()

    assert {:assistant, "Live streamed answer"} in Minga.Test.TranscriptFixture.messages(
             state.workspace.agent_ui.panel.transcript
           )

    assert state.workspace.agent_ui.panel.transcript.version == 1
    assert RenderCorrelation.scheduled?(state.render.render_correlation)
  end

  test "changed transcript reaches the conversation without another Session read" do
    {:ok, session} = start_supervised({Session, provider_opts: []})

    :ok =
      Session.seed_messages(session, [
        {:user, "Find the first failing check\nMore detail"},
        {:assistant, "Summarize focused workflows\nMore detail"}
      ])

    state = event_state(session)
    :erlang.trace(session, true, [:receive, {:tracer, self()}])
    state = state |> StreamEventWorkflow.messages_changed() |> TranscriptSyncDriver.settle()
    trace_barrier = :erlang.trace_delivered(session)
    assert_receive {:trace_delivered, ^session, ^trace_barrier}
    refute_received {:trace, ^session, :receive, {:"$gen_call", _from, :messages}}

    assert {:assistant, "Summarize focused workflows\nMore detail"} in TranscriptFixture.messages(
             state.workspace.agent_ui.panel.transcript
           )
  end

  test "queue changes schedule the updated conversation presentation" do
    {:ok, session} = start_supervised({Session, provider_opts: []})
    state = event_state(session)

    for kind <- [:steering, :follow_up] do
      updated = SessionEventWorkflow.prompt_queued(state, session, "q3\nMore detail", kind)

      assert RenderCorrelation.scheduled?(updated.render.render_correlation)
    end
  end

  test "a completed read clears its running activity" do
    state = event_state()

    state = ToolEventWorkflow.started(state, "tc1", "read_file", %{"path" => "lib/a.ex"})

    assert AgentState.active_tool_name(TraditionalState.agent(state.shell_runtime.state)) ==
             "read_file"

    state =
      ToolEventWorkflow.ended(state, %MingaAgent.Event.ToolEnd{
        tool_call_id: "tc1",
        name: "read_file",
        result: "contents",
        outcome: :complete
      })

    assert AgentState.active_tool_name(TraditionalState.agent(state.shell_runtime.state)) == nil
  end

  test "unsuccessful file and directory tools clear their running activity" do
    for {name, args} <- [
          {"read_file", %{"path" => "lib/a.ex"}},
          {"list_directory", %{"path" => "lib"}}
        ],
        outcome <- [:denied, :cancelled, :error] do
      started = ToolEventWorkflow.started(event_state(), "rejected", name, args)

      finished =
        ToolEventWorkflow.ended(started, %MingaAgent.Event.ToolEnd{
          tool_call_id: "rejected",
          name: name,
          result: "The tool did not produce file contents or directory entries",
          outcome: outcome,
          is_error: true
        })

      assert AgentState.active_tool_name(TraditionalState.agent(finished.shell_runtime.state)) ==
               nil
    end
  end

  test "interruption clears the running shell action" do
    state = ToolEventWorkflow.started(event_state(), "tc1", "shell", %{"command" => "mix test"})

    assert state.workspace.agent_ui.activity.active_action == "Running `mix test`"

    state = ToolEventWorkflow.interrupted(state, "tc1")

    assert state.workspace.agent_ui.activity.active_action == "Thinking"
    assert AgentState.active_tool_name(TraditionalState.agent(state.shell_runtime.state)) == nil
    assert RenderCorrelation.scheduled?(state.render.render_correlation)
  end

  test "tools update activity until completion" do
    for {tool, args, result} <- [
          {"shell", %{"command" => "mix test"}, "3 tests"},
          {"read_file", %{"path" => "other.ex"}, "other contents"},
          {"list_directory", %{"path" => "."}, "a.ex\nb.ex"}
        ] do
      state = event_state()
      started = ToolEventWorkflow.started(state, "tc1", tool, args)

      assert AgentState.active_tool_name(TraditionalState.agent(started.shell_runtime.state)) ==
               tool

      ended =
        ToolEventWorkflow.ended(started, %MingaAgent.Event.ToolEnd{
          tool_call_id: "tc1",
          name: tool,
          result: result,
          outcome: :complete
        })

      assert AgentState.active_tool_name(TraditionalState.agent(ended.shell_runtime.state)) == nil
    end
  end

  test "file workflow records cumulative hunks and schedules a render" do
    state = event_state()

    state = FileEventWorkflow.changed(state, file_change("/tmp/a.ex", "before", "after", "tc1"))
    timeline = state.workspace.agent_ui.edit_timeline

    assert EditTimeline.cumulative_hunks(timeline, "/tmp/a.ex") ==
             Git.diff_lines(["before"], ["after"])

    assert [entry] = timeline.entries["/tmp/a.ex"]
    assert entry.tool_call_id == "tc1"
    assert RenderCorrelation.scheduled?(state.render.render_correlation)
  end

  test "successive writes to one file retain all revisions despite another file's write" do
    state =
      event_state()
      |> FileEventWorkflow.changed(file_change("/tmp/a.ex", "a0", "a1", "tc1"))
      |> FileEventWorkflow.changed(file_change("/tmp/b.ex", "b0", "b1", "tc2"))
      |> FileEventWorkflow.changed(file_change("/tmp/a.ex", "a1", "a2", "tc3"))

    timeline = state.workspace.agent_ui.edit_timeline
    assert {:ok, "a1"} = EditTimeline.content_at(timeline, "/tmp/a.ex", 0)
    assert {:ok, "a2"} = EditTimeline.content_at(timeline, "/tmp/a.ex", 1)
    assert EditTimeline.cumulative_hunks(timeline, "/tmp/a.ex") == Git.diff_lines(["a0"], ["a2"])
    assert {:ok, "b1"} = EditTimeline.content_at(timeline, "/tmp/b.ex", 0)
  end

  test "spinner ticks advance only while the foreground agent is busy" do
    busy = StatusEventWorkflow.status_changed(event_state(), :thinking)
    frame = busy.workspace.agent_ui.panel.spinner_frame
    busy = SessionEventWorkflow.spinner_tick(busy)

    assert busy.workspace.agent_ui.panel.spinner_frame == frame + 1
    assert RenderCorrelation.scheduled?(busy.render.render_correlation)

    idle = StatusEventWorkflow.status_changed(busy, :idle)
    idle_frame = idle.workspace.agent_ui.panel.spinner_frame
    idle = SessionEventWorkflow.spinner_tick(idle)

    assert idle.workspace.agent_ui.panel.spinner_frame == idle_frame
    assert TraditionalState.agent(idle.shell_runtime.state).spinner_timer == nil
  end

  test "credentials status alone updates presentation and schedules a render" do
    state = event_state()
    panel = state.workspace.agent_ui.panel
    state = SessionEventWorkflow.credentials_status(state, :configured)

    assert state.workspace.agent_ui.panel.credentials_configured
    assert state.workspace.agent_ui.panel.transcript.version == panel.transcript.version

    assert Minga.Test.TranscriptFixture.messages(state.workspace.agent_ui.panel.transcript) ==
             Minga.Test.TranscriptFixture.messages(panel.transcript)

    assert RenderCorrelation.scheduled?(state.render.render_correlation)
  end

  test "error status logs the user-visible agent failure marker" do
    :ok = Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    _state = StatusEventWorkflow.status_changed(event_state(), :error)

    assert_agent_error_logged()
  end

  test "approval arrival preserves composer focus while installing the displayed attachment" do
    session =
      start_test_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    agent_ui = UIState.new() |> UIState.set_input_focused(true)

    state =
      event_state(session)
      |> TraditionalWorkflow.install_agent_ui(agent_ui)

    approval = admit_approval(session)

    state =
      SessionEventWorkflow.approval_pending(state, session, approval)
      |> TranscriptSyncDriver.settle()

    assert %PendingApproval{session_pid: ^session, approval: ^approval} =
             TraditionalState.agent(state.shell_runtime.state).pending_approval

    assert state.workspace.agent_ui.panel.input_focused
    assert RenderCorrelation.scheduled?(state.render.render_correlation)
    assert Minga.Test.TranscriptFixture.messages(state.workspace.agent_ui.panel.transcript) != []
  end

  test "every approval retirement releases waiting presentation and synchronizes the transcript" do
    session =
      start_test_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    approval = admit_approval(session)

    agent_ui =
      UIState.new()
      |> PromptBuffer.ensure()
      |> PromptBuffer.set_prompt_text("unfinished draft\nkeep caret")
      |> UIState.set_input_focused(true)

    prompt = agent_ui.panel.prompt_buffer
    Minga.Buffer.move_to(prompt, {1, 3})

    state =
      event_state(session)
      |> TraditionalWorkflow.install_agent_ui(agent_ui)
      |> TraditionalWorkflow.install_agent_status(:idle)
      |> SessionEventWorkflow.approval_pending(session, approval)
      |> TranscriptSyncDriver.settle()

    assert AgentState.display_status(TraditionalState.agent(state.shell_runtime.state)) ==
             :approval_waiting

    assert :ok = Session.respond_to_approval(session, approval.target, :approve)
    assert_receive {:tool_approval_response, "tc1", :approve}, @event_timeout

    for resolution <- [
          :approve,
          :approve_session,
          :approve_turn,
          :reject,
          :approval_timeout,
          :interrupted
        ] do
      resolved =
        SessionEventWorkflow.approval_resolved(state, session, approval.target, resolution)
        |> TranscriptSyncDriver.settle()

      agent = TraditionalState.agent(resolved.shell_runtime.state)
      assert agent.pending_approval == nil
      assert AgentState.display_status(agent) == :idle

      assert Minga.Test.TranscriptFixture.messages(resolved.workspace.agent_ui.panel.transcript) !=
               []

      assert RenderCorrelation.scheduled?(resolved.render.render_correlation)
      assert resolved.workspace.agent_ui.panel.prompt_buffer == prompt

      assert PromptBuffer.prompt_text(resolved.workspace.agent_ui) ==
               "unfinished draft\nkeep caret"

      assert Minga.Buffer.cursor(prompt) == {1, 3}
      assert resolved.workspace.agent_ui.panel.input_focused
    end
  end

  test "late resolution events preserve a newer request or a different source attachment" do
    session =
      start_test_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    first = admit_approval(session)
    assert :ok = Session.respond_to_approval(session, first.target, :approve)
    assert_receive {:tool_approval_response, "tc1", :approve}, @event_timeout
    assert :ok = Session.abort(session)
    second = admit_approval(session)
    refute first.target.request_id == second.target.request_id

    agent_ui =
      UIState.new()
      |> PromptBuffer.ensure()
      |> PromptBuffer.set_prompt_text("new request draft\nkeep caret")
      |> UIState.set_input_focused(true)

    prompt = agent_ui.panel.prompt_buffer
    Minga.Buffer.move_to(prompt, {1, 3})

    state =
      event_state(session)
      |> TraditionalWorkflow.install_agent_ui(agent_ui)
      |> SessionEventWorkflow.approval_pending(session, second)
      |> TranscriptSyncDriver.settle()

    pending = TraditionalState.agent(state.shell_runtime.state).pending_approval

    for {source, target} <- [{session, first.target}, {idle_process(), second.target}],
        resolution <- [:approve, :approval_timeout, :interrupted] do
      updated = SessionEventWorkflow.approval_resolved(state, source, target, resolution)
      assert TraditionalState.agent(updated.shell_runtime.state).pending_approval == pending
      assert updated.workspace.agent_ui.panel.prompt_buffer == prompt

      assert PromptBuffer.prompt_text(updated.workspace.agent_ui) ==
               "new request draft\nkeep caret"

      assert Minga.Buffer.cursor(prompt) == {1, 3}
      assert updated.workspace.agent_ui.panel.input_focused
    end
  end

  test "session error recalls steering and follow-up prompts before the current draft" do
    session = start_slow_turn()
    assert {:queued, :steering} = Session.send_prompt(session, "steer first")
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "follow second")

    state = event_state(session)

    prompt_ui =
      state.workspace.agent_ui
      |> PromptBuffer.ensure()
      |> PromptBuffer.set_prompt_text("current draft")

    state = TraditionalWorkflow.install_agent_ui(state, prompt_ui)

    state = SessionEventWorkflow.error(state, "provider failed")

    assert PromptBuffer.prompt_text(state.workspace.agent_ui) ==
             "steer first\n\nfollow second\n\ncurrent draft"

    assert Session.get_queued_messages(session) == {[], []}
    assert TraditionalState.agent(state.shell_runtime.state).error == "provider failed"
  end

  test "idle status admits deferred compaction for the active session" do
    {:ok, session} = start_supervised({Session, provider_opts: []})
    task_supervisor = start_supervised!({Task.Supervisor, []})

    effect_scheduler =
      start_supervised!({EffectScheduler, task_supervisor: task_supervisor})

    :ok = EffectScheduler.attach(effect_scheduler, self())

    state = event_state(session, effect_scheduler)
    state = StatusEventWorkflow.status_changed(state, :thinking)
    state = StatusEventWorkflow.context_usage(state, 95, 100)

    assert state.workspace.agent_ui.compaction.execution == {:deferred, 95}
    refute CompactionState.requested?(state.workspace.agent_ui.compaction)

    state = StatusEventWorkflow.status_changed(state, :idle)

    assert state.workspace.agent_ui.compaction.execution == :requested
    assert state.workspace.agent_ui.compaction.threshold == :triggered
    assert EffectScheduler.active?(effect_scheduler, Compaction)
  end

  test "idle deferred compaction ignores stale shell session after registration fallback" do
    ShellRegistry.seed_builtin()

    old_session =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> send(old_session, :stop) end)
    task_supervisor = start_supervised!({Task.Supervisor, []})

    effect_scheduler =
      start_supervised!({EffectScheduler, task_supervisor: task_supervisor})

    agent_ui =
      UIState.new()
      |> UIState.replace_compaction(%CompactionState{
        threshold: :warned,
        execution: {:deferred, 95}
      })

    stale_entry = Entry.builtin!(:stale_fake, FakeShell, "Stale fake", "Stale fake shell", false)

    state = %{
      event_state(nil, effect_scheduler)
      | workspace: %SessionState{agent_ui: agent_ui},
        shell_runtime: Runtime.new(stale_entry, %{session: old_session})
    }

    state = StatusEventWorkflow.status_changed(state, :idle)

    assert Runtime.active_session(state.shell_runtime) == nil
    assert state.workspace.agent_ui.compaction.execution == :idle
    assert state.workspace.agent_ui.compaction.threshold == :fresh
    refute EffectScheduler.active?(effect_scheduler, Compaction)
  end

  test "context warning toast is emitted once without scheduling compaction" do
    {:ok, session} = start_supervised({Session, provider_opts: []})
    task_supervisor = start_supervised!({Task.Supervisor, []})

    effect_scheduler =
      start_supervised!({EffectScheduler, task_supervisor: task_supervisor})

    state = event_state(session, effect_scheduler)
    state = StatusEventWorkflow.context_usage(state, 80, 100)

    assert state.workspace.agent_ui.compaction.threshold == :warned

    assert state.workspace.agent_ui.toast.message ==
             "Context at 80%. Run /compact to free space."

    refute EffectScheduler.active?(effect_scheduler, Compaction)

    state = StatusEventWorkflow.context_usage(state, 85, 100)

    assert state.workspace.agent_ui.compaction.threshold == :warned
    refute state.workspace.agent_ui |> UIState.dismiss_toast() |> UIState.toast_visible?()
    refute EffectScheduler.active?(effect_scheduler, Compaction)
  end

  test "session error cancellation path tolerates a session that exited before queue recall" do
    session = spawn(fn -> :ok end)
    monitor = Process.monitor(session)
    assert_receive {:DOWN, ^monitor, :process, ^session, reason}
    assert reason in [:normal, :noproc]
    state = event_state(session)

    state = SessionEventWorkflow.error(state, "provider failed")

    assert TraditionalState.agent(state.shell_runtime.state).error == "provider failed"
    assert RenderCorrelation.scheduled?(state.render.render_correlation)
  end

  @spec admit_approval(pid()) :: PublicApproval.t()
  defp admit_approval(session) do
    assert :ok = Session.send_prompt(session, "approval turn")
    assert_receive {:continuation_request, request}, @event_timeout
    send_provider_event(session, %Event.AgentStart{})

    send_provider_event(session, %Event.ToolApproval{
      tool_call_id: "tc1",
      name: "shell",
      args: %{"command" => "pwd"},
      reply_to: self()
    })

    %{pending_approval: %PublicApproval{} = approval} = Session.editor_snapshot(session)
    assert approval.target.request_id == request.request_id
    assert approval.target.tool_call_id == "tc1"
    approval
  end

  @spec assert_agent_error_logged(integer()) :: :ok
  defp assert_agent_error_logged(deadline \\ System.monotonic_time(:millisecond) + 500) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:minga_event, :log_message, %Minga.Events.LogMessageEvent{text: text}} ->
        if String.contains?(text, "Agent: error") do
          :ok
        else
          assert_agent_error_logged(deadline)
        end
    after
      remaining -> flunk("Agent: error was not routed to the messages log")
    end
  end

  @spec file_change(String.t(), String.t(), String.t(), String.t()) :: FileChange.t()
  defp file_change(path, before_content, after_content, tool_call_id) do
    %FileChange{
      path: path,
      before_content: before_content,
      after_content: after_content,
      tool_call_id: tool_call_id,
      tool_name: "edit"
    }
  end

  @spec event_state(pid() | nil, EffectScheduler.server() | nil) :: EditorState.t()
  defp event_state(session \\ nil, effect_scheduler \\ nil) do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{backend: :gui, port_manager: nil},
      workspace: %SessionState{agent_ui: UIState.new()},
      effect_scheduler: effect_scheduler,
      shell_runtime:
        Runtime.new(
          Runtime.default_entry(),
          TraditionalState.replace_agent(%TraditionalState{}, %AgentState{})
        )
    }
    |> ScopedInputHelpers.mount_conversation(session)
  end
end
