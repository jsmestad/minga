defmodule Minga.Parser.ParseSync do
  @moduledoc """
  Editor-buffer synchronization work: registrations, global admission, sequence-fenced requests, and the record of unanswered parser work. Workflows run in the worker process; the port stays explicit and the worker owns recovery after write failure.

  Admission holds one buffer from its snapshot request until its parse completes. The parser's progress is watched by `Minga.Parser.InFlight`, not by admission: a parse that the parser finishes without a `parse_complete` is ended when its barrier is answered, and a parser that stops answering is detected by the stall timer of the unit at the head of the record.

  Every parse and request is written with its time budget (`Minga.Parser.Budgets`). Work the parser stops for running past its budget is attributed to the unit at the head of the record, like a death, but the parser lives on: a stopped parse turns its buffer's syntax off and admits the next one, with no restart and no other buffer's tree lost. A stopped request is answered `nil` and changes nothing else.
  """

  alias Minga.Buffer
  alias Minga.Buffer.SyncSnapshot
  alias Minga.Parser.Budgets
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.InFlight
  alias Minga.Parser.ParseScheduler
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.Protocol
  alias Minga.Parser.RequestHandler
  alias Minga.Parser.RequestState

  @snapshot_timeout_ms 10_000

  defstruct buffers: BufferRegistry.new(),
            scheduler: ParseScheduler.new(),
            requests: RequestState.new(),
            in_flight: InFlight.new(),
            budgets: %Budgets{}

  @type t :: %__MODULE__{
          buffers: BufferRegistry.t(),
          scheduler: ParseScheduler.t(),
          requests: RequestState.t(),
          in_flight: InFlight.t(),
          budgets: Budgets.t()
        }
  @type snapshot_result :: t() | {:port_write_failed, t()}
  @type completion_result :: {:ok, t(), BufferRegistration.t()} | :stale
  @type timeout_result :: :ok | :drop_buffer
  @type hold_result :: {:held, pid(), BufferRegistration.t(), t()} | :not_registered

  @typedoc """
  Why a registration's syntax was turned off without a parser restart.

    * `:over_budget`: the parser stopped its parse for running past the parse budget.
    * `:incomplete`: the parser ended `BufferRegistration.max_abandons/0` of its parses in a row without `parse_complete`.
  """
  @type contained_cause :: :over_budget | :incomplete

  @typedoc "A registration whose syntax was turned off without a parser restart: the buffer, its new registration, and why."
  @type contained :: {pid(), BufferRegistration.t(), contained_cause()}

  @typedoc "What answering a unit's barrier did."
  @type unit_result :: {:ok, t()} | {:held, contained(), t()} | :unknown

  @doc "Creates empty work whose parser counts as stalled after `stall_timeout_ms` on one unit, with `budgets` for its work."
  @spec new(pos_integer(), Budgets.t()) :: t()
  def new(stall_timeout_ms, %Budgets{} = budgets \\ %Budgets{}),
    do: %__MODULE__{in_flight: InFlight.new(stall_timeout_ms), budgets: budgets}

  @doc "Installs the registry returned by a buffer lifecycle operation."
  @spec put_buffers(t(), BufferRegistry.t()) :: t()
  def put_buffers(work, buffers), do: %{work | buffers: buffers}

  @doc "Installs the request state returned by a request operation."
  @spec put_requests(t(), RequestState.t()) :: t()
  def put_requests(work, requests), do: %{work | requests: requests}

  @doc "Installs the unanswered-work record returned by a Port write."
  @spec put_in_flight(t(), InFlight.t()) :: t()
  def put_in_flight(work, in_flight), do: %{work | in_flight: in_flight}

  @doc """
  Consumes the answer to a unit's barrier.

  A parse the parser finished without a `parse_complete`, such as an edit it could not decode, is still in flight when its barrier is answered. It is abandoned: the buffer releases admission and is parsed again from a full snapshot, which always completes. The `BufferRegistration.max_abandons/0`-th abandon in a row turns the buffer's syntax off instead, without a restart, and is returned as `{:held, ...}` so the manager announces it.
  """
  @spec complete_unit(t(), port() | nil, InFlight.barrier_id()) :: unit_result()
  def complete_unit(work, port, barrier_id) do
    case PortLifecycle.answer_unit(work.in_flight, barrier_id) do
      {:ok, owner, in_flight} -> end_unit(%{work | in_flight: in_flight}, port, owner)
      :unknown -> :unknown
    end
  end

  @doc """
  Turns syntax off for the buffer whose parse, the unit `owner`, the parser stopped for running past its budget.

  The parser lives on and has dropped only this buffer's trees, so nothing restarts: the buffer releases admission, its waiting requests are answered `nil`, and the next queued buffer is admitted. Work that belongs to no current registration, or a version no longer in flight, holds nothing.
  """
  @spec exceed_parse_budget(t(), port() | nil, InFlight.owner()) ::
          {:held, contained(), t()} | :not_registered
  def exceed_parse_budget(work, port, {:parse, buffer_pid, generation, version, _sequence}) do
    with {:ok, %BufferRegistration{generation: ^generation} = registration} <-
           BufferRegistry.fetch(work.buffers, buffer_pid),
         {:ok, held} <- BufferRegistration.exceed_budget(registration, version) do
      {:held, {buffer_pid, held, :over_budget}, hold_in_place(work, port, buffer_pid, held)}
    else
      _gone_or_stale -> :not_registered
    end
  end

  def exceed_parse_budget(_work, _port, _owner), do: :not_registered

  @doc """
  Records that the parser reported the head unit's work stopped by its time budget.

  The parser has just proved it is alive, so the unit's stall timer goes back to the plain stall timeout, and the unit becomes `{:reported, owner}`: a failure before its barrier answer is a plain restart, because the stop was already handled.
  """
  @spec report_stop(t()) :: t()
  def report_stop(work) do
    case PortLifecycle.report_unit(work.in_flight) do
      {:ok, _owner, in_flight} -> %{work | in_flight: in_flight}
      :unknown -> work
    end
  end

  @doc "Forgets every unit and every admission of a parser process that is gone."
  @spec port_lost(t()) :: t()
  def port_lost(work) do
    reset_admission(%{work | in_flight: PortLifecycle.reset_units(work.in_flight)})
  end

  @doc """
  Turns syntax off for the buffer whose parse, the unit `owner`, the parser died or stalled on.

  Any other work, and a parse that belongs to no current registration because the buffer was closed or registered again since it was written, holds nothing: the parser is only restarted.
  """
  @spec hold(t(), InFlight.owner()) :: hold_result()
  def hold(work, {:parse, buffer_pid, generation, _version, _sequence}) do
    case BufferRegistry.fetch(work.buffers, buffer_pid) do
      {:ok, %BufferRegistration{generation: ^generation} = registration} ->
        held = BufferRegistration.turn_syntax_off(registration)
        work = work |> put_registration(buffer_pid, held) |> release_buffer(buffer_pid)
        {:held, buffer_pid, held, work}

      _gone_or_replaced ->
        :not_registered
    end
  end

  def hold(_work, _owner), do: :not_registered

  @doc "Turns syntax back on for every registration, for a manual parser restart."
  @spec turn_syntax_on(t()) :: t()
  def turn_syntax_on(work), do: %{work | buffers: BufferRegistry.turn_syntax_on(work.buffers)}

  @doc "Releases admission for a buffer whose registration was removed or reset."
  @spec release_buffer(t(), pid()) :: t()
  def release_buffer(work, buffer_pid) do
    %{work | scheduler: ParseScheduler.release(work.scheduler, buffer_pid)}
  end

  @doc "Forces a full parse for a registered buffer."
  @spec force_parse(t(), port() | nil, pid()) :: t()
  def force_parse(work, port, buffer_pid) do
    case BufferRegistry.fetch(work.buffers, buffer_pid) do
      {:ok, registration} ->
        work
        |> put_registration(buffer_pid, BufferRegistration.restart(registration))
        |> release_buffer(buffer_pid)
        |> pump(port, buffer_pid)

      :error ->
        work
    end
  end

  @doc "Marks a registered buffer dirty and pumps synchronization."
  @spec mark_dirty(t(), port() | nil, pid(), non_neg_integer()) :: t()
  def mark_dirty(work, port, buffer_pid, sequence) do
    case BufferRegistry.fetch(work.buffers, buffer_pid) do
      {:ok, registration} ->
        buffers =
          work.buffers
          |> BufferRegistry.put(buffer_pid, BufferRegistration.mark_dirty(registration, sequence))
          |> BufferRegistry.touch(buffer_pid, monotonic_ms())

        pump(%{work | buffers: buffers}, port, buffer_pid)

      :error ->
        work
    end
  end

  @doc "Queues a pumpable buffer and dispatches parser admission."
  @spec pump(t(), port() | nil, pid()) :: t()
  def pump(work, nil, _buffer_pid), do: work

  def pump(work, port, buffer_pid) do
    work
    |> enqueue_pumpable(buffer_pid)
    |> dispatch_next(port)
  end

  @spec enqueue_pumpable(t(), pid()) :: t()
  defp enqueue_pumpable(work, buffer_pid) do
    case pumpable_registration(work, buffer_pid) do
      %BufferRegistration{} ->
        %{work | scheduler: ParseScheduler.enqueue(work.scheduler, buffer_pid)}

      nil ->
        work
    end
  end

  @doc "Records the buffers some window shows, so queued and later parses admit them first."
  @spec set_visible(t(), [pid()]) :: t()
  def set_visible(work, buffer_pids),
    do: %{work | scheduler: ParseScheduler.set_visible(work.scheduler, buffer_pids)}

  @doc "Activates the next queued parse synchronization operation."
  @spec dispatch_next(t(), port() | nil) :: t()
  def dispatch_next(work, nil), do: work

  def dispatch_next(work, port) do
    case ParseScheduler.activate_next(work.scheduler) do
      {:ok, buffer_pid, scheduler} ->
        dispatch_activated(%{work | scheduler: scheduler}, port, buffer_pid)

      :busy ->
        work

      :empty ->
        work
    end
  end

  @doc "Consumes an editor buffer synchronization snapshot."
  @spec handle_snapshot(t(), port() | nil, SyncSnapshot.t()) :: snapshot_result()
  def handle_snapshot(work, port, %SyncSnapshot{} = snapshot) do
    case RequestHandler.handle_snapshot(work.requests, work.buffers, snapshot) do
      {:handled, requests, buffers, buffer_pid} ->
        %{work | requests: requests, buffers: buffers}
        |> pump(port, buffer_pid)
        |> flush_buffer(port, buffer_pid)

      :unhandled ->
        handle_admitted_snapshot(work, port, snapshot)
    end
  end

  @spec handle_admitted_snapshot(t(), port() | nil, SyncSnapshot.t()) :: snapshot_result()
  defp handle_admitted_snapshot(
         work,
         port,
         %SyncSnapshot{buffer: buffer_pid, token: token} = snapshot
       ) do
    case BufferRegistry.fetch(work.buffers, buffer_pid) do
      {:ok, %BufferRegistration{phase: {:awaiting_snapshot, ^token}} = registration} ->
        apply_snapshot(work, port, buffer_pid, registration, snapshot)

      _stale_or_missing ->
        work
    end
  end

  @doc "Completes a matching parser version, flushes requests, and continues pumping."
  @spec complete_parse(t(), port() | nil, pid(), pos_integer()) :: completion_result()
  def complete_parse(work, port, buffer_pid, version) do
    with {:ok, registration} <- BufferRegistry.fetch(work.buffers, buffer_pid),
         {:ok, completed} <- BufferRegistration.complete_parse(registration, version) do
      work = finish_admission(work, port, buffer_pid, completed)
      {:ok, work, completed}
    else
      _stale_or_missing -> :stale
    end
  end

  @doc "Classifies a snapshot timeout. A parser that stops answering is detected by the stall timer instead."
  @spec handle_timeout(t(), pid(), term()) :: timeout_result()
  def handle_timeout(work, buffer_pid, {:snapshot, _ref} = token) do
    if ParseScheduler.timeout?(work.scheduler, buffer_pid, token) do
      Minga.Log.warning(
        :port,
        "Parser: snapshot timed out for #{inspect(buffer_pid)}; dropping buffer"
      )

      :drop_buffer
    else
      :ok
    end
  end

  @doc "Cancels active admission and clears all queued parse work."
  @spec reset_admission(t()) :: t()
  def reset_admission(work) do
    cancel_admission_timer(work.scheduler)
    %{work | scheduler: ParseScheduler.reset(work.scheduler)}
  end

  @doc "Marks every registration for a fresh full snapshot and restarts pumps."
  @spec restart_pumps(t(), port() | nil) :: t()
  def restart_pumps(work, port) do
    buffer_count = BufferRegistry.count(work.buffers)

    if buffer_count > 0 do
      Minga.Log.info(:port, "Parser: re-syncing #{buffer_count} buffer(s)")
    end

    buffers = BufferRegistry.restart_all(work.buffers)
    work = reset_admission(%{work | buffers: buffers})

    # Every buffer is queued before the first is admitted, so shown buffers are parsed first.
    buffers
    |> BufferRegistry.entries()
    |> Map.keys()
    |> then(&enqueue_all(work, port, &1))
    |> dispatch_next(port)
  end

  @spec enqueue_all(t(), port() | nil, [pid()]) :: t()
  defp enqueue_all(work, nil, _buffer_pids), do: work

  defp enqueue_all(work, _port, buffer_pids),
    do: Enum.reduce(buffer_pids, work, &enqueue_pumpable(&2, &1))

  @doc "Builds parser setup commands for a registered buffer configuration."
  @spec setup_commands(pos_integer(), BufferConfig.t()) :: [binary()]
  def setup_commands(buffer_id, %BufferConfig{} = config) do
    [Protocol.encode_set_language(buffer_id, config.language)]
    |> append_query(config.highlight_query, &Protocol.encode_set_highlight_query(buffer_id, &1))
    |> append_query(config.injection_query, &Protocol.encode_set_injection_query(buffer_id, &1))
    |> append_query(config.fold_query, &Protocol.encode_set_fold_query(buffer_id, &1))
    |> append_query(config.textobject_query, &Protocol.encode_set_textobject_query(buffer_id, &1))
    |> append_query(config.tags_query, &Protocol.encode_set_tags_query(buffer_id, &1))
  end

  @spec pumpable_registration(t(), pid()) :: BufferRegistration.t() | nil
  defp pumpable_registration(work, buffer_pid) do
    case BufferRegistry.fetch(work.buffers, buffer_pid) do
      {:ok, registration} -> if BufferRegistration.pumpable?(registration), do: registration
      :error -> nil
    end
  end

  @spec dispatch_activated(t(), port(), pid()) :: t()
  defp dispatch_activated(work, port, buffer_pid) do
    case pumpable_registration(work, buffer_pid) do
      %BufferRegistration{} = registration ->
        request_snapshot(work, buffer_pid, registration)

      nil ->
        work
        |> release_admission(buffer_pid)
        |> dispatch_next(port)
    end
  end

  @spec request_snapshot(t(), pid(), BufferRegistration.t()) :: t()
  defp request_snapshot(work, buffer_pid, registration) do
    token = make_ref()
    cursor = BufferRegistration.snapshot_cursor(registration)
    awaiting = BufferRegistration.await_snapshot(registration, token)
    work = put_registration(work, buffer_pid, awaiting)

    :ok = Buffer.request_sync_snapshot(buffer_pid, cursor, self(), token)
    arm_admission_timeout(work, buffer_pid, {:snapshot, token})
  end

  @spec apply_snapshot(t(), port() | nil, pid(), BufferRegistration.t(), SyncSnapshot.t()) ::
          snapshot_result()
  defp apply_snapshot(work, port, buffer_pid, registration, %SyncSnapshot{
         changes: :unchanged,
         sequence: sequence
       }) do
    completed = BufferRegistration.complete_unchanged(registration, sequence)
    finish_admission(work, port, buffer_pid, completed)
  end

  defp apply_snapshot(work, nil, buffer_pid, registration, _snapshot) do
    work
    |> put_registration(buffer_pid, BufferRegistration.restart(registration))
    |> release_admission(buffer_pid)
  end

  defp apply_snapshot(work, port, buffer_pid, registration, snapshot) do
    {version, buffers} = BufferRegistry.next_parse_version(work.buffers)
    work = %{work | buffers: buffers}
    commands = snapshot_commands(registration, version, snapshot.changes, work.budgets.parse_ms)
    full? = match?({:full, _content}, snapshot.changes)
    owner = {:parse, buffer_pid, registration.generation, version, snapshot.sequence}

    case PortLifecycle.write_unit(port, work.in_flight, owner, commands, work.budgets.parse_ms) do
      {:ok, in_flight} ->
        cancel_admission_timer(work.scheduler)
        scheduler = ParseScheduler.disarm_timeout(work.scheduler)
        parsing = BufferRegistration.begin_parse(registration, version, snapshot.sequence, full?)

        put_registration(
          %{work | in_flight: in_flight, scheduler: scheduler},
          buffer_pid,
          parsing
        )

      :closed ->
        Minga.Log.warning(:port, "Parser: parse write found the Port closed; awaiting its exit")

        work =
          work
          |> put_registration(buffer_pid, BufferRegistration.restart(registration))
          |> reset_admission()

        {:port_write_failed, work}
    end
  end

  @spec finish_admission(t(), port() | nil, pid(), BufferRegistration.t()) :: t()
  defp finish_admission(work, port, buffer_pid, completed) do
    work
    |> put_registration(buffer_pid, completed)
    |> release_admission(buffer_pid)
    |> flush_buffer(port, buffer_pid)
    |> pump(port, buffer_pid)
    |> dispatch_next(port)
  end

  @spec flush_buffer(t(), port() | nil, pid()) :: t()
  defp flush_buffer(work, port, buffer_pid) do
    {requests, in_flight} =
      RequestHandler.flush_buffer(
        port,
        work.requests,
        work.in_flight,
        work.buffers,
        buffer_pid,
        work.budgets.request_ms
      )

    %{work | requests: requests, in_flight: in_flight}
  end

  @spec end_unit(t(), port() | nil, InFlight.owner()) :: {:ok, t()} | {:held, contained(), t()}
  defp end_unit(work, port, {:parse, buffer_pid, generation, version, _sequence}) do
    case BufferRegistry.fetch(work.buffers, buffer_pid) do
      {:ok, %BufferRegistration{generation: ^generation} = registration} ->
        registration
        |> BufferRegistration.abandon_parse(version)
        |> end_abandoned(work, port, buffer_pid, version)

      _gone_or_replaced ->
        {:ok, work}
    end
  end

  defp end_unit(work, _port, _owner), do: {:ok, work}

  @spec end_abandoned(
          BufferRegistration.abandon_outcome(),
          t(),
          port() | nil,
          pid(),
          pos_integer()
        ) ::
          {:ok, t()} | {:held, contained(), t()}
  defp end_abandoned(:stale, work, _port, _buffer_pid, _version), do: {:ok, work}

  defp end_abandoned({:retry, abandoned}, work, port, buffer_pid, version) do
    log_abandoned(buffer_pid, version, abandoned)

    {:ok,
     work
     |> put_registration(buffer_pid, abandoned)
     |> release_admission(buffer_pid)
     |> pump(port, buffer_pid)
     |> dispatch_next(port)}
  end

  defp end_abandoned({:syntax_off, held}, work, port, buffer_pid, version) do
    log_abandoned(buffer_pid, version, held)
    {:held, {buffer_pid, held, :incomplete}, hold_in_place(work, port, buffer_pid, held)}
  end

  @spec log_abandoned(pid(), pos_integer(), BufferRegistration.t()) :: :ok
  defp log_abandoned(buffer_pid, version, registration) do
    Minga.Log.warning(
      :port,
      "Parser: parse #{version} of #{inspect(buffer_pid)} ended without completion (#{registration.abandons} in a row)"
    )
  end

  # Syntax off that needs no restart: the parser is alive and every other buffer keeps its tree. The buffer leaves
  # admission, its waiting requests are answered nil, and the next queued buffer is admitted.
  @spec hold_in_place(t(), port() | nil, pid(), BufferRegistration.t()) :: t()
  defp hold_in_place(work, port, buffer_pid, held) do
    work
    |> put_registration(buffer_pid, held)
    |> release_admission(buffer_pid)
    |> fail_requests(buffer_pid)
    |> dispatch_next(port)
  end

  @spec fail_requests(t(), pid()) :: t()
  defp fail_requests(work, buffer_pid),
    do: %{work | requests: RequestHandler.fail_buffer(work.requests, buffer_pid)}

  @spec put_registration(t(), pid(), BufferRegistration.t()) :: t()
  defp put_registration(work, buffer_pid, registration) do
    put_buffers(work, BufferRegistry.put(work.buffers, buffer_pid, registration))
  end

  # The budget is set right before the parse, so the setup commands of a full parse do not count against it.
  @spec snapshot_commands(
          BufferRegistration.t(),
          pos_integer(),
          SyncSnapshot.changes(),
          Budgets.milliseconds()
        ) :: [binary()]
  defp snapshot_commands(registration, version, {:full, content}, budget_ms) do
    parse =
      Budgets.limit(budget_ms, Protocol.encode_parse_buffer(registration.id, version, content))

    if registration.force_full? do
      setup_commands(registration.id, registration.config) ++ parse
    else
      parse
    end
  end

  defp snapshot_commands(registration, version, {:edits, edits}, budget_ms) do
    encoded_edits = Enum.map(edits, &Map.from_struct/1)
    Budgets.limit(budget_ms, Protocol.encode_edit_buffer(registration.id, version, encoded_edits))
  end

  @spec append_query([binary()], String.t() | nil, (String.t() -> binary())) :: [binary()]
  defp append_query(commands, nil, _encoder), do: commands
  defp append_query(commands, query, encoder), do: List.insert_at(commands, -1, encoder.(query))

  @spec arm_admission_timeout(t(), pid(), term()) :: t()
  defp arm_admission_timeout(work, buffer_pid, token) do
    cancel_admission_timer(work.scheduler)

    timer_ref =
      Process.send_after(
        self(),
        {:parse_admission_timeout, buffer_pid, token},
        @snapshot_timeout_ms
      )

    %{work | scheduler: ParseScheduler.arm_timeout(work.scheduler, token, timer_ref)}
  end

  @spec release_admission(t(), pid()) :: t()
  defp release_admission(work, buffer_pid) do
    if ParseScheduler.active?(work.scheduler, buffer_pid) do
      cancel_admission_timer(work.scheduler)
      release_buffer(work, buffer_pid)
    else
      work
    end
  end

  @spec cancel_admission_timer(ParseScheduler.t()) :: :ok
  defp cancel_admission_timer(scheduler) do
    case ParseScheduler.timeout_ref(scheduler) do
      nil ->
        :ok

      timer_ref ->
        Process.cancel_timer(timer_ref)
        :ok
    end
  end

  @spec monotonic_ms() :: integer()
  defp monotonic_ms, do: System.monotonic_time(:millisecond)
end
