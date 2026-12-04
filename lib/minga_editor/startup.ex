defmodule MingaEditor.Startup do
  @moduledoc """
  Editor initialization helpers.

  Pure functions and process-spawning helpers used by `MingaEditor.init/1`.
  Extracted to keep the GenServer module focused on message handling.
  """

  # ShellState defaults include MapSet.new() which dialyzer flags as opaque
  # when flowing through bare-map pattern matches in accessor functions.
  @dialyzer {:no_opaque, build_initial_state: 1}

  alias Minga.Session.StagedDrafts
  alias MingaEditor.Agent.UIState
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.Handlers.SessionRestore
  alias Minga.Log
  alias Minga.Config
  alias MingaEditor.Commands
  alias MingaEditor.FileTree.Feature, as: FileTreeFeature
  alias MingaEditor.Shell.Runtime, as: ShellRuntime
  alias MingaEditor.Sidebar.BuiltinSurfaces
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.Frontend, as: FrontendState
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Parser, as: ParserState
  alias MingaEditor.State.Render, as: RenderState
  alias MingaEditor.State.Session, as: EditorSessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Workspace.Persistence, as: WorkspacePersistence
  alias MingaEditor.State.Windows
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias Minga.Config.Options

  @doc "Runs the one-time startup work (swap recovery, agent session, save timer) exactly once per session."
  @spec ensure_session_started(EditorState.t()) :: EditorState.t()
  def ensure_session_started(
        %EditorState{session: %EditorSessionState{session_started?: true}} = state
      ),
      do: state

  def ensure_session_started(%EditorState{} = state) do
    SessionRestore.maybe_check_swap_recovery(state)
    state = announce_legacy_drafts(state)

    state = AgentLifecycle.maybe_start_session(state)
    :ok = MingaEditor.LaunchWarmup.start()
    state = MingaEditor.Agent.CatalogStartup.preload(state)

    %{
      state
      | session:
          MingaEditor.State.Session.complete_startup(state.session, maybe_start_save_timer(state))
    }
  end

  @spec announce_legacy_drafts(EditorState.t()) :: EditorState.t()
  defp announce_legacy_drafts(state) do
    dir = StagedDrafts.dir()

    case File.ls(dir) do
      {:ok, [_ | _]} ->
        MingaEditor.MessageLog.append_to_store(
          state,
          "Staged edits from an older Minga are still in #{dir}. They were not applied.",
          :info
        )

      _empty_or_unavailable ->
        state
    end
  end

  @spec maybe_start_save_timer(EditorState.t()) :: EditorSessionState.t()
  defp maybe_start_save_timer(%EditorState{
         frontend: %FrontendState{backend: :headless},
         session: session
       }),
       do: session

  defp maybe_start_save_timer(%EditorState{session: session}) do
    case EditorSessionState.start_timer(session) do
      {:no_timer, session} ->
        session

      {:start_timer, session} ->
        ref = Process.send_after(self(), :save_session, EditorSessionState.timer_interval())
        EditorSessionState.accept_timer(session, ref)
    end
  end

  @doc """
  Builds the complete initial EditorState from startup opts.

  Subscribes to port manager and parser, starts special buffers,
  determines the startup mode (agent vs editor), and creates the
  correct window type in a single pass.

  In agent mode the initial window is an agent chat window (full screen).
  In editor mode it's a regular buffer window showing the file buffer
  (or a blank buffer if no file was specified). The mode decision happens *before* window creation so
  there's no create-then-replace dance.
  """
  @spec build_initial_state(keyword()) :: EditorState.t()
  def build_initial_state(opts) do
    if allocator = Keyword.get(opts, :pane_generation_allocator) do
      Window.bind_generation_allocator(allocator)
    end

    backend = Keyword.get(opts, :backend, :headless)
    rendering = rendering_policy(opts)
    port_manager = Keyword.get(opts, :port_manager, MingaEditor.Frontend.Manager)
    parser_manager = Keyword.get(opts, :parser_manager, Minga.Parser.Manager)
    keymap_server = Keyword.get(opts, :keymap_server, Minga.Keymap.default_server())
    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())

    sidebar_registry =
      Keyword.get(opts, :sidebar_registry, MingaEditor.Extension.Sidebar.default_table())

    options_server =
      case Keyword.get(opts, :options_server, Options.default_server()) do
        nil -> Options.default_server()
        server -> Options.validate_server!(server)
      end

    width = Keyword.get(opts, :width, 80)
    height = Keyword.get(opts, :height, 24)
    buffer = Keyword.get(opts, :buffer)

    subscribe_port(port_manager)
    subscribe_to_parser(parser_manager)
    log_safe_mode_startup()

    # An empty launch (no file argument) boots into the zero-buffers
    # launchpad (#2689): buffers.active stays nil, the initial window shows
    # the empty-state surface, and command dispatch skips requires_buffer
    # commands until a buffer opens.
    {active_buf, buffers} =
      case buffer do
        pid when is_pid(pid) -> {pid, [pid]}
        _ -> {nil, []}
      end

    initial_window_id = 1
    initial_window = build_initial_window(initial_window_id, active_buf, height, width)

    windows = %{initial_window_id => initial_window}

    project_root = project_root_from_opts(opts)

    file_tree = %MingaEditor.State.FileTree{project_root: project_root}

    register_sidebar_contributions(file_tree, sidebar_registry)

    workspace =
      %MingaEditor.Session.State{
        buffers: %Buffers{
          active: active_buf,
          list: buffers,
          active_index: 0
        },
        editing: VimState.new(),
        windows: %Windows{
          tree: WindowTree.new(initial_window_id),
          map: windows,
          active: initial_window_id,
          next_id: initial_window_id + 1
        },
        keymap_scope: :editor,
        agent_ui: UIState.new(),
        launchpad: startup_launchpad(active_buf, [{:project_root, project_root} | opts])
      }
      |> MingaEditor.Session.State.set_file_tree(file_tree)

    editing_model =
      Keyword.get_lazy(opts, :editing_model, fn ->
        Minga.Config.get(:editing_model)
      end)

    # Warn if CUA is active on TUI backend
    if editing_model == :cua and backend == :tui do
      Minga.Log.warning(
        :editor,
        "CUA mode is not fully supported on TUI. Some keybindings may not work as expected. Consider using Vim mode (set editing_model = 'vim' in config)."
      )
    end

    shell_entry = resolve_shell(opts)

    state = %EditorState{
      workspace: workspace,
      shell_runtime: ShellRuntime.new(shell_entry, init_shell_state(shell_entry.module, opts)),
      frontend:
        FrontendState.new(
          backend: backend,
          rendering: rendering,
          port_manager: port_manager,
          terminal_viewport: MingaEditor.Viewport.new(height, width)
        ),
      render: RenderState.new(),
      parser: ParserState.new(parser_manager),
      agent_connection:
        AgentConnection.new(
          Keyword.get(opts, :agent_provider_module),
          Keyword.get(opts, :agent_provider_opts, []),
          Keyword.get(
            opts,
            :agent_arrival_budget_ms,
            AgentConnection.default_arrival_budget_ms()
          ),
          Keyword.get(opts, :agent_session_manager, MingaAgent.SessionManager),
          Keyword.get(opts, :agent_task_clock)
        ),
      interaction:
        Interaction.new(
          editing_model: editing_model,
          keymap_server: keymap_server,
          options_server: options_server,
          project_server: Keyword.get(opts, :project_server, Minga.Project),
          file_tree_duplicate_backend:
            Keyword.get(
              opts,
              :file_tree_duplicate_backend,
              {MingaEditor.Commands.FileTree.SystemDuplicateBackend, nil}
            ),
          file_tree_new_file_backend:
            Keyword.get(
              opts,
              :file_tree_new_file_backend,
              MingaEditor.Commands.FileTree.SystemNewFileBackend
            )
        ),
      extension_surfaces:
        ExtensionSurfaces.new(
          events_registry: events_registry,
          sidebar_registry: sidebar_registry
        ),
      effect_scheduler: Keyword.get(opts, :effect_scheduler),
      session:
        EditorSessionState.new([
          {:project_session?, project_open?(active_buf, opts)}
          | Keyword.take(opts, [:swap_dir, :session_dir])
        ])
    }

    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        initial_tab_bar(active_buf, project_root)
      )

    state = %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }

    # Snapshot the fully assembled state into the initial tab's context.
    # Without this, the first tab starts with an empty context.
    context = MingaEditor.State.Tab.Context.snapshot(state.workspace)
    current_tb = state.shell_runtime.state.tab_bar
    tb = TabBar.update_context(current_tb, current_tb.active_id, context)

    shell_state =
      MingaEditor.Shell.Traditional.State.install_tab_bar(
        MingaEditor.Shell.Runtime.state(state.shell_runtime),
        tb
      )

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  @spec rendering_policy(keyword()) :: EditorState.rendering_policy()
  defp rendering_policy(opts) do
    opts
    |> Keyword.get(:rendering, :enabled)
    |> validate_rendering_policy()
  end

  @spec validate_rendering_policy(term()) :: EditorState.rendering_policy()
  defp validate_rendering_policy(policy) when policy in [:enabled, :disabled], do: policy

  defp validate_rendering_policy(policy) do
    raise ArgumentError,
          "expected :rendering to be :enabled or :disabled, got: #{inspect(policy)}"
  end

  @spec log_safe_mode_startup() :: :ok
  defp log_safe_mode_startup do
    if Minga.SafeMode.active?() do
      Log.info(:editor, "Started in safe mode: user config not loaded")
    end

    :ok
  end

  @doc "Tells Git project users how to restore the formerly automatic workflows."
  @spec announce_git_extended_opt_in(String.t() | nil) :: :ok
  def announce_git_extended_opt_in(nil), do: :ok

  def announce_git_extended_opt_in(project_root) do
    unless Minga.SafeMode.active?() or
             match?({:ok, _entry}, Minga.Extension.Registry.get(:minga_git_extended)) do
      Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
        notify_git_extended_opt_in(project_root)
      end)
    end

    :ok
  end

  @spec notify_git_extended_opt_in(String.t()) :: :ok
  defp notify_git_extended_opt_in(project_root) do
    case Minga.Git.root_for(project_root) do
      {:ok, _root} ->
        Minga.API.message(
          ~s(GitExtended is opt-in. Add `extension :minga_git_extended, git: "https://github.com/getminga/minga-git-extended"` to config.exs and restart.)
        )

      :not_git ->
        :ok
    end
  end

  @doc """
  Creates the initial editor window: the file buffer when one was given, otherwise the empty-state surface.
  """
  @spec build_initial_window(Window.id(), pid() | nil, pos_integer(), pos_integer()) :: Window.t()
  def build_initial_window(win_id, active_buf, rows, cols) when is_pid(active_buf),
    do: Window.new(win_id, active_buf, rows, cols)

  def build_initial_window(win_id, nil, rows, cols),
    do: Window.new_empty_state(win_id, rows, cols)

  # An empty launch boots into the launchpad; a file argument shows the buffer.
  @spec startup_launchpad(pid() | nil, keyword()) :: MingaEditor.State.Launchpad.t() | nil
  defp startup_launchpad(nil, opts) do
    # `:home` overrides the home's reads, so tests and the storyboard factory start from a known home.
    MingaEditor.State.Launchpad.new(
      Keyword.take(opts, [:project_root]) ++ Keyword.get(opts, :home, [])
    )
  end

  defp startup_launchpad(_active_buf, _opts), do: nil

  @spec subscribe_port(GenServer.server() | nil) :: :ok
  defp subscribe_port(nil), do: :ok

  defp subscribe_port(port_manager) do
    MingaEditor.Frontend.subscribe(port_manager)
  catch
    :exit, _ -> Minga.Log.warning(:editor, "Could not subscribe to port manager")
  end

  @doc """
  Builds the initial tab bar for the active buffer, with any persisted workspaces restored.
  """
  @spec initial_tab_bar(pid() | nil, String.t() | nil) :: TabBar.t()
  def initial_tab_bar(nil, project_root) do
    TabBar.new_empty(project_root)
    |> restore_persisted_workspaces(project_root)
  end

  def initial_tab_bar(active_buf, project_root) do
    file_label =
      try do
        Commands.Helpers.buffer_display_name(active_buf)
      catch
        :exit, _ -> "[no file]"
      end

    TabBar.new(Tab.new_file(1, file_label), project_root)
    |> restore_persisted_workspaces(project_root)
  end

  @spec restore_persisted_workspaces(TabBar.t(), String.t() | nil) :: TabBar.t()
  defp restore_persisted_workspaces(%TabBar{} = tab_bar, project_root) do
    TabBar.restore_workspaces(tab_bar, WorkspacePersistence.scan(project_root), project_root)
  end

  @spec register_sidebar_contributions(
          MingaEditor.State.FileTree.t(),
          MingaEditor.Extension.Sidebar.table()
        ) :: :ok
  defp register_sidebar_contributions(file_tree, sidebar_registry) do
    log_contribution_registration(
      FileTreeFeature.register_contributions(file_tree, sidebar_registry),
      "FileTree contribution registration failed"
    )

    log_contribution_registration(
      BuiltinSurfaces.register_contributions(sidebar_registry),
      "Built-in sidebar contribution registration failed"
    )
  end

  @spec log_contribution_registration(:ok | {:error, term()}, String.t()) :: :ok
  defp log_contribution_registration(:ok, _message), do: :ok

  defp log_contribution_registration({:error, reason}, message) do
    Log.warning(:editor, "#{message}: #{inspect(reason)}")
  end

  # A start without a file opens the project; a file argument opens only that file.
  @spec project_open?(pid() | nil, keyword()) :: boolean()
  defp project_open?(active_buf, opts), do: is_nil(active_buf) and is_nil(startup_file(opts))

  @doc """
  The file the command line asked to open, or nil.

  `:startup_file` overrides the command line. Like the project root, the command line is read only when startup inference is on, so test editors never inherit the test runner's arguments.
  """
  @spec startup_file(keyword()) :: String.t() | nil
  def startup_file(opts) do
    Keyword.get_lazy(opts, :startup_file, fn ->
      if Application.get_env(:minga, :infer_startup_project_root, true),
        do: Minga.CLI.startup_file()
    end)
  end

  @doc """
  Opens the command line's file argument while the editor starts (#4183).

  The editor owns this open, so it cannot race a slow frontend boot the way a call from the command line did.
  """
  @spec open_startup_file(EditorState.t(), keyword()) :: EditorState.t()
  def open_startup_file(%EditorState{workspace: %{buffers: %{list: []}}} = state, opts) do
    case startup_file(opts) do
      nil ->
        state

      path ->
        case MingaEditor.Handlers.BufferRegistry.open_file_by_path_result(state, path,
               allow_missing: true
             ) do
          {:ok, state} ->
            state

          {:error, reason} ->
            # Say why in the echo area and *Messages*, so the home never shows without an explanation.
            message = "Could not open #{path}: #{open_failure(reason)}"
            Minga.API.message(message)
            MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, message)
        end
    end
  end

  def open_startup_file(%EditorState{} = state, _opts), do: state

  @doc """
  Opens the project file finder filtered to the command line's subdirectory (`minga lib/` inside a project).

  The project root is the nearest marker above the directory (`Minga.CLI`), so the finder lists the whole project; its query starts at the subdirectory, and clearing the query widens it to the whole project. Like the startup file, the command line is read only when startup inference is on, so test editors never inherit the test runner's arguments.
  """
  @spec open_startup_directory(EditorState.t(), keyword()) :: EditorState.t()
  def open_startup_directory(%EditorState{} = state, opts) do
    with dir when is_binary(dir) <- startup_directory(opts),
         root when is_binary(root) <- project_root_from_opts(opts),
         {:ok, relative} <- subdirectory_of(dir, root) do
      MingaEditor.PickerUI.open(state, MingaEditor.UI.Picker.FileSource, %{
        initial_query: relative <> "/"
      })
    else
      _not_a_subdirectory -> state
    end
  end

  @spec startup_directory(keyword()) :: String.t() | nil
  defp startup_directory(opts) do
    Keyword.get_lazy(opts, :startup_directory, fn ->
      if Application.get_env(:minga, :infer_startup_project_root, true),
        do: Minga.CLI.startup_directory()
    end)
  end

  @spec subdirectory_of(String.t(), String.t()) :: {:ok, String.t()} | :error
  defp subdirectory_of(dir, root) do
    case Path.relative_to(Path.expand(dir), Path.expand(root)) do
      ^dir -> :error
      "." -> :error
      relative -> if Path.type(relative) == :relative, do: {:ok, relative}, else: :error
    end
  end

  @doc """
  Says in `*Messages*` which startup flags no longer do anything: `--editor` and `--no-context` (#4057).

  A config that still sets the removed `:startup_view` option gets its note from `Minga.Config.set/2`.
  """
  @spec announce_retired_startup_choices() :: :ok
  def announce_retired_startup_choices do
    command_line_flags()
    |> retired_startup_notes()
    |> Enum.each(&Minga.API.message/1)
  end

  # The command line is read only when startup inference is on, as for the startup file and directory.
  @spec command_line_flags() :: [String.t()]
  defp command_line_flags do
    if Application.get_env(:minga, :infer_startup_project_root, true),
      do: Minga.CLI.startup_flags().deprecated_flags,
      else: []
  end

  @doc "The `*Messages*` line for each ignored startup flag."
  @spec retired_startup_notes([String.t()]) :: [String.t()]
  def retired_startup_notes(deprecated_flags) do
    for flag <- deprecated_flags,
        do:
          "#{flag} is no longer needed and is ignored: Minga opens files and folders in the editor"
  end

  @spec open_failure(term()) :: String.t()
  defp open_failure(:eacces), do: "permission denied"
  defp open_failure(:eisdir), do: "it is a directory"
  defp open_failure(:enotdir), do: "a parent is not a directory"
  defp open_failure({:error, reason}), do: open_failure(reason)

  defp open_failure(reason) when is_atom(reason),
    do: reason |> :file.format_error() |> List.to_string()

  defp open_failure(reason), do: inspect(reason)

  @spec project_root_from_opts(keyword()) :: String.t() | nil
  defp project_root_from_opts(opts) do
    if Keyword.has_key?(opts, :project_root) do
      Keyword.get(opts, :project_root)
    else
      maybe_infer_project_root(opts)
    end
  end

  @spec maybe_infer_project_root(keyword()) :: String.t() | nil
  defp maybe_infer_project_root(opts) do
    default = Application.get_env(:minga, :infer_startup_project_root, true)

    if Keyword.get(opts, :infer_project_root, default) do
      startup_project_root()
    else
      nil
    end
  end

  @spec startup_project_root() :: String.t() | nil
  defp startup_project_root do
    Minga.CLI.startup_project_root() || Minga.CLI.argv_startup_project_root() ||
      current_project_root()
  end

  @spec current_project_root() :: String.t() | nil
  defp current_project_root do
    case Minga.Project.root() do
      root when is_binary(root) -> root
      nil -> nil
    end
  catch
    :exit, reason ->
      Minga.Log.warning(:editor, "Startup project root lookup failed: #{inspect(reason)}")
      nil
  end

  @doc """
  Fetches port capabilities, returning defaults if no port manager is configured.
  """
  @spec fetch_capabilities(GenServer.server() | nil) :: MingaEditor.Frontend.Capabilities.t()
  def fetch_capabilities(nil), do: %MingaEditor.Frontend.Capabilities{}

  def fetch_capabilities(port_manager) do
    MingaEditor.Frontend.capabilities(port_manager)
  catch
    :exit, _ -> %MingaEditor.Frontend.Capabilities{}
  end

  @doc """
  Subscribes to the parser manager for highlight events.
  """
  @spec subscribe_to_parser(GenServer.server() | nil) :: :ok
  def subscribe_to_parser(nil) do
    Minga.Parser.Manager.subscribe()
  catch
    :exit, _ -> :ok
  end

  def subscribe_to_parser(parser_manager) do
    Minga.Parser.Manager.subscribe(parser_manager)
  catch
    :exit, _ -> Minga.Log.warning(:editor, "Could not subscribe to parser manager")
  end

  @doc """
  Applies user config options (theme, error messages) to editor state.
  """
  @spec apply_config_options(MingaEditor.State.t()) :: MingaEditor.State.t()
  def apply_config_options(state) do
    theme_name = Options.get(state.interaction.options_server, :theme)
    theme = MingaEditor.UI.Theme.get!(theme_name)

    state =
      state
      |> EditorState.apply_theme(theme)
      |> AgentLifecycle.restyle_transcript()
      |> MingaEditor.Shell.Traditional.TaskReviewWorkflow.restyle()

    failure = Config.config_eval_failure()
    state = Notifications.report_config_load(state, failure)

    shown_error = Minga.Config.LoadFailure.message(failure)

    case Config.load_error() do
      nil -> state
      ^shown_error -> state
      error -> MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, error)
    end
  end

  @doc """
  Applies GUI-specific option defaults when the frontend is a native GUI.

  Called after capabilities are fetched during the `:ready` handshake.
  Only overrides options the user has not explicitly customized. Uses the
  heuristic that if an option still holds its TUI-era default value, the
  user did not set it.

  Currently overrides:
  - `:line_numbers` — `:hybrid` → `:absolute` (GUI users expect VS Code/Zed-style
    absolute numbers; relative numbers look alien in a GUI context)
  - `:line_spacing` — `1.0` → `1.2` (GUI text benefits from breathing room;
    TUI stays at 1.0 because terminal cells have fixed height)
  """
  @spec apply_gui_defaults(MingaEditor.Frontend.Capabilities.t(), Options.server()) ::
          :ok
  def apply_gui_defaults(caps, options_server) do
    alias MingaEditor.Frontend.Capabilities

    if Capabilities.gui?(caps) do
      # Only override if the user hasn't explicitly set a preference.
      # :hybrid is the TUI default; if it is still the implicit default, we can
      # safely switch to :absolute for native GUI frontends.
      if Options.get(options_server, :line_numbers) == :hybrid and
           not Options.explicitly_set?(options_server, :line_numbers) do
        Options.set(options_server, :line_numbers, :absolute)
      end

      if Options.get(options_server, :line_spacing) == 1.0 and
           not Options.explicitly_set?(options_server, :line_spacing) do
        Options.set(options_server, :line_spacing, 1.2)
      end
    end

    :ok
  end

  @doc """
  Sends font configuration to the frontend via the port protocol.

  Line spacing and cursor animation are no longer pushed here; they ride inside
  the frame transaction as semantic models (#2119), so a late-attaching client's
  keyframe carries them. This helper covers only the font family/size/weight/
  ligatures/fallback configuration, which remains an out-of-band font setup push.
  """
  @spec send_font_config(MingaEditor.State.t()) :: :ok
  def send_font_config(%EditorState{frontend: %{port_manager: nil}}), do: :ok

  def send_font_config(%EditorState{frontend: %{port_manager: port}} = state) do
    options_server = state.interaction.options_server
    family = Options.get(options_server, :font_family)
    config_size = Options.get(options_server, :font_size)
    size = state.appearance.font_size_override || config_size
    ligatures = Options.get(options_server, :font_ligatures)
    weight = Options.get(options_server, :font_weight)
    fallback = Options.get(options_server, :font_fallback)

    MingaEditor.Frontend.configure_font(port, family, size, ligatures, weight, fallback || [])
  catch
    :exit, _ -> :ok
  end

  # ── Shell resolution ───────────────────────────────────────────────────

  @spec resolve_shell(keyword()) :: MingaEditor.Shell.Entry.t()
  defp resolve_shell(opts) do
    MingaEditor.Shell.Registry.seed_builtin()

    case Keyword.get(opts, :shell) do
      nil -> resolve_shell_from_config()
      id_or_module when is_atom(id_or_module) -> resolve_explicit_shell(id_or_module)
    end
  end

  @spec resolve_shell_from_config() :: MingaEditor.Shell.Entry.t()
  defp resolve_shell_from_config do
    Minga.Config.get(:default_shell)
    |> resolve_shell_id_or_module()
  catch
    :exit, reason ->
      default = MingaEditor.Shell.Registry.default()
      Log.warning(:editor, "Default shell lookup failed: #{inspect(reason)}; using #{default.id}")
      default
  end

  @spec resolve_explicit_shell(atom()) :: MingaEditor.Shell.Entry.t()
  defp resolve_explicit_shell(id_or_module) do
    case resolve_shell_entry(id_or_module) do
      nil ->
        default = MingaEditor.Shell.Registry.default()

        Log.warning(
          :editor,
          "Requested shell #{inspect(id_or_module)} is not registered, using #{default.id}"
        )

        default

      entry ->
        entry
    end
  end

  @spec resolve_shell_id_or_module(atom()) :: MingaEditor.Shell.Entry.t()
  defp resolve_shell_id_or_module(id_or_module) do
    case resolve_shell_entry(id_or_module) do
      nil ->
        default = MingaEditor.Shell.Registry.default()

        Log.warning(
          :editor,
          "Configured default shell #{inspect(id_or_module)} is not registered, using #{default.id}"
        )

        default

      entry ->
        entry
    end
  end

  @spec resolve_shell_entry(atom()) :: MingaEditor.Shell.Entry.t() | nil
  defp resolve_shell_entry(id_or_module), do: MingaEditor.Shell.Registry.resolve(id_or_module)

  @spec init_shell_state(module(), keyword()) :: term()
  defp init_shell_state(MingaEditor.Shell.Traditional, opts) do
    MingaEditor.Shell.Traditional.State.install_tool_prompt_suppression(
      %MingaEditor.Shell.Traditional.State{},
      Keyword.get(opts, :suppress_tool_prompts, false)
    )
  end

  defp init_shell_state(module, opts) do
    module.init(opts)
  end
end
