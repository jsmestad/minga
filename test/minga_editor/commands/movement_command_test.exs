defmodule MingaEditor.Commands.MovementCommandTest do
  @moduledoc """
  Layer 1 command/state-handler coverage for movement commands.

  These tests call `MingaEditor.Commands.Movement.execute/2` directly on constructed editor state with a real buffer process. They verify observable cursor and content outcomes without booting the `MingaEditor` GenServer.
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project.FileTree
  alias Minga.Core.Decorations
  alias Minga.Core.WrapMap
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.Commands.Movement
  alias MingaEditor.Layout
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.VimState
  alias MingaEditor.Viewport
  alias MingaEditor.Window
  alias MingaEditor.Session.State, as: SessionState

  defp start_buffer(content) do
    start_supervised!({BufferProcess, content: content})
  end

  defp build_state(buf, opts \\ []) do
    rows = Keyword.get(opts, :rows, 10)
    cols = Keyword.get(opts, :cols, 40)
    editing = Keyword.get(opts, :editing, VimState.new())
    window = Window.new(1, buf, rows, cols)

    %EditorState{
      frontend: %MingaEditor.State.Frontend{
        port_manager: nil,
        terminal_viewport: Viewport.new(rows, cols)
      },
      workspace: %SessionState{
        buffers: %Buffers{active: buf, list: [buf]},
        windows: %Windows{tree: {:leaf, 1}, map: %{1 => window}, active: 1, next_id: 2},
        editing: editing
      }
    }
  end

  defp execute_all(state, commands) do
    Enum.reduce(commands, state, &Movement.execute(&2, &1))
  end

  defp wrapped_content_width(state, buffer) do
    layout = Layout.get(state)

    content_width =
      case Layout.active_window_layout(layout, state) do
        %{content: {_row, _col, width, _height}} -> width
        nil -> elem(layout.editor_area, 2)
      end

    line_count = BufferProcess.line_count(buffer)

    gutter_width =
      case BufferProcess.get_option(buffer, :line_numbers) do
        :none -> Gutter.total_width(0)
        _ -> Gutter.total_width(Viewport.gutter_width(line_count))
      end

    max(content_width - gutter_width, 1)
  end

  defp set_active_window_fold_ranges(state, ranges) do
    windows =
      MingaEditor.State.Windows.set_extension_fold_ranges(
        state.workspace.windows,
        state.workspace.windows.active,
        ranges,
        []
      )

    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  defp fold_active_window_at(state, line) do
    windows =
      MingaEditor.State.Windows.fold_at(
        state.workspace.windows,
        state.workspace.windows.active,
        line,
        []
      )

    %{state | workspace: MingaEditor.Session.State.set_windows(state.workspace, windows)}
  end

  describe "Layer 1 command/state handler — basic movement" do
    test "h and l move within normal-mode line boundaries without wrapping" do
      buf = start_buffer("hi\nworld")
      state = build_state(buf)

      execute_all(state, [:move_to_line_end, :move_right])
      assert BufferProcess.cursor(buf) == {0, 1}

      BufferProcess.move_to(buf, {1, 0})
      execute_all(state, [:move_left])
      assert BufferProcess.cursor(buf) == {1, 0}
    end

    test "j and k move between lines" do
      buf = start_buffer("hello\nworld")
      state = build_state(buf)

      execute_all(state, [:move_down])
      assert elem(BufferProcess.cursor(buf), 0) == 1

      execute_all(state, [:move_up])
      assert elem(BufferProcess.cursor(buf), 0) == 0
    end

    test "unwrapped j and k preserve the column after a tab across short and wide lines" do
      buf = start_buffer("\tX\n0123456789\nab\na界z\n\n0123456789")
      _ = BufferProcess.set_option(buf, :wrap, false)
      _ = BufferProcess.set_option(buf, :tab_width, 2)
      :ok = BufferProcess.move_to(buf, {0, 1})

      state = Movement.execute(build_state(buf), :move_down)
      assert BufferProcess.cursor(buf) == {1, 2}

      state = Movement.execute(state, :move_up)
      assert BufferProcess.cursor(buf) == {0, 1}

      state = Movement.execute(state, :move_down)
      state = Movement.execute(state, :move_down)
      assert BufferProcess.cursor(buf) == {2, 1}

      state = Movement.execute(state, :move_down)
      assert BufferProcess.cursor(buf) == {3, 1}

      state = Movement.execute(state, :move_down)
      assert BufferProcess.cursor(buf) == {4, 0}

      state = Movement.execute(state, :move_down)
      assert BufferProcess.cursor(buf) == {5, 2}

      _ = execute_all(state, List.duplicate(:move_up, 5))
      assert BufferProcess.cursor(buf) == {0, 1}
    end

    test "unwrapped j and k honor a non-default tab stop inside a line" do
      buf = start_buffer("a\tXY\n0123456789\nabcd\tZ")
      _ = BufferProcess.set_option(buf, :wrap, false)
      _ = BufferProcess.set_option(buf, :tab_width, 4)
      :ok = BufferProcess.move_to(buf, {0, 3})

      state = Movement.execute(build_state(buf), :move_down)
      assert BufferProcess.cursor(buf) == {1, 5}

      state = Movement.execute(state, :move_down)
      assert BufferProcess.cursor(buf) == {2, 4}

      state = Movement.execute(state, :move_up)
      assert BufferProcess.cursor(buf) == {1, 5}

      _ = Movement.execute(state, :move_up)
      assert BufferProcess.cursor(buf) == {0, 3}
    end

    test "line start and line end commands move to expected columns" do
      buf = start_buffer("hello")
      state = build_state(buf)

      execute_all(state, [:move_to_line_end])
      assert BufferProcess.cursor(buf) == {0, 4}

      execute_all(state, [:move_to_line_start])
      assert BufferProcess.cursor(buf) == {0, 0}
    end

    test "movement commands do not change buffer content" do
      buf = start_buffer("hello\nworld\nfoo")
      state = build_state(buf)
      original = BufferProcess.content(buf)

      execute_all(state, [:move_right, :move_right, :move_down, :move_up, :move_left])

      assert BufferProcess.content(buf) == original
      assert BufferProcess.cursor(buf) == {0, 1}
    end

    test "window left does not focus a hidden resident file tree" do
      state = build_state(start_buffer("hello"))

      file_tree =
        %FileTreeState{} |> FileTreeState.open(FileTree.new("/tmp"), nil) |> FileTreeState.hide()

      workspace =
        state.workspace
        |> SessionState.set_file_tree(file_tree)
        |> SessionState.set_keymap_scope(:editor)

      updated = Movement.execute(%{state | workspace: workspace}, :window_left)

      assert updated.workspace.file_tree == file_tree
      refute FileTreeState.focused?(updated.workspace.file_tree)
      assert updated.workspace.keymap_scope == :editor
    end
  end

  describe "Layer 1 command/state handler — insert movement semantics" do
    test "left and right wrap across lines in insert mode" do
      buf = start_buffer("ab\ncd")
      insert_editing = VimState.transition(VimState.new(), :insert, nil)
      state = build_state(buf, editing: insert_editing)

      execute_all(state, [:move_right, :move_right, :move_right])
      assert BufferProcess.cursor(buf) == {1, 0}

      execute_all(state, [:move_left])
      assert BufferProcess.cursor(buf) == {0, 2}
    end

    test "vertical movement can place the insert caret after a short line's text" do
      buf = start_buffer("\tX\nq")
      _ = BufferProcess.set_option(buf, :wrap, false)
      _ = BufferProcess.set_option(buf, :tab_width, 2)
      :ok = BufferProcess.move_to(buf, {0, 1})
      editing = VimState.transition(VimState.new(), :insert, nil)

      Movement.execute(build_state(buf, editing: editing), :move_down)

      assert BufferProcess.cursor(buf) == {1, 1}
    end
  end

  describe "Layer 1 command/state handler — wrap-aware movement" do
    test "wrapped j and k honor tab width when computing visual rows" do
      cols = 7 + Gutter.total_width(0)

      for {tab_width, next_byte} <- [{2, 6}, {4, 4}] do
        state =
          TestHelpers.base_state(content: "\t" <> String.duplicate("a", 30), cols: cols, rows: 10)

        buffer = state.workspace.buffers.active

        _ = BufferProcess.set_option(buffer, :wrap, true)
        _ = BufferProcess.set_option(buffer, :line_numbers, :none)
        _ = BufferProcess.set_option(buffer, :linebreak, false)
        _ = BufferProcess.set_option(buffer, :breakindent, true)
        _ = BufferProcess.set_option(buffer, :tab_width, tab_width)

        BufferProcess.move_to(buffer, {0, 1})

        state = Movement.execute(state, :move_down)
        assert BufferProcess.cursor(buffer) == {0, next_byte}

        _ = Movement.execute(state, :move_up)
        assert BufferProcess.cursor(buffer) == {0, 1}
      end
    end

    test "j/k/0/$ stay logical when folds are active" do
      content =
        [
          "visible top",
          "hidden one",
          "hidden two",
          "hidden three",
          String.duplicate("a", 120)
        ]
        |> Enum.join("\n")

      buffer = start_buffer(content)
      state = build_state(buffer)
      _ = BufferProcess.set_option(buffer, :wrap, true)

      state =
        state
        |> set_active_window_fold_ranges([FoldRange.new!(1, 3)])
        |> fold_active_window_at(1)

      state = Movement.execute(state, :move_down)
      assert BufferProcess.cursor(buffer) == {1, 0}

      state = Movement.execute(state, :move_down)
      assert elem(BufferProcess.cursor(buffer), 0) == 4

      state = Movement.execute(state, :move_up)
      assert elem(BufferProcess.cursor(buffer), 0) == 1

      BufferProcess.move_to(buffer, {4, 90})
      _ = Movement.execute(state, :move_to_line_start)
      assert BufferProcess.cursor(buffer) == {4, 0}

      BufferProcess.move_to(buffer, {4, 90})
      _ = Movement.execute(state, :move_to_line_end)
      assert BufferProcess.cursor(buffer) == {4, 119}
    end

    test "wrapped j uses the active split window width" do
      state = TestHelpers.base_state(content: String.duplicate("a", 60) <> "\n" <> "second")
      buffer = state.workspace.buffers.active

      _ = BufferProcess.set_option(buffer, :wrap, true)
      _ = BufferProcess.set_option(buffer, :line_numbers, :none)

      state = Movement.execute(state, :split_vertical)
      _ = Movement.execute(state, :move_down)

      expected_width = wrapped_content_width(state, buffer)

      expected_offset =
        WrapMap.compute([String.duplicate("a", 60)], expected_width)
        |> hd()
        |> Enum.at(1)
        |> Map.fetch!(:byte_offset)

      assert BufferProcess.cursor(buffer) == {0, expected_offset}
    end
  end

  describe "Layer 1 command/state handler — wrap-aware scroll positioning" do
    test "scroll_cursor_top brings the cursor's row to the top even when the wrapped file fits" do
      penultimate = "    " <> String.duplicate("alpha beta ", 4)
      last_line = "tail"

      state =
        TestHelpers.base_state(content: penultimate <> "\n" <> last_line, rows: 10, cols: 24)

      buffer = state.workspace.buffers.active

      _ = BufferProcess.set_option(buffer, :wrap, true)
      _ = BufferProcess.set_option(buffer, :line_numbers, :none)
      _ = BufferProcess.set_option(buffer, :linebreak, false)
      _ = BufferProcess.set_option(buffer, :breakindent, true)

      content_width = wrapped_content_width(state, buffer)

      wrap_map =
        WrapMap.compute([penultimate, last_line], content_width,
          breakindent: true,
          linebreak: false,
          tab_width: 2
        )

      BufferProcess.move_to(buffer, {0, Enum.at(hd(wrap_map), -1).byte_offset})

      state = Movement.execute(state, :scroll_cursor_top)
      win = MingaEditor.Session.State.active_window_struct(state.workspace)

      # Like Neovim, zt scrolls even when the file fits, so the cursor's row is the top row.
      assert win.viewport.top == 0
      assert win.viewport.visual_row_offset == Enum.count(hd(wrap_map)) - 1
    end

    test "scroll_cursor_top puts the cursor's row at the top near the end of the file" do
      penultimate = "    " <> String.duplicate("alpha beta ", 4)
      last_line = String.duplicate("omega psi ", 12)
      state = TestHelpers.base_state(content: penultimate <> "\n" <> last_line, rows: 5, cols: 24)
      buffer = state.workspace.buffers.active

      _ = BufferProcess.set_option(buffer, :wrap, true)
      _ = BufferProcess.set_option(buffer, :line_numbers, :none)
      _ = BufferProcess.set_option(buffer, :linebreak, false)
      _ = BufferProcess.set_option(buffer, :breakindent, true)

      content_width = wrapped_content_width(state, buffer)

      [penultimate_entry, last_entry] =
        WrapMap.compute([penultimate, last_line], content_width,
          breakindent: true,
          linebreak: false,
          tab_width: 2
        )

      total_visual_rows = WrapMap.visual_row_count([penultimate_entry, last_entry])
      visible = Viewport.content_rows(Viewport.new(5, 24, 0))
      cursor_visual_row = Enum.count(penultimate_entry) - 1

      assert total_visual_rows > visible

      BufferProcess.move_to(buffer, {0, Enum.at(penultimate_entry, -1).byte_offset})

      state = Movement.execute(state, :scroll_cursor_top)
      win = MingaEditor.Session.State.active_window_struct(state.workspace)

      assert win.viewport.top == 0

      assert win.viewport.visual_row_offset == cursor_visual_row
    end

    test "scroll_cursor_top on the last line of a wrapped buffer brings its row to the top" do
      last_line = String.duplicate("omega psi ", 12)
      content = Enum.map_join(0..29, "\n", &"line #{&1}") <> "\n" <> last_line
      state = TestHelpers.base_state(content: content, rows: 10, cols: 24)
      buffer = state.workspace.buffers.active
      _ = BufferProcess.set_option(buffer, :wrap, true)
      _ = BufferProcess.set_option(buffer, :line_numbers, :none)
      _ = BufferProcess.set_option(buffer, :linebreak, false)
      _ = BufferProcess.set_option(buffer, :breakindent, true)

      [entry] =
        WrapMap.compute([last_line], wrapped_content_width(state, buffer),
          breakindent: true,
          linebreak: false,
          tab_width: 2
        )

      # The cursor is on the last line's last row, so zt leaves only that row on screen.
      last_row = Enum.count(entry) - 1
      assert last_row > 1
      BufferProcess.move_to(buffer, {30, Enum.at(entry, last_row).byte_offset})

      state = Movement.execute(state, :scroll_cursor_top)
      win = MingaEditor.Session.State.active_window_struct(state.workspace)

      assert {win.viewport.top, win.viewport.visual_row_offset} == {30, last_row}
    end
  end

  describe "Layer 1 command/state handler — page movement" do
    test "half-page and page commands move the cursor by viewport content rows" do
      buf = unwrapped_buffer(lines(0..29))
      state = build_state(buf, rows: 10)

      state = Movement.execute(state, :half_page_down)
      assert BufferProcess.cursor(buf) == {4, 0}

      state = Movement.execute(state, :page_down)
      assert BufferProcess.cursor(buf) == {12, 0}

      state = Movement.execute(state, :half_page_up)
      assert BufferProcess.cursor(buf) == {8, 0}

      Movement.execute(state, :page_up)
      assert BufferProcess.cursor(buf) == {0, 0}
    end

    test "page commands clamp cursor at buffer boundaries and line lengths" do
      buf = start_buffer(lines(0..29))
      state = build_state(buf, rows: 10)

      # Each motion starts with its cursor in view, as a rendered frame leaves it.
      BufferProcess.move_to(buf, {28, 0})
      execute_all(put_top(state, 22), [:half_page_down])
      assert BufferProcess.cursor(buf) == {29, 0}

      BufferProcess.move_to(buf, {2, 0})
      execute_all(state, [:half_page_up])
      assert BufferProcess.cursor(buf) == {0, 0}

      BufferProcess.move_to(buf, {29, 6})
      execute_all(put_top(state, 22), [:page_up])
      {_line, col} = BufferProcess.cursor(buf)
      assert col <= 6
    end
  end

  describe "Layer 1 command/state handler — paging scrolls the view with the cursor" do
    defp put_top(state, top) do
      windows = state.workspace.windows
      window = Windows.active_struct(windows)
      viewport = Viewport.put_top(window.viewport, top)
      windows = Windows.set_viewport(windows, window.id, viewport)
      %{state | workspace: SessionState.set_windows(state.workspace, windows)}
    end

    defp top(state), do: SessionState.active_window_struct(state.workspace).viewport.top

    # A plain-text buffer wraps by default; these tests count lines, so they turn wrapping off.
    defp unwrapped_buffer(content) do
      buf = start_buffer(content)
      _ = BufferProcess.set_option(buf, :wrap, false)
      buf
    end

    test "each page command moves the view and the cursor by the same lines, so the cursor keeps its row" do
      buf = unwrapped_buffer(lines(0..99))
      # Ten rows hold eight lines of content: a half page is four lines and a page is eight.
      state = buf |> build_state(rows: 10) |> put_top(20)
      BufferProcess.move_to(buf, {25, 0})
      state = Movement.execute(state, :half_page_down)
      assert {top(state), BufferProcess.cursor(buf)} == {24, {29, 0}}

      state = Movement.execute(state, :half_page_up)
      assert {top(state), BufferProcess.cursor(buf)} == {20, {25, 0}}

      state = Movement.execute(state, :page_down)
      assert {top(state), BufferProcess.cursor(buf)} == {28, {33, 0}}

      state = Movement.execute(state, :page_up)
      assert {top(state), BufferProcess.cursor(buf)} == {20, {25, 0}}
    end

    # Command state only: the frame that follows applies the scroll margin, which pulls a past-end top back a few rows.
    test "at an end of the file the committed view stops and the cursor goes on to the first or last line" do
      buf = unwrapped_buffer(lines(0..29))
      state = buf |> build_state(rows: 10) |> put_top(20)
      BufferProcess.move_to(buf, {25, 0})

      # The view may scroll past the end until the last line is the top row, as a wheel scroll does.
      state = Movement.execute(state, :page_down)
      assert {top(state), BufferProcess.cursor(buf)} == {28, {29, 0}}

      state = Movement.execute(state, :page_down)
      assert {top(state), BufferProcess.cursor(buf)} == {29, {29, 0}}

      state = state |> put_top(2) |> tap(fn _ -> BufferProcess.move_to(buf, {4, 0}) end)
      state = Movement.execute(state, :page_up)
      assert {top(state), BufferProcess.cursor(buf)} == {0, {0, 0}}
    end

    test "over closed folds the cursor counts visible lines and lands on a visible line" do
      buf = unwrapped_buffer(lines(0..59))

      # Lines 5 to 14 fold to line 5, so ⌃d from line 2 moves four visible lines (3, 4, the fold and 15) to line 15.
      state =
        buf
        |> build_state(rows: 10)
        |> set_active_window_fold_ranges([FoldRange.new!(5, 14)])
        |> fold_active_window_at(5)

      BufferProcess.move_to(buf, {2, 0})

      state = Movement.execute(state, :half_page_down)
      assert BufferProcess.cursor(buf) == {15, 0}
      assert top(state) == 4

      state = Movement.execute(state, :half_page_up)
      assert BufferProcess.cursor(buf) == {2, 0}
      assert top(state) == 0
    end

    defp decorate(buf, add) do
      :ok = BufferProcess.batch_decorations(buf, add)
      buf
    end

    test "with virtual lines the view and the cursor move the same rows, so the cursor keeps its row" do
      # A virtual line above line 10 and one below line 12 take rows of their own: line 11 is rank 12.
      buf =
        lines(0..59)
        |> unwrapped_buffer()
        |> decorate(fn decs ->
          decs
          |> add_virtual_line(10, :above)
          |> add_virtual_line(12, :below)
        end)

      state = buf |> build_state(rows: 10) |> put_top(6)
      BufferProcess.move_to(buf, {8, 0})

      down = Movement.execute(state, :half_page_down)
      assert {top(down), BufferProcess.cursor(buf)} == {10, {11, 0}}

      up = Movement.execute(down, :half_page_up)
      assert {top(up), BufferProcess.cursor(buf)} == {6, {8, 0}}
    end

    test "over a closed decoration fold the cursor moves by rows and lands after the fold, not inside it" do
      buf =
        lines(0..59)
        |> unwrapped_buffer()
        |> decorate(fn decs ->
          {_id, decs} = Decorations.add_fold_region(decs, 10, 19, closed: true, group: :review)
          decs
        end)

      state = buf |> build_state(rows: 10) |> put_top(6)
      BufferProcess.move_to(buf, {8, 0})

      # Rank 10 is the fold's header, line 10, and rank 11 is line 20, so four rows on from line 8 is line 21.
      down = Movement.execute(state, :half_page_down)
      assert {top(down), BufferProcess.cursor(buf)} == {10, {21, 0}}
    end

    defp add_virtual_line(decs, line, placement) do
      {_id, decs} =
        Decorations.add_virtual_text(decs, {line, 0},
          segments: [{"note", Minga.Core.Face.new()}],
          placement: placement,
          group: :lens
        )

      decs
    end

    test "wrapped screen motion skips a below-line decoration row and clamps at eof" do
      buf =
        ["ABOVE_A", "BELOW_B", "TAIL_C", "FOUR_D", "FIVE_E", "SIX_F", "SEVEN_G"]
        |> Enum.join("\n")
        |> start_buffer()
        |> decorate(&add_virtual_line(&1, 0, :below))

      BufferProcess.set_option(buf, :wrap, true)
      BufferProcess.set_option(buf, :line_numbers, :none)
      BufferProcess.set_option(buf, :scroll_margin, 0)
      state = build_state(buf, rows: 8, cols: 32)
      window = SessionState.active_window_struct(state.workspace)
      viewport = Viewport.put_top_mixed(window.viewport, 0, {:below, 0}, 1)
      windows = Windows.set_viewport(state.workspace.windows, window.id, viewport)
      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

      Movement.execute(state, {:move_to_screen, :top})
      assert BufferProcess.cursor(buf) == {1, 0}

      BufferProcess.replace_content(buf, "ONLY_EOF")
      BufferProcess.move_to(buf, {0, 0})
      Movement.execute(state, {:move_to_screen, :top})
      assert BufferProcess.cursor(buf) == {0, 0}
    end

    test "in a wrapped buffer ⌃d and ⌃u move the view and the cursor there and back" do
      buf = start_buffer(lines(0..99))
      state = buf |> build_state(rows: 10) |> put_top(20)
      BufferProcess.move_to(buf, {25, 0})

      down = Movement.execute(state, :half_page_down)
      assert {top(down), BufferProcess.cursor(buf)} == {24, {29, 0}}

      up = Movement.execute(down, :half_page_up)
      assert {top(up), BufferProcess.cursor(buf)} == {20, {25, 0}}
    end

    test "half-page down recovers when an edit removes the wrapped viewport's top line" do
      buf = start_buffer(lines(0..29))
      state = buf |> build_state(rows: 10) |> put_top(20)

      BufferProcess.replace_content(buf, "first\nlast")
      BufferProcess.move_to(buf, {0, 0})

      down = Movement.execute(state, :half_page_down)
      assert {top(down), BufferProcess.cursor(buf)} == {1, {1, 0}}
    end

    for old_top <- [11, 20] do
      @old_top old_top
      test "half-page up recovers when wrapped rows at line #{old_top} are lost to an edit" do
        buf = start_buffer(lines(0..(@old_top - 1)) <> "\n" <> String.duplicate("word ", 80))
        state = build_state(buf, rows: 10)
        windows = state.workspace.windows
        window = Windows.active_struct(windows)
        viewport = Viewport.put_top_visual(window.viewport, @old_top, 4, 5)
        windows = Windows.set_viewport(windows, window.id, viewport)
        state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

        BufferProcess.replace_content(buf, lines(0..11))
        BufferProcess.move_to(buf, {0, 0})

        up = Movement.execute(state, :half_page_up)
        assert {top(up), BufferProcess.cursor(buf)} == {7, {10, 0}}
      end
    end

    test "with lines that wrap over several rows the cursor moves the screen rows the view moves" do
      # Each line is 100 columns, so in this 40-column pane it wraps over at least three rows.
      text = Enum.map_join(0..99, "\n", fn n -> "#{n} " <> String.duplicate("word ", 20) end)
      buf = start_buffer(text)
      state = buf |> build_state(rows: 10) |> put_top(20)
      BufferProcess.move_to(buf, {21, 0})

      # Four screen rows on from line 21's first row is inside line 22, and the view's top is inside line 21.
      down = Movement.execute(state, :half_page_down)
      assert {top(down), elem(BufferProcess.cursor(buf), 0)} == {21, 22}

      up = Movement.execute(down, :half_page_up)
      assert {top(up), BufferProcess.cursor(buf)} == {20, {21, 0}}
    end

    test "a page key after a wheel scroll starts from the scrolled view, not the off-screen cursor" do
      buf = unwrapped_buffer(lines(0..999))
      state = buf |> build_state(rows: 10) |> put_top(500)
      BufferProcess.move_to(buf, {10, 0})

      # The cursor is far above the view, so it takes the first row inside the scroll margin (row 3 of 8), then pages.
      down = Movement.execute(state, :half_page_down)
      assert {top(down), BufferProcess.cursor(buf)} == {504, {507, 0}}

      up = Movement.execute(down, :half_page_up)
      assert {top(up), BufferProcess.cursor(buf)} == {500, {503, 0}}
    end
  end

  describe "Layer 1 command/state handler — find-char repeats" do
    test "find-char and repeat commands update cursor positions" do
      buf = start_buffer("banana split")
      state = build_state(buf)

      state = Movement.execute(state, {:find_char, :f, "a", 1})
      assert BufferProcess.cursor(buf) == {0, 1}

      state = Movement.execute(state, :repeat_find_char)
      assert BufferProcess.cursor(buf) == {0, 3}

      state = Movement.execute(state, :repeat_find_char)
      assert BufferProcess.cursor(buf) == {0, 5}

      Movement.execute(state, :repeat_find_char_reverse)
      assert BufferProcess.cursor(buf) == {0, 3}
    end

    test "till motion lands before target and can advance to the next target" do
      buf = start_buffer("x_abc_abc_end")
      state = build_state(buf)

      state = Movement.execute(state, {:find_char, :t, "a", 1})
      assert BufferProcess.cursor(buf) == {0, 1}

      state = Movement.execute(state, :repeat_find_char)
      assert BufferProcess.cursor(buf) == {0, 5}

      state = Movement.execute(state, :repeat_find_char_reverse)
      assert BufferProcess.cursor(buf) == {0, 3}

      Movement.execute(state, :repeat_find_char)
      assert BufferProcess.cursor(buf) == {0, 5}
    end

    test "backward find repeats backward" do
      buf = start_buffer("banana split")
      state = build_state(buf)

      execute_all(state, [:move_to_line_end])
      assert elem(BufferProcess.cursor(buf), 1) > 0

      state = Movement.execute(state, {:find_char, :F, "a", 1})
      assert BufferProcess.cursor(buf) == {0, 5}

      Movement.execute(state, :repeat_find_char)
      assert elem(BufferProcess.cursor(buf), 1) < 5
    end
  end

  defp lines(range), do: Enum.map_join(range, "\n", &"line #{&1}")
end
