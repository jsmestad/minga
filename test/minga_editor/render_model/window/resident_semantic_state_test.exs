defmodule MingaEditor.RenderModel.Window.ResidentSemanticStateTest do
  use ExUnit.Case, async: true

  alias Minga.Core.Decorations
  alias Minga.Diagnostics.Diagnostic
  alias Minga.RenderModel.Window.{Row, RowDelta, RowSplice}

  alias MingaEditor.RenderModel.Window.{
    ResidentBuild,
    ResidentSemanticState,
    ResidentStore,
    SourceOffsetMap,
    VisualRow
  }

  test "keyframe publishes absolute cursor, selection, sparse layers, and complete disabled guide coverage" do
    resident = resident(["root", "", "    child"], 1)
    {_id, decorations} = Decorations.add_annotation(Decorations.new(), 2, "note")
    decorations = Decorations.build_ann_line_cache(decorations)

    {_state, semantics} =
      ResidentSemanticState.build(
        nil,
        input(resident, hydration_result(), decorations,
          guides_enabled?: false,
          cursor_row: 2,
          cursor_col: 4,
          selection: {:char, {0, 1}, {2, 3}},
          diagnostics_snapshot: {1, [diagnostic(2)]}
        )
      )

    assert semantics.header.mode == :keyframe
    assert semantics.cursor.eligible
    assert semantics.cursor.row == 2
    assert semantics.selection.start_row == 0
    assert semantics.selection.end_row == 2
    assert semantics.guide_cols == []
    assert [%{start_row: 0, end_row: 3, runs: runs}] = semantics.guide_replacements
    assert Enum.map(runs, &{&1.start_row, &1.end_row, &1.level}) == [{0, 1, 0}, {1, 3, 2}]
    assert {:replace, [%{start_row: 2}]} = semantics.diagnostics
    assert {:replace, [%{row: 2, text: "note"}]} = semantics.annotations
  end

  test "guide state stays current while disabled and becomes renderable without a keyframe" do
    first = resident(["root", "", "    child"], 1)

    {state, _keyframe} =
      ResidentSemanticState.build(
        nil,
        input(first, hydration_result(), Decorations.new(), guides_enabled?: false)
      )

    changed_entry = entry(2, "  child")
    second = resident(["root", "", "  child"], 2)
    delta = row_delta(3, [RowSplice.new(2, 1, [changed_entry.row])])

    {state, disabled} =
      ResidentSemanticState.build(
        state,
        input(second, result(delta, [changed_entry]), Decorations.new(), guides_enabled?: false)
      )

    assert disabled.guide_cols == []
    assert [%{runs: [%{level: 1}]}] = disabled.guide_replacements

    {_state, enabled} =
      ResidentSemanticState.build(
        state,
        input(second, result(empty_delta(3), []), Decorations.new(), guides_enabled?: true)
      )

    assert enabled.header.mode == :delta
    assert enabled.guide_cols == [2]
    assert enabled.guide_replacements == []
  end

  test "a resident rehydration publishes a semantic keyframe" do
    first = resident(["one", "two"], 1)

    {state, _} =
      ResidentSemanticState.build(nil, input(first, hydration_result(), Decorations.new()))

    second = resident(["changed", "two"], 2)

    {_state, semantics} =
      ResidentSemanticState.build(
        state,
        input(second, hydration_result(), Decorations.new())
      )

    assert semantics.header.mode == :keyframe
    assert semantics.header.base_revision == 0
    assert [%{start_row: 0, end_row: 2}] = semantics.guide_replacements
  end

  test "overlapping guide continuity updates are canonicalized" do
    first = resident(["root", "", "", "", "    child"], 1)

    {state, _} =
      ResidentSemanticState.build(nil, input(first, hydration_result(), Decorations.new()))

    one = entry(1, "")
    three = entry(3, "")

    delta =
      row_delta(5, [RowSplice.new(1, 1, [one.row]), RowSplice.new(3, 1, [three.row])])

    {_state, semantics} =
      ResidentSemanticState.build(
        state,
        input(first, result(delta, [one, three]), Decorations.new())
      )

    assert [%{start_row: 1, end_row: 5}] = semantics.guide_replacements
  end

  test "dense annotations emit one bounded edited-row replacement" do
    lines = Enum.map(0..9_999, &"line #{&1}")
    first = resident(lines, 1)

    decorations =
      Enum.reduce(0..9_999, Decorations.new(), fn line, acc ->
        {_id, next} = Decorations.add_annotation(acc, line, "note #{line}")
        next
      end)
      |> Decorations.build_ann_line_cache()

    {state, _} =
      ResidentSemanticState.build(nil, input(first, hydration_result(), decorations))

    changed = entry(5_000, "edited")
    second = resident(List.replace_at(lines, 5_000, "edited"), 2)
    delta = row_delta(10_000, [RowSplice.new(5_000, 1, [changed.row])])

    {_state, semantics} =
      ResidentSemanticState.build(
        state,
        input(second, result(delta, [changed]), decorations)
      )

    assert {:replace_ranges, [%{start_row: 5_000, end_row: 5_001, annotations: [%{row: 5_000}]}]} =
             semantics.annotations
  end

  describe "diagnostics on rows a parse result restyles" do
    # What a frontend does with a delta: apply the row splices to the diagnostics it holds, dropping every
    # diagnostic that starts in a deleted row, then apply the replacements.
    defp frontend_diagnostics(held, row_delta, layer) do
      {kept, _shift} = Enum.reduce(row_delta.splices, {held, 0}, &apply_row_splice/2)

      kept
      |> apply_diagnostic_layer(layer)
      |> Enum.sort_by(& &1.start_row)
    end

    defp apply_row_splice(splice, {held, shift}) do
      first = splice.start_index + shift
      last = first + splice.delete_count
      net = RowSplice.insert_count(splice) - splice.delete_count

      held =
        held
        |> Enum.reject(&(&1.start_row >= first and &1.start_row < last))
        |> Enum.map(&shift_after(&1, last, net))

      {held, shift + net}
    end

    defp shift_after(%{start_row: start_row} = range, last, net) when start_row >= last,
      do: %{range | start_row: start_row + net, end_row: range.end_row + net}

    defp shift_after(range, _last, _net), do: range

    defp apply_diagnostic_layer(kept, :retain), do: kept

    defp apply_diagnostic_layer(kept, {:replace_ranges, replacements}) do
      Enum.reduce(replacements, kept, fn replace, kept ->
        Enum.reject(kept, &(&1.start_row >= replace.start_row and &1.start_row < replace.end_row)) ++
          replace.diagnostics
      end)
    end

    defp keyframe_diagnostics(resident, diagnostics, overrides \\ []) do
      {_state, semantics} =
        ResidentSemanticState.build(
          nil,
          input(
            resident,
            hydration_result(),
            Decorations.new(),
            [diagnostics_snapshot: {1, diagnostics}] ++ overrides
          )
        )

      {:replace, ranges} = semantics.diagnostics
      Enum.sort_by(ranges, & &1.start_row)
    end

    test "a restyled row keeps its diagnostic on the frontend" do
      lines = ["a", "b", "c", "d", "e"]
      diagnostics = [diagnostic(1), diagnostic(3)]
      first = resident(lines, 1)

      {state, keyframe} =
        ResidentSemanticState.build(
          nil,
          input(first, hydration_result(), Decorations.new(),
            diagnostics_snapshot: {1, diagnostics}
          )
        )

      {:replace, held} = keyframe.diagnostics

      # New spans repaint rows 1 and 3. The text and the diagnostics are unchanged.
      second = resident(lines, 2)

      delta =
        row_delta(5, [
          RowSplice.new(1, 1, [entry(1, "b").row]),
          RowSplice.new(3, 1, [entry(3, "d").row])
        ])

      {_state, semantics} =
        ResidentSemanticState.build(
          state,
          input(second, result(delta, [entry(1, "b"), entry(3, "d")]), Decorations.new(),
            diagnostics_snapshot: {1, diagnostics}
          )
        )

      assert frontend_diagnostics(held, delta, semantics.diagnostics) ==
               keyframe_diagnostics(second, diagnostics)
    end

    test "a restyled row beside an edit keeps its diagnostic on the frontend" do
      diagnostics = [diagnostic(1), diagnostic(3)]
      first = resident(["a", "b", "c", "d", "e"], 1)

      {state, keyframe} =
        ResidentSemanticState.build(
          nil,
          input(first, hydration_result(), Decorations.new(),
            diagnostics_snapshot: {1, diagnostics}
          )
        )

      {:replace, held} = keyframe.diagnostics

      # Row 2 becomes two rows, and the untouched row 1 above it is repainted in the same frame. The server has
      # not republished, so the diagnostic that was on line 3 is still reported there.
      second = resident(["a", "b", "c1", "c2", "d", "e"], 2)
      inserted = [entry(1, "b"), entry(2, "c1"), entry(3, "c2")]

      {:ok, delta} =
        RowDelta.new(5, 6, [
          RowSplice.new(1, 1, [entry(1, "b").row]),
          RowSplice.new(2, 1, [entry(2, "c1").row, entry(3, "c2").row])
        ])

      {_state, semantics} =
        ResidentSemanticState.build(
          state,
          input(second, result(delta, inserted), Decorations.new(),
            diagnostics_snapshot: {1, diagnostics}
          )
        )

      after_delta = frontend_diagnostics(held, delta, semantics.diagnostics)
      assert Enum.map(after_delta, & &1.start_row) == [1, 4]
    end

    test "a restyled wrapped line keeps its diagnostics on the frontend when it gains a row" do
      # Line 1 wraps onto two rows, then onto three. Its diagnostic starts on its last row, which moves from rank 2
      # to rank 3. The diagnostics on the lines after it move down by one row.
      diagnostics = [diagnostic(1, 7), diagnostic(2, 2), diagnostic(3)]

      before_rows =
        List.flatten([
          entry(0, "a"),
          wrapped_entries(1, ["bbbb", "cccc"]),
          wrapped_entries(2, ["dd", "ee"]),
          entry(3, "f")
        ])

      first = resident_rows(before_rows, 4, 1)

      {state, keyframe} =
        ResidentSemanticState.build(
          nil,
          input(first, hydration_result(), Decorations.new(),
            diagnostics_snapshot: {1, diagnostics},
            wrapped?: true
          )
        )

      {:replace, held} = keyframe.diagnostics
      assert Enum.map(held, & &1.start_row) == [2, 4, 5]

      rewrapped = wrapped_entries(1, ["bbb", "bcc", "cc"])

      after_rows =
        List.flatten([entry(0, "a"), rewrapped, wrapped_entries(2, ["dd", "ee"]), entry(3, "f")])

      second = resident_rows(after_rows, 4, 2)
      {:ok, delta} = RowDelta.new(6, 7, [RowSplice.new(1, 2, Enum.map(rewrapped, & &1.row))])

      # The restyle replaces source line 1 in place, though its rows grow from two to three.
      {_state, semantics} =
        ResidentSemanticState.build(
          state,
          input(second, result(delta, rewrapped, [{1, 1, 1}]), Decorations.new(),
            diagnostics_snapshot: {1, diagnostics},
            wrapped?: true
          )
        )

      after_delta = frontend_diagnostics(held, delta, semantics.diagnostics)
      assert Enum.map(after_delta, & &1.start_row) == [3, 5, 6]
      assert after_delta == keyframe_diagnostics(second, diagnostics, wrapped?: true)
    end
  end

  test "structural insertion reconciles a clamped annotation and its shifted old rank" do
    first = resident(["a", "b"], 1)
    {_id, decorations} = Decorations.add_annotation(Decorations.new(), 0, "note")
    {state, _} = ResidentSemanticState.build(nil, input(first, hydration_result(), decorations))

    shifted =
      decorations
      |> Decorations.adjust_for_edit({0, 0}, {0, 0}, {1, 0})
      |> Decorations.build_ann_line_cache()

    inserted = entry(0, "new")
    second = resident(["new", "a", "b"], 2)
    {:ok, delta} = RowDelta.new(2, 3, [RowSplice.new(0, 0, [inserted.row])])

    {_state, semantics} =
      ResidentSemanticState.build(
        state,
        input(second, result(delta, [inserted]), shifted)
      )

    assert {:replace_ranges,
            [%{start_row: 0, end_row: 2, annotations: [%{row: 0, text: "note"}]}]} =
             semantics.annotations
  end

  describe "an unwrapped store with a closed fold" do
    # Lines 0 and 1, a closed fold over lines 2 to 5 (one header row), then lines 6 and 7: eight lines, five rows.
    defp folded_resident do
      header = entry(2, "fold head")

      header = %{
        header
        | row: %{
            header.row
            | row_id: Row.stable_id(:fold_start, 3),
              row_type: :fold_start,
              source_lines: 4,
              content_hash: Row.compute_fold_hash("fold head", [], 4)
          }
      }

      resident_rows(
        [entry(0, "zero"), entry(1, "one"), header, entry(6, "six"), entry(7, "seven")],
        8,
        1
      )
    end

    defp folded_selection(selection, cursor_row) do
      {_state, semantics} =
        ResidentSemanticState.build(
          nil,
          input(folded_resident(), hydration_result(), Decorations.new(),
            guides_enabled?: false,
            cursor_row: cursor_row,
            cursor_col: 0,
            selection: selection
          )
        )

      {semantics.selection.start_row, semantics.selection.start_col, semantics.selection.end_row,
       semantics.selection.end_col}
    end

    test "a selection is drawn on the rows that show its lines, not on rows numbered like them" do
      # Lines 1 to 6 are rows 1 to 3: the fold's four lines are one row.
      assert folded_selection({:line, 1, 6}, 3) == {1, 0, 3, 0}
      assert folded_selection({:char, {0, 2}, {7, 3}}, 4) == {0, 2, 4, 3}
    end

    test "a selection end on a line inside the fold lands on the fold's header" do
      assert folded_selection({:line, 0, 4}, 2) == {0, 0, 2, 0}
      assert folded_selection({:char, {3, 1}, {6, 2}}, 3) == {2, 1, 3, 2}
    end

    test "a selection wholly inside the fold is the header row" do
      assert folded_selection({:line, 3, 5}, 2) == {2, 0, 2, 0}
    end
  end

  test "wrapped semantics count continuation rows and resolve guides and selection by visual rank" do
    full = entry(0, "  start")
    source_map = full.source_offset_map
    normal = %{full.row | text: "  st"}

    continuation = %{
      full.row
      | row_id: Row.stable_id(:wrap_continuation, 1, 1),
        row_type: :wrap_continuation,
        visual_index: 1,
        text: "  art"
    }

    tail = entry(1, "tail")

    rows = [
      VisualRow.new(normal, SourceOffsetMap.slice(source_map, 0, 4, 0, 4), 0, 4, 0),
      VisualRow.new(continuation, SourceOffsetMap.slice(source_map, 4, 7, 4, 7), 4, 7, 2),
      tail
    ]

    resident = resident_rows(rows, 2, 1)
    {_id, decorations} = Decorations.add_annotation(Decorations.new(), 1, "tail note")

    {_state, semantics} =
      ResidentSemanticState.build(
        nil,
        input(resident, hydration_result(), decorations,
          wrapped?: true,
          cursor_row: 1,
          cursor_col: 2,
          selection: {:line, 0, 0}
        )
      )

    assert semantics.header.row_count == 3
    assert semantics.header.first_row_id == normal.row_id
    assert semantics.header.last_row_id == tail.row.row_id
    assert %{row: 1, col: 2} = semantics.cursor
    assert %{row: 1} = semantics.cursorline
    assert %{start_row: 0, end_row: 1} = semantics.selection
    assert {:replace, [%{row: 2, text: "tail note"}]} = semantics.annotations

    assert [
             %{
               runs: [
                 %{start_row: 0, end_row: 2, level: 1},
                 %{start_row: 2, end_row: 3, level: 0}
               ]
             }
           ] =
             semantics.guide_replacements
  end

  test "rejects resident extents above the supported cap" do
    oversized = %{resident([], 1) | store: %ResidentStore{size: 65_537}}

    assert_raise ArgumentError, ~r/at most 65,536 rows/, fn ->
      ResidentSemanticState.build(nil, input(oversized, hydration_result(), Decorations.new()))
    end
  end

  defp input(resident, resident_result, decorations, overrides \\ []) do
    Map.merge(
      %{
        window_id: 1,
        content_epoch: 1,
        resident_build: resident,
        resident_result: resident_result,
        keyframe?: false,
        cursor_eligible: true,
        cursor_row: 0,
        cursor_col: 0,
        cursorline_bg: 0x112233,
        selection: nil,
        diagnostics_snapshot: {0, []},
        wrapped?: false,
        annotations_revision: decorations.annotation_version,
        decorations: decorations,
        tab_width: 2,
        guides_enabled?: true
      },
      Map.new(overrides)
    )
  end

  defp diagnostic(line, col \\ 0) do
    %Diagnostic{
      range: %{start_line: line, start_col: col, end_line: line, end_col: col + 1},
      severity: :warning,
      message: "warning"
    }
  end

  defp hydration_result,
    do: %{row_delta: nil, inserted_payloads: []}

  defp result(delta, inserted_payloads) do
    source_splices =
      Enum.map(delta.splices, fn splice ->
        {splice.start_index, splice.delete_count, RowSplice.insert_count(splice)}
      end)

    result(delta, inserted_payloads, source_splices)
  end

  # A wrapped line's source splice cannot be derived from its row splice, so wrapped cases pass it.
  defp result(delta, inserted_payloads, source_splices),
    do: %{row_delta: delta, inserted_payloads: inserted_payloads, source_splices: source_splices}

  defp empty_delta(count), do: row_delta(count, [])

  defp row_delta(count, splices) do
    {:ok, delta} = RowDelta.new(count, count, splices)
    delta
  end

  defp resident(lines, revision) do
    entries = Enum.with_index(lines, fn text, line -> entry(line, text) end)
    resident_rows(entries, length(lines), revision)
  end

  defp resident_rows(entries, line_count, revision) do
    %ResidentBuild{
      store: ResidentStore.from_entries(Enum.map(entries, &ResidentBuild.store_entry/1)),
      line_count: line_count,
      revision: revision
    }
  end

  defp entry(line, text) do
    source_map = SourceOffsetMap.new(text, text, Decorations.new(), line)

    %VisualRow{
      row: row(line, text),
      buf_line: line,
      visual_index: 0,
      display_row: line,
      source_text: text,
      source_offset_map: source_map,
      source_start_byte: 0,
      source_end_byte: byte_size(text),
      source_start_col: 0,
      source_end_col: String.length(text),
      composed_start_utf16: 0,
      composed_end_utf16: String.length(text),
      indent_width: 0,
      row_width: String.length(text)
    }
  end

  # The rows of one source line wrapped at the given ASCII pieces, with row ids as `row/2` gives the first row.
  defp wrapped_entries(line, pieces) do
    whole = Enum.join(pieces)
    source_map = SourceOffsetMap.new(whole, whole, Decorations.new(), line)

    {rows, _end} =
      pieces
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {piece, index}, first ->
        last = first + byte_size(piece)
        slice = SourceOffsetMap.slice(source_map, first, last, first, last)
        {VisualRow.new(wrapped_row(line, piece, index), slice, first, last, 0), last}
      end)

    rows
  end

  defp wrapped_row(line, text, 0), do: row(line, text)

  defp wrapped_row(line, text, index) do
    %Row{
      row(line, text)
      | row_id: Row.stable_id(:wrap_continuation, line + 1, index),
        row_type: :wrap_continuation,
        visual_index: index
    }
  end

  defp row(line, text) do
    %Row{
      row_id: Row.stable_id(:normal, line + 1),
      row_type: :normal,
      buf_line: line,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }
  end
end
