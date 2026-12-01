defmodule MingaEditor.Commands.BufferManagement.FrontendTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Input.OutputDrawer
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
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

      state = %{
        state
        | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, tasks)
      }

      messages = BufferManagement.execute(state, :view_messages)
      assert Drawers.focused?(messages.shell_runtime.state.drawers, :output)
      assert %{title: "Messages", level_mask: 14, offer: messages_offer} = view(messages)

      warnings = BufferManagement.execute(messages, {:execute_ex_command, {:view_warnings, []}})
      assert %{title: "Warnings", level_mask: 12, offer: warnings_offer} = view(warnings)

      warnings =
        OutputDrawerWorkflow.click(
          warnings,
          warnings_offer,
          view(warnings).stream_instance,
          {:query, "custom"}
        )

      assert view(warnings).query == "custom"
      assert warnings_offer != messages_offer
      assert Drawers.hidden_under(warnings.shell_runtime.state.drawers, :output) == :tasks

      messages = BufferManagement.execute(warnings, :view_messages)

      assert %{title: "Messages", level_mask: 14, query: "", offer: reopened_offer} =
               view(messages)

      assert reopened_offer not in [messages_offer, warnings_offer]
      assert {:handled, returned} = OutputDrawer.handle_key(messages, ?q, 0)
      assert Drawers.focused?(returned.shell_runtime.state.drawers, :tasks)
      assert view(returned) == nil
    end
  end

  defp view(state),
    do: ShellState.output_drawer(state.shell_runtime.state, state.render.message_store)
end
