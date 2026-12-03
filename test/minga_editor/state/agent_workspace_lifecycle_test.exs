defmodule MingaEditor.State.AgentWorkspaceLifecycleTest do
  @moduledoc """
  Tests workspace ownership for agent session and UI state.
  """

  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project.FileRef
  alias MingaAgent.EventLog.EventRecord
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.{Range, Reference}
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.RetainedOutputTarget
  alias MingaEditor.Agent.SessionEventWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.PickerUI
  alias MingaEditor.UI.Picker.{AgentRetainedOutputCopy, AgentRetainedOutputSource}
  alias MingaEditor.UI.Picker.{Candidate, Item}
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Agent, as: TabAgent
  alias MingaEditor.State.Workspace.Agent, as: WorkspaceAgent
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.State.Workspace
  alias MingaEditor.State.Workspace.Persistence
  alias MingaEditor.UI.Picker.{AgentSessionSource, Context}
  alias MingaEditor.VimState
  alias MingaEditor.Window

  test "switching file tabs in a workspace preserves active agent UI without mirroring" do
    state = state_with_agent_workspace_tabs()

    state =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        state,
        (&put_prompt(&1, "draft one")).(state.workspace.agent_ui)
      )

    state = MingaEditor.TabWorkflow.switch(state, 2)

    assert prompt_text(state.workspace.agent_ui) == "draft one"

    assert workspace_payload(TabBar.active_workspace(state.shell_runtime.state.tab_bar)).agent_ui ==
             nil

    state = MingaEditor.TabWorkflow.switch(state, 1)

    assert prompt_text(state.workspace.agent_ui) == "draft one"

    assert workspace_payload(TabBar.active_workspace(state.shell_runtime.state.tab_bar)).agent_ui ==
             nil
  end

  test "opening a new file from the active agent tab preserves prompt and transcript when switching back" do
    {:ok, _session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)

    {state, _workspace_id, _file_ref, agent_tab_id} =
      state_with_active_remote_agent_workspace(session)

    {:ok, new_buffer} = BufferProcess.start_link(content: "new file")

    ui =
      state.workspace.agent_ui
      |> put_prompt("agent draft")
      |> put_transcript_projection("kept transcript", 7)

    state = %{state | workspace: MingaEditor.Session.State.set_agent_ui(state.workspace, ui)}
    opened = MingaEditor.Handlers.BufferRegistry.add_buffer(state, new_buffer, context: :open)

    assert prompt_text(opened.workspace.agent_ui) == "agent draft"

    assert Minga.Test.TranscriptFixture.messages(opened.workspace.agent_ui.panel.transcript) ==
             [{:assistant, "kept transcript"}]

    restored = MingaEditor.TabWorkflow.switch(opened, agent_tab_id)

    assert prompt_text(restored.workspace.agent_ui) == "agent draft"
    assert restored.workspace.agent_ui.panel.transcript.version == 7
  end

  test "unchanged agent tab switches no-op before stashing outgoing UI" do
    state = state_with_agent_workspace_tabs() |> MingaEditor.TabWorkflow.switch(2)

    state =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        state,
        (&put_prompt(&1, "active draft")).(state.workspace.agent_ui)
      )

    active_tab_id = TabBar.active(state.shell_runtime.state.tab_bar).id

    without_workspace_agent_ui_stash(fn ->
      state = MingaEditor.TabWorkflow.switch(state, active_tab_id)

      assert prompt_text(state.workspace.agent_ui) == "active draft"

      assert workspace_payload(TabBar.active_workspace(state.shell_runtime.state.tab_bar)).agent_ui ==
               nil

      state = MingaEditor.TabWorkflow.switch(state, 999)

      assert prompt_text(state.workspace.agent_ui) == "active draft"

      assert workspace_payload(TabBar.active_workspace(state.shell_runtime.state.tab_bar)).agent_ui ==
               nil
    end)
  end

  test "switching to a manual workspace clears active agent UI and stashes the outgoing workspace UI" do
    state = state_with_tabs()
    ui_two = put_prompt(UIState.new(), "workspace two")
    {tab_bar, workspace_two} = TabBar.add_workspace(state.shell_runtime.state.tab_bar, "Agent")

    tab_bar =
      tab_bar
      |> TabBar.move_tab_to_workspace(2, workspace_two.id)
      |> TabBar.switch_to(2)
      |> TabBar.set_workspace_agent_ui(workspace_two.id, ui_two)

    state =
      state
      |> then(fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)
      |> then(fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.set_agent_ui(workspace, ui_two)
              end)
        }
      end)

    state = MingaEditor.TabWorkflow.switch(state, 1)

    assert prompt_text(state.workspace.agent_ui) == ""

    assert prompt_text(
             workspace_agent_ui(
               TabBar.get_workspace(state.shell_runtime.state.tab_bar, workspace_two.id)
             )
           ) == "workspace two"
  end

  test "closing a workspace clears stale agent UI after tabs migrate to manual" do
    state = state_with_tabs()
    ui_two = put_prompt(UIState.new(), "workspace two")
    {tab_bar, workspace_two} = TabBar.add_workspace(state.shell_runtime.state.tab_bar, "Agent")

    tab_bar =
      tab_bar
      |> TabBar.move_tab_to_workspace(2, workspace_two.id)
      |> TabBar.switch_to(2)
      |> TabBar.set_workspace_agent_ui(workspace_two.id, ui_two)

    state =
      state
      |> then(fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)
      |> then(fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.set_agent_ui(workspace, ui_two)
              end)
        }
      end)

    state = MingaEditor.Commands.Workspace.workspace_close(state)

    assert TabBar.active_workspace_id(state.shell_runtime.state.tab_bar) == 0
    assert prompt_text(state.workspace.agent_ui) == ""
  end

  test "closing an inactive workspace preserves active session UI when the active payload is transferred" do
    state = state_with_agent_workspace_tabs() |> MingaEditor.TabWorkflow.switch(2)

    state =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        state,
        (&put_prompt(&1, "active draft")).(state.workspace.agent_ui)
      )

    {tab_bar, inactive_workspace} =
      TabBar.add_workspace(state.shell_runtime.state.tab_bar, "Agent")

    state =
      then(state, fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)

    {shell_state, workspace} =
      Traditional.handle_gui_action(
        state.shell_runtime.state,
        state.workspace,
        {:workspace_close, inactive_workspace.id}
      )

    state = %{
      state
      | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state),
        workspace: workspace
    }

    assert prompt_text(state.workspace.agent_ui) == "active draft"

    assert workspace_payload(TabBar.active_workspace(state.shell_runtime.state.tab_bar)).agent_ui ==
             nil
  end

  test "workspace close fallback transfers active workspace UI and clears the payload" do
    state = state_with_agent_workspace_tabs() |> MingaEditor.TabWorkflow.switch(2)
    active_workspace_id = TabBar.active_workspace_id(state.shell_runtime.state.tab_bar)
    stale_ui = put_prompt(UIState.new(), "fallback transfer")

    {tab_bar, inactive_workspace} =
      state.shell_runtime.state.tab_bar
      |> TabBar.set_workspace_agent_ui(active_workspace_id, stale_ui)
      |> TabBar.add_workspace("Agent")

    state =
      then(state, fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)

    {shell_state, workspace} =
      Traditional.handle_gui_action(
        state.shell_runtime.state,
        state.workspace,
        {:workspace_close, inactive_workspace.id}
      )

    state = %{
      state
      | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state),
        workspace: workspace
    }

    assert prompt_text(state.workspace.agent_ui) == "fallback transfer"

    assert workspace_payload(TabBar.active_workspace(state.shell_runtime.state.tab_bar)).agent_ui ==
             nil
  end

  @tag :tmp_dir
  test "switching to inactive remote workspace commits replay cursor after successful replay", %{
    tmp_dir: dir
  } do
    fixture = MingaAgent.Test.ModelSelectionFixture

    session =
      Minga.Test.SessionCase.start_test_session(
        provider: MingaAgent.Providers.Native,
        session_id: "remote-session",
        hooks_enabled?: false,
        provider_opts: [
          model: fixture.model_intent(),
          model_resolver_opts: fixture.resolver_opts(),
          credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
          project_root: dir,
          tools: [],
          mcp_enabled?: false
        ]
      )

    assert %{
             credential_readiness: :configured,
             credentials_configured: true,
             model_selection: %MingaAgent.ModelSelection{}
           } = Session.editor_snapshot(session)

    assert :ok = Session.add_system_message(session, "Remote work is ready to resume.")
    state = state_with_agent_workspace_tabs()
    initial_tab_id = TabBar.active(state.shell_runtime.state.tab_bar).id
    catchup = [%{EventRecord.new("remote-session", :message_changed, %{}) | id: 42}]

    {tab_bar, agent_tab} = TabBar.add(state.shell_runtime.state.tab_bar, :agent, "Remote Agent")
    {tab_bar, remote_workspace} = TabBar.add_workspace(tab_bar, "Remote Agent", session)

    remote_workspace =
      remote_workspace
      |> Workspace.with_project_root(dir)
      |> Workspace.put_remote_session("home", "remote-session", :connected, 41)

    assert :ok = Persistence.write(remote_workspace, remote_workspace.project_root)

    tab_bar =
      tab_bar
      |> TabBar.accept_workspace(remote_workspace)
      |> TabBar.move_tab_to_workspace(agent_tab.id, remote_workspace.id)
      |> TabBar.set_workspace_agent_ui(remote_workspace.id, UIState.new())
      |> TabBar.set_workspace_pending_catchup_events(remote_workspace.id, catchup)
      |> TabBar.switch_to(initial_tab_id)

    state =
      then(state, fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)

    state =
      state
      |> MingaEditor.TabWorkflow.switch(agent_tab.id)
      |> Minga.Test.TranscriptSyncDriver.settle()

    assert Runtime.active_session(state.shell_runtime) == session

    drained_workspace =
      TabBar.get_workspace(state.shell_runtime.state.tab_bar, remote_workspace.id)

    first_messages =
      Minga.Test.TranscriptFixture.messages(state.workspace.agent_ui.panel.transcript)

    assert {:system, "Remote work is ready to resume.", :info} in first_messages
    assert workspace_payload(drained_workspace).pending_catchup_events == []
    assert workspace_payload(drained_workspace).remote_session.last_seen_event_id == 42

    assert {:ok, persisted} =
             Persistence.read(
               Persistence.path_for(remote_workspace.project_root, remote_workspace.id),
               remote_workspace.project_root
             )

    assert workspace_payload(persisted).remote_session.last_seen_event_id == 42

    state = MingaEditor.TabWorkflow.switch(state, initial_tab_id)

    state =
      state
      |> MingaEditor.TabWorkflow.switch(agent_tab.id)
      |> Minga.Test.TranscriptSyncDriver.settle()

    assert Minga.Test.TranscriptFixture.messages(state.workspace.agent_ui.panel.transcript) ==
             first_messages

    assert workspace_payload(
             TabBar.get_workspace(state.shell_runtime.state.tab_bar, remote_workspace.id)
           ).pending_catchup_events ==
             []
  end

  test "switching workspaces restores that workspace's agent UI and session" do
    state = state_with_agent_workspace_tabs()

    session_one =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    session_two =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    ui_one = put_prompt(UIState.new(), "workspace one")
    ui_two = put_prompt(UIState.new(), "workspace two")

    {tab_bar, workspace_two} =
      TabBar.add_workspace(state.shell_runtime.state.tab_bar, "Agent", session_two)

    workspace_one_id = TabBar.active_workspace_id(tab_bar)

    tab_bar =
      tab_bar
      |> TabBar.move_tab_to_workspace(2, workspace_two.id)
      |> TabBar.set_workspace_session(workspace_one_id, session_one)
      |> TabBar.set_workspace_agent_ui(workspace_one_id, ui_one)
      |> TabBar.set_workspace_agent_ui(workspace_two.id, ui_two)

    state =
      state
      |> then(fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)
      |> then(fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.set_agent_ui(workspace, ui_one)
              end)
        }
      end)

    state = MingaEditor.TabWorkflow.switch(state, 2)

    assert prompt_text(state.workspace.agent_ui) == "workspace two"

    assert prompt_text(
             workspace_agent_ui(
               TabBar.get_workspace(state.shell_runtime.state.tab_bar, workspace_one_id)
             )
           ) == "workspace one"

    assert workspace_payload(
             TabBar.get_workspace(state.shell_runtime.state.tab_bar, workspace_two.id)
           ).agent_ui == nil

    assert MingaEditor.Shell.Runtime.active_session(state.shell_runtime) ==
             session_two
  end

  test "restarting an active agent workspace reuses the workspace and preserves files and UI" do
    _providers = LLMDB.providers()
    {:ok, _session_id, old_session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(old_session) end)
    old_ref = Process.monitor(old_session)
    {state, workspace_id, file_ref} = state_with_active_agent_workspace(old_session)

    state = %{
      state
      | agent_connection: MingaEditor.State.AgentConnection.new(Minga.Test.StubProvider)
    }

    state =
      state
      |> AgentSession.restart_session("Restarting agent")
      |> Minga.Test.AgentSessionStart.settle()

    new_session = MingaEditor.Shell.Runtime.active_session(state.shell_runtime)
    on_exit(fn -> stop_session(new_session) end)

    assert_receive {:DOWN, ^old_ref, :process, ^old_session, _reason}
    assert is_pid(new_session)
    refute new_session == old_session

    tab_bar = state.shell_runtime.state.tab_bar
    assert TabBar.active_workspace_id(tab_bar) == workspace_id
    workspace = TabBar.get_workspace(tab_bar, workspace_id)
    assert workspace_payload(workspace).session == new_session
    assert workspace.files == [file_ref]
    assert workspace_payload(workspace).agent_ui == nil
    assert prompt_text(state.workspace.agent_ui) == "restart draft"
    assert TabBar.active(tab_bar).payload.session == new_session
    assert Enum.count(tab_bar.workspaces, &(&1.kind == :agent)) == 1
  end

  test "with a file in front, a restarted Session is still the conversation shown last" do
    old = spawn_link(fn -> Process.sleep(:infinity) end)

    # A replacement that disconnects before answering exercises the same missing-snapshot path without waiting for a call timeout.
    replacement =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", _from, :editor_snapshot} -> :ok
           end
         end},
        restart: :temporary
      )

    {state, workspace_id, _file_ref} = state_with_active_agent_workspace(old)

    # The conversation was working when a file in the manual workspace took the front.
    shell = state.shell_runtime.state
    {tab_bar, file_tab} = TabBar.add(shell.tab_bar, :file, "manual.ex")

    tab_bar =
      tab_bar
      |> TabBar.set_workspace_agent_status(workspace_id, :thinking)
      |> TabBar.switch_to(file_tab.id)

    agent =
      shell
      |> MingaEditor.Shell.Traditional.State.agent()
      |> AgentState.apply_session_snapshot(old, :thinking, nil, nil, nil)

    shell =
      shell
      |> MingaEditor.Shell.Traditional.State.install_tab_bar(tab_bar)
      |> MingaEditor.Shell.Traditional.State.replace_agent(agent)

    state = %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell)
    }

    assert MingaEditor.Shell.Runtime.active_session(state.shell_runtime) == nil

    restarted =
      BufferManagement.handle_agent_session_restarted(state, "id", old, replacement, :killed)

    shell = restarted.shell_runtime.state
    assert AgentState.session(MingaEditor.Shell.Traditional.State.agent(shell)) == replacement

    # The file's modeline goes on speaking for that conversation, as the Spaces bar does.
    assert MingaEditor.Agent.WorkspaceStatus.active(shell, restarted.workspace.agent_ui) ==
             :thinking
  end

  test "restarting from a file tab reuses the active agent workspace" do
    _providers = LLMDB.providers()
    {:ok, _session_id, old_session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(old_session) end)
    old_ref = Process.monitor(old_session)
    {state, workspace_id, file_ref} = state_with_active_agent_workspace(old_session)

    state = %{
      state
      | agent_connection: MingaEditor.State.AgentConnection.new(Minga.Test.StubProvider)
    }

    agent_tab_id = TabBar.active(state.shell_runtime.state.tab_bar).id

    state = MingaEditor.TabWorkflow.switch(state, 1)
    assert TabBar.active(state.shell_runtime.state.tab_bar).kind == :file
    assert TabBar.active_workspace_id(state.shell_runtime.state.tab_bar) == workspace_id

    state =
      state
      |> AgentSession.restart_session("Restarting agent")
      |> Minga.Test.AgentSessionStart.settle()

    new_session = MingaEditor.Shell.Runtime.active_session(state.shell_runtime)
    on_exit(fn -> stop_session(new_session) end)

    assert_receive {:DOWN, ^old_ref, :process, ^old_session, _reason}
    assert is_pid(new_session)
    refute new_session == old_session

    tab_bar = state.shell_runtime.state.tab_bar
    workspace = TabBar.get_workspace(tab_bar, workspace_id)
    agent_tab = TabBar.get(tab_bar, agent_tab_id)

    assert TabBar.active(tab_bar).kind == :file
    assert TabBar.active_workspace_id(tab_bar) == workspace_id
    assert workspace_payload(workspace).session == new_session
    assert workspace.files == [file_ref]
    assert workspace_payload(workspace).agent_ui == nil
    assert prompt_text(state.workspace.agent_ui) == "restart draft"
    assert agent_tab.payload.session == new_session
    refute Enum.any?(tab_bar.tabs, &match?(%Tab{payload: %TabAgent{session: ^old_session}}, &1))
    refute Enum.any?(tab_bar.workspaces, &(workspace_session(&1) == old_session))
    assert Enum.count(tab_bar.workspaces, &(&1.kind == :agent)) == 1
  end

  test "Sessions rejects stale live rows after a same-process reset or a process replacement" do
    {:ok, _, outgoing} = SessionManager.start_session([])
    {:ok, first_id, first} = SessionManager.start_session([])
    {:ok, replacement_id, replacement} = SessionManager.start_session([])
    on_exit(fn -> Enum.each([outgoing, first, replacement], &stop_session/1) end)

    {state, _, _} = state_with_active_agent_workspace(outgoing)
    {state, _target, workspace} = add_inactive_picker_tab(state, first)
    originally_displayed = live_picker_choice(state, first_id)

    assert :ok = Session.new_session(first)
    reset_id = Session.session_id(first)
    refute reset_id == first_id

    rejected = AgentSessionSource.on_select(originally_displayed, state)
    assert Runtime.active_session(rejected.shell_runtime) == outgoing
    assert prompt_text(rejected.workspace.agent_ui) == "restart draft"

    reset_choice = live_picker_choice(rejected, reset_id)
    selected = AgentSessionSource.on_select(reset_choice, rejected)
    assert Runtime.active_session(selected.shell_runtime) == first

    state =
      install_picker_tab_bar(
        state,
        TabBar.set_workspace_session(state.shell_runtime.state.tab_bar, workspace.id, replacement)
      )

    rejected = AgentSessionSource.on_select(reset_choice, state)
    assert Runtime.active_session(rejected.shell_runtime) == outgoing
    assert prompt_text(rejected.workspace.agent_ui) == "restart draft"

    fresh = live_picker_choice(rejected, replacement_id)
    selected = AgentSessionSource.on_select(fresh, rejected)
    assert Runtime.active_session(selected.shell_runtime) == replacement
  end

  test "Sessions selects a sessionless tab only while it has no Session" do
    {:ok, _, outgoing} = SessionManager.start_session([])
    {:ok, _, replacement} = SessionManager.start_session([])
    on_exit(fn -> Enum.each([outgoing, replacement], &stop_session/1) end)

    {state, _, _} = state_with_active_agent_workspace(outgoing)
    {state, target, workspace} = add_inactive_picker_tab(state, nil)
    empty_choice = live_picker_choice(state, target.id)

    selected = AgentSessionSource.on_select(empty_choice, state)
    assert TabBar.active(selected.shell_runtime.state.tab_bar).id == target.id
    assert Runtime.active_session(selected.shell_runtime) == nil

    tab_bar =
      TabBar.set_workspace_session(state.shell_runtime.state.tab_bar, workspace.id, replacement)

    updated = install_picker_tab_bar(state, tab_bar)
    rejected = AgentSessionSource.on_select(empty_choice, updated)
    assert Runtime.active_session(rejected.shell_runtime) == outgoing
    assert prompt_text(rejected.workspace.agent_ui) == "restart draft"
  end

  @tag :tmp_dir
  test "saved Sessions choices cannot replace a changed workspace or conversation", %{
    tmp_dir: dir
  } do
    first =
      Minga.Test.SessionCase.start_test_session(
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: dir
      )

    second =
      Minga.Test.SessionCase.start_test_session(
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: dir
      )

    second_id = Session.session_id(second)
    saved_id = "saved-picker-choice"

    snapshot = %MingaAgent.DraftSnapshot{
      text: "original saved draft",
      cursor: {0, 0},
      paste_blocks: [],
      attachments: []
    }

    assert {:ok, 1} = MingaAgent.SessionStore.save_presentation(saved_id, 0, snapshot, dir)
    {state, _owner, _file} = state_with_active_agent_workspace(first)
    {state, other_tab, _workspace} = add_inactive_picker_tab(state, second)
    original_tab = TabBar.active(state.shell_runtime.state.tab_bar).id
    original_id = Session.session_id(first)
    original_choice = saved_picker_choice(state, dir, saved_id)

    other = MingaEditor.TabWorkflow.switch(state, other_tab.id)
    other = AgentSessionSource.on_select(original_choice, other)
    assert Runtime.active_session(other.shell_runtime) == second
    assert Session.session_id(second) == second_id
    assert Session.session_id(first) == original_id

    fresh_other_choice = saved_picker_choice(other, dir, saved_id)
    other = AgentSessionSource.on_select(fresh_other_choice, other)
    assert Session.session_id(second) == saved_id
    assert :ok = Session.new_session(second)

    original = MingaEditor.TabWorkflow.switch(other, original_tab)
    assert :ok = Session.new_session(first)
    reset_id = Session.session_id(first)
    fresh_original_choice = saved_picker_choice(original, dir, saved_id)
    blocked = AgentSessionSource.on_select(fresh_original_choice, original)
    assert Session.session_id(first) == reset_id
    assert prompt_text(blocked.workspace.agent_ui) == "restart draft"

    BufferProcess.replace_content(blocked.workspace.agent_ui.panel.prompt_buffer, "")
    rejected = AgentSessionSource.on_select(original_choice, blocked)
    assert Session.session_id(first) == reset_id
    assert prompt_text(rejected.workspace.agent_ui) == ""

    AgentSessionSource.on_select(fresh_original_choice, rejected)
    assert Session.session_id(first) == saved_id
  end

  test "GUI workspace close stops the owned session and refreshes the active session UI" do
    {:ok, _session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    ref = Process.monitor(session)
    {state, workspace_id, _file_ref} = state_with_active_agent_workspace(session)

    {shell_state, workspace} =
      Traditional.handle_gui_action(
        state.shell_runtime.state,
        state.workspace,
        {:workspace_close, workspace_id}
      )

    assert_receive {:DOWN, ^ref, :process, ^session, _reason}
    assert TabBar.get_workspace(shell_state.tab_bar, workspace_id) == nil
    assert TabBar.active_workspace_id(shell_state.tab_bar) == 0
    assert prompt_text(workspace.agent_ui) == ""
    assert SessionManager.session_id_for_pid(session) == {:error, :not_found}
  end

  test "closing the original Agent workspace dismisses a loaded or pending retained output picker" do
    for phase <- [:loading, :ready] do
      {:ok, _session_id, session} = SessionManager.start_session([])
      on_exit(fn -> stop_session(session) end)
      {state, workspace_id, _file_ref} = state_with_active_agent_workspace(session)
      %{connection: connection} = Session.editor_snapshot(session)
      ui = state.workspace.agent_ui |> put_prompt("") |> UIState.project_connection(connection)
      state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
      context = %{origin: {workspace_id, connection.target}}
      {state, revision} = PickerUI.open_loading(state, AgentRetainedOutputSource, context)

      state =
        case phase do
          :loading ->
            state

          :ready ->
            items = [%Item{id: :copy, label: "Copy retained output"}]

            {:ok, ready} =
              PickerUI.apply_fetch_result(
                state,
                AgentRetainedOutputSource,
                revision,
                {:ok, items, Candidate.from_items(items), %{}}
              )

            ready
        end

      assert {:picker, _payload} = state.shell_runtime.state.modal
      closed = GuiActionHandler.dispatch(state, {:workspace_close, workspace_id})
      assert TabBar.get_workspace(closed.shell_runtime.state.tab_bar, workspace_id) == nil
      assert closed.shell_runtime.state.modal == :none

      assert :stale ==
               PickerUI.apply_fetch_result(
                 closed,
                 AgentRetainedOutputSource,
                 revision,
                 {:error, "Delayed result from the closed workspace"}
               )
    end
  end

  test "retained output stays selectable after a read or clipboard failure" do
    {:ok, _session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    {state, workspace_id, _file_ref} = state_with_active_agent_workspace(session)
    %{connection: connection} = Session.editor_snapshot(session)
    state = SessionEventWorkflow.connection_changed(state, session, connection)
    context = %{origin: {workspace_id, connection.target}}
    {state, revision} = PickerUI.open_loading(state, AgentRetainedOutputSource, context)
    items = [%Item{id: :copy, label: "Copy bytes 0–4096", meta: %{view: "last good page"}}]

    assert {:ok, ready} =
             PickerUI.apply_fetch_result(
               state,
               AgentRetainedOutputSource,
               revision,
               {:ok, items, Candidate.from_items(items), %{}}
             )

    assert {:ok, read_failed} =
             PickerUI.apply_fetch_result(
               ready,
               AgentRetainedOutputSource,
               revision,
               {:error, "Retained range expired"}
             )

    assert {:picker,
            %{picker_ui: %{load_status: {:error, "Retained range expired"}, picker: picker}}} =
             read_failed.shell_runtime.state.modal

    assert ^items = picker.filtered

    effect = %AgentRetainedOutputCopy{bytes: "last good page", revision: revision}
    request = Request.new(effect, :system_clipboard, Policy.fifo(0))
    outcome = Outcome.failed(request, :clipboard_unavailable)

    assert {copy_failed, ^outcome} = AgentRetainedOutputCopy.apply(ready, outcome)

    assert {:picker,
            %{picker_ui: %{load_status: {:error, "Copy not confirmed. Retry."}, picker: picker}}} =
             copy_failed.shell_runtime.state.modal

    assert ^items = picker.filtered
  end

  test "a new conversation generation closes retained output and rejects pending results in the same workspace" do
    {:ok, _session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    {state, workspace_id, _file_ref} = state_with_active_agent_workspace(session)
    %{connection: connection} = Session.editor_snapshot(session)
    state = SessionEventWorkflow.connection_changed(state, session, connection)
    context = %{origin: {workspace_id, connection.target}}
    {state, revision} = PickerUI.open_loading(state, AgentRetainedOutputSource, context)

    refreshed = %{connection | target: %{connection.target | epoch: make_ref()}}
    ui = UIState.project_connection(state.workspace.agent_ui, refreshed)
    projected = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
    assert {:picker, _payload} = projected.shell_runtime.state.modal

    items = [%Item{id: :copy, label: "Output from the previous conversation"}]
    outcome = {:ok, items, Candidate.from_items(items), %{}}

    assert :stale =
             PickerUI.apply_fetch_result(projected, AgentRetainedOutputSource, revision, outcome)

    closed = SessionEventWorkflow.connection_changed(state, session, refreshed)
    assert closed.shell_runtime.state.modal == :none
    assert prompt_text(closed.workspace.agent_ui) == "restart draft"
  end

  test "a captured row action cannot open a same-ID result after a same-PID transcript replacement" do
    {:ok, session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    {state, workspace_id, _file_ref} = state_with_active_agent_workspace(session)
    %{connection: connection} = Session.editor_snapshot(session)
    state = SessionEventWorkflow.connection_changed(state, session, connection)
    {:ok, token} = Reference.token(session_id, String.duplicate("a", 32))

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: "text/plain",
        bytes: 3,
        sha256: Reference.digest("old")
      )

    {:ok, range} = Range.new(:full, :bytes, 0, 3, 3)
    {:ok, output} = Output.new("", :complete, range, reference: reference)
    call = ToolCall.new("call", "read_file", %{}) |> ToolCall.complete("", output)
    messages = [{:tool_call, call}]

    old = Minga.Test.TranscriptFixture.projection(messages)

    offer =
      RetainedOutputTarget.offer({workspace_id, connection.target.epoch, old.generation}, 1, call)

    replacement = Minga.Test.TranscriptFixture.projection(messages)
    panel = Panel.install_transcript(state.workspace.agent_ui.panel, replacement, :keep)
    state = Traditional.Workflow.install_agent_panel(state, panel)

    action = %RetainedOutputTarget{message_id: 1, offer: offer}
    rejected = GuiActionHandler.dispatch(state, {:agent_read_retained_output, action})
    assert rejected.shell_runtime.state.modal == :none

    assert rejected.shell_runtime.state.notice.message ==
             "The displayed tool result changed or is no longer retained."

    fresh =
      RetainedOutputTarget.offer(
        {workspace_id, connection.target.epoch, replacement.generation},
        1,
        call
      )

    opened =
      GuiActionHandler.dispatch(state, {:agent_read_retained_output, %{action | offer: fresh}})

    assert {:picker, %{picker_ui: %{context: %{message_id: 1, reference: ^reference}}}} =
             opened.shell_runtime.state.modal
  end

  test "session-down cleanup clears session and status while preserving draft and file membership" do
    session = self()
    {state, workspace_id, file_ref} = state_with_active_agent_workspace(session)

    state = BufferManagement.handle_agent_session_down(state, session, :shutdown)
    workspace = TabBar.get_workspace(state.shell_runtime.state.tab_bar, workspace_id)

    assert workspace_payload(workspace).session == nil
    assert workspace_payload(workspace).agent_status == :idle
    assert workspace.files == [file_ref]
    assert workspace_payload(workspace).agent_ui == nil
    assert prompt_text(state.workspace.agent_ui) == "restart draft"

    state = MingaEditor.TabWorkflow.switch(state, 2)
    assert prompt_text(state.workspace.agent_ui) == ""

    state = MingaEditor.TabWorkflow.switch(state, 3)
    assert prompt_text(state.workspace.agent_ui) == "restart draft"
  end

  test "closing a file tab preserves workspace file membership until workspace close" do
    {:ok, _session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    {state, workspace_id, file_ref} = state_with_active_agent_workspace(session, "")
    state = MingaEditor.TabWorkflow.switch(state, 1)

    state = BufferManagement.execute(state, :force_quit)
    tab_bar = state.shell_runtime.state.tab_bar
    workspace = TabBar.get_workspace(tab_bar, workspace_id)

    assert TabBar.get(tab_bar, 1) == nil
    assert workspace.files == [file_ref]

    state = MingaEditor.Commands.Workspace.workspace_close(state)
    workspace = TabBar.get_workspace(state.shell_runtime.state.tab_bar, workspace_id)

    assert workspace_payload(workspace).session == session
    assert workspace.files == [file_ref]

    assert state.shell_runtime.state.notice.message ==
             "Stop the agent session before closing this workspace"
  end

  test "closing a remote agent workspace stops the session and scrubs migrated tab projections" do
    {:ok, _session_id, session} = SessionManager.start_session([])
    ref = Process.monitor(session)

    {state, workspace_id, _file_ref, agent_tab_id} =
      state_with_active_remote_agent_workspace(session)

    state = MingaEditor.Commands.Workspace.workspace_close(state)
    assert_receive {:DOWN, ^ref, :process, ^session, _reason}

    tab_bar = state.shell_runtime.state.tab_bar
    agent_tab = TabBar.get(tab_bar, agent_tab_id)

    assert TabBar.get_workspace(tab_bar, workspace_id) == nil
    assert agent_tab.group_id == 0
    assert agent_tab.payload.session == nil
    assert agent_tab.payload.server_name == nil
    assert agent_tab.payload.remote_session_id == nil
    assert agent_tab.payload.connection_status == nil
    assert agent_tab.payload.agent_status == nil
    refute agent_tab.payload.attention
  end

  test "closing the agent tab preserves workspace files draft and remote metadata" do
    {:ok, _session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)

    {state, workspace_id, file_ref, agent_tab_id} =
      state_with_active_remote_agent_workspace(session)

    state = BufferManagement.execute(state, :force_quit)
    tab_bar = state.shell_runtime.state.tab_bar
    workspace = TabBar.get_workspace(tab_bar, workspace_id)

    assert TabBar.get(tab_bar, agent_tab_id) == nil
    assert workspace_payload(workspace).session == session
    assert workspace.files == [file_ref]
    assert workspace_payload(workspace).agent_ui == nil
    assert workspace_payload(workspace).remote_session.server_name == "home"
    assert workspace_payload(workspace).remote_session.session_id == "session-1"
    assert workspace_payload(workspace).remote_session.connection_status == :connected
  end

  test "stop_current_session from file tab after closing remote agent tab routes through workspace metadata" do
    {:ok, session_id, session} = SessionManager.start_session([])
    on_exit(fn -> stop_session(session) end)
    ref = Process.monitor(session)

    {state, workspace_id, file_ref, agent_tab_id} =
      state_with_active_remote_agent_workspace(session, session_id)

    state =
      state
      |> BufferManagement.execute(:force_quit)
      |> MingaEditor.TabWorkflow.switch(1)

    tab_bar = state.shell_runtime.state.tab_bar
    workspace = TabBar.get_workspace(tab_bar, workspace_id)

    assert TabBar.get(tab_bar, agent_tab_id) == nil
    assert TabBar.active(tab_bar).kind == :file
    assert TabBar.active_workspace_id(tab_bar) == workspace_id
    assert workspace_payload(workspace).session == session
    assert workspace_payload(workspace).remote_session.session_id == session_id

    state = AgentSession.stop_current_session(state)
    assert_receive {:DOWN, ^ref, :process, ^session, _reason}

    state = BufferManagement.handle_agent_session_down(state, session, :normal)
    workspace = TabBar.get_workspace(state.shell_runtime.state.tab_bar, workspace_id)

    assert workspace_payload(workspace).session == nil
    assert workspace_payload(workspace).agent_status == :idle
    assert workspace.files == [file_ref]
    assert workspace_payload(workspace).agent_ui == nil
    assert workspace_payload(workspace).remote_session.server_name == "home"
    assert workspace_payload(workspace).remote_session.session_id == session_id
    assert workspace_payload(workspace).remote_session.connection_status == :connected
    refute Enum.any?(state.shell_runtime.state.tab_bar.tabs, &(&1.kind == :agent))
  end

  test "stop_current_session from file tab stops workspace session and preserves files and draft after cleanup" do
    {:ok, _session_id, session} = SessionManager.start_session([])
    ref = Process.monitor(session)
    {state, workspace_id, file_ref} = state_with_active_agent_workspace(session)
    state = MingaEditor.TabWorkflow.switch(state, 1)

    state = AgentSession.stop_current_session(state)
    assert_receive {:DOWN, ^ref, :process, ^session, _reason}

    state = BufferManagement.handle_agent_session_down(state, session, :shutdown)
    workspace = TabBar.get_workspace(state.shell_runtime.state.tab_bar, workspace_id)

    assert workspace_payload(workspace).session == nil
    assert workspace.files == [file_ref]
    assert workspace_payload(workspace).agent_ui == nil
  end

  test "SPC a S drops the stopped session through the stop event, so later paths see no pid" do
    Minga.Events.subscribe(:agent_session_stopped)
    {:ok, session_id, session} = SessionManager.start_session(persist?: false)
    {state, workspace_id, _file_ref} = state_with_active_agent_workspace(session)
    assert Runtime.active_session(state.shell_runtime) == session

    state = AgentSession.stop_current_session(state)

    assert_receive {:minga_event, :agent_session_stopped,
                    %SessionManager.SessionStoppedEvent{session_id: ^session_id, pid: ^session} =
                      event} = message,
                   1_000

    state = EventDispatcher.dispatch(state, :agent_session_stopped, event, message)

    assert Runtime.active_session(state.shell_runtime) == nil

    workspace = TabBar.get_workspace(state.shell_runtime.state.tab_bar, workspace_id)
    assert workspace_payload(workspace).session == nil
    assert workspace_payload(workspace).agent_status == :idle
  end

  @tag :tmp_dir
  test "a deferred composer edit saves to its original workspace after switching", %{tmp_dir: dir} do
    {state, session, owner, id, buffer} = saved_composer(dir)
    BufferProcess.replace_content(buffer, "last edit in the outgoing workspace")

    state = MingaEditor.TabWorkflow.switch(state, 2)
    refute TabBar.active_workspace_id(state.shell_runtime.state.tab_bar) == owner
    {state, {:ok, 2}} = save_composer_edit(state, session, owner, id, buffer)

    assert prompt_text(state.workspace.agent_ui) == ""

    assert {:ok, 2, %{text: "last edit in the outgoing workspace"}} =
             MingaAgent.SessionStore.read_presentation(id, dir)
  end

  @tag :tmp_dir
  test "a new edit retries a refused draft write without replacing a newer saved revision", %{
    tmp_dir: dir
  } do
    {state, session, owner, id, buffer} = saved_composer(dir)
    sessions = MingaAgent.SessionStore.sessions_dir(dir)
    displaced = sessions <> ".before-refusal"
    File.rename!(sessions, displaced)
    File.write!(sessions, "not a directory")

    state =
      try do
        BufferProcess.replace_content(buffer, "not written")
        {state, {:error, _reason}} = save_composer_edit(state, session, owner, id, buffer)
        assert prompt_text(state.workspace.agent_ui) == "not written"
        state
      after
        File.rm!(sessions)
        File.rename!(displaced, sessions)
      end

    assert {:ok, 1, %{text: "restart draft"}} = MingaAgent.SessionStore.read_presentation(id, dir)
    BufferProcess.replace_content(buffer, "saved after refusal")
    {state, {:ok, 2}} = save_composer_edit(state, session, owner, id, buffer)
    assert {:ok, 2, saved} = MingaAgent.SessionStore.read_presentation(id, dir)
    assert saved.text == "saved after refusal"

    newer = %{saved | text: "newer durable draft", cursor: {0, 0}}
    assert {:ok, 3} = MingaAgent.SessionStore.save_presentation(id, 2, newer, dir)
    BufferProcess.replace_content(buffer, "live edit conflicting with newer storage")

    {state, {:error, {:stale_draft_revision, 3}}} =
      save_composer_edit(state, session, owner, id, buffer)

    BufferProcess.replace_content(buffer, "still kept live")
    state = DraftWorkflow.edited(state, buffer)
    assert prompt_text(state.workspace.agent_ui) == "still kept live"
    assert {:ok, 3, ^newer} = MingaAgent.SessionStore.read_presentation(id, dir)
    assert state.workspace.agent_ui.draft_save.timer == nil
  end

  @tag :tmp_dir
  test "installs the saved recall in the original workspace", %{tmp_dir: dir} do
    assert_saved_recall(dir, false)
  end

  @tag :tmp_dir
  test "preserves newer live typing on recall acknowledgement", %{tmp_dir: dir} do
    assert_saved_recall(dir, true)
  end

  @tag :tmp_dir
  test "a confirmed Queue Next only clears the submitted composer marker", %{tmp_dir: dir} do
    {state, session, owner, id, buffer} = saved_composer(dir, Minga.Test.SessionSlowMockProvider)
    assert :ok = Session.send_prompt(session, "active turn")
    state = MingaEditor.AgentLifecycle.rebuild_agent_from_session(state, session)
    BufferProcess.replace_content(buffer, "queued snapshot")
    assert {:saved, state} = DraftWorkflow.queue(state, :follow_up, "queued snapshot")

    :sys.get_state(session, :infinity)

    assert_received {:composer_draft_result, ^session, ^id, {^owner, ref},
                     {:ok, {1, _token, :follow_up, 2}} = result}

    BufferProcess.replace_content(buffer, "typing after submit")
    state = DraftWorkflow.handle_result(state, session, id, owner, ref, result)
    assert prompt_text(state.workspace.agent_ui) == "typing after submit"
    assert Session.get_queued_messages(session) == {[], ["queued snapshot"]}
    assert {:ok, 2, nil} = MingaAgent.SessionStore.read_presentation(id, dir)
  end

  @tag :tmp_dir
  test "Session replacement reconciles a lost committed queue reply and saves newer typing", %{
    tmp_dir: dir
  } do
    assert_queue_restart(dir, :committed)
  end

  @tag :tmp_dir
  test "Session replacement refuses a queue submission that never committed", %{tmp_dir: dir} do
    assert_queue_restart(dir, :uncommitted)
  end

  defp assert_queue_restart(dir, disposition) do
    provider = Minga.Test.SessionSlowMockProvider
    {state, session, owner, id, buffer} = saved_composer(dir, provider)
    assert :ok = Session.send_prompt(session, "active turn")
    state = MingaEditor.AgentLifecycle.rebuild_agent_from_session(state, session)
    BufferProcess.replace_content(buffer, "queued snapshot")

    if disposition == :uncommitted, do: :ok = :sys.suspend(session)
    assert {:saved, pending} = DraftWorkflow.queue(state, :follow_up, "queued snapshot")

    {committed_reply, live_text, queued, saved_revision} =
      case disposition do
        :committed ->
          :sys.get_state(session, :infinity)

          assert_received {:composer_draft_result, ^session, ^id, {^owner, _ref},
                           {:ok, {1, _token, :follow_up, 2}} = reply}

          BufferProcess.replace_content(buffer, "newer live typing")
          {reply, "newer live typing", ["queued snapshot"], 3}

        :uncommitted ->
          {{:error, :queue_receipt_missing}, "queued snapshot", [], 2}
      end

    monitor = Process.monitor(session)
    Process.exit(session, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^session, :killed}, 1_000

    replacement =
      Minga.Test.SessionCase.start_test_session(
        provider: provider,
        persist?: true,
        session_store_dir: dir
      )

    assert :ok = Session.load_session(replacement, id)

    restored =
      BufferManagement.handle_agent_session_restarted(pending, id, session, replacement, :killed)

    :sys.get_state(replacement, :infinity)
    assert_received {:composer_draft_result, ^replacement, ^id, {^owner, ref}, ^committed_reply}

    reconciled =
      DraftWorkflow.handle_result(restored, replacement, id, owner, ref, committed_reply)

    assert prompt_text(reconciled.workspace.agent_ui) == live_text
    assert Session.get_queued_messages(replacement) == {[], queued}
    fire_composer_save(reconciled, owner)
    :sys.get_state(replacement, :infinity)

    assert_received {:composer_draft_result, ^replacement, ^id, {^owner, _ref},
                     {:ok, ^saved_revision}}

    assert {:ok, ^saved_revision, %{text: ^live_text}} =
             MingaAgent.SessionStore.read_presentation(id, dir)
  end

  @tag :tmp_dir
  test "Queue Next preserves the draft when the turn target clears before the idle status", %{
    tmp_dir: dir
  } do
    {state, session, _owner, _id, buffer} =
      saved_composer(dir, Minga.Test.SessionSlowMockProvider)

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "active turn")

    receive do
      {:agent_event, ^session, {:text_delta, "active turn"}} -> :ok
    end

    state = MingaEditor.AgentLifecycle.rebuild_agent_from_session(state, session)

    assert %{runtime: %{status: :thinking}, queue_target: {^session, {_, _, _}}} =
             Traditional.State.agent(state.shell_runtime.state)

    Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))

    state =
      receive do
        {:agent_event, ^session, {:queue_target_changed, nil} = event} ->
          MingaEditor.Agent.Events.dispatch(state, session, event)

        {:agent_event, ^session, {:status_changed, :idle}} ->
          flunk("turn became idle before clearing its queue target")
      end

    assert %{runtime: %{status: :thinking}, queue_target: nil} =
             Traditional.State.agent(state.shell_runtime.state)

    receive do
      {:agent_event, ^session, {:status_changed, :idle}} -> :ok
    end

    messages = Session.messages(session)
    BufferProcess.replace_content(buffer, "keep this draft")
    state = MingaEditor.Commands.Agent.scope_queue_follow_up(state)

    assert prompt_text(state.workspace.agent_ui) == "keep this draft"
    assert Session.get_queued_messages(session) == {[], []}
    assert Session.messages(session) == messages
    assert Session.status(session) == :idle
  end

  defp assert_saved_recall(dir, later_edit?) do
    {state, session, owner, id, buffer} =
      saved_composer(dir, Minga.Test.SessionSlowMockProvider)

    assert :ok = Session.send_prompt(session, "active turn")
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "pending")
    BufferProcess.replace_content(buffer, "unsaved draft when recall started")

    state = MingaEditor.Commands.Agent.dequeue_to_editor(state)

    :sys.get_state(session, :infinity)

    assert_received {:composer_draft_result, ^session, ^id, {^owner, ref},
                     {:ok, 2, recalled} = result}

    assert recalled.text == "pending\n\nunsaved draft when recall started"

    if later_edit?, do: BufferProcess.replace_content(buffer, "typing after recall")
    state = DraftWorkflow.handle_result(state, session, id, owner, ref, result)
    expected = if later_edit?, do: "typing after recall", else: recalled.text
    assert prompt_text(state.workspace.agent_ui) == expected
    assert {:ok, 2, ^recalled} = MingaAgent.SessionStore.read_presentation(id, dir)
    assert Session.get_queued_messages(session) == {[], []}

    if later_edit? do
      tab_id = state.shell_runtime.state.tab_bar.active_id
      item = %Item{id: {id, {:tab, tab_id, session}}, label: "Current Agent session"}
      state = AgentSessionSource.on_select(item, state)
      assert prompt_text(state.workspace.agent_ui) == "typing after recall"

      BufferProcess.replace_content(buffer, "")
      state = AgentSessionSource.on_select(item, state)

      :sys.get_state(session, :infinity)

      assert_received {:composer_draft_result, ^session, ^id, {^owner, reload_ref},
                       {:ok, 2, ^recalled} = reload}

      state = DraftWorkflow.handle_result(state, session, id, owner, reload_ref, reload)
      assert prompt_text(state.workspace.agent_ui) == recalled.text

      new_buffer = state.workspace.agent_ui.panel.prompt_buffer
      BufferProcess.replace_content(new_buffer, "edited after reloading")
      assert {_state, {:ok, 3}} = save_composer_edit(state, session, owner, id, new_buffer)

      assert {:ok, 3, %{text: "edited after reloading"}} =
               MingaAgent.SessionStore.read_presentation(id, dir)
    end
  end

  defp saved_composer(dir, provider \\ Minga.Test.SessionMockProvider) do
    session =
      Minga.Test.SessionCase.start_test_session(
        provider: provider,
        persist?: true,
        session_store_dir: dir
      )

    id = Session.session_id(session)
    {state, owner, _file_ref} = state_with_active_agent_workspace(session)
    buffer = state.workspace.agent_ui.panel.prompt_buffer
    state = MingaEditor.AgentLifecycle.rebuild_agent_from_session(state, session)
    :sys.get_state(session, :infinity)
    assert_received {:composer_draft_result, ^session, ^id, {^owner, ref}, {:ok, 0, nil}}

    state = DraftWorkflow.handle_result(state, session, id, owner, ref, {:ok, 0, nil})

    {state, {:ok, 1}} = save_composer_edit(state, session, owner, id, buffer)
    state = fire_composer_save(state, owner)
    {state, session, owner, id, buffer}
  end

  defp save_composer_edit(state, session, owner, id, buffer) do
    state = DraftWorkflow.edited(state, buffer)
    state = fire_composer_save(state, owner)
    :sys.get_state(session, :infinity)
    assert_received {:composer_draft_result, ^session, ^id, {^owner, ref}, result}

    {DraftWorkflow.handle_result(state, session, id, owner, ref, result), result}
  end

  defp fire_composer_save(state, owner) do
    tabs = state.shell_runtime.state.tab_bar

    ui =
      if TabBar.active_workspace_id(tabs) == owner do
        state.workspace.agent_ui
      else
        tabs |> TabBar.get_workspace(owner) |> workspace_payload() |> Map.fetch!(:agent_ui)
      end

    # Exercise delivery of the armed debounce event without waiting for the wall clock.
    token = ui.draft_save.timer
    assert is_reference(token)
    DraftWorkflow.due(state, owner, token)
  end

  defp state_with_agent_workspace_tabs do
    state = state_with_tabs()
    {tab_bar, workspace} = TabBar.add_workspace(state.shell_runtime.state.tab_bar, "Agent")

    tab_bar =
      tab_bar
      |> TabBar.move_tab_to_workspace(1, workspace.id)
      |> TabBar.move_tab_to_workspace(2, workspace.id)
      |> TabBar.set_workspace_agent_ui(workspace.id, UIState.new())

    then(state, fn root ->
      shell_state =
        MingaEditor.Shell.Traditional.State.install_tab_bar(
          MingaEditor.Shell.Runtime.state(root.shell_runtime),
          tab_bar
        )

      %{
        root
        | shell_runtime:
            MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
      }
    end)
  end

  defp state_with_active_agent_workspace(session, draft \\ "restart draft")
       when is_pid(session) do
    state = state_with_tabs()
    file_ref = FileRef.from_buffer(state.workspace.buffers.active)
    ui = UIState.new() |> put_prompt(draft) |> show_panel()

    {tab_bar, agent_tab} = TabBar.add(state.shell_runtime.state.tab_bar, :agent, "Agent")
    {tab_bar, workspace} = TabBar.add_workspace(tab_bar, "Agent", session)

    tab_bar =
      tab_bar
      |> TabBar.move_tab_to_workspace(1, workspace.id)
      |> TabBar.move_tab_to_workspace(agent_tab.id, workspace.id)
      |> TabBar.set_workspace_session(workspace.id, session)
      |> TabBar.add_workspace_file(workspace.id, file_ref)
      |> TabBar.set_workspace_agent_ui(workspace.id, nil)
      |> TabBar.switch_to(agent_tab.id)

    state =
      state
      |> then(fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)
      |> then(fn state ->
        %{
          state
          | workspace:
              then(state.workspace, fn workspace ->
                MingaEditor.Session.State.set_agent_ui(workspace, ui)
              end)
        }
      end)

    {state, workspace.id, file_ref}
  end

  defp state_with_active_remote_agent_workspace(session, remote_session_id \\ "session-1")
       when is_pid(session) and is_binary(remote_session_id) do
    {state, workspace_id, file_ref} = state_with_active_agent_workspace(session)
    agent_tab_id = TabBar.active(state.shell_runtime.state.tab_bar).id

    tab_bar = state.shell_runtime.state.tab_bar

    workspace =
      tab_bar
      |> TabBar.get_workspace(workspace_id)
      |> Workspace.put_remote_session("home", remote_session_id, :connected)

    tab_bar = TabBar.accept_workspace(tab_bar, workspace)

    state =
      then(state, fn root ->
        shell_state =
          MingaEditor.Shell.Traditional.State.install_tab_bar(
            MingaEditor.Shell.Runtime.state(root.shell_runtime),
            tab_bar
          )

        %{
          root
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(root.shell_runtime, shell_state)
        }
      end)

    {state, workspace_id, file_ref, agent_tab_id}
  end

  defp state_with_tabs do
    {:ok, buf_one} = BufferProcess.start_link(content: "one")
    {:ok, buf_two} = BufferProcess.start_link(content: "two")

    tab_one = Tab.new_file(1, "one")
    tab_two = Tab.new_file(2, "two")

    tab_bar = %TabBar{
      tabs: [tab_one, tab_two],
      active_id: 1,
      next_id: 3,
      workspaces: [Workspace.new_manual(nil)],
      next_workspace_id: 1
    }

    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      workspace: %MingaEditor.Session.State{
        editing: VimState.new(),
        buffers: %Buffers{active: buf_one, list: [buf_one, buf_two], active_index: 0},
        windows: %Windows{
          tree: {:leaf, 1},
          map: %{1 => Window.new(1, buf_one, 24, 80)},
          active: 1,
          next_id: 2
        },
        agent_ui: UIState.new()
      },
      shell_runtime:
        Runtime.new(
          Runtime.default_entry(),
          %MingaEditor.Shell.Traditional.State{tab_bar: tab_bar}
        )
    }
  end

  defp add_inactive_picker_tab(state, session) do
    outgoing_tab = TabBar.active(state.shell_runtime.state.tab_bar)
    {tab_bar, target} = TabBar.add(state.shell_runtime.state.tab_bar, :agent, "Target")
    {tab_bar, workspace} = TabBar.add_workspace(tab_bar, "Target", session)

    tab_bar =
      tab_bar
      |> TabBar.move_tab_to_workspace(target.id, workspace.id)
      |> TabBar.set_workspace_session(workspace.id, session)
      |> TabBar.switch_to(outgoing_tab.id)

    {install_picker_tab_bar(state, tab_bar), target, workspace}
  end

  defp install_picker_tab_bar(state, tab_bar) do
    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(state.shell_runtime.state, tab_bar)

    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)}
  end

  defp live_picker_choice(state, id) do
    state
    |> Context.from_editor_state()
    |> AgentSessionSource.candidates()
    |> Enum.find(fn item -> elem(item.id, 0) == id end)
  end

  defp saved_picker_choice(state, dir, id) do
    state
    |> Context.from_editor_state(%{persisted_only: true, session_store_dir: dir})
    |> AgentSessionSource.candidates()
    |> Enum.find(fn item -> elem(item.id, 0) == id end)
  end

  defp workspace_payload(%Workspace{payload: %WorkspaceAgent{} = payload}), do: payload

  defp workspace_agent_ui(%Workspace{payload: %WorkspaceAgent{agent_ui: %UIState{} = agent_ui}}),
    do: agent_ui

  defp workspace_agent_ui(%Workspace{}), do: UIState.new()

  defp workspace_session(%Workspace{payload: %WorkspaceAgent{session: session}}), do: session
  defp workspace_session(%Workspace{}), do: nil

  defp without_workspace_agent_ui_stash(fun) when is_function(fun, 0) do
    :erlang.trace(self(), true, [:call])
    :erlang.trace_pattern({TabBar, :set_workspace_agent_ui, 3}, true, [:local])

    try do
      fun.()
      refute_received {:trace, _pid, :call, {TabBar, :set_workspace_agent_ui, _args}}
    after
      :erlang.trace_pattern({TabBar, :set_workspace_agent_ui, 3}, false, [:local])
      :erlang.trace(self(), false, [:call])
      flush_trace_messages()
    end
  end

  defp flush_trace_messages do
    receive do
      {:trace, _pid, :call, {TabBar, :set_workspace_agent_ui, _args}} -> flush_trace_messages()
    after
      0 -> :ok
    end
  end

  defp put_prompt(%UIState{} = ui, text) do
    ui = MingaEditor.Agent.PromptBuffer.ensure(ui)
    BufferProcess.replace_content(ui.panel.prompt_buffer, text)
    ui
  end

  defp put_transcript_projection(%UIState{} = ui, message, version) do
    projection = Minga.Test.TranscriptFixture.projection([{:assistant, message}])

    panel =
      MingaEditor.Agent.UIState.Panel.install_transcript(
        ui.panel,
        %{projection | version: version},
        :keep
      )

    UIState.replace_panel(ui, panel)
  end

  defp show_panel(%UIState{} = ui) do
    %{ui | panel: %{ui.panel | visible: true}}
  end

  defp stop_session(pid) when is_pid(pid) do
    AgentSession.stop_session_pid(pid)
  end

  defp stop_session(_pid), do: :ok

  defp prompt_text(%UIState{} = ui), do: MingaEditor.Agent.PromptBuffer.input_text(ui.panel)
end
