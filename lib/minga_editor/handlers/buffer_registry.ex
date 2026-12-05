defmodule MingaEditor.Handlers.BufferRegistry do
  @moduledoc """
  Buffer registration and lookup: opening files, tracking buffers in the workspace, and deduplicating tab entries.

  Changes when: how we open, register, or track buffers changes.
  """

  alias Minga.Buffer
  alias Minga.Buffer.UndoHistory
  alias MingaEditor.MessageLog
  alias Minga.Project.FileRef
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias MingaAgent.Session.ConnectionTarget

  alias MingaEditor.BufferFileIdentity
  alias MingaEditor.Commands
  alias MingaEditor.HugeFile
  alias MingaEditor.FileTree.Freshness, as: FileTreeFreshness
  alias MingaEditor.HighlightSync
  alias MingaEditor.Session.CrashRecovery
  alias MingaEditor.Layout
  alias MingaEditor.Shell.BufferMetadata
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.TabWorkflow
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.BufferLifecycle.FileIdentities
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.Windows
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.TabBar
  alias MingaEditor.Window
  alias MingaEditor.WindowFocus
  alias Minga.Project.FileTree
  alias MingaEditor.WindowTree

  @typedoc "Editor state (same as `MingaEditor.state()`)."
  @type state :: EditorState.t()
  @type open_or_activate_status :: :opened | :opened_tab | :activated | :switched_tab
  @type open_or_activate_option ::
          {:existing_target, :buffer | :tab}
          | {:options_server, GenServer.server() | nil}
          | {:start_opts, keyword()}
  @type open_or_activate_result ::
          {:ok, state(), pid(), open_or_activate_status()} | {:error, term()}

  @typep project_open_result :: {:ok, state()} | {:error, state(), term()}
  @typep conversation_cursor :: :saved_cursor | :positioned_cursor
  @typep source_placement :: :replace | {:verified, Conversation.id()}

  # ── Public functions ──────────────────────────────────────────────────

  @doc "Registers a buffer and shows it. With a conversation in front, a local file opens in the ordinary editor unless `stay_in_conversation: true`."
  @spec add_buffer(state(), pid(), keyword()) :: state()
  def add_buffer(%EditorState{} = state, pid, opts \\ []) when is_pid(pid) and is_list(opts) do
    old_buffer = state.workspace.buffers.active
    state = ShellWorkflow.ensure_available(state)
    context = Keyword.get(opts, :context, state.buffer_lifecycle.buffer_add_context)
    {metadata, identity} = prepare_buffer_metadata(state, pid, context)

    # A file opened while a conversation is in front opens in the ordinary editor, never inside the conversation.
    # Task review lays out its source beside the review, so it keeps the file in place (`stay_in_conversation: true`).
    opened =
      if Keyword.get(opts, :stay_in_conversation, false),
        do: :not_from_conversation,
        else: present_from_conversation(state, metadata)

    case opened do
      {:ok, opened} ->
        opened

      :not_from_conversation ->
        add_registered_buffer(state, pid, {context, old_buffer}, {metadata, identity})
    end
  end

  @spec add_registered_buffer(
          state(),
          pid(),
          {MingaEditor.Shell.buffer_add_context(), pid() | nil},
          {BufferMetadata.t(), FileIdentities.source() | nil}
        ) :: state()
  defp add_registered_buffer(state, pid, {context, old_buffer}, {metadata, identity}) do
    {transitioned, result} = EditorState.register_buffer(state, pid, context)

    {runtime, workspace} =
      Runtime.route_buffer_added(
        state.shell_runtime,
        state.workspace,
        transitioned.workspace,
        metadata
      )

    transitioned =
      transitioned
      |> EditorState.install_buffer_shell_transition(runtime, workspace)
      |> EditorState.record_buffer_identity(pid, identity)

    next_state =
      transitioned
      |> HighlightSync.ensure_active_buffer_presentation(old_buffer)
      |> record_jump_unless_preview(context, old_buffer)

    log_buffer_shell_transition(state, next_state, metadata)

    case result do
      :already_registered -> next_state
      {:monitor, monitored_pid} -> record_monitor(next_state, monitored_pid)
    end
  end

  @doc "Retains a review source without changing focus, even if its originating tab has closed."
  @spec retain_review_file(state(), Tab.id(), pid()) :: state()
  def retain_review_file(state, tab_id, buffer) when is_pid(buffer) do
    state = retain_unplaced_file(state, buffer)

    case Runtime.traditional_tab_bar(state.shell_runtime) do
      %TabBar{active_id: ^tab_id} ->
        adopt_in_live_workspace(state, buffer)

      %TabBar{} = tabs ->
        adopt_in_tab_snapshot(state, tabs, tab_id, buffer)

      nil ->
        state
    end
  end

  @doc "Tracks a file for the Editor lifetime without changing focus or a tab snapshot."
  @spec retain_unplaced_file(state(), pid()) :: state()
  def retain_unplaced_file(%EditorState{} = state, buffer) when is_pid(buffer) do
    state |> EditorState.retain_unplaced_file(buffer) |> monitor_buffer(buffer)
  end

  @spec adopt_in_live_workspace(state(), pid()) :: state()
  defp adopt_in_live_workspace(state, buffer) do
    if buffer in state.workspace.buffers.list do
      state
    else
      buffers = Buffers.add_background(state.workspace.buffers, buffer)
      workspace = SessionState.set_buffers(state.workspace, buffers)
      %{state | workspace: workspace}
    end
  end

  @doc "Tracks an already opened file in the active workspace without changing focus."
  @spec retain_open_file(state(), pid()) :: state()
  def retain_open_file(%EditorState{} = state, buffer) when is_pid(buffer) do
    state |> adopt_in_live_workspace(buffer) |> monitor_buffer(buffer)
  end

  @spec adopt_in_tab_snapshot(state(), TabBar.t(), Tab.id(), pid()) :: state()
  defp adopt_in_tab_snapshot(state, tabs, tab_id, buffer) do
    case TabBar.get(tabs, tab_id) do
      %Tab{context: %TabContext{} = previous} ->
        context = TabContext.adopt_background_buffer(previous, buffer)

        if context == previous do
          state
        else
          tabs = TabBar.update_context(tabs, tab_id, context)
          shell = TraditionalState.install_tab_bar(Runtime.state(state.shell_runtime), tabs)
          runtime = Runtime.install_traditional_state(state.shell_runtime, shell)
          %{state | shell_runtime: runtime}
        end

      _ ->
        state
    end
  end

  # A picker preview only shows a buffer; the confirmed pick is the jump.
  @spec record_jump_unless_preview(
          EditorState.t(),
          MingaEditor.Shell.buffer_add_context(),
          pid() | nil
        ) ::
          EditorState.t()
  defp record_jump_unless_preview(state, :preview, _old_buffer), do: state

  defp record_jump_unless_preview(state, _context, old_buffer),
    do: MingaEditor.Editing.record_buffer_leave(state, old_buffer)

  @doc "Closes only this exact buffer if its owner confirms it is clean and closable."
  @spec close_if_clean(state(), pid()) :: {:ok, state()} | {:error, term()}
  def close_if_clean(%EditorState{} = state, buffer) when is_pid(buffer) do
    case Buffer.close_if_clean(buffer) do
      {:ok, path} ->
        Minga.Events.broadcast(
          :buffer_closed,
          %Minga.Events.BufferClosedEvent{buffer: buffer, path: path},
          state.extension_surfaces.events_registry
        )

        {:ok, finish_clean_close(state, buffer)}

      :already_closed ->
        {:ok, finish_clean_close(state, buffer)}

      {:error, _reason} = error ->
        error
    end
  end

  @spec finish_clean_close(state(), pid()) :: state()
  defp finish_clean_close(state, buffer) do
    retired = retire_dead_buffer(state, buffer)

    if state.workspace.buffers.active == buffer and retired.workspace.buffers.active == nil and
         is_nil(MingaEditor.State.Conversations.focused_id(retired)) do
      MingaEditor.Commands.BufferManagement.restore_after_last_buffer(retired)
    else
      retired
    end
  end

  @doc "Runs external cleanup around the pure retired-buffer root transition."
  @spec retire_dead_buffer(state(), pid()) :: state()
  def retire_dead_buffer(%EditorState{} = state, pid) when is_pid(pid) do
    state = ShellWorkflow.ensure_available(state)
    Minga.Log.info(:editor, "Buffer process #{inspect(pid)} died, removing from state")
    {crash, state} = EditorState.take_buffer_crash(state, pid)
    was_active? = state.workspace.buffers.active == pid

    transitioned =
      state
      |> release_buffer_monitor(pid)
      |> HighlightSync.close_buffer(pid)
      |> remove_retired_buffer(pid)

    {runtime, workspace} =
      Runtime.route_buffer_died(transitioned.shell_runtime, transitioned.workspace, pid)

    transitioned =
      EditorState.install_buffer_shell_transition(transitioned, runtime, workspace)

    # A buffer that crashed with unsaved text announced its swap file.
    # The file is reopened with that text once the dead buffer is gone.
    transitioned
    |> CrashRecovery.schedule(crash, was_active?)
  end

  @doc "Removes a retired buffer and initializes its live replacement panes at the new buffer's cursor."
  @spec remove_retired_buffer(state(), pid()) :: state()
  def remove_retired_buffer(%EditorState{} = state, buffer) when is_pid(buffer) do
    retargeted =
      for {id, %Window{content: {:buffer, ^buffer}}} <- state.workspace.windows.map, do: id

    state
    |> EditorState.remove_buffer(buffer)
    |> initialize_retargeted_panes(retargeted)
  end

  @spec initialize_retargeted_panes(state(), [Window.id()]) :: state()
  defp initialize_retargeted_panes(state, []), do: state

  defp initialize_retargeted_panes(state, [first | _] = ids) do
    # Retirement assigns the same replacement buffer to every affected pane.
    case Windows.fetch(state.workspace.windows, first) do
      {:ok, %Window{content: {:buffer, replacement}}} ->
        checkpoint = Buffer.cursor_checkpoint(replacement)

        workspace =
          Enum.reduce(ids, state.workspace, fn id, workspace ->
            window = Map.fetch!(workspace.windows.map, id)
            SessionState.replace_window(workspace, id, Window.remember_cursor(window, checkpoint))
          end)

        %{state | workspace: workspace}

      _empty ->
        state
    end
  catch
    # The replacement can also exit before its monitor notification is handled.
    :exit, _reason -> state
  end

  @spec do_file_tree_open(state(), pid(), String.t(), FileTree.t()) :: state()
  def do_file_tree_open(state, pid, path, tree) do
    new_state = register_buffer(state, pid, path)

    case FileTree.select_path(tree, path) do
      {:ok, selected} ->
        file_tree = FileTreeState.replace_tree_metadata(new_state.workspace.file_tree, selected)
        workspace = MingaEditor.Session.State.set_file_tree(new_state.workspace, file_tree)
        %{new_state | workspace: workspace}

      :error ->
        pending = FileTree.prepare_reveal(tree, path)
        FileTreeFreshness.apply_topology(new_state, pending, selection_path: path)
    end
  end

  @spec open_file_by_path(state(), String.t()) :: state()
  def open_file_by_path(state, abs_path) do
    case open_file_by_path_result(state, abs_path) do
      {:ok, new_state} ->
        new_state

      {:error, _reason} ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Could not open #{abs_path}")
    end
  end

  @doc "Opens a path in the active workspace. Explicit user file requests can pass `allow_missing: true`."
  @spec open_file_by_path_result(state(), String.t(), allow_missing: boolean()) ::
          {:ok, state()} | {:error, term()}
  def open_file_by_path_result(state, abs_path, opts \\ []) do
    state = ShellWorkflow.ensure_available(state)

    open_tab =
      if conversation_in_front?(state),
        do: nil,
        else: tab_showing_path(state, abs_path)

    case open_tab do
      %Tab{id: id} -> {:ok, TabWorkflow.switch(state, id)}
      nil -> start_and_register_file(state, abs_path, opts)
    end
  end

  @doc """
  Opens an already running file buffer in the ordinary editor when a conversation is in front.

  Pass `:positioned_cursor` when the caller has already moved the buffer to a
  checked location. An existing file pane must not restore its earlier cursor.

  Returns `:not_from_conversation` for a preview, when no conversation is in front, or for a buffer that is not a local file,
  so the caller keeps its usual destination.
  """
  @spec open_from_conversation(state(), pid(), conversation_cursor()) ::
          {:ok, state()} | :not_from_conversation
  def open_from_conversation(%EditorState{} = state, buffer, cursor \\ :saved_cursor)
      when is_pid(buffer) do
    if conversation_in_front?(state) do
      state = ShellWorkflow.ensure_available(state)
      {metadata, _identity} = prepare_buffer_metadata(state, buffer, :open)
      present_from_conversation(state, metadata, cursor)
    else
      :not_from_conversation
    end
  end

  # A confirmed open with a conversation in front never reuses a file inside the conversation's workspace.
  @spec conversation_in_front?(state()) :: boolean()
  defp conversation_in_front?(state) do
    state.buffer_lifecycle.buffer_add_context != :preview and
      is_binary(Conversations.focused_id(state))
  end

  @doc """
  Opens a confirmed local project file from the exact conversation that offered it.

  The conversation is left only after the file has been acquired or an existing pane can be focused.
  """
  @spec open_project_file(
          state(),
          String.t(),
          {String.t(), WorkspaceSnapshot.activation_id()},
          Conversation.id()
        ) :: project_open_result()
  def open_project_file(%EditorState{} = state, path, {root, activation}, origin)
      when is_binary(origin),
      do: open_project_source(state, path, {root, activation}, origin, :replace)

  @doc """
  Opens an already verified local step's file in its exact ordinary pane, or in
  the conversation's clean launching pane if the file is not mounted.

  The caller validates the local conversation and completed receipt. This
  operation rechecks the project activation and backing file, never displaces
  a dirty pane, and does not infer a line from a filename.
  """
  @spec open_verified_source(
          state(),
          String.t(),
          {String.t(), WorkspaceSnapshot.activation_id()},
          Conversation.id()
        ) :: project_open_result()
  def open_verified_source(%EditorState{} = state, path, scope, origin)
      when is_binary(origin),
      do: open_project_source(state, path, scope, origin, {:verified, origin})

  @spec open_project_source(
          state(),
          String.t(),
          {String.t(), WorkspaceSnapshot.activation_id()},
          Conversation.id(),
          source_placement()
        ) :: project_open_result()
  defp open_project_source(state, path, {root, activation}, origin, placement) do
    with :ok <- source_origin(state, origin, placement),
         {:ok, %Conversation{session: session}} when is_pid(session) <-
           Conversations.fetch(state, origin),
         :ok <- current_project(state, root, activation),
         {:ok, _ref} <- FileRef.from_path(root, path) do
      open_local_source(state, path, {root, activation}, placement)
    else
      {:error, reason} -> {:error, state, reason}
      _stale -> {:error, state, :conversation_unavailable}
    end
  end

  @spec source_origin(state(), Conversation.id(), source_placement()) ::
          :ok | {:error, :conversation_unavailable}
  defp source_origin(state, origin, :replace) do
    case Conversations.focused_id(state) do
      ^origin -> :ok
      _unavailable -> {:error, :conversation_unavailable}
    end
  end

  defp source_origin(state, origin, {:verified, origin}) do
    case Windows.find_conversation(state.workspace.windows, origin) do
      {_id, _window} -> :ok
      nil -> {:error, :conversation_unavailable}
    end
  end

  @doc "Opens a provenance source in the ordinary editor without replacing its conversation."
  @spec open_conversation_source(state(), String.t()) :: project_open_result()
  def open_conversation_source(state, path) do
    with id when is_binary(id) <- Conversations.focused_id(state),
         {:ok, path} <- Root.canonical_path(path) do
      open_local_source(state, path, nil, :replace)
    else
      nil -> {:error, state, :conversation_unavailable}
      {:error, reason} -> {:error, state, reason}
    end
  end

  @doc "Presents the exact pending review unit in an ordinary editor pane, never by opening its path."
  @spec present_task_review_source(
          state(),
          {ConnectionTarget.t(), Window.id()},
          pid(),
          String.t(),
          UndoHistory.review_location()
        ) :: {:ok, state()} | {:error, term()}
  def present_task_review_source(
        %EditorState{} = state,
        {%ConnectionTarget{session_id: id, session: session} = target, anchor},
        buffer,
        path,
        unit
      ) do
    with {:ok, %Conversation{session: ^session, ui: %{connection: %{target: ^target}}}} <-
           Conversations.fetch(state, id),
         {:ok, prepared_focus} <- prepare_review_source_focus(state, anchor, buffer),
         {:ok, {line, _} = position} <- Buffer.move_to_local_review_unit(buffer, unit, path) do
      prepared = WindowFocus.prepared_buffer_focus_state(prepared_focus)

      window =
        prepared.workspace.windows
        |> Windows.active_struct()
        |> Window.unfold_containing([line])
        |> Window.set_cursor(position)

      workspace = SessionState.replace_window(prepared.workspace, window.id, window)

      accepted =
        %{prepared | workspace: workspace}
        |> monitor_buffer(buffer)
        |> Conversations.remember(id)
        |> Layout.invalidate()

      {:ok, WindowFocus.commit_prepared_buffer_focus(prepared_focus, accepted)}
    else
      {:error, _reason} = error -> error
      _replaced_conversation -> {:error, :conversation_unavailable}
    end
  end

  @spec prepare_review_source_focus(state(), Window.id(), pid()) ::
          {:ok, WindowFocus.prepared_buffer_focus()} | {:error, term()}
  defp prepare_review_source_focus(state, anchor, buffer) do
    windows = state.workspace.windows

    case Windows.fetch(windows, anchor) do
      {:ok, %Window{content: {:buffer, ^buffer}}} ->
        WindowFocus.prepare_buffer_focus_result(state, anchor, buffer)

      {:ok, %Window{content: {:buffer, _}} = source} ->
        case Windows.find_by_buffer(windows, buffer) do
          {window_id, _} ->
            WindowFocus.prepare_buffer_focus_result(state, window_id, buffer)

          nil ->
            workspace =
              SessionState.replace_window(
                state.workspace,
                anchor,
                Window.show_buffer(source, buffer)
              )

            WindowFocus.prepare_buffer_focus_result(
              %{state | workspace: workspace},
              anchor,
              buffer
            )
        end

      _missing ->
        {:error, :source_pane_unavailable}
    end
  end

  @spec open_or_activate_path(state(), String.t(), [open_or_activate_option()]) ::
          open_or_activate_result()
  def open_or_activate_path(state, abs_path, opts \\ [])

  def open_or_activate_path(%EditorState{} = state, abs_path, opts)
      when is_binary(abs_path) and is_list(opts) do
    with {:ok, opts} <- validate_open_or_activate_options(opts) do
      state = ShellWorkflow.ensure_available(state)
      existing_target = Keyword.get(opts, :existing_target, :buffer)
      options_server = Keyword.get(opts, :options_server, state.interaction.options_server)

      start_opts =
        opts
        |> Keyword.get(:start_opts, [])
        |> Keyword.put_new(:events_registry, state.extension_surfaces.events_registry)

      case find_open_path_buffer(state, abs_path) do
        nil -> open_new_path_buffer(state, abs_path, options_server, start_opts)
        pid -> activate_path_buffer(state, pid, existing_target)
      end
    end
  end

  def open_or_activate_path(%EditorState{}, abs_path, _opts) when is_binary(abs_path),
    do: {:error, {:invalid_options, :not_a_keyword_list}}

  @spec start_and_register_file(state(), String.t(), keyword()) ::
          {:ok, state()} | {:error, term()}
  defp start_and_register_file(state, abs_path, opts) do
    opts = Keyword.put(opts, :events_registry, state.extension_surfaces.events_registry)

    case Commands.start_buffer(abs_path, state.interaction.options_server, opts) do
      {:ok, pid} ->
        {:ok, register_buffer(state, pid, abs_path)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Returns the tab in front when its focused window already shows the file at `path`, or nil.

  The editor keeps one window tree, so a file that is open but not shown has no tab of its own: opening it shows it in
  the focused window instead.
  """
  @spec tab_showing_path(state(), String.t()) :: Tab.t() | nil
  def tab_showing_path(%{shell_runtime: %{state: %{tab_bar: %TabBar{}}}} = state, path) do
    if active_buffer_matches_file_ref?(state, file_ref_for_path(state, path)),
      do: Runtime.active_tab(state.shell_runtime),
      else: nil
  end

  def tab_showing_path(_state, _path), do: nil

  @doc """
  Returns the buffer a path should reuse from the active workspace, or nil to acquire it by path.

  With a conversation in front this is always nil: acquiring by path reuses only the local buffer for that file, never a remote
  or staged namesake that the conversation's workspace happens to hold, and the opened file then leaves the conversation.
  """
  @spec find_open_path_buffer(state(), String.t()) :: pid() | nil
  def find_open_path_buffer(state, path) do
    if conversation_in_front?(state), do: nil, else: find_buffer_by_path(state, path)
  end

  @doc """
  Shows the file at `abs_path` in the focused window of the current tab, without creating or switching tabs.

  This is how a file opens into a split: the tab keeps its windows, and the focused one shows the file. A file that has no buffer yet gets one.
  """
  @spec open_path_in_focused_window(state(), String.t()) :: state()
  def open_path_in_focused_window(state, abs_path) do
    case tab_showing_path(state, abs_path) do
      %Tab{} = tab ->
        open_tab_buffer_in_active_window(state, tab, abs_path)

      nil ->
        case Commands.start_buffer(abs_path, state.interaction.options_server,
               events_registry: state.extension_surfaces.events_registry
             ) do
          {:ok, pid} ->
            register_buffer_in_active_window(state, pid, abs_path)

          {:error, :binary_file} ->
            MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
              state,
              "Cannot open binary file: #{Path.basename(abs_path)}"
            )

          {:error, _reason} ->
            MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
              state,
              "Could not open #{abs_path}"
            )
        end
    end
  end

  @spec open_tab_buffer_in_active_window(state(), Tab.t(), String.t()) :: state()
  defp open_tab_buffer_in_active_window(state, tab, abs_path) do
    case tab_active_buffer(tab) do
      pid when is_pid(pid) ->
        show_buffer_in_active_window(state, pid)

      nil ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Could not open #{abs_path}")
    end
  end

  @spec show_buffer_in_active_window(state(), pid()) :: state()
  defp show_buffer_in_active_window(state, pid) when is_pid(pid) do
    buffers =
      case Enum.find_index(state.workspace.buffers.list, &(&1 == pid)) do
        nil -> Buffers.add(state.workspace.buffers, pid)
        idx -> Buffers.switch_to(state.workspace.buffers, idx)
      end

    MingaEditor.BufferActivation.activate(state, buffers, notify_shell?: false)
  end

  @spec tab_active_buffer(Tab.t()) :: pid() | nil
  defp tab_active_buffer(%Tab{context: context}) when is_map(context) do
    case TabContext.to_workspace_map(context) do
      %{buffers: %Buffers{active: pid}} when is_pid(pid) -> pid
      _ -> nil
    end
  end

  @spec register_buffer_in_active_window(state(), pid(), String.t()) :: state()
  defp register_buffer_in_active_window(state, buffer_pid, file_path) do
    buffers = Buffers.add(state.workspace.buffers, buffer_pid)

    state =
      state
      |> MingaEditor.BufferActivation.activate(buffers, notify_shell?: false)
      |> monitor_buffer(buffer_pid)

    Minga.Log.info(:editor, "Opened: #{file_path}")

    if state.frontend.backend != :headless do
      Process.send_after(self(), :request_code_lens_and_inlay_hints, 800)
    end

    state
  end

  @doc "Returns the first live local buffer whose path matches."
  @spec find_buffer_by_path(state() | map(), String.t()) :: pid() | nil
  def find_buffer_by_path(%{workspace: %{buffers: %{list: buffers}}}, file_path) do
    Enum.find(buffers, &buffer_path_matches?(&1, file_path))
  end

  @doc "Creates one Editor-owned monitor and records its correlation reference."
  @spec monitor_buffer(state(), pid() | term()) :: state()
  def monitor_buffer(%EditorState{} = state, pid) when is_pid(pid) do
    state |> record_monitor(pid) |> ensure_file_identity(pid)
  end

  def monitor_buffer(%EditorState{} = state, _pid), do: state

  @spec ensure_file_identity(state(), pid()) :: state()
  defp ensure_file_identity(state, pid) do
    if FileIdentities.recorded?(state.buffer_lifecycle.file_identities, pid) do
      state
    else
      {_path, _label, identity} = prepare_buffer_identity(state, pid)

      EditorState.record_buffer_identity(state, pid, identity)
    end
  end

  @doc "Creates Editor-owned monitors for every untracked buffer pid."
  @spec monitor_buffers(state(), [pid()]) :: state()
  def monitor_buffers(%EditorState{} = state, pids) when is_list(pids) do
    Enum.reduce(pids, state, &monitor_buffer(&2, &1))
  end

  @doc "Refreshes a changed path from live buffer metadata, never adding an unowned buffer."
  @spec refresh_file_identity(state(), pid(), String.t() | nil) :: state()
  def refresh_file_identity(%EditorState{buffer_lifecycle: lifecycle} = state, pid, path) do
    identities = lifecycle.file_identities

    if FileIdentities.recorded?(identities, pid) and FileIdentities.path(identities, pid) != path do
      {_path, _label, identity} = prepare_buffer_identity(state, pid)
      EditorState.record_buffer_identity(state, pid, identity)
    else
      state
    end
  end

  @spec buffer_inventory(state()) :: [pid()]
  def buffer_inventory(%EditorState{} = state) do
    active_pids = Enum.filter(state.workspace.buffers.list, &is_pid/1)
    inactive_pids = inactive_file_tab_buffer_pids(state, active_tab_id(state))

    Enum.uniq(
      active_pids ++ inactive_pids ++ MapSet.to_list(state.buffer_lifecycle.retained_files)
    )
  end

  @spec buffer_tracked?(state(), pid()) :: boolean()
  def buffer_tracked?(state, pid) when is_pid(pid) do
    pid in buffer_inventory(state)
  end

  # Like register_buffer but adds the buffer in the background without
  # switching the active window. Used by ensure_buffer_for_path so agent
  # edits don't yank the user away from their current file.
  # Skips code_lens/inlay_hint scheduling; those are lazy-loaded when
  # the user explicitly opens the buffer.
  @spec register_buffer_background(state(), pid(), String.t()) :: state()
  def register_buffer_background(state, buffer_pid, file_path) do
    buffers = Buffers.add_background(state.workspace.buffers, buffer_pid)
    workspace = MingaEditor.Session.State.set_buffers(state.workspace, buffers)
    state = %{state | workspace: workspace}

    state = MingaEditor.Handlers.BufferRegistry.monitor_buffer(state, buffer_pid)

    MessageLog.log_file(
      state,
      "Opened (agent)",
      "Opened (agent): #{file_path}",
      Buffer.file_path(buffer_pid)
    )
  end

  @spec register_buffer(state(), pid(), String.t(), keyword()) :: state()
  def register_buffer(state, buffer_pid, file_path, opts \\ []) do
    state = Commands.add_buffer(state, buffer_pid)

    state =
      MessageLog.log_file(state, "Opened", "Opened: #{file_path}", Buffer.file_path(buffer_pid))

    if state.frontend.backend != :headless and Keyword.get(opts, :schedule_lsp_refresh?, true) do
      Process.send_after(self(), :request_code_lens_and_inlay_hints, 800)
    end

    state
  end

  # ── Private helpers ──────────────────────────────────────────────────

  @spec acquire_conversation_source(state(), String.t(), non_neg_integer(), source_placement()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  defp acquire_conversation_source(state, path, size, placement) do
    candidates = Buffer.local_file_pids(path)
    visible = visible_source_buffer(state, candidates, placement)

    case visible || Enum.find(state.workspace.buffers.list, &(&1 in candidates)) do
      buffer when is_pid(buffer) -> {:ok, buffer, :existing}
      nil -> start_manual_file(state, path, size)
    end
  end

  @spec visible_source_buffer(state(), [pid()], source_placement()) :: pid() | nil
  defp visible_source_buffer(state, candidates, :replace) do
    Enum.find(candidates, &Windows.find_by_buffer(state.workspace.windows, &1))
  end

  defp visible_source_buffer(state, candidates, {:verified, origin}) do
    case verified_source_window(state.workspace.windows, origin, candidates) do
      %Window{content: {:buffer, buffer}} -> buffer
      nil -> nil
    end
  end

  @typep source_scope :: {String.t(), WorkspaceSnapshot.activation_id()} | nil

  @spec open_local_source(state(), String.t(), source_scope(), source_placement()) ::
          project_open_result()
  defp open_local_source(state, path, scope, placement) do
    with {:ok, size} <- regular_file_size(path),
         {:ok, buffer, acquisition} <- acquire_conversation_source(state, path, size, placement) do
      case present_conversation_source(state, buffer, path, scope, placement) do
        {:ok, opened} ->
          publish_manual_file(opened, buffer, path, acquisition)
          {:ok, opened}

        {:error, reason} ->
          {:error, reject_manual_file(state, buffer, acquisition), reason}
      end
    else
      {:error, reason} -> {:error, state, reason}
    end
  end

  @spec present_conversation_source(
          state(),
          pid(),
          String.t(),
          source_scope(),
          source_placement()
        ) ::
          {:ok, state()} | {:error, term()}
  defp present_conversation_source(state, buffer, path, scope, placement) do
    with {:ok, backing_path, visit} <- Buffer.validate_local_file_navigation(buffer, path) do
      present_local_file(state, buffer, {visit, backing_path, path}, scope, placement)
    end
  end

  @spec present_local_file(
          state(),
          pid(),
          {Buffer.local_file_visit(), String.t(), String.t()},
          source_scope(),
          source_placement()
        ) :: {:ok, state()} | {:error, term()}
  defp present_local_file(state, buffer, {visit, backing_path, path}, scope, :replace) do
    with :ok <- current_source_scope(state, scope),
         :ok <- current_local_file(buffer, visit, backing_path, path) do
      focus_conversation_file(state, buffer)
    end
  end

  defp present_local_file(state, buffer, {visit, backing_path, path}, scope, {:verified, origin}) do
    with {:ok, staged, pane, replaced} <- stage_verified_source(state, buffer, origin),
         {:ok, prepared} <-
           WindowFocus.prepare_buffer_focus_result(
             staged,
             pane,
             buffer,
             state.workspace.buffers.active
           ),
         :ok <- current_source_scope(state, scope),
         :ok <- replaceable_source(replaced),
         :ok <- current_local_file(buffer, visit, backing_path, path),
         :ok <- restore_verified_source_cursor(state, pane, buffer, prepared) do
      accepted =
        prepared
        |> WindowFocus.prepared_buffer_focus_state()
        |> Commands.Agent.scope_unfocus_input()
        |> monitor_buffer(buffer)
        |> Conversations.remember(origin)

      {:ok, WindowFocus.commit_prepared_buffer_focus(prepared, accepted)}
    end
  end

  @spec restore_verified_source_cursor(
          state(),
          Window.id(),
          pid(),
          WindowFocus.prepared_buffer_focus()
        ) ::
          :ok | {:error, :buffer_unavailable}
  defp restore_verified_source_cursor(
         %EditorState{workspace: %{windows: %{active: pane}, buffers: %{active: buffer}}},
         pane,
         buffer,
         _prepared
       ),
       do: :ok

  defp restore_verified_source_cursor(_state, _pane, _buffer, prepared),
    do: WindowFocus.restore_prepared_buffer_cursor(prepared)

  # Prefer the launching pane if it already shows the exact local file. Otherwise
  # choose its first ordinary occurrence in tree order, not a popup or namesake.
  @spec verified_source_window(Windows.t(), Conversation.id(), [pid()]) :: Window.t() | nil
  defp verified_source_window(windows, origin, candidates) do
    launcher = source_launcher(windows, origin)

    if ordinary_source_window?(launcher, candidates),
      do: launcher,
      else: first_ordinary_source(windows, candidates)
  end

  @spec ordinary_source_window?(Window.t() | nil, [pid()]) :: boolean()
  defp ordinary_source_window?(%Window{content: {:buffer, buffer}} = window, candidates),
    do: Windows.ordinary?(window) and buffer in candidates

  defp ordinary_source_window?(_window, _candidates), do: false

  @spec first_ordinary_source(Windows.t(), [pid()]) :: Window.t() | nil
  defp first_ordinary_source(windows, candidates) do
    windows.tree
    |> WindowTree.leaves()
    |> Enum.find_value(fn id ->
      window = Map.fetch!(windows.map, id)
      if ordinary_source_window?(window, candidates), do: window
    end)
  end

  @spec source_launcher(Windows.t(), Conversation.id()) :: Window.t() | nil
  defp source_launcher(windows, origin) do
    with {_id, %Window{launched_from: id}} when is_integer(id) <-
           Windows.find_conversation(windows, origin),
         {:ok, window} <- Windows.fetch(windows, id) do
      if Windows.ordinary?(window), do: window
    else
      _unavailable -> nil
    end
  end

  @spec stage_verified_source(state(), pid(), Conversation.id()) ::
          {:ok, state(), Window.id(), pid() | nil} | {:error, term()}
  defp stage_verified_source(state, buffer, origin) do
    case verified_source_window(state.workspace.windows, origin, [buffer]) do
      %Window{id: pane} ->
        {:ok, state, pane, nil}

      nil ->
        case source_launcher(state.workspace.windows, origin) do
          %Window{} = source -> stage_unmounted_source(state, source, buffer)
          nil -> {:error, :source_pane_unavailable}
        end
    end
  end

  @spec stage_unmounted_source(state(), Window.t(), pid()) ::
          {:ok, state(), Window.id(), pid() | nil} | {:error, :buffer_unavailable}
  defp stage_unmounted_source(state, source, buffer) do
    replaced =
      case source.content do
        {:buffer, previous} -> previous
        {:empty, :semantic} -> nil
      end

    window =
      source
      |> Window.show_buffer(buffer)
      |> Window.remember_cursor(Buffer.cursor_checkpoint(buffer))

    buffers = state.workspace.buffers

    buffers =
      if buffer in buffers.list, do: buffers, else: Buffers.add_background(buffers, buffer)

    workspace =
      state.workspace
      |> SessionState.replace_window(source.id, window)
      |> SessionState.set_launchpad(nil)

    workspace =
      if state.workspace.windows.active == source.id,
        do: SessionState.activate_buffer(workspace, Buffers.switch_to_pid(buffers, buffer)),
        else: SessionState.set_buffers(workspace, buffers)

    {:ok, %{state | workspace: workspace}, source.id, replaced}
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  @spec replaceable_source(pid() | nil) :: :ok | {:error, :source_pane_unavailable}
  defp replaceable_source(nil), do: :ok

  defp replaceable_source(buffer) do
    if Buffer.dirty?(buffer), do: {:error, :source_pane_unavailable}, else: :ok
  catch
    :exit, _reason -> {:error, :source_pane_unavailable}
  end

  @spec current_source_scope(state(), source_scope()) :: :ok | {:error, :project_changed}
  defp current_source_scope(_state, nil), do: :ok

  defp current_source_scope(state, {root, activation}),
    do: current_project(state, root, activation)

  @spec focus_conversation_file(state(), pid(), conversation_cursor()) ::
          {:ok, state()} | {:error, term()}
  defp focus_conversation_file(state, buffer, cursor \\ :saved_cursor) do
    case Windows.find_by_buffer(state.workspace.windows, buffer) do
      {window_id, window} ->
        with {:ok, state} <- remember_positioned_cursor(state, window, cursor),
             {:ok, focused} <- WindowFocus.focus_buffer_result(state, window_id, buffer),
             do: {:ok, monitor_buffer(focused, buffer)}

      nil ->
        state |> MingaEditor.Agent.ConversationWorkflow.focus_source() |> show_source_file(buffer)
    end
  end

  @spec remember_positioned_cursor(state(), Window.t(), conversation_cursor()) ::
          {:ok, state()} | {:error, :buffer_unavailable}
  defp remember_positioned_cursor(state, _window, :saved_cursor), do: {:ok, state}

  defp remember_positioned_cursor(
         state,
         %Window{content: {:buffer, buffer}} = window,
         :positioned_cursor
       ) do
    target = Window.remember_cursor(window, Buffer.cursor_checkpoint(buffer))
    workspace = SessionState.replace_window(state.workspace, window.id, target)
    {:ok, %{state | workspace: workspace}}
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  @spec show_source_file(state(), pid()) :: {:ok, state()} | {:error, :source_pane_unavailable}
  defp show_source_file(state, buffer) do
    case Windows.active_struct(state.workspace.windows) do
      %Window{} = window ->
        if Windows.ordinary?(window),
          do: {:ok, state |> show_buffer_in_active_window(buffer) |> monitor_buffer(buffer)},
          else: {:error, :source_pane_unavailable}

      nil ->
        {:error, :source_pane_unavailable}
    end
  end

  @spec current_local_file(pid(), Buffer.local_file_visit(), String.t(), String.t()) ::
          :ok | {:error, :file_changed}
  defp current_local_file(buffer, visit, backing_path, path) do
    with {:ok, ^path} <- Root.canonical_path(backing_path),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(path) do
      if Buffer.local_file_visit_current?(buffer, visit),
        do: :ok,
        else: {:error, :file_changed}
    else
      _missing_or_changed -> {:error, :file_changed}
    end
  end

  @spec current_project(state(), String.t(), WorkspaceSnapshot.activation_id()) ::
          :ok | {:error, :project_changed}
  defp current_project(state, root, id) do
    case Minga.Project.snapshot(state.interaction.project_server) do
      %WorkspaceSnapshot{root: %{path: ^root}, activation_id: ^id} -> :ok
      _different_project -> {:error, :project_changed}
    end
  catch
    :exit, _reason -> {:error, :project_changed}
  end

  @spec regular_file_size(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  defp regular_file_size(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, %File.Stat{}} -> {:error, :not_a_regular_file}
      {:error, _reason} = error -> error
    end
  end

  @spec start_manual_file(state(), String.t(), non_neg_integer()) ::
          {:ok, pid(), :existing | :started} | {:error, term()}
  defp start_manual_file(state, path, size) do
    options = state.interaction.options_server
    limit = HugeFile.limit(options)

    if size <= limit do
      opts = [options_server: options] ++ MingaEditor.State.Session.swap_opts(state.session)
      Buffer.stage_existing_file(path, state.extension_surfaces.events_registry, opts)
    else
      {:error, {:file_too_large, size, limit}}
    end
  end

  @spec reject_manual_file(state(), pid(), :existing | :started) :: state()
  defp reject_manual_file(state, _buffer, :existing), do: state

  defp reject_manual_file(state, buffer, :started) do
    case Buffer.close_if_clean(buffer) do
      {:ok, _path} ->
        state

      :already_closed ->
        state

      {:error, _reason} ->
        retained = retain_unplaced_file(state, buffer)
        publish_manual_file(retained, buffer, live_buffer_path(buffer), :started)
        retained
    end
  end

  @spec publish_manual_file(state(), pid(), String.t() | nil, :existing | :started) :: :ok
  defp publish_manual_file(state, buffer, path, :started) when is_binary(path) do
    Buffer.publish_file_opened(
      buffer,
      path,
      :caller_managed,
      state.extension_surfaces.events_registry
    )
  end

  defp publish_manual_file(_state, _buffer, _path, _acquisition), do: :ok

  # A confirmed open of a local file leaves the conversation for an ordinary file pane.
  # Previews, scratch buffers and remote files keep their existing destination.
  @spec present_from_conversation(state(), BufferMetadata.t(), conversation_cursor()) ::
          {:ok, state()} | :not_from_conversation
  defp present_from_conversation(state, metadata, cursor \\ :saved_cursor)

  defp present_from_conversation(
         state,
         %BufferMetadata{context: :open, path: path, buffer_pid: buffer},
         cursor
       )
       when is_binary(path) do
    if conversation_in_front?(state) and local_file_buffer?(buffer) do
      case focus_conversation_file(state, buffer, cursor) do
        {:ok, _opened} = result -> result
        {:error, _reason} -> :not_from_conversation
      end
    else
      :not_from_conversation
    end
  end

  defp present_from_conversation(_state, _metadata, _cursor), do: :not_from_conversation

  @spec local_file_buffer?(pid()) :: boolean()
  defp local_file_buffer?(buffer) do
    Buffer.file_identities(buffer) != []
  catch
    :exit, _reason -> false
  end

  # The editor monitors every buffer it shows or keeps, so this is where a buffer Minga opened for its edits becomes
  # yours: no lease closes it from now on (ADR-0012, decision 8).
  @spec record_monitor(state(), pid()) :: state()
  defp record_monitor(%EditorState{} = state, pid) do
    if BufferLifecycle.monitored?(state.buffer_lifecycle, pid) do
      state
    else
      # A buffer that stopped first reaches the editor as this monitor's DOWN; a busy one still takes the request later.
      _claimed = Buffer.opened_by_you(pid)
      EditorState.record_buffer_monitor(state, pid, Process.monitor(pid))
    end
  end

  @spec release_buffer_monitor(state(), pid()) :: state()
  defp release_buffer_monitor(%EditorState{} = state, buffer_pid) do
    case Map.get(state.buffer_lifecycle.buffer_monitors, buffer_pid) do
      ref when is_reference(ref) ->
        Process.demonitor(ref, [:flush])
        state

      nil ->
        state
    end
  end

  @spec open_new_path_buffer(state(), String.t(), term(), keyword()) :: open_or_activate_result()
  defp open_new_path_buffer(state, abs_path, options_server, start_opts) do
    case Commands.start_buffer(abs_path, options_server, start_opts) do
      {:ok, pid} ->
        opened =
          state |> add_buffer(pid) |> MessageLog.record_file("Opened", Buffer.file_path(pid))

        {:ok, opened, pid, :opened}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec activate_path_buffer(state(), pid(), :buffer | :tab) :: open_or_activate_result()
  # A tab behind the one in front that shows the buffer is brought forward. Otherwise the buffer shows in the focused
  # window of the editor; the tab in front can name the buffer as its active one from an older snapshot, so it is never
  # trusted to show it already.
  defp activate_path_buffer(state, pid, :tab) do
    {state, tab} = ShellWorkflow.resolve_tab_by_buffer(state, pid)
    active = Runtime.active_tab(state.shell_runtime)

    case tab do
      %Tab{id: tab_id} when tab != active ->
        {:ok, TabWorkflow.switch(state, tab_id), pid, :switched_tab}

      _ ->
        {:ok, add_buffer(state, pid, context: :open), pid, :opened_tab}
    end
  end

  defp activate_path_buffer(state, pid, :buffer) do
    buffers = Buffers.switch_to_pid(state.workspace.buffers, pid)
    {:ok, MingaEditor.BufferActivation.activate(state, buffers), pid, :activated}
  end

  @spec validate_open_or_activate_options(list()) ::
          {:ok, [open_or_activate_option()]} | {:error, term()}
  defp validate_open_or_activate_options(opts) do
    if Keyword.keyword?(opts) do
      do_validate_open_or_activate_options(opts)
    else
      {:error, {:invalid_options, :not_a_keyword_list}}
    end
  end

  @spec do_validate_open_or_activate_options(keyword()) ::
          {:ok, [open_or_activate_option()]} | {:error, term()}
  defp do_validate_open_or_activate_options(opts) do
    with :ok <- validate_open_or_activate_keys(opts),
         :ok <- validate_open_or_activate_values(opts) do
      {:ok, opts}
    end
  end

  @spec validate_open_or_activate_keys(keyword()) :: :ok | {:error, term()}
  defp validate_open_or_activate_keys(opts) do
    case Keyword.keys(opts) -- [:existing_target, :options_server, :start_opts] do
      [] -> :ok
      [key | _] -> {:error, {:invalid_option, key}}
    end
  end

  @spec validate_open_or_activate_values(keyword()) :: :ok | {:error, term()}
  defp validate_open_or_activate_values(opts) do
    cond do
      Keyword.get(opts, :existing_target, :buffer) not in [:buffer, :tab] ->
        {:error, {:invalid_option, :existing_target}}

      not valid_options_server?(Keyword.get(opts, :options_server, nil)) ->
        {:error, {:invalid_option, :options_server}}

      not Keyword.keyword?(Keyword.get(opts, :start_opts, [])) ->
        {:error, {:invalid_option, :start_opts}}

      true ->
        :ok
    end
  end

  @spec valid_options_server?(GenServer.server() | nil | term()) :: boolean()
  defp valid_options_server?(nil), do: true
  defp valid_options_server?(server) when is_pid(server) or is_atom(server), do: true
  defp valid_options_server?({:global, _name}), do: true
  defp valid_options_server?({:via, module, _name}) when is_atom(module), do: true
  defp valid_options_server?(_server), do: false

  @spec prepare_buffer_metadata(
          state(),
          pid(),
          MingaEditor.Shell.buffer_add_context()
        ) :: {BufferMetadata.t(), FileIdentities.source() | nil}
  defp prepare_buffer_metadata(%EditorState{} = state, buffer_pid, context) do
    {path, label, identity} = prepare_buffer_identity(state, buffer_pid)

    file_ref =
      case identity do
        {:local, %{path: normalized_path}} ->
          BufferFileIdentity.file_ref(
            buffer_pid,
            normalized_path,
            state.workspace.file_tree.project_root,
            label
          )

        _named_or_unavailable ->
          FileRef.from_buffer(buffer_pid, label)
      end

    {BufferMetadata.new(buffer_pid, context, label, path, file_ref), identity}
  end

  @spec prepare_buffer_identity(state(), pid()) ::
          {String.t() | nil, String.t(), FileIdentities.source() | nil}
  defp prepare_buffer_identity(state, buffer_pid) do
    path = Buffer.file_path(buffer_pid)
    label = live_buffer_label(buffer_pid, path)

    identity =
      if is_binary(path) and local_storage?(buffer_pid) do
        root = SessionState.project_root(state.workspace)
        {:local, local_file_identity(buffer_pid, path, root)}
      else
        {:named, label, path}
      end

    {path, label, identity}
  catch
    :exit, _reason -> {nil, "[dead]", nil}
  end

  @spec local_file_identity(pid(), String.t(), String.t() | nil) :: FileIdentities.local_file()
  defp local_file_identity(buffer_pid, path, root) do
    path = if root, do: Path.expand(path, root), else: Path.expand(path)

    key =
      case Buffer.file_identities(buffer_pid) do
        [registered] -> registered
        _unregistered -> Buffer.file_identity(path)
      end

    basename = Path.basename(path)

    # Align directory aliases with the physical project root without following
    # the final component: it is the spelling the user opened.
    visit =
      if key == path,
        do: path,
        else: Path.join(Buffer.file_identity(Path.dirname(path)), basename)

    root_paths = if root, do: {root, Buffer.file_identity(root)}
    %{key: key, path: path, visit: visit, basename: basename, root_paths: root_paths}
  end

  @spec local_storage?(pid()) :: boolean()
  defp local_storage?(buffer_pid) do
    node(buffer_pid) == node() and Buffer.storage(buffer_pid) == :local
  end

  @spec live_buffer_path(pid()) :: String.t() | nil
  defp live_buffer_path(buffer_pid) do
    Buffer.file_path(buffer_pid)
  catch
    :exit, _reason -> nil
  end

  @spec live_buffer_label(pid(), String.t() | nil) :: String.t()
  defp live_buffer_label(buffer_pid, path) do
    case Buffer.buffer_name(buffer_pid) do
      name when is_binary(name) -> name
      _missing when is_binary(path) -> Path.basename(path)
      _missing -> "[no file]"
    end
  end

  @spec file_ref_for_path(state(), String.t()) :: FileRef.t()
  defp file_ref_for_path(state, path) when is_binary(path) do
    case state.workspace.file_tree.project_root do
      root when is_binary(root) ->
        case FileRef.from_path(root, path) do
          {:ok, file_ref} -> file_ref
          {:error, :outside_project} -> FileRef.from_file_path(path)
        end

      nil ->
        FileRef.from_file_path(path)
    end
  end

  @spec log_buffer_shell_transition(state(), state(), BufferMetadata.t()) :: :ok
  defp log_buffer_shell_transition(previous, current, %BufferMetadata{} = metadata) do
    previous_id = active_tab_id(previous)
    current_id = active_tab_id(current)

    Minga.Log.debug(:editor, fn ->
      "[tab] buffer_added label=#{metadata.label} path=#{inspect(metadata.path)} " <>
        "context=#{metadata.context} tab=#{inspect(previous_id)}->#{inspect(current_id)}"
    end)
  end

  @spec active_tab_id(state()) :: Tab.id() | nil
  defp active_tab_id(%EditorState{} = state) do
    case Runtime.active_tab(state.shell_runtime) do
      %Tab{id: id} -> id
      nil -> nil
    end
  end

  # With no active tab (the project home), every file tab is inactive and holds its buffers in its snapshot.
  @spec inactive_file_tab_buffer_pids(state(), Tab.id() | nil) :: [pid()]
  defp inactive_file_tab_buffer_pids(
         %{shell_runtime: %{state: %{tab_bar: %TabBar{tabs: tabs}}}},
         active_tab_id
       ) do
    Enum.flat_map(tabs, fn
      %Tab{id: ^active_tab_id} -> []
      %Tab{kind: :file, context: context} -> TabContext.buffer_pids(context)
      _tab -> []
    end)
  end

  defp inactive_file_tab_buffer_pids(_state, _active_tab_id), do: []

  @spec active_buffer_matches_file_ref?(state(), FileRef.t()) :: boolean()
  defp active_buffer_matches_file_ref?(
         %{workspace: %{buffers: %{active: active}}},
         %FileRef{} = file_ref
       )
       when is_pid(active) do
    case buffer_file_ref(active) do
      %FileRef{} = active_ref -> FileRef.equal?(active_ref, file_ref)
      nil -> false
    end
  end

  defp active_buffer_matches_file_ref?(_state, _file_ref), do: false

  @spec buffer_path_matches?(pid(), String.t()) :: boolean()
  defp buffer_path_matches?(pid, path) do
    Buffer.file_identities(pid) != [] and Buffer.file_path(pid) == path
  catch
    :exit, _reason -> false
  end

  @spec buffer_file_ref(pid()) :: FileRef.t() | nil
  defp buffer_file_ref(pid) when is_pid(pid) do
    if Buffer.file_identities(pid) != [] do
      case Buffer.file_path(pid) do
        path when is_binary(path) -> FileRef.from_file_path(path)
        _ -> nil
      end
    end
  catch
    :exit, _ -> nil
  end
end
