defmodule MingaEditor.Handlers.EventDispatcher do
  @moduledoc """
  Routes `{:minga_event, event, payload}` messages to the owning workflow.

  The editor's `handle_info` delegates here only to choose an origin family.
  Tool and file workflows interpret their own focused actions; this module
  neither defines an action union nor forwards actions between families.
  Inline event branches already return final editor state.
  """

  alias Minga.Distribution.Events.NodeConnectedEvent
  alias Minga.Distribution.Events.NodeDisconnectedEvent
  alias Minga.Events
  alias Minga.FileWatcher.ReadyEvent
  alias Minga.LSP.DocumentSyncedEvent
  alias Minga.LSP.SyncServer
  alias Minga.Mode.ExtensionConfirmState
  alias MingaAgent.InferenceRoute.StatusChangedEvent
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaEditor.Agent.SessionEventWorkflow
  alias MingaEditor.Agent.SubagentPeekSession
  alias MingaEditor.Agent.UIState
  alias MingaEditor.FileWatcherHelpers
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.Handlers.ToolHandler
  alias MingaEditor.MessageLog
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Renderer
  alias MingaEditor.SemanticTokenSync
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Remote
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.UI.Picker.AgentModelSource
  alias MingaEditor.UI.Face
  alias MingaEditor.UI.Theme.Loader, as: ThemeLoader
  alias MingaAgent.Session, as: AgentSession
  alias MingaAgent.SessionManager
  alias MingaAgent.Subagent

  @tool_events [
    :tool_install_started,
    :tool_install_progress,
    :tool_install_complete,
    :tool_install_failed,
    :tool_uninstall_complete,
    :tool_update_check_complete,
    :tool_missing
  ]

  @file_events [
    :git_status_changed,
    :buffer_saved,
    :buffer_path_changed,
    :buffer_changed,
    :file_written,
    :project_rebuilt,
    :project_rebuild_failed
  ]

  @spec dispatch(EditorState.t(), atom(), term(), term()) :: EditorState.t()
  def dispatch(state, event, _payload, msg) when event in @tool_events,
    do: ToolHandler.dispatch(state, msg)

  def dispatch(state, event, _payload, msg) when event in @file_events,
    do: FileEventHandler.dispatch(state, msg)

  def dispatch(state, :buffer_syntax_changed, %Events.BufferSyntaxEvent{}, msg),
    do: MingaEditor.Handlers.HighlightHandler.dispatch(state, msg)

  def dispatch(state, :buffer_conceals_changed, %Events.BufferConcealsChangedEvent{}, msg),
    do: MingaEditor.Handlers.HighlightHandler.dispatch(state, msg)

  def dispatch(state, :file_watcher_ready, %ReadyEvent{watcher: watcher}, _msg),
    do: FileWatcherHelpers.restore_authority(state, watcher)

  def dispatch(state, :buffer_opened, %Events.BufferEvent{path: path}, _msg),
    do: FileWatcherHelpers.watch_opened_path(state, path)

  def dispatch(state, :buffer_closed, %Events.BufferClosedEvent{path: path}, _msg),
    do: FileWatcherHelpers.unwatch_closed_path(state, path)

  def dispatch(
        state,
        :buffer_filetype_changed,
        %Events.BufferFiletypeChangedEvent{buffer: buffer},
        _msg
      ) do
    next = MingaEditor.refresh_gui_leader_menu(state, buffer)

    if next.appearance.gui_menu_source == state.appearance.gui_menu_source,
      do: state,
      else: MingaEditor.schedule_render(next, 16)
  end

  # The buffer is still exiting. Its `:DOWN` arrives next and retires it; recovery starts there.
  def dispatch(state, :buffer_crashed, %Events.BufferCrashedEvent{} = crash, _msg),
    do: EditorState.record_buffer_crash(state, crash)

  def dispatch(
        state,
        :lsp_status_changed,
        %Events.LspStatusEvent{} = event,
        _msg
      ) do
    # A fresh crash needs a new offer even if the previous restart failed for the same reason.
    case apply_lsp_status(state, event) do
      new_lsp when new_lsp == state.lsp and event.status != :crashed ->
        state

      new_lsp ->
        %{state | lsp: new_lsp}
        |> Notifications.report_lsp_status(event)
        |> MingaEditor.schedule_render(16)
    end
  end

  # A language server's copy of a buffer's document advanced: its semantic tokens can be requested for that text.
  # Dropped tokens need a frame; a request does not.
  def dispatch(state, :lsp_document_synced, %DocumentSyncedEvent{} = event, _msg) do
    next = SemanticTokenSync.document_synced(state, event)

    if next.lsp.semantic_token_revisions == state.lsp.semantic_token_revisions,
      do: next,
      else: MingaEditor.schedule_render(next, 16)
  end

  def dispatch(
        state,
        :diagnostics_updated,
        %Events.DiagnosticsUpdatedEvent{uri: uri},
        msg
      ) do
    :ok = MingaEditor.apply_diagnostic_decorations(state, uri)

    state
    |> FileEventHandler.dispatch(msg)
    |> MingaEditor.schedule_render(16)
  end

  def dispatch(state, :log_message, %Events.LogMessageEvent{stored_by: pid}, _msg)
      when pid == self(),
      do: state

  def dispatch(
        state,
        :log_message,
        %Events.LogMessageEvent{} = event,
        _msg
      ) do
    state
    |> MessageLog.append_to_store(event.text, event.level, event.occurred_at, event.subsystem)
    |> MingaEditor.schedule_render(16)
  end

  # The modeline reads route usage from this record; re-render only when it changed. An open
  # /model chooser lists its rows again, off the Editor, and renders when they land.
  def dispatch(state, :inference_route_status_changed, %StatusChangedEvent{} = event, _msg) do
    next =
      state
      |> EditorState.record_inference_route_status(event)
      |> AgentModelSource.route_status_changed()

    if next.agent_connection.route_usage == state.agent_connection.route_usage,
      do: next,
      else: MingaEditor.schedule_render(next, 16)
  end

  def dispatch(
        state,
        :command_done,
        %Events.CommandDoneEvent{name: "*test*", exit_code: exit_code},
        _msg
      ) do
    state
    |> Notifications.update_test_notification(exit_code)
    |> Renderer.render_or_async()
  end

  def dispatch(state, :command_done, _payload, _msg), do: state

  def dispatch(
        state,
        :option_changed,
        %Events.OptionChangedEvent{
          source: source,
          name: :cursor_animate,
          value: enabled
        },
        _msg
      )
      when is_boolean(enabled) do
    # cursor_animate rides in-frame as the CursorAnimation semantic model (#2119),
    # so a re-render delivers the new value (no out-of-band push).
    if option_source_matches?(source, state.interaction.options_server) do
      Renderer.render_or_async(state)
    else
      state
    end
  end

  def dispatch(
        state,
        :option_changed,
        %Events.OptionChangedEvent{source: source, name: name, value: value},
        _msg
      ) do
    if option_source_matches?(source, state.interaction.options_server) and
         Protocol.GUI.settings_option?(name) do
      # The config_state semantic model is emitted in-frame (#2119): rebuild the
      # cached settings snapshot, apply the runtime change, then re-render so the
      # next frame transaction carries the updated config_state (and theme/font).
      state
      |> MingaEditor.apply_runtime_config_option(name, value)
      |> MingaEditor.refresh_gui_config_state()
      |> Renderer.render_or_async()
    else
      state
    end
  end

  def dispatch(
        state,
        :face_overrides_changed,
        %Events.FaceOverridesChangedEvent{buffer: buf_pid, overrides: overrides},
        _msg
      ) do
    # Pre-compute the merged face registry so the render pipeline reads from
    # editor state with zero GenServer calls back into the buffer.
    registry =
      if overrides == %{} do
        nil
      else
        highlight = Map.get(state.parser.highlighting.highlights, buf_pid)

        if highlight do
          Face.Registry.with_overrides(highlight.face_registry, overrides)
        else
          state.appearance.theme
          |> Face.Registry.from_theme()
          |> Face.Registry.with_overrides(overrides)
        end
      end

    %{
      state
      | parser: MingaEditor.State.Parser.reconcile_face_overrides(state.parser, buf_pid, registry)
    }
  end

  def dispatch(
        state,
        :node_connected,
        %NodeConnectedEvent{} = event,
        _msg
      ) do
    handle_node_connected(state, event)
  end

  def dispatch(
        state,
        :node_disconnected,
        %NodeDisconnectedEvent{} = event,
        _msg
      ) do
    handle_node_disconnected(state, event)
  end

  def dispatch(state, :foreground_subagent_changed, %{manager: manager} = child, _msg) do
    if GenServer.whereis(state.agent_connection.session_manager) == manager do
      state |> SubagentPeekSession.child_changed(child) |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  def dispatch(state, :foreground_subagent_disposed, %{manager: manager} = child, _msg) do
    if GenServer.whereis(state.agent_connection.session_manager) == manager do
      state |> SubagentPeekSession.child_disposed(child) |> MingaEditor.schedule_render(16)
    else
      state
    end
  end

  def dispatch(
        state,
        :background_subagent_started,
        %Subagent.Handle{} = handle,
        _msg
      ) do
    case subscribe_to_session(state, handle.pid) do
      :ok ->
        conversation =
          handle.session_id
          |> Conversation.new(UIState.new())
          |> Conversation.attach(handle.pid)

        state
        |> Conversations.open(conversation)
        |> MingaEditor.Agent.TaskWorkflow.follow_subagent(handle)
        |> MingaEditor.schedule_render(16)

      {:error, reason} ->
        Minga.Log.warning(
          :agent,
          "[Agent] Ignored background sub-agent #{handle.session_id} (#{inspect(handle.pid)}): #{inspect(reason)}"
        )

        state
    end
  end

  def dispatch(
        state,
        :agent_session_restarted,
        %SessionManager.SessionRestartedEvent{} = event,
        _msg
      ) do
    case handle_agent_session_restarted(state, event) do
      {:ok, state} ->
        state
        |> MingaEditor.Agent.TaskWorkflow.restarted(event.old_pid, event.new_pid)
        |> MingaEditor.schedule_render(16)

      {:stale, state} ->
        state
    end
  end

  def dispatch(
        state,
        :agent_session_stopped,
        %SessionManager.SessionStoppedEvent{session_id: id, pid: pid, reason: reason},
        _msg
      ) do
    if reason in [:normal, :shutdown] do
      Minga.Log.info(:agent, "[Agent] Session #{inspect(pid)} stopped")
    else
      Minga.Log.error(
        :agent,
        "[Agent] Session #{inspect(pid)} crashed: #{inspect(reason, pretty: true, limit: 500)}"
      )
    end

    state
    |> MingaEditor.Agent.TaskWorkflow.stopped(pid)
    |> MingaEditor.Agent.Arrival.retire(pid)
    |> end_conversation(id, pid, reason)
    |> MingaEditor.Agent.SubagentPeekWorkflow.resume_in_workspace()
  end

  def dispatch(state, :load_user_themes, _payload, _msg) do
    {themes, errors} = ThemeLoader.load_all()

    case MingaEditor.UI.Theme.register_user_themes(themes) do
      :ok ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(:editor, "Theme registration failed: #{inspect(reason)}")
    end

    for %{path: path, error: error} <- errors do
      Minga.Log.warning(:editor, "Theme load error: #{path}: #{error}")
    end

    state
  end

  def dispatch(
        state,
        :extension_updates_available,
        %Minga.Extension.UpdatesAvailableEvent{updates: updates},
        _msg
      ) do
    ms = %ExtensionConfirmState{updates: updates}

    %{
      state
      | workspace:
          MingaEditor.Session.State.transition_mode(state.workspace, :extension_confirm, ms)
    }
  end

  def dispatch(state, _event, _payload, _msg), do: state

  @doc "Resolves a Session event's exact registry owner once."
  @spec conversation_event_owner(EditorState.t(), pid()) ::
          :active_agent | :background | :unreachable | {:conversation, String.t()}
  def conversation_event_owner(state, session) do
    id = Conversations.id_for_session(state, session)

    case Conversations.fetch(state, id) do
      {:ok, %Conversation{remote_session: %{connection_status: status}}}
      when status != :connected ->
        :unreachable

      {:ok, %Conversation{id: id}} when id == state.last_conversation ->
        :active_agent

      {:ok, %Conversation{id: id}} ->
        {:conversation, id}

      :error ->
        :background
    end
  end

  @doc "Projects connection and display status for a conversation not currently presented."
  @spec background_conversation_event(EditorState.t(), String.t(), term()) :: EditorState.t()
  def background_conversation_event(
        state,
        id,
        {:connection_changed,
         %ConnectionSnapshot{target: %{session_id: id, session: pid}} = connection}
      ) do
    Conversations.update(state, id, fn
      %Conversation{session: ^pid, ui: ui} = entry ->
        Conversation.set_ui(entry, UIState.project_connection(ui, connection))

      replaced ->
        replaced
    end)
  end

  def background_conversation_event(state, id, {:display_status_changed, status}),
    do: Conversations.update(state, id, &Conversation.set_status(&1, status))

  def background_conversation_event(state, id, {:status_changed, status}) do
    Conversations.update(state, id, fn %Conversation{ui: ui} = entry ->
      activity = MingaEditor.Agent.Activity.apply_status(ui.activity, status)
      Conversation.set_ui(entry, UIState.replace_activity(ui, activity))
    end)
  end

  def background_conversation_event(state, _id, _event), do: state

  @spec end_conversation(EditorState.t(), String.t(), pid(), term()) :: EditorState.t()
  defp end_conversation(state, id, pid, reason) do
    case Conversations.fetch(state, id) do
      {:ok,
       %Conversation{
         session: ^pid,
         remote_session: %RemoteSession{} = remote,
         remote_driver: driver
       }}
      when reason == :noconnection or
             (is_tuple(reason) and elem(reason, 0) in [:noconnection, :nodedown]) ->
        if driver, do: MingaEditor.Remote.SessionClient.Attachment.retire(driver)
        disconnected = RemoteSession.set_connection_status(remote, :disconnected)

        state
        |> Conversations.update(id, fn entry ->
          entry
          |> Conversation.set_remote_driver(nil)
          |> Conversation.set_remote_session(disconnected)
        end)
        |> SessionEventWorkflow.session_unreachable(pid, :unavailable)

      {:ok, %Conversation{session: ^pid, ui: ui, remote_driver: driver}} ->
        if driver, do: MingaEditor.Remote.SessionClient.Attachment.retire(driver)

        finish_conversation(state, id, pid, ui, reason)

      :error ->
        MingaEditor.Commands.BufferManagement.handle_agent_session_down(state, pid, reason)

      _detached ->
        state
    end
  end

  @spec finish_conversation(EditorState.t(), String.t(), pid(), UIState.t(), term()) ::
          EditorState.t()
  defp finish_conversation(state, id, pid, ui, reason) do
    {status, lifecycle} =
      case reason do
        reason when reason in [:normal, :shutdown] -> {:idle, :unavailable}
        {:shutdown, _} -> {:idle, :unavailable}
        _ -> {:error, {:failed, MingaEditor.Agent.StartFailure.session_crashed(pid)}}
      end

    ui = UIState.restore_chat(ui, lifecycle)
    state = Conversations.ended(state, id, status)

    if state.last_conversation == id do
      state
      |> Workflow.install_agent_spinner_stop()
      |> Workflow.install_agent_cache_reset()
      |> Workflow.install_agent_ui(ui)
      |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
    else
      Conversations.put_ui(state, id, ui)
    end
  end

  @spec handle_agent_session_restarted(
          EditorState.t(),
          SessionManager.SessionRestartedEvent.t()
        ) :: {:ok, EditorState.t()} | {:stale, EditorState.t()}
  defp handle_agent_session_restarted(state, %SessionManager.SessionRestartedEvent{} = event) do
    case Conversations.fetch(state, event.session_id) do
      {:ok, %Conversation{session: old, remote_session: nil}} when old == event.old_pid ->
        restart_conversation(state, event)

      {:ok, _replaced_or_remote} ->
        log_stale_agent_session_restart(event, :unowned_old_pid)
        {:stale, state}

      :error ->
        restart_extension_session(state, event)
    end
  end

  @spec restart_extension_session(EditorState.t(), SessionManager.SessionRestartedEvent.t()) ::
          {:ok, EditorState.t()} | {:stale, EditorState.t()}
  defp restart_extension_session(state, event) do
    case MingaEditor.Commands.BufferManagement.prepare_agent_session_restart(state, event.old_pid) do
      {:owned, normalized} -> subscribe_extension_restart(normalized, event)
      {:stale, normalized} -> {:stale, normalized}
    end
  end

  @spec subscribe_extension_restart(EditorState.t(), SessionManager.SessionRestartedEvent.t()) ::
          {:ok, EditorState.t()} | {:stale, EditorState.t()}
  defp subscribe_extension_restart(state, %{new_pid: new_pid} = event) do
    with {:ok, ^new_pid} <-
           safe_session_lookup(state.agent_connection.session_manager, event.session_id),
         :ok <- subscribe_to_restarted_session(state, event) do
      {:ok,
       MingaEditor.Commands.BufferManagement.handle_agent_session_restarted(
         state,
         event.session_id,
         event.old_pid,
         new_pid,
         event.reason
       )}
    else
      _unavailable -> {:stale, state}
    end
  end

  @spec restart_conversation(EditorState.t(), SessionManager.SessionRestartedEvent.t()) ::
          {:ok, EditorState.t()} | {:stale, EditorState.t()}
  defp restart_conversation(state, %{session_id: id, old_pid: old, new_pid: new} = event) do
    with {:ok, ^new} <- safe_session_lookup(state.agent_connection.session_manager, id),
         :ok <- subscribe_to_restarted_session(state, event) do
      state =
        state
        |> Conversations.update(id, &Conversation.refresh_session_pid(&1, old, new))
        |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
        |> MingaEditor.Agent.DraftWorkflow.reconcile_restarted_queue(id, old, new)

      if state.last_conversation == id,
        do: {:ok, MingaEditor.Agent.Arrival.start(state, id, new)},
        else: {:ok, state}
    else
      :stale ->
        {:stale, state}

      outcome ->
        log_stale_agent_session_restart(event, outcome)
        {:stale, state}
    end
  end

  @spec safe_session_lookup(GenServer.server(), String.t()) :: {:ok, pid()} | {:error, term()}
  defp safe_session_lookup(manager, session_id) do
    SessionManager.get_session(manager, session_id)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec subscribe_to_restarted_session(EditorState.t(), SessionManager.SessionRestartedEvent.t()) ::
          :ok | :stale
  defp subscribe_to_restarted_session(state, %SessionManager.SessionRestartedEvent{} = event) do
    case subscribe_to_session(state, event.new_pid) do
      :ok ->
        :ok

      {:error, reason} ->
        log_stale_agent_session_restart(event, {:subscribe_failed, reason})
        :stale
    end
  end

  # Subscribes to a local session through the agent stream coalescer (#2289) so
  # token deltas are batched before reaching the Editor mailbox. Falls back to a
  # direct Editor subscription if the coalescer is not running (e.g. headless
  # boot races); correctness is unaffected, only mailbox pressure.
  @spec subscribe_to_session(EditorState.t(), pid()) :: :ok | {:error, term()}
  defp subscribe_to_session(state, pid) do
    subscribe_through_ingest(state.agent_connection.agent_ingest, pid)
  catch
    :exit, reason -> {:error, reason}
  end

  @spec subscribe_through_ingest(pid() | nil, pid()) :: :ok | {:error, term()}
  defp subscribe_through_ingest(ingest, pid) when is_pid(ingest) do
    MingaEditor.Agent.Ingest.subscribe_session(ingest, pid, questions?: true)
  end

  defp subscribe_through_ingest(_ingest, pid) do
    # minga:allow-blocking — Editor, only when Ingest is down during a session restart
    AgentSession.subscribe(pid, self(), questions?: true)
  end

  @spec log_stale_agent_session_restart(SessionManager.SessionRestartedEvent.t(), term()) :: :ok
  defp log_stale_agent_session_restart(%SessionManager.SessionRestartedEvent{} = event, reason) do
    Minga.Log.warning(
      :agent,
      "[Agent] Ignored restart for session #{event.session_id} (#{inspect(event.old_pid)} -> #{inspect(event.new_pid)}) after #{inspect(event.reason)}: #{inspect(reason)}"
    )

    :ok
  end

  # ── Private helpers ──────────────────────────────────────────────────────────

  @spec apply_lsp_status(EditorState.t(), Events.LspStatusEvent.t()) :: LSPState.t()
  defp apply_lsp_status(
         state,
         %Events.LspStatusEvent{
           name: name,
           status: :ready,
           uri: "file://" <> _ = uri,
           reconciliation_ref: nil
         } = event
       ) do
    if LSPState.failed_server?(state.lsp, {name, uri}) do
      ref = make_ref()
      SyncServer.reconcile_recovery({name, SyncServer.uri_to_path(uri)}, ref)
      LSPState.begin_reconciliation(state.lsp, {name, uri}, ref)
    else
      LSPState.update_server_status(state.lsp, event)
    end
  end

  defp apply_lsp_status(state, event), do: LSPState.update_server_status(state.lsp, event)

  @spec option_source_matches?(GenServer.server(), GenServer.server()) :: boolean()
  defp option_source_matches?(source, server) when source == server, do: true

  defp option_source_matches?(source, server) when is_atom(source) and is_pid(server),
    do: Process.whereis(source) == server

  defp option_source_matches?(source, server) when is_pid(source) and is_atom(server),
    do: Process.whereis(server) == source

  defp option_source_matches?(_source, _server), do: false

  # ── Remote / distribution helpers ────────────────────────────────────────────

  @spec handle_node_connected(EditorState.t(), NodeConnectedEvent.t()) :: EditorState.t()
  defp handle_node_connected(state, %{server_name: server_name, node: remote_node}) do
    sessions = discover_remote_sessions(remote_node, server_name)

    state =
      %{
        state
        | remote:
            (fn remote ->
               remote
               |> Remote.put_sessions(server_name, sessions)
               |> Remote.put_server_status(server_name, :connected)
             end).(state.remote)
      }

    state = reconnect_remote_conversations(state, server_name)

    count = Enum.count(sessions)
    status = remote_connected_status(server_name, count)
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, status)
  end

  @spec handle_node_disconnected(EditorState.t(), NodeDisconnectedEvent.t()) :: EditorState.t()
  defp handle_node_disconnected(state, %{server_name: server_name, node: node}) do
    state =
      state
      |> MingaEditor.Shell.Workflow.ensure_available()
      |> MingaEditor.Agent.TaskWorkflow.node_disconnected(node)

    {remote, retired} = Remote.disconnect_attaches(state.remote, server_name)

    for {_server, _id, _session, endpoint} <- retired,
        do: MingaEditor.Remote.SessionClient.Attachment.retire(endpoint)

    state = %{state | remote: Remote.put_server_status(remote, server_name, :disconnected)}

    state = disconnect_remote_conversations(state, server_name)

    if active_remote_server?(state, server_name) do
      state
      |> project_active_remote_unavailable()
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_spinner_stop()
      |> then(fn state ->
        MingaEditor.Shell.Traditional.Workflow.install_agent_state(
          state,
          (&AgentState.set_error(&1, "[#{server_name}] disconnected, reconnecting...")).(
            MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
          )
        )
      end)
      |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        "[#{server_name}] disconnected, reconnecting..."
      )
    else
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "[#{server_name}] disconnected, reconnecting..."
      )
    end
  end

  @spec reconnect_remote_conversations(EditorState.t(), String.t()) :: EditorState.t()
  defp reconnect_remote_conversations(state, server) do
    Enum.reduce(state.conversations, state, fn
      {_id,
       %Conversation{
         remote_session:
           %RemoteSession{server_name: ^server, connection_status: :disconnected} = remote
       }},
      acc ->
        MingaEditor.Agent.ConversationRestore.refresh(acc, remote)

      _other, acc ->
        acc
    end)
  end

  @spec disconnect_remote_conversations(EditorState.t(), String.t()) :: EditorState.t()
  defp disconnect_remote_conversations(state, server) do
    Enum.reduce(state.conversations, state, fn
      {id,
       %Conversation{
         remote_driver: driver,
         remote_session:
           %RemoteSession{server_name: ^server, connection_status: :connected} = remote
       }},
      acc ->
        if driver, do: MingaEditor.Remote.SessionClient.Attachment.retire(driver)
        disconnected = RemoteSession.set_connection_status(remote, :disconnected)

        Conversations.update(acc, id, fn entry ->
          entry
          |> Conversation.set_remote_driver(nil)
          |> Conversation.set_remote_session(disconnected)
          |> Conversation.set_ui(UIState.restore_chat(entry.ui, :unavailable))
        end)

      _other, acc ->
        acc
    end)
  end

  @spec project_active_remote_unavailable(EditorState.t()) :: EditorState.t()
  defp project_active_remote_unavailable(state) do
    session = MingaEditor.State.Conversations.session(state)
    SessionEventWorkflow.session_unreachable(state, session, :unavailable)
  end

  @spec discover_remote_sessions(node(), String.t()) :: [Remote.remote_session_entry()]
  defp discover_remote_sessions(remote_node, server_name) do
    case SessionClient.list_sessions(remote_node) do
      {:ok, sessions} ->
        Enum.map(sessions, fn %{session_id: session_id, pid: pid, details: details} ->
          {session_id, pid, details}
        end)

      {:error, reason} ->
        Minga.Log.warning(
          :distribution,
          "Failed to discover sessions on #{server_name}: #{inspect(reason)}"
        )

        []
    end
  end

  @spec remote_connected_status(String.t(), non_neg_integer()) :: String.t()
  defp remote_connected_status(server_name, 0),
    do: "Connected to #{server_name} (no active sessions)"

  defp remote_connected_status(server_name, count),
    do: "Connected to #{server_name} (#{count} active sessions)"

  @spec active_remote_server?(EditorState.t(), String.t()) :: boolean()
  defp active_remote_server?(%EditorState{last_conversation: id} = state, server)
       when is_binary(id) do
    match?(
      {:ok, %Conversation{remote_session: %RemoteSession{server_name: ^server}}},
      Conversations.fetch(state, id)
    )
  end

  defp active_remote_server?(%EditorState{}, _server), do: false
end
