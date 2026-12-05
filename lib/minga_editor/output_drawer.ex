defmodule MingaEditor.OutputDrawer do
  @moduledoc "Output preset, filters, and reading position. Drawers owns visibility and focus."

  import Bitwise

  alias Minga.RenderModel.UI.OutputDrawer, as: View
  alias MingaEditor.UI.Panel.MessageStore

  @type preset :: :messages | :warnings
  @type offer :: pos_integer()
  @type action ::
          :close
          | {:visit, pos_integer()}
          | {:toggle_level, 0..3}
          | {:toggle_subsystem, 0..7}
          | {:query, String.t()}
          | :reset_filters
          | {:scrolled_away, pos_integer(), pos_integer()}
          | {:viewport, pos_integer(), non_neg_integer()}
          | :hold
          | :latest
          | {:resize, 0..255}
          | {:select, pos_integer()}
          | :open_query
          | :open_levels
          | :open_subsystems
  @type move :: :previous | :next
  @type t :: %__MODULE__{
          offer: offer(),
          preset: preset(),
          level_mask: 0..15,
          subsystem_mask: 0..255,
          query: String.t(),
          filter: View.filter(),
          selected_id: non_neg_integer(),
          anchor_id: non_neg_integer(),
          follow: boolean(),
          resume_generation: non_neg_integer(),
          scroll_sequence: non_neg_integer(),
          height_percent: 10..60
        }

  @enforce_keys [:offer, :preset, :level_mask, :filter]
  defstruct [
    :offer,
    :preset,
    :level_mask,
    :filter,
    subsystem_mask: 255,
    query: "",
    selected_id: 0,
    anchor_id: 0,
    follow: true,
    resume_generation: 0,
    scroll_sequence: 0,
    height_percent: 30
  ]

  @doc "Mints the identity of a newly presented output offer."
  @spec next_offer() :: offer()
  def next_offer, do: System.unique_integer([:positive, :monotonic])

  @doc "Starts a fresh offer with the preset defaults and its newest matching row."
  @spec open(offer(), preset(), 10..60, MessageStore.t()) :: t()
  def open(offer, preset, height_percent, store) when is_integer(offer) and offer > 0 do
    level_mask = default_levels(preset)

    %__MODULE__{
      offer: offer,
      preset: preset,
      level_mask: level_mask,
      filter: View.filter(level_mask, 255, ""),
      height_percent: height_percent
    }
    |> latest(store)
  end

  @doc "Reoffers a covered drawer without losing its filters or position."
  @spec reveal(t(), offer()) :: t()
  def reveal(%__MODULE__{offer: previous} = drawer, offer)
      when is_integer(offer) and offer > 0 and offer != previous,
      do: %{drawer | offer: offer, scroll_sequence: 0}

  @doc "Returns the title of the current preset, even when its drawer is covered."
  @spec title(t()) :: String.t()
  def title(%__MODULE__{preset: :messages}), do: "Messages"
  def title(%__MODULE__{preset: :warnings}), do: "Warnings"

  @doc "Projects the already-maintained selection and a source-free, shared row index."
  @spec view(t(), MessageStore.t(), boolean()) :: View.t()
  def view(%__MODULE__{} = drawer, %MessageStore{} = store, focused) do
    %View{
      offer: drawer.offer,
      stream_instance: store.stream_instance,
      focused: focused,
      title: title(drawer),
      level_mask: drawer.level_mask,
      subsystem_mask: drawer.subsystem_mask,
      query: drawer.query,
      selected_id: drawer.selected_id,
      follow: drawer.follow,
      anchor_id: if(drawer.follow, do: 0, else: drawer.anchor_id),
      resume_generation: drawer.resume_generation,
      scroll_sequence: drawer.scroll_sequence,
      height_percent: drawer.height_percent,
      first_retained_id: MessageStore.first_retained_id(store),
      last_id: store.next_id - 1,
      rows: store.rows
    }
  end

  @doc "Follows a matching append, or clamps any retained selection/anchor that was evicted."
  @spec appended(t(), MessageStore.t(), View.row()) :: t()
  def appended(%__MODULE__{follow: true} = drawer, store, row) do
    first = MessageStore.first_retained_id(store)

    drawer =
      if drawer.anchor_id != 0 and drawer.anchor_id < first,
        do: %{drawer | anchor_id: first_match(:gb_trees.iterator(store.rows), drawer.filter)},
        else: drawer

    cond do
      View.matches?(row, drawer.filter) -> %{drawer | selected_id: row.id}
      drawer.selected_id < first -> %{drawer | selected_id: 0}
      true -> drawer
    end
  end

  def appended(%__MODULE__{follow: false} = drawer, store, row) do
    first = MessageStore.first_retained_id(store)
    selected_id = clamp_after_append(drawer.selected_id, drawer.filter, store, first, row)

    anchor_id =
      if drawer.anchor_id == drawer.selected_id,
        do: selected_id,
        else: clamp_after_append(drawer.anchor_id, drawer.filter, store, first, row)

    %{drawer | selected_id: selected_id, anchor_id: anchor_id}
  end

  @doc "Looks up a row only when it still passes the current filters."
  @spec rendered?(t(), MessageStore.t(), term()) :: boolean()
  def rendered?(%__MODULE__{} = drawer, store, id) when is_integer(id) and id > 0 do
    case MessageStore.row(store, id) do
      {:value, row} -> View.matches?(row, drawer.filter)
      :none -> false
    end
  end

  def rendered?(%__MODULE__{}, _store, _id), do: false

  @doc "Applies local and targeted row/filter controls; unsupported input is a no-op."
  @spec change(t(), MessageStore.t(), action() | {:move, move()} | {:resize_by, integer()}) :: t()
  def change(drawer, store, {:toggle_level, index}) when index in 0..3,
    do:
      refilter(
        drawer,
        store,
        bxor(drawer.level_mask, 1 <<< index),
        drawer.subsystem_mask,
        drawer.query
      )

  def change(drawer, store, {:toggle_subsystem, index}) when index in 0..7,
    do:
      refilter(
        drawer,
        store,
        drawer.level_mask,
        bxor(drawer.subsystem_mask, 1 <<< index),
        drawer.query
      )

  def change(drawer, store, {:query, query})
      when is_binary(query) and byte_size(query) <= 65_535 do
    if String.valid?(query),
      do: refilter(drawer, store, drawer.level_mask, drawer.subsystem_mask, query),
      else: drawer
  end

  def change(drawer, store, :reset_filters),
    do: refilter(drawer, store, default_levels(drawer.preset), 255, "")

  def change(drawer, store, {:scrolled_away, id, sequence})
      when sequence in 1..0xFFFF_FFFF do
    if Integer.mod(sequence - drawer.scroll_sequence, 0x1_0000_0000) in 1..0x7FFF_FFFF do
      drawer = %{drawer | scroll_sequence: sequence}
      if rendered?(drawer, store, id), do: %{drawer | follow: false, anchor_id: id}, else: drawer
    else
      drawer
    end
  end

  def change(
        %__MODULE__{resume_generation: generation} = drawer,
        store,
        {:viewport, id, generation}
      ) do
    if rendered?(drawer, store, id), do: %{drawer | anchor_id: id}, else: drawer
  end

  def change(%__MODULE__{selected_id: id} = drawer, _store, :hold) when id > 0,
    do: %{drawer | follow: false}

  def change(drawer, store, {:select, id}) do
    if rendered?(drawer, store, id), do: select(drawer, id), else: drawer
  end

  def change(drawer, store, {:move, direction}) when direction in [:previous, :next] do
    iterator = move_iterator(store.rows, drawer.selected_id, direction)

    case first_match(iterator, drawer.filter) do
      0 -> drawer
      id -> select(drawer, id)
    end
  end

  def change(drawer, store, :latest) do
    %{latest(drawer, store) | resume_generation: rem(drawer.resume_generation + 1, 0x1_0000_0000)}
  end

  def change(drawer, _store, {:resize, percent}) when is_integer(percent) and percent in 0..255,
    do: resize(drawer, percent)

  def change(drawer, _store, {:resize_by, delta}) when is_integer(delta),
    do: resize(drawer, drawer.height_percent + delta)

  def change(drawer, _store, _action), do: drawer

  @spec default_levels(preset()) :: 12 | 14
  defp default_levels(:warnings), do: 12
  defp default_levels(:messages), do: 14

  @spec refilter(t(), MessageStore.t(), 0..15, 0..255, String.t()) :: t()
  defp refilter(
         %__MODULE__{level_mask: levels, subsystem_mask: systems, query: query} = drawer,
         _store,
         levels,
         systems,
         query
       ),
       do: drawer

  defp refilter(drawer, store, levels, systems, query) do
    drawer = %{
      drawer
      | level_mask: levels,
        subsystem_mask: systems,
        query: query,
        filter: View.filter(levels, systems, query)
    }

    if drawer.follow do
      latest(drawer, store)
    else
      selected_id =
        if rendered?(drawer, store, drawer.selected_id),
          do: drawer.selected_id,
          else: first_match(:gb_trees.iterator(store.rows), drawer.filter)

      anchor_id =
        if rendered?(drawer, store, drawer.anchor_id),
          do: drawer.anchor_id,
          else: clamp_anchor(drawer, store)

      %{drawer | selected_id: selected_id, anchor_id: anchor_id}
    end
  end

  @spec latest(t(), MessageStore.t()) :: t()
  defp latest(drawer, store) do
    id = first_match(:gb_trees.iterator(store.rows, :reversed), drawer.filter)
    %{drawer | follow: true, selected_id: id, anchor_id: 0}
  end

  @spec select(t(), pos_integer()) :: t()
  defp select(drawer, id), do: %{drawer | selected_id: id, follow: false}

  @spec clamp_after_append(
          non_neg_integer(),
          View.filter(),
          MessageStore.t(),
          pos_integer(),
          View.row()
        ) :: non_neg_integer()
  defp clamp_after_append(0, filter, _store, _first, row),
    do: if(View.matches?(row, filter), do: row.id, else: 0)

  defp clamp_after_append(id, _filter, _store, first, _row) when id >= first, do: id

  defp clamp_after_append(_id, filter, store, _first, _row),
    do: first_match(:gb_trees.iterator(store.rows), filter)

  @spec clamp_anchor(t(), MessageStore.t()) :: non_neg_integer()
  defp clamp_anchor(drawer, store) do
    case first_match(:gb_trees.iterator_from(drawer.anchor_id, store.rows), drawer.filter) do
      0 -> first_match(:gb_trees.iterator(store.rows, :reversed), drawer.filter)
      id -> id
    end
  end

  @spec resize(t(), integer()) :: t()
  defp resize(drawer, percent), do: %{drawer | height_percent: min(60, max(10, percent))}

  @spec move_iterator(View.rows(), non_neg_integer(), move()) :: term()
  defp move_iterator(rows, id, :next), do: :gb_trees.iterator_from(id + 1, rows)
  defp move_iterator(rows, 0, :previous), do: :gb_trees.iterator(rows, :reversed)
  defp move_iterator(rows, id, :previous), do: :gb_trees.iterator_from(id - 1, rows, :reversed)

  @spec first_match(term(), View.filter()) :: non_neg_integer()
  defp first_match(iterator, filter) do
    case :gb_trees.next(iterator) do
      :none -> 0
      {id, row, rest} -> if View.matches?(row, filter), do: id, else: first_match(rest, filter)
    end
  end
end
