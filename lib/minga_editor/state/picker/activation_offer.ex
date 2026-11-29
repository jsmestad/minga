defmodule MingaEditor.State.Picker.ActivationOffer do
  @moduledoc """
  Owns the bounded, opaque identities offered by the current picker snapshot.

  Native frontends return the generation and activation id exactly as rendered.
  The editor resolves that pair back to the item captured here.

  The list revision names the order, membership and wrap boundary of offered rows within a generation. Changes to selection alone leave it unchanged.
  """

  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Item

  @max_items 100
  @max_u32 4_294_967_295

  @type generation :: non_neg_integer()
  @type activation_id :: pos_integer()
  @type item_entry :: {activation_id(), non_neg_integer(), Item.t()}

  @type t :: %__MODULE__{
          generation: generation(),
          list_revision: non_neg_integer(),
          covers_all?: boolean(),
          items: [item_entry()],
          next_activation_id: activation_id()
        }

  @enforce_keys [:generation]
  defstruct generation: 1, list_revision: 0, covers_all?: true, items: [], next_activation_id: 1

  @doc "Reconciles a picker offer while preserving opaque ids for retained semantic items."
  @spec refresh(t(), Picker.t() | nil, generation()) :: t()
  def refresh(%__MODULE__{generation: generation} = offer, picker, generation) do
    {items, next_id, covers_all?} =
      build_item_entries(picker, offer.items, offer.next_activation_id)

    revision =
      if offer.covers_all? == covers_all? and same_rows?(offer.items, items),
        do: offer.list_revision,
        else: rem(offer.list_revision + 1, @max_u32 + 1)

    %{
      offer
      | items: items,
        next_activation_id: next_id,
        list_revision: revision,
        covers_all?: covers_all?
    }
  end

  def refresh(%__MODULE__{}, picker, generation) do
    {items, next_id, covers_all?} = build_item_entries(picker, [], 1)

    %__MODULE__{
      generation: generation,
      covers_all?: covers_all?,
      items: items,
      next_activation_id: next_id
    }
  end

  @spec same_rows?([item_entry()], [item_entry()]) :: boolean()
  defp same_rows?([], []), do: true

  defp same_rows?([{id, index, _} | previous], [{id, index, _} | items]),
    do: same_rows?(previous, items)

  defp same_rows?(_previous, _items), do: false

  @doc "Returns the exact bounded item window represented by this offer."
  @spec offered_items(t()) :: [item_entry()]
  def offered_items(%__MODULE__{items: items}), do: items

  @doc "Resolves an item only when both opaque identity components match this offer."
  @spec resolve_item(t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer(), Item.t()} | :error
  def resolve_item(%__MODULE__{generation: generation, items: items}, generation, activation_id) do
    case List.keyfind(items, activation_id, 0) do
      {^activation_id, index, item} -> {:ok, index, item}
      nil -> :error
    end
  end

  def resolve_item(%__MODULE__{}, _generation, _activation_id), do: :error

  @spec build_item_entries(Picker.t() | nil, [item_entry()], activation_id()) ::
          {[item_entry()], activation_id(), boolean()}
  defp build_item_entries(nil, _previous, next_id), do: {[], next_id, true}

  defp build_item_entries(%Picker{} = picker, previous, next_id) do
    prior_ids =
      Map.new(previous, fn {activation_id, _index, item} -> {item.id, activation_id} end)

    {rows, start_index} = window_start(picker)
    {offered, rest} = Enum.split(rows, @max_items)

    {items, {next_id, _end_index}} =
      Enum.map_reduce(offered, {next_id, start_index}, fn item, {candidate_id, index} ->
        case Map.fetch(prior_ids, item.id) do
          {:ok, activation_id} -> {{activation_id, index, item}, {candidate_id, index + 1}}
          :error -> {{candidate_id, index, item}, {advance(candidate_id), index + 1}}
        end
      end)

    {items, next_id, start_index == 0 and rest == []}
  end

  @spec window_start(Picker.t()) :: {[Item.t()], non_neg_integer()}
  defp window_start(%Picker{filtered: filtered, selected: selected}) do
    start_index = selected - rem(selected, @max_items)
    {Enum.drop(filtered, start_index), start_index}
  end

  @spec advance(activation_id()) :: activation_id()
  defp advance(@max_u32), do: 1
  defp advance(id), do: id + 1
end
