defmodule MingaEditor.FoldedResidenceTest do
  @moduledoc """
  A window with closed folds is held in full by the frontend, as a plain one is (#4388).

  These tests drive the real editor with keys and read the screen the headless frontend draws from its
  resident rows, so they cover the path from a fold command to what a user sees.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Test.HeadlessPort
  alias MingaEditor.State.Windows

  @lines 60

  # An unwrapped 60-line buffer with lines 10 to 30 folded. The keys after the fold give the pane a second
  # frame, which is the one that makes it resident.
  defp start_folded(lines \\ @lines) do
    ctx = start_editor(Enum.map_join(0..(lines - 1), "\n", &"line #{&1}"), height: 24)
    buffer = editor_state(ctx).workspace.buffers.active
    BufferProcess.set_option(buffer, :wrap, false)
    send(ctx.editor, {:minga_highlight, {:fold_ranges, buffer, [{10, 30}]}})
    send_keys_sync(ctx, "zMlh")
    ctx
  end

  defp frontend_window(ctx) do
    id = Windows.active_struct(editor_state(ctx).workspace.windows).id
    HeadlessPort.window(ctx.port, id)
  end

  defp screen_rows(ctx), do: Enum.map(0..23, &screen_row(ctx, &1))

  test "the frontend holds every row of a folded window, and the fold shows as one row" do
    ctx = start_folded()
    window = frontend_window(ctx)

    # The store keeps a row for every line, the hidden ones included.
    assert window.sequential_rows
    assert length(window.rows) == @lines
    assert Enum.sum_by(window.rows, & &1.source_lines) == @lines

    header = Enum.find_index(screen_rows(ctx), &(&1 =~ "line 10  ⋯  20 lines"))
    assert header != nil
    assert screen_row(ctx, header - 1) =~ "line 9"
    assert screen_row(ctx, header + 1) =~ "line 31"
  end

  test "moving down from the fold's header lands on the line after the fold, on the row below it" do
    ctx = start_folded()

    send_keys_sync(ctx, "10j")
    assert buffer_cursor(ctx) == {10, 0}
    {header_row, _col} = screen_cursor(ctx)
    assert screen_row(ctx, header_row) =~ "line 10  ⋯  20 lines"

    send_keys_sync(ctx, "j")
    assert buffer_cursor(ctx) == {31, 0}
    assert {header_row + 1, elem(screen_cursor(ctx), 1)} == screen_cursor(ctx)
    assert screen_row(ctx, header_row + 1) =~ "line 31"
  end

  test "jumps past the fold put the cursor on the row that shows the target line" do
    ctx = start_folded()

    for {keys, line} <- [{":46<CR>", 45}, {"gg", 0}, {":33<CR>", 32}, {":5<CR>", 4}] do
      send_keys_sync(ctx, keys)
      assert elem(buffer_cursor(ctx), 0) == line, "after #{keys}"
      {row, _col} = screen_cursor(ctx)

      assert screen_row(ctx, row) =~ ~r/line #{line}\b/,
             "after #{keys}: #{inspect(screen_row(ctx, row))}"
    end

    send_keys_sync(ctx, "G")
    assert elem(buffer_cursor(ctx), 0) == @lines - 1
  end

  test "an edit below the fold shows on its row, and the fold stays closed" do
    ctx = start_folded()

    send_keys_sync(ctx, ":36<CR>Ohello below<Esc>")
    assert Enum.at(String.split(buffer_content(ctx), "\n"), 35) == "hello below"

    row = Enum.find_index(screen_rows(ctx), &(&1 =~ "hello below"))
    assert row != nil
    assert screen_row(ctx, row + 1) =~ "line 35"
    assert Enum.any?(screen_rows(ctx), &(&1 =~ "line 10  ⋯  20 lines"))
    assert length(frontend_window(ctx).rows) == @lines + 1
  end

  test "an edit above the fold moves the fold down with its lines" do
    ctx = start_folded()

    send_keys_sync(ctx, "ggOon top<Esc>")
    assert hd(String.split(buffer_content(ctx), "\n")) == "on top"

    window = frontend_window(ctx)
    assert length(window.rows) == @lines + 1
    assert Enum.sum_by(window.rows, & &1.source_lines) == @lines + 1

    header = Enum.find_index(screen_rows(ctx), &(&1 =~ "line 10  ⋯  20 lines"))
    assert header != nil
    assert screen_row(ctx, header + 1) =~ "line 31"
    assert screen_row(ctx, 1) =~ "on top"
  end

  test "a change among the lines a fold hides updates its header and nothing else on screen" do
    ctx = start_folded()
    buffer = editor_state(ctx).workspace.buffers.active
    before = screen_rows(ctx)

    # Another writer adds a line inside the fold. The fold stays closed and now covers one more line.
    lines = String.split(buffer_content(ctx), "\n")
    changed = Enum.join(List.insert_at(lines, 20, "added inside"), "\n")
    :ok = BufferProcess.replace_content(buffer, changed, :lsp)
    send_keys_sync(ctx, "lh")

    window = frontend_window(ctx)
    assert length(window.rows) == @lines + 1
    assert Enum.sum_by(window.rows, & &1.source_lines) == @lines + 1

    header = Enum.find_index(screen_rows(ctx), &(&1 =~ "line 10  ⋯  21 lines"))
    assert header != nil
    assert screen_row(ctx, header + 1) =~ "line 31"
    refute Enum.any?(screen_rows(ctx), &(&1 =~ "added inside"))
    # Row 0 is the tab bar, which now marks the buffer as changed.
    assert Enum.slice(screen_rows(ctx), 1, header - 1) == Enum.slice(before, 1, header - 1)
  end

  test "the caret sits in the right column on a line below the fold" do
    ctx = start_folded()

    send_keys_sync(ctx, "5j4l")
    {_row, near_col} = screen_cursor(ctx)

    # Line 35 is in view, but it is past the lines a frame with no edit reads when a fold is on screen.
    send_keys_sync(ctx, "5jj4j")
    assert buffer_cursor(ctx) == {35, 4}
    {row, far_col} = screen_cursor(ctx)

    assert screen_row(ctx, row) =~ "line 35"
    assert far_col == near_col
  end

  test "a selection started on a line the fold hides shows on the fold's header, where the cursor is" do
    ctx = start_folded()

    for keys <- ["V", "v"] do
      send_keys_sync(ctx, ":20<CR>" <> keys)
      %{resident_semantics: %{selection: selection}} = frontend_window(ctx)

      # Store row 10 is the header; rows 11 to 30 are the lines it hides.
      assert {selection.start_row, selection.end_row} == {10, 10}
      send_keys_sync(ctx, "<Esc>")
    end
  end

  test "scrolling to a line below the fold shows that line on top, and repeating the committed top does not move" do
    # Long enough that line 40 can be the top row.
    ctx = start_folded(100)
    window = Windows.active_struct(editor_state(ctx).workspace.windows)

    send_gui_action(ctx, {:scroll_to_line, window.id, window.accessibility_generation, 40})
    assert screen_row(ctx, 1) =~ ~r/line 40\b/
    assert frontend_window(ctx).geometry.viewport.top == 40

    # The frontend is told a source line, so sending that line back names the same row.
    send_gui_action(ctx, {:scroll_to_line, window.id, window.accessibility_generation, 40})
    assert screen_row(ctx, 1) =~ ~r/line 40\b/

    # A line inside the fold shows the fold's header on top.
    send_gui_action(ctx, {:scroll_to_line, window.id, window.accessibility_generation, 20})
    assert screen_row(ctx, 1) =~ "line 10  ⋯  20 lines"
    assert frontend_window(ctx).geometry.viewport.top == 10
  end

  test "opening the fold shows its lines, and closing it again hides them" do
    ctx = start_folded()

    send_keys_sync(ctx, "zR")
    header = Enum.find_index(screen_rows(ctx), &(&1 =~ ~r/line 10\s*$/))
    assert header != nil
    assert screen_row(ctx, header + 1) =~ "line 11"
    assert length(frontend_window(ctx).rows) == @lines

    send_keys_sync(ctx, "zM")
    assert Enum.any?(screen_rows(ctx), &(&1 =~ "line 10  ⋯  20 lines"))
    assert length(frontend_window(ctx).rows) == @lines
    assert frontend_window(ctx).sequential_rows
  end

  describe "input over a closed fold" do
    # The pane's first text row and the column of its text's first cell, as screen coordinates.
    defp text_origin(ctx) do
      state = editor_state(ctx)
      id = Windows.active_struct(state.workspace.windows).id
      %{content: {row, col, _width, _height}} = MingaEditor.Layout.get(state).window_layouts[id]
      buffer = state.workspace.buffers.active

      gutter =
        MingaEditor.Mouse.HitTest.buffer_gutter_width(buffer, BufferProcess.line_count(buffer))

      {row + HeadlessPort.editor_row_offset(ctx.port), col + gutter}
    end

    defp click_text(ctx, local_row) do
      {row, col} = text_origin(ctx)
      send_mouse(ctx, row + local_row, col + 2, :left, 0, :press)
      send_mouse(ctx, row + local_row, col + 2, :left, 0, :release)
    end

    defp wheel(ctx, rows) do
      id = Windows.active_struct(editor_state(ctx).workspace.windows).id
      send(ctx.editor, {:minga_input, {:scroll_batch, id, rows, :down}})
      _ = editor_state(ctx)
      ctx
    end

    # What the editor decides from its own layout, whatever the frontend draws: the cursor's line after keys, and the
    # line a click on a row resolves to after the wheel moved the top by rows that show.
    test "keys, the wheel and a click below the fold land on the lines that show" do
      ctx = start_folded()

      send_keys_sync(ctx, "10j")
      assert buffer_cursor(ctx) == {10, 0}
      send_keys_sync(ctx, "j")
      assert buffer_cursor(ctx) == {31, 0}
      send_keys_sync(ctx, "k")
      assert buffer_cursor(ctx) == {10, 0}
      send_keys_sync(ctx, "kj")
      assert buffer_cursor(ctx) == {10, 0}

      # Five rows down puts line 5 on top, so the fold's header is the sixth row and line 31 the seventh. Each click
      # stays outside the scroll margin, so the top does not move between them.
      wheel(ctx, 5)
      click_text(ctx, 6)
      assert elem(buffer_cursor(ctx), 0) == 31
      click_text(ctx, 8)
      assert elem(buffer_cursor(ctx), 0) == 33
      click_text(ctx, 5)
      assert elem(buffer_cursor(ctx), 0) == 10
    end
  end

  describe "fold commands at the cursor" do
    test "za on a fold's first line opens it, and za again closes it" do
      ctx = start_folded()
      send_keys_sync(ctx, "10j")
      assert buffer_cursor(ctx) == {10, 0}

      send_keys_sync(ctx, "za")
      rows = screen_rows(ctx)
      assert Enum.any?(rows, &(&1 =~ ~r/line 11\s*$/))
      refute Enum.any?(rows, &(&1 =~ "20 lines"))

      send_keys_sync(ctx, "za")
      assert Enum.any?(screen_rows(ctx), &(&1 =~ "line 10  ⋯  20 lines"))
      assert buffer_cursor(ctx) == {10, 0}
    end

    test "zc inside an open fold closes it and puts the cursor on its first line" do
      ctx = start_folded()
      send_keys_sync(ctx, "zR15j")
      assert buffer_cursor(ctx) == {15, 0}

      send_keys_sync(ctx, "zc")

      assert buffer_cursor(ctx) == {10, 0}
      header = Enum.find_index(screen_rows(ctx), &(&1 =~ "line 10  ⋯  20 lines"))
      assert header != nil
      assert screen_cursor(ctx) |> elem(0) == header
    end
  end

  describe "a fold change above the view" do
    # 200 lines with two fold ranges above line 100, scrolled so that line 120 is on screen away from the edges.
    defp start_below_folds do
      ctx = start_editor(Enum.map_join(0..199, "\n", &"line #{&1}"), height: 24)
      buffer = editor_state(ctx).workspace.buffers.active
      BufferProcess.set_option(buffer, :wrap, false)
      send(ctx.editor, {:minga_highlight, {:fold_ranges, buffer, [{10, 30}, {50, 70}]}})
      send_keys_sync(ctx, "121Gzzlh")
      ctx
    end

    test "closing and opening every fold keeps the same lines on screen" do
      ctx = start_below_folds()
      before = screen_rows(ctx)
      assert Enum.any?(before, &(&1 =~ ~r/line 120\s*$/))

      send_keys_sync(ctx, "zM")
      assert frontend_window(ctx).sequential_rows
      assert length(frontend_window(ctx).rows) == 200
      assert screen_rows(ctx) == before

      send_keys_sync(ctx, "zR")
      assert length(frontend_window(ctx).rows) == 200
      assert screen_rows(ctx) == before
    end

    test "a fold clicked open after scrolling away from the cursor keeps the view where it is" do
      ctx = start_below_folds()
      send_keys_sync(ctx, "zMgg")
      window = Windows.active_struct(editor_state(ctx).workspace.windows)

      send_gui_action(ctx, {:scroll_to_line, window.id, window.accessibility_generation, 100})
      before = screen_rows(ctx)
      assert Enum.at(before, 1) =~ ~r/line 100\s*$/

      window = Windows.active_struct(editor_state(ctx).workspace.windows)
      send_gui_action(ctx, {:fold_toggle_at_line, window.id, window.accessibility_generation, 10})

      assert length(frontend_window(ctx).rows) == 200
      assert screen_rows(ctx) == before
      assert buffer_cursor(ctx) == {0, 0}
    end
  end

  test "a fold closed below the view of a wrapped window leaves the screen as it is" do
    long = String.duplicate("w", 300)
    ctx = start_editor(Enum.join([long | Enum.map(1..59, &"line #{&1}")], "\n"), height: 24)
    buffer = editor_state(ctx).workspace.buffers.active
    send(ctx.editor, {:minga_highlight, {:fold_ranges, buffer, [{10, 30}]}})

    # Scroll one row, so the top of the pane is the second row of the wrapped first line.
    send_keys_sync(ctx, ":13<CR><C-e>")
    # The gutter shows distances from the cursor, which moves, so only the text is compared.
    text = fn rows -> Enum.map(Enum.slice(rows, 1, 8), &String.replace(&1, ~r/^\s*\d+ /, "")) end
    before = text.(screen_rows(ctx))
    assert hd(before) =~ ~r/^w+\s*$/
    assert Enum.any?(before, &(&1 =~ ~r/^line 1\s*$/))

    send_keys_sync(ctx, "zc")

    assert buffer_cursor(ctx) == {10, 0}
    assert text.(screen_rows(ctx)) == before
  end
end
