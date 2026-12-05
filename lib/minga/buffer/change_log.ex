defmodule Minga.Buffer.ChangeLog do
  @moduledoc """
  Ordered record of edit deltas that lets sync consumers catch up independently.

  The buffer process applies edits to the document immediately. This struct remembers the resulting `Minga.Buffer.EditDelta` values for systems that sync incrementally, such as highlighting or language tooling. Each consumer keeps its own cursor, so one consumer reading changes does not steal them from another consumer.

  This module is pure state. It does not broadcast events, adjust decorations, or know about GenServer calls.
  """

  alias Minga.Buffer.{CursorShift, EditDelta, Position}

  @max_single_consumer_entries 1000
  @max_cursor_shifts 1000

  @type consumer :: atom()
  @type sequence :: non_neg_integer()
  @type entry :: {sequence(), EditDelta.t()}
  @type unseen_changes :: {:ok, [EditDelta.t()]} | :reset_required
  @type sequence_changes ::
          {:ok, sequence(), [EditDelta.t()]} | {:reset_required, sequence()}

  @enforce_keys [:cursor_shifts]
  defstruct sequence: 0,
            entries: [],
            consumer_cursors: %{},
            cursor_shifts: nil,
            cursor_floor: 0

  @opaque t :: %__MODULE__{
            sequence: sequence(),
            entries: [entry()],
            consumer_cursors: %{consumer() => sequence()},
            cursor_shifts: :gb_trees.tree(sequence(), CursorShift.t()),
            cursor_floor: sequence()
          }

  @doc "Creates an empty change log."
  @spec new() :: t()
  def new, do: %__MODULE__{cursor_shifts: :gb_trees.empty()}

  @doc "Records a new edit delta."
  @spec record_change(t(), EditDelta.t()) :: t()
  def record_change(%__MODULE__{} = log, %EditDelta{} = delta) do
    log = append(delta, log)
    %{log | entries: Enum.take(log.entries, @max_single_consumer_entries)}
  end

  @doc "Records edit deltas in application order, exactly as recording each in turn would, but trims retained entries once."
  @spec record_changes(t(), [EditDelta.t()]) :: t()
  def record_changes(%__MODULE__{} = log, deltas) when is_list(deltas) do
    log = Enum.reduce(deltas, log, &append/2)
    %{log | entries: Enum.take(log.entries, @max_single_consumer_entries)}
  end

  @spec append(EditDelta.t(), t()) :: t()
  defp append(%EditDelta{} = delta, log) do
    sequence = log.sequence + 1

    %{log | sequence: sequence, entries: [{sequence, delta} | log.entries]}
    |> remember_shift(CursorShift.from_delta(delta))
  end

  @doc """
  Returns changes unseen by `consumer` in edit order and advances that consumer's cursor.

  Returns `:reset_required` when older retained entries were compacted before the consumer caught up. Callers must full-sync their downstream state in that case.
  """
  @spec take_unseen_changes(t(), consumer()) :: {unseen_changes(), t()}
  def take_unseen_changes(%__MODULE__{} = log, consumer) when is_atom(consumer) do
    cursor = Map.get(log.consumer_cursors, consumer, 0)
    result = unseen_changes(log, cursor)
    consumer_cursors = Map.put(log.consumer_cursors, consumer, log.sequence)
    log = %{log | consumer_cursors: consumer_cursors}

    {result, compact(log)}
  end

  @doc "Returns sequence-qualified changes without mutating or registering a consumer."
  @spec changes_since(t(), sequence()) :: sequence_changes()
  def changes_since(%__MODULE__{} = log, cursor) when is_integer(cursor) and cursor >= 0 do
    case unseen_changes(log, cursor) do
      {:ok, deltas} -> {:ok, log.sequence, deltas}
      :reset_required -> {:reset_required, log.sequence}
    end
  end

  @doc "Returns the first sequence still retained, or the next sequence when empty."
  @spec horizon(t()) :: sequence()
  def horizon(%__MODULE__{entries: [], sequence: sequence}), do: sequence + 1
  def horizon(%__MODULE__{entries: entries}), do: earliest_retained_sequence(entries)

  @doc "Returns the latest recorded sequence."
  @spec sequence(t()) :: sequence()
  def sequence(%__MODULE__{sequence: sequence}), do: sequence

  @doc "Resets text consumers and keeps only a known cursor shift across that reset, if supplied."
  @spec clear(t()) :: t()
  @spec clear(t(), CursorShift.t() | nil) :: t()
  def clear(%__MODULE__{} = log, shift \\ nil) do
    log = %{log | sequence: log.sequence + 1, entries: [], consumer_cursors: %{}}

    case shift do
      nil -> %{log | cursor_shifts: :gb_trees.empty(), cursor_floor: log.sequence}
      %CursorShift{} -> remember_shift(log, shift)
    end
  end

  @doc "Carries a saved cursor through retained line shifts; an unknown span leaves it numeric."
  @spec restore_cursor(t(), Position.t(), sequence()) :: Position.t()
  def restore_cursor(%__MODULE__{cursor_floor: floor}, position, sequence) when sequence < floor,
    do: position

  def restore_cursor(%__MODULE__{cursor_shifts: shifts}, position, sequence),
    do: move_cursor(:gb_trees.iterator_from(sequence + 1, shifts), position)

  @spec move_cursor(:gb_trees.iter(sequence(), CursorShift.t()), Position.t()) :: Position.t()
  defp move_cursor(iterator, position) do
    case :gb_trees.next(iterator) do
      :none -> position
      {_sequence, shift, rest} -> move_cursor(rest, CursorShift.move(shift, position))
    end
  end

  @spec remember_shift(t(), CursorShift.t() | nil) :: t()
  defp remember_shift(log, nil), do: log

  defp remember_shift(log, %CursorShift{} = shift) do
    shifts = :gb_trees.insert(log.sequence, shift, log.cursor_shifts)

    if :gb_trees.size(shifts) > @max_cursor_shifts do
      {expired, _shift, retained} = :gb_trees.take_smallest(shifts)
      %{log | cursor_shifts: retained, cursor_floor: expired}
    else
      %{log | cursor_shifts: shifts}
    end
  end

  @doc false
  @spec retained_count(t()) :: non_neg_integer()
  def retained_count(%__MODULE__{} = log), do: length(log.entries)

  @spec unseen_changes(t(), sequence()) :: unseen_changes()
  defp unseen_changes(%__MODULE__{sequence: sequence}, cursor) when cursor >= sequence,
    do: {:ok, []}

  defp unseen_changes(%__MODULE__{entries: []}, _cursor), do: :reset_required

  defp unseen_changes(%__MODULE__{} = log, cursor) do
    earliest = earliest_retained_sequence(log.entries)

    if cursor + 1 < earliest do
      :reset_required
    else
      {:ok, changes_after(log.entries, cursor)}
    end
  end

  @spec changes_after([entry()], sequence()) :: [EditDelta.t()]
  defp changes_after(entries, cursor) do
    entries
    |> Enum.filter(fn {sequence, _delta} -> sequence > cursor end)
    |> Enum.sort_by(fn {sequence, _delta} -> sequence end)
    |> Enum.map(fn {_sequence, delta} -> delta end)
  end

  @spec earliest_retained_sequence([entry()]) :: sequence()
  defp earliest_retained_sequence(entries) do
    entries
    |> Enum.map(fn {sequence, _delta} -> sequence end)
    |> Enum.min()
  end

  @spec compact(t()) :: t()
  defp compact(%__MODULE__{consumer_cursors: cursors} = log) when map_size(cursors) >= 2 do
    min_cursor = cursors |> Map.values() |> Enum.min()

    retained =
      log.entries
      |> Enum.filter(fn {sequence, _delta} -> sequence > min_cursor end)
      |> Enum.take(@max_single_consumer_entries)

    %{log | entries: retained}
  end

  defp compact(%__MODULE__{} = log) do
    %{log | entries: Enum.take(log.entries, @max_single_consumer_entries)}
  end
end
