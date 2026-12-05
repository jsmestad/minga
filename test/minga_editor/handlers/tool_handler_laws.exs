defmodule MingaEditor.Handlers.ToolHandlerLaws do
  # Lynx runs Lake outside the BEAM for each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Events.ToolMissingEvent
  alias Minga.Keymap.Bindings
  alias Minga.Mode.State, as: NormalState
  alias Minga.RenderModel.UI.EmptyList.Action
  alias MingaEditor.Handlers.ToolHandler
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.WhichKey
  alias MingaEditor.VimState

  @moduletag timeout: 120_000

  @leader Bindings.bind(Bindings.new(), [{?o, 0}, {?p, 0}], :toggle_file_tree, "File Tree")
  {:prefix, open_group} = Bindings.lookup(@leader, {?o, 0})
  @open_group open_group
  @notice "Language server not found: Pyright"
  @action %Action{id: "tool_manage", key: "SPC c l I", label: "manage tools"}

  laws "background tool discovery does not take the keyboard" do
    # Check the event decision and the shell's actual state transition. The integration
    # test covers the recipe and keymap lookups, notice arbitration, and rendering between them.
    cutoff(NoticeWorkflow)
    cutoff(&Kernel.inspect/1)
    cutoff(String.Chars)

    law(
      preserves_input_before_and_during_file_tree_shortcut(),
      expects:
        input_unchanged?(nil, []) and
          input_unchanged?(@leader, ["SPC"]) and
          input_unchanged?(@open_group, ["SPC", "o"]),
      proof: ~LEAN"rfl"
    )
  end

  defp input_unchanged?(leader, keys) do
    editing = %VimState{
      mode: :normal,
      mode_state: %NormalState{leader_node: leader, leader_keys: keys}
    }

    which_key = %WhichKey{node: leader, prefix_keys: keys}
    shell = %ShellState{whichkey: which_key}

    state = %EditorState{
      workspace: %SessionState{editing: editing},
      shell_runtime: Runtime.new(Runtime.default_entry(), shell)
    }

    event = {:minga_event, :tool_missing, %ToolMissingEvent{command: "pyright-langserver"}}
    {admitted, [{:report_missing_tool, "pyright-langserver"}]} = ToolHandler.handle(state, event)
    shell = ShellState.publish_notice(admitted.shell_runtime.state, @notice, [@action])

    shell.notice.message === @notice and shell.whichkey === which_key and
      admitted.workspace.editing === editing
  end
end
