defmodule MingaEditor.Commands.AgentSession do
  @moduledoc """
  Agent session lifecycle commands.

  Handles starting, restarting, subscribing to, and opening code blocks
  from agent sessions. Extracted from `Commands.Agent` to reduce module size.
  """

  alias MingaAgent.ModelSelection
  alias MingaAgent.ProjectView
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaAgent.Session
  alias MingaAgent.WorkingFolder
  alias Minga.Buffer
  alias MingaEditor.Agent.CatalogStartup
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.SessionStart
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.StartRequest
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.HighlightSync
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.Window
  alias MingaEditor.State.Conversation.RemoteSession
  @type state :: EditorState.t()

  # ── Session lifecycle ──────────────────────────────────────────────────────

  @doc "Starts a fresh conversation at the confirmed working folder with an unsent text draft."
  @spec start_in_folder(state(), WorkingFolder.launch_selection(), String.t()) :: state()
  def start_in_folder(state, selection, draft),
    do: start_conversation(state, launch_folder: selection, draft: draft)

  @doc "Starts a new named conversation and opens its split unless started in the background."
  @spec start_conversation(state(), keyword()) :: state()
  def start_conversation(state, opts) do
    {state, id, request} = initialize_conversation(state, opts)

    state =
      if Keyword.get(opts, :background, false),
        do: state,
        else: Conversations.open_in_split(state, id)

    start_pinned_conversation(state, id, request, opts)
  end

  @doc "Starts a conversation without showing it; returns its ID to the presentation caller."
  @spec start_background_conversation(state(), keyword()) :: {state(), String.t()}
  def start_background_conversation(state, opts) do
    {state, id, request} = initialize_conversation(state, opts)
    {start_pinned_conversation(state, id, request, opts), id}
  end

  @spec initialize_conversation(state(), keyword()) :: {state(), String.t(), StartRequest.t()}
  defp initialize_conversation(state, opts) do
    id = "session-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    request =
      StartRequest.new(
        Keyword.get(opts, :session_start_hook_enabled?, true),
        Keyword.get(opts, :recover_interrupted_work?, false),
        Keyword.get(opts, :follow_up)
      )

    explicit_folder = Keyword.get(opts, :launch_folder)

    entry =
      Conversation.new(id, UIState.toggle(UIState.new()), start_root(state, explicit_folder))

    state =
      state
      |> Conversations.open(entry)
      |> start_on_model(id, Keyword.get(opts, :model))

    {state, id, request}
  end

  @spec start_pinned_conversation(state(), String.t(), StartRequest.t(), keyword()) :: state()
  defp start_pinned_conversation(state, id, request, opts) do
    selection =
      case request.follow_up do
        {:task_prompt, _goal, _id, _handle, launch} ->
          launch

        _internal ->
          Keyword.get_lazy(opts, :launch_folder, fn ->
            WorkingFolder.pin_launch(launch_working_folder(state))
          end)
      end

    state
    |> Conversations.update(id, &Conversation.pin_launch_folder(&1, selection))
    |> seed_draft(id, Keyword.get(opts, :draft, ""))
    |> begin_start(id, request)
  end

  @spec start_root(state(), WorkingFolder.launch_selection() | nil) :: String.t() | nil
  defp start_root(state, nil), do: state.workspace.file_tree.project_root
  defp start_root(_state, {folder, _identity}), do: WorkingFolder.root(folder)

  @spec seed_draft(state(), String.t(), String.t()) :: state()
  defp seed_draft(state, _id, ""), do: state

  defp seed_draft(state, id, text) do
    update_workspace_ui(state, id, fn ui ->
      ui
      |> PromptBuffer.ensure()
      |> PromptBuffer.set_prompt_text(text)
      |> UIState.record_prompt_edit()
    end)
  end

  @doc """
  Runs a failed start again in the active Agent tab, keeping its draft.

  A start that never bound a session runs again with the same request, so the tab returns to Starting. A session whose provider failed retries that provider on the same session; the session's connection events move the tab back to Starting. Any other lifecycle is left unchanged. Unlike a new session, nothing is reset.
  """
  @spec retry_start(state()) :: state()
  def retry_start(state) do
    case active_start_failure(state) do
      {workspace_id, %StartFailure{remedy: {:retry, %StartRequest{} = request}}} ->
        begin_start(state, workspace_id, request)

      {_workspace_id, %StartFailure{remedy: {:retry, :provider}}} ->
        MingaEditor.Agent.ConnectionAction.schedule_current(state, :retry)

      _not_retryable ->
        state
    end
  end

  @doc """
  Runs the remedy the active tab's failed start offers: a retry runs `retry_start/1`, a setup opens the model and provider picker. Any other lifecycle is left unchanged. The draft is never touched or sent.
  """
  @spec run_start_remedy(state()) :: state()
  def run_start_remedy(state) do
    case UIState.start_remedy(state.workspace.agent_ui) do
      :retry -> retry_start(state)
      :set_up_provider -> MingaEditor.UI.Picker.AgentModelSource.open(state)
      nil -> state
    end
  end

  @spec active_start_failure(state()) :: {String.t() | pos_integer(), StartFailure.t()} | nil
  defp active_start_failure(%EditorState{last_conversation: id} = state) when is_binary(id) do
    case UIState.start_failure(state.workspace.agent_ui) do
      %StartFailure{} = failure -> {id, failure}
      nil -> nil
    end
  end

  defp active_start_failure(_state), do: nil

  @spec start_on_model(state(), String.t(), ModelSelection.t() | nil) :: state()
  defp start_on_model(state, _workspace_id, nil), do: state

  defp start_on_model(state, workspace_id, %ModelSelection{} = selection),
    do: update_workspace_ui(state, workspace_id, &UIState.start_on_model(&1, selection))

  @spec begin_start(state(), String.t(), StartRequest.t()) :: state()
  defp begin_start(state, workspace_id, %StartRequest{} = request) do
    with false <- SessionStart.pending?(state, workspace_id),
         {:ok, state} <- TaskWorkflow.reserve_live(state, workspace_id, request.follow_up) do
      state
      |> update_workspace_ui(workspace_id, &UIState.transition_chat(&1, :starting))
      |> CatalogStartup.continue(
        {:start, workspace_id, request.hooks?, request.recover?, request.follow_up}
      )
    else
      {:error, :live_capacity} ->
        NoticeWorkflow.publish(
          state,
          "Minga is at its limit for externally started conversations."
        )

      _already_starting ->
        state
    end
  end

  @doc "Starts the exact conversation once the model catalog is ready."
  @spec start_catalog_ready(
          state(),
          String.t(),
          boolean(),
          boolean(),
          SessionStart.follow_up()
        ) :: state()
  def start_catalog_ready(state, workspace_id, hooks?, recover?, follow_up) do
    Minga.Telemetry.span([:minga, :agent, :start_agent_session], %{}, fn ->
      do_start_agent_session(state, workspace_id, StartRequest.new(hooks?, recover?, follow_up))
    end)
  end

  @type catalog_start_result ::
          {:ready, boolean(), boolean(), SessionStart.follow_up()} | {:failed, StartFailure.t()}

  @doc """
  Finishes a start that waited for the model catalog, in the workspace it was requested for.

  Stale when that workspace is gone, already has a session or a start in flight, or no longer shows the starting chat. Focus never changes.
  """
  @spec complete_deferred_start(state(), String.t(), catalog_start_result()) ::
          {:ok, state()} | :stale
  def complete_deferred_start(state, workspace_id, result) do
    if deferred_start_current?(state, workspace_id),
      do: {:ok, finish_deferred_start(state, workspace_id, result)},
      else: :stale
  end

  @spec finish_deferred_start(state(), String.t(), catalog_start_result()) ::
          state()
  defp finish_deferred_start(state, workspace_id, {:ready, hooks?, recover?, follow_up}),
    do: start_catalog_ready(state, workspace_id, hooks?, recover?, follow_up)

  defp finish_deferred_start(state, workspace_id, {:failed, %StartFailure{} = failure}),
    do: workspace_start_failed(state, workspace_id, failure)

  @spec deferred_start_current?(state(), String.t()) :: boolean()
  defp deferred_start_current?(state, id) when is_binary(id) do
    not SessionStart.pending?(state, id) and
      match?(
        {:ok, %Conversation{session: nil, ui: %UIState{chat_lifecycle: :starting}}},
        Conversations.fetch(state, id)
      )
  end

  @doc """
  Shows a startup failure in the active Agent tab and keeps its draft.

  The tab shows the failure's cause and remedy. It does not mark the Agent errored; the chat, tab and status bar derive their "needs you" status from the failed lifecycle.
  """
  @spec startup_failed(state(), StartFailure.t()) :: state()
  def startup_failed(state, %StartFailure{} = failure) do
    Minga.Log.error(:agent, "[Agent] #{failure.message}")
    state = fail_drawer_task(state, failure)

    TraditionalWorkflow.install_agent_ui(
      state,
      UIState.fail_start(state.workspace.agent_ui, failure)
    )
  end

  # A start the tasks drawer asked for shows its failure on the drawer's row too.
  @spec fail_drawer_task(state(), StartFailure.t()) :: state()
  defp fail_drawer_task(
         state,
         %StartFailure{remedy: {:retry, %StartRequest{follow_up: follow_up}}} = failure
       ),
       do: MingaEditor.Agent.TaskWorkflow.start_failed(state, follow_up, failure.headline)

  defp fail_drawer_task(state, %StartFailure{}), do: state

  @doc "Shows a startup failure in the exact conversation and preserves its draft."
  @spec workspace_start_failed(state(), String.t(), StartFailure.t()) :: state()
  def workspace_start_failed(state, id, %StartFailure{} = failure) when is_binary(id) do
    state
    |> fail_drawer_task(failure)
    |> update_workspace_ui(id, &UIState.fail_start(&1, failure))
    |> TaskWorkflow.retire_refused_start(id)
  end

  # The panel takes its model from configuration only (#3641). With no
  # configured model it reads "Resolving model…" until the session's
  # connection reports the model the session resolved.
  @spec do_start_agent_session(state(), String.t(), StartRequest.t()) :: state()
  defp do_start_agent_session(state, id, %StartRequest{} = request) when is_binary(id) do
    with {:ok, %Conversation{session: nil, remote_session: nil, ui: ui, launch_folder: selection}} <-
           Conversations.fetch(state, id),
         {:ok, folder} <- WorkingFolder.validate_launch(selection) do
      start_in_folder(state, id, ui, folder, selection, request)
    else
      :folder_changed ->
        workspace_start_failed(state, id, StartFailure.launch_folder_changed(request))

      _gone_or_attached ->
        state
    end
  end

  @spec start_in_folder(
          state(),
          String.t(),
          UIState.t(),
          WorkingFolder.t(),
          WorkingFolder.launch_selection(),
          StartRequest.t()
        ) ::
          state()
  defp start_in_folder(state, id, ui, folder, selection, request) do
    {view, _created?} = project = project_view_from_root(WorkingFolder.root(folder), request)

    if task_launch_allowed?(state, id, request.follow_up, view) do
      panel = Panel.ensure_configured_model(ui.panel, state.interaction.options_server)
      state = update_workspace_ui(state, id, &UIState.replace_panel(&1, panel))

      opts =
        state
        |> session_start_opts(panel, view, folder, request.hooks?, request.recover?)
        |> Keyword.put(:session_id, id)
        |> Keyword.put(:launch_folder, selection)
        |> put_conversation_title(request.follow_up)
        |> manage_task_view(state, id, view)

      SessionStart.request(state, id, opts, project, request)
    else
      if view, do: ProjectView.close(view)
      workspace_start_failed(state, id, StartFailure.launch_folder_changed(request))
    end
  end

  @spec task_launch_allowed?(state(), String.t(), SessionStart.follow_up(), ProjectView.t() | nil) ::
          boolean()
  defp task_launch_allowed?(state, id, {:task_prompt, _, _, _, launch}, view) do
    not is_nil(view) and not is_nil(TaskWorkflow.live_token(state, id)) and
      TaskWorkflow.in_launch_scope?(state, launch)
  end

  defp task_launch_allowed?(_state, _id, _ui, _view), do: true

  @spec manage_task_view(keyword(), state(), String.t(), ProjectView.t() | nil) :: keyword()
  defp manage_task_view(opts, state, id, %ProjectView{launch_folder: {_, _}} = view) do
    Keyword.put(opts, :managed_task_view, {view, self(), id, TaskWorkflow.live_token(state, id)})
  end

  defp manage_task_view(opts, _state, _id, _view), do: opts

  @spec put_conversation_title(keyword(), SessionStart.follow_up()) :: keyword()
  defp put_conversation_title(opts, {:prompt, goal, _task}),
    do: Keyword.put(opts, :conversation_title, goal)

  defp put_conversation_title(opts, {:task_prompt, goal, _task, _handle, _launch}),
    do: Keyword.put(opts, :conversation_title, goal)

  defp put_conversation_title(opts, _follow_up), do: opts

  @spec launch_working_folder(state()) :: WorkingFolder.t()
  defp launch_working_folder(state) do
    tree = state.workspace.file_tree

    WorkingFolder.first_available([
      WorkingFolder.at(tree.project_root),
      WorkingFolder.folder(tree.original_root),
      WorkingFolder.for_file(source_path(state.workspace.windows))
    ])
  end

  @spec source_path(Windows.t()) :: String.t() | nil
  defp source_path(windows) do
    case Windows.active_struct(windows) do
      %Window{content: {:buffer, buffer}} ->
        buffer_file_path(buffer)

      %Window{content: {:agent_chat, _id}, launched_from: source} ->
        case Windows.fetch(windows, ConversationWorkflow.return_window(windows, source)) do
          {:ok, %Window{content: {:buffer, buffer}}} -> buffer_file_path(buffer)
          _not_a_file -> nil
        end

      _not_a_file ->
        nil
    end
  end

  @spec buffer_file_path(pid()) :: String.t() | nil
  defp buffer_file_path(buffer) do
    case Buffer.file_path(buffer) do
      path when is_binary(path) -> path
      _no_file -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec update_workspace_ui(state(), String.t(), (UIState.t() -> UIState.t())) ::
          state()
  defp update_workspace_ui(state, id, transition) when is_binary(id) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{ui: ui}} ->
        if state.last_conversation == id,
          do: TraditionalWorkflow.install_agent_ui(state, transition.(ui)),
          else: Conversations.put_ui(state, id, transition.(ui))

      :error ->
        state
    end
  end

  @spec session_start_opts(
          state(),
          Panel.t(),
          ProjectView.t() | nil,
          WorkingFolder.t(),
          boolean(),
          boolean()
        ) ::
          keyword()
  defp session_start_opts(state, panel, project_view, working_folder, hooks?, recover?) do
    [
      thinking_level: panel.thinking_level,
      model_name: panel.model_name,
      provider_name: panel.provider_name,
      session_start_hook_enabled?: hooks?,
      recover_interrupted_work?: recover?,
      provider_opts: provider_opts(state, panel, project_view, working_folder)
    ]
    |> maybe_put_provider_module(state.agent_connection.agent_provider_module)
  end

  @doc "Connects the local GUI to an existing remote agent session."
  @spec connect_remote_session(
          state(),
          String.t(),
          String.t(),
          pid(),
          String.t(),
          non_neg_integer()
        ) ::
          state()
  def connect_remote_session(
        state,
        server_name,
        session_id,
        remote_pid,
        token,
        last_seen_event_id \\ 0
      )
      when is_binary(server_name) and is_binary(session_id) and is_pid(remote_pid) and
             is_binary(token) and is_integer(last_seen_event_id) and last_seen_event_id >= 0 do
    if MingaEditor.Agent.ConversationRestore.accepts_identity?(state, {session_id, server_name}) do
      MingaEditor.Agent.ConversationRestore.schedule_remote(
        state,
        {session_id, server_name},
        remote_pid,
        token,
        last_seen_event_id
      )
    else
      NoticeWorkflow.publish(state, "That session ID belongs to another conversation")
    end
  end

  @doc "Starts a new agent session on a connected remote server and opens it locally."
  @spec start_remote_session(state(), String.t()) :: state()
  def start_remote_session(state, server_name) when is_binary(server_name) do
    case Minga.Distribution.ConnectionManager.node_for_server(server_name) do
      {:ok, remote_node} ->
        start_remote_session_on_node(state, server_name, remote_node)

      {:error, :disconnected} ->
        NoticeWorkflow.publish(
          state,
          "Remote server #{server_name} is disconnected"
        )

      {:error, :not_found} ->
        NoticeWorkflow.publish(
          state,
          "Unknown remote server #{server_name}"
        )
    end
  end

  @doc "Resolves the exact displayed tool approval through the local or remote session boundary."
  @spec respond_to_approval_pid(
          state(),
          pid(),
          Session.approval_target(),
          Session.approval_decision()
        ) ::
          :ok | {:error, term()}
  def respond_to_approval_pid(
        _state,
        session,
        %MingaAgent.ToolApproval.Target{} = target,
        decision
      )
      when is_pid(session) and node(session) == node() do
    # Foreground Ingest holds the driver subscription.
    # Local Editor decisions use the trusted entry point, which validates the full target atomically.
    Session.respond_to_approval(session, target, decision)
  catch
    :exit, reason -> {:error, {:session_unavailable, reason}}
  end

  def respond_to_approval_pid(
        state,
        session,
        %MingaAgent.ToolApproval.Target{} = target,
        decision
      )
      when is_pid(session) do
    state
    |> SessionClient.driver(session)
    |> SessionClient.drive({:approve, target, decision})
  end

  @doc "Stops a session pid, routing remote pids to their owning node."
  @spec stop_session_pid(pid()) :: :ok | {:error, term()}
  def stop_session_pid(session) when is_pid(session) and node(session) == node() do
    MingaAgent.SessionManager.stop_session_by_pid(session)
  catch
    :exit, reason -> {:error, reason}
  end

  def stop_session_pid(session) when is_pid(session) do
    SessionClient.stop_session_pid(session)
  end

  @doc "Detaches from the current remote agent session without stopping it."
  @spec detach_current_remote_session(state()) :: state()
  def detach_current_remote_session(state) do
    case MingaEditor.State.Conversations.session(state) do
      session when is_pid(session) and node(session) != node() ->
        detach_remote_session(state, session)

      _other ->
        case MingaEditor.Agent.ConversationRestore.cancel_open(state) do
          {:ok, state} -> NoticeWorkflow.publish(state, "Canceled remote conversation open")
          :none -> NoticeWorkflow.publish(state, "No attached remote session")
        end
    end
  catch
    :exit, reason ->
      NoticeWorkflow.publish(
        state,
        "Failed to detach remote session: #{inspect(reason)}"
      )
  end

  @doc "Stops the current agent session, routing remote sessions to their remote manager."
  @spec stop_current_session(state()) :: state()
  def stop_current_session(state) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        state

      session when node(session) == node() ->
        MingaAgent.SessionManager.stop_session_by_pid(session)
        state

      session ->
        stop_remote_session(state, session)
    end
  catch
    :exit, reason ->
      NoticeWorkflow.publish(
        state,
        "Failed to stop session: #{inspect(reason)}"
      )
  end

  # ── Code block helpers ─────────────────────────────────────────────────────

  @doc """
  Opens a code block from an agent chat message as an unnamed buffer.

  Creates a new buffer with the code block content, sets its filetype
  based on the language tag, and displays it in the preview pane.
  """
  @spec open_code_block(state(), String.t(), String.t()) :: state()
  def open_code_block(state, language, content) do
    name = buffer_name_for_language(language)
    filetype = filetype_from_language(language)
    old_buffer = state.workspace.buffers.active

    case Buffer.start_link(
           content: content,
           buffer_name: name,
           filetype: filetype,
           options_server: state.interaction.options_server
         ) do
      {:ok, buf} ->
        buffers = MingaEditor.State.Buffers.set_active_override(state.workspace.buffers, buf)
        workspace = MingaEditor.Session.State.set_buffers(state.workspace, buffers)

        %{state | workspace: workspace}
        |> maybe_log_code_block_opened(language)
        |> HighlightSync.ensure_active_buffer_presentation(old_buffer)

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Failed to open code block: #{inspect(reason)}"
        )
    end
  end

  @spec maybe_log_code_block_opened(state(), String.t()) :: state()
  defp maybe_log_code_block_opened(state, language) do
    case MingaEditor.State.Conversations.session(state) do
      nil ->
        state

      session ->
        Session.add_system_message(
          session,
          "Opened #{code_block_language_label(language)} code block in buffer"
        )

        state
    end
  end

  @spec code_block_language_label(String.t()) :: String.t()
  defp code_block_language_label(""), do: "text"
  defp code_block_language_label(language), do: language

  @doc "Formats a session start error into a user-facing message."
  @spec format_session_error(term()) :: String.t()
  def format_session_error({:noproc, _}), do: "Agent supervisor not running"
  def format_session_error(reason), do: "Failed to start session: #{inspect(reason)}"

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec start_remote_session_on_node(state(), String.t(), node()) :: state()
  defp start_remote_session_on_node(state, server_name, remote_node) do
    case remote_start_session(remote_node, remote_session_opts(state)) do
      {:ok, session_id, remote_pid, token} ->
        connect_remote_session(state, server_name, session_id, remote_pid, token)

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Failed to start remote session: #{inspect(reason)}"
        )
    end
  end

  @spec remote_session_opts(state()) :: keyword()
  defp remote_session_opts(state) do
    panel = state.workspace.agent_ui.panel
    [thinking_level: panel.thinking_level]
  end

  @spec remote_start_session(node(), keyword()) ::
          {:ok, String.t(), pid(), String.t()} | {:error, term()}
  defp remote_start_session(remote_node, opts) do
    case SessionClient.start_session(remote_node, opts) do
      {:ok, %{session_id: session_id, pid: pid, token: token}} -> {:ok, session_id, pid, token}
      {:error, _reason} = error -> error
    end
  end

  @spec detach_remote_session(state(), pid()) :: state()
  defp detach_remote_session(%EditorState{last_conversation: id} = state, session) do
    with {:ok, %Conversation{session: ^session, remote_session: %RemoteSession{} = remote}} <-
           Conversations.fetch(state, id),
         :ok <- SessionClient.drive(SessionClient.driver(state, session), :detach) do
      state
      |> MingaEditor.Agent.ConversationRestore.cancel_remote({id, remote.server_name})
      |> MingaEditor.Agent.TaskWorkflow.stopped(session)
      |> MingaEditor.Agent.SessionEventWorkflow.session_unreachable(session, :unavailable)
      |> Conversations.ended(id, :idle)
      |> Conversations.update(
        id,
        &Conversation.set_remote_session(
          &1,
          RemoteSession.set_connection_status(remote, :unavailable)
        )
      )
      |> NoticeWorkflow.publish("Detached remote session #{id}")
    else
      {:error, reason} ->
        NoticeWorkflow.publish(state, "Failed to detach remote session: #{inspect(reason)}")

      _gone ->
        NoticeWorkflow.publish(state, "Remote session id is unavailable")
    end
  end

  @spec stop_remote_session(state(), pid()) :: state()
  defp stop_remote_session(%EditorState{last_conversation: id} = state, session) do
    with {:ok, %Conversation{session: ^session, remote_session: %RemoteSession{}}} <-
           Conversations.fetch(state, id),
         :ok <- stop_remote_session_by_id(node(session), id) do
      state
    else
      {:error, reason} ->
        NoticeWorkflow.publish(state, "Failed to stop remote session: #{inspect(reason)}")

      _gone ->
        NoticeWorkflow.publish(state, "Remote session id is unavailable")
    end
  end

  @spec stop_remote_session_by_id(node(), String.t()) :: :ok | {:error, term()}
  defp stop_remote_session_by_id(remote_node, session_id) do
    SessionClient.stop_session(remote_node, session_id)
  end

  @spec buffer_name_for_language(String.t()) :: String.t()
  defp buffer_name_for_language(""), do: "*Agent: text*"
  defp buffer_name_for_language(lang), do: "*Agent: #{lang}*"

  @spec filetype_from_language(String.t()) :: atom() | nil
  defp filetype_from_language(""), do: nil

  defp filetype_from_language(lang) do
    mapping = %{
      "elixir" => :elixir,
      "ex" => :elixir,
      "exs" => :elixir,
      "javascript" => :javascript,
      "js" => :javascript,
      "typescript" => :typescript,
      "ts" => :typescript,
      "python" => :python,
      "py" => :python,
      "ruby" => :ruby,
      "rb" => :ruby,
      "rust" => :rust,
      "rs" => :rust,
      "go" => :go,
      "golang" => :go,
      "zig" => :zig,
      "c" => :c,
      "cpp" => :cpp,
      "c++" => :cpp,
      "java" => :java,
      "json" => :json,
      "yaml" => :yaml,
      "yml" => :yaml,
      "toml" => :toml,
      "html" => :html,
      "css" => :css,
      "lua" => :lua,
      "bash" => :bash,
      "sh" => :bash,
      "shell" => :bash,
      "zsh" => :bash,
      "sql" => :sql,
      "markdown" => :markdown,
      "md" => :markdown,
      "xml" => :xml,
      "dockerfile" => :dockerfile,
      "docker" => :dockerfile,
      "makefile" => :makefile,
      "make" => :makefile
    }

    Map.get(mapping, String.downcase(lang))
  end

  @spec provider_opts(state(), Panel.t(), ProjectView.t() | nil, WorkingFolder.t()) :: keyword()
  defp provider_opts(state, panel, project_view, working_folder) do
    state.agent_connection.agent_provider_opts
    |> Keyword.merge(
      provider: panel.provider_name,
      model: panel.model_name,
      project_view: project_view,
      working_folder: working_folder
    )
    |> put_session_project_root(
      session_project_root(project_view, WorkingFolder.root(working_folder))
    )
  end

  # The session works on the project the editor shows, never the launch
  # directory. A project view already carries that root; without one, the
  # editor's project root is passed explicitly.
  @spec session_project_root(ProjectView.t() | nil, String.t() | nil) :: String.t() | nil
  defp session_project_root(%ProjectView{project_root: root}, _fallback), do: root
  defp session_project_root(nil, root), do: root

  @spec put_session_project_root(keyword(), String.t() | nil) :: keyword()
  defp put_session_project_root(opts, root) when is_binary(root),
    do: Keyword.put(opts, :project_root, root)

  defp put_session_project_root(opts, nil), do: opts

  @spec maybe_put_provider_module(keyword(), module() | nil) :: keyword()
  defp maybe_put_provider_module(opts, provider_module)
       when is_atom(provider_module) and not is_nil(provider_module),
       do: Keyword.put(opts, :provider, provider_module)

  defp maybe_put_provider_module(opts, _provider_module), do: opts

  @spec project_view_from_root(String.t() | nil, StartRequest.t()) ::
          {ProjectView.t() | nil, boolean()}
  defp project_view_from_root(nil, _request), do: {nil, false}

  defp project_view_from_root(root, request) do
    opts =
      case request.follow_up do
        {:task_prompt, _, _, _, launch} -> [launch_folder: launch]
        _ordinary -> []
      end

    case ProjectView.direct(root, opts) do
      {:ok, project_view} -> {project_view, true}
      {:error, _reason} -> {nil, false}
    end
  end
end
