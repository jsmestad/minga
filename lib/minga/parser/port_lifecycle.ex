defmodule Minga.Parser.PortLifecycle do
  @moduledoc """
  Focused parser Port startup, shutdown, writes, restart timing, and failure replies.

  It performs ordering-sensitive effects but does not construct or update manager
  or domain-state structs. The manager installs values through their owner modules.

  ## Writes are never refused for being busy

  The Port opens with `busy_limits_port: :disabled`, so it never enters the busy state and a write never suspends the manager. A write succeeds, or the Port is closed. With the default limits a single large parse frame made the next `:nosuspend` write return `false`, which looked exactly like a dead parser. The manager's own admission bounds what can queue: one admitted parse, the requests and snippet highlights of callers that are each blocked waiting for their answer, small setup commands, and one 13-byte barrier per unit. A dead parser is reported by its exit status or by the Port's exit signal, which the manager traps.
  """

  alias Minga.Parser.InFlight
  alias Minga.Parser.OsProcess
  alias Minga.Parser.Protocol
  alias Minga.Parser.RequestHandler
  alias Minga.Parser.RequestState
  alias Minga.Parser.SnippetState

  @max_backoff_ms 5_000
  @max_restart_attempts 5
  @restart_window_ms 30_000

  @type start_result :: {:ok, port(), pos_integer() | nil} | :unavailable
  @type schedule_result ::
          :unchanged | {:scheduled, [integer()], pos_integer()} | {:gave_up, [integer()]}
  @type restart_result :: {:restarted, port(), pos_integer() | nil} | :unavailable | :unchanged
  @type write_result :: {:ok, InFlight.t()} | :closed

  @doc "Starts the parser executable when it exists."
  @spec start(String.t()) :: start_result()
  def start(parser_path) do
    if File.exists?(parser_path) do
      port =
        Port.open(
          {:spawn_executable, parser_path},
          [:binary, :exit_status, {:packet, 4}, :use_stdio, {:busy_limits_port, :disabled}]
        )

      {:ok, port, os_pid(port)}
    else
      Minga.Log.warning(:port, "Parser binary not found at #{parser_path}")
      :unavailable
    end
  end

  @doc "Closes the current parser Port."
  @spec close(port() | nil) :: :ok
  def close(nil), do: :ok

  def close(port) do
    try do
      Port.close(port)
    catch
      :error, :badarg -> :ok
    end

    :ok
  end

  @doc """
  Stops the parser process behind `port`.

  A parser with unanswered work may be stuck in grammar code, where it never reads its closed stdin, so it is killed first. An idle parser reads stdin and exits on its own when the Port closes.

  The pid is signalled only while the Port is still open and still reports it. That narrows the pid-reuse window without closing it: a process that has just exited may already be reaped while its Port has not yet delivered the exit. The window is the time between the reaping and the Port closing, and the kill is only sent for a parser that was busy.
  """
  @spec stop(port() | nil, pos_integer() | nil, InFlight.t(), OsProcess.t()) :: :ok
  def stop(port, os_pid, in_flight, os_process) do
    if InFlight.busy?(in_flight), do: kill(port, os_pid, os_process)
    close(port)
  end

  @doc "Kills the parser process while its Port still reports `os_pid`."
  @spec kill(port() | nil, pos_integer() | nil, OsProcess.t()) :: :ok
  def kill(nil, _os_pid, _os_process), do: :ok
  def kill(_port, nil, _os_process), do: :ok

  def kill(port, os_pid, os_process) do
    case Port.info(port, :os_pid) do
      {:os_pid, ^os_pid} ->
        Minga.Log.warning(:port, "Parser: killing parser process #{os_pid}")
        OsProcess.kill(os_process, os_pid)

      _closed_or_other ->
        :ok
    end
  end

  @doc """
  Writes one unit of work and records it in `in_flight`.

  The commands go in one frame and the unit's barrier in a second frame, so the barrier is read even when the parser rejects a command in the first. The stall timer is armed when the unit is the only unanswered one. `budget_ms` is the time budget the commands carry (0 for none); it moves the unit's stall deadline past the budget (`InFlight.record/4`).
  """
  @spec write_unit(port() | nil, InFlight.t(), InFlight.owner(), [binary()], non_neg_integer()) ::
          write_result()
  def write_unit(port, in_flight, owner, commands, budget_ms \\ 0)

  def write_unit(nil, _in_flight, _owner, _commands, _budget_ms), do: :closed

  def write_unit(port, in_flight, owner, commands, budget_ms) do
    barrier_id = InFlight.next_id(in_flight)

    with :ok <- write(port, commands),
         :ok <- write(port, [InFlight.barrier_command(barrier_id)]) do
      in_flight = InFlight.record(in_flight, barrier_id, owner, budget_ms)
      {:ok, arm_watchdog(in_flight)}
    end
  end

  @doc """
  Marks the head unit as reported stopped by its time budget, and re-arms its stall timer with the plain stall timeout: the parser has proved it is alive, and only the unit's barrier answer is outstanding.

  Returns the unit's owner as it was before the report, or `:unknown` when there is no unreported head unit.
  """
  @spec report_unit(InFlight.t()) :: {:ok, InFlight.owner(), InFlight.t()} | :unknown
  def report_unit(in_flight) do
    with {barrier_id, _owner} <- InFlight.head(in_flight),
         {:ok, owner, in_flight} <- InFlight.report(in_flight, barrier_id) do
      {:ok, owner, in_flight |> cancel_watchdog() |> arm_watchdog()}
    else
      _idle_or_reported -> :unknown
    end
  end

  @doc """
  Removes the answered head unit and moves the stall timer to the next one.
  """
  @spec answer_unit(InFlight.t(), InFlight.barrier_id()) ::
          {:ok, InFlight.owner(), InFlight.t()} | :unknown
  def answer_unit(in_flight, barrier_id) do
    case InFlight.answer(in_flight, barrier_id) do
      {:ok, owner, in_flight} ->
        {:ok, owner, in_flight |> cancel_watchdog() |> arm_watchdog()}

      :unknown ->
        :unknown
    end
  end

  @doc "Drops every unit of a parser process that is gone and cancels its stall timer."
  @spec reset_units(InFlight.t()) :: InFlight.t()
  def reset_units(in_flight), do: in_flight |> cancel_watchdog() |> InFlight.reset()

  @doc "Closes one parser-side buffer when both Port and identity exist."
  @spec close_buffer(port() | nil, InFlight.t(), pos_integer() | nil) :: InFlight.t()
  def close_buffer(_port, in_flight, nil), do: in_flight
  def close_buffer(nil, in_flight, _buffer_id), do: in_flight

  def close_buffer(port, in_flight, buffer_id) do
    case write_unit(port, in_flight, :command, [Protocol.encode_close_buffer(buffer_id)]) do
      {:ok, in_flight} -> in_flight
      :closed -> in_flight
    end
  end

  @doc "Replaces the current Port and reports whether startup succeeded."
  @spec manual_restart(port() | nil, String.t()) :: restart_result()
  def manual_restart(handle, parser_path) do
    :ok = close(handle)

    case start(parser_path) do
      {:ok, handle, os_pid} ->
        Minga.Log.info(:port, "Parser: manual restart successful")
        {:restarted, handle, os_pid}

      :unavailable ->
        :unavailable
    end
  end

  @doc "Schedules a bounded exponential-backoff restart unless retries gave up."
  @spec schedule_restart(
          boolean(),
          [integer()],
          pos_integer(),
          %{pid() => reference()},
          Minga.Events.registry()
        ) :: schedule_result()
  def schedule_restart(true, _timestamps, _backoff_ms, _subscribers, _events), do: :unchanged

  def schedule_restart(false, timestamps, backoff_ms, subscribers, events) do
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(timestamps, fn timestamp -> now - timestamp < @restart_window_ms end)
    schedule_restart_attempt([now | recent], backoff_ms, subscribers, events)
  end

  @doc """
  Schedules a restart after a death that was contained to one buffer or snippet.

  The death is not added to the restart history, so it never counts toward the limit that disables highlighting.
  """
  @spec schedule_contained_restart(boolean(), [integer()], pos_integer()) :: schedule_result()
  def schedule_contained_restart(true, _timestamps, _backoff_ms), do: :unchanged

  def schedule_contained_restart(false, timestamps, backoff_ms) do
    Minga.Log.info(:port, "Parser: scheduling restart in #{backoff_ms}ms (contained failure)")
    Process.send_after(self(), :restart_parser, backoff_ms)
    {:scheduled, timestamps, min(backoff_ms * 2, @max_backoff_ms)}
  end

  @doc "Attempts a scheduled restart."
  @spec attempt_restart(boolean(), port() | nil, String.t()) :: restart_result()
  def attempt_restart(true, _handle, _parser_path), do: :unchanged
  def attempt_restart(false, handle, _parser_path) when handle != nil, do: :unchanged

  def attempt_restart(false, nil, parser_path) do
    case start(parser_path) do
      {:ok, handle, os_pid} ->
        Minga.Log.info(:port, "Parser: restarted successfully")
        {:restarted, handle, os_pid}

      :unavailable ->
        :unavailable
    end
  end

  @doc "Fails every synchronous parser and snippet request."
  @spec fail_pending(RequestState.t(), SnippetState.t()) ::
          {RequestState.t(), SnippetState.t()}
  def fail_pending(requests, snippets) do
    requests = RequestHandler.fail_all(requests)
    {pending, snippets} = SnippetState.take_all(snippets)

    Enum.each(pending, fn request ->
      Process.cancel_timer(request.timer_ref)
      GenServer.reply(request.from, :unavailable)
    end)

    {requests, snippets}
  end

  @spec write(port(), [binary()]) :: :ok | :closed
  defp write(port, commands) do
    true = Port.command(port, IO.iodata_to_binary(commands))
    :ok
  rescue
    ArgumentError -> :closed
  end

  @spec arm_watchdog(InFlight.t()) :: InFlight.t()
  defp arm_watchdog(in_flight) do
    case {InFlight.watchdog(in_flight), InFlight.head(in_flight)} do
      {nil, {barrier_id, _owner}} ->
        timeout = InFlight.head_stall_ms(in_flight)
        timer_ref = Process.send_after(self(), {:parser_stalled, barrier_id}, timeout)
        InFlight.watch(in_flight, barrier_id, timer_ref)

      _watched_or_idle ->
        in_flight
    end
  end

  @spec cancel_watchdog(InFlight.t()) :: InFlight.t()
  defp cancel_watchdog(in_flight) do
    case InFlight.watchdog(in_flight) do
      {_barrier_id, timer_ref} ->
        Process.cancel_timer(timer_ref)
        InFlight.unwatch(in_flight)

      nil ->
        in_flight
    end
  end

  @spec os_pid(port()) :: pos_integer() | nil
  defp os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> os_pid
      nil -> nil
    end
  end

  @spec schedule_restart_attempt(
          [integer()],
          pos_integer(),
          %{pid() => reference()},
          Minga.Events.registry()
        ) :: schedule_result()
  defp schedule_restart_attempt([_, _, _, _, _ | _] = recent, _backoff_ms, subscribers, events) do
    Minga.Log.error(
      :port,
      "Parser crashed repeatedly (#{@max_restart_attempts} times in #{div(@restart_window_ms, 1000)}s), syntax highlighting disabled. Use :parser-restart to retry."
    )

    Minga.Events.broadcast(
      :log_message,
      %Minga.Events.LogMessageEvent{
        text:
          "Parser crashed repeatedly, syntax highlighting disabled. Use :parser-restart to retry.",
        level: :warning
      },
      events
    )

    broadcast(subscribers, {:minga_highlight, :parser_gave_up})
    {:gave_up, recent}
  end

  defp schedule_restart_attempt(recent, backoff_ms, _subscribers, _events) do
    Minga.Log.info(
      :port,
      "Parser: scheduling restart in #{backoff_ms}ms (attempt #{length(recent)}/#{@max_restart_attempts})"
    )

    Process.send_after(self(), :restart_parser, backoff_ms)
    {:scheduled, recent, min(backoff_ms * 2, @max_backoff_ms)}
  end

  @spec broadcast(%{pid() => reference()}, term()) :: :ok
  defp broadcast(subscribers, message) do
    subscribers |> Map.keys() |> Enum.each(&send(&1, message))
  end
end
