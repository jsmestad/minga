defmodule MingaEditor.Input.CUA.Dispatch do
  @moduledoc """
  Input handler for CUA editing mode.

  This replaces `Input.ModeFSM` at the bottom of the surface handler
  stack when the editing model is `:cua`. It processes keys through
  `EditingModel.CUA.process_key/2` and dispatches the resulting
  commands through `MingaEditor.Commands.execute/2`.

  Unlike the vim `ModeFSM` path, CUA dispatch doesn't need:
  - Mode transitions (CUA has no modes)
  - Change recording for dot-repeat (CUA doesn't have dot-repeat)
  - Macro recording (CUA doesn't have macros)
  - Read-only guard for mode transitions (CUA never transitions)

  It does need:
  - Command execution through the same Commands module
  - Break undo coalescing on Enter
  - Post-key housekeeping (reparse, render, completion)
  """

  @behaviour MingaEditor.Input.Handler

  alias Minga.Buffer
  alias MingaEditor.Commands
  alias MingaEditor.FocusTree.Node, as: FocusNode
  alias MingaEditor.Input.Paste
  alias MingaEditor.Mouse
  alias MingaEditor.State, as: EditorState

  @impl true
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(state, codepoint, modifiers) do
    key = {codepoint, modifiers}
    cua_state = Minga.Editing.Model.CUA.from_editor()

    {_mode, commands, _new_cua_state} =
      Minga.Editing.Model.CUA.process_key(cua_state, key)

    # Break undo coalescing on Enter so each line is a separate undo step
    if codepoint == 0x0D and state.workspace.buffers.active do
      Buffer.break_undo_coalescing(state.workspace.buffers.active)
    end

    {:handled, Enum.reduce(commands, state, &execute_command/2)}
  end

  @spec execute_command(Minga.Editing.Model.command(), EditorState.t()) :: EditorState.t()
  defp execute_command(command, state) do
    if MingaEditor.FocusOwner.admits_buffer_edit_command?(state, command) do
      case Commands.execute(state, command) do
        next when is_map(next) -> next
        {next, _action} -> next
      end
    else
      state
    end
  end

  @impl true
  @spec handle_paste(EditorState.t(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(state, text), do: {:handled, Paste.handle(state, text)}

  @impl true
  @spec handle_mouse_at_node(
          EditorState.t(),
          FocusNode.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: MingaEditor.Input.Handler.result()
  def handle_mouse_at_node(state, node, row, col, button, mods, event_type, click_count) do
    new_state = Mouse.handle_at_node(state, node, row, col, button, mods, event_type, click_count)
    {:handled, new_state}
  end
end
