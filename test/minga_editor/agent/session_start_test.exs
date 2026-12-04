defmodule MingaEditor.Agent.SessionStartTest do
  @moduledoc """
  The Editor-side contract of a non-blocking Agent session start (#3934).

  The test process plays the Editor: it holds the state, receives the start's attach event and the manager's reply in its own mailbox, and feeds them through `MingaEditor.Agent.SessionStart` exactly as `MingaEditor.handle_info/2` does.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.AgentSessionStart
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.SessionStart
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.StartRequest
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Conversations

  describe "opening the Agent" do
    test "shows the starting composer without waiting for the session manager" do
      manager = silent_manager()
      opened = state(manager) |> AgentCommands.toggle_agent_split()

      assert_receive {:start_requested, ^manager, opts}
      assert [{subscriber, [questions?: true]}] = opts[:subscribers]
      assert subscriber == self()
      assert is_reference(opts[:start_token])

      assert Conversations.focused_id(opened) == opts[:session_id]
      refute Conversations.session(opened)
      assert opened.workspace.agent_ui.chat_lifecycle == :starting

      assert %{visible?: true, lifecycle: :starting} =
               Minga.Test.AgentWorkflowDriver.chat_model(opened)
    end

    test "a second open while the first start is in flight sends no second request" do
      manager = silent_manager()
      opened = state(manager) |> AgentCommands.toggle_agent_split()
      assert_receive {:start_requested, ^manager, _opts}

      again = opened |> AgentCommands.toggle_agent_split() |> AgentCommands.toggle_agent_split()
      refute_receive {:start_requested, ^manager, _opts}, 50
      assert map_size(again.agent_connection.session_starts) == 1
    end

    test "a key typed before the open edits the file and keys after it fill the starting draft" do
      before = state(silent_manager())
      file = before.workspace.buffers.active
      before = MingaEditor.Input.Router.route_key(before, ?x, 0)
      assert Minga.Buffer.content(file) == "ine one\nline two\nline three"

      opened = AgentCommands.toggle_agent_split(before)

      typed =
        Enum.reduce(~c"hi", opened, fn key, state ->
          MingaEditor.Input.Router.route_key(state, key, 0)
        end)

      assert PromptBuffer.prompt_text(typed.workspace.agent_ui) == "hi"
      assert typed.workspace.agent_ui.chat_lifecycle == :starting
      assert Minga.Buffer.content(file) == "ine one\nline two\nline three"
    end
  end

  test "a failed start reports in its own conversation, leaving the next split focused" do
    owner = self()

    manager =
      spawn_link(fn ->
        for _ <- 1..2 do
          receive do
            {:"$gen_call", from, {:start_session, opts}} ->
              send(owner, {:start_request, from, opts})
          end
        end

        for _ <- 1..2 do
          receive do
            {:reject, from} -> GenServer.reply(from, {:error, :no_capacity})
          end
        end
      end)

    alpha = state(manager) |> AgentSession.start_conversation([])
    alpha_id = Conversations.focused_id(alpha)
    assert_receive {:start_request, alpha_request, opts}
    assert opts[:session_id] == alpha_id

    beta = alpha |> AgentSession.start_conversation([])
    beta_id = Conversations.focused_id(beta)
    assert_receive {:start_request, beta_request, opts}
    assert opts[:session_id] == beta_id
    refute beta_id == alpha_id

    send(manager, {:reject, alpha_request})
    assert {:handled, with_failure} = SessionStart.response(beta, receive_reply())
    assert Conversations.focused_id(with_failure) == beta_id

    assert {:ok, %{ui: %{chat_lifecycle: {:failed, %StartFailure{}}}}} =
             Conversations.fetch(with_failure, alpha_id)

    send(manager, {:reject, beta_request})
    assert {:handled, _settled} = SessionStart.response(with_failure, receive_reply())
  end

  describe "failures keep the draft" do
    test "a start that does not reply before the deadline fails in its own split" do
      opened = state(silent_manager()) |> AgentCommands.toggle_agent_split() |> draft("kept")
      [token] = Map.keys(opened.agent_connection.session_starts)

      failed = SessionStart.timeout(opened, token)

      # A new session starts without recovering interrupted work.
      assert failed.workspace.agent_ui.chat_lifecycle ==
               {:failed, StartFailure.timed_out(StartRequest.new(true, false, nil))}

      assert TraditionalState.agent(failed.shell_runtime.state).error == nil
      assert PromptBuffer.prompt_text(failed.workspace.agent_ui) == "kept"
    end

    test "a manager error reply fails the starting split and keeps the draft" do
      manager = spawn_link(fn -> reply_once({:error, :no_capacity}) end)
      opened = state(manager) |> AgentCommands.toggle_agent_split() |> draft("kept")

      failed = AgentSessionStart.settle(opened)

      assert {:failed, %StartFailure{message: message, remedy: {:retry, %StartRequest{}}}} =
               failed.workspace.agent_ui.chat_lifecycle

      refute message =~ "no_capacity"
      assert PromptBuffer.prompt_text(failed.workspace.agent_ui) == "kept"
      assert failed.agent_connection.session_starts == %{}
    end

    test "a manager that exits during the start fails the starting split and keeps the draft" do
      manager = spawn(fn -> receive(do: ({:"$gen_call", _from, _request} -> exit(:crashed))) end)
      opened = state(manager) |> AgentCommands.toggle_agent_split() |> draft("kept")

      assert_receive {:DOWN, _ref, :process, ^manager, :crashed} = down, 1_000
      assert {:handled, failed} = SessionStart.response(opened, down)

      assert {:failed, %StartFailure{message: message, remedy: {:retry, %StartRequest{}}}} =
               failed.workspace.agent_ui.chat_lifecycle

      refute message =~ "crashed"
      assert PromptBuffer.prompt_text(failed.workspace.agent_ui) == "kept"
    end

    test "a session that starts after its deadline is stopped, not shown" do
      _catalog = LLMDB.providers()
      opened = state(MingaAgent.SessionManager) |> AgentCommands.toggle_agent_split()
      [token] = Map.keys(opened.agent_connection.session_starts)
      failed = SessionStart.timeout(opened, token)

      late = receive_reply()
      session = late_session(late)
      monitor = Process.monitor(session)
      {:handled, settled} = SessionStart.response(failed, late)

      assert_receive {:DOWN, ^monitor, :process, ^session, _reason}, 2_000
      refute Conversations.session(settled)
      assert settled.agent_connection.session_starts == %{}
    end
  end

  describe "readiness" do
    test "Send stays blocked with the starting status until the provider-ready broadcast" do
      _catalog = LLMDB.providers()
      opened = state(MingaAgent.SessionManager) |> AgentCommands.toggle_agent_split()
      bound = opened |> AgentSessionStart.settle() |> draft("hello")
      session = Conversations.session(bound)
      on_exit(fn -> MingaAgent.SessionManager.stop_session_by_pid(session) end)
      assert is_pid(session)
      assert bound.workspace.agent_ui.chat_lifecycle == :starting

      blocked = AgentCommands.submit_prompt(bound)
      assert PromptBuffer.prompt_text(blocked.workspace.agent_ui) == "hello"
      assert blocked.shell_runtime.state.notice.message =~ "still starting"

      ready = deliver_until_running(blocked, session)
      assert {:conversation, ^session} = ready.workspace.agent_ui.chat_lifecycle
    end
  end

  @spec state(GenServer.server()) :: MingaEditor.State.t()
  defp state(manager) do
    state = TestHelpers.base_state(rendering: :disabled)

    state =
      MingaEditor.WorkspaceWorkflow.install_tab_bar(state, TabBar.new(Tab.new_file(1, "f.ex")))

    connection = AgentConnection.new(Minga.Test.StubProvider)
    %{state | agent_connection: %{connection | session_manager: manager}}
  end

  @spec draft(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp draft(state, text) do
    MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
      state,
      PromptBuffer.set_prompt_text(state.workspace.agent_ui, text)
    )
  end

  # A manager that records the request and never replies.
  @spec silent_manager() :: pid()
  defp silent_manager do
    test = self()

    spawn_link(fn ->
      receive do
        {:"$gen_call", _from, {:start_session, opts}} ->
          send(test, {:start_requested, self(), opts})
          receive(do: (:never -> :ok))
      end
    end)
  end

  @spec reply_once(term()) :: :ok
  defp reply_once(reply) do
    receive do
      {:"$gen_call", from, {:start_session, _opts}} -> GenServer.reply(from, reply)
    end

    :ok
  end

  @spec receive_reply() :: term()
  defp receive_reply do
    receive do
      {[:alias | _ref], _reply} = reply -> reply
    after
      5_000 -> flunk("expected the session manager's reply")
    end
  end

  @spec late_session(term()) :: pid()
  defp late_session({_alias, {:ok, _id, session}}), do: session

  # Feeds the session's ordered events to the Editor until the provider runs.
  @spec deliver_until_running(MingaEditor.State.t(), pid()) :: MingaEditor.State.t()
  defp deliver_until_running(state, session) do
    receive do
      {:agent_event, ^session, event} ->
        {:noreply, state} = MingaEditor.handle_info({:agent_event, session, event}, state)

        case state.workspace.agent_ui.chat_lifecycle do
          {:conversation, ^session} -> state
          _starting -> deliver_until_running(state, session)
        end
    after
      5_000 -> flunk("expected the provider-ready connection broadcast")
    end
  end
end
