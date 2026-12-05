defmodule MingaEditor.RenderPipeline.FrameIntent do
  @moduledoc "Explicit allowlisted top-level Editor-to-Renderer frame boundary."

  alias Minga.RenderModel.UI.OutputDrawer
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.TranscriptSourceTarget
  alias MingaEditor.EffectScheduler
  alias MingaEditor.RenderPipeline.WorkspaceIntent
  alias MingaEditor.RenderModel.UI.DiagnosticsDrawerBuilder
  alias MingaEditor.RenderModel.UI.QuickfixDrawerBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.StatusBar.Data, as: StatusBarData

  @fields [
    :port_manager,
    :theme,
    :capabilities,
    :shell_id,
    :shell,
    :shell_identity,
    :shell_state,
    :notifications,
    :sidebar_registry,
    :extension_surfaces,
    :face_override_registries,
    :editing_model,
    :keymap_server,
    :backend,
    :layout,
    :focus_tree,
    :focus_owner,
    :act_menu,
    :diff_views,
    :git_syncing,
    :status_bar_data,
    :highlighting,
    :semantic_tokens,
    :semantic_token_revisions,
    :terminal_viewport,
    :last_input_seq,
    :force_keyframe?,
    :line_spacing,
    :cursor_animate,
    :gui_config_state,
    :presentation_target
  ]

  @enforce_keys @fields
  # Drawer and project home models are derived from editor-owned state at capture time.
  # The quit prompt rides beside them so the minibuffer can show it.
  defstruct @fields ++
              [
                home_tasks: [],
                conversation_title: nil,
                transcript_source_scope: nil,
                tasks_drawer: nil,
                diagnostics_drawer: nil,
                quickfix_drawer: nil,
                output_drawer: nil,
                quit_prompt: nil
              ]

  @type t :: %__MODULE__{
          port_manager: GenServer.server() | nil,
          theme: term(),
          capabilities: term(),
          shell_id: atom(),
          shell: module(),
          shell_identity: term(),
          shell_state: term(),
          notifications: term(),
          sidebar_registry: term(),
          extension_surfaces: MingaEditor.State.ExtensionSurfaces.t(),
          face_override_registries: map(),
          editing_model: atom(),
          keymap_server: Minga.Keymap.server(),
          backend: atom(),
          layout: term(),
          focus_tree: term(),
          focus_owner: Minga.RenderModel.UI.FocusOwner.t(),
          act_menu: Minga.RenderModel.UI.ActMenu.t() | :hidden,
          diff_views: map(),
          git_syncing: boolean(),
          status_bar_data: term(),
          highlighting: MingaEditor.State.Highlighting.t(),
          semantic_tokens: %{pid() => MingaEditor.State.LSP.semantic_layer()},
          semantic_token_revisions: %{pid() => reference()},
          terminal_viewport: term(),
          last_input_seq: non_neg_integer(),
          force_keyframe?: boolean(),
          line_spacing: number() | nil,
          cursor_animate: boolean() | nil,
          gui_config_state: term(),
          presentation_target: MingaEditor.PresentationTarget.t() | nil,
          home_tasks: [MingaEditor.State.Launchpad.task()],
          conversation_title: String.t() | nil,
          transcript_source_scope: TranscriptSourceTarget.scope() | nil,
          tasks_drawer: Minga.RenderModel.UI.TasksDrawer.t() | nil,
          diagnostics_drawer: Minga.RenderModel.UI.DiagnosticsDrawer.t() | nil,
          quickfix_drawer: Minga.RenderModel.UI.QuickfixDrawer.t() | nil,
          output_drawer: OutputDrawer.t() | nil,
          quit_prompt: MingaEditor.State.QuitPrompt.t() | nil
        }

  @spec from_editor_state(EditorState.t()) :: t()
  @spec from_editor_state(EditorState.t(), WorkspaceIntent.file_identities() | nil) :: t()
  def from_editor_state(%EditorState{} = state, file_identities \\ nil) do
    focus_owner = MingaEditor.FocusOwner.derive(state)
    tasks_drawer = tasks_drawer(state, focus_owner.surface == :tasks)

    %__MODULE__{
      port_manager: state.frontend.port_manager,
      theme: state.appearance.theme,
      capabilities: state.frontend.capabilities,
      shell_id: Runtime.id(state.shell_runtime),
      shell: Runtime.module(state.shell_runtime),
      shell_identity: Runtime.identity(state.shell_runtime),
      shell_state: Runtime.render_snapshot(state.shell_runtime),
      notifications: state.feedback.notifications,
      sidebar_registry: state.extension_surfaces.sidebar_registry,
      extension_surfaces: state.extension_surfaces,
      face_override_registries: state.parser.face_override_registries,
      editing_model: state.interaction.editing_model,
      keymap_server: state.interaction.keymap_server,
      backend: state.frontend.backend,
      layout: state.render.layout,
      focus_tree: state.render.focus_tree,
      focus_owner: focus_owner,
      act_menu: act_menu(Runtime.state(state.shell_runtime)),
      diff_views: state.git.diff_views,
      git_syncing: EffectScheduler.active_activity?(state.effect_scheduler, :git_syncing),
      status_bar_data: safe_status_bar_data(state, file_identities, focus_owner),
      highlighting: state.parser.highlighting,
      semantic_tokens: state.lsp.semantic_tokens,
      semantic_token_revisions: state.lsp.semantic_token_revisions,
      terminal_viewport: state.frontend.terminal_viewport,
      last_input_seq: state.frontend.last_input_seq,
      force_keyframe?: false,
      line_spacing:
        Minga.Config.Options.get(state.interaction.options_server, :line_spacing) || 1.0,
      cursor_animate: Minga.Config.Options.get(state.interaction.options_server, :cursor_animate),
      gui_config_state: state.appearance.gui_config_state,
      presentation_target: MingaEditor.PresentationTarget.from_editor_state(state),
      home_tasks: home_tasks(state),
      conversation_title: conversation_title(state),
      transcript_source_scope: TranscriptSourceTarget.scope(state),
      tasks_drawer: tasks_drawer,
      diagnostics_drawer: diagnostics_drawer(state, focus_owner.surface == :diagnostics),
      quickfix_drawer: quickfix_drawer(state, focus_owner.surface == :quickfix),
      output_drawer: output_drawer(state),
      quit_prompt: state.session.pending_quit
    }
  end

  @spec conversation_title(EditorState.t()) :: String.t() | nil
  defp conversation_title(%EditorState{last_conversation: id, agent_connection: connection})
       when is_binary(id),
       do: MingaEditor.Agent.Tasks.title_for(connection.tasks, id)

  defp conversation_title(%EditorState{}), do: nil

  @spec act_menu(term()) :: Minga.RenderModel.UI.ActMenu.t() | :hidden
  defp act_menu(%ShellState{act_menu: menu, modal: modal}) when menu != nil do
    case MingaEditor.State.ModalOverlay.tag(modal) do
      :conflict -> :hidden
      _parent -> ActMenu.model(menu)
    end
  end

  defp act_menu(_shell), do: :hidden

  # The tasks the project home lists, from the shared task model; none while the home is not shown.
  @spec home_tasks(EditorState.t()) :: [MingaEditor.State.Launchpad.task()]
  defp home_tasks(
         %EditorState{workspace: %{launchpad: %MingaEditor.State.Launchpad{} = home}} = state
       ) do
    MingaEditor.State.Launchpad.tasks(state.agent_connection.tasks, state.conversations, home)
  end

  defp home_tasks(%EditorState{}), do: []

  @spec tasks_drawer(EditorState.t(), boolean()) :: Minga.RenderModel.UI.TasksDrawer.t()
  defp tasks_drawer(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}} = state,
         focused?
       ) do
    MingaEditor.RenderModel.UI.TasksDrawerBuilder.build(
      state.agent_connection.tasks,
      ShellState.drawers(shell),
      TaskWorkflow.task_time(state),
      focused?,
      ShellState.tasks_cover_title(shell)
    )
  end

  defp tasks_drawer(%EditorState{}, _focused?), do: Minga.RenderModel.UI.TasksDrawer.hidden()

  @spec diagnostics_drawer(EditorState.t(), boolean()) ::
          Minga.RenderModel.UI.DiagnosticsDrawer.t()
  defp diagnostics_drawer(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}},
         focused?
       ) do
    drawer = ShellState.diagnostics_drawer(shell)
    DiagnosticsDrawerBuilder.build(drawer, focused?)
  end

  defp diagnostics_drawer(%EditorState{}, _focused?),
    do: %Minga.RenderModel.UI.DiagnosticsDrawer{}

  @spec quickfix_drawer(EditorState.t(), boolean()) :: Minga.RenderModel.UI.QuickfixDrawer.t()
  defp quickfix_drawer(
         %EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}} = state,
         focused?
       ) do
    QuickfixDrawerBuilder.build(
      ShellState.quickfix_drawer(shell),
      state.interaction.quickfix,
      focused?
    )
  end

  defp quickfix_drawer(%EditorState{}, _focused?), do: %Minga.RenderModel.UI.QuickfixDrawer{}

  @spec output_drawer(EditorState.t()) :: OutputDrawer.t() | nil
  defp output_drawer(%EditorState{shell_runtime: %Runtime{state: %ShellState{} = shell}} = state),
    do: ShellState.output_drawer(shell, state.render.message_store)

  defp output_drawer(%EditorState{}), do: nil

  @doc "Replaces only the bulk highlight payload while preserving frame metadata."
  @spec with_highlight_payload(t(), %{pid() => MingaEditor.UI.Highlight.t()}, map()) :: t()
  def with_highlight_payload(%__MODULE__{} = frame, highlights, semantic_tokens) do
    %{
      frame
      | highlighting:
          MingaEditor.State.Highlighting.restore_render_payload(frame.highlighting, highlights),
        semantic_tokens: semantic_tokens
    }
  end

  @spec force_keyframe(t()) :: t()
  def force_keyframe(%__MODULE__{} = frame), do: %{frame | force_keyframe?: true}

  @doc "Projects an editor intent onto an independently owned frontend connection."
  @spec for_frontend(t(), GenServer.server(), keyword()) :: t()
  def for_frontend(%__MODULE__{} = frame, manager, opts) do
    %{
      frame
      | port_manager: manager,
        backend: :gui,
        layout: nil,
        focus_tree: nil,
        capabilities: Keyword.get(opts, :capabilities, frame.capabilities),
        theme: Keyword.get(opts, :theme, frame.theme),
        line_spacing: Keyword.get(opts, :line_spacing, frame.line_spacing)
    }
  end

  @spec safe_status_bar_data(
          EditorState.t(),
          WorkspaceIntent.file_identities() | nil,
          Minga.RenderModel.UI.FocusOwner.t()
        ) :: StatusBarData.t() | nil
  defp safe_status_bar_data(%EditorState{} = state, file_identities, focus_owner) do
    StatusBarData.from_state(state, file_identities, focus_owner)
  catch
    :exit, _ -> nil
  end
end
