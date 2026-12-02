defmodule MingaEditor.State do
  @moduledoc """
  Immutable root value for the single Editor GenServer.

  The root stores exactly 17 owner values. Leaf transitions belong to those
  owners. This module retains only pure transitions whose invariant atomically
  spans at least two top-level owners; process, registry, persistence, logging,
  rendering, and service work belongs to focused workflows around these
  transitions.
  """

  alias MingaEditor.FeatureState
  alias MingaEditor.Renderer.ReceiptProjection
  alias MingaEditor.Renderer.RenderReceipt
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Entry
  alias MingaEditor.Shell.Identity, as: ShellIdentity
  alias MingaEditor.Shell.Runtime, as: ShellRuntime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Appearance
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.Git, as: GitState
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.LSP, as: LSPState
  alias MingaEditor.State.Operation
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.Parser, as: ParserState
  alias MingaEditor.State.Pins
  alias MingaEditor.State.Remote
  alias MingaEditor.State.Render, as: RenderState
  alias MingaEditor.State.RenderCorrelation
  alias MingaEditor.State.Session, as: EditorSessionState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Theme

  @typedoc "Line number display style."
  @type line_number_style :: :hybrid | :absolute | :relative | :none

  @typedoc "A document highlight range from the LSP server."
  @type document_highlight :: Minga.LSP.DocumentHighlight.t()

  @typedoc "Transient Cmd/Ctrl-hover go-to-definition link range, or nil."
  @type cmd_hover_link :: SessionState.cmd_hover_link()

  @typedoc "Re-export of `Minga.Keymap.server/0` for editor-state callers."
  @type keymap_server :: Minga.Keymap.server()

  @typedoc "Re-export of `Minga.Config.Options.server/0` for editor-state callers."
  @type options_server :: Minga.Config.Options.server()

  @typedoc "Event bus registry used by this editor instance."
  @type events_registry :: Minga.Events.registry()

  @type backend :: FrontendState.backend()
  @type rendering_policy :: FrontendState.rendering_policy()
  @type shell_state :: MingaEditor.Shell.shell_state()

  @typedoc "Focused result from a pure buffer-registration transition."
  @type buffer_registration_result :: :already_registered | {:monitor, pid()}

  @typedoc "Focused result from a pure tab-switch transition."
  @type tab_switch_result :: :unchanged | {:switched, Tab.t()}

  @type render_receipt_result ::
          :applied | {:stale, RenderCorrelation.freshness_reason() | :shell_identity}

  @enforce_keys [:workspace]
  defstruct workspace: nil,
            shell_runtime: ShellRuntime.new(ShellRuntime.default_entry(), %ShellState{}),
            frontend: %FrontendState{},
            render: %RenderState{},
            parser: %ParserState{},
            agent_connection: %AgentConnection{},
            interaction: %Interaction{},
            extension_surfaces: %ExtensionSurfaces{},
            buffer_lifecycle: %BufferLifecycle{},
            git: %GitState{},
            session: %EditorSessionState{},
            effect_scheduler: nil,
            feedback: %Feedback{},
            lsp: %LSPState{},
            remote: %Remote{},
            appearance: %Appearance{},
            pins: %Pins{root: nil}

  @type t :: %__MODULE__{
          workspace: SessionState.t(),
          shell_runtime: ShellRuntime.t(),
          frontend: FrontendState.t(),
          render: RenderState.t(),
          parser: ParserState.t(),
          agent_connection: AgentConnection.t(),
          interaction: Interaction.t(),
          extension_surfaces: ExtensionSurfaces.t(),
          buffer_lifecycle: BufferLifecycle.t(),
          git: GitState.t(),
          session: EditorSessionState.t(),
          effect_scheduler: GenServer.server() | nil,
          feedback: Feedback.t(),
          lsp: LSPState.t(),
          remote: Remote.t(),
          appearance: Appearance.t(),
          pins: Pins.t()
        }

  @doc """
  The pinned files of the project the editor works in.

  Pins belong to a project root. After a project switch, the previous project's pins are not this project's, so this returns no pins until `MingaEditor.PinWorkflow.ensure_loaded/1` installs the new project's own.
  """
  @spec pins(t()) :: Pins.t()
  def pins(%__MODULE__{pins: pins, workspace: workspace}),
    do: Pins.for_project(pins, SessionState.project_root(workspace), [])

  @doc "Installs the project's pinned files, after a pin or unpin or when a project's saved pins are read."
  @spec put_pins(t(), Pins.t()) :: t()
  def put_pins(%__MODULE__{} = state, %Pins{} = pins), do: %{state | pins: pins}

  @doc "Installs the OTP correlation collection for in-file Keep requests."
  @spec put_keep_requests(t(), :gen_server.request_id_collection() | nil) :: t()
  def put_keep_requests(%__MODULE__{} = state, requests),
    do: %{state | interaction: Interaction.put_keep_requests(state.interaction, requests)}

  @doc "Installs the shared quickfix list in this editor."
  @spec put_quickfix(t(), MingaEditor.Quickfix.t()) :: t()
  def put_quickfix(%__MODULE__{} = state, list),
    do: %{state | interaction: Interaction.put_quickfix(state.interaction, list)}

  @doc "Drops one feature source across the live workspace, tab snapshots, and shell stash."
  @spec drop_feature_state_source(t(), [Entry.t()], FeatureState.source()) :: t()
  def drop_feature_state_source(%__MODULE__{} = state, entries, source) when is_list(entries) do
    workspace = SessionState.drop_feature_state_source(state.workspace, source)
    runtime = ShellRuntime.drop_feature_state_source(state.shell_runtime, entries, source)
    %{state | workspace: workspace, shell_runtime: runtime}
  end

  @doc "Drops extension feature state across the live workspace, tab snapshots, and shell stash."
  @spec drop_extension_feature_state_sources(t(), [Entry.t()]) :: t()
  def drop_extension_feature_state_sources(%__MODULE__{} = state, entries)
      when is_list(entries) do
    workspace = SessionState.drop_extension_feature_state_sources(state.workspace)
    runtime = ShellRuntime.drop_extension_feature_state_sources(state.shell_runtime, entries)
    %{state | workspace: workspace, shell_runtime: runtime}
  end

  @doc "Atomically selects a theme and recolors parser-owned highlights."
  @spec apply_theme(t(), Theme.t()) :: t()
  def apply_theme(%__MODULE__{} = state, %Theme{} = theme) do
    appearance = Appearance.select_theme(state.appearance, theme)
    highlighting = MingaEditor.State.Highlighting.retheme_all(state.parser.highlighting, theme)
    parser = ParserState.accept_highlighting(state.parser, highlighting)
    %{state | appearance: appearance, parser: parser}
  end

  @doc "Accepts the next state of a correlated native application-quit transition."
  @spec accept_application_quit_transition(t(), EditorSessionState.t()) :: t()
  def accept_application_quit_transition(
        %__MODULE__{} = state,
        %EditorSessionState{} = session
      ),
      do: %{state | session: session}

  @doc "Accepts the next state of a correlated native file-dialog transition."
  @spec accept_file_dialog_transition(t(), FrontendState.t()) :: t()
  def accept_file_dialog_transition(%__MODULE__{} = state, %FrontendState{} = frontend),
    do: %{state | frontend: frontend}

  @doc "Records the private receipt for an attached remote question driver."
  @spec remember_remote_question_receipt(t(), pid(), binary()) :: t()
  def remember_remote_question_receipt(%__MODULE__{} = state, session, receipt) do
    connection =
      AgentConnection.remember_question_receipt(state.agent_connection, session, receipt)

    %{state | agent_connection: connection}
  end

  @doc "Retires the private receipt when the remote question driver disconnects."
  @spec retire_remote_question_receipt(t(), pid()) :: t()
  def retire_remote_question_receipt(%__MODULE__{} = state, session) do
    connection = AgentConnection.forget_question_receipt(state.agent_connection, session)
    %{state | agent_connection: connection}
  end

  @doc "Installs the Editor-owned local Agent arrival correlation."
  @spec install_agent_arrival(t(), MingaEditor.Agent.Arrival.t() | nil) :: t()
  def install_agent_arrival(%__MODULE__{} = state, arrival) do
    %{state | agent_connection: AgentConnection.install_arrival(state.agent_connection, arrival)}
  end

  @doc "Installs the Editor's outstanding transcript read from its active local Session."
  @spec install_agent_transcript_sync(t(), MingaEditor.Agent.TranscriptSync.t() | nil) :: t()
  def install_agent_transcript_sync(%__MODULE__{} = state, sync) do
    %{
      state
      | agent_connection: AgentConnection.install_transcript_sync(state.agent_connection, sync)
    }
  end

  @doc "Installs the child reader without altering its parent Agent connection."
  @spec install_subagent_peek_session(t(), MingaEditor.Agent.SubagentPeekSession.t() | nil) :: t()
  def install_subagent_peek_session(%__MODULE__{} = state, peek) do
    %{
      state
      | agent_connection: AgentConnection.install_peek_session(state.agent_connection, peek)
    }
  end

  @doc "Installs independent child drafts and the child composer's focus."
  @spec install_subagent_peek_composer(t(), MingaEditor.Agent.SubagentPeekComposer.t()) :: t()
  def install_subagent_peek_composer(%__MODULE__{} = state, composer) do
    %{
      state
      | agent_connection: AgentConnection.install_peek_composer(state.agent_connection, composer)
    }
  end

  @doc "Keeps the Editor-owned local Session start request."
  @spec track_agent_session_start(t(), MingaEditor.Agent.SessionStart.t()) :: t()
  def track_agent_session_start(%__MODULE__{} = state, start) do
    %{
      state
      | agent_connection: AgentConnection.track_session_start(state.agent_connection, start)
    }
  end

  @doc "Forgets a finished local Session start request."
  @spec finish_agent_session_start(t(), reference()) :: t()
  def finish_agent_session_start(%__MODULE__{} = state, token) do
    %{
      state
      | agent_connection: AgentConnection.finish_session_start(state.agent_connection, token)
    }
  end

  @doc "Keeps the Editor-owned follow-up request to a newly started Session."
  @spec track_agent_session_follow_up(t(), MingaEditor.Agent.SessionFollowUp.t()) :: t()
  def track_agent_session_follow_up(%__MODULE__{} = state, follow_up) do
    connection = AgentConnection.track_session_follow_up(state.agent_connection, follow_up)
    %{state | agent_connection: connection}
  end

  @doc "Forgets a settled follow-up request."
  @spec finish_agent_session_follow_up(t(), reference()) :: t()
  def finish_agent_session_follow_up(%__MODULE__{} = state, token) do
    connection = AgentConnection.finish_session_follow_up(state.agent_connection, token)
    %{state | agent_connection: connection}
  end

  @doc "Keeps a composer send or a stop the Editor sent to a Session and has not seen answered."
  @spec track_agent_turn_request(t(), MingaEditor.Agent.TurnRequest.t()) :: t()
  def track_agent_turn_request(%__MODULE__{} = state, request) do
    connection = AgentConnection.track_turn_request(state.agent_connection, request)
    %{state | agent_connection: connection}
  end

  @doc "Forgets an answered send or stop."
  @spec finish_agent_turn_request(t(), reference()) :: t()
  def finish_agent_turn_request(%__MODULE__{} = state, token) do
    connection = AgentConnection.finish_turn_request(state.agent_connection, token)
    %{state | agent_connection: connection}
  end

  @doc "Records a contributed model route's reported status from its change event."
  @spec record_inference_route_status(t(), MingaAgent.InferenceRoute.StatusChangedEvent.t()) ::
          t()
  def record_inference_route_status(%__MODULE__{} = state, event) do
    connection = AgentConnection.record_route_status(state.agent_connection, event)
    %{state | agent_connection: connection}
  end

  @doc "Applies one session event to the task it belongs to, at wall-clock time `now`."
  @spec observe_agent_task_event(t(), pid(), term(), integer()) :: t()
  def observe_agent_task_event(%__MODULE__{} = state, session, event, now) do
    connection = AgentConnection.observe_task_event(state.agent_connection, session, event, now)
    %{state | agent_connection: connection}
  end

  @doc "Follows a session as a task. Options as `MingaEditor.Agent.Tasks.follow/4`."
  @spec follow_agent_task(t(), pid(), integer(), keyword()) :: t()
  def follow_agent_task(%__MODULE__{} = state, session, now, opts) do
    connection = AgentConnection.follow_task(state.agent_connection, session, now, opts)
    %{state | agent_connection: connection}
  end

  @doc "Shows a task the drawer started before its session binds; returns the row's sequence number too."
  @spec start_agent_task(t(), reference(), String.t(), integer()) :: {t(), non_neg_integer()}
  def start_agent_task(%__MODULE__{} = state, id, title, now) do
    {connection, seq} = AgentConnection.start_task(state.agent_connection, id, title, now)
    {%{state | agent_connection: connection}, seq}
  end

  @doc "Turns a starting task into the task of the session that bound for it."
  @spec bind_agent_task(t(), reference(), pid(), integer()) :: t()
  def bind_agent_task(%__MODULE__{} = state, id, session, now) do
    connection = AgentConnection.bind_task(state.agent_connection, id, session, now)
    %{state | agent_connection: connection}
  end

  @doc "Shows that a starting task's session could not start."
  @spec fail_agent_task_start(t(), reference(), String.t()) :: t()
  def fail_agent_task_start(%__MODULE__{} = state, id, message) do
    connection = AgentConnection.fail_task_start(state.agent_connection, id, message)
    %{state | agent_connection: connection}
  end

  @doc "Carries a task over to the session that replaced its crashed one."
  @spec replace_agent_task_session(t(), pid(), pid(), integer()) :: t()
  def replace_agent_task_session(%__MODULE__{} = state, old, new, now) do
    connection = AgentConnection.replace_task_session(state.agent_connection, old, new, now)
    %{state | agent_connection: connection}
  end

  @doc "Stops following every task on a node that disconnected."
  @spec forget_agent_node_tasks(t(), node()) :: t()
  def forget_agent_node_tasks(%__MODULE__{} = state, node) do
    connection = AgentConnection.forget_node_tasks(state.agent_connection, node)
    %{state | agent_connection: connection}
  end

  @doc "Stops following a session that ended."
  @spec forget_agent_task(t(), pid()) :: t()
  def forget_agent_task(%__MODULE__{} = state, session) do
    connection = AgentConnection.forget_task(state.agent_connection, session)
    %{state | agent_connection: connection}
  end

  @doc "Clears a task's approval once its session accepted an answer or said none is pending."
  @spec resolve_agent_task_approval(t(), pid(), MingaAgent.ToolApproval.Target.t()) :: t()
  def resolve_agent_task_approval(%__MODULE__{} = state, session, target) do
    connection = AgentConnection.resolve_task_approval(state.agent_connection, session, target)
    %{state | agent_connection: connection}
  end

  @doc "Records the \"needs you\" alert just posted for a task."
  @spec post_agent_task_alert(t(), pid(), <<_::128>>) :: t()
  def post_agent_task_alert(%__MODULE__{} = state, session, id) do
    %{
      state
      | agent_connection: AgentConnection.post_task_alert(state.agent_connection, session, id)
    }
  end

  @doc "Records that a task's posted alert was withdrawn."
  @spec withdraw_agent_task_alert(t(), pid()) :: t()
  def withdraw_agent_task_alert(%__MODULE__{} = state, session) do
    %{
      state
      | agent_connection: AgentConnection.withdraw_task_alert(state.agent_connection, session)
    }
  end

  @doc "Commits an extension snapshot transition unless semantic Editor state superseded it."
  @spec accept_extension_event_result(t(), t(), t()) :: {:ok, t()} | :stale
  def accept_extension_event_result(
        %__MODULE__{} = current,
        %__MODULE__{} = base,
        %__MODULE__{} = candidate
      ) do
    if current == %{base | render: current.render} do
      {:ok, %{candidate | render: current.render}}
    else
      :stale
    end
  end

  @doc "Routes subsequent keys to the input scope owned by the focused surface."
  @spec focus_keymap_scope(t(), Minga.Keymap.Scope.scope_name()) :: t()
  def focus_keymap_scope(%__MODULE__{} = state, scope) do
    %{state | workspace: SessionState.set_keymap_scope(state.workspace, scope)}
  end

  @doc "Atomically integrates a synchronous focused renderer receipt."
  @spec integrate_synchronous_renderer_receipt(t(), RenderReceipt.t()) :: t()
  def integrate_synchronous_renderer_receipt(%__MODULE__{} = state, %RenderReceipt{} = receipt) do
    correlation =
      RenderCorrelation.accept_synchronous_receipt(
        state.render.render_correlation,
        receipt.intent_revision,
        receipt.frame_seq
      )

    commit_renderer_receipt(state, receipt, correlation)
  end

  @doc "Atomically integrates a fresh asynchronous receipt or returns its stale reason."
  @spec integrate_renderer_receipt(t(), RenderReceipt.t()) :: {t(), render_receipt_result()}
  def integrate_renderer_receipt(%__MODULE__{} = state, %RenderReceipt{} = receipt) do
    case RenderCorrelation.classify_receipt(
           state.render.render_correlation,
           receipt.intent_revision,
           receipt.frame_seq
         ) do
      {:stale, reason} ->
        {state, {:stale, reason}}

      {:fresh, revision} ->
        integrate_fresh_renderer_receipt(state, RenderReceipt.correlate(receipt, revision))
    end
  end

  @doc "Advances the semantic render revision and installs it through the Render owner."
  @spec submit_render_intent(t()) :: {t(), pos_integer()}
  def submit_render_intent(%__MODULE__{} = state) do
    {correlation, revision} = RenderCorrelation.submit(state.render.render_correlation)
    render = RenderState.accept_correlation(state.render, correlation)
    {%{state | render: render}, revision}
  end

  @doc "Transfers one queued keyframe request to the renderer boundary."
  @spec take_keyframe_request(t()) :: {boolean(), t()}
  def take_keyframe_request(%__MODULE__{} = state) do
    {keyframe?, correlation} =
      RenderCorrelation.take_keyframe_request(state.render.render_correlation)

    render = RenderState.accept_correlation(state.render, correlation)
    {keyframe?, %{state | render: render}}
  end

  @doc "Accepts frontend dimensions and capabilities, then resets render observations."
  @spec accept_frontend_ready(
          t(),
          MingaEditor.Viewport.t(),
          MingaEditor.Frontend.Capabilities.t()
        ) :: t()
  def accept_frontend_ready(
        %__MODULE__{} = state,
        %MingaEditor.Viewport{} = viewport,
        %MingaEditor.Frontend.Capabilities{} = capabilities
      ) do
    frontend =
      state.frontend
      |> FrontendState.resize_terminal(viewport)
      |> FrontendState.accept_capabilities(capabilities)
      |> FrontendState.clear_native_presentation()
      |> FrontendState.clear_connection_reports()
      |> FrontendState.clear_picker_rows()
      |> FrontendState.clear_file_dialog()

    state = reset_frontend_render_state(%{state | frontend: frontend})
    render = RenderState.invalidate_layout(state.render)
    %{state | render: render}
  end

  @doc """
  Records whether the frontend is in the foreground, and says whether that changed what the editor knew.

  The second element is the new status when it differs from the old one, so the caller can tell other parts of Minga exactly once.
  """
  @spec report_frontend_foreground(t(), :foreground | :background) ::
          {t(), :foreground | :background | :unchanged}
  def report_frontend_foreground(%__MODULE__{} = state, status) do
    if FrontendState.foreground(state.frontend) == status do
      {state, :unchanged}
    else
      {%{state | frontend: FrontendState.report_foreground(state.frontend, status)}, status}
    end
  end

  @doc "Replaces the terminal frontend's report of its host terminal's features."
  @spec accept_terminal_report(t(), MingaEditor.Frontend.TerminalReport.t()) :: t()
  def accept_terminal_report(%__MODULE__{} = state, report),
    do: %{state | frontend: FrontendState.accept_terminal_report(state.frontend, report)}

  @doc "Records how many result rows the frontend's picker list shows."
  @spec report_picker_rows(t(), pos_integer()) :: t()
  def report_picker_rows(%__MODULE__{} = state, rows),
    do: %{state | frontend: FrontendState.report_picker_rows(state.frontend, rows)}

  @doc "Returns how many rows one picker page moves, from the frontend's last report."
  @spec picker_page_rows(t()) :: pos_integer()
  def picker_page_rows(%__MODULE__{frontend: frontend}),
    do: FrontendState.picker_page_rows(frontend)

  @doc "Accepts frontend dimensions and invalidates layout observations."
  @spec resize_frontend(t(), MingaEditor.Viewport.t()) :: t()
  def resize_frontend(%__MODULE__{} = state, %MingaEditor.Viewport{} = viewport) do
    frontend = FrontendState.resize_terminal(state.frontend, viewport)
    render = RenderState.invalidate_layout(state.render)
    %{state | frontend: frontend, render: render}
  end

  @doc "Clears render observations after frontend state loss."
  @spec reset_frontend_render_state(t()) :: t()
  def reset_frontend_render_state(%__MODULE__{} = state) do
    correlation = RenderCorrelation.frontend_ready(state.render.render_correlation)
    render = RenderState.accept_correlation(state.render, correlation)
    %{state | render: render}
  end

  @doc "Ensures the per-editor message stream has an identity before it is offered."
  @spec ensure_message_stream(t()) :: t()
  def ensure_message_stream(%__MODULE__{} = state),
    do: %{state | render: RenderState.ensure_message_stream(state.render)}

  @doc "Purely adds or activates a buffer across workspace and lifecycle owners."
  @spec register_buffer(t(), pid(), MingaEditor.Shell.buffer_add_context()) ::
          {t(), buffer_registration_result()}
  def register_buffer(%__MODULE__{workspace: %{buffers: buffers}} = state, pid, context)
      when is_pid(pid) and context in [:open, :preview] do
    already_registered? = pid in buffers.list

    buffers =
      if already_registered? do
        Buffers.switch_to(buffers, Enum.find_index(buffers.list, &(&1 == pid)))
      else
        Buffers.add(buffers, pid)
      end

    workspace =
      state.workspace
      |> SessionState.set_buffers(buffers)
      |> SessionState.activate_buffer(buffers)

    {_consumed_context, lifecycle} =
      BufferLifecycle.consume_buffer_context(state.buffer_lifecycle)

    state = %{state | workspace: workspace, buffer_lifecycle: lifecycle}
    result = if already_registered?, do: :already_registered, else: {:monitor, pid}
    {state, result}
  end

  @doc """
  Takes a pending picker preview: returns whether the next buffer selection was only a preview, and clears it.

  The buffer picker on the project home uses it so that moving through the list never switches tabs; only a confirmed selection does.
  """
  @spec take_preview(t()) :: {boolean(), t()}
  def take_preview(%__MODULE__{} = state) do
    {context, lifecycle} = BufferLifecycle.consume_buffer_context(state.buffer_lifecycle)
    {context == :preview, %{state | buffer_lifecycle: lifecycle}}
  end

  @doc "Purely installs a workflow-calculated buffer shell transition into the root."
  @spec install_buffer_shell_transition(t(), ShellRuntime.t(), SessionState.t()) :: t()
  def install_buffer_shell_transition(
        %__MODULE__{} = state,
        %ShellRuntime{} = runtime,
        %SessionState{} = workspace
      ) do
    %{state | workspace: workspace, shell_runtime: runtime}
  end

  @doc "Keeps a buffer in the Editor inventory even when no tab owns it."
  @spec retain_unplaced_file(t(), pid()) :: t()
  def retain_unplaced_file(%__MODULE__{} = state, pid) when is_pid(pid),
    do: %{state | buffer_lifecycle: BufferLifecycle.retain_file(state.buffer_lifecycle, pid)}

  @doc "Correlates a buffer's DOWN notification with the monitor established by the editor."
  @spec record_buffer_monitor(t(), pid(), reference()) :: t()
  def record_buffer_monitor(%__MODULE__{} = state, pid, ref) do
    lifecycle = BufferLifecycle.record_monitor(state.buffer_lifecycle, pid, ref)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Installs the prepared display identity of a registered buffer."
  @spec record_buffer_identity(t(), pid(), BufferLifecycle.FileIdentities.source() | nil) :: t()
  def record_buffer_identity(%__MODULE__{} = state, pid, source) do
    lifecycle = BufferLifecycle.record_file_identity(state.buffer_lifecycle, pid, source)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Forgets identities unowned by the live workspace, surviving tabs, or Editor retention."
  @spec prune_buffer_identities(t()) :: t()
  def prune_buffer_identities(%__MODULE__{workspace: workspace} = state) do
    open_pids =
      [workspace.buffers.active, workspace.buffers.help | workspace.buffers.list]
      |> Enum.reduce(state.buffer_lifecycle.retained_files, fn
        pid, open when is_pid(pid) -> MapSet.put(open, pid)
        _missing, open -> open
      end)

    open_pids =
      Enum.reduce(workspace.windows.map, open_pids, fn
        {_id, %{content: {:buffer, pid}}}, open -> MapSet.put(open, pid)
        _non_buffer, open -> open
      end)

    open_pids =
      case traditional_tab_bar(state.shell_runtime) do
        %TabBar{} = tabs -> Enum.reduce(TabBar.buffer_pids(tabs), open_pids, &MapSet.put(&2, &1))
        nil -> open_pids
      end

    lifecycle = BufferLifecycle.retain_file_identities(state.buffer_lifecycle, open_pids)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Records the crash a monitored buffer announced before it exited."
  @spec record_buffer_crash(t(), Minga.Events.BufferCrashedEvent.t()) :: t()
  def record_buffer_crash(%__MODULE__{} = state, %Minga.Events.BufferCrashedEvent{} = crash),
    do: %{state | buffer_lifecycle: BufferLifecycle.record_crash(state.buffer_lifecycle, crash)}

  @doc "Takes the crash a dead buffer announced, or `nil` when it stopped without one."
  @spec take_buffer_crash(t(), pid()) :: {BufferLifecycle.crash() | nil, t()}
  def take_buffer_crash(%__MODULE__{} = state, pid) when is_pid(pid) do
    {crash, lifecycle} = BufferLifecycle.take_crash(state.buffer_lifecycle, pid)
    {crash, %{state | buffer_lifecycle: lifecycle}}
  end

  @doc "Remembers that crash recovery reopened this buffer."
  @spec mark_buffer_crash_recovered(t(), pid()) :: t()
  def mark_buffer_crash_recovered(%__MODULE__{} = state, pid) when is_pid(pid) do
    lifecycle = BufferLifecycle.mark_crash_recovered(state.buffer_lifecycle, pid)
    %{state | buffer_lifecycle: lifecycle}
  end

  @doc "Removes a retired buffer across every root owner that retains its identity."
  @spec remove_buffer(t(), pid()) :: t()
  def remove_buffer(%__MODULE__{} = state, pid) when is_pid(pid) do
    parser = ParserState.retire_buffer(state.parser, pid)
    lifecycle = BufferLifecycle.retire_monitor(state.buffer_lifecycle, pid)

    workspace =
      state.workspace
      |> SessionState.retire_buffer(pid)
      |> SessionState.retire_agent_prompt_buffer(pid)
      |> SessionState.retire_keep_input(pid)

    runtime = ShellRuntime.retire_buffer(state.shell_runtime, pid)
    git = GitState.retire_buffer(state.git, pid)
    remote = Remote.retire_buffer(state.remote, pid)
    lsp = LSPState.retire_buffer(state.lsp, pid)

    %{
      state
      | parser: parser,
        buffer_lifecycle: lifecycle,
        workspace: workspace,
        shell_runtime: runtime,
        git: git,
        lsp: lsp,
        remote: remote
    }
  end

  @doc "Enters the zero-buffer launchpad and retires every departing file tab operation."
  @spec enter_empty_state(t()) :: t()
  def enter_empty_state(%__MODULE__{} = state) do
    state = retire_file_tab_operations(state)
    runtime = remove_file_tabs(state.shell_runtime)

    workspace = SessionState.enter_empty_state(state.workspace, home_opts(state))

    %{state | shell_runtime: runtime, workspace: workspace}
    |> prune_buffer_identities()
  end

  @doc "Marks the home's recent projects that have unsaved text waiting, when the home shows (startup recovery)."
  @spec mark_home_waiting(t(), [Minga.Session.waiting_project()]) :: t()
  def mark_home_waiting(
        %__MODULE__{workspace: %{launchpad: %MingaEditor.State.Launchpad{} = home}} = state,
        [_ | _] = waiting
      ) do
    home = MingaEditor.State.Launchpad.mark_waiting(home, waiting)
    %{state | workspace: SessionState.set_launchpad(state.workspace, home)}
  end

  def mark_home_waiting(%__MODULE__{} = state, _waiting), do: state

  @doc """
  Shows the project home: the active tab steps aside with a snapshot of its buffers, windows and splits, and the home is what shows while no tab is active (`SPC p h`, or leaving a task).

  Opening any of the tab's files, or the task's row on the home, switches back to the tab and restores the snapshot. Callers that leave an agent tab stash its agent state first (`MingaEditor.TabWorkflow.leave_to_home/1`).
  """
  @spec show_home(t()) :: t()
  def show_home(%__MODULE__{} = state) do
    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{active_id: current_id} = tab_bar when is_integer(current_id) ->
        state = retire_file_tab_operations(state)
        context = TabContext.snapshot(state.workspace)
        tab_bar = tab_bar |> TabBar.update_context(current_id, context) |> TabBar.step_aside()
        runtime = install_tab_bar(state.shell_runtime, tab_bar)
        workspace = SessionState.enter_home(state.workspace, home_opts(state))
        %{state | shell_runtime: runtime, workspace: workspace}

      _no_active_tab ->
        %{state | workspace: SessionState.enter_home(state.workspace, home_opts(state))}
    end
  end

  @spec home_opts(t()) :: keyword()
  defp home_opts(%__MODULE__{} = state) do
    [project_root: SessionState.project_root(state.workspace)]
  end

  @doc "Restores a tab context and installs synthesized defaults for a brand-new tab."
  @spec restore_tab_context(t(), Tab.context() | Tab.legacy_context()) :: t()
  def restore_tab_context(%__MODULE__{} = state, context) when is_map(context) do
    {context, runtime} = resolve_tab_context(state, context)
    workspace = SessionState.restore_tab_context(state.workspace, context)
    workspace = activate_file_tab_buffer(workspace, runtime)
    workspace = restore_git_status_scope(workspace, runtime)
    %{state | workspace: workspace, shell_runtime: runtime}
  end

  @spec restore_git_status_scope(SessionState.t(), ShellRuntime.t()) :: SessionState.t()
  defp restore_git_status_scope(
         %SessionState{keymap_scope: :git_status} = workspace,
         %ShellRuntime{state: %ShellState{} = shell}
       ) do
    if ShellState.git_status_panel(shell),
      do: workspace,
      else: SessionState.set_keymap_scope(workspace, :editor)
  end

  defp restore_git_status_scope(workspace, _runtime), do: workspace

  @doc "Purely switches tab-owned root values and returns the selected tab."
  @spec switch_tab(t(), Tab.id()) :: {t(), tab_switch_result()}
  def switch_tab(%__MODULE__{} = state, target_id) do
    case traditional_tab_bar(state.shell_runtime) do
      nil ->
        {state, :unchanged}

      %TabBar{active_id: ^target_id} ->
        {state, :unchanged}

      %TabBar{active_id: current_id} = tab_bar ->
        switch_existing_tab(state, tab_bar, current_id, TabBar.get(tab_bar, target_id))
    end
  end

  @doc "Snapshots the active tab and installs a caller-resolved close target without running normal tab-departure transitions."
  @spec stage_tab_close(t(), Tab.t()) :: t()
  def stage_tab_close(%__MODULE__{} = state, %Tab{id: target_id} = target) do
    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{active_id: ^target_id} ->
        state

      %TabBar{active_id: current_id} = tab_bar ->
        context = TabContext.snapshot(state.workspace)
        tab_bar = TabBar.snapshot_and_switch(tab_bar, current_id, context, target_id)
        runtime = install_tab_bar(state.shell_runtime, tab_bar)

        state = %{state | shell_runtime: runtime}
        restore_tab_context(state, target.context)

      nil ->
        state
    end
  end

  @doc "Restores a caller-resolved replacement after a close without running normal tab-switch lifecycle effects."
  @spec restore_tab_after_close(t(), Tab.t()) :: t()
  def restore_tab_after_close(%__MODULE__{} = state, %Tab{id: target_id} = target) do
    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{active_id: ^target_id} ->
        restore_tab_context(state, target.context)

      %TabBar{active_id: current_id} = tab_bar ->
        context = TabContext.snapshot(state.workspace)
        tab_bar = TabBar.snapshot_and_switch(tab_bar, current_id, context, target_id)
        runtime = install_tab_bar(state.shell_runtime, tab_bar)
        state = %{state | shell_runtime: runtime}
        restore_tab_context(state, target.context)

      nil ->
        state
    end
  end

  @doc "Retires tab-scoped LSP correlations and their operation feedback atomically."
  @spec retire_lsp_operations_for_tab(t(), Tab.id() | nil) :: t()
  def retire_lsp_operations_for_tab(%__MODULE__{} = state, nil), do: state

  def retire_lsp_operations_for_tab(%__MODULE__{} = state, tab_id) do
    {requests, lsp} = LSPState.take_operation_requests_for_tab(state.lsp, tab_id)

    feedback =
      Enum.reduce(requests, state.feedback, fn request, feedback ->
        {kind, operation_id} = tab_operation_identity(request, tab_id)

        operation_feedback =
          OperationFeedback.finish(
            feedback.operation_feedback,
            operation_id,
            :stale,
            lsp_operation_tab_departure_message(kind)
          )

        Feedback.accept_operation_feedback(feedback, operation_feedback)
      end)

    %{state | lsp: lsp, feedback: feedback}
  end

  @spec tab_operation_identity(LSPState.operation_request(), Tab.id()) ::
          {:references | :rename, Operation.id()}
  defp tab_operation_identity({:operation, kind, operation_id, tab_id}, tab_id),
    do: {kind, operation_id}

  defp tab_operation_identity(
         {:workspace_operation, kind, operation_id, tab_id, _context},
         tab_id
       ),
       do: {kind, operation_id}

  @spec integrate_fresh_renderer_receipt(t(), RenderReceipt.t()) ::
          {t(), render_receipt_result()}
  defp integrate_fresh_renderer_receipt(state, receipt) do
    if renderer_receipt_shell_current?(state, receipt) do
      correlation =
        RenderCorrelation.accept_receipt(
          state.render.render_correlation,
          receipt.intent_revision,
          receipt.frame_seq
        )

      {commit_renderer_receipt(state, receipt, correlation), :applied}
    else
      {state, {:stale, :shell_identity}}
    end
  end

  @spec commit_renderer_receipt(t(), RenderReceipt.t(), RenderCorrelation.t()) :: t()
  defp commit_renderer_receipt(state, receipt, correlation) do
    {workspace, runtime, render} =
      ReceiptProjection.project(
        state.workspace,
        state.shell_runtime,
        state.render,
        receipt,
        correlation
      )

    %{state | workspace: workspace, shell_runtime: runtime, render: render}
  end

  @spec renderer_receipt_shell_current?(t(), RenderReceipt.t()) :: boolean()
  defp renderer_receipt_shell_current?(%__MODULE__{} = state, %RenderReceipt{} = receipt) do
    case receipt.shell_identity do
      %ShellIdentity{} = identity ->
        receipt.shell_id == ShellRuntime.id(state.shell_runtime) and
          ShellRuntime.matches_identity?(state.shell_runtime, identity)

      _missing_or_invalid ->
        false
    end
  end

  @spec switch_existing_tab(t(), TabBar.t(), Tab.id() | nil, Tab.t() | nil) ::
          {t(), tab_switch_result()}
  defp switch_existing_tab(%__MODULE__{} = state, _tab_bar, _current_id, nil),
    do: {state, :unchanged}

  defp switch_existing_tab(%__MODULE__{} = state, tab_bar, current_id, %Tab{} = target) do
    state = retire_lsp_operations_for_tab(state, current_id)
    context = TabContext.snapshot(state.workspace)

    tab_bar =
      tab_bar
      |> TabBar.snapshot_and_switch(current_id, context, target.id)
      |> TabBar.clear_attention(target.id)

    runtime = install_tab_bar(state.shell_runtime, tab_bar)
    state = %{state | shell_runtime: runtime}
    state = restore_tab_context(state, target.context)
    render = RenderState.invalidate_layout(state.render)
    {%{state | render: render}, {:switched, target}}
  end

  @spec resolve_tab_context(t(), Tab.context() | Tab.legacy_context()) ::
          {Tab.context(), ShellRuntime.t()}
  defp resolve_tab_context(%__MODULE__{} = state, context) do
    if TabContext.empty?(context) do
      synthesized = new_tab_context(state)
      {synthesized, install_active_tab_context(state.shell_runtime, synthesized)}
    else
      {TabContext.from_map(context), state.shell_runtime}
    end
  end

  @spec new_tab_context(t()) :: Tab.context()
  defp new_tab_context(%__MODULE__{} = state) do
    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{} = tab_bar ->
        case TabBar.active(tab_bar) do
          %Tab{kind: :agent} ->
            TabContext.new_agent(
              state.frontend.terminal_viewport,
              state.workspace.file_tree.project_root
            )

          _file_or_missing ->
            TabContext.new_file(state.workspace, state.frontend.terminal_viewport)
        end

      nil ->
        TabContext.new_file(state.workspace, state.frontend.terminal_viewport)
    end
  end

  @spec install_active_tab_context(ShellRuntime.t(), Tab.context()) :: ShellRuntime.t()
  defp install_active_tab_context(runtime, context) do
    case traditional_tab_bar(runtime) do
      %TabBar{active_id: active_id} = tab_bar ->
        install_tab_bar(runtime, TabBar.update_context(tab_bar, active_id, context))

      nil ->
        runtime
    end
  end

  @spec activate_file_tab_buffer(SessionState.t(), ShellRuntime.t()) :: SessionState.t()
  defp activate_file_tab_buffer(workspace, runtime) do
    case traditional_tab_bar(runtime) do
      %TabBar{} = tab_bar ->
        case TabBar.active(tab_bar) do
          %Tab{kind: :file} -> SessionState.activate_buffer(workspace, workspace.buffers)
          _agent_or_missing -> workspace
        end

      nil ->
        workspace
    end
  end

  @spec retire_file_tab_operations(t()) :: t()
  defp retire_file_tab_operations(%__MODULE__{} = state) do
    case traditional_tab_bar(state.shell_runtime) do
      %TabBar{tabs: tabs} ->
        tabs
        |> Enum.filter(&(&1.kind == :file))
        |> Enum.reduce(state, fn tab, acc -> retire_lsp_operations_for_tab(acc, tab.id) end)

      nil ->
        state
    end
  end

  @spec remove_file_tabs(ShellRuntime.t()) :: ShellRuntime.t()
  defp remove_file_tabs(runtime) do
    case traditional_tab_bar(runtime) do
      %TabBar{} = tab_bar -> install_tab_bar(runtime, TabBar.remove_file_tabs(tab_bar))
      nil -> runtime
    end
  end

  @spec traditional_tab_bar(ShellRuntime.t()) :: TabBar.t() | nil
  defp traditional_tab_bar(%ShellRuntime{state: %ShellState{} = shell_state}) do
    ShellState.tab_bar(shell_state)
  end

  defp traditional_tab_bar(%ShellRuntime{}), do: nil

  @spec install_tab_bar(ShellRuntime.t(), TabBar.t()) :: ShellRuntime.t()
  defp install_tab_bar(%ShellRuntime{} = runtime, %TabBar{} = tab_bar) do
    shell_state = ShellState.install_tab_bar(ShellRuntime.state(runtime), tab_bar)
    ShellRuntime.install_traditional_state(runtime, shell_state)
  end

  @spec lsp_operation_tab_departure_message(:references | :rename) :: String.t()
  defp lsp_operation_tab_departure_message(:references),
    do: "References response ignored after tab switch"

  defp lsp_operation_tab_departure_message(:rename),
    do: "Rename response ignored after tab switch"
end
