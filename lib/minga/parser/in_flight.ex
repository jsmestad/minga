defmodule Minga.Parser.InFlight do
  @moduledoc """
  The ordered record of work written to one parser process and not yet answered, owned by `Minga.Parser.Worker`.

  Every write to the parser is one unit: the unit's command frame followed by a barrier frame of its own. The barrier is a `query_language_at` for a buffer ID that is never registered, which the parser always answers, after every earlier command, with a `language_at_response` carrying the barrier's request ID. The parser reads frames in order and handles one command at a time, so a barrier answer proves that every command written before it is finished. The unit at the head of this record is therefore exactly the work the parser is doing, or about to do, and nothing else can be.

  The barrier is a separate frame because the parser drops the rest of a frame after a command it cannot decode. Commands with no answer of their own (`set_language`, query setup, `close_buffer`) and commands that do not always answer (`request_indent` on a missing buffer, `edit_buffer` that cannot be decoded) are covered the same way.

  The record is per parser process: a restart starts a new one, and answers from an old process never reach it.

  ## Stall deadlines and time budgets

  The stall timer is the backstop for work a time budget (`Minga.Parser.Budgets`) cannot stop, such as an external scanner, so it must never fire while a unit is still inside its budget. Each unit's stall deadline is the stall timeout, or its budget plus `stall_margin_ms/0` (5 seconds) when that is later; raising a budget raises the stall deadline of the units it covers with it. The margin covers how late a stop can land (measured at 0 to 45 ms past the deadline), freeing the stopped buffer's trees, the encoding of any results already computed, and the barrier, on a loaded machine.

  When the parser reports that a unit ran past its budget, it has just proved it is alive, and only that unit's barrier answer is outstanding. The unit becomes `{:reported, owner}` and its stall deadline drops back to the plain stall timeout. A failure after the report is not that unit's work: the stop was already handled, so the failure is a plain restart.
  """

  alias Minga.Buffer.ChangeLog

  @barrier_buffer_id 0xFFFFFFFF
  @max_id 0xFFFFFFFF
  @default_stall_timeout_ms 10_000
  @stall_margin_ms 5_000

  @typedoc "The request ID of a unit's barrier, unique within one parser process."
  @type barrier_id :: pos_integer()

  @typedoc """
  What a unit asked the parser to do.

    * `{:parse, buffer, generation, version, sequence}`: an admitted parse of an editor buffer registration, reading the buffer through `sequence`.
    * `{:request, buffer, generation, sequence}`: a sequence-fenced request that runs on the tree of the buffer through `sequence`.
    * `{:snippet, key}`: a snippet highlight.
    * `{:setup, key}`: setup every parser process needs, such as a grammar load, which the manager sends again after a restart.
    * `{:replay, key}`: that setup sent again to a restarted parser. A grammar it loads again is not announced again.
    * `{:mirror, key}`: setup sent by a pool worker other than worker 0, which announces it. The answer to the grammar load it carries, loaded or failed, is not announced.
    * `{:reported, owner}`: a unit whose work the parser reported stopped by its time budget; only its barrier answer is outstanding.
    * `:command`: setup, grammar loads and closed buffers, which belong to no open editor buffer.
  """
  @type owner ::
          {:parse, pid(), reference(), pos_integer(), ChangeLog.sequence()}
          | {:request, pid(), reference(), ChangeLog.sequence()}
          | {:snippet, term()}
          | {:setup, term()}
          | {:replay, term()}
          | {:mirror, term()}
          | {:reported, owner()}
          | :command

  @enforce_keys [:units, :stall_timeout_ms]
  defstruct [:units, :stall_timeout_ms, next_id: 1, watchdog: nil]

  @doc false
  @spec at_id(t(), barrier_id()) :: t()
  def at_id(%__MODULE__{} = in_flight, id) when id in 1..@max_id, do: %{in_flight | next_id: id}

  # A unit: its barrier, its owner, and how long it may run as the head before the parser counts as stalled.
  @typep unit :: {barrier_id(), owner(), pos_integer()}

  @type t :: %__MODULE__{
          units: :queue.queue(unit()),
          next_id: barrier_id(),
          watchdog: {barrier_id(), reference()} | nil,
          stall_timeout_ms: pos_integer()
        }

  @doc "Creates an empty record whose head may run for `stall_timeout_ms` before the parser counts as stalled."
  @spec new(pos_integer()) :: t()
  def new(stall_timeout_ms \\ @default_stall_timeout_ms)
      when is_integer(stall_timeout_ms) and stall_timeout_ms > 0 do
    %__MODULE__{units: :queue.new(), stall_timeout_ms: stall_timeout_ms}
  end

  @doc "Returns an empty record for a new parser process, keeping the stall timeout."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{stall_timeout_ms: timeout}), do: new(timeout)

  @doc "Returns the barrier frame that ends a unit."
  @spec barrier_command(barrier_id()) :: binary()
  def barrier_command(barrier_id) when is_integer(barrier_id) do
    Minga.Parser.Protocol.encode_query_language_at(@barrier_buffer_id, barrier_id, 0)
  end

  @doc "Allocates the barrier ID of the next unit."
  @spec next_id(t()) :: barrier_id()
  def next_id(%__MODULE__{next_id: id}), do: id

  @doc """
  Records a unit whose frames were written with barrier `barrier_id`.

  IDs wrap within the protocol's 32 bits. Only a handful of units are ever unanswered, so a wrapped ID never meets an unanswered one.

  A unit written with a time budget of `budget_ms` (0 for none) may run as the head for the stall timeout, or for its budget plus `stall_margin_ms/0` when that is later, so the stall timer never fires inside the budget.
  """
  @spec record(t(), barrier_id(), owner(), non_neg_integer()) :: t()
  def record(%__MODULE__{next_id: id} = in_flight, id, owner, budget_ms \\ 0)
      when is_integer(budget_ms) and budget_ms >= 0 do
    unit = {id, owner, stall_deadline_ms(in_flight, budget_ms)}
    %{in_flight | units: :queue.in(unit, in_flight.units), next_id: rem(id, @max_id) + 1}
  end

  @doc "Returns how much longer than its budget a unit may run before the parser counts as stalled."
  @spec stall_margin_ms() :: pos_integer()
  def stall_margin_ms, do: @stall_margin_ms

  @doc """
  Marks the head unit, barrier `barrier_id`, as one whose work the parser reported stopped by its time budget.

  The parser has just proved it is alive, so the unit's stall deadline drops back to the plain stall timeout: only its barrier answer is outstanding. Its owner becomes `{:reported, owner}`. Any other barrier, or a unit already reported, is `:unknown`.
  """
  @spec report(t(), barrier_id()) :: {:ok, owner(), t()} | :unknown
  def report(%__MODULE__{} = in_flight, barrier_id) do
    case :queue.out(in_flight.units) do
      {{:value, {^barrier_id, {:reported, _owner}, _deadline}}, _rest} ->
        :unknown

      {{:value, {^barrier_id, owner, _deadline}}, rest} ->
        unit = {barrier_id, {:reported, owner}, in_flight.stall_timeout_ms}
        {:ok, owner, %{in_flight | units: :queue.in_r(unit, rest)}}

      _other ->
        :unknown
    end
  end

  @doc """
  Removes the head unit when `barrier_id` is its barrier.

  The parser answers barriers in the order they were written, so only the head can be answered. Any other ID is not a barrier of this process.
  """
  @spec answer(t(), barrier_id()) :: {:ok, owner(), t()} | :unknown
  def answer(%__MODULE__{} = in_flight, barrier_id) do
    case :queue.peek(in_flight.units) do
      {:value, {^barrier_id, owner, _deadline}} ->
        {:ok, owner, %{in_flight | units: :queue.drop(in_flight.units)}}

      _other ->
        :unknown
    end
  end

  @doc "Returns the unit the parser is working on, or `:idle` when every unit is answered."
  @spec head(t()) :: {barrier_id(), owner()} | :idle
  def head(%__MODULE__{units: units}) do
    case :queue.peek(units) do
      {:value, {barrier_id, owner, _deadline}} -> {barrier_id, owner}
      :empty -> :idle
    end
  end

  @doc "Returns whether a written unit is still unanswered."
  @spec busy?(t()) :: boolean()
  def busy?(%__MODULE__{units: units}), do: not :queue.is_empty(units)

  @doc "Returns the stall timeout of a unit written without a budget."
  @spec stall_timeout_ms(t()) :: pos_integer()
  def stall_timeout_ms(%__MODULE__{stall_timeout_ms: timeout}), do: timeout

  @doc "Returns how long the head unit may run before the parser counts as stalled, or `nil` when every unit is answered."
  @spec head_stall_ms(t()) :: pos_integer() | nil
  def head_stall_ms(%__MODULE__{units: units}) do
    case :queue.peek(units) do
      {:value, {_barrier_id, _owner, deadline}} -> deadline
      :empty -> nil
    end
  end

  @spec stall_deadline_ms(t(), non_neg_integer()) :: pos_integer()
  defp stall_deadline_ms(in_flight, 0), do: in_flight.stall_timeout_ms

  defp stall_deadline_ms(in_flight, budget_ms),
    do: max(in_flight.stall_timeout_ms, budget_ms + @stall_margin_ms)

  @doc "Records the stall timer armed for the head unit."
  @spec watch(t(), barrier_id(), reference()) :: t()
  def watch(%__MODULE__{} = in_flight, barrier_id, timer_ref) when is_reference(timer_ref) do
    %{in_flight | watchdog: {barrier_id, timer_ref}}
  end

  @doc "Forgets the stall timer."
  @spec unwatch(t()) :: t()
  def unwatch(%__MODULE__{} = in_flight), do: %{in_flight | watchdog: nil}

  @doc "Returns the armed stall timer, if any."
  @spec watchdog(t()) :: {barrier_id(), reference()} | nil
  def watchdog(%__MODULE__{watchdog: watchdog}), do: watchdog

  @doc "Returns whether a stall timeout for `barrier_id` belongs to the head unit."
  @spec stalled?(t(), barrier_id()) :: boolean()
  def stalled?(%__MODULE__{watchdog: {barrier_id, _ref}} = in_flight, barrier_id),
    do: match?({^barrier_id, _owner}, head(in_flight))

  def stalled?(%__MODULE__{}, _barrier_id), do: false
end
