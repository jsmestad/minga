defmodule MingaEditor.Input.WhichKeyLaws do
  # Lynx invokes Lake in an external process to check each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Keymap.Bindings
  alias Minga.Mode
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Input.WhichKey, as: WhichKeyInput
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, WhichKey}
  alias MingaEditor.VimState

  @moduletag timeout: 120_000

  laws "Escape does not hand input back to an old Agent chord" do
    # Escape on an active leader never dispatches a command, opens visual review,
    # walks the leader, or switches the workspace out of the Agent scope.
    cutoff(MingaEditor.Commands)
    cutoff(&Minga.Buffer.version/1)
    cutoff(&Minga.Keymap.leader_trie/1)
    cutoff(&Minga.Editing.in_leader?/1)
    cutoff(&Enum.reduce/3)
    cutoff(&Bindings.format_key/1)
    cutoff(&WhichKey.parent/1)
    cutoff(&List.insert_at/3)
    cutoff(&SessionState.scope_for_active_window/1)

    law(escape_retires_both_prefixes(),
      expects: cancel_over_agent_chord() === {nil, nil, nil, nil},
      proof: ~LEAN"""
      refine ⟨4, ?_⟩
      exact Lynx.concurrent_of_check
        (Lynx.apply «escape_retires_both_prefixes:ensures/0» Erlang.program.fun_table 4)
        Lynx.Outcome.isTrue 20 (by first | lynx_kernel | lynx_counterexample)
        fun _ => Lynx.Outcome.eq_of_isTrue
      """
    )
  end

  defp cancel_over_agent_chord do
    continuation = Bindings.bind(Bindings.new(), [{?a, 0}], :agent_apply_code_block, "Apply code")
    ui = UIState.set_prefix(%UIState{}, continuation)
    leader = Bindings.new()
    mode = %{Mode.initial_state() | leader_node: leader, leader_keys: ["SPC"]}
    shell = %ShellState{whichkey: %WhichKey{node: leader, show: true, prefix_keys: ["SPC"]}}

    state =
      %EditorState{
        workspace: %SessionState{
          keymap_scope: :agent,
          editing: %VimState{mode: :normal, mode_state: mode},
          agent_ui: ui
        },
        shell_runtime: Runtime.new(Runtime.default_entry(), shell)
      }
      |> Conversations.open(Conversation.new("proposal", ui))
      |> Conversations.remember("proposal")

    {:handled, next} = WhichKeyInput.handle_key(state, 27, 0)
    {:ok, conversation} = Conversations.fetch(next, "proposal")

    {next.shell_runtime.state.whichkey.node, next.workspace.editing.mode_state.leader_node,
     UIState.pending_prefix(next.workspace.agent_ui), UIState.pending_prefix(conversation.ui)}
  end
end
