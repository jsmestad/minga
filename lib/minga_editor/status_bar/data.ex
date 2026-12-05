defmodule MingaEditor.StatusBar.Data do
  @moduledoc """
  Typed editor snapshot for the global status bar.

  Computed once per frame from editor state and consumed by the semantic emit
  path, which encodes it as the 0x76 (`gui_status_bar`) structured opcode for
  every live frontend.
  """

  alias Minga.Buffer, as: BufferAPI
  alias Minga.Config.ModelineSegments
  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Git
  alias Minga.Git.Repo, as: GitRepo
  alias Minga.LSP.SyncServer
  alias Minga.RenderModel.UI.StatusBar.Agent, as: SemanticStatusAgent
  alias Minga.RenderModel.UI.StatusBar.Cursor, as: StatusCursor
  alias Minga.RenderModel.UI.StatusBar.Data, as: SemanticStatusData
  alias Minga.RenderModel.UI.StatusBar.Diagnostics, as: StatusDiagnostics
  alias Minga.RenderModel.UI.StatusBar.File, as: StatusFile
  alias Minga.RenderModel.UI.StatusBar.Git, as: StatusGit
  alias Minga.RenderModel.UI.StatusBar.Indent, as: StatusIndent
  alias Minga.RenderModel.UI.StatusBar.Language, as: StatusLanguage
  alias Minga.RenderModel.UI.StatusBar.Selection, as: StatusSelection
  alias Minga.Session.ReviewIndex
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.StatusCommand
  alias MingaEditor.Agent.Activity
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.WorkspaceStatus
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Editing
  alias MingaEditor.RenderPipeline.WorkspaceIntent
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Modeline
  alias MingaEditor.Shell.Traditional.Notice
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.BufferLifecycle.FileIdentities
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.RouteUsage
  alias MingaEditor.StatusBar.Data.Agent, as: StatusAgent
  alias MingaEditor.StatusBar.Data.Buffer, as: StatusBuffer
  alias MingaEditor.StatusBar.Data.Common
  alias MingaEditor.UI.Theme

  @typedoc "Git diff summary: {added, modified, deleted} line counts."
  @type git_diff_summary :: {non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil

  @typedoc "Parser availability status."
  @type parser_status :: :available | :unavailable | :restarting

  @typedoc "Indentation display information."
  @type indent_type :: :spaces | :tabs

  @typedoc "Visual selection size display information."
  @type selection_info :: {:chars, non_neg_integer()} | {:lines, pos_integer()} | nil

  @type t :: %__MODULE__{
          common: Common.t(),
          content: StatusBuffer.t() | StatusAgent.t()
        }

  @enforce_keys [:common, :content]
  defstruct @enforce_keys

  @doc """
  Builds the status bar data from the current editor state.

  Inspects the active window's content type and returns the appropriate typed
  content marker. Called once per render frame before the Chrome stage.
  """
  @spec from_state(EditorState.t() | map()) :: t()
  @spec from_state(EditorState.t() | map(), WorkspaceIntent.file_identities() | nil) :: t()
  @spec from_state(
          EditorState.t() | map(),
          WorkspaceIntent.file_identities() | nil,
          Minga.RenderModel.UI.FocusOwner.t() | nil
        ) :: t()
  def from_state(state, file_identities \\ nil, focus_owner \\ nil) do
    focus_owner = focus_owner || derive_focus_owner(state)

    state
    |> from_window(file_identities)
    |> with_tasks_focus(focus_owner)
  end

  @spec derive_focus_owner(EditorState.t() | map()) :: Minga.RenderModel.UI.FocusOwner.t() | nil
  defp derive_focus_owner(%EditorState{} = state), do: MingaEditor.FocusOwner.derive(state)
  defp derive_focus_owner(_state), do: nil

  @spec from_window(EditorState.t() | map(), WorkspaceIntent.file_identities() | nil) :: t()
  defp from_window(state, file_identities) do
    case Map.get(state.workspace.windows.map, state.workspace.windows.active) do
      %{content: {kind, _ref}} when kind in [:agent_chat, :subagent_peek] ->
        build_agent_data(state)

      # Name the project home, not an inventory buffer hidden under it.
      %{content: {:empty, :semantic}} ->
        build_buffer_data(state, nil, file_identities)

      %{content: {:buffer, buffer}} ->
        build_focused_buffer_data(state, buffer, file_identities)

      _other_surface ->
        build_buffer_data(state, state.workspace.buffers.active, %{})
    end
  end

  # Names the focused Tasks drawer while retaining its covered source facts.
  @spec with_tasks_focus(t(), Minga.RenderModel.UI.FocusOwner.t() | nil) :: t()
  defp with_tasks_focus(
         %__MODULE__{common: %Common{status: status} = common, content: content} = data,
         %Minga.RenderModel.UI.FocusOwner{surface: :tasks}
       ) do
    name = Minga.RenderModel.UI.TasksDrawer.buffer_name()

    content =
      case content do
        %StatusAgent{} = agent -> %{agent | queue_focused?: false}
        other -> other
      end

    status = %{status | file: %{status.file | name: name}, dirty?: false}
    %{data | common: %{common | status: status}, content: content}
  end

  defp with_tasks_focus(%__MODULE__{} = data, _focus_owner), do: data

  @doc "Attaches GUI-ready configured modeline segments to status bar data."
  @spec with_modeline_segments(t(), Theme.t()) :: t()
  @spec with_modeline_segments(t(), Theme.t(), ModelineSegments.table()) :: t()
  def with_modeline_segments(status_bar_data, theme, modeline_segments_table \\ ModelineSegments)

  def with_modeline_segments(
        %__MODULE__{common: %Common{status: %SemanticStatusData{} = status} = common} = data,
        theme,
        modeline_segments_table
      ) do
    segments = Modeline.gui_segments(to_modeline_data(data), theme, modeline_segments_table)

    %{data | common: %{common | status: %{status | modeline_segments: segments}}}
  end

  # ── Buffer variant ─────────────────────────────────────────────────────────

  @spec build_buffer_data(
          EditorState.t() | map(),
          pid() | nil,
          WorkspaceIntent.file_identities() | nil
        ) :: t()
  defp build_buffer_data(state, buf, file_identities) do
    filename =
      if buf,
        do: modeline_file_name(state, buf, file_identities),
        else: no_buffer_file_name(state)

    %__MODULE__{
      common: build_common_data(state, buf, filename),
      content: %StatusBuffer{}
    }
  end

  @spec build_focused_buffer_data(
          EditorState.t() | map(),
          pid(),
          WorkspaceIntent.file_identities() | nil
        ) ::
          t()
  defp build_focused_buffer_data(%EditorState{} = state, buffer, file_identities) do
    case TaskReviewWorkflow.modeline_review(state) do
      {%TaskReview{} = review, :review, selection} ->
        # The native board names the reviewed source, while the terminal board names the focused Review buffer.
        data =
          if MingaEditor.Frontend.gui?(state.frontend.capabilities) do
            native_review_data(state, selection, file_identities)
          else
            data = build_buffer_data(state, buffer, file_identities)
            %{data | common: terminal_review_focus(data.common, selection)}
          end

        with_review_context(data, review, :review)

      {%TaskReview{} = review, :source, _selection} ->
        state
        |> build_buffer_data(buffer, file_identities)
        |> with_review_context(review, :source)

      nil ->
        build_buffer_data(state, buffer, file_identities)
    end
  end

  defp build_focused_buffer_data(state, buffer, file_identities),
    do: build_buffer_data(state, buffer, file_identities)

  @spec with_review_context(t(), TaskReview.t(), :review | :source) :: t()
  defp with_review_context(%__MODULE__{common: common} = data, review, focus) do
    %{data | common: %{common | review: {review_status(review), length(review.pending), focus}}}
  end

  @spec native_review_data(
          EditorState.t(),
          TaskReviewWorkflow.source_selection() | nil,
          WorkspaceIntent.file_identities() | nil
        ) ::
          t()
  defp native_review_data(state, {_, source, _, _, ordinal, total}, file_identities) do
    data = build_buffer_data(state, source, file_identities)
    %{data | common: %{data.common | change_position: {ordinal, total}, change_target: nil}}
  end

  defp native_review_data(state, nil, _file_identities) do
    %__MODULE__{common: build_common_data(state, nil, ""), content: %StatusBuffer{}}
  end

  @spec review_status(TaskReview.t()) :: Minga.Design.Tokens.state_id() | nil
  defp review_status(%TaskReview{status: {status, _age}}), do: status
  defp review_status(%TaskReview{}), do: nil

  @spec terminal_review_focus(Common.t(), TaskReviewWorkflow.source_selection() | nil) ::
          Common.t()
  defp terminal_review_focus(%Common{status: status} = common, selection) do
    {branch, summary, degraded?} =
      case selection do
        {_id, buffer, path, _offer, _ordinal, _total} ->
          {branch, summary} = git_modeline_data(buffer)
          {branch, summary, git_degraded?(path)}

        nil ->
          {nil, nil, false}
      end

    status = %{
      status
      | file: %StatusFile{name: TaskReviewWorkflow.buffer_name(), filetype: :text},
        dirty?: false,
        git: %StatusGit{branch: branch, diff_summary: summary}
    }

    %{common | status: status, git_degraded: degraded?}
  end

  @spec build_common_data(EditorState.t() | map(), pid() | nil, String.t()) :: Common.t()
  defp build_common_data(state, buf, file_name) do
    {{line, col}, change_position, change_target} = review_cursor(state, buf)
    line_count = if buf, do: BufferAPI.line_count(buf), else: 1
    dirty? = buf != nil and BufferAPI.dirty?(buf)
    filetype = if buf, do: buffer_filetype(buf), else: :text
    file_path = if buf, do: buffer_file_path(buf), else: nil

    {git_branch, git_diff_summary} = git_modeline_data(buf)
    git_degraded? = git_degraded?(file_path)
    diagnostic_counts = diagnostic_modeline_data_from_path(file_path)
    {minga_path, minga_here?} = minga_file(state, buf)

    mode = Minga.Editing.mode(state)
    mode_state = Editing.mode_state(state)
    {indent_type, indent_size} = indent_info(state, buf, filetype)
    selection_info = selection_info(mode, mode_state, buf, {line, col})

    agent = agent_state(state)
    agent_status = agent_session_status(state)
    background = background_subagent_summary(state)

    %Common{
      status: %SemanticStatusData{
        mode: mode,
        safe_mode?: Minga.SafeMode.active?(),
        dirty?: dirty?,
        cursor: %StatusCursor{line: line, col: col, line_count: line_count},
        diagnostics: %StatusDiagnostics{
          counts: diagnostic_counts || {0, 0, 0, 0}
        },
        language: %StatusLanguage{
          lsp_status: state.lsp.status,
          parser_status: parser_status(state)
        },
        git: %StatusGit{branch: git_branch, diff_summary: git_diff_summary},
        file: %StatusFile{name: file_name, filetype: filetype},
        message: nil,
        recording: Minga.Editing.macro_recording_status(state),
        indent: %StatusIndent{type: indent_type, size: indent_size},
        selection: selection_model(selection_info),
        agent: %SemanticStatusAgent{
          agent_status: agent_status,
          background_count: background.count,
          background_label: background.label,
          active_tool_name: agent.runtime.active_tool_name
        },
        pending_keys: pending_keys(state, mode, mode_state)
      },
      raw_diagnostic_counts: diagnostic_counts,
      mode_state: mode_state,
      buf_index: state.workspace.buffers.active_index + 1,
      buf_count: Enum.count(state.workspace.buffers.list),
      notice: notice_message(state),
      notice_actions: notice_actions(state),
      selected_operation: OperationFeedback.selected(state.feedback.operation_feedback),
      agent_status_command: agent_status_command_content(state, agent),
      # Colors follow the status the modeline shows, which comes from the active
      # workspace, not only from the live cache.
      agent_theme_colors: if(agent_status, do: Theme.agent_theme(theme(state)), else: nil),
      git_degraded: git_degraded?,
      merge_conflict_count: merge_conflict_count(buf),
      plan_limit: plan_limit(state),
      needs_you_count: needs_you_count(state, agent_status),
      unreviewed_count: unreviewed_count(state),
      minga_progress: minga_progress(state),
      minga_file: minga_path,
      minga_here?: minga_here?,
      change_position: change_position,
      change_target: change_target,
      failed_language_servers: failed_language_servers(state),
      config_problem: config_problem(state),
      keymap_server: keymap_server(state),
      key_hints?: key_hints?(state)
    }
  end

  @spec review_cursor(EditorState.t() | map(), pid() | nil) ::
          {Minga.Buffer.Position.t(), Minga.Buffer.ReviewPosition.rank() | nil,
           Minga.RenderModel.UI.StatusBar.Segment.review_target() | nil}
  defp review_cursor(_state, nil), do: {{0, 0}, nil, nil}

  defp review_cursor(state, buffer) do
    case Map.get(state.workspace.windows.map, state.workspace.windows.active) do
      %{id: window, content: {:buffer, ^buffer}} ->
        case BufferAPI.cursor_with_review_position(buffer) do
          {cursor, nil} ->
            {cursor, nil, nil}

          {cursor, {rank, version, revision, point}} ->
            {cursor, rank, {:next_minga_change, window, buffer, version, revision, point}}
        end

      _other ->
        {BufferAPI.cursor(buffer), nil, nil}
    end
  end

  # The plan of the active workspace's Minga, read from the Editor's own projection.
  @spec minga_progress(EditorState.t() | map()) :: {non_neg_integer(), pos_integer()} | nil
  defp minga_progress(%{
         workspace: %{agent_ui: %UIState{activity: %Activity{} = activity}}
       }),
       do: Activity.progress(activity)

  defp minga_progress(_state), do: nil

  # The file the connected task edited last, from the same projection, and whether the active buffer visits it.
  # Both sides are file identities, so a symlinked or differently spelled path is still "here".
  @spec minga_file(EditorState.t() | map(), pid() | nil) :: {String.t() | nil, boolean()}
  defp minga_file(
         %{workspace: %{agent_ui: %UIState{activity: %Activity{} = activity} = ui}},
         buf
       ) do
    case Activity.current_file(activity, Activity.task_author(UIState.task_id(ui))) do
      {identity, path} -> {path, is_pid(buf) and identity in Minga.Buffer.file_identities(buf)}
      nil -> {nil, false}
    end
  end

  defp minga_file(_state, _buf), do: {nil, false}

  @spec config_problem(EditorState.t() | map()) :: String.t() | nil
  defp config_problem(%{feedback: %{config_problem: {%Minga.Config.LoadFailure{} = failure, _}}}),
    do: failure.message

  defp config_problem(_state), do: nil

  @spec failed_language_servers(EditorState.t() | map()) :: [String.t()]
  defp failed_language_servers(%{lsp: %MingaEditor.State.LSP{status: :error} = lsp}) do
    lsp
    |> MingaEditor.State.LSP.failed_servers()
    |> Enum.map(fn {{name, _root}, _reason} -> Atom.to_string(name) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp failed_language_servers(_state), do: []

  # Clicks resolve through the same keymap the keys do, so a segment does what its key does.
  @spec keymap_server(EditorState.t() | map()) :: Minga.Keymap.server()
  defp keymap_server(%EditorState{interaction: %{keymap_server: server}}), do: server
  defp keymap_server(_state), do: Minga.Keymap.default_server()

  # CUA with the space leader turned off has no key for a leader binding, so segments name none.
  @spec key_hints?(EditorState.t() | map()) :: boolean()
  defp key_hints?(%EditorState{interaction: %{editing_model: :cua}}),
    do: Minga.Config.get(:space_leader) != :off

  defp key_hints?(_state), do: true

  # Reads only route usage the Editor already recorded from events; no registry call on render.
  @spec plan_limit(EditorState.t() | map()) :: MingaEditor.StatusBar.PlanLimit.t() | nil
  defp plan_limit(%EditorState{agent_connection: connection, workspace: workspace}) do
    RouteUsage.plan_limit(
      connection.route_usage,
      UIState.contributed_route_id(workspace.agent_ui),
      DateTime.utc_now(),
      &MingaAgent.InferenceRouteRegistry.local_time/1
    )
  end

  defp plan_limit(_state), do: nil

  @spec notice_actions(EditorState.t() | map()) :: [Minga.RenderModel.UI.EmptyList.Action.t()]
  defp notice_actions(%{shell_runtime: %{state: %{notice: %Notice{actions: actions}}}}),
    do: actions

  defp notice_actions(_state), do: []

  @spec notice_message(EditorState.t() | map()) :: String.t() | nil
  defp notice_message(%{
         shell_runtime: %{state: %{notice: %Notice{message: message}}}
       }),
       do: message

  defp notice_message(%{shell_state: %{notice: %Notice{message: message}}}), do: message
  defp notice_message(_state), do: nil

  # ── Pending-key echo (vim showcmd) ─────────────────────────────────────────

  @spec pending_keys(EditorState.t() | map(), Minga.Mode.mode(), Minga.Mode.state() | nil) ::
          String.t()
  # The echo stays while which-key is open, so the modeline names the prefix the panel
  # is waiting on ("SPC a"). When a sequence resolves or is aborted, the FSM
  # count/pending/leader fields reset, so the derived string is empty again with no
  # extra bookkeeping (#2666 AC #3).
  defp pending_keys(state, mode, mode_state) do
    register_prefix(active_register_name(state)) <> Minga.Mode.pending_keys(mode, mode_state)
  end

  @spec active_register_name(EditorState.t() | map()) :: String.t()
  defp active_register_name(%EditorState{} = state), do: Editing.active_register(state)
  defp active_register_name(_state), do: ""

  @spec agent_state(EditorState.t() | map()) :: AgentState.t()
  defp agent_state(%EditorState{shell_runtime: %{state: %TraditionalState{} = shell_state}}),
    do: TraditionalState.agent(shell_state)

  defp agent_state(%{shell_state: %TraditionalState{} = shell_state}),
    do: TraditionalState.agent(shell_state)

  defp agent_state(_state), do: %AgentState{}

  @spec agent_session(EditorState.t() | map()) :: pid() | nil
  defp agent_session(%EditorState{} = state),
    do: MingaEditor.State.Conversations.session(state)

  defp agent_session(%{shell: shell, shell_state: shell_state}) when is_atom(shell),
    do: shell.active_session(shell_state)

  defp agent_session(_state), do: nil

  @spec register_prefix(String.t()) :: String.t()
  defp register_prefix(""), do: ""
  defp register_prefix(name), do: "\"" <> name

  # The project home (#4056) names itself, as Emacs names `*scratch*`.
  # Any other nil-buffer context (transient races) keeps the placeholder.
  @spec no_buffer_file_name(EditorState.t() | map()) :: String.t()
  defp no_buffer_file_name(state) do
    if state.workspace.launchpad,
      do: MingaEditor.RenderModel.UI.EmptyStateBuilder.buffer_name(),
      else: "[no file]"
  end

  @spec modeline_file_name(
          EditorState.t() | map(),
          pid(),
          WorkspaceIntent.file_identities() | nil
        ) ::
          String.t()
  defp modeline_file_name(state, buf, identities) do
    name = buf_display_name(buf)

    case modeline_file_identity(state, buf, identities) do
      %{qualifier: qualifier} when qualifier != "" -> name <> "  " <> qualifier
      _unique_or_unresolved -> name
    end
  end

  @spec modeline_file_identity(
          EditorState.t() | map(),
          pid(),
          WorkspaceIntent.file_identities() | nil
        ) :: FileIdentities.identity() | nil
  defp modeline_file_identity(_state, buf, identities) when is_map(identities),
    do: Map.get(identities, buf)

  defp modeline_file_identity(%EditorState{} = state, buf, nil) do
    root = SessionState.project_root(state.workspace)
    FileIdentities.resolve(state.buffer_lifecycle.file_identities, buf, root)
  end

  defp modeline_file_identity(_state, _buf, nil), do: nil

  @spec buf_display_name(pid()) :: String.t()
  defp buf_display_name(buf) do
    BufferAPI.display_name(buf)
  catch
    :exit, _ -> "[no file]"
  end

  @spec buffer_filetype(pid()) :: atom()
  defp buffer_filetype(buf) do
    BufferAPI.filetype(buf) || :text
  catch
    :exit, _ -> :text
  end

  @spec buffer_file_path(pid()) :: String.t() | nil
  defp buffer_file_path(buf) do
    BufferAPI.file_path(buf)
  catch
    :exit, _ -> nil
  end

  @spec indent_info(EditorState.t() | map(), pid() | nil, atom()) ::
          {indent_type(), pos_integer()}
  defp indent_info(state, buf, filetype) do
    options_server = options_server(state)
    indent_type = buffer_option(buf, options_server, filetype, :indent_with)
    indent_size = buffer_option(buf, options_server, filetype, :tab_width)
    {normalize_indent_type(indent_type), normalize_indent_size(indent_size)}
  end

  @spec buffer_option(pid() | nil, Options.server(), atom(), Options.option_name()) :: term()
  defp buffer_option(buf, options_server, filetype, option) when is_pid(buf) do
    case BufferAPI.get_option(buf, option) do
      :error -> Options.get_for_filetype(options_server, option, filetype)
      value -> value
    end
  catch
    :exit, _ -> Options.get_for_filetype(options_server, option, filetype)
  end

  defp buffer_option(nil, options_server, filetype, option) do
    Options.get_for_filetype(options_server, option, filetype)
  end

  @spec options_server(EditorState.t() | map()) :: Options.server()
  defp options_server(%EditorState{} = state), do: state.interaction.options_server
  defp options_server(%{options_server: server}), do: server
  defp options_server(_state), do: Options.default_server()

  @spec parser_status(EditorState.t() | map()) :: parser_status()
  defp parser_status(%EditorState{parser: %{parser_status: status}}), do: status
  defp parser_status(%{parser_status: status}), do: status

  @spec theme(EditorState.t() | map()) :: Theme.t()
  defp theme(%EditorState{appearance: %{theme: theme}}), do: theme
  defp theme(%{theme: theme}), do: theme

  @spec normalize_indent_type(term()) :: indent_type()
  defp normalize_indent_type(:tabs), do: :tabs
  defp normalize_indent_type(_value), do: :spaces

  @spec normalize_indent_size(term()) :: pos_integer()
  defp normalize_indent_size(value) when is_integer(value) and value > 0, do: value
  defp normalize_indent_size(_value), do: 2

  @spec selection_info(
          Minga.Mode.mode(),
          Minga.Mode.state() | nil,
          pid() | nil,
          BufferAPI.position()
        ) ::
          selection_info()
  defp selection_info(
         :visual,
         %{visual_type: :line, visual_anchor: {anchor_line, _}},
         _buf,
         {line, _}
       ) do
    {:lines, abs(anchor_line - line) + 1}
  end

  defp selection_info(:visual, %{visual_type: :char, visual_anchor: anchor}, buf, cursor)
       when is_pid(buf) do
    {:chars, BufferAPI.content_range_length(buf, anchor, cursor)}
  catch
    :exit, _ -> nil
  end

  defp selection_info(_mode, _mode_state, _buf, _cursor), do: nil

  @spec selection_model(selection_info()) :: StatusSelection.t()
  defp selection_model({:chars, count}), do: %StatusSelection{mode: :chars, size: count}
  defp selection_model({:lines, count}), do: %StatusSelection{mode: :lines, size: count}
  defp selection_model(nil), do: %StatusSelection{}

  # ── Agent variant ──────────────────────────────────────────────────────────

  # Every agent field comes from projections the Editor already holds; render
  # never asks the session process for anything, so a busy or stopped session
  # cannot stall the frame.
  @spec build_agent_data(EditorState.t() | map()) :: t()
  defp build_agent_data(state) do
    panel = state.workspace.agent_ui.panel
    queue_focused? = state.workspace.keymap_scope == :queue
    buf = state.workspace.buffers.active
    filename = if buf, do: buf_display_name(buf), else: ""

    %__MODULE__{
      common:
        state
        |> build_common_data(buf, filename)
        |> apply_queue_modeline_name(queue_focused?)
        |> apply_agent_modeline_theme(state),
      content: %StatusAgent{
        model_name: if(panel.model_name != "", do: panel.model_name, else: "Agent"),
        session_status: agent_session_status(state),
        message_count: UIState.TranscriptProjection.turn_count(panel.transcript),
        queue_focused?: queue_focused?
      }
    }
  end

  @spec apply_queue_modeline_name(Common.t(), boolean()) :: Common.t()
  defp apply_queue_modeline_name(%Common{status: status} = common, true) do
    file = %StatusFile{name: QueueSurface.buffer_name(), filetype: :text}
    %{common | status: %{status | file: file, dirty?: false}}
  end

  defp apply_queue_modeline_name(common, false), do: common

  @spec agent_session_status(EditorState.t() | map()) :: WorkspaceStatus.t()
  defp agent_session_status(%EditorState{} = state), do: WorkspaceStatus.active(state)

  defp agent_session_status(state),
    do: WorkspaceStatus.live_status(agent_state(state), state.workspace.agent_ui)

  @spec apply_agent_modeline_theme(Common.t(), EditorState.t() | map()) :: Common.t()
  defp apply_agent_modeline_theme(%Common{} = common, state) do
    %{common | agent_theme_colors: Theme.agent_theme(theme(state))}
  end

  # A pending approval needs no text of its own: the status speaks as Needs you.
  @spec agent_status_command_content(EditorState.t() | map(), AgentState.t()) :: String.t() | nil
  defp agent_status_command_content(state, agent) do
    StatusCommand.content(agent_status_command_context(state, agent))
  end

  @spec agent_status_command_context(EditorState.t() | map(), AgentState.t()) ::
          StatusCommand.context()
  defp agent_status_command_context(state, agent) do
    agent_ui = state.workspace.agent_ui

    %{
      session_id: connected_session_id(agent_ui.connection, agent_session(state)),
      model: Panel.model_label(agent_ui.panel),
      status: agent.runtime.status,
      workdir: status_command_workdir(state)
    }
  end

  # The status command runs where the editor works: the project, else the folder it was opened on.
  # Reading the process working directory here would call the file server from the Editor on every refresh.
  @spec status_command_workdir(EditorState.t() | map()) :: String.t() | nil
  defp status_command_workdir(%{workspace: %{file_tree: file_tree}}),
    do: file_tree.project_root || file_tree.original_root

  defp status_command_workdir(_state), do: nil

  # The cached connection names the session it describes. A connection left
  # over from a stopped or replaced session must not lend its id to the next one.
  @spec connected_session_id(ConnectionSnapshot.t() | nil, pid() | nil) :: String.t() | nil
  defp connected_session_id(
         %ConnectionSnapshot{target: %ConnectionTarget{session: session, session_id: id}},
         session
       )
       when is_pid(session),
       do: id

  defp connected_session_id(_connection, _session), do: nil

  # ── Git helpers ────────────────────────────────────────────────────────────

  @doc "Returns {branch_name | nil, diff_summary | nil} for the status bar."
  @spec git_modeline_data(pid() | nil) :: {String.t() | nil, git_diff_summary()}
  def git_modeline_data(nil), do: {nil, nil}

  def git_modeline_data(buf) when is_pid(buf) do
    case Git.tracking_pid(buf) do
      nil ->
        {nil, nil}

      git_pid ->
        try do
          Git.modeline_info(git_pid)
        catch
          :exit, _ -> {nil, nil}
        end
    end
  end

  @doc """
  Returns true when the tracked repo's cached status is degraded for `path`.

  Reads the repo's cached degradation flag (no git shell-out). Degraded means the
  last `git status` was trimmed (e.g. timed out on a huge full checkout), so the
  modeline shows a visible indicator rather than implying the status is complete.
  """
  @spec git_degraded?(String.t() | nil) :: boolean()
  def git_degraded?(nil), do: false

  def git_degraded?(path) when is_binary(path) do
    case GitRepo.cached_degraded_for_path(path) do
      {:ok, {degraded?, _reason}} -> degraded?
      :not_tracked -> false
    end
  end

  @spec merge_conflict_count(pid() | nil) :: non_neg_integer()
  defp merge_conflict_count(nil), do: 0

  defp merge_conflict_count(buf) when is_pid(buf) do
    BufferAPI.conflict_count(buf)
  catch
    :exit, _ -> 0
  end

  @doc "Returns the diagnostic count 4-tuple for the active buffer, or nil."
  @spec diagnostic_modeline_data(pid() | nil) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil
  def diagnostic_modeline_data(nil), do: nil

  def diagnostic_modeline_data(buf) when is_pid(buf) do
    path =
      try do
        BufferAPI.file_path(buf)
      catch
        :exit, _ -> nil
      end

    diagnostic_modeline_data_from_path(path)
  end

  @spec diagnostic_modeline_data_from_path(String.t() | nil) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()} | nil
  defp diagnostic_modeline_data_from_path(nil), do: nil

  defp diagnostic_modeline_data_from_path(path) do
    Diagnostics.count_tuple(SyncServer.path_to_uri(path))
  end

  # ── Adapters for Modeline.render/5 ────────────────────────────────────────

  @doc """
  Converts a `StatusBar.Data.t()` to the map shape expected by `Modeline.render/5`.

  Both variants carry the same common fields and produce identical modeline data.
  """
  @spec to_modeline_data(t()) :: MingaEditor.Shell.Traditional.Modeline.modeline_data()
  def to_modeline_data(%__MODULE__{common: common, content: %StatusAgent{queue_focused?: true}}),
    do: Map.put(data_to_modeline_data(common), :queue_focused?, true)

  def to_modeline_data(%__MODULE__{common: %Common{} = common}), do: data_to_modeline_data(common)

  @spec data_to_modeline_data(Common.t()) ::
          MingaEditor.Shell.Traditional.Modeline.modeline_data()
  defp data_to_modeline_data(%Common{status: %SemanticStatusData{} = status} = common) do
    selection_info = modeline_selection_info(status.selection)

    %{
      mode: status.mode,
      mode_state: common.mode_state,
      safe_mode: status.safe_mode?,
      file_name: status.file.name,
      filetype: status.file.filetype,
      dirty_marker: if(status.dirty?, do: " ● ", else: ""),
      cursor_line: status.cursor.line,
      cursor_col: status.cursor.col,
      line_count: status.cursor.line_count,
      buf_index: common.buf_index,
      buf_count: common.buf_count,
      macro_recording: status.recording,
      agent_status: status.agent.agent_status,
      active_tool_name: status.agent.active_tool_name,
      agent_status_command: common.agent_status_command,
      agent_theme_colors: common.agent_theme_colors,
      lsp_status: status.language.lsp_status,
      parser_status: status.language.parser_status,
      git_branch: status.git.branch,
      git_diff_summary: status.git.diff_summary,
      git_degraded: common.git_degraded,
      diagnostic_counts: common.raw_diagnostic_counts,
      indent_type: status.indent.type,
      indent_size: status.indent.size,
      selection_info: selection_info,
      background_subagent_count: status.agent.background_count,
      active_background_subagent_label: status.agent.background_label,
      merge_conflict_count: common.merge_conflict_count,
      plan_limit: common.plan_limit,
      needs_you_count: common.needs_you_count,
      unreviewed_count: common.unreviewed_count,
      review: common.review,
      minga_progress: common.minga_progress,
      minga_file: common.minga_file,
      minga_here?: common.minga_here?,
      change_position: common.change_position,
      change_target: common.change_target,
      failed_language_servers: common.failed_language_servers,
      config_problem: common.config_problem,
      keymap_server: common.keymap_server,
      key_hints?: common.key_hints?
    }
  end

  @spec modeline_selection_info(StatusSelection.t()) :: selection_info()
  defp modeline_selection_info(%StatusSelection{mode: :chars, size: count}), do: {:chars, count}
  defp modeline_selection_info(%StatusSelection{mode: :lines, size: count}), do: {:lines, count}
  defp modeline_selection_info(%StatusSelection{}), do: nil

  # The tasks drawer's count, so the modeline and the drawer never disagree. A failed Agent start has no task yet but
  # still needs you, so the active workspace's status counts when no task does.
  @spec needs_you_count(EditorState.t() | map(), atom() | nil) :: non_neg_integer()
  defp needs_you_count(%{agent_connection: %{tasks: tasks}}, agent_status) do
    case MingaEditor.Agent.Tasks.needs_you_count(tasks) do
      0 -> active_needs_you(agent_status)
      count -> count
    end
  end

  defp needs_you_count(_state, agent_status), do: active_needs_you(agent_status)

  # The project's files with unreviewed Minga changes, open or not (ADR-0012, decision 7).
  @spec unreviewed_count(EditorState.t() | map()) :: non_neg_integer()
  defp unreviewed_count(%{workspace: %MingaEditor.Session.State{} = workspace}) do
    case MingaEditor.Session.State.project_root(workspace) do
      root when is_binary(root) -> ReviewIndex.count(root)
      nil -> 0
    end
  end

  defp unreviewed_count(_state), do: 0

  @spec active_needs_you(atom() | nil) :: 0 | 1
  defp active_needs_you(agent_status) do
    if Minga.Design.Tokens.agent_status_state(agent_status) == :needs_you, do: 1, else: 0
  end

  @spec background_subagent_summary(EditorState.t() | map()) :: %{
          count: non_neg_integer(),
          label: String.t() | nil
        }
  defp background_subagent_summary(%EditorState{agent_connection: %{tasks: tasks}}) do
    running =
      for %{item: %MingaEditor.Agent.Tasks.Entry{parent: parent} = entry} <-
            MingaEditor.Agent.Tasks.tree(tasks),
          is_pid(parent),
          MingaEditor.Agent.Tasks.Entry.state(entry) == :working,
          do: entry

    %{count: length(running), label: Enum.find_value(running, & &1.title)}
  end

  defp background_subagent_summary(_state), do: %{count: 0, label: nil}
end
