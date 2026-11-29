defmodule MingaEditor.VirtualRowResidenceTest do
  @moduledoc """
  A window with virtual lines is held in full by the frontend, as a folded one is (#4388).

  These tests drive the real editor with keys and wheel batches and read the screen the headless frontend draws from
  its resident rows. Virtual lines make rows and lines differ, so they cover where the editor's top, its cursor and
  the frontend's anchor meet.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Core.Face
  alias Minga.Test.HeadlessPort
  alias MingaEditor.State.Windows

  @lines 60

  # An unwrapped buffer of `lines` lines with virtual lines `{placement, line, text}`. The keys after them give the
  # pane the frames that make it resident.
  defp start_decorated(specs, lines \\ @lines) do
    ctx = start_editor(Enum.map_join(0..(lines - 1), "\n", &"line #{&1}"), height: 24)
    buffer = editor_state(ctx).workspace.buffers.active
    BufferProcess.set_option(buffer, :wrap, false)

    for {placement, line, text} <- specs do
      BufferProcess.add_virtual_text(buffer, {line, 0},
        segments: [{text, Face.new()}],
        placement: placement
      )
    end

    send_keys_sync(ctx, "lhlh")
    ctx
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

  test "a wheel scroll stops where the last row, below the last line, is at the bottom" do
    ctx = start_decorated(@lenses)
    wheel(ctx, 5_000)

    window = frontend_window(ctx)
    total = length(window.rows)
    rows = window.geometry.viewport.rows

    assert ctx |> screen_row(1) |> strip_number() == Enum.at(held_texts(ctx), total - rows)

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

      send(ctx.editor, {:minga_highlight, {:fold_ranges, buffer, [{10, 30}, {50, 70}]}})
      send_keys_sync(ctx, "121Gzzlh")
      ctx
    end

    test "closing and opening every fold keeps the same rows on screen" do
      ctx = start_below_folds()
      before = screen_rows(ctx)
      assert Enum.any?(before, &(&1 =~ "lens 125"))

      send_keys_sync(ctx, "zM")
      assert frontend_window(ctx).sequential_rows
      assert length(frontend_window(ctx).rows) == 160 + 3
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
end
