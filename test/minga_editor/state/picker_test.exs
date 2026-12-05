defmodule MingaEditor.State.PickerTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Theme

  describe "semantic activation offers" do
    test "retains exact item identities across same-generation reorder" do
      first = %Item{id: :first, label: "First"}
      second = %Item{id: :second, label: "Second"}

      state =
        %PickerState{picker: Picker.new([first, second], title: "Choose"), query_generation: 7}
        |> PickerState.refresh_activation_offer()

      generation = state.activation_offer.generation
      assert {:ok, 1, ^second} = PickerState.resolve_item_activation(state, generation, 2)
      assert :error = PickerState.resolve_item_activation(state, generation + 1, 2)
      assert :error = PickerState.resolve_item_activation(state, generation, 99)

      reordered = PickerState.update_picker(state, Picker.new([second, first], title: "Choose"))
      assert {:ok, 0, ^second} = PickerState.resolve_item_activation(reordered, generation, 2)
      refute reordered.activation_offer.list_revision == state.activation_offer.list_revision
    end

    test "the list revision changes for membership and window changes, not selection" do
      items = for id <- 1..102, do: %Item{id: id, label: Integer.to_string(id)}
      picker = Picker.new(items, title: "All results", results: :all)

      state =
        %PickerState{picker: picker, query_generation: 7}
        |> PickerState.refresh_activation_offer()

      moved = PickerState.update_picker(state, Picker.select_index(picker, 1))
      assert moved.activation_offer.list_revision == state.activation_offer.list_revision

      later_window = PickerState.update_picker(moved, Picker.select_index(picker, 100))
      refute later_window.activation_offer.list_revision == moved.activation_offer.list_revision

      [first, second | _] = items
      one = PickerState.update_picker(state, Picker.new([first], title: "One"))
      two = PickerState.update_picker(one, Picker.new([first, second], title: "Two"))
      removed = PickerState.update_picker(two, Picker.new([first], title: "One"))
      refute two.activation_offer.list_revision == one.activation_offer.list_revision
      refute removed.activation_offer.list_revision == two.activation_offer.list_revision
    end

    test "losing the wrap boundary invalidates a preview even if the offered rows stay the same" do
      items = for id <- 1..101, do: %Item{id: id, label: Integer.to_string(id)}

      state =
        %PickerState{
          picker: Picker.new(Enum.take(items, 100), title: "All results", results: :all),
          query_generation: 7
        }
        |> PickerState.refresh_activation_offer()

      grown =
        PickerState.update_picker(state, Picker.new(items, title: "All results", results: :all))

      assert grown.activation_offer.items == state.activation_offer.items
      refute grown.activation_offer.list_revision == state.activation_offer.list_revision
    end

    test "the bounded offer follows the selection when Up wraps beyond its first window" do
      items = for id <- 1..101, do: %Item{id: id, label: Integer.to_string(id)}
      picker = Picker.new(items, title: "Choose")

      state =
        %PickerState{picker: picker, query_generation: 7}
        |> PickerState.refresh_activation_offer()

      wrapped = PickerState.update_picker(state, Picker.move_up(picker))
      assert [{id, 100, %Item{id: 101} = item}] = wrapped.activation_offer.items
      assert {:ok, 100, ^item} = PickerState.resolve_item_activation(wrapped, 7, id)
      refute wrapped.activation_offer.list_revision == state.activation_offer.list_revision
    end

    test "offers at most the rendered result window" do
      items = for id <- 1..150, do: %Item{id: id, label: Integer.to_string(id)}

      state =
        %PickerState{picker: Picker.new(items, title: "Bounded"), query_generation: 7}
        |> PickerState.refresh_activation_offer()

      assert Enum.count_until(state.activation_offer.items, 101) == 100

      assert :error =
               PickerState.resolve_item_activation(state, state.activation_offer.generation, 101)
    end
  end

  describe "begin_fetch/1 and current_fetch?/2" do
    test "marks the picker loading and mints a fresh revision" do
      {ps, revision} = PickerState.begin_fetch(%PickerState{})

      assert ps.load_status == :loading
      assert is_reference(revision)
      assert ps.fetch_revision == revision
    end

    test "only the live revision is current (latest-wins, not FIFO)" do
      {ps, first} = PickerState.begin_fetch(%PickerState{})
      assert PickerState.current_fetch?(ps, first)

      # A newer search / project switch / reopen mints a new revision on the same
      # picker. The older in-flight fetch is now stale and must be dropped, even
      # though it was requested first. This is the latest-wins behavior the ticket
      # requires, distinct from serialized mutation effects.
      {ps, second} = PickerState.begin_fetch(ps)

      refute PickerState.current_fetch?(ps, first)
      assert PickerState.current_fetch?(ps, second)
    end

    test "same-generation refresh retains ids until the replacement removes the item" do
      item = %Item{id: :old, label: "Old"}

      state =
        %PickerState{picker: Picker.new([item], title: "Async"), query_generation: 7}
        |> PickerState.refresh_activation_offer()

      generation = state.activation_offer.generation
      {loading, _revision} = PickerState.begin_fetch(state)

      assert {:ok, 0, ^item} = PickerState.resolve_item_activation(loading, generation, 1)

      replaced = PickerState.complete_fetch(loading, Picker.new([], title: "Async"))
      assert :error = PickerState.resolve_item_activation(replaced, generation, 1)
    end

    test "nil revisions never match, including a picker with no active fetch" do
      refute PickerState.current_fetch?(%PickerState{}, nil)
      {ps, _revision} = PickerState.begin_fetch(%PickerState{})
      refute PickerState.current_fetch?(ps, nil)
    end
  end

  describe "native query edit correlation" do
    test "a fresh query session mints a generation and clears its acknowledgement" do
      state =
        %PickerState{acknowledged_query_edit_seq: 9}
        |> PickerState.begin_query_session()

      assert state.query_generation > 0
      assert state.acknowledged_query_edit_seq == 0
    end

    test "only newer edits from the current generation are accepted" do
      picker = MingaEditor.UI.Picker.new([], title: "Native")
      state = %PickerState{query_generation: 7, acknowledged_query_edit_seq: 2}

      refute PickerState.current_query_edit?(state, 6, 3)
      refute PickerState.current_query_edit?(state, 7, 2)
      assert PickerState.current_query_edit?(state, 7, 3)

      accepted = PickerState.accept_query_edit(state, picker, 3)
      assert accepted.picker == picker
      assert accepted.acknowledged_query_edit_seq == 3
      assert PickerState.accept_query_edit(accepted, nil, 2) == accepted
    end
  end

  describe "source switching" do
    test "retarget and restore preserve picker-session state as one owned transition" do
      original_item = %Item{id: :original, label: "Original"}
      original_picker = Picker.new([original_item], title: "Files")
      target_picker = Picker.new([], title: "Search")
      theme = Theme.get!(Theme.default())
      stale_revision = make_ref()
      origin = %{tab: 1, window: 3, buffer: self(), cursor: {{2, 4}, 0}}

      state =
        %PickerState{
          picker: original_picker,
          source: MingaEditor.UI.Picker.FileSource,
          restore: origin,
          restore_theme: theme,
          context: %{query: "needle"},
          query_generation: 7,
          acknowledged_query_edit_seq: 2,
          load_status: {:error, "old"},
          fetch_revision: stale_revision
        }
        |> PickerState.refresh_activation_offer()

      assert {:ok, 0, ^original_item} =
               PickerState.resolve_item_activation(state, state.activation_offer.generation, 1)

      switched =
        PickerState.retarget(
          state,
          target_picker,
          {MingaEditor.UI.Picker.ProjectSearchSource, nil, :top},
          {:switch, "#"}
        )

      assert switched.source == MingaEditor.UI.Picker.ProjectSearchSource
      assert switched.source_switch == {:switched, MingaEditor.UI.Picker.FileSource, "#"}
      assert PickerState.mode_prefix(switched) == "#"
      assert switched.load_status == :ready
      assert switched.fetch_revision == nil
      assert switched.restore == origin
      assert switched.restore_theme == theme
      assert switched.context == %{query: "needle"}
      assert switched.query_generation == 7
      assert switched.acknowledged_query_edit_seq == 2

      assert :error =
               PickerState.resolve_item_activation(switched, state.activation_offer.generation, 1)

      restored =
        PickerState.retarget(
          switched,
          original_picker,
          {MingaEditor.UI.Picker.FileSource, nil, :bottom},
          :restore
        )

      assert restored.source == MingaEditor.UI.Picker.FileSource
      assert restored.source_switch == :original
      assert PickerState.mode_prefix(restored) == ""
      assert restored.restore == origin
      assert restored.restore_theme == theme
      assert restored.context == %{query: "needle"}
      assert restored.query_generation == 7
      assert restored.acknowledged_query_edit_seq == 2
    end
  end

  describe "source ownership and fetch completion" do
    test "loading state retains only semantic source and revision correlation" do
      source = {:extension, :picker_owner}
      picker = MingaEditor.UI.Picker.new([], title: "Owned")

      state = PickerState.loading(picker, __MODULE__, source, nil, nil, %{query: "x"}, :bottom)
      {state, revision} = PickerState.begin_fetch(state)

      assert PickerState.owned_by?(state, source)
      refute PickerState.owned_by?(state, {:extension, :other})
      assert state.fetch_revision == revision
      refute Map.has_key?(Map.from_struct(state), :fetch_worker)
    end

    test "success and failure update loading status without replacing correlation" do
      source = {:extension, :picker_owner}
      picker = MingaEditor.UI.Picker.new([], title: "Owned")
      state = PickerState.loading(picker, __MODULE__, source, nil, nil, nil, :bottom)
      {state, revision} = PickerState.begin_fetch(state)
      populated = MingaEditor.UI.Picker.new([], title: "Populated")

      completed = PickerState.complete_fetch(state, populated)
      assert completed.load_status == :ready
      assert completed.fetch_revision == revision
      assert completed.callback_source == source

      failed = PickerState.fail_fetch(state, "unavailable")
      assert failed.load_status == {:error, "unavailable"}
      assert failed.fetch_revision == revision
      assert failed.callback_source == source
    end

    test "a refresh keeps the selected item where it moved; a fresh fetch keeps the position" do
      [a, b, c] = for id <- [:a, :b, :c], do: %Item{id: id, label: Atom.to_string(id)}
      shown = [a, b, c] |> Picker.new(title: "Rows") |> Picker.select_index(1)
      state = %PickerState{picker: shown}
      reordered = Picker.replace_items(shown, [c, a, b])

      {refreshing, _revision} = PickerState.begin_refresh(state)
      assert Picker.selected_id(PickerState.complete_fetch(refreshing, reordered).picker) == :b

      {fetching, _revision} = PickerState.begin_fetch(state)
      assert Picker.selected_id(PickerState.complete_fetch(fetching, reordered).picker) == :a

      # A refresh whose selected item is gone keeps the position.
      {refreshing, _revision} = PickerState.begin_refresh(state)
      without_b = Picker.replace_items(shown, [c, a])
      assert Picker.selected_id(PickerState.complete_fetch(refreshing, without_b).picker) == :a
    end
  end
end
