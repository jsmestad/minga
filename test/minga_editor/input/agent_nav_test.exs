defmodule MingaEditor.Input.AgentNavTest do
  use ExUnit.Case, async: true

  alias Minga.Test.ScopedInputHelpers
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Input.AgentNav
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @ctrl MingaEditor.Frontend.Protocol.mod_ctrl()
  @super MingaEditor.Frontend.Protocol.mod_super()

  defp make_state(opts \\ []) do
    state = ScopedInputHelpers.base_state(agentic_active: true)

    ui =
      state.workspace.agent_ui
      |> UIState.record_scroll_metrics(40, 10)
      |> UIState.set_scroll(Keyword.get(opts, :offset, 5))
      |> PromptBuffer.set_input_focused(Keyword.get(opts, :input_focused, false))

    Workflow.install_agent_ui(state, ui)
  end

  describe "chat focus navigation" do
    test "j scrolls the semantic transcript down" do
      state = make_state(offset: 5)

      {:handled, new_state} = AgentNav.handle_key(state, ?j, 0)

      assert new_state.workspace.agent_ui.panel.scroll.offset == 6
      refute new_state.workspace.agent_ui.panel.scroll.pinned
    end

    test "k scrolls the semantic transcript up" do
      state = make_state(offset: 5)

      {:handled, new_state} = AgentNav.handle_key(state, ?k, 0)

      assert new_state.workspace.agent_ui.panel.scroll.offset == 4
      refute new_state.workspace.agent_ui.panel.scroll.pinned
    end

    test "Ctrl-D and Ctrl-U page the semantic transcript" do
      {:handled, down_state} = AgentNav.handle_key(make_state(offset: 5), ?d, @ctrl)
      assert down_state.workspace.agent_ui.panel.scroll.offset == 15

      {:handled, up_state} = AgentNav.handle_key(make_state(offset: 15), ?u, @ctrl)
      assert up_state.workspace.agent_ui.panel.scroll.offset == 5
    end

    test "G pins the semantic transcript to the bottom" do
      state = make_state(offset: 5)

      {:handled, new_state} = AgentNav.handle_key(state, ?G, 0)

      assert new_state.workspace.agent_ui.panel.scroll.pinned
    end

    test "unpins the agent chat window when user navigates" do
      state = make_state(offset: 5)
      assert %Window{pinned: true} = Windows.active_struct(state.workspace.windows)
      {:handled, new_state} = AgentNav.handle_key(state, ?j, 0)

      assert %Window{pinned: false} = Windows.active_struct(new_state.workspace.windows)
      assert {:ok, entry} = Conversations.fetch(new_state, Conversations.focused_id(new_state))
      assert entry.ui.panel.scroll.offset == 6
    end
  end

  test "unclaimed transcript keys stop before buffer editing while focused drafts delegate" do
    state = make_state()

    for {cp, mods} <- [{?r, 0}, {?p, 0}, {?x, 0}, {?y, @ctrl}, {?r, @ctrl}, {0x754C, 0}] do
      assert {:handled, ^state} = AgentNav.handle_key(state, cp, mods)
    end

    draft = make_state(input_focused: true)
    assert {:passthrough, ^draft} = AgentNav.handle_key(draft, ?r, 0)
  end

  describe "keys owned by the mode FSM" do
    test "leader, command line, and search entry keys reach the mode FSM from the transcript" do
      state = make_state()

      for {cp, mods} <- [{?\s, 0}, {?:, 0}, {?/, 0}, {?n, 0}, {?N, 0}] do
        assert {:passthrough, ^state} = AgentNav.handle_key(state, cp, mods)
      end
    end

    test "an open command line receives every key, including navigation keys" do
      state = make_state()

      command_line = %{
        state
        | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :command)
      }

      for {cp, mods} <- [{?j, 0}, {?q, 0}, {?x, 0}, {13, 0}] do
        assert {:passthrough, ^command_line} = AgentNav.handle_key(command_line, cp, mods)
      end
    end

    test "a pending describe-key prompt receives every key, including navigation keys" do
      describing =
        MingaEditor.Editing.update_mode_state(make_state(), fn ms ->
          %{ms | describe_key: %Minga.Mode.DescribeKey{}}
        end)

      for {cp, mods} <- [{?j, 0}, {?k, 0}, {?G, 0}, {?d, @ctrl}, {?x, 0}, {?r, @ctrl}] do
        assert {:passthrough, ^describing} = AgentNav.handle_key(describing, cp, mods)
      end
    end
  end

  describe "CUA editing model" do
    test "unclaimed CUA shortcuts in the transcript stop before the file buffer" do
      state = %{
        make_state()
        | interaction: MingaEditor.State.Interaction.new(editing_model: :cua)
      }

      for {cp, mods} <- [{?z, @super}, {?Z, @super}, {?v, @super}, {?x, @super}, {?a, 0}] do
        assert {:handled, ^state} = AgentNav.handle_key(state, cp, mods)
      end
    end
  end
end
