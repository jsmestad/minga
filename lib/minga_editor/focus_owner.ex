defmodule MingaEditor.FocusOwner do
  @moduledoc "Derives keyboard ownership for semantic presentation and input admission."

  alias Minga.RenderModel.UI.FocusOwner
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Input.AgentHelp
  alias MingaEditor.Input.InlineAsk
  alias MingaEditor.Input.InlineEdit
  alias MingaEditor.Input.InlineOverlay
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.Search

  @spec derive(EditorState.t()) :: FocusOwner.t()
  def derive(%EditorState{} = state) do
    shell_state = Runtime.state(state.shell_runtime)
    modal = modal(shell_state)
    {responder, surface, generation} = overlay_owner(ModalOverlay.tag(modal), modal, state)

    %FocusOwner{
      responder: responder,
      surface: surface,
      window_id: state.workspace.windows.active,
      generation: generation
    }
  end

  @doc "The buffer that a locally focused editing command may affect, if any."
  @spec buffer_edit_target(EditorState.t()) :: :document | :composer | :none
  def buffer_edit_target(%EditorState{} = state) do
    # Help covers the keyboard without changing the underlying wire focus
    # surface, just as a local minibuffer can retain the editor's responder.
    if AgentHelp.active?(state) or Minga.Editing.minibuffer_mode?(state) or
         Minga.Editing.in_leader?(state) or
         state.workspace.editing.mode in [:substitute_confirm, :tool_confirm, :extension_confirm] do
      :none
    else
      buffer_owner(derive(state).surface, state)
    end
  end

  # Unclaimed native Edit menu actions and editing-model fallback chords must
  # never turn a read-only chrome surface into an edit of its backing file.
  @doc "Admits local buffer editing commands from the editing-model key fallback."
  @spec admits_buffer_edit_command?(EditorState.t(), term()) :: boolean()
  def admits_buffer_edit_command?(state, command)
      when command in [
             :undo,
             :redo,
             :select_all,
             :paste_after,
             :paste_before,
             :cmd_cut,
             :cmd_copy,
             :delete_visual_selection,
             :yank_visual_selection
           ],
      do: buffer_edit_target(state) != :none

  def admits_buffer_edit_command?(state, {command, _count})
      when command in [:paste_after, :paste_before],
      do: buffer_edit_target(state) != :none

  def admits_buffer_edit_command?(_state, _command), do: true

  defp buffer_owner(:agent, %{workspace: %{keymap_scope: :agent, agent_ui: %{panel: panel}}})
       when panel.input_focused,
       do: :composer

  # A side-panel composer may own text even in editor scope. A previously
  # visited conversation's draft cannot own a separately focused file pane.
  defp buffer_owner(:editor, %{
         last_conversation: nil,
         workspace: %{keymap_scope: :editor, agent_ui: %{panel: panel}}
       })
       when panel.visible and panel.input_focused,
       do: :composer

  # Insert completion is attached to the document, unlike command completion.
  defp buffer_owner(surface, %{workspace: workspace} = state)
       when surface in [:editor, :completion] and
              workspace.keymap_scope in [:editor, :task_review, :result_list] do
    case SessionState.active_window_struct(workspace) do
      %{content: {:buffer, buffer}} when buffer == workspace.buffers.active ->
        case Sidebar.active_left(state.extension_surfaces.sidebar_registry) do
          %{focused?: true} -> :none
          _ -> :document
        end

      _other ->
        :none
    end
  end

  defp buffer_owner(_surface, _state), do: :none

  defp modal(%ShellState{modal: modal}), do: modal
  defp modal(_shell_state), do: :none

  # The quit confirmation reserves input before the shell's overlay handlers.
  defp overlay_owner(_tag, _modal, %{
         session: %{pending_quit: %MingaEditor.State.QuitPrompt{generation: generation}}
       }),
       do: {:editor_view, :prompt, generation}

  # Conflict precedes both inline overlays in Input.overlay_handlers/0.
  defp overlay_owner(:conflict, _modal, _state), do: {:editor_view, :conflict, 0}

  defp overlay_owner(_tag, _modal, %{shell_runtime: %Runtime{state: %ShellState{act_menu: menu}}})
       when menu != nil,
       do: {:editor_view, :act_menu, 0}

  defp overlay_owner(tag, modal, state) do
    inline_owner(active_inline(state), tag, modal, state)
  end

  defp active_inline(%{shell_runtime: %{state: %ShellState{}}} = state) do
    {InlineOverlay.active(state, InlineEdit.spec()),
     InlineOverlay.active(state, InlineAsk.spec([]))}
  end

  defp active_inline(_state), do: {nil, nil}

  defp inline_owner({%MingaEditor.State.InlineEdit{}, _ask}, _tag, _modal, _state),
    do: {:inline_edit, :inline_edit, 0}

  defp inline_owner({nil, %MingaEditor.State.InlineAsk{}}, _tag, _modal, _state),
    do: {:editor_view, :inline_ask, 0}

  defp inline_owner({nil, nil}, tag, modal, state), do: modal_owner(tag, modal, state)

  defp modal_owner(:prompt, {:prompt, %{prompt_ui: %{generation: generation}}}, _state),
    do: {:editor_view, :prompt, generation}

  # A picker with nothing to filter takes no text.
  # The editor view keeps the keyboard, so its list keys reach the picker.
  defp modal_owner(:picker, {:picker, %{picker_ui: picker}}, _state) do
    responder =
      if MingaEditor.State.Picker.list_keys?(picker), do: :editor_view, else: :picker_query

    {responder, :picker, picker.activation_offer.generation}
  end

  # Pending trigger bookkeeping also uses the completion tag, but does not
  # claim input until the completion value has arrived.
  defp modal_owner(
         :completion,
         {:completion, %{completion: %Minga.Editing.Completion{}}},
         %{workspace: %{editing: %{mode: :insert}}} = state
       ),
       do: {:editor_view, :completion, ModalWorkflow.completion_generation(state)}

  # Command completion is handled by the editing model's command-mode handler,
  # not by Input.Completion (which only claims insert-mode completions).
  defp modal_owner(:command_completion, {:command_completion, %{generation: generation}}, _state),
    do: {:editor_view, :command_completion, generation}

  defp modal_owner(:none, _modal, %{workspace: %{editing: %{mode: :delete_confirm}}}),
    do: {:editor_view, :prompt, 0}

  defp modal_owner(_tag, _modal, state) do
    if Search.gui_search_active?(state.workspace.search) do
      {:search_query, :search, 0}
    else
      hover_owner(Runtime.state(state.shell_runtime), state)
    end
  end

  # Hover is an overlay handler above surface routing, but below the modals.
  defp hover_owner(%ShellState{hover_popup: %{focused: true}}, _state),
    do: {:editor_view, :hover_popup, 0}

  defp hover_owner(%ShellState{} = shell, state) do
    drawers = ShellState.drawers(shell)

    case Drawers.top(drawers) do
      kind when kind in [:tasks, :diagnostics, :quickfix, :output] ->
        if Drawers.focused?(drawers, kind) and
             (kind != :diagnostics or MingaEditor.Layout.GUI.diagnostics_available?(state)),
           do: drawer_owner(state, kind),
           else: surface_owner(state)

      _other ->
        surface_owner(state)
    end
  end

  defp hover_owner(_shell, state), do: surface_owner(state)

  # Focused list drawers run ahead of the active window's scope and yield the leader.
  # Tasks retains the input origin during its leader chord. Its handler still
  # yields those keys to the leader; they must never become untagged editor keys.
  defp drawer_owner(_state, :tasks), do: {:editor_view, :tasks, 0}

  defp drawer_owner(%{workspace: %{editing: %{mode: :normal}}} = state, kind) do
    if Minga.Editing.in_leader?(state),
      do: {:editor_view, :editor, 0},
      else: {:editor_view, kind, 0}
  end

  defp drawer_owner(_state, kind), do: {:editor_view, kind, 0}

  defp surface_owner(%{workspace: %{keymap_scope: :file_tree, file_tree: ft}} = state) do
    case MingaEditor.State.FileTree.editing(ft) do
      %{token: token} -> {:inline_edit, :inline_edit, token}
      nil -> normal_source_owner(state)
    end
  end

  defp surface_owner(state), do: normal_source_owner(state)

  # EmptyState and GitStatus yield leader input to ModeFSM; FileTree browse
  # delegates it there. Native editing/help/filter admission happens first.
  defp normal_source_owner(%{workspace: %{editing: %{mode: :normal}}} = state) do
    if Minga.Editing.in_leader?(state) and yields_to_leader?(state) do
      {:editor_view, :editor, 0}
    else
      scope_owner(state)
    end
  end

  defp normal_source_owner(state), do: scope_owner(state)

  defp yields_to_leader?(%{
         workspace: %{keymap_scope: :file_tree, file_tree: %{interaction: :browse}}
       }),
       do: true

  defp yields_to_leader?(%{workspace: %{keymap_scope: scope}})
       when scope in [:editor, :git_status, :queue, :task_review],
       do: true

  # Agent chat and the file viewer yield every leader key to ModeFSM; a focused
  # composer stays agent-owned. Hover runs above this layer.
  defp yields_to_leader?(%{
         workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: false}}}
       }),
       do: true

  defp yields_to_leader?(_state), do: false

  defp scope_owner(%{
         workspace: %{keymap_scope: :editor, launchpad: %{}, editing: %{mode: :normal}}
       }),
       do: {:editor_view, :empty_state, 0}

  defp scope_owner(state), do: {:editor_view, scope_surface(state.workspace.keymap_scope), 0}

  defp scope_surface(:file_tree), do: :file_tree
  defp scope_surface(:agent), do: :agent
  defp scope_surface(:subagent_peek), do: :agent
  defp scope_surface(:git_status), do: :git_status
  defp scope_surface(:queue), do: :queue
  defp scope_surface(scope) when scope in [:editor, :task_review, :result_list], do: :editor
end
