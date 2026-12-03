defmodule MingaEditor.RenderModel.Window.ResidentBuildLayoutTest do
  @moduledoc """
  A resident store follows virtual lines and fold changes with row splices (#4388).

  The model gives every line an identity, which a row id is built from, and a text token, which a row's content
  hash is built from. The store holds a row for every line, hidden or not, and rows are grouped the way the wire
  groups them: a line owns its own row (or a fold's header), the rows below it, and the rows above the next line
  (`RowLayout.store_wire_group/2`). The promise under test is that one frame of edits, fold changes and virtual-line
  changes, spliced into the previous store, gives exactly the store a fresh build gives: the same row ids, content
  hashes, line counts and order. The rows that show, the store less its hidden ranges, are the rows `DisplayMap`
  projects.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Buffer.EditDelta
  alias Minga.Core.Decorations
  alias Minga.Core.Decorations.VirtualText
  alias Minga.Core.Face
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.RenderModel.Window.Row
  alias MingaEditor.DisplayMap
  alias MingaEditor.FoldMap
  alias MingaEditor.RenderModel.Window.ResidentBuild
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.RowLayout
  alias MingaEditor.RenderModel.Window.SourceOffsetMap
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.UI.FontRegistry

  # A document: each line's identity and text token, the window's closed folds, the closed decoration folds, and the
  # virtual lines of each line as `{above, below}` lists of texts, in display order.
  defp document(ids, tokens, folds, decoration_folds, virtual_lines) do
    %{
      ids: List.to_tuple(ids),
      tokens: List.to_tuple(tokens),
      folds: folds,
      decoration_folds: decoration_folds,
      virtual_lines: virtual_lines
    }
  end

  defp line_count(doc), do: tuple_size(doc.ids)

  # Every decoration is added again with fresh ids, as a code lens refresh does.
  defp decorations(doc) do
    with_lines =
      Enum.reduce(doc.virtual_lines, Decorations.new(), fn {line, {above, below}}, decs ->
        # Decorations are prepended, so adding a line's texts in reverse keeps their order.
        decs = add_virtual(decs, line, :below, Enum.reverse(below))
        add_virtual(decs, line, :above, Enum.reverse(above))
      end)

    Enum.reduce(doc.decoration_folds, with_lines, fn {first, last}, decs ->
      {_id, decs} = Decorations.add_fold_region(decs, first, last, closed: true)
      decs
    end)
  end

  defp add_virtual(decs, line, placement, texts) do
    Enum.reduce(texts, decs, fn text, decs ->
      {_id, decs} =
        Decorations.add_virtual_text(decs, {line, 0},
          segments: [{text, Face.new()}],
          placement: placement
        )

      decs
    end)
  end

  defp fold_map(folds) do
    Enum.reduce(folds, FoldMap.new(), fn {first, last}, map ->
      FoldMap.fold(map, FoldRange.new!(first, last))
    end)
  end

  defp layout(doc), do: RowLayout.new(fold_map(doc.folds), decorations(doc), line_count(doc))

  # ── Rows ──────────────────────────────────────────────────────────────────

  defp wire_rows(layout, doc, line) do
    {leading, head, below, next} = RowLayout.store_wire_group(layout, line)

    virtual_rows(doc, 0, :above, leading) ++
      [head_row(doc, line, head)] ++
      virtual_rows(doc, line, :below, below) ++ next_rows(doc, next)
  end

  defp next_rows(_doc, nil), do: []
  defp next_rows(doc, {line, above}), do: virtual_rows(doc, line, :above, above)

  defp head_row(doc, line, :line) do
    id = elem(doc.ids, line)
    entry({Row.stable_id(:normal, id), id}, :normal, {:text, elem(doc.tokens, line)}, 1, line)
  end

  # A window fold's header shows its closing line's word after the capsule, so it is painted from that line too.
  defp head_row(doc, line, {:window_fold, hidden}) do
    id = elem(doc.ids, line)
    content = {:window_header, elem(doc.tokens, line), hidden, elem(doc.tokens, line + hidden)}
    entry({Row.stable_id(:fold_start, id), id}, :fold_start, content, 1, line)
  end

  defp head_row(doc, line, {:decoration_fold, hidden}) do
    id = elem(doc.ids, line)
    content = {:decoration_header, hidden}
    entry({Row.stable_id(:fold_start, id), id}, :fold_start, content, 1, line)
  end

  defp virtual_rows(doc, line, placement, virtual_texts) do
    id = elem(doc.ids, line)
    bit = if placement == :above, do: 0, else: 1

    virtual_texts
    |> Enum.with_index()
    |> Enum.map(fn {%VirtualText{segments: segments}, ordinal} ->
      row_id = Row.stable_decoration_id(:virtual_line, id, Bitwise.bsl(bit, 27) + ordinal)
      entry({row_id, id}, :virtual_line, {:virtual, segments}, 0, line)
    end)
  end

  # The row's text names the line identity it is anchored on and what it shows, so a test can read both back.
  defp entry({row_id, identity}, row_type, content, source_lines, line) do
    text = {identity, content} |> :erlang.term_to_binary() |> Base.encode64()

    row = %Row{
      row_id: row_id,
      row_type: row_type,
      buf_line: line,
      text: text,
      spans: [],
      source_lines: source_lines,
      content_hash: :erlang.phash2(content)
    }

    VisualRow.new(row, SourceOffsetMap.new(text, text, Decorations.new(), line), 0, 1, 0)
  end

  defp inputs(doc, edit_deltas) do
    layout = layout(doc)
    count = line_count(doc)

    %{
      source: {:complete, List.duplicate("", count)},
      line_count: count,
      layout: layout,
      compose_fp: 1,
      compose_base_fp: 1,
      highlight_pending?: false,
      highlight_fp: nil,
      palette_fp: fn -> nil end,
      highlight_cursor: nil,
      highlight_synced?: true,
      candidate_hashes: fn _cursor -> flunk("only a restyle plan compares rows") end,
      reset?: false,
      hydration_reason: nil,
      retained_rows: %{},
      edit_deltas: edit_deltas,
      keyframe?: false,
      font_registry: FontRegistry.new(),
      build_all: fn registry ->
        {Enum.flat_map(0..(count - 1)//1, &wire_rows(layout, doc, &1)), registry}
      end,
      build_dirty: fn dirty, registry ->
        {Map.new(dirty, &{&1, wire_rows(layout, doc, &1)}), registry}
      end
    }
  end

  defp hydrate(doc) do
    {state, _result, _registry} =
      ResidentBuild.run(nil, Map.put(inputs(doc, []), :plan, {:hydrate, :initial}))

    state
  end

  defp next_frame(previous, doc, edit_deltas) do
    inputs = inputs(doc, edit_deltas)
    plan = ResidentBuild.plan(previous, inputs)
    {state, result, _registry} = ResidentBuild.run(previous, Map.put(inputs, :plan, plan))
    {plan, state, result}
  end

  defp shape(%ResidentBuild{store: store}) do
    for entry <- ResidentStore.entries(store),
        do: {entry.id, entry.content_hash, entry.source_lines}
  end

  # What a fresh build of `doc` must hold, from `DisplayMap`'s own projection rather than from wire groups: each
  # row's kind, the identity of the line it is anchored on, and what it shows.
  defp display_oracle(doc) do
    count = line_count(doc)

    fold_map(doc.folds)
    |> DisplayMap.compute(decorations(doc), 0, 100_000, count)
    |> case do
      nil -> for line <- 0..(count - 1), do: {:normal, line}
      %DisplayMap{entries: entries} -> Enum.map(entries, &oracle_row/1)
    end
    |> Enum.map(fn
      {:virtual, line, segments} -> {:virtual_line, elem(doc.ids, line), {:virtual, segments}}
      {:normal, line} -> {:normal, elem(doc.ids, line), {:text, elem(doc.tokens, line)}}
      {:fold, line, hidden} -> oracle_fold(doc, line, min(hidden, count - 1 - line))
    end)
  end

  # DisplayMap counts a header's hidden lines from the fold's own range, which can run past the last line; a store
  # counts only the lines the document has, and a fold that hides none of them shows the line's own row.
  defp oracle_fold(doc, line, 0),
    do: {:normal, elem(doc.ids, line), {:text, elem(doc.tokens, line)}}

  defp oracle_fold(doc, line, hidden), do: {:fold_start, elem(doc.ids, line), hidden}

  defp oracle_row({line, {:virtual_line, %VirtualText{segments: segments}}}),
    do: {:virtual, line, segments}

  defp oracle_row({line, :normal}), do: {:normal, line}
  defp oracle_row({line, {:fold_start, hidden}}), do: {:fold, line, hidden}

  defp oracle_row({line, {:decoration_fold, fold}}),
    do: {:fold, line, fold.end_line - fold.start_line}

  # What a fresh build of `doc` must store, in fold-free order: for every line, hidden or not, the virtual lines above
  # it, its own row or the header of the closed fold it starts, then the virtual lines below it. Which lines start a
  # closed fold, and how many lines each hides, comes from `DisplayMap`'s projection.
  defp store_oracle(doc) do
    count = line_count(doc)
    cached = Decorations.build_vt_line_cache(decorations(doc))
    headers = fold_headers(doc)

    for line <- 0..(count - 1), row <- store_line_rows(doc, cached, headers, line), do: row
  end

  defp store_line_rows(doc, cached, headers, line) do
    id = elem(doc.ids, line)
    {above, below} = Decorations.virtual_lines_for_line(cached, line)
    virtual = fn texts -> for vt <- texts, do: {:virtual_line, id, {:virtual, vt.segments}} end

    head =
      case Map.fetch(headers, line) do
        {:ok, hidden} -> {:fold_start, id, hidden}
        :error -> {:normal, id, {:text, elem(doc.tokens, line)}}
      end

    virtual.(above) ++ [head | virtual.(below)]
  end

  defp fold_headers(doc) do
    count = line_count(doc)

    case DisplayMap.compute(fold_map(doc.folds), decorations(doc), 0, 100_000, count) do
      nil ->
        %{}

      %DisplayMap{entries: entries} ->
        for entry <- entries,
            {:fold, line, hidden} <- [oracle_row(entry)],
            hidden = min(hidden, count - 1 - line),
            hidden > 0,
            into: %{},
            do: {line, hidden}
    end
  end

  defp stored_rows(%ResidentBuild{store: store}) do
    for %VisualRow{row: row} <- ResidentStore.payloads(store) do
      {identity, content} = row.text |> Base.decode64!() |> :erlang.binary_to_term([:safe])

      case {row.row_type, content} do
        {:fold_start, {:window_header, _token, hidden, _closer}} ->
          {:fold_start, identity, hidden}

        {:fold_start, {:decoration_header, hidden}} ->
          {:fold_start, identity, hidden}

        {type, content} ->
          {type, identity, content}
      end
    end
  end

  # The stored rows that show: every row outside the layout's hidden ranges.
  defp shown_rows(%ResidentBuild{layout: layout}, rows) do
    hidden =
      for {start, count} <- RowLayout.hidden_ranges(layout),
          index <- start..(start + count - 1),
          into: MapSet.new(),
          do: index

    for {row, index} <- Enum.with_index(rows),
        not MapSet.member?(hidden, index),
        do: row
  end

  defp assert_stores_document(state, doc) do
    rows = stored_rows(state)
    assert rows == store_oracle(doc)
    assert shown_rows(state, rows) == display_oracle(doc)
    assert_anchors_show(state)
  end

  # Every row that shows can be the top: the anchor read at its store index (a line, possibly one a fold hides, and a
  # row of that line's group) names that same row again, and the row is outside every hidden range.
  defp assert_anchors_show(%ResidentBuild{store: store, layout: layout}) do
    hidden = RowLayout.hidden_ranges(layout)

    for rank <- 0..(RowLayout.total_rows(layout) - 1)//1 do
      index = RowLayout.store_index(layout, rank)
      {line, offset} = ResidentStore.anchor_at(store, index)
      assert ResidentStore.visual_rank(store, line) + offset == index
      refute Enum.any?(hidden, fn {start, count} -> index >= start and index < start + count end)
    end
  end

  # ── Edits ─────────────────────────────────────────────────────────────────

  # A real edit's line splice always holds the line the edit started on, before and after it.
  defp delta({start, delete_count, insert_count}) do
    EditDelta.replacement(
      0,
      0,
      {start, 0},
      {start + delete_count - 1, 0},
      "",
      {start + insert_count - 1, 0}
    )
  end

  # Bottom edit first, so each edit's positions are those of the document it applies to.
  defp deltas(splices), do: splices |> Enum.reverse() |> Enum.map(&delta/1)

  # Applies `splices` to the document. Inserted lines get new identities and tokens, as `LineIdentity` gives them,
  # with one exception it also makes. An edit that starts inside a line keeps that first line's identity (`:first`),
  # and an edit of whole lines keeps the line after them, which the line splice also holds (`:last`). A kept line
  # keeps its virtual lines, as `Decorations.adjust_for_edit/4` keeps decorations anchored on it; every other line
  # an edit replaced loses them.
  defp apply_edits(doc, splices, keep) do
    count = line_count(doc)
    fresh = 1_000_000 + count

    {lines, _fresh} =
      splices
      |> Enum.reverse()
      |> Enum.reduce(
        {Enum.map(0..(count - 1), &{elem(doc.ids, &1), elem(doc.tokens, &1), &1}), fresh},
        fn {start, delete_count, insert_count}, {lines, fresh} ->
          first = Enum.at(lines, start)
          last = Enum.at(lines, start + delete_count - 1)

          inserted =
            for offset <- 0..(insert_count - 1) do
              kept_line(
                keep,
                offset,
                insert_count,
                first,
                last,
                {fresh + offset, {:token, fresh + offset}}
              )
            end

          {Enum.take(lines, start) ++ inserted ++ Enum.drop(lines, start + delete_count),
           fresh + insert_count}
        end
      )

    virtual_lines =
      for {{_id, _token, old_line}, line} <- Enum.with_index(lines),
          old_line != nil,
          texts = Map.get(doc.virtual_lines, old_line),
          texts != nil,
          into: %{},
          do: {line, texts}

    %{
      doc
      | ids: lines |> Enum.map(&elem(&1, 0)) |> List.to_tuple(),
        tokens: lines |> Enum.map(&elem(&1, 1)) |> List.to_tuple(),
        virtual_lines: virtual_lines,
        folds: [],
        decoration_folds: []
    }
  end

  defp kept_line(:first, 0, _count, {id, _token, line}, _last, {_fresh, token}),
    do: {id, token, line}

  defp kept_line(:last, offset, count, _first, kept, _fresh) when offset == count - 1, do: kept

  defp kept_line(_keep, _offset, _count, _first, _last, {id, token}), do: {id, token, nil}

  # ── Generators ────────────────────────────────────────────────────────────

  # Few distinct texts, so lines often show the same rows as their neighbours and only identity tells them apart.
  defp texts_gen, do: list_of(member_of(~w(a b)), max_length: 2)

  defp virtual_lines_gen(count) do
    gen all(
          lines <- list_of(integer(0..(count - 1)), max_length: 10),
          contents <- list_of(tuple({texts_gen(), texts_gen()}), length: 10)
        ) do
      lines |> Enum.zip(contents) |> Map.new()
    end
  end

  # `overhang` lets a fold start or end that many lines past the last line, as a fold range older than the edit
  # that shortened the document does.
  defp folds_gen(count, max_cuts, overhang) do
    gen all(cuts <- list_of(integer(0..max(count - 1 + overhang, 0)), max_length: max_cuts)) do
      cuts
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.chunk_every(2)
      |> Enum.flat_map(fn
        [first, last] -> [{first, last}]
        _ -> []
      end)
    end
  end

  defp edits_gen(count) do
    gen all(
          starts <- list_of(integer(0..(count - 1)), max_length: 3),
          sizes <- list_of(tuple({integer(1..3), integer(1..3)}), length: 3)
        ) do
      starts
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.zip(sizes)
      |> Enum.reduce([], fn
        {start, {delete_count, insert_count}}, [] ->
          [{start, min(delete_count, count - start), insert_count}]

        {start, {delete_count, insert_count}}, [{previous, previous_delete, _} | _] = acc
        when start > previous + previous_delete ->
          [{start, min(delete_count, count - start), insert_count} | acc]

        _edit, acc ->
          acc
      end)
      |> Enum.reverse()
    end
  end

  # Changes to some lines' virtual lines: new texts for a line, or none.
  defp changes_gen(count) do
    list_of(tuple({integer(0..(count - 1)), tuple({texts_gen(), texts_gen()})}), max_length: 4)
  end

  # A producer that decorates the edited lines again, as a code lens refresh does: the line each edit starts on gets
  # the virtual lines the old line had there. They show the same text but are known by a new line.
  defp reanchor(new, _old, _splices, false), do: new

  defp reanchor(new, old, splices, true) do
    {virtual_lines, _shift} =
      Enum.reduce(splices, {new.virtual_lines, 0}, fn {start, delete_count, insert_count},
                                                      {acc, shift} ->
        acc =
          case Map.fetch(old.virtual_lines, start) do
            {:ok, texts} -> Map.put(acc, start + shift, texts)
            :error -> acc
          end

        {acc, shift + insert_count - delete_count}
      end)

    %{new | virtual_lines: virtual_lines}
  end

  defp change_virtual_lines(doc, changes) do
    virtual_lines =
      Enum.reduce(changes, doc.virtual_lines, fn
        {line, {[], []}}, acc -> Map.delete(acc, line)
        {line, texts}, acc -> Map.put(acc, line, texts)
      end)

    %{doc | virtual_lines: virtual_lines}
  end

  # The folds a line splice moves without touching, at their new lines.
  defp moved_folds(folds, splices) do
    for {first, last} <- folds,
        new_first = MingaEditor.RenderModel.Window.FoldSplices.current_line(first, splices),
        new_last = MingaEditor.RenderModel.Window.FoldSplices.current_line(last, splices),
        new_first != nil and new_last != nil and new_last - new_first == last - first,
        do: {new_first, new_last}
  end

  # ── The splice property ───────────────────────────────────────────────────

  defp assert_spliced_equals_fresh(old, new, splices) do
    previous = hydrate(old)
    assert_stores_document(previous, old)

    deltas = deltas(splices)
    assert EditDelta.line_splices(deltas) == splices

    {plan, spliced, _result} = next_frame(previous, new, deltas)
    refute match?({:hydrate, _}, plan), "a layout change must not rebuild the store"

    fresh = hydrate(new)
    assert_stores_document(fresh, new)
    assert_stores_document(spliced, new)
    assert shape(spliced) == shape(fresh)
    assert ResidentStore.digest(spliced.store) == ResidentStore.digest(fresh.store)
    {plan, spliced}
  end

  # One frame's changes to a document of `count` lines: edits, which lines they keep, virtual-line changes and what
  # happens to the folds.
  defp frame_gen(count) do
    gen all(
          splices <- edits_gen(count),
          keep <- member_of([:none, :first, :last]),
          reanchor? <- boolean(),
          new_count = Enum.reduce(splices, count, fn {_, d, i}, acc -> acc + i - d end),
          changes <- changes_gen(new_count),
          refold <- member_of([:moved, :kept, :fresh, :none]),
          fresh_folds <- folds_gen(new_count, 6, 2),
          fresh_decoration_folds <- folds_gen(new_count, 4, 2)
        ) do
      %{
        splices: splices,
        keep: keep,
        reanchor?: reanchor?,
        changes: changes,
        refold: refold,
        fresh: {fresh_folds, fresh_decoration_folds},
        new_count: new_count
      }
    end
  end

  # `frames` frames in a row, each generated for the line count the frame before it leaves.
  defp frames_gen(_count, 0), do: constant([])

  defp frames_gen(count, frames) do
    bind(frame_gen(count), fn frame ->
      map(frames_gen(frame.new_count, frames - 1), &[frame | &1])
    end)
  end

  defp next_document(old, %{splices: splices} = frame) do
    new =
      old
      |> apply_edits(splices, frame.keep)
      |> reanchor(old, splices, frame.reanchor?)
      |> change_virtual_lines(frame.changes)

    case frame.refold do
      :moved ->
        %{
          new
          | folds: moved_folds(old.folds, splices),
            decoration_folds: moved_folds(old.decoration_folds, splices)
        }

      # The folds keep their old lines through the edits, as a decoration fold does when an edit removes the lines
      # before it (`Decorations.adjust_fold_lines/5`), so they can run past the shortened document.
      :kept ->
        %{new | folds: old.folds, decoration_folds: old.decoration_folds}

      :fresh ->
        {folds, decoration_folds} = frame.fresh
        %{new | folds: folds, decoration_folds: decoration_folds}

      :none ->
        new
    end
  end

  defp first_document(count, folds, decoration_folds, virtual_lines) do
    ids = Enum.to_list(0..(count - 1))
    document(ids, Enum.map(ids, &{:token, &1}), folds, decoration_folds, virtual_lines)
  end

  property "one frame of edits, fold changes and virtual-line changes splices into the store a fresh build gives" do
    check all(
            count <- integer(1..16),
            folds <- folds_gen(count, 6, 2),
            decoration_folds <- folds_gen(count, 4, 2),
            virtual_lines <- virtual_lines_gen(count),
            frame <- frame_gen(count),
            max_runs: 1_000
          ) do
      old = first_document(count, folds, decoration_folds, virtual_lines)
      assert_spliced_equals_fresh(old, next_document(old, frame), frame.splices)
    end
  end

  property "after every frame of a chain, the spliced store is the store a fresh build gives" do
    check all(
            count <- integer(1..12),
            folds <- folds_gen(count, 4, 2),
            decoration_folds <- folds_gen(count, 3, 2),
            virtual_lines <- virtual_lines_gen(count),
            length <- integer(3..5),
            frames <- frames_gen(count, length),
            max_runs: 200
          ) do
      first = first_document(count, folds, decoration_folds, virtual_lines)

      Enum.reduce(frames, {first, hydrate(first)}, fn frame, {old, previous} ->
        new = next_document(old, frame)
        {_plan, spliced, _result} = next_frame(previous, new, deltas(frame.splices))
        assert shape(spliced) == shape(hydrate(new))
        assert_stores_document(spliced, new)
        {new, spliced}
      end)
    end
  end

  property "the same virtual lines and folds added again with new ids splice nothing and keep every row" do
    check all(
            count <- integer(1..24),
            folds <- folds_gen(count, 6, 2),
            decoration_folds <- folds_gen(count, 4, 2),
            virtual_lines <- virtual_lines_gen(count),
            max_runs: 200
          ) do
      ids = Enum.to_list(0..(count - 1))
      doc = document(ids, Enum.map(ids, &{:token, &1}), folds, decoration_folds, virtual_lines)
      previous = hydrate(doc)

      {plan, state, _result} = next_frame(previous, doc, [])

      assert plan == :reuse
      assert shape(state) == shape(previous)
      assert state.revision == previous.revision
    end
  end

  # ── Examples the generators must also reach ───────────────────────────────

  defp plain(count, virtual_lines \\ %{}, folds \\ [], decoration_folds \\ []) do
    ids = Enum.to_list(0..(count - 1))
    document(ids, Enum.map(ids, &{:token, &1}), folds, decoration_folds, virtual_lines)
  end

  defp splice_shapes(result),
    do:
      Enum.map(
        result.row_delta.splices,
        &{&1.start_index, &1.delete_count, length(&1.insert_rows)}
      )

  test "a virtual row above line 0 is added, changed and removed, each time from rank 0" do
    without = plain(5)
    with_one = plain(5, %{0 => {["a"], []}})
    changed = plain(5, %{0 => {["b", "a"], []}})

    {_plan, added} = assert_spliced_equals_fresh(without, with_one, [])
    {_plan, state, result} = next_frame(hydrate(without), with_one, [])
    assert splice_shapes(result) == [{0, 1, 2}]
    assert ResidentStore.anchor_at(state.store, 0) == {0, 0}

    {_plan, state, result} = next_frame(added, changed, [])
    assert splice_shapes(result) == [{0, 2, 3}]
    assert ResidentStore.count_row_rank(state.store, 0) == 2

    {_plan, _removed} = assert_spliced_equals_fresh(changed, without, [])
    {_plan, _state, result} = next_frame(hydrate(changed), without, [])
    assert splice_shapes(result) == [{0, 3, 1}]
  end

  test "a deleted line with rows above it, after a line a closed fold hides, rebuilds that hidden line's group" do
    # Lines 2 to 4 are folded; lines 5 and 6 each have the same virtual line above them. The rows above line 5 are
    # in the group of line 4, the fold's last, hidden line.
    old = plain(10, %{5 => {["a"], []}, 6 => {["a"], []}}, [{2, 4}])

    # `dd` on line 5: the line splice holds lines 5 and 6, and old line 6 keeps its identity, text and virtual line
    # as the new line 5. The rows above the line after the fold show the same text, but are known by another line.
    splices = [{5, 2, 1}]
    new = %{apply_edits(old, splices, :last) | folds: [{2, 4}]}
    assert new.virtual_lines == %{5 => {["a"], []}}

    {_plan, spliced} = assert_spliced_equals_fresh(old, new, splices)
    {_plan, _state, result} = next_frame(hydrate(old), new, deltas(splices))

    # Line 4's group and the deleted lines' rows, in one splice; the fold's header is untouched.
    assert splice_shapes(result) == [{4, 5, 3}]
    assert ResidentStore.size(spliced.store) == RowLayout.store_rows(layout(new))
  end

  test "a fold that closes right before a decorated line, and opens again" do
    open = plain(10, %{6 => {["a"], ["b"]}})
    closed = plain(10, %{6 => {["a"], ["b"]}}, [{2, 5}])

    assert_spliced_equals_fresh(open, closed, [])
    assert_spliced_equals_fresh(closed, open, [])

    # Closing it replaces the fold's first row with its header; the group that holds the virtual line above line 6
    # is untouched, and so is every line the fold hides.
    {_plan, _state, result} = next_frame(hydrate(open), closed, [])
    assert splice_shapes(result) == [{2, 1, 1}]
  end

  test "a virtual line below a fold header, under a window fold and a decoration fold" do
    window = plain(10, %{2 => {[], ["below"]}}, [{2, 5}])
    decoration = plain(10, %{2 => {[], ["below"]}}, [], [{2, 5}])
    plain_doc = plain(10, %{2 => {[], ["below"]}})

    assert_spliced_equals_fresh(plain_doc, window, [])
    assert_spliced_equals_fresh(window, decoration, [])
    assert_spliced_equals_fresh(decoration, plain_doc, [])

    # The two headers over the same lines share a row id, stand for their own line only, and differ in content.
    header_id = Row.stable_id(:fold_start, 2)
    [window_header] = Enum.filter(shape(hydrate(window)), &(elem(&1, 0) == header_id))
    [decoration_header] = Enum.filter(shape(hydrate(decoration)), &(elem(&1, 0) == header_id))
    assert elem(window_header, 2) == 1
    assert elem(decoration_header, 2) == 1

    assert elem(window_header, 0) == elem(decoration_header, 0)
    refute elem(window_header, 1) == elem(decoration_header, 1)
  end

  test "identical virtual lines removed and added again with new ids splice nothing" do
    doc = plain(8, %{0 => {["a"], []}, 3 => {["a", "b"], ["c"]}, 7 => {[], ["a"]}}, [{4, 5}])
    previous = hydrate(doc)

    {plan, state, result} = next_frame(previous, doc, [])

    assert plan == :reuse
    assert result.row_delta.splices == []
    assert shape(state) == shape(previous)
  end

  test "new highlight spans and a virtual-line change in one frame restyle and splice together" do
    old = plain(8, %{3 => {["a"], []}, 6 => {[], ["b"]}})
    new = plain(8, %{3 => {["b"], []}, 6 => {[], ["b"]}})
    previous = hydrate(old)

    inputs =
      new
      |> inputs([])
      |> Map.merge(%{highlight_fp: 2, candidate_hashes: fn _cursor -> [] end})

    plan = ResidentBuild.plan(%{previous | highlight_fp: 1}, inputs)
    assert plan == {:restyle, []}

    {state, result, _registry} =
      ResidentBuild.run(%{previous | highlight_fp: 1}, Map.put(inputs, :plan, plan))

    # Line 2's group holds the row above line 3.
    assert splice_shapes(result) == [{2, 2, 2}]
    assert shape(state) == shape(hydrate(new))
    assert state.highlight_fp == 2
  end

  test "changing one virtual line's text replaces only the group that holds it" do
    old = plain(8, %{3 => {["a"], ["b"]}})
    new = plain(8, %{3 => {["a"], ["c"]}})

    {_plan, _state, result} = next_frame(hydrate(old), new, [])
    # Line 3's group: its own row and the row below it.
    assert splice_shapes(result) == [{4, 2, 2}]
    assert_spliced_equals_fresh(old, new, [])
  end

  describe "the cost of a fold change" do
    # Runs one frame and reports the lines it composed, with the frame's result.
    defp counted_frame(previous, doc, edit_deltas) do
      test = self()
      inputs = inputs(doc, edit_deltas)

      inputs = %{
        inputs
        | build_dirty: fn dirty, registry ->
            send(test, {:composed, MapSet.size(dirty)})
            inputs.build_dirty.(dirty, registry)
          end
      }

      plan = ResidentBuild.plan(previous, inputs)
      {state, result, _registry} = ResidentBuild.run(previous, Map.put(inputs, :plan, plan))
      assert_received {:composed, composed}
      {state, result, composed}
    end

    test "closing and opening a fold over 10,000 lines composes and sends one row each time" do
      open = plain(10_000)
      closed = plain(10_000, %{}, [{1, 9_998}])

      {state, result, composed} = counted_frame(hydrate(open), closed, [])
      assert composed == 1
      assert length(result.payloads) == 1
      assert splice_shapes(result) == [{1, 1, 1}]
      assert ResidentStore.size(state.store) == 10_000
      assert shape(state) == shape(hydrate(closed))

      {state, result, composed} = counted_frame(state, open, [])
      assert composed == 1
      assert length(result.payloads) == 1
      assert splice_shapes(result) == [{1, 1, 1}]
      assert shape(state) == shape(hydrate(open))
    end

    test "an edit inside a closed fold over 10,000 lines composes and sends the edited line's row only" do
      closed = plain(10_000, %{}, [{1, 9_998}])
      splices = [{5_000, 1, 1}]
      edited = %{apply_edits(closed, splices, :none) | folds: [{1, 9_998}]}

      {state, result, composed} = counted_frame(hydrate(closed), edited, deltas(splices))
      assert composed == 1
      assert length(result.payloads) == 1
      assert splice_shapes(result) == [{5_000, 1, 1}]
      assert shape(state) == shape(hydrate(edited))
    end
  end

  describe "a header follows its fold's closing line" do
    test "an edit of the closing line of a closed fold over 10,000 lines replaces that line and the header only" do
      closed = plain(10_000, %{}, [{1, 9_998}])
      splices = [{9_998, 1, 1}]
      edited = %{apply_edits(closed, splices, :none) | folds: [{1, 9_998}]}

      {state, result, composed} = counted_frame(hydrate(closed), edited, deltas(splices))
      assert composed == 2
      assert splice_shapes(result) == [{1, 1, 1}, {9_998, 1, 1}]
      assert shape(state) == shape(hydrate(edited))
    end

    test "an edit of the closing line of a decoration fold leaves its header alone" do
      closed = plain(20, %{}, [], [{1, 10}])
      splices = [{10, 1, 1}]
      edited = %{apply_edits(closed, splices, :none) | decoration_folds: [{1, 10}]}

      {state, result, composed} = counted_frame(hydrate(closed), edited, deltas(splices))
      assert composed == 1
      assert splice_shapes(result) == [{10, 1, 1}]
      assert shape(state) == shape(hydrate(edited))
    end

    test "new highlight spans on the closing line restyle the header with it" do
      closed = plain(20, %{}, [{1, 10}])
      previous = hydrate(closed)
      # The closing line is painted again in place: same identity, new paint.
      restyled = %{closed | tokens: put_elem(closed.tokens, 10, {:token, :restyled})}

      inputs = %{
        inputs(restyled, [])
        | highlight_fp: 2,
          candidate_hashes: fn _cursor -> [{10, :erlang.phash2(:restyled)}] end
      }

      plan = ResidentBuild.plan(previous, inputs)
      assert plan == {:restyle, []}

      {state, result, _registry} = ResidentBuild.run(previous, Map.put(inputs, :plan, plan))
      assert splice_shapes(result) == [{1, 1, 1}, {10, 1, 1}]
      assert shape(state) == shape(hydrate(restyled))
    end

    test "new highlight spans on a line inside the fold, not its closing line, leave the header alone" do
      closed = plain(20, %{}, [{1, 10}])
      previous = hydrate(closed)
      restyled = %{closed | tokens: put_elem(closed.tokens, 5, {:token, :restyled})}

      inputs = %{
        inputs(restyled, [])
        | highlight_fp: 2,
          candidate_hashes: fn _cursor -> [{5, :erlang.phash2(:restyled)}] end
      }

      plan = ResidentBuild.plan(previous, inputs)
      {state, result, _registry} = ResidentBuild.run(previous, Map.put(inputs, :plan, plan))
      assert splice_shapes(result) == [{5, 1, 1}]
      assert shape(state) == shape(hydrate(restyled))
    end
  end
end
