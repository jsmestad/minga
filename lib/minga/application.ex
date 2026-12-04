defmodule Minga.Application do
  @moduledoc """
  The Minga OTP Application.

  Starts the supervision tree (the "Stamm") that manages all editor
  processes. The top-level supervisor uses `rest_for_one` so that a
  Foundation crash cascades to Services and the Editor, but not the
  other way around.

  ## Supervision Tree

      Minga.Supervisor (rest_for_one)
      ├── Minga.LoggerHandler.Supervisor (one_for_one)
      │   └── Minga.LoggerHandler.StderrRedirect (owns the standard error redirect)
      ├── Minga.Extension.ContributionCleanup (serialized cleanup-callback registration)
      ├── MingaEditor.Shell.Registry         (serialized shell publication)
      ├── MingaEditor.Input.HandlerRegistry  (serialized input-handler publication)
      ├── Minga.Foundation.Supervisor (rest_for_one)
      │   ├── Minga.Language.Registry
      │   ├── Minga.Extensions.LanguagePacks  (sync, no process)
      │   ├── Minga.Config.ThemeRegistry      (sole writer of theme registrations)
      │   ├── Minga.Extensions.ThemePacks     (sync, no process)
      │   ├── Minga.Events (Registry, :duplicate)
      │   ├── Minga.Config.Options
      │   ├── Minga.Keymap.Scope.Registry
      │   ├── Minga.Keymap.Active
      │   ├── Minga.Config.Hooks
      │   └── Minga.Config.Advice
      ├── Minga.Buffer.Registry (Registry, :unique)
      ├── Minga.Buffer.FileRegistry (Registry, :duplicate)
      ├── Minga.Buffer.SwapRegistry (Registry, :unique)
      ├── Minga.Buffer.Supervisor (DynamicSupervisor, one_for_one)
      ├── Minga.Log.MessagesBuffer           (singleton *Messages* buffer owner)
      ├── Minga.Services.Supervisor (rest_for_one)
      │   ├── Minga.Services.Independent (one_for_one)
      │   │   ├── Minga.Git.Tracker
      │   │   ├── Minga.CommandOutput.Registry
      │   │   ├── Minga.Eval.TaskSupervisor
      │   │   ├── Minga.Command.Registry
      │   │   └── Minga.Diagnostics
      │   ├── Minga.Extension.Registry
      │   ├── MingaEditor.Extension.Sidebar
      │   ├── Minga.Extension.ArtifactGenerationState
      │   ├── Minga.Extension.ArtifactAdmission
      │   ├── Minga.Extension.CodeLease
      │   ├── Minga.Extension.CallbackRegistry
      │   ├── Minga.Extension.InstanceRegistry
      │   ├── Minga.Extension.RootSupervisor
      │   │   └── Minga.Extension.Root(name) (rest_for_one)
      │   │       ├── Minga.Extension.RuntimeSupervisor(name)
      │   │       └── Minga.Extension.Instance(name)
      │   ├── MingaAgent.ProviderRegistry
      │   ├── MingaAgent.InferenceRouteRegistry
      │   ├── MingaAgent.ProviderPacks.Native
      │   ├── MingaAgent.Hooks.Registry
      │   ├── MingaAgent.MCP.ServerRegistry
      │   ├── MingaAgent.Skills.Registry
      │   ├── MingaEditor.Agent.SlashCommand.Registry
      │   ├── MingaEditor.Agent.SemanticUI.Registry
      │   ├── Minga.Config.Loader
      │   ├── Minga.Config.Writer
      │   ├── Minga.LSP.Supervisor
      │   ├── Minga.LSP.SyncServer
      │   ├── Minga.Project
      │   ├── MingaAgent.SessionManager
      │   └── MingaAgent.ReactiveDiagnostics
      ├── MingaAgent.Supervisor (DynamicSupervisor, one_for_one)
      ├── Minga.Runtime.Supervisor (one_for_one, conditional)
      │   ├── MingaEditor.Watchdog          (independent leaf)
      │   ├── Minga.FileWatcher              (independent leaf)
      │   └── MingaEditor.Supervisor (rest_for_one)
      │       ├── Minga.Parser.Pool (Minga.Parser.Worker × n)
      │       ├── MingaEditor.Frontend.Manager
      │       ├── MingaEditor.Renderer.Server
      │       └── MingaEditor
      ├── MingaAgent.ArtifactSupervisor (rest_for_one)
      │   ├── MingaAgent.ArtifactQuota
      │   ├── MingaAgent.ArtifactStores.Registry
      │   └── MingaAgent.ArtifactStores.StoreSupervisor
      └── Minga.SystemObserver               (always-on process observer)

  The standalone TUI launcher processes CLI arguments after the supervision tree is up.
  """

  use Application

  alias MingaAgent.SessionStore
  alias Minga.Config
  alias Minga.Telemetry.DevHandler
  alias Minga.Telemetry.StartupTimer
  alias Minga.Tool.Manager, as: ToolManager
  alias Minga.Language.Grammar

  @impl true
  @spec start(Application.start_type(), term()) :: {:ok, pid()} | {:error, term()}
  def start(_type, _args) do
    assert_expected_distribution_state!()

    # Info-only flags (--version/--help) must not boot the supervision tree.
    # Booting it spins up the event recorder, extensions, and watchdog just to
    # print a string, which can add seconds of startup. Short-circuit first.
    maybe_print_info_and_halt()

    # Reads this run's identity for its swap files once, here, so no later caller has to ask the OS.
    _this_run = Minga.Session.Swap.this_run()
    maybe_prepare_cli_startup()

    StartupTimer.start()

    # Create the log buffer ETS table owned by the supervisor process.
    # This table survives process crashes so LoggerHandler can queue messages
    # before Minga.Log.MessagesBuffer subscribes and drains it on init.
    Minga.LoggerHandler.ensure_buffer_table()
    Grammar.init_registry()
    DevHandler.attach()

    # Prepend managed tools bin directory to PATH so System.find_executable
    # discovers managed tools. Done before supervisors start so LSP and
    # formatter code can find tools immediately.
    tools_bin = ToolManager.bin_dir()
    File.mkdir_p!(tools_bin)
    current_path = System.get_env("PATH") || ""

    unless String.contains?(current_path, tools_bin) do
      System.put_env("PATH", "#{tools_bin}:#{current_path}")
    end

    # Install the :log_message broadcast handler before the supervision
    # tree starts so headless and pre-editor logs reach Minga.Log.MessagesBuffer
    # via the same path as logs from a running editor.
    Minga.LoggerHandler.install_messages_handler()
    store_startup_safe_mode()

    StartupTimer.mark(:pre_supervisor_setup)

    minimal? = minimal_mode?()

    base_children =
      [
        # The holder of the standard error redirect has its own supervisor.
        # This tree is rest_for_one: a holder restarting directly under it would take every later child.
        %{
          id: Minga.LoggerHandler.Supervisor,
          start:
            {Supervisor, :start_link,
             [
               [Minga.LoggerHandler.StderrRedirect],
               [strategy: :one_for_one, name: Minga.LoggerHandler.Supervisor]
             ]},
          type: :supervisor
        },
        # Shell.Registry, HandlerRegistry, Foundation registries, and bundled
        # packs register cleanup callbacks while they start.
        Minga.Extension.ContributionCleanup,
        MingaEditor.Shell.Registry,
        MingaEditor.Input.HandlerRegistry,
        Minga.Foundation.Supervisor,
        {Registry, keys: :unique, name: Minga.Buffer.Registry},
        {Registry, keys: :duplicate, name: Minga.Buffer.FileRegistry},
        {Registry, keys: :unique, name: Minga.Buffer.SwapRegistry},
        {DynamicSupervisor, name: Minga.Buffer.Supervisor, strategy: :one_for_one},
        Minga.Log.MessagesBuffer
      ] ++
        if minimal? do
          []
        else
          [
            {Minga.Services.Supervisor, startup_directory: startup_workspace_directory()},
            MingaAgent.Supervisor
          ]
        end

    editor_children =
      if start_editor?() do
        backend = Application.get_env(:minga, :backend, :tui)

        task_mcp =
          if backend in [:gui, :tui] and not minimal?, do: MingaEditor.TaskMCP.source_launch()

        [
          # Runtime.Supervisor wraps Watchdog, FileWatcher, and Editor.Supervisor
          # under one_for_one so leaf processes restart independently. A FileWatcher
          # crash restarts only FileWatcher, not the renderer.
          {Minga.Runtime.Supervisor, [backend: backend, task_mcp: task_mcp]}
        ]
      else
        []
      end

    artifact_children = if minimal?, do: [], else: [MingaAgent.ArtifactSupervisor]

    # Artifact storage starts after sessions and editor runtime. Its internal
    # rest-for-one restarts quota/registry/store actors together without a
    # storage failure restarting an editor or agent session.
    children =
      base_children ++
        Enum.concat(editor_children, artifact_children ++ [Minga.SystemObserver])

    opts = [strategy: :rest_for_one, name: Minga.Supervisor]
    StartupTimer.mark(:children_built)
    result = Supervisor.start_link(children, opts)
    StartupTimer.mark(:supervision_tree_started)

    unless minimal? do
      if match?({:ok, _}, result) do
        Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, &prune_old_sessions/0)
      end
    end

    unless start_editor?() do
      StartupTimer.mark(:app_start_complete)
      StartupTimer.report()
    end

    if cli_boot?() and match?({:ok, _}, result) do
      if minimal? do
        Task.start_link(fn -> Minga.CLI.start_from_cli() end)
      else
        Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
          Minga.CLI.start_from_cli()
        end)
      end
    end

    result
  end

  @impl true
  @spec prep_stop(term()) :: term()
  def prep_stop(state) do
    Minga.Frontend.WaitRequests.accept_all()

    case Minga.Frontend.WaitRequests.await_acknowledgements(2_000) do
      :ok ->
        :ok

      {:error, :timeout} ->
        Minga.Log.warning(:editor, "Timed out waiting for native IPC completion acknowledgements")
    end

    state
  end

  @impl true
  @spec stop(term()) :: :ok
  def stop(_state) do
    # Mark the session as cleanly shut down so the next launch
    # knows this wasn't a crash.
    # Uses the default session dir (same as Editor.Supervisor). Application.stop
    # has no access to the Editor's runtime state, so it can't use an injected path.
    Minga.Session.mark_clean_shutdown()
    Minga.Remote.ControlEndpoint.clear_current_node()

    # Clean shutdown: restore the default console logger and stderr device.
    # This only runs when the application is stopping gracefully, not on
    # Editor crashes (where the LoggerHandler stays installed so crash
    # reports flow through the ETS buffer and get replayed on restart).
    Logger.flush()

    case :logger.get_handler_config(:minga_messages) do
      {:ok, _} -> Minga.LoggerHandler.uninstall()
      _ -> :ok
    end

    case Minga.DebugLog.stop() do
      :ok ->
        :ok

      {:error, reason} ->
        IO.puts(:stderr, "Failed to stop debug log during shutdown: #{inspect(reason)}")
    end

    :ok
  end

  @spec assert_expected_distribution_state!() :: :ok
  defp assert_expected_distribution_state! do
    case ensure_expected_distribution_state() do
      :ok ->
        :ok

      {:error, :unexpected_distribution} ->
        raise "refusing local GUI/TUI startup because Erlang distribution was enabled before application boot"
    end
  end

  @doc "Rejects inherited distribution for launch modes that explicitly require a local VM."
  @spec ensure_expected_distribution_state(boolean(), String.t() | nil) ::
          :ok | {:error, :unexpected_distribution}
  def ensure_expected_distribution_state(
        node_alive? \\ Node.alive?(),
        expectation \\ System.get_env("MINGA_EXPECT_DISTRIBUTION")
      )

  def ensure_expected_distribution_state(true, "0"), do: {:error, :unexpected_distribution}
  def ensure_expected_distribution_state(_node_alive?, _expectation), do: :ok

  @spec maybe_print_info_and_halt() :: :ok
  defp maybe_print_info_and_halt do
    if standalone_cli?() do
      case Minga.CLI.info_flag_output(Minga.CLI.argv()) do
        {:ok, message} ->
          IO.puts(message)
          System.halt(0)

        :none ->
          :ok
      end
    else
      :ok
    end
  rescue
    # Never let argument inspection break startup; fall through to normal boot,
    # but leave a breadcrumb in case this ever misfires.
    error ->
      Minga.Log.debug(:editor, "info-flag short-circuit skipped: #{inspect(error)}")
      :ok
  end

  @spec start_editor?() :: boolean()
  defp start_editor? do
    Application.get_env(:minga, :start_editor, false)
  end

  @spec startup_workspace_directory() :: String.t() | nil
  defp startup_workspace_directory do
    if start_editor?() and is_nil(Minga.CLI.startup_file()), do: Minga.CLI.startup_project_root()
  end

  @spec maybe_prepare_cli_startup() :: :ok
  defp maybe_prepare_cli_startup do
    if cli_boot?() do
      Minga.CLI.prepare_startup(Minga.CLI.argv(), boot_launch())
    else
      :ok
    end
  end

  # How this VM was started decides what a start without a file or folder opens.
  # A source launcher records its launch before the application starts, and that record stands.
  # The standalone terminal release is a terminal command. Otherwise the app started the VM: no directory was chosen.
  @spec boot_launch() :: Minga.CLI.launch()
  defp boot_launch do
    case Application.get_env(:minga, :cli_launch) do
      nil -> if standalone_cli?(), do: Minga.CLI.terminal_launch(), else: :app
      recorded -> recorded
    end
  end

  @spec cli_boot?() :: boolean()
  defp cli_boot? do
    standalone_cli?() or System.get_env("MINGA_PORT_MODE") == "connected"
  end

  @spec standalone_cli?() :: boolean()
  defp standalone_cli? do
    System.get_env("MINGA_STANDALONE_TUI") == "1"
  end

  @spec minimal_mode?() :: boolean()
  defp minimal_mode? do
    Application.get_env(:minga, :minimal_mode, false) or standalone_minimal?()
  end

  @spec store_startup_safe_mode() :: :ok
  defp store_startup_safe_mode do
    if Minga.SafeMode.active?() do
      Minga.SafeMode.put(true)
    end

    :ok
  rescue
    _ -> :ok
  end

  @spec standalone_minimal?() :: boolean()
  defp standalone_minimal? do
    Minga.CLI.minimal_args?(Minga.CLI.argv())
  rescue
    _ -> false
  end

  @spec prune_old_sessions() :: :ok
  defp prune_old_sessions do
    retention_days = Config.get(:agent_session_retention_days)

    pruned = SessionStore.prune(retention_days)

    if pruned > 0 do
      Minga.Log.info(
        :agent,
        "[Agent] pruned #{pruned} sessions older than #{retention_days} days"
      )
    end

    :ok
  end
end
