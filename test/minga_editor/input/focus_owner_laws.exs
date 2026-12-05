defmodule MingaEditor.Input.FocusOwnerLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case
  @moduletag timeout: 120_000
  @moduletag :keyboard_owner_law

  alias MingaEditor.FocusOwner
  alias MingaEditor.Input.ActMenu, as: MenuInput
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Windows

  @base %State{workspace: %SessionState{}}
  # The offer allocator runs before the user sends the key. The symbolic
  # process is supplied by the law, never serialized into a BEAM literal.
  @old ActMenu.new("A", :neutral, nil, {:task, "A", nil}, [], [])
  @current ActMenu.new("B", :neutral, nil, {:task, "B", nil}, [], [])
  @target MingaAgent.ToolApproval.Target.new("B", "request", "tool")
  @quit MingaEditor.State.QuitPrompt.at_stake(:editor, 1, [])
  @scopes [
    :editor,
    :file_tree,
    :agent,
    :subagent_peek,
    :queue,
    :git_status,
    :task_review,
    :result_list
  ]

  laws "a bound menu key belongs to its exact offer and live keyboard owner" do
    # Escape has no choice to execute. Other menu key branches can invoke
    # commands and process effects; they are not in this law's domain.
    cutoff(&ActMenuWorkflow.choose_presented/4)
    cutoff(&ActMenuWorkflow.open_for_typing/1)
    cutoff(&ActMenu.filter/2)
    cutoff(&ActMenu.backspace/1)
    cutoff(&ActMenu.move/2)
    cutoff(&ActMenu.shortcut/2)
    cutoff(&ActMenu.selected/1)
    cutoff(String)
    # The states below always have a menu or a quit prompt, so these lower
    # owner branches are unreachable.
    cutoff(&MingaEditor.Input.InlineEdit.spec/0)
    cutoff(&MingaEditor.Input.InlineAsk.spec/1)
    cutoff(&MingaEditor.Layout.GUI.diagnostics_available?/1)
    cutoff(&MingaEditor.Shell.Traditional.ModalWorkflow.completion_generation/1)

    law(stale_escape_does_not_close_new_menu(pid),
      requires: is_pid(pid),
      expects: escape(pid, @old.id) === @current.id,
      proof: ~LEAN"first | rfl | (refine ⟨0, fun depth _ => ?_⟩; rfl)"
    )

    law(fresh_escape_closes_current_menu(pid),
      requires: is_pid(pid),
      expects: escape(pid, @current.id) === nil,
      proof: ~LEAN"first | rfl | (refine ⟨0, fun depth _ => ?_⟩; rfl)"
    )

    law(quit_prompt_blocks_even_matching_menu_escape(pid),
      requires: is_pid(pid),
      expects: escape_while_quitting(pid) === {:prompt, @current.id},
      proof: ~LEAN"first | rfl | (refine ⟨0, fun depth _ => ?_⟩; rfl)"
    )
  end

  defp escape(pid, offer) do
    state =
      @base
      |> ActMenuWorkflow.replace(bound_menu(@old, pid))
      |> ActMenuWorkflow.replace(nil)
      |> ActMenuWorkflow.replace(bound_menu(@current, pid))
      |> MenuInput.presented_key(offer, 27, 0, true)

    case ActMenuWorkflow.current(state) do
      nil -> nil
      menu -> menu.id
    end
  end

  defp escape_while_quitting(pid) do
    state = ActMenuWorkflow.replace(@base, bound_menu(@current, pid))
    state = %{state | session: State.Session.request_quit(state.session, @quit)}
    owner = FocusOwner.derive(state)
    next = MenuInput.presented_key(state, @current.id, 27, 0, true)

    case ActMenuWorkflow.current(next) do
      nil -> {owner.surface, nil}
      menu -> {owner.surface, menu.id}
    end
  end

  defp bound_menu(menu, pid), do: %{menu | source: {:task, menu.title, {pid, @target, 1}}}

  laws "the advertised keyboard pane follows window identity under a menu" do
    # The menu preempts the ordinary scopes, so no lower handler is queried.
    cutoff(&MingaEditor.Input.InlineEdit.spec/0)
    cutoff(&MingaEditor.Input.InlineAsk.spec/1)
    cutoff(&MingaEditor.Layout.GUI.diagnostics_available?/1)
    cutoff(&MingaEditor.Shell.Traditional.ModalWorkflow.completion_generation/1)

    law(menu_owner_at_active_pane(scope, id),
      requires: scope in @scopes and id in [1, 2],
      expects: pane_owner(scope, id) === {:editor_view, :act_menu, id, 0},
      proof: ~LEAN"""
      refine ⟨0, fun depth _ => ?_⟩
      let owner := Lynx.Term.tuple #[.atom "editor_view", .atom "act_menu", id, .integer 0]
      change Erlang.erlang.«=:=/2» owner owner = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  defp pane_owner(scope, id) do
    state = ActMenuWorkflow.replace(@base, @current)

    workspace = %{
      state.workspace
      | windows: Windows.set_active(state.workspace.windows, id),
        keymap_scope: scope
    }

    owner = FocusOwner.derive(%{state | workspace: workspace})
    {owner.responder, owner.surface, owner.window_id, owner.generation}
  end
end
