defmodule MingaEditor.RenderModel.Window.RowLayoutTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Core.Decorations
  alias Minga.Core.Decorations.VirtualText
  alias Minga.Core.Face
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.DisplayMap
  alias MingaEditor.FoldMap
  alias MingaEditor.RenderModel.Window.RowLayout

  defp fold_map(ranges) do
    Enum.reduce(ranges, FoldMap.new(), fn {first, last}, map ->
      FoldMap.fold(map, FoldRange.new!(first, last))
    end)
  end

  # Specs: `{:above | :below, line, text}` adds a virtual line, `{:fold, first, last}` a closed decoration fold.
  defp decorations(specs) do
    Enum.reduce(specs, Decorations.new(), fn
      {:fold, first, last}, decs ->
        {_id, decs} = Decorations.add_fold_region(decs, first, last, closed: true)
        decs

      {placement, line, text}, decs ->
        {_id, decs} =
          Decorations.add_virtual_text(decs, {line, 0},
            segments: [{text, Face.new()}],
            placement: placement
          )

        decs
    end)
  end

  defp layout(total, folds, specs \\ []),
    do: RowLayout.new(fold_map(folds), decorations(specs), total)

  defp fold_layout(ranges), do: layout(1_000, ranges)

  defp texts(virtual_texts),
    do: for(%VirtualText{segments: [{text, _}]} <- virtual_texts, do: text)

  # Checks every rank against the expected rows, and every visible line's ranks against where its rows are.
  defp assert_rows(layout, expected) do
    assert RowLayout.total_rows(layout) == length(expected)
    assert RowLayout.row_at(layout, length(expected)) == nil

    for {row, rank} <- Enum.with_index(expected) do
      assert RowLayout.row_at(layout, rank) == row, "rank #{rank}"
    end

    for {{line, :source_head}, rank} <- Enum.with_index(expected) do
      above = Enum.count(expected, &match?({^line, {:above, _}}, &1))
      assert RowLayout.line_rank(layout, line) == rank, "line_rank #{line}"
      assert RowLayout.group_start(layout, line) == rank - above, "group_start #{line}"
    end
  end

  describe "folds only" do
    test "a window with no closed fold shows every line" do
      assert RowLayout.uniform?(RowLayout.none())
      assert RowLayout.uniform?(fold_layout([]))
      assert RowLayout.role(fold_layout([]), 7) == :line
      assert RowLayout.folds(fold_layout([])) == []

      layout = layout(4, [])
      assert RowLayout.uniform?(layout)
      assert_rows(layout, for(line <- 0..3, do: {line, :source_head}))
      assert RowLayout.group(layout, 2) == {[], :line, []}
    end

    test "a closed fold shows its first line as a header and hides the rest" do
      layout = fold_layout([{10, 30}, {2, 4}, {40, 41}])

      refute RowLayout.uniform?(layout)
      assert RowLayout.folds(layout) == [{2, 4}, {10, 30}, {40, 41}]

      for {line, role} <- [
            {0, :line},
            {2, {:header, 2}},
            {3, :hidden},
            {4, :hidden},
            {5, :line},
            {10, {:header, 20}},
            {30, :hidden},
            {31, :line},
            {40, {:header, 1}},
            {41, :hidden},
            {42, :line}
          ] do
        assert RowLayout.role(layout, line) == role, "line #{line}"
      end
    end

    test "a fold inside a closed fold is hidden with it" do
      layout = fold_layout([{10, 30}, {12, 15}])

      assert RowLayout.folds(layout) == [{10, 30}]
      assert RowLayout.role(layout, 12) == :hidden
    end

    test "rows and ranks for folds in the middle, at line 0, at the end, and side by side" do
      for {total, folds, lines} <- [
            {7, [{2, 4}], [0, 1, 2, 5, 6]},
            {6, [{0, 3}], [0, 4, 5]},
            {6, [{3, 5}], [0, 1, 2, 3]},
            {8, [{1, 3}, {4, 6}], [0, 1, 4, 7]}
          ] do
        layout = layout(total, folds)
        assert_rows(layout, for(line <- lines, do: {line, :source_head}))
      end
    end

    test "a hidden line has no group and ranks with its fold's header" do
      layout = layout(7, [{2, 4}])

      assert RowLayout.group(layout, 3) == :hidden
      assert RowLayout.group(layout, 2) == {[], {:header, 2}, []}
      assert RowLayout.line_rank(layout, 3) == 2
      assert RowLayout.line_rank(layout, 4) == 2
      assert RowLayout.group_start(layout, 4) == 2
    end

    test "with no virtual lines, ranks are visible lines and the total is the visible line count" do
      folds = [{2, 4}, {10, 30}, {40, 41}]
      map = fold_map(folds)
      layout = layout(60, folds)

      assert RowLayout.total_rows(layout) == FoldMap.visible_line_count(map, 60)

      for line <- 0..59 do
        assert RowLayout.line_rank(layout, line) == FoldMap.buffer_to_visible(map, line)
      end
    end

    property "a window's own folds lay out exactly as its fold map says" do
      check all(
              total <- integer(1..80),
              ranges <- list_of(tuple({integer(0..79), integer(1..12)}), max_length: 10),
              max_runs: 300
            ) do
        map =
          Enum.reduce(ranges, FoldMap.new(), fn {first, length}, map ->
            FoldMap.fold(map, FoldRange.new!(first, first + length))
          end)

        # The builder's layout: the window's folds and no decoration, with folds that may run past the last line.
        layout = RowLayout.new(map, Decorations.new(), total)

        # The layout hides only lines the document has: a fold's last line is clamped to the document's, and a fold
        # left with no hidden line is dropped. On every line the document has, it agrees with the fold map.
        expected_folds =
          for %FoldRange{start_line: first, end_line: last} <- FoldMap.visible_folds(map),
              last = min(last, total - 1),
              first < last,
              do: {first, last}

        assert RowLayout.folds(layout) == Enum.sort(expected_folds)
        assert RowLayout.uniform?(layout) == (expected_folds == [])

        hidden = Enum.sum(for {first, last} <- expected_folds, do: last - first)
        assert RowLayout.total_rows(layout) == total - hidden

        if Enum.all?(FoldMap.visible_folds(map), &(&1.end_line < total)) do
          assert RowLayout.total_rows(layout) == FoldMap.visible_line_count(map, total)
        end

        for line <- 0..(total - 1) do
          role = RowLayout.role(layout, line)
          assert role == :hidden == FoldMap.folded?(map, line), "line #{line}"
          assert match?({:header, _}, role) == line in Enum.map(expected_folds, &elem(&1, 0))
          assert RowLayout.line_rank(layout, line) == FoldMap.buffer_to_visible(map, line)
        end
      end
    end
  end

  describe "virtual lines" do
    test "inline and end-of-line virtual text adds no row, so the layout is uniform" do
      layout = layout(4, [], [{:inline, 0, "hint"}, {:eol, 1, "type"}, {:inline, 3, "hint"}])

      assert RowLayout.uniform?(layout)
      assert RowLayout.total_rows(layout) == 4
      assert RowLayout.group(layout, 0) == {[], :line, []}
      assert_rows(layout, for(line <- 0..3, do: {line, :source_head}))
    end

    test "rows above line 0 come before line 0's row" do
      layout = layout(3, [], [{:above, 0, "a"}, {:above, 0, "b"}])

      refute RowLayout.uniform?(layout)

      assert_rows(layout, [
        {0, {:above, 0}},
        {0, {:above, 1}},
        {0, :source_head},
        {1, :source_head},
        {2, :source_head}
      ])

      assert {above, :line, []} = RowLayout.group(layout, 0)

      # Display order is the decorations' own: at equal column and priority, the latest added comes first.
      assert texts(above) == ["b", "a"]
      assert RowLayout.group(layout, 1) == {[], :line, []}
    end

    test "rows below the last line end the document" do
      layout = layout(3, [], [{:below, 2, "x"}, {:below, 2, "y"}])

      assert_rows(layout, [
        {0, :source_head},
        {1, :source_head},
        {2, :source_head},
        {2, {:below, 0}},
        {2, {:below, 1}}
      ])
    end

    test "rows above the first line after a closed fold follow the fold's header" do
      layout = layout(6, [{1, 3}], [{:above, 4, "a"}])

      assert_rows(layout, [
        {0, :source_head},
        {1, :source_head},
        {4, {:above, 0}},
        {4, :source_head},
        {5, :source_head}
      ])
    end

    test "a fold's header keeps its own rows above and below" do
      layout = layout(5, [{1, 3}], [{:above, 1, "a"}, {:below, 1, "b"}])

      assert_rows(layout, [
        {0, :source_head},
        {1, {:above, 0}},
        {1, :source_head},
        {1, {:below, 0}},
        {4, :source_head}
      ])

      assert {[_], {:header, 2}, [_]} = RowLayout.group(layout, 1)
      assert RowLayout.line_rank(layout, 2) == 2
      assert RowLayout.group_start(layout, 2) == 1
    end

    test "a virtual line on a line a closed fold hides has no row" do
      layout = layout(5, [{1, 3}], [{:above, 2, "a"}, {:below, 3, "b"}])

      assert_rows(layout, [{0, :source_head}, {1, :source_head}, {4, :source_head}])
      assert RowLayout.uniform?(layout) == false
      assert RowLayout.group(layout, 2) == :hidden
    end

    test "a virtual line anchored past the last line has no row" do
      layout = layout(2, [], [{:above, 2, "a"}, {:below, 5, "b"}])

      assert_rows(layout, [{0, :source_head}, {1, :source_head}])
    end

    test "inline and end-of-line virtual text adds no row" do
      decs = decorations([])

      {_id, decs} =
        Decorations.add_virtual_text(decs, {1, 0},
          segments: [{"i", Face.new()}],
          placement: :inline
        )

      {_id, decs} =
        Decorations.add_virtual_text(decs, {1, 0}, segments: [{"e", Face.new()}], placement: :eol)

      layout = RowLayout.new(FoldMap.new(), decs, 3)

      assert RowLayout.uniform?(layout)
      assert_rows(layout, for(line <- 0..2, do: {line, :source_head}))
    end
  end

  describe "decoration folds" do
    test "a decoration fold that starts inside a window fold and extends past it is dropped" do
      layout = layout(10, [{2, 4}], [{:fold, 3, 8}])

      assert RowLayout.folds(layout) == [{2, 4}]
      assert RowLayout.role(layout, 6) == :line
      assert_rows(layout, for(line <- [0, 1, 2, 5, 6, 7, 8, 9], do: {line, :source_head}))
    end

    test "a window fold that starts inside a decoration fold and extends past it widens it" do
      layout = layout(9, [{2, 6}], [{:fold, 1, 3}])

      assert RowLayout.folds(layout) == [{1, 6}]
      assert RowLayout.role(layout, 1) == {:header, 5}
      assert_rows(layout, for(line <- [0, 1, 7, 8], do: {line, :source_head}))
    end
  end

  describe "a header's closing line" do
    test "closing_lines/2 names the last line of each window fold a header line starts, and no decoration fold's" do
      layout = layout(20, [{2, 6}, {15, 25}], [{:fold, 8, 10}])

      assert RowLayout.closing_lines(layout, [2, 3, 8, 15, 0]) == %{2 => 6, 15 => 19}
      assert RowLayout.closing_lines(layout(5, []), [0, 1]) == %{}
    end

    # Splices: `{base_start, delete_count, insert_count}`, addressed before the frame's edits.
    test "closer_header_lines/3 names a header whose closing line is replaced, or becomes another line, while it stays" do
      layout = layout(20, [{2, 6}, {10, 12}], [{:fold, 14, 16}])

      assert RowLayout.closer_header_lines(layout, [], []) == []

      # The closing line edited or restyled: its header follows. A decoration fold's header shows no line.
      assert RowLayout.closer_header_lines(layout, [{6, 1, 1}, {16, 1, 1}], [{6, 1, 1}]) == [2]
      assert RowLayout.closer_header_lines(layout, [{12, 1, 1}], []) == [10]

      # An edit inside the fold that leaves its last line alone, and one that replaces the header itself.
      assert RowLayout.closer_header_lines(layout, [{4, 1, 1}, {10, 1, 1}], [
               {4, 1, 1},
               {10, 1, 1}
             ]) == []

      # An edit inside a fold whose range stayed: line 6 is now the old line 7, so the header shows another line.
      assert RowLayout.closer_header_lines(layout, [{3, 2, 1}], [{3, 2, 1}]) == [2]
    end
  end

  test "a layout cannot be built for decorations that hold a block decoration" do
    {_id, decs} =
      Decorations.add_block_decoration(Decorations.new(), 1,
        placement: :above,
        render: fn _width -> [{"block", Face.new()}] end
      )

    assert_raise ArgumentError, fn -> RowLayout.new(FoldMap.new(), decs, 3) end
  end

  describe "signature/2" do
    @lines [{:above, 0, "lens"}, {:below, 2, "hint"}, {:above, 2, "doc"}]

    test "two decorations with the same virtual lines give the same signatures, whatever their ids" do
      first = layout(4, [{2, 3}], @lines)
      second = layout(4, [{2, 3}], @lines)

      refute RowLayout.group(first, 0) == RowLayout.group(second, 0)

      for line <- 0..3 do
        assert RowLayout.signature(first, line) == RowLayout.signature(second, line)
      end

      assert RowLayout.signature(first, 3) == :hidden
      assert {[_], {:header, 1}, [_]} = RowLayout.signature(first, 2)
    end

    test "changing a virtual line's text changes only its line's signature" do
      before = layout(4, [], @lines)
      changed = layout(4, [], [{:above, 0, "lens!"}, {:below, 2, "hint"}, {:above, 2, "doc"}])

      refute RowLayout.signature(before, 0) == RowLayout.signature(changed, 0)

      for line <- 1..3 do
        assert RowLayout.signature(before, line) == RowLayout.signature(changed, line)
      end
    end
  end

  describe "property: ranks match DisplayMap" do
    defp layout_case do
      gen all(
            total <- integer(1..60),
            window_folds <- list_of(fold_gen(total), max_length: 6),
            decoration_folds <- list_of(fold_gen(total), max_length: 4),
            virtual_lines <- list_of(virtual_line_gen(total), max_length: 14)
          ) do
        specs = Enum.map(decoration_folds, fn {first, last} -> {:fold, first, last} end)
        {total, window_folds, specs, virtual_lines}
      end
    end

    defp fold_gen(total) do
      # A fold may end past the last line or start past it: a range can be older than the edit that shortened
      # the document. A fold that cannot hide a line is skipped when it is added.
      gen all(first <- integer(0..(total + 1)), length <- integer(0..8)) do
        {first, first + length}
      end
    end

    defp virtual_line_gen(total) do
      gen all(
            line <- integer(0..(total + 1)),
            col <- integer(0..3),
            priority <- integer(-1..1),
            placement <- member_of([:above, :above, :below, :below, :eol, :inline])
          ) do
        {line, col, priority, placement}
      end
    end

    defp add_virtual_lines(decs, virtual_lines) do
      Enum.reduce(virtual_lines, decs, fn {line, col, priority, placement}, decs ->
        {_id, decs} =
          Decorations.add_virtual_text(decs, {line, col},
            segments: [{"#{line}:#{col}", Face.new()}],
            placement: placement,
            priority: priority
          )

        decs
      end)
    end

    # Each DisplayMap entry with where it sits in its line's group.
    defp oracle_rows(entries) do
      {rows, _state} =
        Enum.map_reduce(entries, nil, fn
          {line, {:virtual_line, %VirtualText{placement: placement}}}, {line, placement, k} ->
            {{line, {placement, k + 1}}, {line, placement, k + 1}}

          {line, {:virtual_line, %VirtualText{placement: placement}}}, _state ->
            {{line, {placement, 0}}, {line, placement, 0}}

          {line, _source}, _state ->
            {{line, :source_head}, nil}
        end)

      rows
    end

    property "every rank, group and total agrees with DisplayMap.compute/6" do
      check all({total, window_folds, specs, virtual_lines} <- layout_case(), max_runs: 300) do
        fold_map = fold_map_ignoring_conflicts(window_folds)
        decs = specs |> decorations() |> add_virtual_lines(virtual_lines)
        layout = RowLayout.new(fold_map, decs, total)

        case DisplayMap.compute(fold_map, decs, 0, total + length(virtual_lines) + 1, total) do
          nil ->
            assert RowLayout.uniform?(layout)
            assert_rows(layout, for(line <- 0..(total - 1), do: {line, :source_head}))

          map ->
            entries = DisplayMap.to_visible_line_map(map)
            rows = oracle_rows(entries)
            assert_rows(layout, rows)
            assert_groups(layout, entries, total)
        end
      end
    end

    defp fold_map_ignoring_conflicts(ranges) do
      Enum.reduce(ranges, FoldMap.new(), fn {first, last}, map ->
        if last > first, do: FoldMap.fold(map, FoldRange.new!(first, last)), else: map
      end)
    end

    # Every line DisplayMap shows has its role and virtual lines; every other line is hidden and ranks with the header
    # shown before it.
    defp assert_groups(layout, entries, total) do
      by_line = Enum.group_by(entries, &elem(&1, 0), &elem(&1, 1))

      Enum.reduce(0..(total - 1), nil, fn line, header ->
        assert_group(layout, line, Map.fetch(by_line, line), {header, total})
      end)
    end

    # Returns the line whose row shows `line`: the line itself, or the header that hides it.
    defp assert_group(layout, line, :error, {header, _total}) do
      assert RowLayout.role(layout, line) == :hidden
      assert RowLayout.group(layout, line) == :hidden
      assert RowLayout.line_rank(layout, line) == RowLayout.line_rank(layout, header)
      assert RowLayout.group_start(layout, line) == RowLayout.group_start(layout, header)
      header
    end

    defp assert_group(layout, line, {:ok, kinds}, {_header, total}) do
      {source, virtual} = Enum.split_with(kinds, &(not match?({:virtual_line, _}, &1)))
      above = for {:virtual_line, %VirtualText{placement: :above} = vt} <- virtual, do: vt
      below = for {:virtual_line, %VirtualText{placement: :below} = vt} <- virtual, do: vt
      assert RowLayout.group(layout, line) == {above, role(line, source, total), below}
      line
    end

    # DisplayMap counts a header's hidden lines from the fold's own range, which can run past the last line. The
    # layout counts only the lines the document has, and a fold that hides none of them shows the line's own row. Both
    # draw one row there, so the ranks above agree either way.
    defp role(_line, [:normal], _total), do: :line
    defp role(line, [{:fold_start, hidden}], total), do: header_role(line, line + hidden, total)

    defp role(line, [{:decoration_fold, fold}], total),
      do: header_role(line, fold.end_line, total)

    defp header_role(line, last, total) do
      case min(last, total - 1) - line do
        0 -> :line
        hidden -> {:header, hidden}
      end
    end
  end

  describe "store indices" do
    # Lines 0 to 11. A window fold over lines 0 to 2 starts on the first line; folds over 4 to 5 and 6 to 7 sit next
    # to each other; a decoration fold over 9 to 11 ends on the last line. Line 0 has a row above and below it, line 1
    # (hidden) has rows above and below it, line 3 and line 8 have a row above them, and line 4's header a row below.
    defp store_case do
      layout(12, [{0, 2}, {4, 5}, {6, 7}], [
        {:fold, 9, 11},
        {:above, 0, "lens"},
        {:below, 0, "under zero"},
        {:above, 1, "hidden above"},
        {:below, 1, "hidden below"},
        {:above, 3, "after the first fold"},
        {:below, 4, "under a header"},
        {:above, 8, "between folds"}
      ])
    end

    test "a store holds every line's rows, and the hidden ranges name the rows the folds hide" do
      layout = store_case()

      # Store: 0 lens, 1 line 0 (header), 2 under zero, 3 hidden above, 4 line 1, 5 hidden below, 6 line 2,
      # 7 after the first fold, 8 line 3, 9 line 4 (header), 10 under a header, 11 line 5, 12 line 6 (header),
      # 13 line 7, 14 between folds, 15 line 8, 16 line 9 (header), 17 line 10, 18 line 11.
      assert RowLayout.store_rows(layout) == 19
      assert RowLayout.hidden_ranges(layout) == [{3, 4}, {11, 1}, {13, 1}, {17, 2}]
      assert RowLayout.total_rows(layout) == 19 - 8

      assert RowLayout.store_line_index(layout, 0) == 1
      assert RowLayout.store_line_index(layout, 1) == 4
      assert RowLayout.store_group_start(layout, 1) == 3
      assert RowLayout.store_line_index(layout, 3) == 8
      assert RowLayout.store_group_start(layout, 3) == 7
      assert RowLayout.store_line_index(layout, 11) == 18

      # Visible ranks: 0 lens, 1 header, 2 under zero, 3 after the first fold, 4 line 3, 5 header 4, 6 under it,
      # 7 header 6, 8 between folds, 9 line 8, 10 header 9.
      assert Enum.map(0..10, &RowLayout.store_index(layout, &1)) ==
               [0, 1, 2, 7, 8, 9, 10, 12, 14, 15, 16]

      assert Enum.map([0, 1, 2, 7, 8, 9, 10, 12, 14, 15, 16], &RowLayout.visible_rank(layout, &1)) ==
               Enum.to_list(0..10)

      assert RowLayout.store_runs(layout, 0, 100) ==
               [{0, 3}, {7, 4}, {12, 1}, {14, 3}]

      assert RowLayout.store_runs(layout, 4, 4) == [{8, 3}, {12, 1}]
      assert RowLayout.store_runs(layout, 11, 3) == []
    end

    test "every line's store wire group, hidden or not, builds the whole store in order" do
      layout = store_case()

      assert {["lens"], {:window_fold, 2}, ["under zero"], {1, ["hidden above"]}} =
               wire_texts(RowLayout.store_wire_group(layout, 0))

      # A hidden line has its own row, and the rows above the line after the fold are in its group.
      assert {[], :line, [], {3, ["after the first fold"]}} =
               wire_texts(RowLayout.store_wire_group(layout, 2))

      assert {[], {:decoration_fold, 2}, [], {10, []}} =
               wire_texts(RowLayout.store_wire_group(layout, 9))

      assert {[], :line, [], nil} = wire_texts(RowLayout.store_wire_group(layout, 11))

      rows =
        Enum.flat_map(0..11, fn line ->
          {leading, _head, below, next} = wire_texts(RowLayout.store_wire_group(layout, line))
          next_above = if next, do: elem(next, 1), else: []
          leading ++ [line] ++ below ++ next_above
        end)

      assert length(rows) == RowLayout.store_rows(layout)

      for line <- 0..11 do
        assert Enum.find_index(rows, &(&1 == line)) == RowLayout.store_line_index(layout, line)
      end
    end

    defp wire_texts({leading, head, below, next}) do
      next = with {line, above} <- next, do: {line, texts(above)}
      {texts(leading), head, texts(below), next}
    end

    test "closing or opening a fold changes only its first line's store group" do
      open = layout(10_000, [])
      closed = layout(10_000, [{1, 9_998}])

      assert RowLayout.store_rows(closed) == 10_000
      assert RowLayout.hidden_ranges(closed) == [{2, 9_997}]
      assert RowLayout.store_changed_lines(open, closed, []) == [1]
      assert RowLayout.store_changed_lines(closed, open, []) == [1]

      # A fold that grows by one line changes its header's count; a fold an edit above only moved changes nothing.
      grown = layout(10_001, [{1, 9_999}])
      assert RowLayout.store_changed_lines(closed, grown, [{5_000, 1, 2}]) == [1]
      moved = layout(10_001, [{2, 9_999}])
      assert RowLayout.store_changed_lines(closed, moved, [{0, 1, 2}]) == []
    end

    test "a virtual line on a hidden line is a change of that line's group" do
      without = layout(10, [{2, 6}])
      with_one = layout(10, [{2, 6}], [{:below, 4, "hidden"}, {:above, 5, "hidden above"}])

      assert RowLayout.total_rows(with_one) == RowLayout.total_rows(without)
      assert RowLayout.store_rows(with_one) == 12
      assert RowLayout.hidden_ranges(with_one) == [{3, 6}]
      assert RowLayout.store_changed_lines(without, with_one, []) == [4]
    end
  end

  describe "property: store indices match a store built line by line" do
    property "store indices, hidden ranges and visible ranks agree with every line's rows and DisplayMap" do
      check all({total, window_folds, specs, virtual_lines} <- layout_case(), max_runs: 300) do
        fold_map = fold_map_ignoring_conflicts(window_folds)
        decs = specs |> decorations() |> add_virtual_lines(virtual_lines)
        layout = RowLayout.new(fold_map, decs, total)
        shown = shown_lines(fold_map, decs, total)
        store = brute_store(decs, total)

        assert RowLayout.store_rows(layout) == length(store)

        for line <- 0..(total - 1) do
          assert RowLayout.store_line_index(layout, line) ==
                   Enum.find_index(store, &(&1 == {line, :head}))

          assert RowLayout.store_group_start(layout, line) ==
                   Enum.find_index(store, &(elem(&1, 0) == line))
        end

        # A row is hidden exactly when DisplayMap does not show its line.
        hidden? = Enum.map(store, fn {line, _kind} -> not MapSet.member?(shown, line) end)
        assert RowLayout.hidden_ranges(layout) == runs(hidden?)

        visible = for {false, index} <- Enum.with_index(hidden?), do: index
        assert RowLayout.total_rows(layout) == length(visible)

        for {index, rank} <- Enum.with_index(visible) do
          assert RowLayout.store_index(layout, rank) == index
          assert RowLayout.visible_rank(layout, index) == rank
        end

        for start <- 0..max(length(visible) - 1, 0)//3, count <- [1, 5, 40] do
          assert layout |> RowLayout.store_runs(start, count) |> Enum.flat_map(&run_indices/1) ==
                   Enum.slice(visible, start, count)
        end
      end
    end

    # Every line's rows in fold-free order: the virtual lines above it, its own row, the virtual lines below it.
    defp brute_store(decs, total) do
      cached = Decorations.build_vt_line_cache(decs)

      for line <- 0..(total - 1),
          {above, below} = Decorations.virtual_lines_for_line(cached, line),
          row <-
            List.duplicate({line, :above}, length(above)) ++
              [{line, :head}] ++ List.duplicate({line, :below}, length(below)),
          do: row
    end

    defp shown_lines(fold_map, decs, total) do
      case DisplayMap.compute(fold_map, decs, 0, 100_000, total) do
        nil -> MapSet.new(0..(total - 1))
        map -> map |> DisplayMap.to_visible_line_map() |> MapSet.new(&elem(&1, 0))
      end
    end

    defp runs(flags) do
      flags
      |> Enum.with_index()
      |> Enum.chunk_by(&elem(&1, 0))
      |> Enum.flat_map(fn
        [{true, start} | _] = run -> [{start, length(run)}]
        _visible -> []
      end)
    end

    defp run_indices({start, count}), do: Enum.to_list(start..(start + count - 1))
  end
end
