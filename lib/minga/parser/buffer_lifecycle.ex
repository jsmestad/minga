defmodule Minga.Parser.BufferLifecycle do
  @moduledoc """
  Editor-buffer registration, unregistration, activity, eviction, and monitors.

  Workflows return the updated synchronization value for the manager to install.
  Ordering-sensitive monitor and parser-tree effects stay here.
  """

  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.ParseSync
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.RequestHandler

  @doc """
  Registers an editor buffer and its process monitor; `label` names it in messages.

  Every registration starts the buffer's parser state over and schedules a full parse, including one with the configuration the buffer already has. The caller installs an empty presentation for each registration, and the reparse is what fills it, so a reset never goes without the parse that refills it. A registration turns syntax back on for a buffer the parser could not handle, so that buffer is parsed again too.
  """
  @spec register(ParseSync.t(), port() | nil, pid(), BufferConfig.t(), String.t() | nil) ::
          {pos_integer(), ParseSync.t()}
  def register(work, port, buffer_pid, %BufferConfig{} = config, label \\ nil) do
    {buffer_id, status, buffers} =
      BufferRegistry.register(work.buffers, buffer_pid, config, monotonic_ms(), label)

    work = finish_registration(ParseSync.put_buffers(work, buffers), port, buffer_pid, status)
    {buffer_id, work}
  end

  @doc "Unregisters a buffer, closes its parser tree, and continues queued parsing."
  @spec unregister(ParseSync.t(), port() | nil, pid(), boolean()) :: ParseSync.t()
  def unregister(work, port, buffer_pid, demonitor? \\ true) do
    work = fail_requests(work, buffer_pid)
    {buffer_id, monitor_ref, buffers} = BufferRegistry.unregister(work.buffers, buffer_pid)
    maybe_demonitor(monitor_ref, demonitor?)
    in_flight = PortLifecycle.close_buffer(port, work.in_flight, buffer_id)

    work
    |> ParseSync.put_in_flight(in_flight)
    |> ParseSync.put_buffers(buffers)
    |> ParseSync.release_buffer(buffer_pid)
    |> ParseSync.dispatch_next(port)
  end

  @doc "Unregisters a buffer only when DOWN is its registration monitor."
  @spec handle_down(ParseSync.t(), port() | nil, pid(), reference()) :: :ignored | ParseSync.t()
  def handle_down(work, port, buffer_pid, monitor_ref) do
    if BufferRegistry.monitored?(work.buffers, buffer_pid, monitor_ref) do
      unregister(work, port, buffer_pid, false)
    else
      :ignored
    end
  end

  @doc "Refreshes the activity timestamp for a registered buffer."
  @spec touch(BufferRegistry.t(), pid()) :: BufferRegistry.t()
  def touch(buffers, buffer_pid), do: BufferRegistry.touch(buffers, buffer_pid, monotonic_ms())

  @doc "Evicts inactive registrations and fails every request owned by each evicted PID."
  @spec evict_inactive(ParseSync.t(), port() | nil, [pid()], non_neg_integer()) ::
          {[pid()], ParseSync.t()}
  def evict_inactive(work, port, protected_pids, ttl_ms) do
    {evicted, buffers} =
      BufferRegistry.evict_inactive(work.buffers, protected_pids, ttl_ms, monotonic_ms())

    in_flight =
      Enum.reduce(evicted, work.in_flight, fn {_buffer_pid, buffer_id, monitor_ref}, in_flight ->
        maybe_demonitor(monitor_ref, true)
        PortLifecycle.close_buffer(port, in_flight, buffer_id)
      end)

    evicted_pids = Enum.map(evicted, &elem(&1, 0))
    work = work |> ParseSync.put_buffers(buffers) |> ParseSync.put_in_flight(in_flight)

    work =
      Enum.reduce(evicted_pids, work, fn buffer_pid, work ->
        work
        |> ParseSync.release_buffer(buffer_pid)
        |> fail_requests(buffer_pid)
      end)

    {evicted_pids, ParseSync.dispatch_next(work, port)}
  end

  @spec finish_registration(ParseSync.t(), port() | nil, pid(), BufferRegistry.register_status()) ::
          ParseSync.t()
  defp finish_registration(work, _port, buffer_pid, :new) do
    buffers = BufferRegistry.put_monitor(work.buffers, buffer_pid, Process.monitor(buffer_pid))
    ParseSync.put_buffers(work, buffers)
  end

  defp finish_registration(work, port, buffer_pid, :existing),
    do: ParseSync.force_parse(work, port, buffer_pid)

  defp finish_registration(work, port, buffer_pid, {:replaced, old_id}) do
    in_flight = PortLifecycle.close_buffer(port, work.in_flight, old_id)

    work
    |> ParseSync.put_in_flight(in_flight)
    |> ParseSync.release_buffer(buffer_pid)
    |> fail_requests(buffer_pid)
  end

  @spec fail_requests(ParseSync.t(), pid()) :: ParseSync.t()
  defp fail_requests(work, buffer_pid) do
    ParseSync.put_requests(work, RequestHandler.fail_buffer(work.requests, buffer_pid))
  end

  @spec maybe_demonitor(reference() | nil, boolean()) :: :ok
  defp maybe_demonitor(nil, _demonitor?), do: :ok
  defp maybe_demonitor(_monitor_ref, false), do: :ok

  defp maybe_demonitor(monitor_ref, true) do
    Process.demonitor(monitor_ref, [:flush])
    :ok
  end

  @spec monotonic_ms() :: integer()
  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
