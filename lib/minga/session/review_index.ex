defmodule Minga.Session.ReviewIndex do
  @moduledoc """
  Lists, for one project, the files that hold unreviewed Minga changes, so the review and the modeline's count include files nobody has opened since a restart.

  One index runs per project root, under `Minga.Session.ReviewIndex.Supervisor`. It is derived and never the authority: the review records in the session store decide (`Minga.Session.Swap.Recovery.unreviewed_files/1`), the index is rebuilt from them when it starts, and it reads one file's records again after each `:buffer_saved`, `:buffer_review_changed` and `:content_replaced` event for a file in its project, and every listed file's after a `:buffer_path_changed`. A buffer writes its record before it publishes either event, so the index reads what the event announced.

  Reads never wait on the index process: the list lives in an ETS table the index owns, found through `Minga.Session.ReviewIndex.Registry`. `files/2` and `count/2` read it from any process, so a renderer or a picker source can call them on every frame or keystroke. Each change to the list is announced as `:review_index_changed` with a `Minga.Session.ReviewIndex.ChangedEvent`, so a reader can redraw.

  ADR-0012, decision 7.
  """

  use GenServer

  alias Minga.Events
  alias Minga.Session.ReviewIndex.ChangedEvent
  alias Minga.Session.Swap.Recovery

  @registry Minga.Session.ReviewIndex.Registry
  @supervisor Minga.Session.ReviewIndex.Supervisor

  @typedoc """
  Options. `:registry` and `:supervisor` name where indexes are registered and supervised. `:events_registry` is the event bus the index listens and announces on. `:swap_opts` are passed to `Minga.Session.Swap.Recovery` when the index reads records, such as `:swap_dir`.
  """
  @type option ::
          {:registry, atom()}
          | {:supervisor, atom()}
          | {:events_registry, Events.registry()}
          | {:swap_opts, [Recovery.option()]}

  @typep state :: %{
           root: String.t(),
           table: :ets.tid(),
           events_registry: Events.registry(),
           swap_opts: [Recovery.option()]
         }

  @doc "Starts the index of `root`. Use `ensure_started/2` instead, so that each project has one."
  @spec start_link({String.t(), [option()]}) :: GenServer.on_start()
  def start_link({root, opts}) when is_binary(root),
    do: GenServer.start_link(__MODULE__, {root, opts})

  @doc false
  @spec child_spec({String.t(), [option()]}) :: Supervisor.child_spec()
  def child_spec({root, _opts} = arg) do
    %{id: {__MODULE__, root}, start: {__MODULE__, :start_link, [arg]}, restart: :transient}
  end

  @doc """
  Starts the index of the project at `root` unless it runs already, and waits until it has read the records.
  """
  @spec ensure_started(String.t(), [option()]) :: {:ok, pid()} | {:error, term()}
  def ensure_started(root, opts \\ []) when is_binary(root) do
    root = key(root)

    case lookup(root, opts) do
      {pid, _table} ->
        {:ok, pid}

      nil ->
        supervisor = Keyword.get(opts, :supervisor, @supervisor)

        case DynamicSupervisor.start_child(supervisor, {__MODULE__, {root, opts}}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_registered, pid}} -> {:ok, pid}
          {:error, _reason} = error -> error
        end
    end
  end

  @doc """
  The files of the project at `root` with unreviewed Minga changes, as absolute paths in sorted order.

  Empty when no index runs for `root`. Reads without calling the index, so it is safe on the render path.
  """
  @spec files(String.t(), [option()]) :: [String.t()]
  def files(root, opts \\ []) when is_binary(root) do
    case lookup(key(root), opts) do
      {_pid, table} -> table |> safe_select() |> Enum.sort()
      nil -> []
    end
  end

  @doc "How many files of the project at `root` hold unreviewed Minga changes. Zero when no index runs for `root`."
  @spec count(String.t(), [option()]) :: non_neg_integer()
  def count(root, opts \\ []) when is_binary(root) do
    case lookup(key(root), opts) do
      {_pid, table} -> safe_size(table)
      nil -> 0
    end
  end

  @spec lookup(String.t(), [option()]) :: {pid(), :ets.tid()} | nil
  defp lookup(root, opts) do
    case Registry.lookup(Keyword.get(opts, :registry, @registry), root) do
      [{pid, table}] -> {pid, table}
      [] -> nil
    end
  end

  # The owner can exit between the lookup and the read; its list went with it.
  @spec safe_select(:ets.tid()) :: [String.t()]
  defp safe_select(table) do
    :ets.select(table, [{{:"$1"}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  @spec safe_size(:ets.tid()) :: non_neg_integer()
  defp safe_size(table) do
    case :ets.info(table, :size) do
      :undefined -> 0
      size -> size
    end
  end

  @spec key(String.t()) :: String.t()
  defp key(root), do: Path.expand(root)

  # ── Server ─────────────────────────────────────────────────────────────

  @impl true
  @spec init({String.t(), [option()]}) :: {:ok, state()} | {:stop, term()}
  def init({root, opts}) do
    table = :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])

    case Registry.register(Keyword.get(opts, :registry, @registry), root, table) do
      {:ok, _owner} ->
        events_registry = Keyword.get(opts, :events_registry, Events.default_registry())
        :ok = Events.subscribe(:buffer_saved, events_registry)
        :ok = Events.subscribe(:buffer_review_changed, events_registry)

        # A reload from disk rewrites the record without a save, and a rename moves it away from the old path.
        :ok = Events.subscribe(:content_replaced, events_registry)
        :ok = Events.subscribe(:buffer_path_changed, events_registry)

        state = %{
          root: root,
          table: table,
          events_registry: events_registry,
          swap_opts: Keyword.get(opts, :swap_opts, [])
        }

        # Subscribed first, so a save during the rebuild is read again after it.
        {:ok, rebuild(state)}

      {:error, {:already_registered, pid}} ->
        {:stop, {:already_registered, pid}}
    end
  end

  @impl true
  def handle_info({:minga_event, topic, %Events.BufferEvent{path: path}}, state)
      when topic in [:buffer_saved, :buffer_review_changed, :content_replaced] and is_binary(path) do
    {:noreply, refresh(state, path)}
  end

  # The event names only the new path, so every listed file is read again: the old one may have lost its record.
  def handle_info({:minga_event, :buffer_path_changed, %Events.BufferEvent{path: path}}, state)
      when is_binary(path) do
    listed = :ets.select(state.table, [{{:"$1"}, [], [:"$1"]}])
    {:noreply, Enum.reduce([path | listed], state, &refresh(&2, &1))}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @spec rebuild(state()) :: state()
  defp rebuild(state) do
    files =
      Recovery.unreviewed_files(Keyword.put(state.swap_opts, :scope, {:project, state.root}))

    :ets.insert(state.table, Enum.map(files, &{&1}))
    if files != [], do: announce(state)
    state
  end

  @spec refresh(state(), String.t()) :: state()
  defp refresh(state, path) do
    if Recovery.in_project?(path, state.root),
      do: update(state, path, Recovery.unreviewed_file?(path, state.swap_opts))

    state
  end

  @spec update(state(), String.t(), boolean()) :: :ok
  defp update(state, path, unreviewed?) do
    case {unreviewed?, :ets.member(state.table, path)} do
      {true, false} ->
        :ets.insert(state.table, {path})
        announce(state)

      {false, true} ->
        :ets.delete(state.table, path)
        announce(state)

      _unchanged ->
        :ok
    end
  end

  @spec announce(state()) :: :ok
  defp announce(state) do
    event = %ChangedEvent{root: state.root, count: :ets.info(state.table, :size)}
    Events.broadcast(:review_index_changed, event, state.events_registry)
  end
end
