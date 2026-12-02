defmodule Minga.Session.EventRecorder do
  @moduledoc """
  Persistent event recorder for the editor's event stream.

  Subscribes to `Minga.Events` topics and writes selected events to an
  append-only SQLite database via exqlite. The recorder is a write-only
  GenServer: it receives events via cast (never blocking the broadcaster)
  and writes them to the database synchronously within its own process.

  By default only low-volume lifecycle events are persisted (see
  `@default_persisted_topics`). High-volume events like `:buffer_changed`
  and `:mode_changed` are still broadcast normally but not written to
  SQLite. Set `:event_persist_all` to persist everything for diagnostics.

  Downstream features query the database through `Minga.Session.EventRecorder.Store`
  using separate read connections, which WAL mode supports without blocking
  the writer.

  ## Retention

  A periodic sweep deletes events older than the configured retention
  window (`:event_retention_days`) and enforces the `:event_size_cap_mb`
  hard size limit. The first sweep runs a few seconds after boot so even
  short-lived CLI invocations get a chance to prune; subsequent sweeps
  run once per hour.

  ## Startup and health checks

  The database is a side-car: opening it is the only synchronous step in
  `init/1`, and that is O(1) (it only reads the file header). A structural
  integrity check is O(database size) and must never sit on the startup
  path, so it runs asynchronously a few seconds after boot on a separate
  connection. If the async check reports corruption, the recorder recreates
  the database. The check defaults to `:quick` (see
  `Store.integrity_check/2`) and can be disabled with `health_check: :none`.

  ## Supervision

  Lives in `Services.Independent` under `one_for_one`. A crash restarts
  only the recorder, which re-subscribes to Events and reconnects to
  SQLite in `init/1`.
  """

  use GenServer

  alias Minga.Events
  alias Minga.Session.EventRecorder.EventRecord
  alias Minga.Session.EventRecorder.Store
  alias Minga.Config
  alias Minga.Log

  @db_filename "events.db"
  @retention_sweep_interval_ms :timer.hours(1)
  @initial_retention_sweep_delay_ms :timer.seconds(5)
  @health_check_delay_ms :timer.seconds(10)
  @default_health_check :quick

  @subscribed_topics [
    :buffer_saved,
    :buffer_opened,
    :buffer_closed,
    :buffer_changed,
    :mode_changed,
    :git_status_changed,
    :project_rebuilt,
    :command_done
  ]

  @default_persisted_topics [
    :buffer_saved,
    :buffer_opened,
    :buffer_closed,
    :git_status_changed,
    :project_rebuilt,
    :command_done
  ]

  # ── State ─────────────────────────────────────────────────────────────

  defmodule State do
    @moduledoc false
    @enforce_keys [:path]
    defstruct [
      :db,
      :path,
      :retention_days,
      :sweep_ref,
      persist_all: false,
      size_cap_bytes: 0,
      pending_events: []
    ]

    @type t :: %__MODULE__{
            db: Exqlite.Sqlite3.db() | nil,
            path: String.t(),
            retention_days: pos_integer(),
            sweep_ref: reference() | nil,
            persist_all: boolean(),
            size_cap_bytes: non_neg_integer(),
            pending_events: [EventRecord.t()]
          }
  end

  # ── Client API ────────────────────────────────────────────────────────

  @doc "Starts the event recorder."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Returns the database path for the given options.

  Used by downstream features to open read connections.
  """
  @spec db_path(keyword()) :: String.t()
  def db_path(opts \\ []) do
    dir =
      Keyword.get_lazy(opts, :db_dir, fn ->
        Path.join(System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share"), "minga")
      end)

    Path.join(dir, @db_filename)
  end

  @doc """
  Opens a read-only connection to the event database.

  Downstream features use this to query events without going through
  the recorder GenServer. WAL mode allows concurrent reads.
  """
  @spec open_read_connection(keyword()) :: {:ok, Store.db()} | {:error, term()}
  def open_read_connection(opts \\ []) do
    path = db_path(opts)

    if File.exists?(path) do
      Store.open(path)
    else
      {:error, :database_not_found}
    end
  end

  # ── GenServer callbacks ───────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, State.t(), {:continue, {:open_db, keyword()}}}
  def init(opts) do
    db_dir =
      Keyword.get_lazy(opts, :db_dir, fn ->
        Path.join(System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share"), "minga")
      end)

    retention_days =
      Keyword.get_lazy(opts, :retention_days, fn ->
        Config.get(:event_retention_days)
      end)

    persist_all =
      Keyword.get_lazy(opts, :persist_all, fn ->
        Config.get(:event_persist_all)
      end)

    size_cap_mb =
      Keyword.get_lazy(opts, :size_cap_mb, fn ->
        Config.get(:event_size_cap_mb)
      end)

    path = Path.join(db_dir, @db_filename)

    if Keyword.get(opts, :subscribe, true), do: subscribe_to_events()

    {:ok,
     %State{
       path: path,
       retention_days: retention_days,
       persist_all: persist_all,
       size_cap_bytes: size_cap_mb * 1_048_576
     }, {:continue, {:open_db, opts}}}
  end

  @impl true
  def handle_continue({:open_db, opts}, state) do
    case open_or_recreate(state.path) do
      {:ok, db} ->
        sweep_ref = schedule_initial_retention_sweep(opts)
        schedule_health_check(Keyword.get(opts, :health_check, @default_health_check), opts)
        Log.info(:editor, "[EventRecorder] started, logging to #{state.path}")

        buffered = Enum.reverse(state.pending_events)
        Enum.each(buffered, fn record -> Store.insert(db, record) end)

        {:noreply, %{state | db: db, sweep_ref: sweep_ref, pending_events: []}}

      {:error, reason} ->
        Log.warning(:editor, "[EventRecorder] failed to open database: #{inspect(reason)}")
        {:stop, reason, state}
    end
  end

  @impl true
  def handle_info({:minga_event, topic, payload}, %State{db: nil} = state) do
    if persist_event?(topic, state) do
      record = build_record(topic, payload)
      {:noreply, %{state | pending_events: [record | state.pending_events]}}
    else
      {:noreply, state}
    end
  end

  def handle_info({:minga_event, topic, payload}, state) do
    if persist_event?(topic, state) do
      record = build_record(topic, payload)

      case Store.insert(state.db, record) do
        :ok ->
          :ok

        {:error, reason} ->
          Log.warning(
            :editor,
            "[EventRecorder] failed to write event: #{inspect(reason)}"
          )
      end
    end

    {:noreply, state}
  end

  def handle_info(:retention_sweep, state) do
    run_time_retention(state)
    run_size_cap_enforcement(state)

    sweep_ref = schedule_retention_sweep()
    {:noreply, %{state | sweep_ref: sweep_ref}}
  end

  # Run the integrity check off the recorder process on its own connection so
  # a multi-second check on a large database never blocks event writes.
  def handle_info({:run_health_check, mode}, state) do
    parent = self()
    path = state.path

    Task.start(fn ->
      send(parent, {:health_check_result, run_health_check(path, mode)})
    end)

    {:noreply, state}
  end

  def handle_info({:health_check_result, :healthy}, state) do
    {:noreply, state}
  end

  # The check ran on a separate connection that failed to open. The writer's
  # own connection is still valid, so this is almost always transient (e.g. an
  # fd limit), not corruption. Log and leave the database intact: recreating
  # here on a false positive would delete the user's event history.
  def handle_info({:health_check_result, {:check_failed, reason}}, state) do
    Log.warning(
      :editor,
      "[EventRecorder] health check could not open a read connection: " <>
        "#{inspect(reason)} (leaving database intact)"
    )

    {:noreply, state}
  end

  def handle_info({:health_check_result, {:corrupt, messages}}, state) do
    Log.warning(
      :editor,
      "[EventRecorder] integrity check failed: #{inspect(messages)}, recreating database"
    )

    Store.close(state.db)

    case recreate(state.path) do
      {:ok, db} ->
        {:noreply, %{state | db: db}}

      {:error, reason} ->
        {:stop, reason, state}
    end
  end

  def handle_info(:deferred_vacuum, state) do
    case Store.vacuum(state.db) do
      :ok ->
        :ok

      {:error, reason} ->
        Log.warning(
          :editor,
          "[EventRecorder] VACUUM failed: #{inspect(reason)}"
        )
    end

    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, %State{db: nil}), do: :ok

  def terminate(_reason, state) do
    Store.close(state.db)
    :ok
  end

  # ── Private helpers ───────────────────────────────────────────────────

  @spec persist_event?(Events.topic(), State.t()) :: boolean()
  defp persist_event?(_topic, %State{persist_all: true}), do: true
  defp persist_event?(topic, _state), do: topic in @default_persisted_topics

  @spec run_time_retention(State.t()) :: :ok
  defp run_time_retention(state) do
    cutoff = DateTime.add(DateTime.utc_now(), -state.retention_days, :day)

    case Store.delete_before(state.db, cutoff) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        Log.info(:editor, "[EventRecorder] retention sweep deleted #{count} events")

      {:error, reason} ->
        Log.warning(
          :editor,
          "[EventRecorder] retention sweep failed: #{inspect(reason)}"
        )
    end
  end

  @spec run_size_cap_enforcement(State.t()) :: :ok
  defp run_size_cap_enforcement(%State{size_cap_bytes: 0}), do: :ok

  defp run_size_cap_enforcement(state) do
    total = Store.total_file_size(state.path)

    if total > state.size_cap_bytes do
      enforce_size_cap(state, total)
      send(self(), :deferred_vacuum)
    end

    :ok
  end

  @spec enforce_size_cap(State.t(), non_neg_integer()) :: :ok
  defp enforce_size_cap(state, total) do
    target = div(state.size_cap_bytes * 3, 4)

    case Store.count(state.db) do
      {:ok, row_count} ->
        keep = max(div(row_count * target, total), 100)

        case Store.delete_oldest(state.db, keep) do
          {:ok, deleted} when deleted > 0 ->
            Log.info(
              :editor,
              "[EventRecorder] size cap pruned #{deleted} events (#{format_mb(total)} -> target #{format_mb(target)})"
            )

          {:ok, _} ->
            :ok

          {:error, reason} ->
            Log.warning(
              :editor,
              "[EventRecorder] size cap enforcement failed: #{inspect(reason)}"
            )
        end

      {:error, reason} ->
        Log.warning(
          :editor,
          "[EventRecorder] size cap enforcement failed: #{inspect(reason)}"
        )
    end
  end

  @spec format_mb(non_neg_integer()) :: String.t()
  defp format_mb(bytes), do: "#{Float.round(bytes / 1_048_576, 1)} MiB"

  @spec subscribe_to_events() :: :ok
  defp subscribe_to_events do
    Enum.each(@subscribed_topics, &Events.subscribe/1)
  end

  @spec schedule_initial_retention_sweep(keyword()) :: reference()
  defp schedule_initial_retention_sweep(opts) do
    delay = Keyword.get(opts, :initial_sweep_delay_ms, @initial_retention_sweep_delay_ms)
    Process.send_after(self(), :retention_sweep, delay)
  end

  @spec schedule_retention_sweep() :: reference()
  defp schedule_retention_sweep do
    Process.send_after(self(), :retention_sweep, @retention_sweep_interval_ms)
  end

  @spec schedule_health_check(:quick | :full | :none, keyword()) :: reference() | :ok
  defp schedule_health_check(:none, _opts), do: :ok

  defp schedule_health_check(mode, opts) when mode in [:quick, :full] do
    delay = Keyword.get(opts, :health_check_delay_ms, @health_check_delay_ms)
    Process.send_after(self(), {:run_health_check, mode}, delay)
  end

  @spec run_health_check(String.t(), :quick | :full) ::
          :healthy | {:corrupt, [String.t()]} | {:check_failed, term()}
  defp run_health_check(path, mode) do
    case Store.open_readonly(path) do
      {:ok, db} ->
        result = Store.integrity_check(db, mode)
        Store.close(db)

        case result do
          # Only an actual integrity-check failure means corruption. Failing to
          # open the connection is reported separately so we never recreate the
          # database on a transient open error.
          {:ok, :healthy} -> :healthy
          {:error, messages} -> {:corrupt, messages}
        end

      {:error, reason} ->
        {:check_failed, reason}
    end
  end

  @spec open_or_recreate(String.t()) :: {:ok, Store.db()} | {:error, term()}
  defp open_or_recreate(path) do
    case Store.open(path) do
      {:ok, db} ->
        {:ok, db}

      {:error, reason} ->
        # The file exists but can't be opened (e.g., garbage data that
        # isn't a valid SQLite header). Delete and try fresh. Structural
        # corruption that only surfaces under a full scan is caught later
        # by the async health check, off the startup path.
        if File.exists?(path) do
          Log.warning(
            :editor,
            "[EventRecorder] database unreadable: #{inspect(reason)}, recreating"
          )

          recreate(path)
        else
          {:error, reason}
        end
    end
  end

  @spec recreate(String.t()) :: {:ok, Store.db()} | {:error, term()}
  defp recreate(path) do
    File.rm(path)
    File.rm(path <> "-wal")
    File.rm(path <> "-shm")
    Store.open(path)
  end

  @spec build_record(Events.topic(), Events.payload()) :: EventRecord.t()
  defp build_record(topic, payload) do
    now_mono = System.monotonic_time(:microsecond)
    now_wall = DateTime.utc_now()

    {source, scope, extra} = extract_event_data(topic, payload)

    %EventRecord{
      timestamp: now_mono,
      wall_clock: now_wall,
      source: source,
      scope: scope,
      event_type: topic,
      payload: extra
    }
  end

  @spec extract_event_data(Events.topic(), Events.payload()) ::
          {String.t(), EventRecord.scope(), map()}
  defp extract_event_data(:buffer_saved, %Events.BufferEvent{path: path, author: author}) do
    {saved_by(author), {:buffer, path}, %{"path" => path}}
  end

  defp extract_event_data(:buffer_opened, %Events.BufferEvent{path: path}) do
    {"user", {:buffer, path}, %{"path" => path}}
  end

  defp extract_event_data(:buffer_closed, %Events.BufferClosedEvent{path: path}) do
    path_str = if is_binary(path), do: path, else: inspect(path)
    {"user", {:buffer, path_str}, %{"path" => path_str}}
  end

  defp extract_event_data(:buffer_changed, %Events.BufferChangedEvent{
         buffer: buffer,
         source: source
       }) do
    source_str = EventRecord.encode_source(source)
    # Scope is the buffer, but we don't have the path readily here.
    # Use the pid as a string identifier for now; downstream features
    # that need the path can join with buffer_opened events.
    scope = {:buffer, inspect(buffer)}
    {source_str, scope, %{}}
  end

  defp extract_event_data(:mode_changed, %Events.ModeEvent{old: old, new: new}) do
    {"user", :global, %{"old" => Atom.to_string(old), "new" => Atom.to_string(new)}}
  end

  defp extract_event_data(:git_status_changed, %Events.GitStatusEvent{
         git_root: root,
         branch: branch
       }) do
    {"system", :global, %{"git_root" => root, "branch" => branch}}
  end

  defp extract_event_data(:project_rebuilt, %Events.ProjectRebuiltEvent{root: root}) do
    {"system", :global, %{"root" => root}}
  end

  defp extract_event_data(:command_done, %Events.CommandDoneEvent{
         name: name,
         exit_code: exit_code
       }) do
    {"system", :global, %{"command" => name, "exit_code" => exit_code}}
  end

  defp extract_event_data(topic, _payload) do
    {"unknown", :global, %{"topic" => Atom.to_string(topic)}}
  end

  # Who wrote a saved file: you, or Minga (with its task and step when it has one).
  @spec saved_by(Events.BufferEvent.author()) :: String.t()
  defp saved_by(:you), do: "user"
  defp saved_by(:minga), do: "minga"
  defp saved_by(key), do: EventRecord.encode_source(key)
end
