defmodule MingaEditor.VirtualRowResidenceTest do
  @moduledoc """
  A window with virtual lines is held in full by the frontend, as a folded one is (#4388).

  These tests drive the real editor with keys and wheel batches and read the screen the headless frontend draws from
  its resident rows. Virtual lines make rows and lines differ, so they cover where the editor's top, its cursor and
  the frontend's anchor meet.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias Minga.Test.HeadlessPort
  alias MingaEditor.Layout
  alias MingaEditor.Mouse.HitTest
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.State.Windows

  @lines 60

  # An unwrapped buffer of `lines` lines with virtual lines `{placement, line, text}` and closed decoration folds
  # `{:fold, first, last}`. The keys after them give the pane the frames that make it resident.
  defp start_decorated(specs, lines \\ @lines) do
    ctx = start_editor(Enum.map_join(0..(lines - 1), "\n", &"line #{&1}"), height: 24)
    buffer = editor_state(ctx).workspace.buffers.active
    BufferProcess.set_option(buffer, :wrap, false)

    Enum.each(specs, &decorate(buffer, &1))
    send_keys_sync(ctx, "lhlh")
    ctx
  end

  defp decorate(buffer, {:fold, first, last}) do
    :ok =
      BufferProcess.batch_decorations(buffer, fn decs ->
        {_id, decs} = Decorations.add_fold_region(decs, first, last, closed: true)
        decs
      end)
  end

  defp decorate(buffer, {placement, line, text}) do
    BufferProcess.add_virtual_text(buffer, {line, 0},
      segments: [{text, Face.new()}],
      placement: placement
    )
  end

  defp frontend_window(ctx) do
    id = Windows.active_struct(editor_state(ctx).workspace.windows).id
    HeadlessPort.window(ctx.port, id)
  end

  # Row 0 is the tab bar; the pane's rows follow it.
  defp screen_rows(ctx), do: Enum.map(0..23, &screen_row(ctx, &1))

  defp cursor_text(ctx) do
    {row, _col} = screen_cursor(ctx)
    screen_row(ctx, row)
  end

  # A wheel batch as a frontend sends it, then the frame drawn after it.
  defp wheel(ctx, rows) do
    id = Windows.active_struct(editor_state(ctx).workspace.windows).id
    direction = if rows >= 0, do: :down, else: :up
    send(ctx.editor, {:minga_input, {:scroll_batch, id, rows, direction}})
    redraw(ctx)
  end

  # A frame that changes nothing, after every message sent before it.
  defp redraw(ctx) do
    _ = editor_state(ctx)
    ref = HeadlessPort.prepare_await(ctx.port)
    :ok = MingaEditor.render(ctx.editor)
    _ = editor_state(ctx)
    {:ok, _snapshot} = HeadlessPort.collect_frame(ref, 5_000)
    Process.delete({:last_frame_snapshot, ctx.port})
    ctx
  end

  # Decorations are drawn newest first among those on one line with the same column and priority, so "lens two",
  # added after "lens one", is drawn above it.
  @lenses [
    {:above, 0, "lens one"},
    {:above, 0, "lens two"},
    {:below, 0, "under the first"},
    {:above, 20, "run test"},
    {:below, 30, "3 references"},
    {:below, 59, "under the last"}
  ]

  # The gutter shows a line number only on a row that stands for a line.
  defp strip_number(row), do: row |> String.trim() |> String.replace(~r/^\d+\s+/, "")

  # The text of every row the frontend holds, in order, from the rows it was sent.
  defp held_texts(ctx), do: Enum.map(frontend_window(ctx).rows, & &1.text)

  test "the frontend holds every row of a window with virtual lines, and the first rows are the lenses above line 0" do
    ctx = start_decorated(@lenses)
    window = frontend_window(ctx)

    assert window.sequential_rows
    assert length(window.rows) == @lines + length(@lenses)
    assert Enum.sum_by(window.rows, & &1.source_lines) == @lines

    assert ctx |> screen_rows() |> Enum.slice(1, 5) |> Enum.map(&strip_number/1) ==
             ["lens two", "lens one", "line 0", "under the first", "line 1"]

    assert Enum.take(held_texts(ctx), -2) == ["line 59", "under the last"]
  end

  test "j, k, gg and G put the cursor on the row that shows its line" do
    ctx = start_decorated(@lenses)

    for {keys, line} <- [
          {"19j", 19},
          {"j", 20},
          {"k", 19},
          {"11j", 30},
          {"j", 31},
          {"gg", 0}
        ] do
      send_keys_sync(ctx, keys)
      assert elem(buffer_cursor(ctx), 0) == line, "after #{keys}"
      assert cursor_text(ctx) =~ ~r/line #{line}\b/, "after #{keys}: #{inspect(cursor_text(ctx))}"
    end

    # At the top of the file the lenses above line 0 are on screen above the cursor.
    assert ctx |> screen_row(1) |> strip_number() == "lens two"
    assert screen_cursor(ctx) |> elem(0) == 3

    # At the end of the file the cursor is on the last line's row, the row below it is the store's last row, and the
    # top is the last page of rows. This frontend hides the pane's bottom rows behind its status bar, so the store
    # and the cursor's rank are read instead of the screen.
    send_keys_sync(ctx, "G")
    assert elem(buffer_cursor(ctx), 0) == 59
    window = frontend_window(ctx)
    total = length(window.rows)
    assert {cursor_rank, _col} = window.resident_semantics.cursor
    assert cursor_rank == total - 2
    assert Enum.at(held_texts(ctx), total - 2) == "line 59"

    assert ctx |> screen_row(1) |> strip_number() ==
             Enum.at(held_texts(ctx), total - window.geometry.viewport.rows)
  end

  test "the row above a line is drawn between it and the line before it as the cursor moves across them" do
    ctx = start_decorated(@lenses)

    send_keys_sync(ctx, "19j")
    {row, _col} = screen_cursor(ctx)
    assert screen_row(ctx, row) =~ "line 19"
    assert strip_number(screen_row(ctx, row + 1)) == "run test"
    assert screen_row(ctx, row + 2) =~ "line 20"

    send_keys_sync(ctx, "j")
    {row, _col} = screen_cursor(ctx)
    assert screen_row(ctx, row) =~ "line 20"
    assert strip_number(screen_row(ctx, row - 1)) == "run test"
  end

  test "a wheel scroll through virtual rows moves the top one row per unit" do
    ctx = start_decorated(@lenses)
    top = fn -> ctx |> screen_row(1) |> strip_number() end
    assert top.() == "lens two"

    for expected <- ["lens one", "line 0", "under the first", "line 1"] do
      wheel(ctx, 1)
      assert top.() == expected
    end

    # Back up through the same rows.
    for expected <- ["under the first", "line 0", "lens one", "lens two"] do
      wheel(ctx, -1)
      assert top.() == expected
    end

    # Line 19 is the 23rd row. Scrolling on shows the lens above line 20, then line 20, one row each.
    wheel(ctx, 22)
    assert top.() == "line 19"
    wheel(ctx, 1)
    assert top.() == "run test"
    wheel(ctx, 1)
    assert top.() == "line 20"
  end

  test "a wheel scroll stops where the last row, below the last line, is at the top" do
    ctx = start_decorated(@lenses)
    wheel(ctx, 5_000)

    total = length(frontend_window(ctx).rows)

    assert ctx |> screen_row(1) |> strip_number() == Enum.at(held_texts(ctx), total - 1)

    # Another batch does not move it.
    before = screen_rows(ctx)
    wheel(ctx, 10)
    assert screen_rows(ctx) == before
  end

  test "the top stays on a lens row through frames that move nothing" do
    ctx = start_decorated(@lenses)
    wheel(ctx, 23)
    before = screen_rows(ctx)
    assert ctx |> screen_row(1) |> strip_number() == "run test"

    # A key that moves the cursor brings it back into view; frames that move nothing keep the top where it is.
    for _frame <- 1..3, do: redraw(ctx)
    assert screen_rows(ctx) == before
  end

  describe "a fold change above the view" do
    defp start_below_folds do
      specs = [{:above, 100, "lens 100"}, {:below, 110, "under 110"}, {:above, 125, "lens 125"}]
      ctx = start_editor(Enum.map_join(0..199, "\n", &"line #{&1}"), height: 24)
      buffer = editor_state(ctx).workspace.buffers.active
      BufferProcess.set_option(buffer, :wrap, false)

      for {placement, line, text} <- specs do
        BufferProcess.add_virtual_text(buffer, {line, 0},
          segments: [{text, Face.new()}],
          placement: placement
        )
      end

      Minga.Test.HighlightFixture.deliver_folds(buffer, [{10, 30}, {50, 70}])
      send_keys_sync(ctx, "121Gzzlh")
      ctx
    end

    test "closing and opening every fold keeps the same rows on screen" do
      ctx = start_below_folds()
      before = screen_rows(ctx)
      assert Enum.any?(before, &(&1 =~ "lens 125"))

      send_keys_sync(ctx, "zM")
      assert frontend_window(ctx).sequential_rows
      # The store keeps the rows the folds hide.
      assert length(frontend_window(ctx).rows) == 200 + 3
      assert screen_rows(ctx) == before

      send_keys_sync(ctx, "zR")
      assert length(frontend_window(ctx).rows) == 200 + 3
      assert screen_rows(ctx) == before
    end
  end

  test "a block decoration makes the window windowed, and removing it makes it resident again" do
    ctx = start_decorated(@lenses)
    assert frontend_window(ctx).sequential_rows
    buffer = editor_state(ctx).workspace.buffers.active

    block =
      BufferProcess.add_block_decoration(buffer, 3,
        placement: :below,
        render: fn _width -> [{"block row", Face.new()}] end
      )

    send_keys_sync(ctx, "lh")
    refute frontend_window(ctx).sequential_rows
    assert Enum.any?(screen_rows(ctx), &(&1 =~ "block row"))

    :ok = BufferProcess.remove_block_decoration(buffer, block)
    send_keys_sync(ctx, "lhlh")
    assert frontend_window(ctx).sequential_rows
    assert length(frontend_window(ctx).rows) == @lines + length(@lenses)
    refute Enum.any?(screen_rows(ctx), &(&1 =~ "block row"))
  end

  describe "a closed decoration fold that runs past the last line" do
    defp held_lines(ctx), do: Enum.sum_by(frontend_window(ctx).rows, & &1.source_lines)

    test "an edit that leaves the fold past the end keeps every later frame drawing" do
      ctx = start_decorated([{:fold, 8, 9}], 10)
      buffer = active_buffer(ctx)
      # The store keeps the row of the line the fold hides.
      assert length(frontend_window(ctx).rows) == 10

      # Deleting line 7 leaves the fold on lines 8 and 9 of a 9-line document: `Decorations.adjust_fold_lines/5`
      # treats an edit that ends at the fold's first line as one inside it, so it moves neither end.
      :ok = BufferProcess.apply_edits(buffer, [{{7, 0}, {8, 0}, ""}])
      redraw(ctx)

      assert [%{start_line: 8, end_line: 9}] =
               Decorations.closed_fold_regions(BufferProcess.decorations(buffer))

      # The fold hides no line the document has, so every line has its own row.
      assert frontend_window(ctx).sequential_rows
      assert held_lines(ctx) == 9
      assert length(frontend_window(ctx).rows) == 9
      assert ctx |> screen_row(9) |> strip_number() == "line 9"

      send_keys_sync(ctx, "ggiX<Esc>")
      assert ctx |> screen_row(1) |> strip_number() == "Xline 0"
      assert held_lines(ctx) == 9
    end

    test "a fold added past the end hides only the lines the document has" do
      ctx = start_decorated([{:fold, 8, 12}], 10)

      assert frontend_window(ctx).sequential_rows
      assert held_lines(ctx) == 10
      # Every line keeps its row, and the header stands for its own line only.
      assert length(frontend_window(ctx).rows) == 10

      assert [%{source_lines: 1}] =
               Enum.filter(frontend_window(ctx).rows, &(&1.row_type == :fold_start))

      send_keys_sync(ctx, "ggiX<Esc>")
      assert ctx |> screen_row(1) |> strip_number() == "Xline 0"
      assert held_lines(ctx) == 10
    end
  end

  describe "a click on a pane whose top is inside a display group" do
    # The pane's text area, as screen coordinates: the row of local row 0, the column of the text's first cell and the
    # fold indicator's column.
    defp text_origin(ctx) do
      state = editor_state(ctx)
      id = Windows.active_struct(state.workspace.windows).id
      %{content: {row, col, _width, _height}} = Layout.get(state).window_layouts[id]
      buffer = state.workspace.buffers.active
      gutter = HitTest.buffer_gutter_width(buffer, BufferProcess.line_count(buffer))

      {row + HeadlessPort.editor_row_offset(ctx.port), col + gutter,
       col + Gutter.fold_column_offset(gutter)}
    end

    defp click(ctx, local_row, col) do
      {row, _text_col, _fold_col} = text_origin(ctx)
      send_mouse(ctx, row + local_row, col, :left, 0, :press)
      send_mouse(ctx, row + local_row, col, :left, 0, :release)
    end

    defp click_text(ctx, local_row) do
      {_row, text_col, _fold_col} = text_origin(ctx)
      click(ctx, local_row, text_col + 2)
    end

    defp cursor_line(ctx), do: elem(buffer_cursor(ctx), 0)

    # Rows: lens two, lens one, line 0, under the first, line 1, line 2, line 3, lens four, line 4, ...
    @group_specs [
      {:above, 0, "lens one"},
      {:above, 0, "lens two"},
      {:below, 0, "under the first"},
      {:above, 4, "lens four"}
    ]

    test "a source row resolves to its own line, and a virtual row moves nothing" do
      ctx = start_decorated(@group_specs)
      wheel(ctx, 3)

      # The top is the row below line 0, inside line 0's group.
      assert ctx |> screen_row(1) |> strip_number() == "under the first"
      assert ctx |> screen_row(5) |> strip_number() == "lens four"
      assert cursor_line(ctx) == 0

      before = screen_rows(ctx)
      click_text(ctx, 4)
      assert cursor_line(ctx) == 0
      assert screen_rows(ctx) == before

      click_text(ctx, 1)
      assert cursor_line(ctx) == 1
    end

    test "a fold header below virtual rows resolves to the fold, by its indicator and by its text" do
      ctx = start_decorated([{:above, 0, "lens one"}, {:above, 0, "lens two"}, {:fold, 5, 9}])
      buffer = active_buffer(ctx)
      wheel(ctx, 1)

      # Rows from the top: lens one, line 0, ..., line 4, then the header of lines 5 to 9.
      assert ctx |> screen_row(1) |> strip_number() == "lens one"
      assert ctx |> screen_row(6) |> strip_number() == "line 4"

      {_row, _text_col, fold_col} = text_origin(ctx)
      click(ctx, 6, fold_col)
      assert Decorations.closed_fold_regions(BufferProcess.decorations(buffer)) == []
      assert cursor_line(ctx) == 0

      click_text(ctx, 6)
      assert cursor_line(ctx) == 5
    end

    test "on the last page, a row resolves to the line it shows" do
      ctx = start_decorated(@lenses)

      # Past the end the last row is the top row; scroll back so the last row is on the bottom row.
      wheel(ctx, 5_000)
      wheel(ctx, 1 - frontend_window(ctx).geometry.viewport.rows)

      {local_row, line} =
        Enum.find_value(0..5, fn local_row ->
          case Regex.run(~r/^line (\d+)$/, ctx |> screen_row(local_row + 1) |> strip_number()) do
            [_text, line] -> {local_row, String.to_integer(line)}
            nil -> nil
          end
        end)

      assert line > 30
      click_text(ctx, local_row)
      assert cursor_line(ctx) == line
    end

    test "with the top at the start of a group, rows resolve as they are drawn" do
      ctx = start_decorated(@group_specs)
      assert ctx |> screen_row(1) |> strip_number() == "lens two"

      click_text(ctx, 1)
      assert cursor_line(ctx) == 0

      click_text(ctx, 4)
      assert cursor_line(ctx) == 1

      click_text(ctx, 3)
      assert cursor_line(ctx) == 1

      click_text(ctx, 2)
      assert cursor_line(ctx) == 0
    end
  end

  test "a wheel scroll through a closed decoration fold's header and virtual rows moves one row per unit, and back" do
    specs = [
      {:above, 0, "lens one"},
      {:above, 0, "lens two"},
      {:fold, 3, 6},
      {:below, 8, "under eight"}
    ]

    ctx = start_decorated(specs)
    top = fn -> ctx |> screen_row(1) |> strip_number() end
    start = screen_rows(ctx)

    tops =
      for _unit <- 1..9 do
        wheel(ctx, 1)
        top.()
      end

    assert [
             "lens one",
             "line 0",
             "line 1",
             "line 2",
             header,
             "line 7",
             "line 8",
             "under eight",
             "line 9"
           ] = tops

    refute header =~ ~r/line [3-6]\b/

    back =
      for _unit <- 1..9 do
        wheel(ctx, -1)
        top.()
      end

    assert back == tl(Enum.reverse(tops)) ++ ["lens two"]
    assert screen_rows(ctx) == start
  end

  test "a line jump and a search land on the right rows across lenses and a closed decoration fold" do
    ctx =
      start_decorated([
        {:above, 0, "lens one"},
        {:fold, 10, 20},
        {:above, 30, "lens thirty"},
        {:below, 44, "under"}
      ])

    send_keys_sync(ctx, ":46<CR>")
    assert buffer_cursor(ctx) == {45, 0}
    assert cursor_text(ctx) =~ ~r/line 45\s*$/

    # Line 15 is inside the closed fold, so the cursor's row is the fold's header. A decoration fold's header shows
    # its summary and not the line's text.
    send_keys_sync(ctx, ":16<CR>")
    assert cursor_text(ctx) =~ "⋯  10 lines"

    send_keys_sync(ctx, "gg/line 3<CR>")
    assert buffer_cursor(ctx) == {3, 0}
    assert cursor_text(ctx) =~ ~r/line 3\s*$/

    send_keys_sync(ctx, "n")
    assert buffer_cursor(ctx) == {30, 0}
    assert cursor_text(ctx) =~ ~r/line 30\s*$/

    {row, _col} = screen_cursor(ctx)
    assert screen_row(ctx, row - 1) =~ "lens thirty"
  end
end
