defmodule MingaEditor.ViewportTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Viewport

  describe "new/2" do
    test "creates viewport with given dimensions" do
      vp = Viewport.new(24, 80)
      assert vp.top == 0
      assert vp.left == 0
      assert vp.rows == 24
      assert vp.cols == 80
    end
  end

  describe "scroll_to_cursor/2" do
    test "no scroll when cursor is within viewport" do
      vp = Viewport.new(24, 80) |> Viewport.scroll_to_cursor({5, 10})
      assert vp.top == 0
      assert vp.left == 0
    end

    test "scrolls down when cursor moves past bottom" do
      vp = Viewport.new(10, 80) |> Viewport.scroll_to_cursor({15, 0}, 0)
      # 10 rows, 2 for footer = 8 visible. cursor at 15 means top = 15 - 8 + 1 = 8
      assert vp.top == 8
    end

    test "scrolls up when cursor moves above top" do
      vp = %Viewport{top: 10, left: 0, rows: 24, cols: 80}
      vp = Viewport.scroll_to_cursor(vp, {5, 0}, 0)
      assert vp.top == 5
    end

    test "scrolls right when cursor moves past right edge" do
      vp = Viewport.new(24, 20) |> Viewport.scroll_to_cursor({0, 25})
      assert vp.left == 6
    end

    test "horizontal scroll with content_w smaller than cols (gutter scenario)" do
      # Simulates what scroll.ex does: use content_w (excluding gutter)
      # as the effective width for horizontal scroll.
      # viewport.cols = 130, gutter_w = 4, content_w = 126
      # cursor_col at 126 should trigger scroll (at the content edge)
      content_w = 126
      # reserved: 0 so content_rows == rows, isolating horizontal scroll
      vp = %Viewport{top: 0, left: 0, rows: 24, cols: content_w, reserved: 0}
      vp = Viewport.scroll_to_cursor(vp, {0, 126})
      assert vp.left == 1, "cursor at content edge should trigger horizontal scroll"
    end

    test "horizontal scroll preserves left when cursor is within content" do
      content_w = 126
      # reserved: 0 so content_rows == rows, isolating horizontal scroll
      vp = %Viewport{top: 0, left: 50, rows: 24, cols: content_w, reserved: 0}
      vp = Viewport.scroll_to_cursor(vp, {0, 100})
      assert vp.left == 50, "cursor within visible content should not change left"
    end

    test "scrolls left when cursor moves before left edge" do
      vp = %Viewport{top: 0, left: 10, rows: 24, cols: 80}
      vp = Viewport.scroll_to_cursor(vp, {0, 5})
      assert vp.left == 5
    end

    test "handles cursor at origin" do
      vp = Viewport.new(24, 80) |> Viewport.scroll_to_cursor({0, 0})
      assert vp.top == 0
      assert vp.left == 0
    end

    test "handles very small terminal (3 rows)" do
      vp = Viewport.new(3, 40) |> Viewport.scroll_to_cursor({5, 0}, 0)
      # 3 rows, 2 for footer = 1 visible. cursor at 5 means top = 5 - 1 + 1 = 5
      assert vp.top == 5
    end

    test "scroll_margin keeps lines above cursor" do
      vp = %Viewport{top: 10, left: 0, rows: 24, cols: 80}
      vp = Viewport.scroll_to_cursor(vp, {8, 0}, 3)
      # Cursor at 8 with margin 3: want top = max(8-3, 0) = 5
      assert vp.top == 5
    end

    test "scroll_margin keeps lines below cursor" do
      # 24 rows - 2 footer = 22 visible; margin 3
      vp = Viewport.new(24, 80) |> Viewport.scroll_to_cursor({25, 0}, 3)
      # top = 25 - 22 + 1 + 3 = 7
      assert vp.top == 7
    end

    test "scroll_margin clamps to half visible area" do
      # 6 rows - 2 footer = 4 visible; margin 5 clamps to 1
      vp = Viewport.new(6, 80) |> Viewport.scroll_to_cursor({10, 0}, 5)
      # effective_margin = min(5, (4-1) div 2) = 1
      # top = 10 - 4 + 1 + 1 = 8
      assert vp.top == 8
    end

    test "scroll_margin zero behaves like no margin" do
      vp = Viewport.new(10, 80) |> Viewport.scroll_to_cursor({15, 0}, 0)
      assert vp.top == 8
    end
  end

  describe "visible_range/1" do
    test "returns correct range for standard terminal" do
      vp = Viewport.new(24, 80)
      # 24 rows - 2 footer = 22 content rows → lines 0..21
      assert Viewport.visible_range(vp) == {0, 21}
    end

    test "returns correct range when scrolled" do
      vp = %Viewport{top: 10, left: 0, rows: 24, cols: 80}
      assert Viewport.visible_range(vp) == {10, 31}
    end

    test "handles small terminal" do
      vp = Viewport.new(2, 80)
      assert Viewport.visible_range(vp) == {0, 0}
    end
  end

  describe "content_rows/1" do
    test "returns rows minus footer for content" do
      vp = Viewport.new(24, 80)
      assert Viewport.content_rows(vp) == 22
    end

    test "minimum of 1 content row" do
      vp = Viewport.new(1, 80)
      assert Viewport.content_rows(vp) == 1
    end
  end

  describe "gutter_width/1" do
    test "minimum width of 3 for small files (2 digits + separator)" do
      assert Viewport.gutter_width(1) == 3
      assert Viewport.gutter_width(9) == 3
      assert Viewport.gutter_width(0) == 3
    end

    test "stays at 3 for files up to 99 lines" do
      assert Viewport.gutter_width(10) == 3
      assert Viewport.gutter_width(99) == 3
    end

    test "grows to 4 for 100+ lines" do
      assert Viewport.gutter_width(100) == 4
      assert Viewport.gutter_width(999) == 4
    end

    test "grows to 5 for 1000+ lines" do
      assert Viewport.gutter_width(1000) == 5
      assert Viewport.gutter_width(9999) == 5
    end

    test "grows to 6 for 10000+ lines" do
      assert Viewport.gutter_width(10_000) == 6
    end
  end

  describe "scroll_line_up/4 with margin" do
    test "scrolls up and pushes cursor away from bottom edge" do
      # 20 visible rows (no reserved), margin 5, effective_margin = 5
      # cursor at line 19 (bottom of viewport), viewport top at 10
      vp = Viewport.new(20, 80, 0)
      vp = %{vp | top: 10}

      {new_vp, clamped} = Viewport.scroll_line_up(vp, 19, 100, 5)

      # top goes from 10 to 9
      assert new_vp.top == 9
      # max_cursor = 9 + 20 - 1 - 5 = 23, but cursor was 19, so 19 < 23, no clamp
      # But cursor 19 > new_top + visible - 1 = 28? No. 19 <= 28.
      # Wait: cursor 19 is in range. Check bottom margin: 19 > 28 - 5 = 23? No.
      assert clamped == 19
    end

    test "cursor at bottom edge gets pushed up by margin" do
      # 10 visible rows, margin 3, effective = 3
      # top = 10, cursor = 18 (= top + visible - 2, near bottom)
      vp = Viewport.new(10, 80, 0)
      vp = %{vp | top: 10}

      # After scroll up: top = 9, visible range = {9, 18}
      # max_cursor = 18 - 3 = 15
      {new_vp, clamped} = Viewport.scroll_line_up(vp, 18, 100, 3)

      assert new_vp.top == 9
      # cursor 18 > max(15, 9) = 15 → clamp to 15
      assert clamped == 15
    end

    test "scrolling up to top=0 with margin still reaches line 0" do
      # 10 visible rows, margin 4, effective = 4
      # top = 1, cursor at 9 (bottom edge)
      vp = Viewport.new(10, 80, 0)
      vp = %{vp | top: 1}

      {new_vp, clamped} = Viewport.scroll_line_up(vp, 9, 100, 4)

      # top goes to 0
      assert new_vp.top == 0
      # max_cursor = 0 + 10 - 1 - 4 = 5
      assert clamped == 5

      # Verify scroll_to_cursor won't override this top
      final_vp = Viewport.scroll_to_cursor(new_vp, {clamped, 0}, 4)
      assert final_vp.top == 0
    end

    test "repeated scroll_line_up reaches top=0 with consistent cursor" do
      # Simulate scrolling from top=15 to top=0 with 10 visible rows, margin=4
      vp = Viewport.new(10, 80, 0)
      vp = %{vp | top: 15}
      cursor = 20

      {final_vp, final_cursor} =
        Enum.reduce(1..15, {vp, cursor}, fn _, {v, c} ->
          Viewport.scroll_line_up(v, c, 100, 4)
        end)

      assert final_vp.top == 0

      # Verify render pipeline won't override: scroll_to_cursor should keep top=0
      render_vp = Viewport.scroll_to_cursor(final_vp, {final_cursor, 0}, 4)
      assert render_vp.top == 0
    end

    test "does not go below top=0" do
      vp = Viewport.new(10, 80, 0)
      vp = %{vp | top: 0}
      {new_vp, _} = Viewport.scroll_line_up(vp, 5, 100, 3)
      assert new_vp.top == 0
    end
  end

  describe "last_scroll_top/3" do
    test "is the row of the last line of text when the rows from it fit the pane" do
      # 100 rows whose last line of text is at row 98, with the empty line after a final newline at 99.
      assert Viewport.last_scroll_top(98, 100, 10) == 98
    end

    test "goes on to the last row on the bottom row when the rows from the last line do not fit" do
      # A last line of 6 rows starting at row 94, in a 4-row pane.
      assert Viewport.last_scroll_top(94, 100, 4) == 96
    end

    test "is 0 in a file of one line" do
      assert Viewport.last_scroll_top(0, 1, 10) == 0
    end
  end

  describe "scroll_top/3" do
    test "moves by delta between the first row and the last top" do
      assert Viewport.scroll_top(5, 3, 20) == 8
      assert Viewport.scroll_top(5, 30, 20) == 20
      assert Viewport.scroll_top(5, -30, 20) == 0
    end

    test "keeps a top past the last top on a scroll down, and moves it on a scroll up" do
      assert Viewport.scroll_top(22, 3, 20) == 22
      assert Viewport.scroll_top(22, -1, 20) == 21
    end
  end

  describe "scroll_line_down/4 with margin" do
    test "scrolls down and pushes cursor away from top edge" do
      # 10 visible rows, margin 3, effective = 3
      # top = 5, cursor = 5 (at top edge)
      vp = Viewport.new(10, 80, 0)
      vp = %{vp | top: 5}

      # After scroll down: top = 6, visible range = {6, 15}
      # min_cursor = 6 + 3 = 9
      {new_vp, clamped} = Viewport.scroll_line_down(vp, 5, 99, 3)

      assert new_vp.top == 6
      # cursor 5 → first clamped to max(5, 6) = 6, then max(6, min(9, 15)) = 9
      assert clamped == 9
    end

    test "cursor in middle is not affected by margin" do
      # 20 visible rows, margin 5, effective = 5
      # top = 0, cursor = 10 (middle)
      vp = Viewport.new(20, 80, 0)

      {new_vp, clamped} = Viewport.scroll_line_down(vp, 10, 99, 5)

      assert new_vp.top == 1
      # min_cursor = 1 + 5 = 6. cursor 10 >= 6, so no push.
      assert clamped == 10
    end

    test "repeated scroll_line_down reaches bottom with consistent cursor" do
      # 10 visible rows, margin=3, 30 total lines, so the last line can reach the top at 29
      vp = Viewport.new(10, 80, 0)
      cursor = 5

      {final_vp, final_cursor} =
        Enum.reduce(1..20, {vp, cursor}, fn _, {v, c} ->
          Viewport.scroll_line_down(v, c, 29, 3)
        end)

      assert final_vp.top == 20

      # Verify render pipeline consistency
      render_vp = Viewport.scroll_to_cursor(final_vp, {final_cursor, 0}, 3)
      assert render_vp.top == 20
    end
  end

  # scroll_by_with_scrolloff/5 (#2661) was removed in #2684: it existed only to
  # drag the cursor during wheel/trackpad free-scroll. Wheel scrolling is now
  # VSCode-style (viewport-only, cursor never moves), so its only caller and these
  # tests were deleted. Explicit scroll commands keep their vim cursor behavior via
  # scroll_line_down/4 and scroll_line_up/4, which are still covered above.

  describe "visual row offset" do
    test "new viewport starts at first visual row" do
      vp = Viewport.new(24, 80)
      assert vp.visual_row_offset == 0
    end

    test "put_top resets visual row offset" do
      vp = Viewport.new(24, 80) |> Viewport.put_top_visual(5, 2, 3) |> Viewport.put_top(7)

      assert vp.top == 7
      assert vp.visual_row_offset == 0
    end

    test "put_top_visual clamps offset to line row count" do
      vp = Viewport.new(24, 80) |> Viewport.put_top_visual(5, 9, 3)
      assert vp.top == 5
      assert vp.visual_row_offset == 2
    end

    test "max_visual_row_offset/2 uses rows remaining to eof" do
      assert Viewport.max_visual_row_offset(12, 5) == 7
      assert Viewport.max_visual_row_offset(3, 5) == 0
    end

    test "clamp_visual_row_offset/3 caps the viewport offset for eof" do
      vp = %{Viewport.new(24, 80, 0) | visual_row_offset: 9}
      assert Viewport.clamp_visual_row_offset(vp, 12, 5).visual_row_offset == 7
    end

    test "clamp_visual_row_offset/3 preserves an already-valid smaller offset" do
      vp = %{Viewport.new(24, 80, 0) | visual_row_offset: 3}
      assert Viewport.clamp_visual_row_offset(vp, 12, 5).visual_row_offset == 3
    end

    test "scroll_visual_row_down advances within wrapped logical line" do
      vp = Viewport.new(10, 80, 0) |> Viewport.put_top_visual(2, 0, 3)
      vp = Viewport.scroll_visual_row_down(vp, 3, {19, 0}, 0)
      assert vp.top == 2
      assert vp.visual_row_offset == 1
    end

    test "scroll_visual_row_down rolls to next logical line" do
      vp = Viewport.new(10, 80, 0) |> Viewport.put_top_visual(2, 2, 3)
      vp = Viewport.scroll_visual_row_down(vp, 3, {19, 0}, 0)
      assert vp.top == 3
      assert vp.visual_row_offset == 0
    end

    test "scroll_visual_row_down stops with the first row of the last line of text at the top" do
      vp = Viewport.new(5, 80, 0) |> Viewport.put_top_visual(3, 2, 3)
      vp = Viewport.scroll_visual_row_down(vp, 3, {4, 0}, 0)
      assert {vp.top, vp.visual_row_offset} == {4, 0}

      vp = Viewport.scroll_visual_row_down(vp, 3, {4, 0}, 0)
      assert {vp.top, vp.visual_row_offset} == {4, 0}
    end

    test "scroll_visual_row_down keeps a top past the last top" do
      vp = Viewport.new(1, 80, 0) |> Viewport.put_top_visual(4, 2, 3)
      vp = Viewport.scroll_visual_row_down(vp, 3, {4, 0}, 0)
      assert {vp.top, vp.visual_row_offset} == {4, 2}
    end

    test "last_visual_top is the first row of the last line of text when the rest of the file fits the pane" do
      # Lines of 3, 4 and 1 rows; line 2 is the empty line after a final newline.
      count_rows = &elem({3, 4, 1}, &1)

      assert Viewport.last_visual_top(Viewport.new(5, 80, 0), 1, 3, count_rows) == {1, 0}
    end

    test "last_visual_top goes on to the last row on the bottom row when the last line is taller than the pane" do
      count_rows = &elem({3, 4, 1}, &1)

      assert Viewport.last_visual_top(Viewport.new(3, 80, 0), 1, 3, count_rows) == {1, 2}
      assert Viewport.last_visual_top(Viewport.new(1, 80, 0), 1, 3, count_rows) == {2, 0}
    end

    test "scroll_visual_row_up moves to previous logical line last visual row" do
      vp = Viewport.new(10, 80, 0) |> Viewport.put_top_visual(4, 0, 1)
      vp = Viewport.scroll_visual_row_up(vp, 4, 20, 0)
      assert vp.top == 3
      assert vp.visual_row_offset == 3
    end

    test "wheel stops with the first row of the last line of text at the top, and reverses" do
      # Lines of 3, 2, 3 and 1 rows; line 3 is the empty line after a final newline, so line 2 is the last line of text.
      vp = Viewport.new(4, 80, 0)
      count_rows = &elem({3, 2, 3, 1}, &1)

      assert {%{top: 0, visual_row_offset: 1} = vp, false} =
               Viewport.scroll_visual_rows(vp, 1, 4, count_rows, {2, 0})

      assert {%{top: 2, visual_row_offset: 0} = vp, true} =
               Viewport.scroll_visual_rows(vp, 9, 4, count_rows, {2, 0})

      assert {%{top: 2, visual_row_offset: 0}, true} =
               Viewport.scroll_visual_rows(vp, 1, 4, count_rows, {2, 0})

      assert {%{top: 1, visual_row_offset: 1}, false} =
               Viewport.scroll_visual_rows(vp, -1, 4, count_rows, {2, 0})
    end

    test "wheel reads a last line taller than the pane to its end" do
      vp = Viewport.new(4, 80, 0)
      count_rows = fn 0 -> 6 end

      # Rows 2 to 5 fill the pane at offset 2, the last row on the bottom row.
      assert {%{top: 0, visual_row_offset: 2}, true} =
               Viewport.scroll_visual_rows(vp, 9, 1, count_rows, {0, 0})
    end

    test "wheel keeps a view past the last top instead of moving it back up" do
      vp = Viewport.new(4, 80, 0) |> Viewport.put_top_visual(3, 0, 1)
      count_rows = &elem({3, 2, 3, 1}, &1)

      assert {%{top: 3, visual_row_offset: 0}, true} =
               Viewport.scroll_visual_rows(vp, 1, 4, count_rows, {2, 0})
    end

    test "after a reflow the wheel moves from the row the anchor names, not from the last full screen" do
      vp = Viewport.new(4, 80, 0) |> Viewport.put_top_visual(0, 8, 9)
      count_rows = fn 0 -> 6 end

      assert {%{top: 0, visual_row_offset: 4}, true} =
               Viewport.scroll_visual_rows(vp, -1, 1, count_rows, {0, 0})
    end

    test "following the cursor down stops with the last visual row on the bottom row" do
      # Lines of 3, 1, 3 and 1 rows: eight rows, so the bottom page of four starts at line 2.
      vp = Viewport.new(4, 80, 0) |> Viewport.put_top_visual(0, 0, 3)
      count_rows = &elem({3, 1, 3, 1}, &1)

      assert {%{top: 2, visual_row_offset: 0}, true} =
               Viewport.follow_visual_rows(vp, 6, 4, count_rows)
    end

    test "following the cursor keeps a view a scroll put past the end, and may move it up" do
      vp = Viewport.new(4, 80, 0) |> Viewport.put_top_visual(2, 2, 3)
      count_rows = &elem({3, 1, 3, 1}, &1)

      assert {%{top: 2, visual_row_offset: 2}, true} =
               Viewport.follow_visual_rows(vp, 1, 4, count_rows)

      assert {%{top: 2, visual_row_offset: 0}, true} =
               Viewport.follow_visual_rows(vp, -2, 4, count_rows)
    end

    test "following a cursor that jumped down from a view above stops at the bottom row" do
      # The anchor moved to the cursor's line, past the bottom page, from a view above it.
      vp = Viewport.new(4, 80, 0) |> Viewport.put_top_visual(3, 0, 1)
      count_rows = &elem({3, 1, 3, 1}, &1)

      assert {%{top: 2, visual_row_offset: 0}, true} =
               Viewport.follow_visual_rows(vp, 0, 4, count_rows, :above)

      assert {%{top: 3, visual_row_offset: 0}, true} =
               Viewport.follow_visual_rows(vp, 0, 4, count_rows, :anchor)
    end

    test "following in a file shorter than the pane stays at the first row" do
      vp = Viewport.new(10, 80, 0)
      count_rows = &elem({3, 1}, &1)

      assert {%{top: 0, visual_row_offset: 0}, true} =
               Viewport.follow_visual_rows(vp, 3, 2, count_rows)
    end

    test "wheel uses cumulative wrap lengths across logical line boundaries" do
      vp = Viewport.new(4, 80, 0) |> Viewport.put_top_visual(0, 2, 3)
      count_rows = &elem({3, 1, 3, 1}, &1)

      assert {%{top: 2, visual_row_offset: 0} = vp, true} =
               Viewport.scroll_visual_rows(vp, 2, 4, count_rows, {3, 0})

      assert {%{top: 1, visual_row_offset: 0}, false} =
               Viewport.scroll_visual_rows(vp, -1, 4, count_rows, {3, 0})

      assert {%{top: 0, visual_row_offset: 2}, false} =
               Viewport.scroll_visual_rows(vp, -2, 4, count_rows, {3, 0})
    end
  end

  describe "content_cols/2" do
    test "subtracts gutter width from total cols" do
      vp = Viewport.new(24, 80)
      # 50 lines → gutter_width 3 → content_cols 77
      assert Viewport.content_cols(vp, 50) == 77
    end

    test "adjusts for larger line counts" do
      vp = Viewport.new(24, 80)
      # 1000 lines → gutter_width 5 → content_cols 75
      assert Viewport.content_cols(vp, 1000) == 75
    end

    test "minimum of 1 content column" do
      vp = Viewport.new(24, 3)
      assert Viewport.content_cols(vp, 100) >= 1
    end
  end

  describe "resize/3" do
    test "keeps the top line, the row inside it and the horizontal position at the same width" do
      vp = %{Viewport.put_top_visual(Viewport.new(24, 80), 30, 2, 4) | left: 6}
      resized = Viewport.resize(vp, 40, 80)

      assert {resized.top, resized.visual_row_offset, resized.left} == {30, 2, 6}
      assert {resized.rows, resized.cols, Viewport.content_rows(resized)} == {40, 80, 38}
    end

    test "keeps the top line but starts at its first row when the width changes" do
      vp = Viewport.put_top_visual(Viewport.new(24, 80), 30, 2, 4)
      resized = Viewport.resize(vp, 24, 100)

      assert {resized.top, resized.visual_row_offset, resized.cols} == {30, 0, 100}
    end
  end

  describe "clamp_top_to_eof/2" do
    test "pins the last line to the bottom instead of scrolling past EOF" do
      # Reproduces the underfill bug: scroll_to_cursor applies scroll_margin at
      # EOF, pushing top past the last line and leaving blank rows below.
      # 16 content rows (reserved: 0), 20-line buffer, cursor on the last line.
      vp = %Viewport{top: 0, left: 0, rows: 16, cols: 80, reserved: 0}
      scrolled = Viewport.scroll_to_cursor(vp, {19, 0}, 5)
      # Without a clamp, margin=5 scrolls to top=9 → lines 20..24 are blank.
      assert scrolled.top == 9

      clamped = Viewport.clamp_top_to_eof(scrolled, 20)
      # top = min(9, 20 - 16) = 4 → lines 4..19, last line pinned to the bottom.
      assert clamped.top == 4
    end

    test "does not scroll up when content already fits" do
      vp = %Viewport{top: 0, left: 0, rows: 16, cols: 80, reserved: 0}
      assert Viewport.clamp_top_to_eof(vp, 8).top == 0
    end

    test "never produces a negative top" do
      vp = %Viewport{top: 3, left: 0, rows: 16, cols: 80, reserved: 0}
      assert Viewport.clamp_top_to_eof(vp, 5).top == 0
    end

    test "honors reserved rows via content_rows" do
      # reserved: 2 → 14 content rows; 20 lines → max_top = 6.
      vp = %Viewport{top: 10, left: 0, rows: 16, cols: 80, reserved: 2}
      assert Viewport.clamp_top_to_eof(vp, 20).top == 6
    end

    test "leaves the viewport untouched for a non-positive line count" do
      vp = %Viewport{top: 7, left: 0, rows: 16, cols: 80, reserved: 0}
      assert Viewport.clamp_top_to_eof(vp, 0).top == 7
    end
  end
end
