defmodule MingaEditor.Agent.ConnectionLocalityTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Credentials.Secret
  alias MingaAgent.OAuth.{Flow, ManualReady}
  alias MingaAgent.Session
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionManager.SessionRestartedEvent
  alias MingaEditor.Agent.{ConnectionInput, ConnectionPrompt, ConnectionSetup, UIState}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.{Viewport, Window, WindowTree}

  @method {:api_key, "openai"}
  @manual_url "https://example.invalid/authorize"
  @sentinel "synthetic-test-input"

  test "remote attachment and remote acquisition offers cannot display or dispatch local credentials" do
    supervisor = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: supervisor})
    remote = remote_pid()
    session = start_supervised!({Minga.Test.StubServer, []})

    cases = [
      {remote, nil, self(), [@method, :oauth_browser, :oauth_manual]},
      {session, RemoteSession.new("loopback", "conversation", :connected), self(),
       [@method, :oauth_browser, :oauth_manual]},
      {session, nil, remote, []}
    ]

    for {pid, remote_attachment, worker, requests} <- cases do
      ref = make_ref()
      connection = connection(pid, "conversation", ref)
      target = connection.target
      state = editor(connection, scheduler, remote_attachment)

      for method <- requests do
        message = {:connection_input_requested, target.session_id, target, ref, method}
        assert {:noreply, offered} = MingaEditor.handle_info({:agent_event, pid, message}, state)
        assert offered.shell_runtime.state.modal == :none

        assert {:ok, %{ui: %{connection_prompt: nil}}} =
                 Conversations.fetch(offered, target.session_id)
      end

      ready = ManualReady.new(target, ref, worker, "synthetic-flow", @manual_url)
      message = {:oauth_manual_requested, target.session_id, ready}
      assert {:noreply, offered} = MingaEditor.handle_info({:agent_event, pid, message}, state)
      assert offered.shell_runtime.state.modal == :none

      assert {:ok, %{ui: %{connection_prompt: nil}}} =
               Conversations.fetch(offered, target.session_id)

      kinds = if requests == [], do: [], else: [@method]

      for kind <- [{:oauth_manual, worker, "synthetic-flow"} | kinds] do
        # Exercise submission independently of offer admission, with an exact but ineligible prompt.
        prompt = %ConnectionPrompt{target: target, operation_ref: ref, kind: kind}
        ui = UIState.offer_connection_prompt(state.workspace.agent_ui, prompt)
        forged = Workflow.install_agent_ui(state, ui)
        assert ConnectionSetup.resume(forged, prompt).shell_runtime.state.modal == :none
        assert ConnectionSetup.submit(forged, prompt, Secret.new(@sentinel)) == forged
      end
    end

    assert Task.Supervisor.children(supervisor) == []
  end

  test "secret-bearing dispatch wrappers refuse nonlocal destinations before any send" do
    ref = make_ref()
    remote_pid = remote_pid()
    remote = ConnectionTarget.new(remote_pid, "remote", nil, make_ref())
    local = ConnectionTarget.new(self(), "local", nil, make_ref())
    supervisor = start_supervised!({Task.Supervisor, []})
    input = Secret.new(@sentinel)

    for {target, kind} <- [{remote, @method}, {local, {:oauth_manual, remote_pid, "flow"}}] do
      assert {:error, :local_credentials_only} =
               ConnectionInput.start(supervisor, self(), target, ref, kind, input)
    end

    assert Task.Supervisor.children(supervisor) == []

    assert {:error, :local_credentials_only} =
             Flow.complete_connection(remote_pid, ref, "flow", input)

    assert {:error, :local_credentials_only} =
             Flow.run_connection(remote, ref, :oauth_browser, self(), fn _ ->
               flunk("acquired")
             end)

    assert {:error, :local_credentials_only} =
             Session.commit_api_key(remote_pid, remote, ref, "openai", input)

    assert {:error, :local_credentials_only} =
             Session.commit_oauth(remote_pid, remote, ref, input)

    assert {:error, :local_credentials_only} = Session.commit_oauth(self(), remote, ref, input)
  end

  test "Home immediately clears sensitive input without moving an offered request to another task" do
    session = start_supervised!({Minga.Test.StubServer, []})
    state = local_prompt(session, "conversation") |> add_other_conversation()
    assert PromptUI.sensitive_input?(state)
    state = PromptUI.insert_text(state, @sentinel)

    home = MingaEditor.Commands.execute(state, :project_home)
    refute PromptUI.sensitive_input?(home)
    assert home.shell_runtime.state.modal == :none
    assert Conversations.focused_id(home) == nil
    assert {:ok, %{session: ^session}} = Conversations.fetch(home, "conversation")
    assert {:ok, %{ui: %{connection_prompt: nil}}} = Conversations.fetch(home, "other")
  end

  test "managed PID replacement retires typed input before arrival for the replacement" do
    id = "conversation"
    old = start_supervised!({Minga.Test.StubServer, []})
    session_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    name = :"locality_manager_#{System.unique_integer([:positive])}"

    manager =
      start_supervised!({SessionManager, name: name, session_supervisor: session_supervisor})

    assert {:ok, ^id, replacement} =
             SessionManager.start_session(manager,
               session_id: id,
               provider: Minga.Test.SessionMockProvider,
               persist?: false,
               hooks_enabled?: false
             )

    state = local_prompt(old, id) |> add_other_conversation()
    state = put_in(state.agent_connection.session_manager, manager)
    assert PromptUI.sensitive_input?(state)
    state = PromptUI.insert_text(state, @sentinel)

    event = %SessionRestartedEvent{
      session_id: id,
      old_pid: old,
      new_pid: replacement,
      reason: :killed
    }

    assert {:noreply, replaced} =
             MingaEditor.handle_info({:minga_event, :agent_session_restarted, event}, state)

    assert {:ok, %{session: ^replacement}} = Conversations.fetch(replaced, id)
    assert Conversations.focused_id(replaced) == id
    assert replaced.shell_runtime.state.modal == :none
    assert {:ok, %{ui: %{connection_prompt: nil}}} = Conversations.fetch(replaced, "other")
  end

  defp add_other_conversation(state),
    do: Conversations.open(state, Conversation.new("other", UIState.new()))

  defp local_prompt(session, id) do
    ref = make_ref()
    connection = connection(session, id, ref)
    connection |> editor(nil, nil) |> ConnectionSetup.offer(connection.target, ref, @method)
  end

  defp editor(connection, scheduler, remote) do
    %{session: session, session_id: id} = connection.target
    chat = Window.new_agent_chat(1, id, Viewport.new(80, 24), nil)
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => chat})
    ui = UIState.project_connection(UIState.new(), connection)

    entry =
      id
      |> Conversation.new(ui)
      |> Conversation.attach(session)
      |> Conversation.set_remote_session(remote)

    %State{
      frontend: %State.Frontend{rendering: :disabled},
      workspace: %SessionState{windows: windows, agent_ui: ui, keymap_scope: :agent},
      effect_scheduler: scheduler
    }
    |> Conversations.open(entry)
    |> Conversations.remember(id)
  end

  defp connection(session, id, ref) do
    %ConnectionSnapshot{
      target: ConnectionTarget.new(session, id, nil, make_ref()),
      conversation: make_ref(),
      credential_readiness: :unconfigured,
      model_selection: nil,
      provider_phase: :stopped,
      operation: {:connecting, ref},
      problem: nil
    }
  end

  # A remote-shaped PID without starting a peer or opening a distribution connection.
  defp remote_pid do
    host = "credential-fixture@invalid"
    :erlang.binary_to_term(<<131, 88, 119, byte_size(host), host::binary, 1::32, 0::32, 1::32>>)
  end
end
