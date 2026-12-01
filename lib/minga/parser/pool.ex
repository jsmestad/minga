defmodule Minga.Parser.Pool do
  @moduledoc """
  Supervises the parser programs: a fixed number of `Minga.Parser.Worker` processes, each owning one `minga-parser` Port.

  Several programs let several buffers parse at once, and a grammar that kills its program costs only the buffers on that program. `Minga.Parser.Manager` routes every call: a buffer always reaches the worker `Minga.Parser.Manager.worker_for/2` picks, so no assignment table exists.

  The pool size is read once, when the pool starts: the `:size` option, or `config :minga, parser_pool_size`, or `default_size/0`. Worker `i` is registered as `worker_name(pool_name, i)`, and only worker 0 announces grammar loads.

  The strategy is `one_for_all` with no restarts. A parser program that dies or stalls is handled inside its worker, which restarts its Port. An Elixir crash in a worker loses every worker's registrations, so it takes the whole pool down and escalates to `MingaEditor.Supervisor`, whose `rest_for_one` restarts the Editor, which registers and subscribes again.

  The names of a pool's workers are published in `:persistent_term` under the pool's name and its pid when it starts, so routing a call costs no message. They stay there after the pool stops: a pool started again under the same name publishes the same names, which costs nothing, and a lone worker started under that name removes them (`forget/1`). A start that finds the name taken changes nothing. The pid-keyed entry is never erased; a stopped pool leaves one small tuple behind, because a supervisor has no stop hook to erase it from.
  """

  use Supervisor

  alias Minga.Parser.Worker

  @max_default_size 4

  @typedoc "Options: the pool's registered name, its size, and the options every worker is started with."
  @type start_opt :: {:name, atom()} | {:size, pos_integer()} | Worker.start_opt()

  @doc "Starts the pool and its workers."
  @spec start_link([start_opt()]) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, Minga.Parser.Manager)
    size = Keyword.get_lazy(opts, :size, &configured_size/0)

    # Published before the name is registered, so a caller never mistakes the supervisor for a worker, but never over a
    # running process: a start that fails because the name is taken must not change that pool's routing.
    case Process.whereis(name) do
      nil ->
        :ok = :persistent_term.put({__MODULE__, name}, worker_names(name, size))
        Supervisor.start_link(__MODULE__, Keyword.merge(opts, name: name, size: size), name: name)

      pid ->
        {:error, {:already_started, pid}}
    end
  end

  @doc "The pool size when none is configured: half the schedulers, at least 1 and at most 4."
  @spec default_size() :: pos_integer()
  def default_size, do: System.schedulers_online() |> div(2) |> max(1) |> min(@max_default_size)

  @doc "The registered name of worker `index` in the pool named `pool`."
  @spec worker_name(atom(), non_neg_integer()) :: atom()
  def worker_name(pool, index) when is_atom(pool) and is_integer(index) and index >= 0,
    do: Module.concat(pool, "Worker#{index}")

  @doc """
  Returns the workers a server name routes to, in index order.

  A pool's name or pid yields its workers. Anything else, such as the name or pid of a lone `Minga.Parser.Worker`, is one worker.
  """
  @spec workers(GenServer.server()) :: tuple()
  def workers(server) when is_atom(server) or is_pid(server),
    do: :persistent_term.get({__MODULE__, server}, {server})

  def workers(server), do: {server}

  @doc "Returns the pids of the running workers a server routes to, in index order."
  @spec worker_pids(GenServer.server()) :: [pid()]
  def worker_pids(server) do
    server
    |> workers()
    |> Tuple.to_list()
    |> Enum.flat_map(fn worker ->
      case GenServer.whereis(worker) do
        pid when is_pid(pid) -> [pid]
        _not_running -> []
      end
    end)
  end

  @doc "Removes the published workers of a pool named `name`, so a lone worker can take the name."
  @spec forget(GenServer.name()) :: :ok
  def forget(name) when is_atom(name) do
    _erased = :persistent_term.erase({__MODULE__, name})
    :ok
  end

  def forget(_name), do: :ok

  @impl true
  @spec init(keyword()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(opts) do
    {name, opts} = Keyword.pop!(opts, :name)
    {size, worker_opts} = Keyword.pop!(opts, :size)
    names = worker_names(name, size)

    # The name is this process's now; publishing again covers a start that raced another for the name.
    :ok = :persistent_term.put({__MODULE__, name}, names)
    :ok = :persistent_term.put({__MODULE__, self()}, names)

    children =
      names
      |> Tuple.to_list()
      |> Enum.with_index()
      |> Enum.map(fn {worker, index} ->
        Supervisor.child_spec(
          {Worker, [name: worker, index: index, peers: names] ++ worker_opts},
          id: index
        )
      end)

    Supervisor.init(children, strategy: :one_for_all, max_restarts: 0)
  end

  @spec worker_names(atom(), pos_integer()) :: tuple()
  defp worker_names(name, size),
    do: 0..(size - 1) |> Enum.map(&worker_name(name, &1)) |> List.to_tuple()

  @spec configured_size() :: pos_integer()
  defp configured_size do
    case Application.get_env(:minga, :parser_pool_size) do
      size when is_integer(size) and size > 0 -> size
      _unset -> default_size()
    end
  end
end
