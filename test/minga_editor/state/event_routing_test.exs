defmodule MingaEditor.State.EventRoutingTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.Events, as: AgentEvents
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaAgent.RuntimeState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @conversation "direct-events"

  defp make_state do
    session = start_supervised!({Minga.Test.StubServer, []})
    source = Window.new_empty_state(1, 24, 80)
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => source})
    ui = MingaEditor.Agent.UIState.new()

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{backend: :gui, port_manager: self()},
      workspace: %MingaEditor.Session.State{windows: windows, agent_ui: ui},
      shell_runtime:
        Runtime.new(
          Runtime.default_entry(),
          %TraditionalState{}
          |> TraditionalState.replace_agent(%AgentState{
            runtime: %RuntimeState{status: :idle}
          })
        )
    }

    state =
      state
      |> Conversations.open(Conversation.attach(Conversation.new(@conversation, ui), session))
      |> Conversations.open_in_split(@conversation)

    %{state: state, session: session}
  end

  describe "Agent.Events direct routing" do
    test "routes status, stream, and session events through focused workflows" do
      %{state: state, session: session} = make_state()

      state = AgentEvents.dispatch(state, session, {:status_changed, :thinking})

      assert MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).runtime.status ==
               :thinking

      assert state.workspace.agent_ui.panel.scroll.pinned
      assert MingaEditor.State.RenderCorrelation.scheduled?(state.render.render_correlation)

      state = AgentEvents.dispatch(state, session, {:text_delta, "hello"})
      assert state.workspace.agent_ui.panel.transcript.version == 1

      state = AgentEvents.dispatch(state, session, {:credentials_status, :configured})
      assert state.workspace.agent_ui.panel.credentials_configured
    end

    test "coalesced stream batches bump transcript presentation once" do
      %{state: state} = make_state()

      state =
        AgentEvents.dispatch_batch(state, [
          {:text_delta, "a"},
          {:thinking_delta, "b"},
          {:text_delta, "c"}
        ])

      assert state.workspace.agent_ui.panel.transcript.version == 1
      assert MingaEditor.State.RenderCorrelation.scheduled?(state.render.render_correlation)
    end

    test "empty batches and unknown events are no-ops" do
      %{state: state, session: session} = make_state()

      assert AgentEvents.dispatch_batch(state, []) == state
      assert AgentEvents.dispatch(state, session, {:some_future_event, "data"}) == state
    end
  end

  describe "tab context excludes shell agent runtime and active workspace agent UI" do
    test "snapshot_tab_context keeps routing state without shell runtime or agent UI projection" do
      %{state: state} = make_state()

      state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
          state,
          MingaEditor.Agent.PromptBuffer.set_input_focused(state.workspace.agent_ui, true)
        )

      ctx = MingaEditor.State.Tab.Context.snapshot(state.workspace)

      refute Map.has_key?(ctx, :agent)
      refute Map.has_key?(ctx, :agentic)
      refute :agent_ui in ctx.present_fields
      refute Map.has_key?(Map.from_struct(ctx), :agent_ui)

      assert state.workspace.agent_ui.panel.input_focused
    end
  end

  describe "conversation display status" do
    test "routes derived status across every lifecycle state to the exact conversation" do
      %{state: state, session: session} = make_state()

      for status <- [:idle, :thinking, :tool_executing, :plan, :approval_waiting, :error] do
        updated = AgentEvents.dispatch(state, session, {:display_status_changed, status})
        assert {:ok, %Conversation{status: ^status}} = Conversations.fetch(updated, @conversation)
      end
    end

    test "raw execution status does not overwrite an approval-waiting conversation" do
      %{state: state, session: session} = make_state()
      waiting = AgentEvents.dispatch(state, session, {:display_status_changed, :approval_waiting})
      updated = AgentEvents.dispatch(waiting, session, {:status_changed, :thinking})

      assert {:ok, %Conversation{status: :approval_waiting}} =
               Conversations.fetch(updated, @conversation)
    end
  end
end
