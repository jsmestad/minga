defmodule MingaEditor.RenderModel.Window.ResidentStoreTest do
  @moduledoc """
  Invariants for the persistent resident entry-list store (#2658, AC3).

  Ranked properties (per the test strategy):

    a. incremental store state == a from-scratch rebuild after any edit/insert/
       delete sequence (asserted after every step, not just at the end);
    c. the digest changes iff a row actually changed (edit-back-to-original
       produces the prior digest, no spurious emits);
    b. the incremental digest == a full recompute after any sequence.

  The store is a generic list-with-digest; it sees row-index sets only, never
  per-dirty-source detail, so no change-source knowledge is tested here.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.RenderModel.Window.ContentDigest
  alias Minga.RenderModel.Window.Row
  alias Minga.Core.Decorations
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.SourceOffsetMap
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.Renderer.TextInteractionIndex
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Renderer.TextPresentation

  # A last line of text past every store here: the reader clamps it to the store's last line.
  @last_line 1_000_000

  @max_rows 100

  # ── Generators ─────────────────────────────────────────────────────────

  # Entries carry a unique id (assigned by the harness), a content hash drawn
  # from a small pool so edits can collide back to a prior value, and an opaque
  # payload derived from both so a payload mismatch is caught alongside the hash.
  defp content_hash_gen, do: integer(0..8)

  defp op_gen do
    one_of([
      tuple({constant(:insert), content_hash_gen()}),
      constant(:delete),
      tuple({constant(:replace), content_hash_gen()})
    ])
  end

  defp op_list_gen do
    gen all(ops <- list_of(op_gen(), max_length: 60)) do
      ops
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  defp make_entry(id, content_hash) do
    ResidentStore.entry(id, content_hash, {:payload, id, content_hash})
  end

  defp visual_entry(index) do
    row = %Row{
      row_id: Row.stable_id(:normal, index),
      row_type: :normal,
      buf_line: index,
      visual_index: 0,
      text: "line #{index}",
      spans: [],
      content_hash: Row.compute_hash("line #{index}", [])
    }

    ResidentStore.entry(
      row.row_id,
      row.content_hash,
      VisualRow.new(
        row,
        SourceOffsetMap.new(row.text, row.text, Decorations.new(), index),
        0,
        byte_size(row.text),
        0
      )
    )
  end

  test "rank and select preserve groups split by chunks and pointer lease projection" do
    entries = [visual_entry(0) | Enum.map(1..130, &continuation_entry/1)] ++ [visual_entry(1)]
    store = ResidentStore.from_entries(entries)

    assert ResidentStore.line_count(store) == 2
    assert ResidentStore.line_extent(store, 0) == {0, 131}
    assert ResidentStore.visual_rank(store, 2) == 132
    assert ResidentStore.anchor_at(store, 64) == {0, 64}
    assert ResidentStore.anchor_at(store, 128) == {0, 128}
    assert ResidentStore.anchor_at(store, 131) == {1, 0}

    inserted = visual_entry(25)
    next = ResidentStore.insert_at(store, 0, inserted)
    assert ResidentStore.line_extent(next, 1) == {1, 131}
    assert ResidentStore.entry_at(next, 129) == ResidentStore.entry_at(store, 128)

    assert [%VisualRow{buf_line: 1, visual_index: 128}] =
             ResidentStore.payload_range(next, 129, 1)

    index = TextInteractionIndex.new()
    reader = TextInteractionIndex.reader(index)
    buffer = self()
    identity = {:wrapped_resident, :width_basis, 1, :identity}

    presentation =
      TextPresentation.new(5, buffer, 11, identity, {:resident, next}, 7)
      |> TextPresentation.settle_scroll(4)

    index = TextInteractionIndex.publish(index, presentation)
    assert :ok = TextInteractionIndex.activate(index, 5, 7)

    assert {:ok, {1, 128}, true} =
             Reader.scroll_anchor(
               reader,
               5,
               {buffer, 11, :width_basis},
               {1, 127},
               1,
               {4, @last_line}
             )

    assert {:ok, {1, 127}, false} =
             Reader.scroll_anchor(
               reader,
               5,
               {buffer, 11, :width_basis},
               {1, 128},
               -1,
               {4, @last_line}
             )

    assert :error =
             Reader.scroll_anchor(
               reader,
               5,
               {buffer, 10, :width_basis},
               {1, 128},
               1,
               {4, @last_line}
             )

    assert :error =
             Reader.scroll_anchor(
               reader,
               5,
               {buffer, 11, :stale_width},
               {1, 128},
               1,
               {4, @last_line}
             )

    next_identity = {:wrapped_resident, :width_basis, 2, :identity}

    next_presentation =
      TextPresentation.new(5, buffer, 11, next_identity, {:resident, next}, 8)
      |> TextPresentation.settle_scroll(4)

    index = TextInteractionIndex.publish(index, next_presentation)

    assert :error =
             Reader.seek_scroll_rank(
               reader,
               5,
               7,
               {buffer, 11, :width_basis, 2},
               0,
               {4, @last_line}
             )

    event =
      TextEvent.new(%{
        window_id: 5,
        presentation_id: 7,
        row_index: 129,
        row_id: Row.stable_id(:wrap_continuation, 0, 128),
        utf16_offset: 0,
        button: :left,
        mods: 0,
        event_type: :press,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0
      })

    assert {:ok, %{line: 1, byte: 128, source_version: 11}} = Reader.resolve(reader, event)
    _index = TextInteractionIndex.drop_buffer(index, buffer)

    assert :error =
             Reader.scroll_anchor(
               reader,
               5,
               {buffer, 11, :width_basis},
               {1, 128},
               1,
               {4, @last_line}
             )
  end

  test "thumb seeks keep the displayed lease across echoes but reject it after a settled re-anchor" do
    index = TextInteractionIndex.new()
    reader = TextInteractionIndex.reader(index)
    buffer = self()
    rows = {:resident, ResidentStore.from_entries(Enum.map(0..2, &visual_entry/1))}
    scroll_context = {buffer, 11, :width_basis, 1}

    displayed_identity = {:wrapped_resident, :width_basis, 1, :identity}

    displayed =
      TextPresentation.new(5, buffer, 11, displayed_identity, rows, 7)
      |> TextPresentation.settle_scroll(4)

    index = TextInteractionIndex.publish(index, displayed)
    assert :ok = TextInteractionIndex.activate(index, 5, 7)

    echo_identity = {:wrapped_resident, :width_basis, 1, :echo}

    echo =
      TextPresentation.new(5, buffer, 11, echo_identity, rows, 8)
      |> TextPresentation.settle_scroll(4)

    index = TextInteractionIndex.publish(index, echo)

    assert {:ok, {1, 0}, false} =
             Reader.seek_scroll_rank(reader, 5, 7, scroll_context, 1, {1, @last_line})

    reanchored_identity = {:wrapped_resident, :width_basis, 1, :reanchored}

    reanchored =
      TextPresentation.new(5, buffer, 11, reanchored_identity, rows, 9)
      |> TextPresentation.settle_scroll(5)

    index = TextInteractionIndex.publish(index, reanchored)

    assert TextInteractionIndex.last_publication_nodes(index) == 0
    assert {:ok, {^buffer, 11}} = Reader.source(reader, 5, 7)
    assert :error = Reader.seek_scroll_rank(reader, 5, 7, scroll_context, 1, {1, @last_line})

    assert {:ok, {1, 0}, false} =
             Reader.scroll_anchor(
               reader,
               5,
               {buffer, 11, :width_basis},
               {0, 0},
               1,
               {1, @last_line}
             )

    assert :ok = TextInteractionIndex.activate(index, 5, 9)

    assert {:ok, {1, 0}, false} =
             Reader.seek_scroll_rank(reader, 5, 9, scroll_context, 1, {1, @last_line})
  end

  defp continuation_entry(offset) do
    source = String.duplicate("x", 131)

    row = %Row{
      row_id: Row.stable_id(:wrap_continuation, 0, offset),
      row_type: :wrap_continuation,
      buf_line: 0,
      visual_index: offset,
      text: "x",
      spans: [],
      content_hash: Row.compute_hash("x", [])
    }

    map =
      SourceOffsetMap.new(source, source, Decorations.new(), 0)
      |> SourceOffsetMap.slice(offset, offset + 1, offset, offset + 1)

    ResidentStore.entry(
      row.row_id,
      row.content_hash,
      VisualRow.new(row, map, offset, offset + 1, 0),
      0
    )
  end

  # Applies one op to the store and to the plain-list oracle, choosing an index
  # deterministically from the current size and the harness's next id.
  defp apply_op({:insert, hash}, {store, model, next_id}) do
    size = length(model)
    index = rem(next_id, size + 1)
    entry = make_entry(next_id, hash)

    {
      ResidentStore.insert_at(store, index, entry),
      List.insert_at(model, index, entry),
      next_id + 1
    }
  end

  defp apply_op(:delete, {store, [], next_id}), do: {store, [], next_id}

  defp apply_op(:delete, {store, model, next_id}) do
    size = length(model)
    index = rem(next_id, size)
    {ResidentStore.delete_at(store, index), List.delete_at(model, index), next_id}
  end

  defp apply_op({:replace, _hash}, {store, [], next_id}), do: {store, [], next_id}

  defp apply_op({:replace, hash}, {store, model, next_id}) do
    size = length(model)
    index = rem(next_id, size)
    existing = Enum.at(model, index)
    entry = make_entry(existing.id, hash)

    {
      ResidentStore.replace_at(store, index, entry),
      List.replace_at(model, index, entry),
      next_id + 1
    }
  end

  defp assert_consistent(store, model) do
    assert ResidentStore.entries(store) == model

    assert ResidentStore.digest(store) ==
             ContentDigest.of_pairs(Enum.map(model, &{&1.id, &1.content_hash}))
  end

  # ── Property (a) + (b): incremental == from-scratch after every step ─────

  describe "groups: rows that stand for zero, one or many source lines" do
    # A list oracle: each row's group line and the first rank of its group, in order. Line 0's group begins at
    # rank 0, so a leading run of zero-line rows belongs to it (docs/GUI_PROTOCOL.md, "Resident source lines").
    defp grouped_oracle(weights) do
      {rows, _state} =
        weights
        |> Enum.with_index()
        |> Enum.map_reduce({0, 0, 0}, fn
          {0, _rank}, {line, start_rank, next_line} ->
            {{line, start_rank}, {line, start_rank, next_line}}

          {count, _rank}, {_line, _start_rank, 0} ->
            {{0, 0}, {0, 0, count}}

          {count, rank}, {_line, _start_rank, next_line} ->
            {{next_line, rank}, {next_line, rank, next_line + count}}
        end)

      rows
    end

    defp weighted_entry(id, weight) do
      row = %Row{
        row_id: Row.stable_id(:normal, id),
        row_type: :normal,
        buf_line: 0,
        visual_index: 0,
        text: "row #{id}",
        spans: [],
        content_hash: Row.compute_hash("row #{id}", [])
      }

      payload =
        VisualRow.new(row, SourceOffsetMap.new(row.text, row.text, Decorations.new(), 0), 0, 1, 0)

      ResidentStore.entry(id, row.content_hash, payload, weight)
    end

    defp assert_matches_oracle(store, weights) do
      rows = grouped_oracle(weights)
      size = length(weights)
      lines = Enum.sum(weights)

      assert ResidentStore.size(store) == size
      assert ResidentStore.line_count(store) == lines

      for {{line, start_rank}, rank} <- Enum.with_index(rows) do
        assert ResidentStore.anchor_at(store, rank) == {line, rank - start_rank}
      end

      assert Enum.map(ResidentStore.payloads(store), & &1.buf_line) ==
               Enum.map(rows, fn {line, _start_rank} -> line end)

      starts =
        for {{count, _rank}, {line, start_rank}} <- Enum.zip(Enum.with_index(weights), rows),
            count > 0,
            do: {line, count, start_rank}

      next_ranks = starts |> Enum.drop(1) |> Enum.map(&elem(&1, 2)) |> Enum.concat([size])

      for {{line, count, rank}, next_rank} <- Enum.zip(starts, next_ranks) do
        assert ResidentStore.line_extent(store, line) == {rank, next_rank - rank}
        assert ResidentStore.visual_rank(store, line) == rank

        # Every line the group stands for resolves to its counted row; only its first line has rows of its own.
        counted = ResidentStore.count_row_rank(store, line)

        for hidden <- Enum.uniq([line + 1, line + div(count, 2), line + count - 1]),
            hidden > line and hidden < line + count do
          assert ResidentStore.count_row_rank(store, hidden) == counted
          assert ResidentStore.line_extent(store, hidden) == nil
          assert ResidentStore.source_row(store, hidden) == :error
        end
      end

      assert ResidentStore.visual_rank(store, lines) == size
      assert ResidentStore.visual_rank(store, lines + 1) == nil
    end

    defp weight_gen, do: frequency([{4, constant(0)}, {5, constant(1)}, {2, integer(2..70_000)}])

    defp grouped_op_gen do
      gen all(
            position <- integer(0..400),
            delete <- integer(0..90),
            inserted <- list_of(weight_gen(), max_length: 90)
          ) do
        {position, delete, inserted}
      end
    end

    property "every row reports its group's first line and every line resolves to its group, after any splice" do
      check all(
              initial <- list_of(weight_gen(), max_length: 200),
              ops <- list_of(grouped_op_gen(), max_length: 12),
              max_runs: 60
            ) do
        # The document has at least one line; rows before it are a leading run of line 0's group.
        initial = if Enum.sum(initial) == 0, do: initial ++ [1], else: initial
        ids = Stream.iterate(0, &(&1 + 1))
        entries = Enum.zip_with(initial, Enum.take(ids, length(initial)), &weighted_entry(&2, &1))
        store = ResidentStore.from_entries(entries)
        assert_matches_oracle(store, initial)

        Enum.reduce(ops, {store, initial, length(initial)}, fn {position, delete, inserted},
                                                               {store, weights, next_id} ->
          start = rem(position, length(weights) + 1)
          delete = min(delete, length(weights) - start)

          new_entries =
            Enum.with_index(inserted, fn weight, i -> weighted_entry(next_id + i, weight) end)

          spliced = Enum.take(weights, start) ++ inserted ++ Enum.drop(weights, start + delete)

          # A store always stands for at least one line, so a splice that would remove the last one is skipped.
          if Enum.sum(spliced) > 0 do
            store = ResidentStore.replace_range(store, start, delete, new_entries)
            assert_matches_oracle(store, spliced)
            {store, spliced, next_id + length(inserted)}
          else
            {store, weights, next_id}
          end
        end)
      end
    end

    defp weighted_store(weights) do
      weights
      |> Enum.with_index(fn weight, id -> weighted_entry(id, weight) end)
      |> ResidentStore.from_entries()
    end

    test "the row that carries line 0's count follows a leading run of zero-line rows" do
      # Rows 0 and 1 stand for no line and come before line 0's row, as virtual lines above line 0 would.
      store = weighted_store([0, 0, 1, 1])

      assert ResidentStore.count_row_rank(store, 0) == 2
      assert ResidentStore.count_row_rank(store, 1) == 3

      # Line 0's group begins at rank 0 and takes the leading run; every other group begins at its counted row.
      assert ResidentStore.visual_rank(store, 0) == 0
      assert ResidentStore.visual_rank(store, 1) == 3
      assert ResidentStore.visual_rank(store, 2) == 4
      assert ResidentStore.count_row_rank(store, 2) == nil
    end

    test "every row of line 0's group is anchored on line 0 with an offset from rank 0" do
      # Two virtual rows above line 0, line 0's own row, a virtual row below it, then line 1 and its row below.
      store = weighted_store([0, 0, 1, 0, 1, 0])

      assert for(rank <- 0..5, do: ResidentStore.anchor_at(store, rank)) == [
               {0, 0},
               {0, 1},
               {0, 2},
               {0, 3},
               {1, 0},
               {1, 1}
             ]

      # Every offset is below the row count of its group, which is what a frontend checks.
      assert ResidentStore.line_extent(store, 0) == {0, 4}
      assert ResidentStore.line_extent(store, 1) == {4, 2}
      assert ResidentStore.source_row(store, 0) == ResidentStore.payload_at(store, 2)
    end

    test "a store without a leading run anchors line 0's rows as before" do
      store = weighted_store([1, 0, 1])

      assert for(rank <- 0..2, do: ResidentStore.anchor_at(store, rank)) == [
               {0, 0},
               {0, 1},
               {1, 0}
             ]

      assert ResidentStore.line_extent(store, 0) == {0, 2}
      assert ResidentStore.visual_rank(store, 0) == 0
    end

    test "a leading run longer than a chunk is anchored on line 0 throughout" do
      store = weighted_store(List.duplicate(0, 130) ++ [1, 0, 1])

      for rank <- [0, 63, 64, 129, 130, 131] do
        assert ResidentStore.anchor_at(store, rank) == {0, rank}
      end

      assert ResidentStore.anchor_at(store, 132) == {1, 0}
      assert ResidentStore.line_extent(store, 0) == {0, 132}
    end

    test "a leading run that fills whole chunks is stepped over" do
      store = weighted_store(List.duplicate(0, 130) ++ [1, 1])

      assert ResidentStore.count_row_rank(store, 0) == 130
      assert ResidentStore.count_row_rank(store, 1) == 131
    end

    test "zero-line rows after a line belong to it and never carry a count" do
      store = weighted_store([1, 0, 0, 1, 0, 1])

      assert for(line <- 0..2, do: ResidentStore.count_row_rank(store, line)) == [0, 3, 5]
    end

    test "every line a many-line row stands for resolves to that row" do
      # Row 1 is a closed fold's header standing for lines 1 to 4.
      store = weighted_store([1, 4, 0, 1])

      assert for(line <- 0..5, do: ResidentStore.count_row_rank(store, line)) == [
               0,
               1,
               1,
               1,
               1,
               3
             ]
    end

    test "a line at or past the end of the document has no counted row" do
      store = weighted_store([1, 0, 1])

      assert ResidentStore.count_row_rank(store, 2) == nil
      assert ResidentStore.count_row_rank(store, 50) == nil
      assert ResidentStore.count_row_rank(ResidentStore.new(), 0) == nil
    end

    property "the counted row of every line matches a list oracle, with leading runs, after any splice" do
      check all(
              initial <- list_of(weight_gen(), max_length: 200),
              ops <- list_of(grouped_op_gen(), max_length: 8),
              max_runs: 40
            ) do
        store = weighted_store(initial)
        assert_count_rows(store, initial)

        Enum.reduce(ops, {store, initial, length(initial)}, fn {position, delete, inserted},
                                                               {store, weights, next_id} ->
          start = rem(position, length(weights) + 1)
          delete = min(delete, length(weights) - start)

          new_entries =
            Enum.with_index(inserted, fn weight, i -> weighted_entry(next_id + i, weight) end)

          store = ResidentStore.replace_range(store, start, delete, new_entries)
          weights = Enum.take(weights, start) ++ inserted ++ Enum.drop(weights, start + delete)
          assert_count_rows(store, weights)
          {store, weights, next_id + length(inserted)}
        end)
      end
    end

    # A list oracle: the first, middle and last line each counted row stands for resolve to that row.
    defp assert_count_rows(store, weights) do
      for {rank, line} <- counted_lines(weights) do
        assert ResidentStore.count_row_rank(store, line) == rank, "line #{line}"
      end

      assert ResidentStore.count_row_rank(store, Enum.sum(weights)) == nil
    end

    defp counted_lines(weights) do
      {samples, _line} =
        weights
        |> Enum.with_index()
        |> Enum.flat_map_reduce(0, fn
          {0, _rank}, line ->
            {[], line}

          {weight, rank}, line ->
            {Enum.uniq([{rank, line}, {rank, line + div(weight, 2)}, {rank, line + weight - 1}]),
             line + weight}
        end)

      samples
    end

    test "a range read steps over the lines a many-line row stands for, from any starting row" do
      # Lines: row 0 is line 0; rows 1..2 are a five-line group starting at line 1; row 3 is line 6.
      weights = [1, 5, 0, 1]

      store =
        weights
        |> Enum.with_index(fn weight, id -> weighted_entry(id, weight) end)
        |> ResidentStore.from_entries()

      for start <- 0..3 do
        assert Enum.map(ResidentStore.payload_range(store, start, 4), & &1.buf_line) ==
                 Enum.drop([0, 1, 1, 6], start)
      end
    end

    test "a zero-line row at the head of a chunk reports the group that started in the chunk before it" do
      # 64 one-line rows fill the first chunk except its last row, a 9-line group whose second row opens chunk two.
      weights = List.duplicate(1, 63) ++ [9, 0, 0, 1]

      store =
        weights
        |> Enum.with_index(fn weight, id -> weighted_entry(id, weight) end)
        |> ResidentStore.from_entries()

      assert_matches_oracle(store, weights)
      assert ResidentStore.anchor_at(store, 65) == {63, 2}
      assert ResidentStore.anchor_at(store, 66) == {72, 0}
    end

    test "scrolling by anchor walks a many-line group as one line" do
      weights = [1, 5, 0, 0, 1, 1]

      store =
        weights
        |> Enum.with_index(fn weight, id -> weighted_entry(id, weight) end)
        |> ResidentStore.from_entries()

      index = TextInteractionIndex.new()
      reader = TextInteractionIndex.reader(index)
      identity = {:wrapped_resident, :width_basis, 1, :identity}

      presentation =
        TextPresentation.new(5, self(), 11, identity, {:resident, store}, 7)
        |> TextPresentation.settle_scroll(4)

      index = TextInteractionIndex.publish(index, presentation)
      assert :ok = TextInteractionIndex.activate(index, 5, 7)

      # From the group's last row, one row down is the line after the five the group stands for.
      assert {:ok, {6, 0}, _bottom?} =
               Reader.scroll_anchor(
                 reader,
                 5,
                 {self(), 11, :width_basis},
                 {1, 2},
                 1,
                 {1, @last_line}
               )

      assert {:ok, {1, 2}, _bottom?} =
               Reader.scroll_anchor(
                 reader,
                 5,
                 {self(), 11, :width_basis},
                 {6, 0},
                 -1,
                 {1, @last_line}
               )

      # An anchor on a line inside the group is read as the group.
      assert {:ok, {1, 1}, _bottom?} =
               Reader.scroll_anchor(
                 reader,
                 5,
                 {self(), 11, :width_basis},
                 {3, 0},
                 1,
                 {1, @last_line}
               )
    end

    test "a full chunk of the largest entries still counts its lines exactly" do
      largest = div(0xFFFFFFFF, 64) - 1
      weights = List.duplicate(largest, 64) ++ [0, 1]

      store =
        weights
        |> Enum.with_index(fn weight, id -> weighted_entry(id, weight) end)
        |> ResidentStore.from_entries()

      assert ResidentStore.line_count(store) == 64 * largest + 1
      assert ResidentStore.anchor_at(store, 63) == {63 * largest, 0}
      assert ResidentStore.anchor_at(store, 64) == {63 * largest, 1}
      assert ResidentStore.visual_rank(store, 64 * largest - 1) == 63

      assert_raise FunctionClauseError, fn ->
        ResidentStore.entry(:id, 0, :payload, largest + 1)
      end

      assert_raise FunctionClauseError, fn -> ResidentStore.entry(:id, 0, :payload, -1) end
    end

    test "source lookup and published scroll retain the bounds of a group spanning chunks" do
      largest = div(0xFFFFFFFF, 64) - 1
      line = 65 * largest
      weights = List.duplicate(largest, 65) ++ [300 | List.duplicate(0, 64)] ++ [1]

      store =
        weights
        |> Enum.with_index(fn weight, id -> weighted_entry(id, weight) end)
        |> ResidentStore.from_entries()

      assert {:ok, %VisualRow{buf_line: ^line, row: %Row{text: "row 65"}}} =
               ResidentStore.source_row(store, line)

      assert ResidentStore.line_extent(store, line) == {65, 65}
      assert ResidentStore.visual_rank(store, line + 299) == 65
      assert ResidentStore.source_row(store, line + 299) == :error
      assert ResidentStore.line_extent(store, line + 299) == nil
      assert ResidentStore.visual_rank(store, line + 301) == 131
      assert ResidentStore.source_row(store, line + 301) == :error
      assert ResidentStore.line_extent(store, line + 301) == nil

      index = TextInteractionIndex.new()
      identity = {:wrapped_resident, :width_basis, 1, :identity}

      presentation =
        TextPresentation.new(5, self(), 11, identity, {:resident, store}, 7)
        |> TextPresentation.settle_scroll(4)

      index = TextInteractionIndex.publish(index, presentation)
      assert :ok = TextInteractionIndex.activate(index, 5, 7)

      reader = TextInteractionIndex.reader(index)
      next_line = line + 300

      assert {:ok, {^next_line, 0}, true} =
               Reader.scroll_anchor(
                 reader,
                 5,
                 {self(), 11, :width_basis},
                 {line + 299, 64},
                 1,
                 {1, @last_line}
               )
    end
  end

  describe "property: incremental store equals from-scratch rebuild" do
    property "entries and digest match the oracle after every mutation" do
      check all(
              initial <- list_of(content_hash_gen(), max_length: 20),
              ops <- op_list_gen()
            ) do
        initial_entries =
          initial
          |> Enum.with_index()
          |> Enum.map(fn {hash, id} -> make_entry(id, hash) end)

        store0 = ResidentStore.from_entries(initial_entries)
        assert_consistent(store0, initial_entries)

        Enum.reduce(ops, {store0, initial_entries, length(initial_entries)}, fn op, acc ->
          {store, model, next_id} = apply_op(op, acc)
          # Assert equality after EVERY step so a mid-sequence divergence fails here.
          assert_consistent(store, model)
          assert length(model) <= @max_rows
          {store, model, next_id}
        end)
      end
    end
  end

  # ── Property (c): digest change detection ────────────────────────────────

  describe "property: digest changes iff a row changed" do
    property "editing a row back to its original content restores the prior digest" do
      check all(
              hashes <- list_of(content_hash_gen(), min_length: 1, max_length: 30),
              other_hash <- content_hash_gen()
            ) do
        entries =
          hashes
          |> Enum.with_index()
          |> Enum.map(fn {hash, id} -> make_entry(id, hash) end)

        store = ResidentStore.from_entries(entries)
        index = rem(other_hash, length(entries))
        original = Enum.at(entries, index)

        changed =
          ResidentStore.replace_at(store, index, make_entry(original.id, other_hash))

        restored =
          ResidentStore.replace_at(changed, index, original)

        if other_hash == original.content_hash do
          assert ResidentStore.digest(changed) == ResidentStore.digest(store)
        end

        assert ResidentStore.digest(restored) == ResidentStore.digest(store)
        assert ResidentStore.entries(restored) == entries
      end
    end
  end

  # ── rebuild/3 splice (the builder's in-place-edit path) ──────────────────

  describe "rebuild/3" do
    test "an empty dirty set returns the store unchanged (scroll/cursor frame)" do
      entries = for i <- 0..9, do: make_entry(i, i)
      store = ResidentStore.from_entries(entries)

      rebuilt = ResidentStore.rebuild(store, MapSet.new(), fn _ -> raise "must not build" end)

      assert rebuilt == store
      assert ResidentStore.digest(rebuilt) == ResidentStore.digest(store)
    end

    test "only dirty indices are rebuilt and the digest updates incrementally" do
      entries = for i <- 0..9, do: make_entry(i, i)
      store = ResidentStore.from_entries(entries)

      dirty = MapSet.new([3, 7])
      built = fn index -> make_entry(index, index + 100) end

      rebuilt = ResidentStore.rebuild(store, dirty, built)

      expected_entries =
        entries
        |> List.replace_at(3, built.(3))
        |> List.replace_at(7, built.(7))

      assert ResidentStore.entries(rebuilt) == expected_entries

      assert ResidentStore.digest(rebuilt) ==
               ContentDigest.of_pairs(Enum.map(expected_entries, &{&1.id, &1.content_hash}))
    end

    test "projects VisualRow payload positions while preserving the typed payload" do
      entries = [visual_entry(10), visual_entry(11), visual_entry(12)]
      store = ResidentStore.from_entries(entries)

      store = ResidentStore.insert_at(store, 0, visual_entry(9))

      assert {:ok, %VisualRow{buf_line: 2, row: %Row{buf_line: 2}} = payload} =
               ResidentStore.payload_at(store, 2)

      assert payload.row.row_id == Enum.at(entries, 1).id

      assert [
               %VisualRow{buf_line: 1, row: %Row{buf_line: 1}},
               %VisualRow{buf_line: 2, row: %Row{buf_line: 2}}
             ] =
               ResidentStore.payload_range(store, 1, 2)
    end

    property "rebuild equals replacing the dirty positions from scratch" do
      check all(
              size <- integer(1..40),
              hashes <- list_of(content_hash_gen(), length: size),
              dirty_list <- list_of(integer(0..(size - 1)), max_length: size),
              new_hashes <- list_of(content_hash_gen(), length: size)
            ) do
        entries =
          hashes
          |> Enum.with_index()
          |> Enum.map(fn {hash, id} -> make_entry(id, hash) end)

        store = ResidentStore.from_entries(entries)
        dirty = MapSet.new(dirty_list)
        build_fun = fn index -> make_entry(index, Enum.at(new_hashes, index)) end

        rebuilt = ResidentStore.rebuild(store, dirty, build_fun)

        expected =
          Enum.reduce(dirty, entries, fn index, acc ->
            List.replace_at(acc, index, build_fun.(index))
          end)

        assert ResidentStore.entries(rebuilt) == expected

        assert ResidentStore.digest(rebuilt) ==
                 ContentDigest.of_pairs(Enum.map(expected, &{&1.id, &1.content_hash}))
      end
    end
  end

  describe "persistent mutation work counters" do
    test "counts rows copied by both split boundaries and the inserted row" do
      entries = for i <- 0..63, do: make_entry(i, i)
      store = ResidentStore.from_entries(entries)
      changed = ResidentStore.replace_at(store, 32, make_entry(32, 999))

      assert ResidentStore.work(changed) == %{
               # The removed entry and replacement are both examined for digest updates.
               rows_visited: 2,
               # Split 32/32 copies 64 rows, splitting its 32-row tail copies 32,
               # and the replacement copies one: no boundary work is hidden.
               rows_copied: 97,
               rows_emitted: 1,
               chunks_touched: 11
             }
    end

    test "an edit on the 64-row chunk boundary reports its actual smaller copy" do
      entries = for i <- 0..64, do: make_entry(i, i)
      store = ResidentStore.from_entries(entries)
      changed = ResidentStore.replace_at(store, 64, make_entry(64, 999))

      assert ResidentStore.work(changed) == %{
               rows_visited: 2,
               rows_copied: 2,
               rows_emitted: 1,
               chunks_touched: 5
             }
    end

    test "replacing a multi-chunk range clamps deletion at EOF" do
      entries = for i <- 0..199, do: make_entry(i, i)
      start = 37
      inserted = [make_entry(start, 999), make_entry(199, 998)]
      expected = Enum.take(entries, start) ++ inserted

      changed =
        entries
        |> ResidentStore.from_entries()
        |> ResidentStore.replace_range(start, length(entries), inserted)

      assert_consistent(changed, expected)
      assert ResidentStore.size(changed) == length(expected)
      assert %{rows_visited: 165, rows_emitted: 2} = ResidentStore.work(changed)
    end

    @tag :perf
    test "a 65,536-row one-line edit has fixed row work and logarithmic chunk work" do
      small_entries = for i <- 0..255, do: make_entry(i, i)
      large_entries = for i <- 0..65_535, do: make_entry(i, i)

      small =
        small_entries
        |> ResidentStore.from_entries()
        |> ResidentStore.replace_at(64, make_entry(64, 999))
        |> ResidentStore.work()

      large =
        large_entries
        |> ResidentStore.from_entries()
        |> ResidentStore.replace_at(32_768, make_entry(32_768, 999))
        |> ResidentStore.work()

      assert small.rows_visited == large.rows_visited
      assert small.rows_copied == large.rows_copied
      assert small.rows_emitted == large.rows_emitted
      assert large.rows_copied == 129
      assert large.rows_emitted == 1
      assert large.chunks_touched <= 64
    end
  end

  # ── Edge cases from the test strategy ────────────────────────────────────

  describe "edge cases" do
    test "empty document then first insert" do
      store = ResidentStore.new()
      assert ResidentStore.empty?(store)
      assert ResidentStore.digest(store) == ContentDigest.empty()

      entry = make_entry(0, 7)
      store = ResidentStore.insert_at(store, 0, entry)

      assert ResidentStore.entries(store) == [entry]
      assert ResidentStore.digest(store) == ContentDigest.of_pairs([{0, 7}])
    end

    test "deleting the last remaining row yields a well-defined empty digest" do
      entry = make_entry(0, 7)
      store = ResidentStore.from_entries([entry])

      store = ResidentStore.delete_at(store, 0)

      assert ResidentStore.empty?(store)
      assert ResidentStore.digest(store) == ContentDigest.empty()
    end

    test "two same-frame mutations on adjacent rows both apply (dirty set is a union)" do
      entries = for i <- 0..4, do: make_entry(i, i)
      store = ResidentStore.from_entries(entries)

      dirty = MapSet.new([2, 3])
      rebuilt = ResidentStore.rebuild(store, dirty, fn index -> make_entry(index, index + 50) end)

      assert Enum.at(ResidentStore.entries(rebuilt), 2).content_hash == 52
      assert Enum.at(ResidentStore.entries(rebuilt), 3).content_hash == 53
      # Neighbours untouched.
      assert Enum.at(ResidentStore.entries(rebuilt), 1).content_hash == 1
      assert Enum.at(ResidentStore.entries(rebuilt), 4).content_hash == 4
    end

    test "content edited back to original within one batch produces no digest change" do
      entries = for i <- 0..4, do: make_entry(i, i)
      store = ResidentStore.from_entries(entries)

      # Rebuild index 2 to the SAME content it already had.
      rebuilt =
        ResidentStore.rebuild(store, MapSet.new([2]), fn index -> make_entry(index, index) end)

      assert ResidentStore.digest(rebuilt) == ResidentStore.digest(store)
      assert ResidentStore.entries(rebuilt) == entries
    end
  end
end
