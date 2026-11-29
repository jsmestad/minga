defmodule Minga.Parser.SnippetState do
  @moduledoc """
  Owned state for isolated synchronous snippet-highlight requests.

  It also remembers the snippets the parser died or stalled on, keyed by grammar and source, so the editor asking for the same hover or review block again gets `:unavailable` at once instead of killing the parser again. The set keeps the newest `@max_struck` keys and survives parser restarts.
  """

  alias Minga.Language.Highlight.LineSpans

  @snippet_buffer_id_start 4_000_000_000
  @max_struck 64

  @typedoc "Identifies a snippet by its grammar and a hash of its source."
  @type key :: {String.t(), non_neg_integer()}

  @type pending_highlight :: %{
          from: GenServer.from(),
          names: [String.t()] | nil,
          lines: LineSpans.lines() | nil,
          timer_ref: reference()
        }

  @typedoc """
  What a snippet highlight request replies: the capture names and the per-line records of the snippet, or why there are none.
  """
  @type result :: {:ok, [String.t()], LineSpans.lines()} | :unsupported | :timeout | :unavailable

  @enforce_keys [:struck, :struck_order]
  defstruct [:struck, :struck_order, next_buffer_id: @snippet_buffer_id_start, pending: %{}]

  @type t :: %__MODULE__{
          next_buffer_id: non_neg_integer(),
          pending: %{non_neg_integer() => pending_highlight()},
          struck: MapSet.t(key()),
          struck_order: :queue.queue(key())
        }

  @doc "Constructs empty snippet request state."
  @spec new() :: t()
  def new, do: %__MODULE__{struck: MapSet.new(), struck_order: :queue.new()}

  @doc "Returns the parser buffer ID allocated by the next request."
  @spec next_buffer_id(t()) :: non_neg_integer()
  def next_buffer_id(%__MODULE__{next_buffer_id: buffer_id}), do: buffer_id

  @doc "Allocates an isolated parser buffer and records its request."
  @spec allocate(t(), pending_highlight()) :: {non_neg_integer(), t()}
  def allocate(%__MODULE__{} = state, request) do
    id = state.next_buffer_id
    {id, %{state | next_buffer_id: id + 1, pending: Map.put(state.pending, id, request)}}
  end

  @doc "Fetches a pending snippet request."
  @spec fetch(t(), non_neg_integer()) :: {:ok, pending_highlight()} | :error
  def fetch(%__MODULE__{} = state, buffer_id), do: Map.fetch(state.pending, buffer_id)

  @doc "Updates a pending snippet request."
  @spec put(t(), non_neg_integer(), pending_highlight()) :: t()
  def put(%__MODULE__{} = state, buffer_id, request),
    do: %{state | pending: Map.put(state.pending, buffer_id, request)}

  @doc "Removes a pending snippet request."
  @spec pop(t(), non_neg_integer()) :: {pending_highlight() | nil, t()}
  def pop(%__MODULE__{} = state, buffer_id) do
    {request, pending} = Map.pop(state.pending, buffer_id)
    {request, %{state | pending: pending}}
  end

  @doc "Returns the key of a snippet highlight request."
  @spec key(String.t(), String.t()) :: key()
  def key(language, source) when is_binary(language) and is_binary(source),
    do: {language, :erlang.phash2(source, 4_294_967_296)}

  @doc "Remembers a snippet the parser died or stalled on, forgetting the oldest beyond the limit."
  @spec strike(t(), key()) :: t()
  def strike(%__MODULE__{} = state, key) do
    if MapSet.member?(state.struck, key) do
      state
    else
      state
      |> Map.update!(:struck, &MapSet.put(&1, key))
      |> Map.update!(:struck_order, &:queue.in(key, &1))
      |> forget_oldest_strike()
    end
  end

  @doc "Returns whether the parser died or stalled on this snippet."
  @spec struck?(t(), key()) :: boolean()
  def struck?(%__MODULE__{struck: struck}, key), do: MapSet.member?(struck, key)

  @doc "Removes every pending snippet request."
  @spec take_all(t()) :: {[pending_highlight()], t()}
  def take_all(%__MODULE__{} = state),
    do: {Map.values(state.pending), %{state | pending: %{}}}

  @spec forget_oldest_strike(t()) :: t()
  defp forget_oldest_strike(%__MODULE__{} = state) do
    if MapSet.size(state.struck) > @max_struck do
      {{:value, oldest}, order} = :queue.out(state.struck_order)
      %{state | struck: MapSet.delete(state.struck, oldest), struck_order: order}
    else
      state
    end
  end
end
