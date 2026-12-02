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

  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.GitStatus.TUIState
  alias Minga.Buffer
  alias Minga.Project.FileRef
  alias MingaEditor.BufferFileIdentity
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Workspace
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Agent, as: TabAgent
  alias MingaEditor.State.Tab.File, as: TabFile
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.Workspace.Agent, as: WorkspaceAgent
  alias MingaEditor.State.TabBar
  alias MingaAgent.Subagent.Handle
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias MingaEditor.Viewport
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

  def handle_event(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        workspace,
        {:background_subagent_started, %MingaAgent.Subagent.Handle{} = handle,
         %Viewport{} = viewport}
      ) do
    if TabBar.find_by_session(tb, handle.pid) do
      {shell_state, workspace}
    else
      label = MingaAgent.Subagent.Handle.label(handle)
      context = background_agent_context(workspace, viewport)
      {tb, tab} = MingaEditor.TabWorkflow.insert_agent(tb, label, context)

      tab = Tab.mark_background_subagent(tab, handle)
      {tb, agent_workspace} = TabBar.add_workspace(tb, label, handle.pid)
      agent_workspace = Workspace.set_agent_status(agent_workspace, :thinking)

      tb =
        tb
        |> TabBar.accept_tab(tab)
        |> TabBar.move_tab_to_workspace(tab.id, agent_workspace.id)
        |> TabBar.accept_workspace(agent_workspace)

      {ShellState.install_tab_bar(shell_state, tb), workspace}
    end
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
    stop_workspace_session(TabBar.get_workspace(tb, ws_id))
    tab_bar = TabBar.remove_workspace(tb, ws_id)
    {tab_bar, workspace} = sync_workspace_agent_ui(tab_bar, workspace)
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
      shell_state.bottom_panel,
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
  @spec blur_bottom_panel(ShellState.t()) :: ShellState.t()
  def blur_bottom_panel(%ShellState{} = shell_state),
    do: ShellState.blur_bottom_panel(shell_state)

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
         %ShellState{tab_bar: %TabBar{active_id: nil}} = shell_state,
         _prev_workspace,
         workspace,
         %BufferMetadata{context: :preview}
       ) do
    # A preview from project home must not activate a parked file tab.
    {shell_state, SessionState.activate_buffer(workspace, workspace.buffers)}
  end

  defp do_on_buffer_added(
         %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
         prev_workspace,
         workspace,
         %BufferMetadata{} = metadata
       ) do
    case find_tab_for_buffer(tb, metadata) do
      %Tab{id: tab_id} ->
        switch_to_buffer_tab(shell_state, prev_workspace, workspace, tab_id)

      nil ->
        case {metadata.context, bar_active_tab_kind(tb)} do
          {:preview, _} ->
            # Preview: sync window content only, leave tab bar unchanged.
            # The tab label stays as-is so confirm can detect "no tab for
            # this buffer" and create a new one.
            workspace = SessionState.activate_buffer(workspace, workspace.buffers)
            {shell_state, workspace}

          {_, :agent} ->
            open_buffer_from_agent_tab(shell_state, prev_workspace, workspace, metadata)

          {_, :file} ->
            open_buffer_in_file_tab(shell_state, prev_workspace, workspace, metadata)

          # Empty tab bar: the first buffer opened from the launchpad
          # (#2689) creates and activates the first file tab.
          {_, nil} ->
            open_buffer_in_new_tab(shell_state, workspace, metadata)
        end
    end
  end

  @spec bar_active_tab_kind(TabBar.t()) :: Tab.kind() | nil
  defp bar_active_tab_kind(tb) do
    case TabBar.active(tb) do
      %Tab{kind: kind} -> kind
      nil -> nil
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
  def on_agent_event(%ShellState{tab_bar: nil} = shell_state, workspace, _session_pid, _event) do
    {shell_state, workspace}
  end

  def on_agent_event(
        %ShellState{tab_bar: %TabBar{} = tab_bar} = shell_state,
        workspace,
        session_pid,
        {:connection_changed,
         %MingaAgent.Session.ConnectionSnapshot{target: %{session: session_pid}} = connection}
      ) do
    tab_bar =
      case TabBar.find_workspace_by_session(tab_bar, session_pid) do
        %Workspace{payload: %WorkspaceAgent{remote_session: %{connection_status: status}}}
        when status != :connected ->
          tab_bar

        %Workspace{payload: %WorkspaceAgent{agent_ui: %UIState{} = ui}} = owner ->
          updated = Workspace.set_agent_ui(owner, UIState.project_connection(ui, connection))
          TabBar.accept_workspace(tab_bar, updated)

        _unowned ->
          tab_bar
      end

    {ShellState.install_tab_bar(shell_state, tab_bar), workspace}
  end

  def on_agent_event(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        workspace,
        session_pid,
        {:display_status_changed, status}
      ) do
    tb =
      case TabBar.find_workspace_by_session(tb, session_pid) do
        %Workspace{id: id} -> TabBar.set_workspace_agent_status(tb, id, status)
        nil -> tb
      end

    {ShellState.install_tab_bar(shell_state, tb), workspace}
  end

  def on_agent_event(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        workspace,
        session_pid,
        {:status_changed, status}
      ) do
    # Set attention flag when agent needs user input
    tb =
      if status in [:idle, :stopped, :error] do
        TabBar.set_attention_by_session(tb, session_pid, true)
      else
        tb
      end

    {ShellState.install_tab_bar(shell_state, record_turn_status(tb, session_pid, status)),
     workspace}
  end

  def on_agent_event(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        workspace,
        session_pid,
        {:approval_pending, _}
      ) do
    tb = TabBar.set_attention_by_session(tb, session_pid, true)
    {ShellState.install_tab_bar(shell_state, tb), workspace}
  end

  # A direct :error event raises attention so a background tab whose session
  # crashes mid-stream still surfaces in the tab bar (the broader status_changed
  # path also raises attention on :error, but a session can emit :error without
  # a preceding :status_changed transition).
  def on_agent_event(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        workspace,
        session_pid,
        {:error, _message}
      ) do
    tb = TabBar.set_attention_by_session(tb, session_pid, true)
    {ShellState.install_tab_bar(shell_state, tb), workspace}
  end

  def on_agent_event(shell_state, workspace, _session_pid, _event) do
    {shell_state, workspace}
  end

  # A background workspace keeps its Agent UI on the workspace, so its turn starts and finishes are recorded there.
  # Without this, a return shows the finished turn as running and the next turn counts the old turn's tools.
  @spec record_turn_status(TabBar.t(), pid(), Tab.agent_status()) :: TabBar.t()
  defp record_turn_status(tab_bar, session_pid, status) do
    case TabBar.find_workspace_by_session(tab_bar, session_pid) do
      %Workspace{payload: %WorkspaceAgent{agent_ui: %UIState{} = ui}} = owner ->
        ui = UIState.replace_activity(ui, Activity.apply_status(ui.view.activity, status))
        TabBar.accept_workspace(tab_bar, Workspace.set_agent_ui(owner, ui))

      _unowned_or_active ->
        tab_bar
    end
  end

  @impl true
  @spec owns_agent_session?(ShellState.t(), pid()) :: boolean()
  def owns_agent_session?(%ShellState{tab_bar: nil}, _session_pid), do: false

  def owns_agent_session?(%ShellState{tab_bar: %TabBar{} = tab_bar}, session_pid) do
    not is_nil(TabBar.find_by_session(tab_bar, session_pid)) or
      not is_nil(TabBar.find_workspace_by_session(tab_bar, session_pid))
  end

  @impl true
  @spec handle_agent_session_restarted(ShellState.t(), pid(), pid(), term()) ::
          {ShellState.t(), boolean()}
  def handle_agent_session_restarted(
        %ShellState{tab_bar: nil} = shell_state,
        _old_pid,
        _new_pid,
        _reason
      ) do
    {shell_state, false}
  end

  def handle_agent_session_restarted(
        %ShellState{tab_bar: %TabBar{} = tb} = shell_state,
        old_pid,
        new_pid,
        _reason
      ) do
    {status, connection} = restarted_session_snapshot(new_pid)
    updated_tb = update_restarted_session_tab_bar(tb, old_pid, new_pid, status, connection)
    {ShellState.install_tab_bar(shell_state, updated_tb), updated_tb != tb}
  end

  @spec update_restarted_session_tab_bar(
          TabBar.t(),
          pid(),
          pid(),
          Tab.agent_status(),
          MingaAgent.Session.ConnectionSnapshot.t() | nil
        ) :: TabBar.t()
  defp update_restarted_session_tab_bar(%TabBar{} = tb, old_pid, new_pid, status, connection) do
    tb
    |> update_restarted_session_tabs(old_pid, new_pid, status)
    |> update_restarted_session_workspaces(old_pid, new_pid, status, connection)
  end

  @spec update_restarted_session_tabs(TabBar.t(), pid(), pid(), Tab.agent_status()) :: TabBar.t()
  defp update_restarted_session_tabs(%TabBar{} = tb, old_pid, new_pid, _status) do
    Enum.reduce(tb.tabs, tb, fn
      %Tab{payload: %TabAgent{background_subagent: %Handle{pid: ^old_pid}}} = tab, acc ->
        TabBar.accept_tab(acc, Tab.refresh_session_pid(tab, old_pid, new_pid))

      %Tab{payload: %TabAgent{background_subagent: %Handle{parent_pid: ^old_pid}}} = tab, acc ->
        TabBar.accept_tab(acc, Tab.refresh_session_pid(tab, old_pid, new_pid))

      _tab, acc ->
        acc
    end)
  end

  @spec update_restarted_session_workspaces(
          TabBar.t(),
          pid(),
          pid(),
          Tab.agent_status(),
          MingaAgent.Session.ConnectionSnapshot.t() | nil
        ) :: TabBar.t()
  defp update_restarted_session_workspaces(%TabBar{} = tb, old_pid, new_pid, status, connection) do
    Enum.reduce(tb.workspaces, tb, fn
      %Workspace{payload: %WorkspaceAgent{session: ^old_pid, agent_ui: ui}} = workspace, acc ->
        workspace =
          workspace
          |> Workspace.refresh_session_pid(old_pid, new_pid)
          |> maybe_set_workspace_agent_status(status)
          |> preserve_workspace_conversation(ui, old_pid, connection)

        TabBar.accept_workspace(acc, workspace)

      _workspace, acc ->
        acc
    end)
  end

  @spec preserve_workspace_conversation(
          Workspace.t(),
          UIState.t() | nil,
          pid(),
          MingaAgent.Session.ConnectionSnapshot.t() | nil
        ) :: Workspace.t()
  defp preserve_workspace_conversation(workspace, %UIState{} = ui, old, connection) do
    Workspace.set_agent_ui(
      workspace,
      UIState.confirm_managed_conversation_restart(ui, old, connection)
    )
  end

  defp preserve_workspace_conversation(workspace, nil, _old, _connection), do: workspace

  @spec restarted_session_snapshot(pid()) ::
          {Tab.agent_status(), MingaAgent.Session.ConnectionSnapshot.t() | nil}
  defp restarted_session_snapshot(new_pid) do
    # minga:allow-blocking — Editor, once per agent session restart event to restore the tab status
    %{display_status: status} = snapshot = MingaAgent.Session.editor_snapshot(new_pid)
    {status, Map.get(snapshot, :connection)}
  catch
    :exit, _reason -> {nil, nil}
  end

  @spec maybe_set_workspace_agent_status(Workspace.t(), Tab.agent_status()) :: Workspace.t()
  defp maybe_set_workspace_agent_status(workspace, nil), do: workspace

  defp maybe_set_workspace_agent_status(workspace, status),
    do: Workspace.set_agent_status(workspace, status)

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
  def set_tab_session(%ShellState{tab_bar: nil} = shell_state, _tab_id, _session_pid) do
    shell_state
  end

  def set_tab_session(%ShellState{tab_bar: tb} = shell_state, tab_id, session_pid) do
    tb =
      case TabBar.get(tb, tab_id) do
        %Tab{group_id: workspace_id} ->
          TabBar.set_workspace_session(tb, workspace_id, session_pid)

        nil ->
          tb
      end

    ShellState.install_tab_bar(shell_state, tb)
  end

  @impl true
  @spec active_session(ShellState.t()) :: pid() | nil
  def active_session(%ShellState{tab_bar: nil}), do: nil

  def active_session(%ShellState{tab_bar: tb}) do
    case TabBar.active_workspace(tb) do
      %Workspace{payload: %WorkspaceAgent{session: pid}} when is_pid(pid) -> pid
      _ -> nil
    end
  end

  # -------------------------------------------------------------------
  # Buffer lifecycle helpers
  # -------------------------------------------------------------------

  @spec background_agent_context(SessionState.t(), Viewport.t()) :: Tab.context()
  defp background_agent_context(workspace, %Viewport{} = viewport) do
    rows = max(viewport.rows, 1)
    cols = max(viewport.cols, 1)

    workspace
    |> SessionState.to_tab_context()
    |> TabContext.put_fields(%{
      keymap_scope: :agent,
      agent_ui: UIState.new(),
      buffers: %Buffers{active: nil, list: [], active_index: 0},
      windows: background_agent_windows(rows, cols)
    })
  end

  @spec background_agent_windows(pos_integer(), pos_integer()) :: Windows.t()
  defp background_agent_windows(rows, cols) do
    win_id = 1
    agent_window = Window.new_agent_chat(win_id, rows, cols)

    %Windows{
      tree: WindowTree.new(win_id),
      map: %{win_id => agent_window},
      active: win_id,
      next_id: win_id + 1
    }
  end

  @spec find_tab_for_buffer(TabBar.t(), BufferMetadata.t()) :: Tab.t() | nil
  defp find_tab_for_buffer(%TabBar{} = tb, %BufferMetadata{} = metadata) do
    find_visible_tab_for_file_ref(tb, metadata.file_ref) ||
      find_visible_tab_for_buffer(tb, metadata.buffer_pid)
  end

  @spec find_visible_tab_for_file_ref(TabBar.t(), FileRef.t()) :: Tab.t() | nil
  defp find_visible_tab_for_file_ref(%TabBar{} = tb, %FileRef{} = file_ref) do
    tb
    |> TabBar.visible_file_tabs()
    |> Enum.find(fn
      %Tab{payload: %TabFile{file_ref: %FileRef{} = tab_ref}} -> FileRef.equal?(tab_ref, file_ref)
      %Tab{} -> false
    end)
  end

  @spec find_visible_tab_for_buffer(TabBar.t(), pid()) :: Tab.t() | nil
  defp find_visible_tab_for_buffer(%TabBar{} = tb, pid) when is_pid(pid) do
    tb
    |> TabBar.visible_file_tabs()
    |> Enum.find(&tab_has_active_buffer?(&1, pid))
  end

  @spec switch_to_buffer_tab(ShellState.t(), SessionState.t(), SessionState.t(), Tab.id()) ::
          {ShellState.t(), SessionState.t()}
  defp switch_to_buffer_tab(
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

      # Clear attention flag on the tab we're switching to
      tb = TabBar.clear_attention(tb, target_id)

      {ShellState.install_tab_bar(shell_state, tb), workspace}
    end
  end

  # Opens a file buffer when the active tab is an agent tab.
  # Creates a new file tab, resets agent UI state, syncs the window, and stops
  # the outgoing spinner through its owner API in the Editor process.
  @spec open_buffer_from_agent_tab(
          ShellState.t(),
          SessionState.t(),
          SessionState.t(),
          BufferMetadata.t()
        ) :: {ShellState.t(), SessionState.t()}
  defp open_buffer_from_agent_tab(
         %ShellState{tab_bar: tb} = shell_state,
         prev_workspace,
         workspace,
         %BufferMetadata{} = metadata
       ) do
    # Snapshot current agent tab before leaving
    context = SessionState.to_tab_context(prev_workspace)
    tb = TabBar.update_context(tb, tb.active_id, context)

    workspace_id = TabBar.active_workspace_id(tb)

    # Create file tab (TabBar.add auto-activates it)
    {tb, new_tab} = TabBar.add(tb, :file, metadata.label)

    tb = TabBar.move_tab_to_workspace(tb, new_tab.id, workspace_id)

    # Leave agent view: switch to editor scope and window content type while
    # keeping the active Session-owned agent UI available for same-workspace return.
    workspace = SessionState.set_keymap_scope(workspace, :editor)

    workspace =
      workspace
      |> SessionState.activate_buffer(workspace.buffers, replace_window_content?: true)
      |> SessionState.clear_keep_input()

    # Snapshot the new tab's context
    new_context = SessionState.to_tab_context(workspace)

    tb =
      tb
      |> TabBar.retarget_tab_file(new_tab.id, metadata.file_ref)
      |> TabBar.update_context(new_tab.id, new_context)

    shell_state =
      ShellState.install_tab_bar(shell_state, tb)
      |> then(fn current ->
        ShellState.replace_agent(
          current,
          current |> ShellState.agent() |> AgentState.stop_spinner_timer()
        )
      end)

    {shell_state, workspace}
  end

  # Opens a file buffer when the active tab is already a file tab.
  # Creates a new file tab and syncs the buffer into the window.
  # Used for permanent opens: file tree, `:e`, picker confirm, LSP jump.
  @spec open_buffer_in_file_tab(
          ShellState.t(),
          SessionState.t(),
          SessionState.t(),
          BufferMetadata.t()
        ) :: {ShellState.t(), SessionState.t()}
  defp open_buffer_in_file_tab(
         %ShellState{tab_bar: tb} = shell_state,
         prev_workspace,
         workspace,
         %BufferMetadata{} = metadata
       ) do
    # Snapshot current tab before leaving
    context = SessionState.to_tab_context(prev_workspace)
    tb = TabBar.update_context(tb, tb.active_id, context)

    workspace_id = TabBar.active_workspace_id(tb)

    # Create file tab (TabBar.add auto-activates it)
    {tb, new_tab} = TabBar.add(tb, :file, metadata.label)
    tb = TabBar.move_tab_to_workspace(tb, new_tab.id, workspace_id)

    workspace =
      workspace
      |> SessionState.activate_buffer(workspace.buffers)
      |> SessionState.clear_keep_input()

    # Snapshot the new tab's context
    new_context = SessionState.to_tab_context(workspace)

    tb =
      tb
      |> TabBar.retarget_tab_file(new_tab.id, metadata.file_ref)
      |> TabBar.update_context(new_tab.id, new_context)

    {ShellState.install_tab_bar(shell_state, tb), workspace}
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

  @spec sync_workspace_agent_ui(TabBar.t(), SessionState.t()) :: {TabBar.t(), SessionState.t()}
  defp sync_workspace_agent_ui(%TabBar{} = tab_bar, %SessionState{} = workspace) do
    case TabBar.active_workspace(tab_bar) do
      %Workspace{id: workspace_id, payload: %WorkspaceAgent{agent_ui: %UIState{} = agent_ui}} ->
        tab_bar = TabBar.set_workspace_agent_ui(tab_bar, workspace_id, nil)
        {tab_bar, SessionState.set_agent_ui(workspace, agent_ui)}

      %Workspace{payload: %WorkspaceAgent{agent_ui: nil}} ->
        {tab_bar, workspace}

      _workspace ->
        {tab_bar, SessionState.set_agent_ui(workspace, UIState.new())}
    end
  end

  @spec stop_workspace_session(Workspace.t() | nil) :: :ok
  defp stop_workspace_session(%Workspace{payload: %WorkspaceAgent{session: session}})
       when is_pid(session) do
    AgentSession.stop_session_pid(session)
    :ok
  end

  defp stop_workspace_session(_workspace), do: :ok

  @spec tab_has_active_buffer?(Tab.t(), pid()) :: boolean()
  defp tab_has_active_buffer?(%Tab{context: context}, pid) do
    case TabContext.to_workspace_map(context) do
      %{buffers: %Buffers{active: ^pid}} -> true
      _ -> false
    end
  end
end
