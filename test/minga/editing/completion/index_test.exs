defmodule Minga.Editing.Completion.IndexTest do
  use ExUnit.Case, async: true

  alias Minga.Editing.Completion.Index
  alias Minga.Editing.Completion.Item

  defp item(provider, label, fields \\ %{}) do
    Item.from_lsp(provider, Map.merge(%{"label" => label}, fields))
  end

  test "provider arrival order cannot change deterministic ranking" do
    alpha = [item(:alpha, "map"), item(:alpha, "max")]
    beta = [item(:beta, "macro"), item(:beta, "map_set")]

    first =
      Index.empty()
      |> Index.put_provider(:alpha, alpha, false)
      |> Index.put_provider(:beta, beta, false)
      |> Index.snapshot("ma")

    second =
      Index.empty()
      |> Index.put_provider(:beta, beta, false)
      |> Index.put_provider(:alpha, alpha, false)
      |> Index.snapshot("ma")

    assert Enum.map(first.items, &Item.wire_id/1) == Enum.map(second.items, &Item.wire_id/1)
  end

  test "from_items retains each provider identity for exact lookup" do
    alpha = item(:alpha, "map")
    beta = item(:beta, "map")
    index = Index.from_items([alpha, beta])

    assert Index.find_item(index, alpha.id) == alpha
    assert Index.find_item(index, beta.id) == beta
  end

  test "collapses true provider-local duplicates while preserving overloads and sources" do
    duplicate = item(:alpha, "map", %{"detail" => "map(enum, fun)"})
    overload = item(:alpha, "map", %{"detail" => "map(enum, module, fun)"})
    other_source = item(:beta, "map", %{"detail" => "map(enum, fun)"})

    snapshot =
      Index.empty()
      |> Index.put_provider(:alpha, [duplicate, duplicate, overload], false)
      |> Index.put_provider(:beta, [other_source], false)
      |> Index.snapshot("map")

    assert snapshot.total_count == 3
    assert snapshot.matched_count == 3

    assert Enum.map(snapshot.items, & &1.detail) |> Enum.sort() ==
             ["map(enum, fun)", "map(enum, fun)", "map(enum, module, fun)"]

    assert MapSet.new(snapshot.items, & &1.source) == MapSet.new(["alpha", "beta"])
  end

  test "exact prefix and fuzzy matches expose ranges and preselect wins initial selection" do
    items = [
      item(:provider, "map", %{"preselect" => true, "sortText" => "z"}),
      item(:provider, "map_reduce", %{"sortText" => "a"}),
      item(:provider, "my_adapter", %{"sortText" => "b"})
    ]

    index = Index.put_provider(Index.empty(), :provider, items, false)

    assert [%{label: "map", match_ranges: [{0, 3}]} | _] = Index.snapshot(index, "map").items
    assert [%{label: "map", match_ranges: [{0, 2}]} | _] = Index.snapshot(index, "ma").items

    fuzzy = Index.snapshot(index, "mad")

    assert Enum.any?(
             fuzzy.items,
             &(&1.label == "my_adapter" and &1.match_ranges == [{0, 1}, {3, 2}])
           )
  end

  test "match ranges use Unicode codepoint offsets for decomposed graphemes" do
    index = Index.from_items([item(:provider, "e\u0301x")])

    assert [%{match_ranges: [{0, 2}]}] = Index.snapshot(index, "e\u0301").items
    assert [%{match_ranges: [{2, 1}]}] = Index.snapshot(index, "x").items
  end

  test "omits ranges when provider filter text cannot map to the displayed label" do
    index = Index.from_items([item(:provider, "display", %{"filterText" => "searchable"})])

    assert [%{label: "display", match_ranges: []}] = Index.snapshot(index, "sea").items
  end

  test "expanding case normalization maps ranges back to original label codepoints" do
    index = Index.from_items([item(:provider, "İx")])

    assert [%{match_ranges: [{0, 1}]}] = Index.snapshot(index, "i").items
    assert [%{match_ranges: [{0, 1}]}] = Index.snapshot(index, "i\u0307").items
    assert [%{match_ranges: [{1, 1}]}] = Index.snapshot(index, "x").items
  end

  test "caps compact match ranges at the u8 wire boundary" do
    ranges_for = fn count ->
      query = String.duplicate("a", count)
      candidate = String.duplicate("ab", count)
      index = Index.from_items([item(:provider, candidate)])
      [%{match_ranges: ranges}] = Index.snapshot(index, query).items
      ranges
    end

    assert Enum.count_until(ranges_for.(255), 256) == 255
    assert Enum.count_until(ranges_for.(256), 256) == 255
  end

  test "snapshots enforce the 200-item cutoff without ignoring later candidates" do
    for count <- [199, 200, 201, 1_000] do
      items =
        for index <- 1..(count - 1) do
          item(:scale, "candidate_#{index}")
        end

      best = item(:late, "candidate")

      snapshot =
        Index.empty()
        |> Index.put_provider(:scale, items, false)
        |> Index.put_provider(:late, [best], false)
        |> Index.snapshot("candidate")

      assert snapshot.total_count == count
      assert snapshot.matched_count == count
      assert snapshot.work_count == count
      assert length(snapshot.items) == min(count, 200)
      assert [%{id: id} | _] = snapshot.items
      assert id == best.id
    end
  end

  test "bounded snapshots retain a matching stable selection across provider merges" do
    selected = item(:alpha, "match_z")

    index =
      Index.empty()
      |> Index.put_provider(:alpha, [selected], false)
      |> Index.put_provider(:beta, [item(:beta, "match_a"), item(:beta, "match_b")], false)

    snapshot = Index.snapshot(index, "match", 2, selected.id)

    assert [_, _] = snapshot.items
    assert Enum.any?(snapshot.items, &(&1.id == selected.id))
  end
end
