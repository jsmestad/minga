defmodule Minga.Buffer.LocalMarks do
  @moduledoc "Local named mark positions. Unlike parked cursors, marks on deleted lines can become unset."

  alias Minga.Buffer.{CursorShift, Document, EditDelta, Position, Provenance}

  @type t :: %{String.t() => Position.t()}
  @type change ::
          {:splice, non_neg_integer(), non_neg_integer(), non_neg_integer()}
          | {:range, Position.t(), Position.t(), Position.t()}
          | :unknown

  @doc "Carries marks through one edit, retaining numeric columns for edits within one line."
  @spec adjust(t(), EditDelta.t()) :: t()
  def adjust(marks, delta), do: apply_change(marks, geometry(delta))

  @doc "Retains only the mark-relevant geometry of an edit, not its text."
  @spec geometry(EditDelta.t()) :: change() | nil
  def geometry(%EditDelta{line_splice: {first, removed, inserted}}),
    do: {:splice, first, removed, inserted}

  def geometry(%EditDelta{whole_line_splice?: true} = delta),
    do: shift_geometry(CursorShift.from_delta(delta))

  def geometry(%EditDelta{old_end_position: {line, _}, new_end_position: {line, _}}), do: nil

  def geometry(delta),
    do: {:range, delta.start_position, delta.old_end_position, delta.new_end_position}

  @doc "The mark geometry of a known whole-line edit too large to retain as a text delta."
  @spec shift_geometry(CursorShift.t() | nil) :: change() | nil
  def shift_geometry(nil), do: nil

  def shift_geometry(%CursorShift{first_line: first, lines: lines}) when lines < 0,
    do: {:splice, first + lines, -lines, 0}

  def shift_geometry(%CursorShift{first_line: first, lines: lines}),
    do: {:splice, first, 0, lines}

  @doc "Applies mark geometry in application order."
  @spec apply_changes(t(), [change()]) :: t()
  def apply_changes(marks, changes), do: Enum.reduce(changes, marks, &apply_change(&2, &1))

  @doc "Reverses a sequence of mark edits, including the identity of opened or deleted lines."
  @spec inverse([change()]) :: [change()]
  def inverse(changes) do
    Enum.reduce(changes, [], fn
      {:splice, first, removed, inserted}, acc -> [{:splice, first, inserted, removed} | acc]
      {:range, start, old, new}, acc -> [{:range, start, new, old} | acc]
      :unknown, acc -> [:unknown | acc]
    end)
  end

  @doc "Undoing a split or join replaces its involved rows; only previously set checkpoint marks return there."
  @spec history_inverse([change()]) :: [change()]
  def history_inverse(changes) do
    Enum.reduce(changes, [], fn
      {:splice, first, removed, inserted}, acc ->
        [{:splice, first, inserted, removed} | acc]

      {:range, {first, _}, {old, _}, {new, _}}, acc ->
        [{:splice, first, new - first + 1, old - first + 1} | acc]

      :unknown, acc ->
        [:unknown | acc]
    end)
  end

  @doc """
  Resolves mark geometry from the actual replayed byte ranges, not a diff of two texts.

  This is used when a selective undo leaves other edits in place. The receipt's offsets
  refer to the document before replay; adjacent run fragments are one replacement.
  Applying the regions from end to start preserves those coordinates.
  """
  @spec replay_geometry(Document.t(), [Provenance.change()]) :: [change()]
  def replay_geometry(document, changes) do
    changes
    |> Enum.reduce([], fn
      {offset, removed, inserted}, [{first, size, ending} | rest] when first + size == offset ->
        [{first, size + removed, Document.position_after_insert(ending, inserted)} | rest]

      {offset, removed, inserted}, acc ->
        [{offset, removed, Document.position_after_insert({0, 0}, inserted)} | acc]
    end)
    |> Enum.flat_map(fn {start, removed, {rows, width}} ->
      {line, column} = start_pos = Position.from_point(document, start)
      old_end = Position.from_point(document, start + removed)
      new_end = if rows == 0, do: {line, column + width}, else: {line + rows, width}

      case replay_region(start_pos, old_end, new_end) do
        nil -> []
        geometry -> [geometry]
      end
    end)
  end

  @spec replay_region(Position.t(), Position.t(), Position.t()) :: change() | nil
  defp replay_region({first, 0}, {old, 0}, {new, 0}) when old != new,
    do: {:splice, first, old - first, new - first}

  defp replay_region(_start, {old, _}, {old, _}), do: nil
  defp replay_region(start, old, new), do: {:range, start, old, new}

  @spec apply_change(t(), change() | nil) :: t()
  defp apply_change(marks, nil), do: marks
  defp apply_change(_marks, :unknown), do: %{}

  defp apply_change(marks, change) do
    Enum.reduce(marks, marks, fn {name, position}, acc ->
      case move(position, change) do
        nil -> Map.delete(acc, name)
        ^position -> acc
        moved -> Map.put(acc, name, moved)
      end
    end)
  end

  @spec move(Position.t(), change()) :: Position.t() | nil
  defp move({line, _}, {:splice, first, removed, _})
       when line >= first and line < first + removed,
       do: nil

  defp move({line, col}, {:splice, first, removed, inserted}) when line >= first + removed,
    do: {line + inserted - removed, col}

  defp move({line, col}, {:range, _, {old, _}, {new, _}}) when line > old,
    do: {line + new - old, col}

  defp move({line, col}, {:range, {start, _}, {line, old_col}, {new, new_col}})
       when line > start do
    if col >= old_col, do: {new, col - old_col + new_col}, else: nil
  end

  defp move({line, _}, {:range, {start, _}, {old, _}, _}) when line > start and line < old,
    do: nil

  defp move(position, _change), do: position
end
