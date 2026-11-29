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
end
