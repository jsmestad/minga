defmodule MingaEditor.Agent.WorkspaceStatusTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Question
  alias MingaAgent.Question.Target, as: QuestionTarget
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.StartRequest
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.WorkspaceStatus
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.{Conversation, Conversations}

  import Minga.Test.ScopedInputHelpers

  describe "active/1" do
    test "an attached conversation in front follows only its live Session" do
      state = base_state([]) |> mount_conversation(self(), "status-fixture")

      cases = [
        {AgentState.set_status(%AgentState{}, :error), :error},
        {AgentState.set_status(%AgentState{}, :tool_executing), :tool_executing},
        {approval_waiting(), :approval_waiting},
        {question_pending(), :needs_you}
      ]

      for {live, expected} <- cases do
        shown = Workflow.install_agent_state(state, %{live | session: self()})
        assert WorkspaceStatus.active(shown) == expected
      end
    end

    test "source speaks the remembered conversation's current stored status, not the old chat cache" do
      session = self()

      source =
        base_state([])
        |> mount_conversation(session, "status-fixture")
        |> Workflow.install_agent_state(
          AgentState.apply_session_snapshot(%AgentState{}, session, :idle, nil, nil, nil)
        )
        |> MingaEditor.Agent.ConversationWorkflow.focus_source()

      refute Conversations.focused_id(source)

      for status <- [:thinking, :tool_executing, :approval_waiting, :stopped, :idle, :error] do
        state =
          Conversations.update(source, "status-fixture", &Conversation.set_status(&1, status))

        assert WorkspaceStatus.active(state) == status
      end

      ended = Conversations.ended(source, "status-fixture", :idle)
      assert WorkspaceStatus.active(ended) == :idle
    end

    test "failed startup still needs the user after leaving the pane" do
      state = base_state([]) |> mount_conversation(nil, "status-fixture")
      failed = UIState.fail_start(UIState.new(), StartFailure.timed_out(StartRequest.default()))
      state = Workflow.install_agent_ui(state, failed)
      assert WorkspaceStatus.active(state) == :needs_you

      assert WorkspaceStatus.active(MingaEditor.Agent.ConversationWorkflow.focus_source(state)) ==
               :needs_you
    end

    test "ordinary source with no remembered conversation is idle" do
      assert WorkspaceStatus.active(base_state([])) == :idle
    end
  end

  test "working names running tasks without including a task awaiting an answer" do
    fixing = start_supervised!({Minga.Test.StubServer, []}, id: :fixing)
    waiting = start_supervised!({Minga.Test.StubServer, []}, id: :waiting)
    running = start_supervised!({Minga.Test.StubServer, []}, id: :running)
    state = base_state([])

    connection =
      Enum.reduce(
        [
          {fixing, "Fix the parser", :thinking},
          {waiting, "Rename the module", :approval_waiting},
          {running, "Write the docs", :tool_executing}
        ],
        state.agent_connection,
        fn {session, title, status}, connection ->
          connection
          |> AgentConnection.follow_task(session, 0)
          |> AgentConnection.observe_task_event(session, {:title_changed, title}, 0)
          |> AgentConnection.observe_task_event(session, {:status_changed, status}, 0)
        end
      )

    assert Enum.sort(WorkspaceStatus.working(%{state | agent_connection: connection})) ==
             ["Fix the parser", "Write the docs"]

    assert WorkspaceStatus.working(state) == []
  end

  defp approval_waiting do
    approval =
      Public.new(
        ApprovalTarget.new("status-fixture", "request", "tool-call"),
        "shell",
        %{},
        Preview.new(:args, "", [])
      )

    %AgentState{}
    |> AgentState.set_status(:tool_executing)
    |> AgentState.set_pending_approval(PendingApproval.new(self(), approval))
  end

  defp question_pending do
    {:ok, question} = Question.new("Which file?", ["a.ex", "b.ex"])

    target = %QuestionTarget{
      session_id: "status-fixture",
      request_id: "request",
      checkpoint_id: "checkpoint",
      tool_call_id: "tool-call"
    }

    %AgentState{}
    |> AgentState.set_status(:thinking)
    |> AgentState.project_question(self(), {target, question})
  end
end
