defmodule MingaEditor.Shell.Traditional do
  @moduledoc """
  Traditional tab-based editor shell.

  The default presentation shell: tab bar, file tree sidebar, split
  windows, modeline, picker, agent panel, and which-key popup. This is
  the UX that ships today.

  Presentation fields live in `MingaEditor.Shell.Traditional.State`. The
  Editor GenServer stores this inside `state.shell_runtime` and dispatches presentation events through the `MingaEditor.Shell` behaviour callbacks.

  Transient presentation state is coordinated through focused immutable owners in `Shell.Traditional.State`. Narrow workflow modules perform timers, logging, and other effects around those values.

  ## Rendering architecture

  Layout, chrome, and rendering are owned by modules under
  `Shell.Traditional.*`: `Layout`, `Chrome`, and `Renderer`. These
  currently delegate to `Editor.*` modules; the implementations will
  move here as the shell independence refactor progresses.
  """

  @behaviour MingaEditor.Shell

  alias MingaEditor.GitStatus.TUIState
  alias Minga.Buffer
  alias Minga.Project.FileRef
  alias MingaEditor.BufferFileIdentity
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.Shell.BufferMetadata
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.RenderPipeline.Input, as: RenderInput
  alias MingaEditor.Session.State, as: SessionState

  @impl true
  @spec init(keyword()) :: MingaEditor.Shell.shell_state()
  def init(_opts) do
    %ShellState{}
  end

  @impl true
  @spec render_snapshot(ShellState.t()) :: ShellState.t()
  def render_snapshot(%ShellState{} = shell_state), do: ShellState.render_snapshot(shell_state)

  @impl true
  @spec handle_event(ShellState.t(), MingaEditor.Session.State.t(), term()) ::
          {ShellState.t(), MingaEditor.Session.State.t()}
  def handle_event(%ShellState{} = shell_state, workspace, {:git_status_changed, entries}) do
    {refresh_git_status_tui_state(shell_state, entries), workspace}
  end

  def handle_event(%ShellState{tab_bar: nil} = shell_state, workspace, _event) do
    {shell_state, workspace}
  end

  def handle_event(shell_state, workspace, _event) do
    {shell_state, workspace}
  end

  @spec refresh_git_status_tui_state(ShellState.t(), [Minga.Git.StatusEntry.t()]) ::
          ShellState.t()
  defp refresh_git_status_tui_state(%ShellState{} = shell_state, entries) do
    case ShellState.git_status_tui_state(shell_state) do
      %TUIState{} = tui ->
        ShellState.replace_git_status_tui_state(shell_state, TUIState.refresh(tui, entries))

      nil ->
        shell_state
    end
  end

  @impl true
  @spec handle_gui_action(ShellState.t(), MingaEditor.Session.State.t(), term()) ::
          {ShellState.t(), MingaEditor.Session.State.t()}

  def handle_gui_action(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        workspace,
        {:workspace_close, ws_id}
      ) do
    tab_bar = TabBar.remove_workspace(tb, ws_id)
    shell_state = ShellState.install_tab_bar(shell_state, tab_bar)
    {shell_state, workspace}
  end

  def handle_gui_action(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        workspace,
        {:workspace_rename, ws_id, name}
      ) do
    tb = TabBar.rename_workspace(tb, ws_id, name)
    {ShellState.install_tab_bar(shell_state, tb), workspace}
  end

  def handle_gui_action(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        workspace,
        {:workspace_set_icon, ws_id, icon}
      ) do
    tb = TabBar.set_workspace_icon(tb, ws_id, icon)
    {ShellState.install_tab_bar(shell_state, tb), workspace}
  end

  def handle_gui_action(shell_state, workspace, _action) do
    {shell_state, workspace}
  end

  @impl true
  @spec after_gui_action(term(), term()) :: term()
  def after_gui_action(state, _action), do: state

  @impl true
  @spec compute_layout(term()) :: MingaEditor.Layout.t()
  def compute_layout(editor_state), do: MingaEditor.Shell.Traditional.Layout.compute(editor_state)

  @impl true
  @spec build_chrome(term(), MingaEditor.Layout.t(), map(), term()) ::
          MingaEditor.RenderPipeline.Chrome.t()
  def build_chrome(editor_state, layout, scrolls, cursor_info),
    do:
      MingaEditor.Shell.Traditional.Chrome.build_chrome(
        editor_state,
        layout,
        scrolls,
        cursor_info
      )

  @impl true
  @spec chrome_fingerprint(term()) :: term()
  def chrome_fingerprint(%RenderInput{
        intent: %{frame: %{shell_state: %ShellState{} = shell_state, act_menu: act_menu}}
      }) do
    {
      shell_state.tab_bar,
      shell_state.notice,
      shell_state.flashes,
      shell_state.hover_popup,
      shell_state.signature_help,
      shell_state.whichkey,
      act_menu,
      ShellState.modal(shell_state),
      ShellState.agent(shell_state),
      ShellState.git_status_panel(shell_state)
    }
  end

  def chrome_fingerprint(editor_state),
    do: MingaEditor.Shell.Traditional.Chrome.chrome_fingerprint(editor_state)

  @impl true
  @spec async_render?(term()) :: boolean()
  def async_render?(_input), do: true

  @impl true
  @spec gui_payload(term()) :: nil
  def gui_payload(_editor_state), do: nil

  @impl true
  @spec render(term()) :: term()
  def render(editor_state), do: MingaEditor.Renderer.render_buffer(editor_state)

  @impl true
  @spec input_handlers(term()) :: %{
          overlay: [MingaEditor.Input.dispatch_handler()],
          surface: [MingaEditor.Input.dispatch_handler()]
        }
  def input_handlers(editor_state) do
    %{
      overlay: MingaEditor.Input.overlay_handlers(),
      surface: MingaEditor.Input.surface_handler_entries(editor_state)
    }
  end

  @impl true
  @spec blur_drawer(ShellState.t()) :: ShellState.t()
  def blur_drawer(%ShellState{} = shell_state), do: ShellState.blur_drawer(shell_state)

  # -------------------------------------------------------------------
  # Buffer lifecycle callbacks
  # -------------------------------------------------------------------

  @impl true
  @spec on_buffer_added(
          ShellState.t(),
          SessionState.t(),
          SessionState.t(),
          BufferMetadata.t()
        ) :: {ShellState.t(), SessionState.t()}
  def on_buffer_added(shell_state, prev_workspace, workspace, %BufferMetadata{} = metadata) do
    do_on_buffer_added(shell_state, prev_workspace, workspace, metadata)
  end

  @spec on_buffer_added(ShellState.t(), SessionState.t(), BufferMetadata.t()) ::
          {ShellState.t(), SessionState.t()}
  def on_buffer_added(shell_state, workspace, %BufferMetadata{} = metadata) do
    on_buffer_added(shell_state, workspace, workspace, metadata)
  end

  @spec do_on_buffer_added(
          ShellState.t(),
          SessionState.t(),
          SessionState.t(),
          BufferMetadata.t()
        ) :: {ShellState.t(), SessionState.t()}
  defp do_on_buffer_added(
         %ShellState{tab_bar: nil} = shell_state,
         _prev_workspace,
         workspace,
         %BufferMetadata{}
       ) do
    workspace = SessionState.activate_buffer(workspace, workspace.buffers)
    {shell_state, workspace}
  end

  defp do_on_buffer_added(
         %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
         prev_workspace,
         workspace,
         %BufferMetadata{} = metadata
       ) do
    case {metadata.context, TabBar.active(tb)} do
      # A preview shows the buffer in the focused window and leaves the tabs alone.
      {:preview, _tab} ->
        {shell_state, SessionState.activate_buffer(workspace, workspace.buffers)}

      {_, %Tab{kind: :file}} ->
        show_in_focused_window(shell_state, workspace)

      # The project home is showing: the file goes back into the project's editor, or starts it.
      {_, nil} ->
        case TabBar.editor_tab(tb, 0) do
          %Tab{id: editor_id} ->
            enter_editor(shell_state, prev_workspace, workspace, editor_id)

          nil ->
            open_buffer_in_new_tab(shell_state, workspace, metadata)
        end
    end
  end

  @spec open_buffer_in_new_tab(ShellState.t(), SessionState.t(), BufferMetadata.t()) ::
          {ShellState.t(), SessionState.t()}
  defp open_buffer_in_new_tab(
         %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
         workspace,
         %BufferMetadata{} = metadata
       ) do
    {tb, tab} = TabBar.add(tb, :file, metadata.label)

    tb =
      tb
      |> TabBar.switch_to(tab.id)
      |> TabBar.retarget_tab_file(tab.id, metadata.file_ref)

    workspace = SessionState.activate_buffer(workspace, workspace.buffers)
    {ShellState.install_tab_bar(shell_state, tb), workspace}
  end

  @impl true
  @spec on_buffer_switched(ShellState.t(), SessionState.t()) ::
          {ShellState.t(), SessionState.t()}
  def on_buffer_switched(%ShellState{tab_bar: nil} = shell_state, workspace) do
    {shell_state, workspace}
  end

  def on_buffer_switched(%ShellState{tab_bar: %TabBar{} = tb} = shell_state, workspace) do
    case TabBar.active(tb) do
      %Tab{kind: :file} ->
        label = buffer_label(workspace.buffers.active)

        tb =
          tb
          |> TabBar.update_label(tb.active_id, label)
          |> sync_file_tab_ref(tb.active_id, workspace.buffers.active, workspace)
          |> TabBar.update_context(tb.active_id, SessionState.to_tab_context(workspace))

        {ShellState.install_tab_bar(shell_state, tb), workspace}

      %Tab{} ->
        tb = TabBar.update_context(tb, tb.active_id, SessionState.to_tab_context(workspace))
        {ShellState.install_tab_bar(shell_state, tb), workspace}

      nil ->
        {shell_state, workspace}
    end
  end

  @impl true
  @spec on_buffer_died(ShellState.t(), SessionState.t(), pid()) ::
          {ShellState.t(), SessionState.t()}
  def on_buffer_died(shell_state, workspace, _dead_pid) do
    workspace = SessionState.activate_buffer(workspace, workspace.buffers)
    {shell_state, workspace}
  end

  # -------------------------------------------------------------------
  # Agent event callbacks
  # -------------------------------------------------------------------

  @impl true
  @spec on_agent_event(ShellState.t(), SessionState.t(), pid(), term()) ::
          {ShellState.t(), SessionState.t()}
  def on_agent_event(shell_state, workspace, _session_pid, _event), do: {shell_state, workspace}

  @impl true
  @spec owns_agent_session?(ShellState.t(), pid()) :: boolean()
  def owns_agent_session?(%ShellState{}, _session_pid), do: false

  @impl true
  @spec drop_feature_state_source(ShellState.t(), MingaEditor.FeatureState.source()) ::
          ShellState.t()
  def drop_feature_state_source(%ShellState{tab_bar: nil} = shell_state, _source),
    do: shell_state

  def drop_feature_state_source(%ShellState{tab_bar: %TabBar{} = tab_bar} = shell_state, source) do
    ShellState.install_tab_bar(shell_state, TabBar.drop_feature_state_source(tab_bar, source))
  end

  @impl true
  @spec drop_extension_feature_state_sources(ShellState.t()) :: ShellState.t()
  def drop_extension_feature_state_sources(%ShellState{tab_bar: nil} = shell_state),
    do: shell_state

  def drop_extension_feature_state_sources(
        %ShellState{tab_bar: %TabBar{} = tab_bar} = shell_state
      ) do
    ShellState.install_tab_bar(
      shell_state,
      TabBar.drop_extension_feature_state_sources(tab_bar)
    )
  end

  # -------------------------------------------------------------------
  # Tab query/mutation delegates
  # -------------------------------------------------------------------

  @impl true
  @spec active_tab(ShellState.t()) :: Tab.t() | nil
  def active_tab(%ShellState{tab_bar: nil}), do: nil
  def active_tab(%ShellState{tab_bar: tb}), do: TabBar.active(tb)

  @impl true
  @spec find_tab_by_buffer(ShellState.t(), pid()) :: Tab.t() | nil
  def find_tab_by_buffer(%ShellState{tab_bar: nil}, _pid), do: nil

  def find_tab_by_buffer(%ShellState{tab_bar: tb}, pid) do
    tb
    |> TabBar.visible_file_tabs()
    |> Enum.find(&tab_has_active_buffer?(&1, pid))
  end

  @impl true
  @spec active_tab_kind(ShellState.t()) :: atom()
  def active_tab_kind(%ShellState{tab_bar: nil}), do: :file

  def active_tab_kind(%ShellState{tab_bar: tb}) do
    # An empty tab bar (launchpad, #2689) behaves like the tab-bar-less
    # shells: file semantics.
    case TabBar.active(tb) do
      %Tab{kind: kind} -> kind
      nil -> :file
    end
  end

  @impl true
  @spec set_tab_session(ShellState.t(), Tab.id(), pid() | nil) :: ShellState.t()
  def set_tab_session(%ShellState{} = shell_state, _tab_id, _session_pid), do: shell_state

  @impl true
  @spec active_session(ShellState.t()) :: pid() | nil
  def active_session(%ShellState{}), do: nil

  # -------------------------------------------------------------------
  # Buffer lifecycle helpers
  # -------------------------------------------------------------------

  @spec switch_to_tab(ShellState.t(), SessionState.t(), SessionState.t(), Tab.id()) ::
          {ShellState.t(), SessionState.t()}
  defp switch_to_tab(
         %ShellState{tab_bar: tb} = shell_state,
         prev_workspace,
         workspace,
         target_id
       ) do
    current_id = tb.active_id

    if current_id == target_id do
      {shell_state, workspace}
    else
      # Snapshot the outgoing tab before the buffer-pool mutation that triggered this switch.
      context = SessionState.to_tab_context(prev_workspace)
      tb = TabBar.update_context(tb, current_id, context)

      # Switch pointer and restore target tab's workspace
      tb = TabBar.switch_to(tb, target_id)
      target = TabBar.active(tb)
      workspace = SessionState.restore_tab_context(workspace, target.context)

      {ShellState.install_tab_bar(shell_state, tb), workspace}
    end
  end

  # Brings an editor tab to the front and shows the opened buffer in its focused window, keeping its other windows.
  # The buffer was registered in the outgoing tab's buffer list, so it joins the editor's list as it is shown.
  @spec enter_editor(ShellState.t(), SessionState.t(), SessionState.t(), Tab.id()) ::
          {ShellState.t(), SessionState.t()}
  defp enter_editor(shell_state, prev_workspace, workspace, editor_id) do
    opened = workspace.buffers.active
    {shell_state, workspace} = switch_to_tab(shell_state, prev_workspace, workspace, editor_id)

    buffers =
      case opened do
        pid when is_pid(pid) -> Buffers.add(workspace.buffers, pid)
        nil -> workspace.buffers
      end

    workspace =
      workspace
      |> SessionState.set_keymap_scope(:editor)
      |> SessionState.activate_buffer(buffers, replace_window_content?: true)
      |> SessionState.clear_keep_input()

    show_in_focused_window(shell_state, workspace)
  end

  # Shows the active buffer in the focused window of the editor in front, keeping the rest of its split layout.
  @spec show_in_focused_window(ShellState.t(), SessionState.t()) ::
          {ShellState.t(), SessionState.t()}
  defp show_in_focused_window(shell_state, workspace) do
    workspace = SessionState.activate_buffer(workspace, workspace.buffers)
    on_buffer_switched(shell_state, workspace)
  end

  @spec sync_file_tab_ref(TabBar.t(), Tab.id(), pid() | nil, SessionState.t()) :: TabBar.t()
  defp sync_file_tab_ref(%TabBar{} = tb, tab_id, buffer_pid, %SessionState{} = workspace) do
    case {TabBar.get(tb, tab_id), file_ref_for_buffer(buffer_pid, workspace)} do
      {%Tab{}, %FileRef{} = file_ref} ->
        TabBar.retarget_tab_file(tb, tab_id, file_ref)

      _ ->
        tb
    end
  end

  @spec file_ref_for_buffer(pid() | nil, SessionState.t()) :: FileRef.t() | nil
  defp file_ref_for_buffer(buffer_pid, %SessionState{} = workspace) when is_pid(buffer_pid) do
    BufferFileIdentity.file_ref(
      buffer_pid,
      buffer_path(buffer_pid),
      SessionState.file_tree_state(workspace).project_root
    )
  end

  defp file_ref_for_buffer(_buffer_pid, %SessionState{}), do: nil

  @spec buffer_path(pid()) :: String.t() | nil
  defp buffer_path(pid) when is_pid(pid) do
    Buffer.file_path(pid)
  catch
    :exit, _ -> nil
  end

  @spec buffer_label(pid()) :: String.t()
  defp buffer_label(pid) when is_pid(pid) do
    case Buffer.buffer_name(pid) do
      nil ->
        case Buffer.file_path(pid) do
          nil -> "[no file]"
          path -> Path.basename(path)
        end

      name ->
        name
    end
  catch
    :exit, _ -> "[dead]"
  end

  defp buffer_label(_), do: "[unknown]"

  @spec tab_has_active_buffer?(Tab.t(), pid()) :: boolean()
  defp tab_has_active_buffer?(%Tab{context: context}, pid) do
    case TabContext.to_workspace_map(context) do
      %{buffers: %Buffers{active: ^pid}} -> true
      _ -> false
    end
  end
end
