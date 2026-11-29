defmodule MingaEditor.RenderModel.Window.DiagnosticIndexTest do
  use ExUnit.Case, async: true

  alias Minga.Core.Decorations
  alias Minga.Diagnostics.Diagnostic
  alias Minga.RenderModel.Window.{DiagnosticRange, Row}

  alias MingaEditor.RenderModel.Window.{
    DiagnosticIndex,
    ResidentBuild,
    ResidentStore,
    SourceOffsetMap,
    VisualRow
  }

  test "projects UTF-8, UTF-16, and UTF-32 endpoints from retained source rows" do
    resident = resident(["zero", "a😀b"])

    index =
      DiagnosticIndex.build(
        [
          diagnostic(1, 5, 6, :utf8),
          diagnostic(1, 3, 4, :utf16),
          diagnostic(1, 2, 3, :utf32)
        ],
        resident
      )

    assert Enum.map(DiagnosticIndex.to_ranges(index), &{&1.start_col, &1.end_col}) == [
             {5, 6},
             {5, 6},
             {5, 6}
           ]
  end

  test "selects wrapped start ranks once and keeps input order when continuations collapse" do
    head = entry(0, "abcd")
    tail = entry(1, "tail")
    [first, continuation] = wrap_ascii(head, 2)
    wrapped = resident_entries([first, continuation, tail], 2, 1)

    diagnostics = [
      diagnostic(0, 3, 4, :utf8),
      diagnostic(1, 0, 1, :utf8),
      diagnostic(0, 0, 1, :utf8),
      diagnostic(0, 2, 3, :utf8),
      diagnostic(1, 0, 1, :utf8)
    ]

    index = DiagnosticIndex.build(diagnostics, wrapped, true)

    a = %DiagnosticRange{start_row: 1, start_col: 1, end_row: 1, end_col: 2, severity: :error}
    b = %DiagnosticRange{start_row: 0, start_col: 0, end_row: 0, end_col: 1, severity: :error}
    c = %DiagnosticRange{start_row: 1, start_col: 0, end_row: 1, end_col: 1, severity: :error}
    d = %DiagnosticRange{start_row: 2, start_col: 0, end_row: 2, end_col: 1, severity: :error}

    assert DiagnosticIndex.to_ranges(index) == [b, a, c, d, d]
    assert DiagnosticIndex.ranges_at(index, [1, 1]) == [a, c]
    assert DiagnosticIndex.ranges_at(index, [2, 1, 1]) == [a, c, d, d]
    assert DiagnosticIndex.ranges_at(index, [2, 1, 0, 1]) == [b, a, c, d, d]

    unwrapped = resident_entries([head, tail], 2, 2)
    {updated, starts, work} = DiagnosticIndex.apply_splices(index, [{0, 1, 1}], unwrapped)

    assert starts == [0]
    assert work == %{groups_reprojected: 1, suffix_shifts: 0}

    assert DiagnosticIndex.to_ranges(updated) == [
             %DiagnosticRange{a | start_row: 0, start_col: 3, end_row: 0, end_col: 4},
             b,
             %DiagnosticRange{c | start_row: 0, start_col: 2, end_row: 0, end_col: 3},
             %DiagnosticRange{d | start_row: 1, end_row: 1},
             %DiagnosticRange{d | start_row: 1, end_row: 1}
           ]
  end

  test "a diagnostic on line 0 under virtual rows starts on line 0's own row, and is found again from that row" do
    # Two virtual rows above line 0, line 0, a virtual row below it, then line 1: line 0's group is ranks 0 to 3.
    rows = [
      virtual_entry(0, 0, "lens one"),
      virtual_entry(0, 1, "lens two"),
      entry(0, "zero"),
      virtual_entry(0, 2, "under zero"),
      entry(1, "one")
    ]

    index =
      DiagnosticIndex.build(
        [diagnostic(0, 1, 3, :utf8), diagnostic(1, 0, 2, :utf8)],
        resident_entries(rows, 2, 1)
      )

    zero = %DiagnosticRange{start_row: 2, start_col: 1, end_row: 2, end_col: 3, severity: :error}
    one = %DiagnosticRange{start_row: 4, start_col: 0, end_row: 4, end_col: 2, severity: :error}

    assert DiagnosticIndex.to_ranges(index) == [zero, one]
    assert DiagnosticIndex.ranges_at(index, [2]) == [zero]
    assert DiagnosticIndex.ranges_at(index, [4, 2]) == [zero, one]
  end

  test "omits diagnostics with either endpoint outside the resident store" do
    index =
      DiagnosticIndex.build(
        [
          diagnostic(0, 0, 1, :utf8, 2),
          diagnostic(2, 0, 1, :utf8),
          diagnostic(1, 0, 1, :utf8)
        ],
        resident(["zero", "one"])
      )

    assert DiagnosticIndex.to_ranges(index) == [
             %DiagnosticRange{
               start_row: 1,
               start_col: 0,
               end_row: 1,
               end_col: 1,
               severity: :error
             }
           ]

    assert DiagnosticIndex.ranges_at(index, [0]) == []
  end

  describe "a store with a closed fold" do
    # Lines 0 and 1, a closed fold over lines 2 to 5, then line 6.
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

      resident_entries([entry(0, "zero"), entry(1, "one"), header, entry(6, "six")], 7, 1)
    end

    defp open_resident do
      resident(["zero", "one", "fold head", "three", "four", "five", "six"], 2)
    end

    test "a diagnostic on a hidden line is not drawn, and one after the fold lands on its row" do
      index =
        DiagnosticIndex.build(
          [diagnostic(1, 0, 3, :utf8), diagnostic(4, 1, 3, :utf8), diagnostic(6, 0, 3, :utf8)],
          folded_resident()
        )

      assert Enum.map(DiagnosticIndex.to_ranges(index), &{&1.start_row, &1.start_col, &1.end_col}) ==
               [{1, 0, 3}, {3, 0, 3}]
    end

    test "a diagnostic on the fold's first line is drawn on the header" do
      index = DiagnosticIndex.build([diagnostic(2, 0, 4, :utf8)], folded_resident())

      assert [%DiagnosticRange{start_row: 2, start_col: 0, end_row: 2, end_col: 4}] =
               DiagnosticIndex.to_ranges(index)
    end

    test "a range that ends inside the fold is drawn up to the header" do
      index = DiagnosticIndex.build([diagnostic(1, 1, 2, :utf8, 4)], folded_resident())

      assert [%DiagnosticRange{start_row: 1, start_col: 1, end_row: 2, end_col: 0}] =
               DiagnosticIndex.to_ranges(index)
    end

    test "an edit beside the fold keeps a diagnostic on a line the fold hides" do
      # Lines 0 and 1, a fold over lines 2 to 5, line 6. A diagnostic sits on hidden line 4.
      index = DiagnosticIndex.build([diagnostic(4, 1, 3, :utf8)], folded_resident())

      # The fold's first line is rewritten. For rows that is one splice over the whole fold; for lines it is that
      # edit and "lines 3 to 5 are placed again".
      merged = MingaEditor.RenderModel.Window.FoldSplices.merge([{2, 1, 1}], [{2, 5}], [{2, 5}])
      assert merged == [{2, 4, 4}]
      lines = MingaEditor.RenderModel.Window.FoldSplices.line_splices(merged, [{2, 1, 1}])
      assert lines == [{2, 1, 1}, {3, 3, 3}]

      {edited, _ranks, _work} = DiagnosticIndex.apply_splices(index, lines, folded_resident())
      assert DiagnosticIndex.to_ranges(edited) == []

      {opened, _ranks, _work} =
        DiagnosticIndex.apply_splices(edited, [{2, 4, 4}], open_resident())

      assert [%DiagnosticRange{start_row: 4, start_col: 1, end_col: 3}] =
               DiagnosticIndex.to_ranges(opened)
    end

    test "opening the fold draws the diagnostic that was hidden, and closing it hides it again" do
      hidden = DiagnosticIndex.build([diagnostic(4, 1, 3, :utf8)], folded_resident())
      assert DiagnosticIndex.to_ranges(hidden) == []

      {opened, ranks, _work} = DiagnosticIndex.apply_splices(hidden, [{2, 4, 4}], open_resident())
      assert ranks == [4]

      assert [%DiagnosticRange{start_row: 4, start_col: 1, end_row: 4, end_col: 3}] =
               DiagnosticIndex.to_ranges(opened)

      {closed, ranks, _work} =
        DiagnosticIndex.apply_splices(opened, [{2, 4, 4}], folded_resident())

      assert ranks == []
      assert DiagnosticIndex.to_ranges(closed) == []
    end
  end

  test "unrelated dense diagnostics stay retained with constant splice work" do
    lines = Enum.map(0..9_999, &"line #{&1}")
    resident = resident(lines)

    diagnostics =
      Enum.map(1_000..9_999, fn line -> diagnostic(line, 0, 1, :utf8) end)

    index = DiagnosticIndex.build(diagnostics, resident)
    edited = resident(List.replace_at(lines, 5, "edited"), 2)

    {updated, starts, work} = DiagnosticIndex.apply_splices(index, [{5, 1, 1}], edited)

    assert starts == []
    assert work == %{groups_reprojected: 0, suffix_shifts: 0}
    assert Enum.count(DiagnosticIndex.to_ranges(updated)) == 9_000
  end

  test "in-place edits reproject only diagnostic start groups whose endpoint is touched" do
    first = resident(["start", "middle", "a😀b"])
    index = DiagnosticIndex.build([diagnostic(0, 1, 3, :utf16, 2)], first)
    edited = resident(["start", "middle", "aa😀b"], 2)

    {updated, starts, work} = DiagnosticIndex.apply_splices(index, [{2, 1, 1}], edited)

    assert starts == [0]
    assert work == %{groups_reprojected: 1, suffix_shifts: 0}

    assert [%{start_row: 0, end_row: 2, end_col: end_col}] =
             DiagnosticIndex.ranges_at(updated, starts)

    expected = diagnostic(0, 1, 3, :utf16, 2)
    assert {_row, ^end_col} = Diagnostic.end_position(expected, "aa😀b")
  end

  test "structural edits lazily shift suffix diagnostics and adjust multiline crossings" do
    resident = resident(["zero", "one", "two", "three", "four", "five", "six"])

    index =
      DiagnosticIndex.build(
        [
          diagnostic(2, 0, 2, :utf8, 4),
          diagnostic(0, 2, 1, :utf8, 4),
          diagnostic(6, 0, 1, :utf8),
          diagnostic(1, 0, 1, :utf8, 5),
          diagnostic(0, 0, 2, :utf8, 3)
        ],
        resident
      )

    edited = resident(["zero", "one", "two", "new", "five", "six"], 2)
    {updated, starts, work} = DiagnosticIndex.apply_splices(index, [{3, 2, 1}], edited)

    assert starts == [0, 2]
    assert work == %{groups_reprojected: 3, suffix_shifts: 1}

    expected = [
      %DiagnosticRange{start_row: 0, start_col: 2, end_row: 3, end_col: 1, severity: :error},
      %DiagnosticRange{start_row: 0, start_col: 0, end_row: 3, end_col: 2, severity: :error},
      %DiagnosticRange{start_row: 1, start_col: 0, end_row: 4, end_col: 1, severity: :error},
      %DiagnosticRange{start_row: 2, start_col: 0, end_row: 3, end_col: 2, severity: :error},
      %DiagnosticRange{start_row: 5, start_col: 0, end_row: 5, end_col: 1, severity: :error}
    ]

    assert DiagnosticIndex.to_ranges(updated) == expected

    assert DiagnosticIndex.ranges_at(updated, starts) ==
             Enum.filter(expected, &(&1.start_row in [0, 2]))
  end

  test "deleting a diagnostic start removes stale diagnostics" do
    resident = resident(["zero", "one", "two"])
    index = DiagnosticIndex.build([diagnostic(1, 0, 1, :utf8)], resident)
    edited = resident(["zero", "two"], 2)

    {updated, starts, work} =
      DiagnosticIndex.apply_splices(index, [{1, 1, 0}], edited)

    assert starts == []
    assert work.suffix_shifts == 1
    assert DiagnosticIndex.to_ranges(updated) == []
  end

  test "wrap growth reprojects affected endpoints and lazily shifts the untouched suffix" do
    start = entry(0, "head")
    target = entry(1, "abcd")
    suffix = entry(2, "tail")
    base = resident_entries([start, target, suffix], 3, 1)

    diagnostics = [
      diagnostic(0, 1, 3, :utf8, 1),
      diagnostic(1, 2, 4, :utf8),
      diagnostic(2, 0, 1, :utf8)
    ]

    index = DiagnosticIndex.build(diagnostics, base, true)
    [first, continuation] = wrap_ascii(target, 2)
    grown = resident_entries([start, first, continuation, suffix], 3, 2)

    {updated, starts, work} = DiagnosticIndex.apply_splices(index, [{1, 1, 1}], grown)

    assert starts == [0, 2]
    assert work == %{groups_reprojected: 2, suffix_shifts: 0}

    assert [%{end_row: 2, end_col: 1}, %{start_row: 2, start_col: 0, end_col: 2}] =
             DiagnosticIndex.ranges_at(updated, starts)

    assert DiagnosticIndex.to_ranges(updated) ==
             DiagnosticIndex.to_ranges(DiagnosticIndex.build(diagnostics, grown, true))
  end

  defp wrap_ascii(%VisualRow{source_text: text, row: row, source_offset_map: map}, split) do
    first = binary_part(text, 0, split)
    second = binary_part(text, split, byte_size(text) - split)
    first_row = %{row | text: first, content_hash: Row.compute_hash(first, [])}

    second_row = %{
      row
      | row_id: Row.stable_id(:wrap_continuation, row.buf_line + 1, 1),
        row_type: :wrap_continuation,
        visual_index: 1,
        text: second,
        content_hash: Row.compute_hash(second, [])
    }

    [
      VisualRow.new(first_row, SourceOffsetMap.slice(map, 0, split, 0, split), 0, split, 0),
      VisualRow.new(
        second_row,
        SourceOffsetMap.slice(map, split, byte_size(text), split, byte_size(text)),
        split,
        byte_size(text),
        0
      )
    ]
  end

  defp diagnostic(start_line, start_col, end_col, encoding, end_line \\ nil) do
    %Diagnostic{
      range: %{
        start_line: start_line,
        start_col: start_col,
        end_line: end_line || start_line,
        end_col: end_col
      },
      severity: :error,
      message: "diagnostic",
      encoding: encoding
    }
  end

  defp resident(lines, revision \\ 1) do
    entries = Enum.with_index(lines, fn text, line -> entry(line, text) end)
    resident_entries(entries, length(lines), revision)
  end

  defp resident_entries(entries, line_count, revision) do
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

  # A virtual row in line `line`'s store group: it stands for no line.
  defp virtual_entry(line, slot, text) do
    entry = entry(line, text)

    row = %Row{
      entry.row
      | row_id: Row.stable_decoration_id(:virtual_line, line, slot),
        row_type: :virtual_line
    }

    %VisualRow{entry | row: row}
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
