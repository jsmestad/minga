defmodule Minga.Runtime.Supervisor do
  @moduledoc """
  Supervises the interactive editor runtime: watchdog, file watcher, and the editor core.

  Uses `one_for_one` so that each child restarts independently:

      Runtime.Supervisor (one_for_one)
      ├── MingaEditor.Watchdog          SIGUSR2 recovery (independent leaf)
      ├── Minga.FileWatcher             FSEvents/inotify watcher (independent leaf)
      ├── Minga.Frontend.WaitRequests   target-aware wait tracker (independent leaf)
      └── MingaEditor.Supervisor        Parser → Port → Renderer → Editor (rest_for_one)

  A FileWatcher, Watchdog, or WaitRequests crash restarts only that process. None cascades into MingaEditor.Supervisor or another independent leaf. The tight Parser → Port → Renderer → Editor cascade is handled internally by MingaEditor.Supervisor's own `rest_for_one` strategy.

  This supervisor is conditionally started: it only appears in the tree
  when the editor UI is active (not in test mode or headless operation).
  """

  use Supervisor

  @typedoc "Options for starting the runtime supervisor."
  @type start_opt ::
          {:name, GenServer.name()}
          | {:backend, MingaEditor.Frontend.Manager.backend()}
          | {:task_mcp, MingaEditor.TaskMCP.launch() | nil}

  @spec start_link([start_opt()]) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  @spec init(keyword()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(opts) do
    Minga.Telemetry.StartupTimer.mark(:runtime_init)
    backend = Keyword.get(opts, :backend, :tui)

    children = [
      # Watchdog starts first so it's ready to receive SIGUSR2 from the
      # moment the Editor boots. It's an independent leaf: its crash
      # restarts only itself under one_for_one.
      MingaEditor.Watchdog,
      # FileWatcher is a leaf: its ready event asks Editor to replay the current
      # watch authority after an independent restart. A filesystem watcher flake
      # therefore restarts only FileWatcher, not the renderer.
      Minga.FileWatcher,
      # Target-aware completion survives an Editor generation restart.
      Minga.Frontend.WaitRequests,
      # Editor.Supervisor groups the tightly-coupled render path with rest_for_one:
      # Parser crash → Port + Renderer restart, Port crash → Renderer + Editor restart.
      {MingaEditor.Supervisor, [backend: backend, task_mcp: Keyword.get(opts, :task_mcp)]}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
