defmodule Minga.RenderModel.UI.OutputDrawer do
  @moduledoc "Source-free output drawer state and bounded retained row projection."

  import Bitwise

  @type row :: %{
          id: pos_integer(),
          level: 0..3,
          subsystem: 0..7,
          ts_secs: non_neg_integer(),
          has_source: boolean(),
          text: String.t()
        }
  @type rows :: :gb_trees.tree(pos_integer(), row())
  @type filter :: {0..15, 0..255, String.t()}
  @type t :: %__MODULE__{
          offer: non_neg_integer(),
          stream_instance: non_neg_integer(),
          focused: boolean(),
          title: String.t(),
          level_mask: 0..15,
          subsystem_mask: 0..255,
          query: String.t(),
          selected_id: non_neg_integer(),
          follow: boolean(),
          anchor_id: non_neg_integer(),
          resume_generation: non_neg_integer(),
          scroll_sequence: non_neg_integer(),
          height_percent: 10..60,
          first_retained_id: non_neg_integer(),
          last_id: non_neg_integer(),
          rows: rows()
        }

  defstruct offer: 0,
            stream_instance: 0,
            focused: false,
            title: "",
            level_mask: 0,
            subsystem_mask: 0,
            query: "",
            selected_id: 0,
            follow: false,
            anchor_id: 0,
            resume_generation: 0,
            scroll_sequence: 0,
            height_percent: 30,
            first_retained_id: 0,
            last_id: 0,
            rows: :gb_trees.empty()

  @doc "Returns the default hidden view for a fresh render keyframe."
  @spec hidden() :: t()
  # Construct the opaque tree at runtime instead of copying the literal struct default.
  def hidden, do: %__MODULE__{rows: :gb_trees.empty()}

  @doc "Returns the newest retained ID, including rows that do not match the filters."
  @spec last_id(t()) :: non_neg_integer()
  def last_id(%__MODULE__{last_id: id}), do: id

  @doc "Projects matching rows strictly after the cursor, oldest first."
  @spec rows_since(t(), non_neg_integer()) :: [row()]
  def rows_since(%__MODULE__{offer: 0}, _since_id), do: []

  def rows_since(%__MODULE__{} = drawer, since_id) do
    filter = filter(drawer.level_mask, drawer.subsystem_mask, drawer.query)
    iterator = :gb_trees.iterator_from(since_id + 1, drawer.rows)
    collect_rows(:gb_trees.next(iterator), filter, [])
  end

  @doc "Prepares the shared case-insensitive predicate for a set of filters."
  @spec filter(0..15, 0..255, String.t()) :: filter()
  def filter(level_mask, subsystem_mask, query),
    do: {level_mask, subsystem_mask, String.downcase(query)}

  @doc "True when the row passes the drawer's level, subsystem, and text filters."
  @spec matches?(row(), filter()) :: boolean()
  def matches?(row, {levels, subsystems, query}) do
    (levels &&& 1 <<< row.level) != 0 and (subsystems &&& 1 <<< row.subsystem) != 0 and
      (query == "" or String.contains?(String.downcase(row.text), query))
  end

  @spec collect_rows(:none | {pos_integer(), row(), term()}, filter(), [row()]) :: [row()]
  defp collect_rows(:none, _filter, acc), do: Enum.reverse(acc)

  defp collect_rows({_id, row, iterator}, filter, acc) do
    acc = if matches?(row, filter), do: [row | acc], else: acc
    collect_rows(:gb_trees.next(iterator), filter, acc)
  end
end
