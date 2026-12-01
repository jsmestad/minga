defmodule Minga.Parser.RequestHandler do
  @moduledoc """
  Focused handlers for sequence-fenced synchronous parser requests.

  The manager installs returned request and buffer aggregates. This module owns
  the ordering of buffer snapshots, Port writes, request timers, and replies.
  """

  alias Minga.Buffer
  alias Minga.Buffer.SyncSnapshot
  alias Minga.Parser.Budgets
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.InFlight
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.RequestState

  @type command_builder :: RequestState.command_builder()
  @type enqueue_result :: {:noreply, RequestState.t()} | {:reply, nil, RequestState.t()}
  @type snapshot_result ::
          {:handled, RequestState.t(), BufferRegistry.t(), pid()} | :unhandled

  @doc """
  Begins an atomic sequence fence for a synchronous parser-backed request.

  A buffer with syntax off has no tree in the parser, so its requests are answered `nil` at once instead of waiting out their timeout or reaching the parser. Every other request is tried, including one for a buffer whose last request ran past its budget or killed the parser.
  """
  @spec enqueue(
          port() | nil,
          BufferRegistry.t(),
          RequestState.t(),
          pid(),
          GenServer.from(),
          pos_integer(),
          command_builder()
        ) :: enqueue_result()
  def enqueue(nil, _buffers, requests, _buffer_pid, _from, _timeout_ms, _builder),
    do: {:reply, nil, requests}

  def enqueue(_port, buffers, requests, buffer_pid, from, timeout_ms, command_builder) do
    case BufferRegistry.fetch(buffers, buffer_pid) do
      {:ok, registration} ->
        if BufferRegistration.accepts_requests?(registration),
          do: defer(requests, registration, buffer_pid, from, timeout_ms, command_builder),
          else: {:reply, nil, requests}

      :error ->
        {:reply, nil, requests}
    end
  end

  @doc "Consumes a request-fence snapshot and records its required sequence."
  @spec handle_snapshot(RequestState.t(), BufferRegistry.t(), SyncSnapshot.t()) ::
          snapshot_result()
  def handle_snapshot(requests, buffers, %SyncSnapshot{
        token: token,
        buffer: buffer_pid,
        sequence: sequence
      }) do
    case RequestState.satisfy_fence(requests, token, buffer_pid, sequence) do
      {:ok, requests} ->
        buffers =
          case BufferRegistry.fetch(buffers, buffer_pid) do
            {:ok, registration} ->
              BufferRegistry.put(
                buffers,
                buffer_pid,
                BufferRegistration.mark_dirty(registration, sequence)
              )

            :error ->
              buffers
          end

        {:handled, requests, buffers, buffer_pid}

      :stale ->
        :unhandled
    end
  end

  @doc """
  Emits all deferred requests whose sequence fence has been satisfied, recording each as parser work.

  Each request is written with the time budget `budget_ms` (`Minga.Parser.Budgets`).
  """
  @spec flush_buffer(
          port() | nil,
          RequestState.t(),
          InFlight.t(),
          BufferRegistry.t(),
          pid(),
          Budgets.milliseconds()
        ) :: {RequestState.t(), InFlight.t()}
  def flush_buffer(port, requests, in_flight, buffers, buffer_pid, budget_ms) do
    case BufferRegistry.fetch(buffers, buffer_pid) do
      {:ok, registration} ->
        flush_ready(port, requests, in_flight, buffer_pid, registration, budget_ms)

      :error ->
        {fail_buffer(requests, buffer_pid), in_flight}
    end
  end

  @doc "Replies nil to a timed-out deferred or in-flight request."
  @spec timeout(RequestState.t(), reference()) :: RequestState.t()
  def timeout(requests, token) do
    case RequestState.pop_deferred(requests, token) do
      {nil, requests} ->
        timeout_in_flight(requests, token)

      {request, requests} ->
        GenServer.reply(request.from, nil)
        requests
    end
  end

  @doc "Replies to a parser result and removes its in-flight request."
  @spec reply(RequestState.t(), non_neg_integer(), term()) :: {:noreply, RequestState.t()}
  def reply(requests, request_id, result) do
    case RequestState.pop_in_flight(requests, request_id) do
      {nil, _requests} ->
        {:noreply, requests}

      {request, requests} ->
        GenServer.reply(request.from, result)
        {:noreply, requests}
    end
  end

  @doc "Fails deferred and in-flight requests associated with one buffer."
  @spec fail_buffer(RequestState.t(), pid()) :: RequestState.t()
  def fail_buffer(requests, buffer_pid) do
    {replies, requests} = RequestState.take_buffer(requests, buffer_pid)
    Enum.each(replies, &GenServer.reply(&1, nil))
    requests
  end

  @doc "Fails every sequence-fenced and parser-in-flight buffer request."
  @spec fail_all(RequestState.t()) :: RequestState.t()
  def fail_all(requests) do
    {replies, requests} = RequestState.take_all(requests)
    Enum.each(replies, &GenServer.reply(&1, nil))
    requests
  end

  @spec defer(
          RequestState.t(),
          BufferRegistration.t(),
          pid(),
          GenServer.from(),
          pos_integer(),
          command_builder()
        ) :: {:noreply, RequestState.t()}
  defp defer(requests, registration, buffer_pid, from, timeout_ms, command_builder) do
    token = make_ref()
    :ok = Buffer.request_sync_snapshot(buffer_pid, registration.synced_sequence, self(), token)
    Process.send_after(self(), {:buffer_request_timeout, token}, timeout_ms)

    request = %{
      from: from,
      buffer: buffer_pid,
      command_builder: command_builder,
      required_sequence: nil
    }

    {:noreply, RequestState.defer(requests, token, request)}
  end

  @spec flush_ready(
          port() | nil,
          RequestState.t(),
          InFlight.t(),
          pid(),
          BufferRegistration.t(),
          Budgets.milliseconds()
        ) :: {RequestState.t(), InFlight.t()}
  defp flush_ready(port, requests, in_flight, buffer_pid, registration, budget_ms) do
    ready? = fn request ->
      is_integer(request.required_sequence) and
        BufferRegistration.synchronized?(registration, request.required_sequence)
    end

    {ready, requests} = RequestState.take_ready(requests, buffer_pid, ready?)

    Enum.reduce(
      ready,
      {requests, in_flight},
      &emit_request(port, registration, budget_ms, &1, &2)
    )
  end

  @spec emit_request(
          port() | nil,
          BufferRegistration.t(),
          Budgets.milliseconds(),
          {reference(), RequestState.deferred_request()},
          {RequestState.t(), InFlight.t()}
        ) :: {RequestState.t(), InFlight.t()}
  defp emit_request(port, registration, budget_ms, {token, request}, {requests, in_flight}) do
    pending = %{from: request.from, buffer: request.buffer, token: token}
    {request_id, sent_requests} = RequestState.emit(requests, pending)
    commands = Budgets.limit(budget_ms, request.command_builder.(registration.id, request_id))
    owner = {:request, request.buffer, registration.generation, registration.synced_sequence}

    case PortLifecycle.write_unit(port, in_flight, owner, commands, budget_ms) do
      {:ok, in_flight} ->
        {sent_requests, in_flight}

      :closed ->
        GenServer.reply(request.from, nil)
        {requests, in_flight}
    end
  end

  @spec timeout_in_flight(RequestState.t(), reference()) :: RequestState.t()
  defp timeout_in_flight(requests, token) do
    case RequestState.pop_in_flight_by_token(requests, token) do
      {nil, requests} ->
        requests

      {request, requests} ->
        GenServer.reply(request.from, nil)
        requests
    end
  end
end
