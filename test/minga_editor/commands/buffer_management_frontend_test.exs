defmodule MingaEditor.Commands.BufferManagement.FrontendTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Input.BottomPanel
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.Session.State, as: SessionState

  # Exercise the same output commands with both live capability sets.
  @gui %Capabilities{frontend_type: :native_gui, semantic_ui: true}
  @go_tui %Capabilities{frontend_type: :tui, semantic_ui: true}

  defp base_state(caps) do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil, capabilities: caps},
      workspace: %SessionState{buffers: %Buffers{}}
    }
  end

  for {label, caps} <- [{"GUI", @gui}, {"Go TUI", @go_tui}] do
    test "#{label} switches output views in place and q returns to Tasks" do
      state = base_state(unquote(Macro.escape(caps)))
      tasks = ShellState.open_tasks_drawer(state.shell_runtime.state)
      state = %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, tasks)}

      messages = BufferManagement.execute(state, :view_messages)
      assert Drawers.focused?(messages.shell_runtime.state.drawers, :messages)
      assert messages.shell_runtime.state.bottom_panel.filter == nil

      warnings = BufferManagement.execute(messages, {:execute_ex_command, {:view_warnings, []}})
      assert warnings.shell_runtime.state.bottom_panel.filter == :warnings
      assert Drawers.hidden_under(warnings.shell_runtime.state.drawers, :messages) == :tasks

      messages = BufferManagement.execute(warnings, :view_messages)
      assert messages.shell_runtime.state.bottom_panel.filter == nil
      assert {:handled, returned} = BottomPanel.handle_key(messages, ?q, 0)
      assert Drawers.focused?(returned.shell_runtime.state.drawers, :tasks)
      refute returned.shell_runtime.state.bottom_panel.visible
    end
  end
end
