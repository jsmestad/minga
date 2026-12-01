defmodule MingaEditor.RenderModel.Window.ResidentBuildTest do
  use ExUnit.Case, async: true

  alias Minga.Core.Decorations
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowSplice
  alias MingaEditor.RenderModel.Window.ResidentBuild
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.RowLayout
  alias MingaEditor.RenderModel.Window.SourceOffsetMap
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.UI.FontRegistry

  test "hydration rejects ranged and incomplete sources before composition" do
    for source <- [
          {:ranges, [{0, ["visible"]}]},
          {:ranges, [{120, ["visible"]}]},
          {:complete, ["visible"]}
        ] do
      inputs = %{
        source: source,
        plan: {:hydrate, :composition_context},
        line_count: 300,
        compose_fp: 1,
        compose_base_fp: 1,
        highlight_pending?: false,
        highlight_fp: nil,
        palette_fp: fn -> nil end,
        highlight_cursor: nil,
        highlight_synced?: true,
        candidate_hashes: fn _cursor -> flunk("hydration must not compare rows") end,
        reset?: false,
        hydration_reason: nil,
        keyframe?: false,
        retained_rows: %{},
        edit_deltas: [],
        font_registry: FontRegistry.new(),
        build_all: fn _ -> flunk("must reject incomplete source before composition") end,
        build_dirty: fn _, _ -> flunk("hydration must not enter the splice path") end
      }

      assert_raise ArgumentError,
                   "resident hydration requires a complete source from line zero",
                   fn ->
                     ResidentBuild.run(nil, inputs)
                   end
    end
  end

  test "splice plans reject source that does not cover the changed lines" do
    for plan <- [
          {:splices, [{50, 1, 3}]},
          {:splices, [{49, 1, 1}, {51, 1, 1}]},
          {:splices, [{50, 1, 1}, {60, 1, 1}]}
        ] do
      assert_raise ArgumentError, "resident splice source does not cover inserted rows", fn ->
        ResidentBuild.run(nil, %{
          source: {:ranges, [{50, ["only one line"]}]},
          plan: plan,
          keyframe?: false
        })
      end
    end
  end

  test "two local wrap edits use immutable-base visual ranks and preserve suffix hits" do
    suffix = group(2, 3, ["😀", "h"])
    original = [group(0, 1, ["a"]), group(1, 2, ["bc", "de"]), suffix]
    first = group(0, 1, ["a", "b", "c"])
    second = group(1, 2, ["de"])
    {base, _, _} = run_groups(nil, {:hydrate, :initial}, 3, original)

    {updated, result, _} =
      run_groups(base, {:splices, [{0, 1, 1}, {1, 1, 1}]}, 3, [first, second])

    assert %{base_row_count: 5, result_row_count: 6, splices: [one, two]} = result.row_delta
    assert {one.start_index, one.delete_count, RowSplice.insert_count(one)} == {0, 1, 3}
    assert {two.start_index, two.delete_count, RowSplice.insert_count(two)} == {1, 2, 1}
    assert result.source_splices == [{0, 1, 1}, {1, 1, 1}]
    assert result.work.rows_visited == 7
    assert ResidentStore.entry_at(base.store, 4) == ResidentStore.entry_at(updated.store, 5)

    {fresh, _, _} = run_groups(nil, {:hydrate, :initial}, 3, [first, second, suffix])
    assert ResidentStore.payloads(updated.store) == ResidentStore.payloads(fresh.store)
    assert ResidentStore.digest(updated.store) == ResidentStore.digest(fresh.store)

    assert {:ok, continuation} = ResidentStore.payload_at(updated.store, 5)
    assert VisualRow.source_position(continuation, 0) == {:ok, {2, 4}}
  end

  test "newline splice retains suffix row identity and reprojects source lines lazily" do
    {base, _, _} =
      run_groups(nil, {:hydrate, :initial}, 2, [
        group(0, 1, ["ab", "cd"]),
        group(1, 2, ["é", "f"])
      ])

    {grown, result, _} =
      run_groups(base, {:splices, [{0, 1, 2}]}, 3, [group(0, 1, ["ab"]), group(1, 3, ["cd"])])

    assert %{base_row_count: 4, result_row_count: 4, splices: [splice]} = result.row_delta
    assert {splice.start_index, splice.delete_count, RowSplice.insert_count(splice)} == {0, 2, 2}
    assert ResidentStore.entry_at(base.store, 3) == ResidentStore.entry_at(grown.store, 3)
    assert {:ok, continuation} = ResidentStore.payload_at(grown.store, 3)
    assert VisualRow.source_position(continuation, 0) == {:ok, {2, 2}}

    {restored, _, _} = run_groups(grown, {:splices, [{0, 2, 1}]}, 2, [group(0, 1, ["ab", "cd"])])
    assert ResidentStore.payloads(restored.store) == ResidentStore.payloads(base.store)
  end

  describe "closed folds" do
    # One row per line, hidden or not; a closed fold's first line shows its header, which stands for that line only.
    defp folded_groups(ids, folds) do
      headers = Map.new(folds)

      ids
      |> Enum.with_index()
      |> Map.new(fn {id, line} ->
        rows =
          if Map.has_key?(headers, line) do
            fold_header(line, id, headers[line] - line)
          else
            Enum.map(
              group(line, id, ["line #{id}"]),
              &VisualRow.with_retention(&1, id + 1, false)
            )
          end

        {line, rows}
      end)
    end

    defp fold_header(line, id, hidden) do
      [entry] = group(line, id, ["line #{id} ··· #{hidden} folded"])

      row = %{
        entry.row
        | row_id: Row.stable_id(:fold_start, id),
          row_type: :fold_start,
          source_lines: 1,
          content_hash: Row.compute_fold_hash(entry.row.text, [], 1)
      }

      # A header is retained on its own input, and also carries the hash of the line it sits on.
      [
        %{entry | row: row}
        |> VisualRow.with_retention({:header, id, hidden} |> :erlang.phash2(), false)
        |> VisualRow.with_wrap_line_hash(id + 1)
      ]
    end

    defp folded_inputs(ids, folds, overrides \\ %{}) do
      groups = folded_groups(ids, folds)
      count = length(ids)

      Map.merge(
        %{
          source: {:complete, List.duplicate("", count)},
          line_count: count,
          compose_fp: 1,
          compose_base_fp: 1,
          highlight_pending?: false,
          highlight_fp: nil,
          palette_fp: fn -> nil end,
          highlight_cursor: :current_cursor,
          highlight_synced?: true,
          candidate_hashes: fn _cursor -> flunk("only a restyle plan compares rows") end,
          reset?: false,
          hydration_reason: nil,
          retained_rows: %{},
          edit_deltas: [],
          layout: fold_layout(folds, count),
          keyframe?: false,
          font_registry: FontRegistry.new(),
          build_all: fn registry ->
            {Enum.flat_map(0..(count - 1)//1, &Map.fetch!(groups, &1)), registry}
          end,
          build_dirty: fn dirty, registry ->
            {Map.take(groups, MapSet.to_list(dirty)), registry}
          end
        },
        overrides
      )
    end

    defp fold_layout(folds, count) do
      folds
      |> Enum.reduce(MingaEditor.FoldMap.new(), fn {first, last}, map ->
        MingaEditor.FoldMap.fold(map, Minga.Editing.Fold.Range.new!(first, last))
      end)
      |> RowLayout.new(Decorations.new(), count)
    end

    defp folded_run(previous, ids, folds, overrides \\ %{}) do
      inputs = folded_inputs(ids, folds, overrides)
      ResidentBuild.run(previous, Map.put(inputs, :plan, ResidentBuild.plan(previous, inputs)))
    end

    defp splice_shape(result),
      do:
        Enum.map(
          result.row_delta.splices,
          &{&1.start_index, &1.delete_count, RowSplice.insert_count(&1)}
        )

    test "closing a fold replaces its first line's row with the header, and keeps the rows of the lines it hides" do
      ids = Enum.to_list(0..49)
      {plain, _, _} = folded_run(nil, ids, [])

      {closed, result, _} = folded_run(plain, ids, [{10, 30}])

      assert splice_shape(result) == [{10, 1, 1}]
      assert result.source_splices == [{10, 1, 1}]
      assert ResidentStore.size(closed.store) == 50
      assert ResidentStore.line_count(closed.store) == 50
      assert RowLayout.folds(closed.layout) == [{10, 30}]
      assert RowLayout.hidden_ranges(closed.layout) == [{11, 20}]

      {fresh, _, _} = folded_run(nil, ids, [{10, 30}])
      assert ResidentStore.payloads(closed.store) == ResidentStore.payloads(fresh.store)
      assert ResidentStore.digest(closed.store) == ResidentStore.digest(fresh.store)

      # The rows the fold hides and the rows after it are the same rows, on the same lines.
      assert ResidentStore.entry_at(plain.store, 20) == ResidentStore.entry_at(closed.store, 20)
      assert ResidentStore.entry_at(plain.store, 31) == ResidentStore.entry_at(closed.store, 31)
      assert ResidentStore.visual_rank(closed.store, 31) == 31
      assert ResidentStore.visual_rank(closed.store, 20) == 20
    end

    test "opening a fold replaces its header with its first line's row, without a full build" do
      ids = Enum.to_list(0..49)
      {closed, _, _} = folded_run(nil, ids, [{10, 30}, {40, 45}])

      {opened, result, _} = folded_run(closed, ids, [{40, 45}])

      assert splice_shape(result) == [{10, 1, 1}]
      assert RowLayout.folds(opened.layout) == [{40, 45}]

      {fresh, _, _} = folded_run(nil, ids, [{40, 45}])
      assert ResidentStore.payloads(opened.store) == ResidentStore.payloads(fresh.store)
    end

    test "a fold that opens before the highlight follows the text forgets the highlight, so its lines are compared" do
      ids = Enum.to_list(0..49)
      {closed, _, _} = folded_run(nil, ids, [{10, 30}])
      assert closed.highlight_cursor == :current_cursor

      # The fold's first line is rebuilt from a highlight that does not describe it yet, and no edit stamped it. The
      # next restyle must compare every line.
      {opened, _, _} = folded_run(closed, ids, [], %{highlight_synced?: false})
      assert opened.highlight_cursor == nil
      assert opened.highlight_fp == nil

      # With the highlight in step, the opened lines are painted from it and nothing is forgotten.
      {opened, _, _} = folded_run(closed, ids, [], %{highlight_synced?: true})
      assert opened.highlight_cursor == :current_cursor
    end

    test "a frame with no edit and the same folds reuses the store" do
      ids = Enum.to_list(0..19)
      {closed, _, _} = folded_run(nil, ids, [{3, 9}])

      assert ResidentBuild.plan(closed, folded_inputs(ids, [{3, 9}])) == :reuse
    end

    test "an edit inside a closed fold rebuilds its header with the new line count" do
      ids = Enum.to_list(0..49)
      {closed, _, _} = folded_run(nil, ids, [{10, 30}])

      # One line is added among the hidden lines, so the fold now covers lines 10 to 31.
      grown_ids = Enum.take(ids, 15) ++ [900] ++ Enum.drop(ids, 15)
      edit = Minga.Buffer.EditDelta.insertion(0, {15, 0}, "new\n", {16, 0})

      {grown, result, _} = folded_run(closed, grown_ids, [{10, 31}], %{edit_deltas: [edit]})

      # The edit's own lines, and the header, which now names one more hidden line.
      assert splice_shape(result) == [{10, 1, 1}, {15, 1, 2}]
      assert ResidentStore.line_count(grown.store) == 51

      {fresh, _, _} = folded_run(nil, grown_ids, [{10, 31}])
      assert ResidentStore.payloads(grown.store) == ResidentStore.payloads(fresh.store)
      assert ResidentStore.digest(grown.store) == ResidentStore.digest(fresh.store)
    end

    test "new highlight spans restyle a line after a fold and a line the fold hides alike" do
      ids = Enum.to_list(0..49)
      {closed, _, _} = folded_run(nil, ids, [{10, 30}])

      # Line 40 is now painted from a different hash; so is hidden line 20, whose row is kept and repainted.
      assert ResidentBuild.restyle_splices(closed.store, [], [{40, :different}]) == [{40, 1, 1}]
      assert ResidentBuild.restyle_splices(closed.store, [], [{20, :different}]) == [{20, 1, 1}]

      # The fold's header is compared as the line it sits on: unchanged when that line's hash is unchanged.
      assert ResidentBuild.restyle_splices(closed.store, [], [{10, 11}]) == []
      assert ResidentBuild.restyle_splices(closed.store, [], [{10, :different}]) == [{10, 1, 1}]
    end
  end

  describe "two structural edits far apart in one frame" do
    setup do
      original = for line <- 0..5, do: group(line, line + 1, ["line #{line}"])
      {base, _, _} = run_groups(nil, {:hydrate, :initial}, 6, original)
      %{base: base}
    end

    test "each edit is its own splice, and the rows between them are kept, not rebuilt", %{
      base: base
    } do
      # Line 1 becomes three lines and line 5 becomes two. The second splice addresses the store before
      # the first one grew it, and reads its new lines two lines further down.
      inserted = [
        group(1, 11, ["one a"]),
        group(2, 12, ["one b"]),
        group(3, 13, ["one c"]),
        group(7, 14, ["five a"]),
        group(8, 15, ["five b"])
      ]

      {updated, result, _} =
        run_groups(base, {:splices, [{1, 1, 3}, {5, 1, 2}]}, 9, inserted)

      assert %{base_row_count: 6, result_row_count: 9, splices: [one, two]} = result.row_delta
      assert {one.start_index, one.delete_count, RowSplice.insert_count(one)} == {1, 1, 3}
      assert {two.start_index, two.delete_count, RowSplice.insert_count(two)} == {5, 1, 2}
      assert result.source_splices == [{1, 1, 3}, {5, 1, 2}]
      assert result.rasterized == 5

      for {before, later} <- [{0, 0}, {2, 4}, {3, 5}, {4, 6}] do
        assert ResidentStore.entry_at(base.store, before) ==
                 ResidentStore.entry_at(updated.store, later)
      end

      assert ResidentStore.line_count(updated.store) == 9
      assert ResidentStore.visual_rank(updated.store, 7) == 7
    end

    test "a large deletion and an insertion elsewhere stay two splices", %{base: base} do
      {updated, result, _} =
        run_groups(base, {:splices, [{0, 3, 1}, {5, 1, 2}]}, 5, [
          group(0, 21, ["joined"]),
          group(3, 22, ["five a"]),
          group(4, 23, ["five b"])
        ])

      assert %{base_row_count: 6, result_row_count: 5, splices: [one, two]} = result.row_delta
      assert {one.start_index, one.delete_count, RowSplice.insert_count(one)} == {0, 3, 1}
      assert {two.start_index, two.delete_count, RowSplice.insert_count(two)} == {5, 1, 2}
      assert ResidentStore.entry_at(base.store, 3) == ResidentStore.entry_at(updated.store, 1)
      assert ResidentStore.entry_at(base.store, 4) == ResidentStore.entry_at(updated.store, 2)
    end

    test "the plan keeps distant edits apart instead of spanning them", %{base: base} do
      deltas = [line_delta(1, 1, 3), line_delta(7, 7, 8)]

      assert ResidentBuild.plan(base, plan_inputs(deltas, 9)) ==
               {:splices, [{1, 1, 3}, {5, 1, 2}]}
    end

    test "an in-place edit beside a structural edit elsewhere is still two splices", %{base: base} do
      deltas = [line_delta(0, 0, 0), line_delta(4, 4, 6)]

      assert ResidentBuild.plan(base, plan_inputs(deltas, 8)) ==
               {:splices, [{0, 1, 1}, {4, 1, 3}]}
    end

    test "edits whose line counts do not reach the new document hydrate", %{base: base} do
      assert {:hydrate, _reason} =
               ResidentBuild.plan(base, plan_inputs([line_delta(1, 1, 3)], 6))
    end
  end

  describe "restyle_splices/3" do
    test "restyles each changed line in place, joins neighbours, and keeps edits as their own splices" do
      # Each case: stored hashes, the frame's edit splices, the current hashes, the expected splices.
      cases = [
        {"identical rows need nothing", [1, 2, 3], [], [1, 2, 3], []},
        {"each changed line is its own splice", [1, 2, 3, 4, 5], [], [1, 9, 3, 4, 8],
         [{1, 1, 1}, {4, 1, 1}]},
        {"changed neighbours share one in-place splice", [1, 2, 3, 4], [], [1, 9, 8, 4],
         [{1, 2, 2}]},
        {"an edit keeps its splice and later lines map past it", [1, 2, 3, 4, 5], [{2, 1, 3}],
         [1, 2, 0, 0, 0, 4, 9], [{2, 1, 3}, {4, 1, 1}]},
        {"a changed line just before an edit stays in place", [1, 2, 3], [{1, 1, 2}],
         [9, 0, 0, 3], [{0, 1, 1}, {1, 1, 2}]},
        {"a changed line just after an edit stays in place", [1, 2, 3], [{0, 1, 2}], [0, 0, 9, 3],
         [{0, 1, 2}, {1, 1, 1}]},
        {"a run on both sides of an edit is two runs", [1, 2, 3, 4, 5], [{2, 1, 2}],
         [8, 9, 0, 0, 7, 6], [{0, 2, 2}, {2, 1, 2}, {3, 2, 2}]},
        {"lines joined at the end of the store", [1, 2, 3, 4, 5, 6], [{4, 2, 1}], [1, 2, 3, 9, 0],
         [{3, 1, 1}, {4, 2, 1}]},
        {"two edits with changed lines between and after", [1, 2, 3, 4, 5, 6],
         [{0, 1, 1}, {3, 1, 2}], [0, 2, 9, 0, 0, 5, 8],
         [{0, 1, 1}, {2, 1, 1}, {3, 1, 2}, {5, 1, 1}]},
        {"an edit that removes no line takes the run that starts where it does", [1, 2, 3],
         [{1, 0, 2}], [1, 0, 0, 9, 3], [{1, 1, 3}]},
        {"a row with no recorded hash is repainted", [1, nil, 3], [], [1, 2, 3], [{1, 1, 1}]}
      ]

      for {name, stored, edits, current, expected} <- cases do
        assert ResidentBuild.restyle_splices(painted_store(stored), edits, every_line(current)) ==
                 expected,
               name
      end
    end

    test "reads only the candidate lines, in any order, and skips those inside an edit" do
      store = painted_store([1, 2, 3, 4, 5])

      # Line 4 would differ, but it is not a candidate.
      assert ResidentBuild.restyle_splices(store, [], [{3, 9}, {1, 2}]) == [{3, 1, 1}]
      assert ResidentBuild.restyle_splices(store, [], [{2, 8}, {1, 9}, {1, 9}]) == [{1, 2, 2}]
      assert ResidentBuild.restyle_splices(store, [], []) == []

      # Line 1 becomes three lines: a candidate among them is the edit's, a later one maps past it.
      assert ResidentBuild.restyle_splices(store, [{1, 1, 3}], [{2, 0}, {5, 9}, {0, 1}]) ==
               [{1, 1, 3}, {3, 1, 1}]
    end

    test "compares a wrapped line once, by the hash on the row that starts it" do
      # Lines 1 and 3 wrap onto three and two rows. Their first rows carry only the wrap hash, and their
      # continuation rows carry hashes of their own that must not be read as lines.
      store =
        [
          painted(0, 10),
          wrapped(1, 11, ["b1", "b2", "b3"]),
          painted(2, 12),
          wrapped(3, 13, ["d1", "d2"]),
          painted(4, 14)
        ]
        |> List.flatten()
        |> Enum.map(&ResidentBuild.store_entry/1)
        |> ResidentStore.from_entries()

      # Each case: the frame's edit splices, the current hashes, the expected splices.
      cases = [
        {"identical lines need nothing", [], [10, 11, 12, 13, 14], []},
        {"a line after a wrapped line is addressed by its source line", [], [10, 11, 99, 13, 14],
         [{2, 1, 1}]},
        {"a changed wrapped line is one in-place line splice", [], [10, 99, 12, 13, 14],
         [{1, 1, 1}]},
        {"changed neighbours across wrapped lines share one splice", [], [10, 99, 98, 97, 14],
         [{1, 3, 3}]},
        {"an edit of a wrapped line keeps its splice and later lines map past it", [{1, 1, 2}],
         [10, 0, 0, 12, 99, 14], [{1, 1, 2}, {3, 1, 1}]}
      ]

      for {name, edits, current, expected} <- cases do
        assert ResidentBuild.restyle_splices(store, edits, every_line(current)) == expected, name
      end
    end
  end

  describe "new highlight spans" do
    setup do
      original = for line <- 0..5, do: painted(line, 100 + line)
      {base, _, _} = run_groups(nil, {:hydrate, :initial}, 6, original, %{highlight_fp: 1})
      %{base: base}
    end

    test "plan to restyle rows instead of hydrating", %{base: base} do
      assert ResidentBuild.plan(base, plan_inputs([], 6, %{highlight_fp: 2})) == {:restyle, []}
    end

    test "arriving in the same frame as an edit keep the edit's splices", %{base: base} do
      deltas = [line_delta(1, 1, 3)]

      assert ResidentBuild.plan(base, plan_inputs(deltas, 8, %{highlight_fp: 2})) ==
               {:restyle, [{1, 1, 3}]}
    end

    test "hydrate when rows cannot be compared one by one", %{base: base} do
      for overrides <- [
            %{highlight_fp: 2, palette_fp: fn -> 7 end},
            %{highlight_fp: 2, compose_fp: 2, compose_base_fp: 2},
            %{highlight_fp: 2, reset?: true}
          ] do
        assert {:hydrate, _reason} = ResidentBuild.plan(base, plan_inputs([], 6, overrides))
      end

      assert {:hydrate, _reason} =
               ResidentBuild.plan(base, plan_inputs([line_delta(1, 1, 3)], 6, %{highlight_fp: 2}))
    end

    test "a highlight that appears before it describes the text keeps the rows until its colors arrive",
         %{
           base: base
         } do
      # Only the highlight's arrival changes the composition, so the base fingerprint stays.
      waiting = %{compose_fp: 2, highlight_fp: 2, highlight_pending?: true}

      assert ResidentBuild.plan(base, plan_inputs([], 6, waiting)) == :reuse

      assert ResidentBuild.plan(base, plan_inputs([line_delta(1, 1, 3)], 8, waiting)) ==
               {:splices, [{1, 1, 3}]}

      assert ResidentBuild.plan(base, plan_inputs([], 6, %{compose_fp: 2, highlight_fp: 3})) ==
               {:hydrate, :highlight_presence}

      assert {:hydrate, :composition_context} =
               ResidentBuild.plan(
                 base,
                 plan_inputs([], 6, Map.put(waiting, :compose_base_fp, 2))
               )
    end

    test "a restyle of every line of a large document splices the rows instead of rebuilding the store" do
      count = 300
      original = for line <- 0..(count - 1), do: painted(line, 1_000 + line)
      {base, _, _} = run_groups(nil, {:hydrate, :initial}, count, original, %{highlight_fp: 1})
      repainted = for line <- 0..(count - 1), do: painted(line, 5_000 + line, "colored #{line}")

      {updated, result, _} =
        run_groups(base, {:restyle, []}, count, repainted, %{
          highlight_fp: 2,
          build_all: fn _ ->
            flunk("a parse result restyles rows and never rebuilds the document")
          end,
          candidate_hashes: fn _cursor -> Enum.map(0..(count - 1), &{&1, 5_000 + &1}) end
        })

      assert %{base_row_count: ^count, result_row_count: ^count, splices: [splice]} =
               result.row_delta

      assert {splice.start_index, splice.delete_count} == {0, count}
      assert result.inserted_payloads == List.flatten(repainted)
      assert updated.highlight_fp == 2
    end

    test "a restyle of a few lines of a large document still splices them" do
      count = 300
      original = for line <- 0..(count - 1), do: painted(line, 1_000 + line)
      {base, _, _} = run_groups(nil, {:hydrate, :initial}, count, original, %{highlight_fp: 1})
      repainted = painted(7, 9_999, "line 7 restyled")

      {_updated, result, _} =
        run_groups(base, {:restyle, []}, count, [repainted], %{
          highlight_fp: 2,
          build_all: fn _ -> flunk("a small restyle must not rebuild the document") end,
          candidate_hashes: fn _cursor ->
            Enum.map(0..(count - 1), &{&1, if(&1 == 7, do: 9_999, else: 1_000 + &1)})
          end
        })

      assert %{splices: [splice]} = result.row_delta
      assert {splice.start_index, splice.delete_count} == {7, 1}
    end

    test "replace only the rows painted from different segments", %{base: base} do
      repainted = painted(2, 999, "line 2 restyled")

      {updated, result, _} =
        run_groups(base, {:restyle, []}, 6, [repainted], %{
          highlight_fp: 2,
          build_all: fn _ -> flunk("a restyle must not rebuild the document") end,
          candidate_hashes: fn _cursor -> every_line([100, 101, 999, 103, 104, 105]) end
        })

      assert %{base_row_count: 6, result_row_count: 6, splices: [splice]} = result.row_delta

      assert {splice.start_index, splice.delete_count, RowSplice.insert_count(splice)} ==
               {2, 1, 1}

      assert result.inserted_payloads == repainted
      assert updated.highlight_fp == 2

      for kept <- [0, 1, 3, 4, 5] do
        assert ResidentStore.entry_at(base.store, kept) ==
                 ResidentStore.entry_at(updated.store, kept)
      end
    end

    test "that paint every row the same send nothing and are not compared again", %{base: base} do
      {updated, result, _} =
        run_groups(base, {:restyle, []}, 6, [], %{
          highlight_fp: 2,
          candidate_hashes: fn _cursor -> every_line([100, 101, 102, 103, 104, 105]) end
        })

      assert %{base_row_count: 6, result_row_count: 6, splices: []} = result.row_delta
      assert result.inserted_payloads == []
      assert ResidentStore.digest(updated.store) == ResidentStore.digest(base.store)
      assert ResidentBuild.plan(updated, plan_inputs([], 6, %{highlight_fp: 2})) == :reuse
    end

    test "restyle and splice an edit in one row delta", %{base: base} do
      # Line 1 becomes two lines, and stored line 4 (now line 5) is painted differently.
      inserted = [painted(1, 201), painted(2, 202), painted(5, 999)]

      {updated, result, _} =
        run_groups(base, {:restyle, [{1, 1, 2}]}, 7, inserted, %{
          highlight_fp: 2,
          candidate_hashes: fn _cursor -> every_line([100, 201, 202, 102, 103, 999, 105]) end
        })

      assert result.source_splices == [{1, 1, 2}, {4, 1, 1}]
      assert %{base_row_count: 6, result_row_count: 7, splices: [_, _]} = result.row_delta
      assert ResidentStore.line_count(updated.store) == 7
      assert ResidentStore.entry_at(base.store, 5) == ResidentStore.entry_at(updated.store, 6)
    end

    test "a restyled row beside an edit is replaced in place, apart from the edit", %{base: base} do
      # Line 2 becomes two lines. Line 1, which the user did not touch, is painted differently.
      inserted = [painted(1, 999), painted(2, 201), painted(3, 202)]

      {_updated, result, _} =
        run_groups(base, {:restyle, [{2, 1, 2}]}, 7, inserted, %{
          highlight_fp: 2,
          candidate_hashes: fn _cursor -> every_line([100, 999, 201, 202, 103, 104, 105]) end
        })

      # An in-place splice tells every consumer the line is still there, so its diagnostics are re-projected.
      assert result.source_splices == [{1, 1, 1}, {2, 1, 2}]
      assert %{splices: [restyled, edited]} = result.row_delta

      assert {restyled.start_index, restyled.delete_count, RowSplice.insert_count(restyled)} ==
               {1, 1, 1}

      assert {edited.start_index, edited.delete_count, RowSplice.insert_count(edited)} ==
               {2, 1, 2}
    end

    test "a restyled wrapped line that wraps onto more rows is replaced by all of its new rows" do
      original = [wrapped(0, 10, ["a"]), wrapped(1, 11, ["bb", "cc"]), wrapped(2, 12, ["d"])]
      {base, _, _} = run_groups(nil, {:hydrate, :initial}, 3, original, %{highlight_fp: 1})
      rewrapped = wrapped(1, 99, ["b", "bc", "c"])

      {updated, result, _} =
        run_groups(base, {:restyle, []}, 3, [rewrapped], %{
          highlight_fp: 2,
          candidate_hashes: fn _cursor -> every_line([10, 99, 12]) end
        })

      # The source splice replaces one line with one line; the rows it stands for grow from two to three.
      assert result.source_splices == [{1, 1, 1}]
      assert %{base_row_count: 4, result_row_count: 5, splices: [splice]} = result.row_delta

      assert {splice.start_index, splice.delete_count, RowSplice.insert_count(splice)} ==
               {1, 2, 3}

      assert ResidentStore.entry_at(base.store, 0) == ResidentStore.entry_at(updated.store, 0)
      assert ResidentStore.entry_at(base.store, 3) == ResidentStore.entry_at(updated.store, 4)
      assert ResidentStore.line_count(updated.store) == 3
    end

    test "a restyle asks for the lines changed since the cursor it last painted from, then keeps the new one",
         %{base: base} do
      test = self()

      {updated, _result, _} =
        run_groups(base, {:restyle, []}, 6, [], %{
          highlight_fp: 2,
          highlight_cursor: :next_cursor,
          candidate_hashes: fn cursor ->
            send(test, {:candidates_since, cursor})
            []
          end
        })

      assert_received {:candidates_since, :current_cursor}
      assert updated.highlight_cursor == :next_cursor
    end

    test "edit splices keep the cursor, so the lines the edit stamped are compared at the next restyle",
         %{base: base} do
      {updated, _result, _} =
        run_groups(base, {:splices, [{1, 1, 1}]}, 6, [painted(1, 201)], %{
          highlight_cursor: :later_cursor
        })

      assert updated.highlight_cursor == :current_cursor
      assert updated.highlight_fp == base.highlight_fp
    end

    test "a highlight that does not describe the frame's text waits for a frame where it does",
         %{base: base} do
      stale = %{highlight_fp: 2, highlight_synced?: false}

      assert ResidentBuild.plan(base, plan_inputs([], 6, stale)) == :reuse

      assert ResidentBuild.plan(base, plan_inputs([line_delta(1, 1, 1)], 6, stale)) ==
               {:splices, [{1, 1, 1}]}

      {updated, _result, _} =
        run_groups(base, {:splices, [{1, 1, 1}]}, 6, [painted(1, 201)], stale)

      assert updated.highlight_fp == 1
      assert ResidentBuild.plan(updated, plan_inputs([], 6, %{highlight_fp: 2})) == {:restyle, []}
    end

    test "rows hydrated from a highlight that does not describe the text are all compared at the next frame that does" do
      original = for line <- 0..5, do: painted(line, 100 + line)

      {base, _, _} =
        run_groups(nil, {:hydrate, :initial}, 6, original, %{
          highlight_fp: 1,
          highlight_synced?: false
        })

      assert base.highlight_cursor == nil
      assert ResidentBuild.plan(base, plan_inputs([], 6, %{highlight_fp: 1})) == {:restyle, []}
    end

    test "a restyle that repaints no row keeps the resident revision a frontend holds", %{
      base: base
    } do
      {updated, result, _} =
        run_groups(base, {:restyle, []}, 6, [], %{
          highlight_fp: 2,
          candidate_hashes: fn _cursor -> [{2, 102}] end
        })

      assert result.row_delta.splices == []
      assert updated.revision == base.revision
      assert updated.highlight_fp == 2

      # A restyle that does repaint a row moves it on by one.
      repainted = painted(2, 999, "line 2 restyled")

      {next, _result, _} =
        run_groups(updated, {:restyle, []}, 6, [repainted], %{
          highlight_fp: 3,
          candidate_hashes: fn _cursor -> [{2, 999}] end
        })

      assert next.revision == base.revision + 1
    end

    test "a palette is hashed only when the highlight fingerprint changed", %{base: base} do
      unchanged = %{
        highlight_fp: 1,
        palette_fp: fn -> flunk("palette hashed on an ordinary frame") end
      }

      assert ResidentBuild.plan(base, plan_inputs([], 6, unchanged)) == :reuse
    end

    test "reject a source that is not the whole document", %{base: base} do
      assert_raise ArgumentError,
                   "resident restyle requires a complete source from line zero",
                   fn ->
                     ResidentBuild.run(base, %{
                       source: {:ranges, [{2, ["one line"]}]},
                       plan: {:restyle, []},
                       keyframe?: false
                     })
                   end
    end
  end

  # Every current line is a candidate, as after a full compare.
  defp every_line(hashes),
    do: hashes |> Enum.with_index() |> Enum.map(fn {hash, line} -> {line, hash} end)

  defp line_delta(start, old_end, new_end) do
    Minga.Buffer.EditDelta.replacement(0, 0, {start, 0}, {old_end, 0}, "", {new_end, 0})
  end

  defp plan_inputs(deltas, line_count, overrides \\ %{}) do
    Map.merge(
      %{
        compose_fp: 1,
        compose_base_fp: 1,
        highlight_pending?: false,
        highlight_fp: nil,
        palette_fp: fn -> nil end,
        highlight_synced?: true,
        reset?: false,
        hydration_reason: nil,
        edit_deltas: deltas,
        line_count: line_count
      },
      overrides
    )
  end

  defp run_groups(previous, plan, count, groups, overrides \\ %{}) do
    payloads = List.flatten(groups)
    source = {:complete, List.duplicate("", count)}

    ResidentBuild.run(
      previous,
      Map.merge(
        %{
          source: source,
          plan: plan,
          line_count: count,
          compose_fp: 1,
          compose_base_fp: 1,
          highlight_pending?: false,
          highlight_fp: nil,
          palette_fp: fn -> nil end,
          highlight_cursor: :current_cursor,
          highlight_synced?: true,
          candidate_hashes: fn _cursor -> flunk("only a restyle plan compares rows") end,
          reset?: false,
          hydration_reason: nil,
          retained_rows: %{},
          edit_deltas: [],
          keyframe?: false,
          font_registry: FontRegistry.new(),
          build_all: fn registry -> {payloads, registry} end,
          build_dirty: fn dirty, registry ->
            by_line = Map.new(groups, fn [entry | _] = rows -> {entry.buf_line, rows} end)
            assert dirty == MapSet.new(Map.keys(by_line))
            {by_line, registry}
          end
        },
        overrides
      )
    )
  end

  # A one-row group for `line` whose row was painted from `input_hash`.
  defp painted(line, input_hash, text \\ nil) do
    [entry] = group(line, line + 1, [text || "line #{line}"])
    [VisualRow.with_retention(entry, input_hash, false)]
  end

  # A wrapped group for `line` whose first row carries only `wrap_line_hash`. The builder also stamps that hash as every
  # row's input hash; this fixture is stricter, and gives continuation rows a different hash, so a comparison that
  # read the wrong field or read continuations as lines would misalign.
  defp wrapped(line, wrap_line_hash, texts) do
    [first | continuations] = group(line, line + 1, texts)
    first = VisualRow.with_wrap_line_hash(first, wrap_line_hash)

    [
      first
      | Enum.map(continuations, &VisualRow.with_retention(&1, wrap_line_hash + 1_000, false))
    ]
  end

  defp painted_store(hashes) do
    hashes
    |> Enum.with_index()
    |> Enum.flat_map(fn {hash, line} -> painted(line, hash) end)
    |> Enum.map(&ResidentBuild.store_entry/1)
    |> ResidentStore.from_entries()
  end

  defp group(line, source_id, texts) do
    whole = Enum.join(texts)
    map = SourceOffsetMap.new(whole, whole, Decorations.new(), line)

    {rows, _} =
      texts
      |> Enum.with_index()
      |> Enum.map_reduce({0, 0}, fn {text, offset}, {byte, utf16} ->
        kind = if offset == 0, do: :normal, else: :wrap_continuation
        last_byte = byte + byte_size(text)
        last_utf16 = utf16 + div(byte_size(:unicode.characters_to_binary(text, :utf8, :utf16)), 2)

        row = %Row{
          row_id: Row.stable_id(kind, source_id, offset),
          row_type: kind,
          buf_line: line,
          visual_index: offset,
          text: text,
          spans: [],
          content_hash: Row.compute_hash(text, [])
        }

        entry =
          VisualRow.new(
            row,
            SourceOffsetMap.slice(map, byte, last_byte, utf16, last_utf16),
            byte,
            last_byte,
            0
          )

        {entry, {last_byte, last_utf16}}
      end)

    rows
  end
end
