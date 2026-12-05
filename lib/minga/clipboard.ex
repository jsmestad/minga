defmodule Minga.Clipboard do
  @moduledoc """
  Owns the editor's general system clipboard operations.

  Writes are admitted in order and run one at a time off the caller's process.
  While a write is outstanding, reads return the most recently admitted text,
  including an empty string. Once writes settle, reads consult the system again
  so copying in another application takes precedence.

  The configured backend implements `Minga.Clipboard.Behaviour`.
  """
  use GenServer

  @typedoc "Result of a clipboard read."
  @type read_result :: String.t() | nil

  @typedoc "Result of a clipboard write."
  @type write_result :: :ok | :unavailable | {:error, term()}

  @typep job ::
           {:read, module(), GenServer.from()}
           | {:write, module(), String.t(), GenServer.from() | nil}
  @typep state :: %{
           active: {Task.t(), job()} | nil,
           queue: :queue.queue(job()),
           pending: String.t() | nil
         }

  @doc "Starts a clipboard owner."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, :ok, if(name, do: [name: name], else: []))
  end

  @doc "Reads the newest pending copy or the current system clipboard."
  @spec read(GenServer.server()) :: read_result()
  def read(server \\ __MODULE__), do: GenServer.call(server, {:read, impl()}, :infinity)

  @doc "Requests a clipboard read without blocking the caller."
  @spec request_read(GenServer.server()) :: :gen_server.request_id()
  def request_read(server \\ __MODULE__), do: :gen_server.send_request(server, {:read, impl()})

  @doc """
  Writes text synchronously, after any earlier admitted writes.

  Returns `:ok` on success, `:unavailable` if no clipboard tool is found,
  or `{:error, reason}` on failure.
  """
  @spec write(String.t(), GenServer.server()) :: write_result()
  def write(text, server \\ __MODULE__) when is_binary(text),
    do: GenServer.call(server, {:write, impl(), text, :sync}, :infinity)

  @doc """
  Admits a write without waiting for the OS. Subsequent reads can immediately
  use this text and subsequent writes cannot overtake it.
  """
  @spec write_async(String.t(), GenServer.server()) :: :ok
  def write_async(text, server \\ __MODULE__) when is_binary(text),
    do: GenServer.call(server, {:write, impl(), text, :async})

  @impl true
  @spec init(:ok) :: {:ok, state()}
  def init(:ok) do
    Process.flag(:trap_exit, true)
    {:ok, %{active: nil, queue: :queue.new(), pending: nil}}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), state()) ::
          {:reply, term(), state()} | {:noreply, state()}
  def handle_call({:read, _impl}, _from, %{pending: text} = state) when is_binary(text),
    do: {:reply, text, state}

  def handle_call({:read, impl}, from, state),
    do: {:noreply, enqueue(state, {:read, impl, from})}

  def handle_call({:write, impl, text, :async}, _from, state),
    do: {:reply, :ok, enqueue(%{state | pending: text}, {:write, impl, text, nil})}

  def handle_call({:write, impl, text, :sync}, from, state),
    do: {:noreply, enqueue(%{state | pending: text}, {:write, impl, text, from})}

  @impl true
  @spec handle_info(term(), state()) :: {:noreply, state()}
  def handle_info({ref, result}, %{active: {%Task{ref: ref}, job}} = state) do
    Process.demonitor(ref, [:flush])
    finish(job, result)
    {:noreply, advance(%{state | active: nil})}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{active: {%Task{ref: ref}, job}} = state) do
    finish_failed(job, reason)
    {:noreply, advance(%{state | active: nil})}
  end

  # Tasks are linked so a stopped owner cannot leave an older writer running
  # beside its replacement. The monitored result/DOWN is the completion signal.
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, %{active: {task, _job}}) do
    Task.shutdown(task, :brutal_kill)
    :ok
  end

  def terminate(_reason, %{active: nil}), do: :ok

  @spec enqueue(state(), job()) :: state()
  defp enqueue(state, job), do: advance(%{state | queue: :queue.in(job, state.queue)})

  @spec advance(state()) :: state()
  defp advance(%{active: nil} = state) do
    case :queue.out(state.queue) do
      {{:value, job}, queue} ->
        task = Task.async(fn -> perform(job) end)
        %{state | active: {task, job}, queue: queue}

      {:empty, _queue} ->
        %{state | pending: nil}
    end
  end

  defp advance(state), do: state

  @spec perform(job()) :: read_result() | write_result()
  defp perform({:read, impl, _from}), do: impl.read()
  defp perform({:write, impl, text, _from}), do: impl.write(text)

  @spec finish(job(), read_result() | write_result()) :: :ok
  defp finish({:write, _impl, _text, nil}, result), do: log_write_result(result)
  defp finish({:write, _impl, _text, from}, result), do: GenServer.reply(from, result)
  defp finish({:read, _impl, from}, result), do: GenServer.reply(from, result)

  @spec finish_failed(job(), term()) :: :ok
  defp finish_failed({:read, _impl, from}, _reason), do: GenServer.reply(from, nil)
  defp finish_failed(job, reason), do: finish(job, {:error, reason})

  @spec log_write_result(write_result()) :: :ok
  defp log_write_result(:ok), do: :ok

  defp log_write_result(:unavailable),
    do: Minga.Log.warning(:editor, "Clipboard: no clipboard tool available")

  defp log_write_result({:error, reason}),
    do: Minga.Log.warning(:editor, "Clipboard: write failed (#{inspect(reason)})")

  @spec impl() :: module()
  defp impl, do: Application.get_env(:minga, :clipboard_module, Minga.Clipboard.System)
end
