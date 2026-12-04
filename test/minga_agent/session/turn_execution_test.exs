defmodule MingaAgent.Session.TurnExecutionTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Event
  alias MingaAgent.Question
  alias MingaAgent.Question.Pending, as: PendingQuestion
  alias MingaAgent.Question.Target, as: QuestionTarget
  alias MingaAgent.Session.ContinuationCodec
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.ToolApproval

  @phases [
    :idle,
    :stopped,
    :admitting,
    :starting,
    :thinking,
    :approval_waiting,
    :tool_execution,
    :completion,
    :failure
  ]
  @modes [:exec, :plan]

  test "public projections derive from mode and tagged runtime phase" do
    expected_exec_statuses = %{
      idle: :idle,
      stopped: :stopped,
      admitting: :thinking,
      starting: :idle,
      thinking: :thinking,
      approval_waiting: :thinking,
      tool_execution: :tool_executing,
      completion: :tool_executing,
      failure: :error
    }

    for phase <- @phases do
      execution = state(:exec, phase)
      assert TurnExecution.phase(execution) == phase
      assert TurnExecution.status(execution) == Map.fetch!(expected_exec_statuses, phase)

      assert TurnExecution.display_status(execution) ==
               if(phase == :approval_waiting,
                 do: :approval_waiting,
                 else: TurnExecution.status(execution)
               )

      assert TurnExecution.active?(execution) == phase in active_phases()
      assert TurnExecution.error(execution) == if(phase == :failure, do: "boom", else: nil)
      assert TurnExecution.pending_approval(execution) != nil == (phase == :approval_waiting)

      assert TurnExecution.active_tool_name(execution) ==
               if(phase == :tool_execution, do: "shell", else: nil)

      plan = state(:plan, phase)
      assert TurnExecution.mode(plan) == :plan
      assert TurnExecution.status(plan) == :plan

      assert TurnExecution.display_status(plan) ==
               if(phase == :approval_waiting, do: :approval_waiting, else: :plan)

      assert TurnExecution.phase(plan) == phase
    end
  end

  test "value projection uses the exact public approval and preserves raw statuses otherwise" do
    public = %MingaAgent.ToolApproval.Public{
      target: MingaAgent.ToolApproval.Target.new("session", "request", "tool"),
      name: "shell",
      args: %{},
      preview: MingaAgent.ToolApproval.Preview.new(:command, "pwd", ["pwd"])
    }

    for raw <- [nil, :idle, :plan, :thinking, :tool_executing, :error] do
      assert TurnExecution.display_status(raw, public) == :approval_waiting
      assert TurnExecution.display_status(raw, nil) == raw
    end
  end

  test "begin turn accepts inactive phases and rejects every active phase" do
    for mode <- @modes, phase <- inactive_phases() do
      source = state(mode, phase)
      assert {:ok, next} = TurnExecution.begin_turn(source)
      assert TurnExecution.phase(next) == :starting
    end

    for mode <- @modes, phase <- active_phases() do
      source = state(mode, phase)
      assert {:error, :turn_active} = TurnExecution.begin_turn(source)
    end
  end

  test "admission begins from inactive phases and is rejected in every active phase" do
    for mode <- @modes, phase <- inactive_phases() do
      assert {:ok, next} = mode |> state(phase) |> TurnExecution.begin_admission()
      assert TurnExecution.phase(next) == :admitting
      assert TurnExecution.active?(next)
    end

    for mode <- @modes, phase <- active_phases() do
      assert {:error, :turn_active} = mode |> state(phase) |> TurnExecution.begin_admission()
    end
  end

  test "ending an admission returns to idle with its queue, and is rejected in every other phase" do
    for mode <- @modes do
      {:queued, queued} =
        mode |> state(:admitting) |> TurnExecution.admit_prompt(:steering, "typed meanwhile")

      assert {:ok, idle} = TurnExecution.end_admission(queued)
      assert TurnExecution.phase(idle) == :idle
      assert TurnExecution.pending_inputs(idle) == TurnExecution.pending_inputs(queued)
      assert {:ok, _started} = TurnExecution.begin_turn(idle)
    end

    for mode <- @modes, phase <- @phases -- [:admitting] do
      assert {:error, :not_admitting} = mode |> state(phase) |> TurnExecution.end_admission()
    end
  end

  test "an admitting turn is shown as working, queues further prompts and can be stopped" do
    admitting = state(:exec, :admitting)

    assert TurnExecution.status(admitting) == :thinking
    assert {:queued, _queued} = TurnExecution.admit_prompt(admitting, :follow_up, "next")
    assert TurnExecution.phase(TurnExecution.stop(admitting)) == :stopped
  end

  test "provider start accepts starting and rejects every other phase" do
    for mode <- @modes do
      source = state(mode, :starting)
      assert {:ok, next} = TurnExecution.provider_started(source)
      assert TurnExecution.phase(next) == :thinking
    end

    for mode <- @modes, phase <- @phases -- [:starting] do
      source = state(mode, phase)
      assert {:error, :invalid_phase} = TurnExecution.provider_started(source)
    end
  end

  test "approval is orthogonal to active activity and rejects idle, failure, or concurrent requests" do
    approval = approval("approval-1")

    for mode <- @modes, phase <- @phases -- [:approval_waiting | inactive_phases()] do
      source = state(mode, phase)
      assert {:accepted, waiting} = TurnExecution.request_approval(source, approval)
      assert TurnExecution.phase(waiting) == :approval_waiting
      assert TurnExecution.pending_approval(waiting) == approval
    end

    for mode <- @modes, phase <- inactive_phases() do
      source = state(mode, phase)
      assert :rejected = TurnExecution.request_approval(source, approval)
    end

    for mode <- @modes do
      waiting = state(mode, :approval_waiting)
      assert :rejected = TurnExecution.request_approval(waiting, approval)
    end
  end

  test "an active question excludes approvals and rejects stale or invalid answers" do
    running = state(:exec, :thinking)
    approval = approval("approval-1")
    assert {:ok, question} = Question.new("Which greeting?", ["Hello", "Hi"])
    assert {:ok, nil, running} = TurnExecution.tool_started(running, tool_start("q1", "ask_user"))

    target = %QuestionTarget{
      session_id: "s",
      request_id: "r",
      checkpoint_id: "c",
      tool_call_id: "q1"
    }

    stale = %{target | checkpoint_id: "old"}

    pending = %PendingQuestion{
      target: target,
      question: question,
      reply_to: {self(), make_ref()},
      monitor: make_ref()
    }

    assert {:error, :turn_not_active} =
             TurnExecution.request_question(TurnExecution.new(), pending)

    assert {:error, :turn_not_active} =
             TurnExecution.request_question(state(:exec, :stopped), pending)

    assert {:accepted, approval_wait} = TurnExecution.request_approval(running, approval)

    assert {:error, :interaction_pending} =
             TurnExecution.request_question(approval_wait, pending)

    assert {:ok, wait} = TurnExecution.request_question(running, pending)
    assert TurnExecution.phase(wait) == :question_waiting
    assert TurnExecution.pending_approval(wait) == nil
    assert :rejected = TurnExecution.request_approval(wait, approval)
    assert {:error, :question_not_found} = TurnExecution.resolve_question(wait, stale, :cancel)
    assert {:error, :invalid_answer} = TurnExecution.resolve_question(wait, target, {:choice, 2})

    assert {:ok, ^pending, {:answered, "Hello"}, resumed} =
             TurnExecution.resolve_question(wait, target, {:choice, 0})

    assert TurnExecution.active_tools(resumed) == [{"q1", "ask_user"}]

    assert {:error, :question_not_found} =
             TurnExecution.resolve_question(resumed, target, :cancel)

    assert {:ok, ^pending, :cancelled, _resumed} =
             TurnExecution.resolve_question(wait, target, :cancel)
  end

  test "approval resolution rejects stale identity and returns the approved transition" do
    waiting = state(:exec, :approval_waiting)

    assert {:error, :approval_not_found} =
             TurnExecution.resolve_approval(waiting, "stale", :approve)

    assert {:ok, approval, next} =
             TurnExecution.resolve_approval(waiting, "approval-1", :reject)

    assert approval.tool_call_id == "approval-1"
    assert TurnExecution.phase(next) == :thinking

    for mode <- @modes, phase <- @phases -- [:approval_waiting] do
      source = state(mode, phase)

      assert {:error, :no_pending_approval} =
               TurnExecution.resolve_approval(source, nil, :approve)
    end
  end

  test "approval resolution preserves every active activity" do
    approval = approval("approval-activity")

    for mode <- @modes, phase <- [:starting, :thinking, :tool_execution, :completion] do
      source = state(mode, phase)
      {:accepted, waiting} = TurnExecution.request_approval(source, approval)

      assert {:ok, ^approval, resumed} =
               TurnExecution.resolve_approval(waiting, approval.tool_call_id, :approve)

      assert TurnExecution.phase(resumed) == phase
      assert TurnExecution.active_tools(resumed) == TurnExecution.active_tools(source)
    end
  end

  test "approval decisions install session and turn trust before leaving approval wait" do
    for {decision, scope} <- [approve_session: :session, approve_turn: :turn] do
      waiting = state(:exec, :approval_waiting)
      approval = TurnExecution.pending_approval(waiting)

      assert {:error, :no_pending_approval} =
               TurnExecution.resolve_approval(waiting, nil, decision)

      assert {:ok, ^approval, next} =
               TurnExecution.resolve_approval(waiting, approval.tool_call_id, decision)

      assert TurnExecution.trust_levels(next) == %{"shell:rm -rf /" => scope}
    end
  end

  test "automatic approval handoff is consumed by matching tool start" do
    execution = state(:exec, :thinking)
    approval_event = approval_event("tool-1")

    assert {:approved, approval, approved} =
             TurnExecution.auto_approve(execution, approval_event, :turn)

    assert approval.tool_call_id == "tool-1"

    waiting = state(:exec, :approval_waiting)

    assert {:approved, _approval, still_waiting} =
             TurnExecution.auto_approve(waiting, approval_event("tool-2"), :session)

    assert TurnExecution.phase(still_waiting) == :approval_waiting
    assert TurnExecution.pending_approval(still_waiting).tool_call_id == "approval-1"

    idle = state(:exec, :idle)

    assert {:rejected, idle_rejected} =
             TurnExecution.auto_approve(idle, approval_event("tool-idle"), :session)

    assert idle_rejected.tool_call_id == "tool-idle"

    stopped = state(:exec, :stopped)

    assert {:rejected, %{tool_call_id: "tool-stopped"}} =
             TurnExecution.auto_approve(stopped, approval_event("tool-stopped"), :session)

    failed = state(:exec, :failure)

    assert {:rejected, rejected} =
             TurnExecution.auto_approve(failed, approval_event("tool-3"), :session)

    assert rejected.tool_call_id == "tool-3"

    assert {:ok, :turn, running} =
             TurnExecution.tool_started(approved, tool_start("tool-1", "shell"))

    assert TurnExecution.active_tool_name(running) == "shell"
  end

  test "tool starts support parallel identities and reject duplicate IDs or inactive phases" do
    source = state(:exec, :thinking)
    first = tool_start("tool-1", "read_file")
    second = tool_start("tool-2", "shell")

    assert {:ok, nil, running} = TurnExecution.tool_started(source, first)
    assert {:ok, nil, parallel} = TurnExecution.tool_started(running, second)
    assert TurnExecution.active_tools(parallel) == [{"tool-1", "read_file"}, {"tool-2", "shell"}]
    assert TurnExecution.active_tool_name(parallel) == "shell"

    assert {:error, :tool_already_active} =
             TurnExecution.tool_started(parallel, second)

    idle = state(:exec, :idle)
    assert {:error, :invalid_phase} = TurnExecution.tool_started(idle, first)

    failed = state(:exec, :failure)
    assert {:error, :invalid_phase} = TurnExecution.tool_started(failed, first)
  end

  test "tool completion removes only matching identity and rejects stale duplicates" do
    source = state(:exec, :thinking)

    {:ok, nil, one} =
      TurnExecution.tool_started(source, tool_start("tool-1", "read_file"))

    {:ok, nil, two} = TurnExecution.tool_started(one, tool_start("tool-2", "shell"))

    first_end = tool_end("tool-1", "read_file")
    assert {:ok, remaining} = TurnExecution.tool_completed(two, first_end)
    assert TurnExecution.active_tools(remaining) == [{"tool-2", "shell"}]

    assert {:error, :tool_not_active} =
             TurnExecution.tool_completed(remaining, first_end)

    second_end = tool_end("tool-2", "shell")
    assert {:ok, completed} = TurnExecution.tool_completed(remaining, second_end)
    assert TurnExecution.phase(completed) == :completion
    assert TurnExecution.active_tools(completed) == []
    assert TurnExecution.status(completed) == :tool_executing
  end

  test "tool completion preserves a concurrent approval wait" do
    source = state(:exec, :thinking)

    {:ok, nil, running} =
      TurnExecution.tool_started(source, tool_start("tool-1", "read_file"))

    {:accepted, waiting} = TurnExecution.request_approval(running, approval("approval-1"))

    assert {:ok, next} =
             TurnExecution.tool_completed(waiting, tool_end("tool-1", "read_file"))

    assert TurnExecution.phase(next) == :approval_waiting
    assert TurnExecution.active_tools(next) == []
    assert TurnExecution.pending_approval(next).tool_call_id == "approval-1"
    assert TurnExecution.status(next) == :tool_executing

    assert {:ok, _approval, resumed} =
             TurnExecution.resolve_approval(next, "approval-1", :approve)

    assert TurnExecution.phase(resumed) == :completion
    assert TurnExecution.status(resumed) == :tool_executing
  end

  test "prompt admission is exhaustive across runtime phases" do
    for mode <- @modes, phase <- active_phases() do
      source = state(mode, phase)

      assert {:queued, steered} =
               TurnExecution.admit_prompt(source, :steering, "steer")

      assert {:queued, followed} =
               TurnExecution.admit_prompt(steered, :follow_up, "follow")

      assert TurnExecution.queues(followed) == {["steer"], ["follow"]}
    end

    for mode <- @modes, phase <- inactive_phases(), kind <- [:steering, :follow_up] do
      source = state(mode, phase)
      assert {:send_now, starting} = TurnExecution.admit_prompt(source, kind, "now")
      assert TurnExecution.mode(starting) == mode
      assert TurnExecution.phase(starting) == :starting
      assert TurnExecution.queues(starting) == {[], []}
    end
  end

  test "editing replaces the whole resolved prompt but preserves the captured attachment suffix" do
    alias MingaAgent.Tool.Output.Reference
    alias ReqLLM.Message.ContentPart

    bytes = "Immutable attachment"
    {:ok, token} = Reference.token("session", String.duplicate("a", 32))

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: "text/plain",
        bytes: byte_size(bytes),
        sha256: Reference.digest(bytes)
      )

    attachments = [{:file, "note.txt", "note.txt", "saved", {:snapshot, reference}}]
    captured = ContentPart.text(bytes)

    parts = [
      ContentPart.text("Old text"),
      ContentPart.image_url("https://example.test/a.png"),
      ContentPart.text("Old tail"),
      captured
    ]

    request = "Look at @a.png then continue"

    assert {:ok, _, queued} =
             TurnExecution.admit_queued_submission(
               state(:exec, :thinking),
               :follow_up,
               parts,
               1,
               {"edit", 1},
               attachments,
               request
             )

    assert {:ok, ^request} = TurnExecution.queued_editable_text(queued, 1, 1)
    assert TurnExecution.queued_authored_text(queued, :next_turn) == request

    assert {:ok, edited} =
             TurnExecution.change_queued_input(
               queued,
               1,
               1,
               {:replace_prompt, "New prompt", "New prompt"}
             )

    assert TurnExecution.queues(edited) == {[], [[ContentPart.text("New prompt"), captured]]}
    assert {:error, :stale_queue_revision} = TurnExecution.queued_editable_text(edited, 1, 1)
    assert {:ok, "New prompt"} = TurnExecution.queued_editable_text(edited, 1, 2)
    assert TurnExecution.queued_authored_text(edited, :next_turn) == "New prompt"
    assert {:ok, recalled, _} = TurnExecution.recall_draft(edited, nil)
    assert recalled.text == "New prompt"
    assert recalled.attachments == attachments
  end

  test "only a single proven authored queued input can supply recovery text after reload" do
    source = state(:exec, :thinking)
    text = "Make the change\n  exactly"
    assert {:queued, known} = TurnExecution.admit_prompt(source, :steering, text, text)
    assert {:queued, unknown} = TurnExecution.admit_prompt(source, :steering, text)
    assert {:queued, multiple} = TurnExecution.admit_prompt(known, :follow_up, text, text)

    for {execution, expected} <- [{known, text}, {unknown, nil}, {multiple, nil}] do
      encoded =
        execution |> TurnExecution.pending_inputs() |> ContinuationCodec.encode_pending_inputs()

      assert {:ok, pending} = ContinuationCodec.decode_pending_inputs(encoded)
      restored = TurnExecution.restore_pending_inputs(pending)

      assert TurnExecution.queued_authored_text(restored, :next_turn) == expected
    end
  end

  test "a restored receipt admits identical text only under a new submission identity" do
    source = state(:exec, :thinking)
    first = "same-text-submission-001"
    second = "same-text-submission-002"

    assert {:ok, {1, ^first, :steering, 2}, queued} =
             TurnExecution.admit_queued_submission(source, :steering, "same", 1, {first, 2})

    assert {:ok, {2, ^second, :follow_up, 4}, queued} =
             TurnExecution.admit_queued_submission(queued, :follow_up, "same", 2, {second, 4})

    assert {["same"], consumed} = TurnExecution.dequeue_steering(queued)

    restored =
      consumed |> TurnExecution.pending_inputs() |> TurnExecution.restore_pending_inputs()

    assert {:queued, {1, ^first, :steering, 2}} =
             TurnExecution.admit_queued_submission(restored, :follow_up, "changed", 1, {first, 8})

    assert {:error, :queue_submission_stale} =
             TurnExecution.admit_queued_submission(restored, :steering, "same", 3, {first, 8})

    assert {:error, :turn_not_active} =
             TurnExecution.admit_queued_submission(restored, :steering, "new", 3, {"new", 8})

    assert TurnExecution.queues(restored) == {[], ["same"]}
  end

  test "an unconfirmed consumed admission remains replayable at capacity and after restore" do
    token = fn id -> id |> Integer.to_string() |> String.pad_leading(24, "0") end

    full =
      Enum.reduce(1..64, state(:exec, :thinking), fn id, current ->
        assert {:ok, _, next} =
                 TurnExecution.admit_queued_submission(
                   current,
                   :steering,
                   "consumed",
                   id,
                   {token.(id), id}
                 )

        assert {["consumed"], consumed} = TurnExecution.dequeue_steering(next)
        consumed
      end)

    assert {:error, :queue_receipts_full} =
             TurnExecution.admit_queued_submission(full, :steering, "new", 65, {token.(65), 65})

    restored = full |> TurnExecution.pending_inputs() |> TurnExecution.restore_pending_inputs()
    first = token.(1)

    assert {:queued, {1, ^first, :steering, 1} = receipt} =
             TurnExecution.queued_submission(restored, 1, first)

    assert :unchanged = TurnExecution.confirm_queue_receipt(restored, {1, first, :follow_up, 1})
    assert {:ok, confirmed} = TurnExecution.confirm_queue_receipt(restored, receipt)

    assert {:error, :queue_submission_stale} =
             TurnExecution.queued_submission(confirmed, 1, first)

    assert {:ok, active} = TurnExecution.begin_turn(confirmed)

    assert {:ok, {65, _, :steering, 65}, admitted} =
             TurnExecution.admit_queued_submission(active, :steering, "new", 65, {token.(65), 65})

    assert TurnExecution.queues(admitted) == {["new"], []}
  end

  test "queue dequeue, recall, and clear preserve FIFO" do
    source = state(:exec, :thinking)

    {:queued, first} =
      TurnExecution.admit_prompt(source, :steering, "one")

    {:queued, second} =
      TurnExecution.admit_prompt(first, :steering, "two")

    {:queued, queued} =
      TurnExecution.admit_prompt(second, :follow_up, "later")

    assert {["one", "two"], dequeued} = TurnExecution.dequeue_steering(queued)
    assert TurnExecution.queues(dequeued) == {[], ["later"]}

    assert {{[], ["later"]}, recalled} = TurnExecution.recall_queues(dequeued)
    assert TurnExecution.queues(recalled) == {[], []}

    cleared = TurnExecution.clear_queues(queued)
    assert TurnExecution.queues(cleared) == {[], []}
  end

  test "plan mode remains independent from every active runtime phase" do
    for phase <- @phases do
      exec = state(:exec, phase)
      plan = TurnExecution.enter_plan(exec)
      assert TurnExecution.mode(plan) == :plan
      assert TurnExecution.phase(plan) == approval_resume_phase(phase)

      assert {:changed, resumed} = TurnExecution.enter_exec(plan)
      assert TurnExecution.mode(resumed) == :exec
      assert :unchanged = TurnExecution.enter_exec(resumed)
    end
  end

  test "abort clears only turn-scoped resources" do
    waiting = state(:exec, :approval_waiting)
    waiting = TurnExecution.put_trust(waiting, "turn-tool", :turn)
    waiting = TurnExecution.put_trust(waiting, "session-tool", :session)

    aborted = TurnExecution.abort(waiting)
    assert TurnExecution.phase(aborted) == :idle
    assert TurnExecution.trust_levels(aborted) == %{"session-tool" => :session}
    assert TurnExecution.pending_approval(aborted) == nil
  end

  test "stop leaves every active phase stopped and every inactive phase unchanged" do
    for mode <- @modes, phase <- @phases do
      source = mode |> state(phase) |> TurnExecution.put_trust("turn-tool", :turn)
      stopped = TurnExecution.stop(source)

      if phase in active_phases() do
        refute TurnExecution.active?(stopped)
        assert TurnExecution.phase(stopped) == :stopped
        assert TurnExecution.status(stopped) == if(mode == :plan, do: :plan, else: :stopped)
        assert TurnExecution.pending_approval(stopped) == nil
        assert TurnExecution.trust_levels(stopped) == %{}
      else
        assert stopped == source, "#{mode}/#{phase}"
      end
    end
  end

  test "a stopped turn behaves like an idle one until the next turn starts" do
    stopped = state(:exec, :stopped)

    assert TurnExecution.stop(stopped) == stopped
    assert TurnExecution.phase(TurnExecution.abort(stopped)) == :idle
    assert TurnExecution.phase(TurnExecution.fail(stopped, "boom")) == :failure
    assert {:error, :invalid_phase} = TurnExecution.queued_send_failed(stopped)

    assert TurnExecution.display_status(stopped) == :stopped
    assert {:error, :invalid_phase} = TurnExecution.begin_completion(stopped)
    assert {:ok, started} = TurnExecution.begin_turn(stopped)
    assert TurnExecution.phase(started) == :starting
    assert TurnExecution.status(started) == :idle
  end

  test "reported errors preserve active work and fail inactive phases" do
    for mode <- @modes, phase <- active_phases() do
      source = state(mode, phase)
      errored = TurnExecution.report_error(source, "provider warning")

      assert TurnExecution.phase(errored) == phase
      assert TurnExecution.active?(errored)
      assert TurnExecution.error(errored) == "provider warning"
      assert TurnExecution.active_tools(errored) == TurnExecution.active_tools(source)
      assert TurnExecution.pending_approval(errored) == TurnExecution.pending_approval(source)
      assert TurnExecution.status(errored) == if(mode == :plan, do: :plan, else: :error)
    end

    for mode <- @modes, phase <- inactive_phases() do
      failed = mode |> state(phase) |> TurnExecution.report_error("provider failure")

      assert TurnExecution.phase(failed) == :failure
      refute TurnExecution.active?(failed)
      assert TurnExecution.error(failed) == "provider failure"
    end

    running = state(:exec, :tool_execution)
    errored = TurnExecution.report_error(running, "hook rejected")

    assert {:ok, completing} =
             TurnExecution.tool_completed(errored, tool_end("tool-1", "shell"))

    assert TurnExecution.phase(completing) == :completion
    assert TurnExecution.error(completing) == "hook rejected"
  end

  test "failure clears pending approval and active tools" do
    running = state(:exec, :tool_execution)
    {:accepted, waiting} = TurnExecution.request_approval(running, approval("approval-1"))

    failed = TurnExecution.fail(waiting, "boom")
    assert TurnExecution.phase(failed) == :failure
    assert TurnExecution.error(failed) == "boom"
    assert TurnExecution.pending_approval(failed) == nil
    assert TurnExecution.active_tools(failed) == []
  end

  test "completion clears turn trust and admits queued work" do
    waiting = state(:exec, :approval_waiting)
    waiting = TurnExecution.put_trust(waiting, "read_file", :turn)

    {:queued, queued} =
      TurnExecution.admit_prompt(waiting, :follow_up, "next")

    assert {:ok, completing} = TurnExecution.begin_completion(queued)
    assert {:send_next, ["next"], starting} = TurnExecution.finish_completion(completing)
    assert TurnExecution.phase(starting) == :starting
    assert TurnExecution.trust_levels(starting) == %{}
    assert TurnExecution.queues(starting) == {[], []}
    assert {:ok, idle} = TurnExecution.queued_send_failed(starting)
    assert TurnExecution.phase(idle) == :idle
  end

  test "only an admitted turn can enter completion and only completion can finish" do
    for mode <- @modes, phase <- @phases do
      source = state(mode, phase)

      if phase in [:admitting | inactive_phases()] do
        assert {:error, :invalid_phase} = TurnExecution.begin_completion(source)
      else
        assert {:ok, completing} = TurnExecution.begin_completion(source)
        assert TurnExecution.phase(completing) == :completion
      end
    end

    for mode <- @modes, phase <- @phases -- [:completion] do
      source = state(mode, phase)
      assert {:error, :invalid_phase} = TurnExecution.finish_completion(source)
    end
  end

  test "failure update and recovery reject non-failure phases" do
    for mode <- @modes do
      failed = state(mode, :failure)
      assert {:ok, updated} = TurnExecution.update_failure(failed, "retrying")
      assert TurnExecution.error(updated) == "retrying"
      assert {:changed, recovered} = TurnExecution.recover(updated)
      assert TurnExecution.phase(recovered) == :idle
    end

    for mode <- @modes, phase <- @phases -- [:failure] do
      source = state(mode, phase)
      assert {:error, :invalid_phase} = TurnExecution.update_failure(source, "nope")
      assert :unchanged = TurnExecution.recover(source)
    end
  end

  test "reset and restore clear all resources" do
    waiting = state(:plan, :approval_waiting)
    waiting = TurnExecution.put_trust(waiting, "shell", :session)
    {:ok, waiting} = TurnExecution.set_boundary(waiting, "lib/a.ex", 1, 2)

    assert TurnExecution.reset(waiting) == TurnExecution.new()
    assert TurnExecution.restore(waiting) == TurnExecution.new()
  end

  test "trust and boundaries are owned without exposing mutation" do
    execution = TurnExecution.new()
    execution = TurnExecution.put_trust(execution, "shell", :turn)
    execution = TurnExecution.put_trust(execution, "read_file", :session)
    assert TurnExecution.trust_levels(execution) == %{"shell" => :turn, "read_file" => :session}

    approval_event = %Event.ToolApproval{
      tool_call_id: "tool-1",
      name: "read_file",
      args: %{},
      reply_to: self()
    }

    assert TurnExecution.trusted_scope(execution, approval_event) == :session
    execution = TurnExecution.revoke_trust(execution, "shell")
    assert TurnExecution.trust_levels(execution) == %{"read_file" => :session}
    assert TurnExecution.trust_levels(TurnExecution.revoke_trust(execution, :all)) == %{}

    assert {:ok, bounded} = TurnExecution.set_boundary(execution, "lib/a.ex", 2, 5)
    assert TurnExecution.boundary(bounded, "lib/a.ex") == {2, 5}

    assert TurnExecution.boundary(TurnExecution.clear_boundary(bounded, "lib/a.ex"), "lib/a.ex") ==
             nil

    assert TurnExecution.boundary(TurnExecution.clear_boundaries(bounded), "lib/a.ex") == nil
    assert {:error, _message} = TurnExecution.set_boundary(execution, "lib/a.ex", 5, 2)
  end

  test "detached-session reclaimability derives from canonical activity and queues" do
    assert TurnExecution.reclaimable?(state(:exec, :idle))
    assert TurnExecution.reclaimable?(state(:exec, :failure))

    for phase <- active_phases() do
      refute TurnExecution.reclaimable?(state(:exec, phase))
    end

    {:queued, queued} =
      TurnExecution.admit_prompt(state(:exec, :thinking), :steering, "queued")

    aborted = TurnExecution.abort(queued)
    refute TurnExecution.reclaimable?(aborted)
  end

  test "failure is exhaustive across every active phase" do
    for mode <- @modes, phase <- active_phases() do
      source = state(mode, phase)
      failed = TurnExecution.fail(source, "provider crashed")

      assert TurnExecution.phase(failed) == :failure
      assert TurnExecution.error(failed) == "provider crashed"
      assert TurnExecution.pending_approval(failed) == nil
      assert TurnExecution.active_tools(failed) == []
    end
  end

  test "tool failure completes only the matching identity and rejects duplicate delivery" do
    running = state(:exec, :tool_execution)

    failed_event = %Event.ToolEnd{
      tool_call_id: "tool-1",
      name: "shell",
      outcome: :error,
      result: "command failed",
      is_error: true
    }

    assert {:ok, completing} = TurnExecution.tool_completed(running, failed_event)

    assert TurnExecution.phase(completing) == :completion

    assert {:error, :tool_not_active} =
             TurnExecution.tool_completed(completing, failed_event)
  end

  test "abort during tool execution and interrupted completion clear active resources" do
    running = state(:exec, :tool_execution)
    aborted = TurnExecution.abort(running)
    assert TurnExecution.phase(aborted) == :idle
    assert TurnExecution.active_tools(aborted) == []

    {:ok, completing} = TurnExecution.begin_completion(running)
    interrupted = TurnExecution.abort(completing)
    assert TurnExecution.phase(interrupted) == :idle
    assert TurnExecution.pending_approval(interrupted) == nil
    assert TurnExecution.active_tools(interrupted) == []
  end

  test "reset after failure closes boundaries, queues, and turn trust" do
    source = state(:exec, :thinking)

    {:queued, source} =
      TurnExecution.admit_prompt(source, :steering, "steer")

    {:queued, source} =
      TurnExecution.admit_prompt(source, :follow_up, "follow")

    failed = TurnExecution.fail(source, "boom")
    failed = TurnExecution.put_trust(failed, "shell", :turn)
    {:ok, failed} = TurnExecution.set_boundary(failed, "lib/a.ex", 1, 2)

    assert TurnExecution.reset(failed) == TurnExecution.new()
  end

  describe "placing a queued input" do
    for kind <- [:steering, :follow_up] do
      test "a pending #{kind} input moves within its own queue and keeps its revision" do
        kind = unquote(kind)
        queued = queue(kind, ["a", "b", "c"])

        for {identity, placement, expected} <- [
              {{3, 1}, {:before, {1, 1}}, ["c", "a", "b"]},
              {{3, 1}, {:after, {1, 1}}, ["a", "c", "b"]},
              {{1, 1}, {:after, {3, 1}}, ["b", "c", "a"]},
              {{1, 1}, :end, ["b", "c", "a"]},
              {{3, 1}, :end, ["a", "b", "c"]},
              {{2, 1}, {:before, {2, 1}}, ["a", "b", "c"]},
              {{2, 1}, {:after, {2, 1}}, ["a", "b", "c"]}
            ] do
          assert {:ok, placed} = TurnExecution.place_queued_input(queued, identity, placement)
          assert queue_texts(placed, kind) == expected
          assert {:ok, _text} = TurnExecution.queued_editable_text(placed, elem(identity, 0), 1)
          assert TurnExecution.withdrawn_inputs(placed) == []
        end
      end

      test "a removed #{kind} input goes back into the queue it left, at the place asked for" do
        kind = unquote(kind)

        assert {:ok, removed} =
                 kind
                 |> queue(["a", "b", "c"])
                 |> TurnExecution.change_queued_input(2, 1, :remove)

        assert queue_texts(removed, kind) == ["a", "c"]
        assert [{^kind, {2, 1, "b", [], nil}}] = TurnExecution.withdrawn_inputs(removed)

        for {placement, expected} <- [
              {{:before, {3, 1}}, ["a", "b", "c"]},
              {{:before, {1, 1}}, ["b", "a", "c"]},
              {{:after, {3, 1}}, ["a", "c", "b"]},
              {:end, ["a", "c", "b"]}
            ] do
          assert {:ok, placed} = TurnExecution.place_queued_input(removed, {2, 1}, placement)
          assert queue_texts(placed, kind) == expected
          assert {:ok, "b"} = TurnExecution.queued_editable_text(placed, 2, 2)
          assert TurnExecution.withdrawn_inputs(placed) == []
        end
      end
    end

    test "every refusal names its reason and changes nothing" do
      {:queued, mixed} =
        :steering |> queue(["s1", "s2"]) |> TurnExecution.admit_prompt(:follow_up, "f3")

      {:ok, edited} = TurnExecution.change_queued_input(mixed, 2, 1, {:replace_text, "s2 edited"})
      {["s1", "s2 edited"], drained} = TurnExecution.dequeue_steering(edited)

      assert {:ok, ^edited} = TurnExecution.place_queued_input(edited, {2, 2}, {:before, {2, 2}})

      for {state, identity, placement, reason} <- [
            {edited, {2, 1}, :end, :stale_queue_revision},
            {edited, {2, 1}, {:removed, :end}, :not_removed},
            {edited, {1, 1}, {:before, {2, 1}}, :stale_queue_revision},
            {edited, {2, 2}, {:before, {2, 1}}, :stale_queue_revision},
            {drained, {1, 1}, :end, :already_consumed},
            {drained, {1, 1}, {:before, {1, 1}}, :already_consumed},
            {mixed, {9, 1}, :end, :queued_input_not_found},
            {mixed, {1, 1}, {:before, {9, 1}}, :anchor_gone},
            {drained, {3, 1}, {:after, {1, 1}}, :anchor_gone},
            {mixed, {1, 1}, {:before, {3, 1}}, :different_queue},
            {edited, {3, 1}, {:before, {2, 1}}, :different_queue},
            {mixed, {3, 1}, {:after, {2, 1}}, :different_queue}
          ] do
        assert TurnExecution.place_queued_input(state, identity, placement) == {:error, reason}
      end
    end

    test "a removed input placed beside a row that has gone is refused, and still goes to the end" do
      {:ok, removed} =
        :follow_up |> queue(["a", "b", "c"]) |> TurnExecution.change_queued_input(2, 1, :remove)

      {:ok, without_anchor} = TurnExecution.change_queued_input(removed, 3, 1, :remove)

      assert TurnExecution.place_queued_input(without_anchor, {2, 1}, {:before, {3, 1}}) ==
               {:error, :anchor_gone}

      assert TurnExecution.place_queued_input(without_anchor, {2, 1}, {:before, {2, 1}}) ==
               {:error, :anchor_gone}

      assert {:ok, placed} = TurnExecution.place_queued_input(without_anchor, {2, 1}, :end)
      assert queue_texts(placed, :follow_up) == ["a", "b"]
    end

    test "a removed input does not go back into a full queue" do
      full = queue(:follow_up, Enum.map(1..32, &"m#{&1}"))
      {:ok, removed} = TurnExecution.change_queued_input(full, 5, 1, :remove)
      {:queued, refilled} = TurnExecution.admit_prompt(removed, :follow_up, "late")

      assert TurnExecution.place_queued_input(refilled, {5, 1}, :end) ==
               {:error, :prompt_queue_full}

      assert [{:follow_up, {5, 1, "m5", [], nil}}] = TurnExecution.withdrawn_inputs(refilled)
    end

    test "a removed input is not sent when the turn ends, and can still be put back afterwards" do
      {:ok, removed} =
        :follow_up
        |> queue(["one", "two", "three"])
        |> TurnExecution.change_queued_input(2, 1, :remove)

      assert {:ok, completing} = TurnExecution.begin_completion(removed)

      assert {:send_next, ["one", "three"], starting} =
               TurnExecution.finish_completion(completing)

      assert TurnExecution.queues(starting) == {[], []}

      assert TurnExecution.place_queued_input(starting, {2, 1}, {:before, {3, 1}}) ==
               {:error, :anchor_gone}

      assert {:ok, placed} = TurnExecution.place_queued_input(starting, {2, 1}, :end)
      assert TurnExecution.queues(placed) == {[], ["two"]}
    end

    test "a removed input is in no queue: it is not saved, not recalled, and does not keep a session alive" do
      {:ok, removed} =
        :follow_up |> queue(["only"]) |> TurnExecution.change_queued_input(1, 1, :remove)

      assert {2, [], [], _receipts} = TurnExecution.pending_inputs(removed)
      assert TurnExecution.recall_draft(removed, nil) == {:error, :no_pending_inputs}
      assert TurnExecution.queues(removed) == {[], []}

      assert TurnExecution.change_queued_input(removed, 1, 1, :remove) ==
               {:error, :already_consumed}

      assert TurnExecution.withdrawn_inputs(TurnExecution.reset(removed)) == []
    end

    test "only the eight newest removed inputs can be put back" do
      removed =
        Enum.reduce(1..9, queue(:follow_up, Enum.map(1..9, &"m#{&1}")), fn id, execution ->
          {:ok, next} = TurnExecution.change_queued_input(execution, id, 1, :remove)
          next
        end)

      assert removed
             |> TurnExecution.withdrawn_inputs()
             |> Enum.map(fn {_kind, entry} -> elem(entry, 0) end) ==
               Enum.to_list(9..2//-1)

      assert TurnExecution.place_queued_input(removed, {1, 1}, :end) ==
               {:error, :already_consumed}

      assert {:ok, placed} = TurnExecution.place_queued_input(removed, {2, 1}, :end)
      assert queue_texts(placed, :follow_up) == ["m2"]
    end
  end

  describe "recalling one queued input" do
    for kind <- [:steering, :follow_up] do
      test "a pending #{kind} input moves into the draft, before what is already typed, and leaves the queue" do
        kind = unquote(kind)
        queued = queue(kind, ["a", "b", "c"])

        assert {:ok, draft, recalled} = TurnExecution.recall_queued_input(queued, {2, 1}, nil)
        assert draft.text == "b"
        assert queue_texts(recalled, kind) == ["a", "c"]
        assert TurnExecution.withdrawn_inputs(recalled) == []

        assert {:ok, joined, emptied} = TurnExecution.recall_queued_input(recalled, {3, 1}, draft)
        assert joined.text == "c\n\nb"
        assert queue_texts(emptied, kind) == ["a"]
      end
    end

    test "it carries the input's attachments into the draft" do
      alias MingaAgent.Tool.Output.Reference
      alias ReqLLM.Message.ContentPart

      bytes = "Immutable attachment"
      {:ok, token} = Reference.token("session", String.duplicate("a", 32))

      {:ok, reference} =
        Reference.new(
          token: token,
          media_type: "text/plain",
          bytes: byte_size(bytes),
          sha256: Reference.digest(bytes)
        )

      attachments = [{:file, "note.txt", "note.txt", "saved", {:snapshot, reference}}]
      parts = [ContentPart.text("see note.txt"), ContentPart.text(bytes)]

      {:ok, _receipt, queued} =
        TurnExecution.admit_queued_submission(
          state(:exec, :thinking),
          :follow_up,
          parts,
          1,
          {String.duplicate("a", 24), 1},
          attachments,
          "see note.txt"
        )

      assert {:ok, draft, recalled} = TurnExecution.recall_queued_input(queued, {1, 1}, nil)
      assert draft.text == "see note.txt"
      assert draft.attachments == attachments
      assert TurnExecution.queues(recalled) == {[], []}
    end

    test "every refusal names its reason" do
      queued = queue(:steering, ["a", "b"])
      {:ok, edited} = TurnExecution.change_queued_input(queued, 2, 1, {:replace_text, "b edited"})
      {:ok, removed} = TurnExecution.change_queued_input(queued, 1, 1, :remove)
      {_sent, drained} = TurnExecution.dequeue_steering(queued)

      for {state, identity, reason} <- [
            {edited, {2, 1}, :stale_queue_revision},
            {removed, {1, 1}, :already_consumed},
            {drained, {2, 1}, :already_consumed},
            {queued, {7, 1}, :queued_input_not_found}
          ] do
        assert TurnExecution.recall_queued_input(state, identity, nil) == {:error, reason}
      end
    end
  end

  describe "a saved queue" do
    test "shares the live count limit across both queues" do
      steering_only = queue(:steering, List.duplicate("steer", 16))

      full =
        Enum.reduce(1..16, steering_only, fn _, execution ->
          {:queued, next} = TurnExecution.admit_prompt(execution, :follow_up, "follow up")
          next
        end)

      saved = {next_id, steering, follow_up, receipts} = TurnExecution.pending_inputs(full)
      assert TurnExecution.valid_pending_inputs?(saved)
      assert TurnExecution.admit_prompt(full, :follow_up, "extra") == {:error, :prompt_queue_full}

      extra = {next_id, 1, "extra", [], nil}
      oversized = {next_id + 1, steering, [extra | follow_up], receipts}
      refute TurnExecution.valid_pending_inputs?(oversized)
    end

    test "shares the encoded byte limit with live edits" do
      execution = queue(:follow_up, ["", ""])
      {_, steering, follow_up, _} = TurnExecution.pending_inputs(execution)
      empty_bytes = :erlang.external_size({steering, follow_up})
      text = :binary.copy("x", 16 * 1024 * 1024 - empty_bytes)

      assert {:ok, full} =
               TurnExecution.change_queued_input(execution, 1, 1, {:replace_text, text})

      saved = {next_id, [], [first, _second], receipts} = TurnExecution.pending_inputs(full)
      assert TurnExecution.valid_pending_inputs?(saved)

      assert TurnExecution.change_queued_input(full, 2, 1, {:replace_text, "x"}) ==
               {:error, :prompt_queue_full}

      oversized = {next_id, [], [first, {2, 2, "x", [], nil}], receipts}
      refute TurnExecution.valid_pending_inputs?(oversized)
    end

    test "keeps the order its user gave it" do
      {:ok, reordered} =
        :follow_up
        |> queue(["a", "b", "c"])
        |> TurnExecution.place_queued_input({3, 1}, {:before, {1, 1}})

      saved = TurnExecution.pending_inputs(reordered)

      assert TurnExecution.valid_pending_inputs?(saved)

      assert saved |> TurnExecution.restore_pending_inputs() |> queue_texts(:follow_up) == [
               "c",
               "a",
               "b"
             ]
    end

    test "written before queues could be reordered still loads" do
      saved = {4, [{1, 1, "s", [], nil}], [{2, 1, "a", [], nil}, {3, 2, "b", [], "b"}], []}

      assert TurnExecution.valid_pending_inputs?(saved)

      assert TurnExecution.queues(TurnExecution.restore_pending_inputs(saved)) ==
               {["s"], ["a", "b"]}
    end

    test "is refused when an id repeats, is not positive, or is not below the next id" do
      entry = fn id -> {id, 1, "text", [], nil} end

      for saved <- [
            {4, [], [entry.(2), entry.(2)], []},
            {4, [entry.(2)], [entry.(2)], []},
            {4, [], [entry.(0)], []},
            {4, [], [entry.(4)], []},
            {4, [], [entry.(3), entry.(5)], []}
          ] do
        refute TurnExecution.valid_pending_inputs?(saved)
      end
    end
  end

  defp queue(kind, texts) do
    Enum.reduce(texts, state(:exec, :thinking), fn text, execution ->
      {:queued, next} = TurnExecution.admit_prompt(execution, kind, text)
      next
    end)
  end

  defp queue_texts(execution, :steering), do: execution |> TurnExecution.queues() |> elem(0)
  defp queue_texts(execution, :follow_up), do: execution |> TurnExecution.queues() |> elem(1)

  defp state(mode, :idle), do: TurnExecution.new(mode)
  defp state(mode, :stopped), do: mode |> state(:thinking) |> TurnExecution.stop()

  defp state(mode, :admitting) do
    {:ok, admitting} = mode |> TurnExecution.new() |> TurnExecution.begin_admission()
    admitting
  end

  defp state(mode, :starting) do
    {:ok, starting} = mode |> TurnExecution.new() |> TurnExecution.begin_turn()
    starting
  end

  defp state(mode, :thinking) do
    {:ok, thinking} = mode |> state(:starting) |> TurnExecution.provider_started()
    thinking
  end

  defp state(mode, :approval_waiting) do
    {:accepted, waiting} =
      mode |> state(:thinking) |> TurnExecution.request_approval(approval("approval-1"))

    waiting
  end

  defp state(mode, :tool_execution) do
    {:ok, nil, running} =
      mode |> state(:thinking) |> TurnExecution.tool_started(tool_start("tool-1", "shell"))

    running
  end

  defp state(mode, :completion) do
    {:ok, completing} = mode |> state(:thinking) |> TurnExecution.begin_completion()
    completing
  end

  defp state(mode, :failure) do
    mode |> state(:thinking) |> TurnExecution.fail("boom")
  end

  defp approval(id) do
    ToolApproval.new(
      tool_call_id: id,
      name: "shell",
      args: %{"command" => "rm -rf /"},
      reply_to: self()
    )
  end

  defp approval_event(id) do
    %Event.ToolApproval{
      tool_call_id: id,
      name: "shell",
      args: %{"command" => "pwd"},
      reply_to: self()
    }
  end

  defp tool_start(id, name) do
    %Event.ToolStart{tool_call_id: id, name: name, args: %{}}
  end

  defp tool_end(id, name) do
    %Event.ToolEnd{
      tool_call_id: id,
      name: name,
      outcome: :complete,
      result: "ok",
      is_error: false
    }
  end

  defp inactive_phases, do: [:idle, :stopped, :failure]

  defp active_phases,
    do: [:admitting, :starting, :thinking, :approval_waiting, :tool_execution, :completion]

  defp approval_resume_phase(:approval_waiting), do: :thinking
  defp approval_resume_phase(phase), do: phase
end
