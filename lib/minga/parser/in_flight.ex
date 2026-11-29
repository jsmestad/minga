defmodule Minga.Parser.InFlight do
  @moduledoc """
  The ordered record of work written to one parser process and not yet answered, owned by `Minga.Parser.Manager`.

  Every write to the parser is one unit: the unit's command frame followed by a barrier frame of its own. The barrier is a `query_language_at` for a buffer ID that is never registered, which the parser always answers, after every earlier command, with a `language_at_response` carrying the barrier's request ID. The parser reads frames in order and handles one command at a time, so a barrier answer proves that every command written before it is finished. The unit at the head of this record is therefore exactly the work the parser is doing, or about to do, and nothing else can be.

  The barrier is a separate frame because the parser drops the rest of a frame after a command it cannot decode. Commands with no answer of their own (`set_language`, query setup, `close_buffer`) and commands that do not always answer (`request_indent` on a missing buffer, `edit_buffer` that cannot be decoded) are covered the same way.

  The record is per parser process: a restart starts a new one, and answers from an old process never reach it.
  """

  alias Minga.Buffer.ChangeLog

  @barrier_buffer_id 0xFFFFFFFF
  @max_id 0xFFFFFFFF
  @default_stall_timeout_ms 10_000

  @typedoc "The request ID of a unit's barrier, unique within one parser process."
  @type barrier_id :: pos_integer()

  @typedoc """
  What a unit asked the parser to do.

    * `{:parse, buffer, generation, version, sequence}`: an admitted parse of an editor buffer registration, reading the buffer through `sequence`.
    * `{:request, buffer, generation, sequence}`: a sequence-fenced request that runs on the tree of the buffer through `sequence`.
    * `{:snippet, key}`: a snippet highlight.
    * `{:setup, key}`: setup every parser process needs, such as a grammar load, which the manager sends again after a restart.
    * `{:replay, key}`: that setup sent again to a restarted parser. A grammar it loads again is not announced again.
    * `:command`: setup, grammar loads and closed buffers, which belong to no open editor buffer.
  """
  @type owner ::
          {:parse, pid(), reference(), pos_integer(), ChangeLog.sequence()}
          | {:request, pid(), reference(), ChangeLog.sequence()}
          | {:snippet, term()}
          | {:setup, term()}
          | {:replay, term()}
          | :command

  @enforce_keys [:units, :stall_timeout_ms]
  defstruct [:units, :stall_timeout_ms, next_id: 1, watchdog: nil]

  @doc false
  @spec at_id(t(), barrier_id()) :: t()
  def at_id(%__MODULE__{} = in_flight, id) when id in 1..@max_id, do: %{in_flight | next_id: id}

  @type t :: %__MODULE__{
          units: :queue.queue({barrier_id(), owner()}),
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
  """
  @spec record(t(), barrier_id(), owner()) :: t()
  def record(%__MODULE__{next_id: id} = in_flight, id, owner) do
    %{in_flight | units: :queue.in({id, owner}, in_flight.units), next_id: rem(id, @max_id) + 1}
  end

  @doc """
  Removes the head unit when `barrier_id` is its barrier.

  The parser answers barriers in the order they were written, so only the head can be answered. Any other ID is not a barrier of this process.
  """
  @spec answer(t(), barrier_id()) :: {:ok, owner(), t()} | :unknown
  def answer(%__MODULE__{} = in_flight, barrier_id) do
    case :queue.peek(in_flight.units) do
      {:value, {^barrier_id, owner}} ->
        {:ok, owner, %{in_flight | units: :queue.drop(in_flight.units)}}

      _other ->
        :unknown
    end
  end

  @doc "Returns the unit the parser is working on, or `:idle` when every unit is answered."
  @spec head(t()) :: {barrier_id(), owner()} | :idle
  def head(%__MODULE__{units: units}) do
    case :queue.peek(units) do
      {:value, unit} -> unit
      :empty -> :idle
    end
  end

  @doc "Returns whether a written unit is still unanswered."
  @spec busy?(t()) :: boolean()
  def busy?(%__MODULE__{units: units}), do: not :queue.is_empty(units)

  @doc "Returns how long the head unit may run before the parser counts as stalled."
  @spec stall_timeout_ms(t()) :: pos_integer()
  def stall_timeout_ms(%__MODULE__{stall_timeout_ms: timeout}), do: timeout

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
