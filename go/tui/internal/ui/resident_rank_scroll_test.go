package ui

import (
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/frame/frametest"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// An unwrapped resident store holds a row for every line, and a closed fold hides some of them by the BEAM's list.
// Local scrolling, the scrollbar, pointer hits and the cursor line all work in visible ranks there; the BEAM names rows by store index.

const rankWindowID, rankEpoch, rankViewport = 7, 3, 4

// rankWindow is an unwrapped resident window over rows, anchored at a line and a row offset in its group.
func rankWindow(rows []protocol.WindowRow, anchorTop uint32, anchorOffset uint16) protocol.WindowContent {
	_, _, countRow := frametest.ReferenceLines(rows)
	lines := uint32(len(countRow))
	return protocol.WindowContent{
		ID: rankWindowID, ContentEpoch: rankEpoch, Rows: rows, ResidentRows: true, GeometrySet: true,
		Geometry: protocol.PaneGeometry{
			ContentRect:  protocol.Rect{Width: 30, Height: rankViewport},
			ViewportRows: rankViewport, TotalLines: lines, TotalVisualRows: uint32(len(rows)),
		},
		ScrollSet: true,
		Scroll: protocol.ScrollPresentation{
			WindowID: rankWindowID, ContentEpoch: rankEpoch, LayoutGeneration: 1,
			AnchorTop: anchorTop, AnchorVisualRowOffset: anchorOffset, VisibleStartLine: anchorTop, OverscanEndLine: lines,
		},
	}
}

// withHidden sends the hidden list of a shape with the window.
func withHidden(window protocol.WindowContent, shape []frametest.ShapeRow) protocol.WindowContent {
	window.HiddenRows, window.HiddenRowsSet = frametest.HiddenRanges(shape), true
	return window
}

func rankModel(t *testing.T, window protocol.WindowContent, extra ...protocol.Command) Model {
	t.Helper()
	commands := append([]protocol.Command{beginFrame(1, 0), testThemeCommand(), {Kind: protocol.CommandWindowContent, Window: window}}, extra...)
	model := applyTo(t, New(40, 12, nil), append(commands, commitFrame(1))...)
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("resident frame was not applied: %v", model.lastFrameOutcome)
	}
	return model
}

// rankDelta commits a splice and the resulting hidden list, keeping the window's anchor, epoch and layout generation.
func rankDelta(t *testing.T, model Model, seq uint32, base []protocol.WindowRow, splice protocol.WindowRowSplice, result []protocol.WindowRow, hidden []protocol.HiddenRowRange) Model {
	t.Helper()
	window := model.frames.Windows[rankWindowID]
	next := rankWindow(result, window.Scroll.AnchorTop, window.Scroll.AnchorVisualRowOffset)
	delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: rankWindowID, ContentEpoch: rankEpoch, GeometrySet: true, Geometry: next.Geometry, ScrollSet: true, Scroll: next.Scroll,
		HiddenRows: hidden, HiddenRowsSet: len(hidden) > 0,
		RowSplicesSet: true, BaseRowCount: uint32(len(base)), ResultRowCount: uint32(len(result)),
		RowSplices: []protocol.WindowRowSplice{splice},
	}}
	model = applyTo(t, model, beginFrame(seq, seq-1), delta, commitFrame(seq))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("splice frame was not applied: %v", model.lastFrameOutcome)
	}
	return model
}

// rankEcho commits the BEAM's echo of a wheel scroll: the same rows with the anchor moved to a new line.
func rankEcho(t *testing.T, model Model, seq uint32, rows []protocol.WindowRow, anchorTop uint32) Model {
	t.Helper()
	echo := rankWindow(rows, anchorTop, 0)
	model = applyTo(t, model, beginFrame(seq, seq-1), protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: rankWindowID, ContentEpoch: rankEpoch, GeometrySet: true, Geometry: echo.Geometry, ScrollSet: true, Scroll: echo.Scroll,
	}}, commitFrame(seq))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("echo frame was not applied: %v", model.lastFrameOutcome)
	}
	return model
}

func rankBounds(t *testing.T, model Model) residentScroll {
	t.Helper()
	bounds, ok := model.unwrappedResidentScroll(model.frames.Windows[rankWindowID])
	if !ok {
		t.Fatal("an unwrapped resident window has no rank bounds")
	}
	return bounds
}

func rankTop(model Model) int {
	return model.presentationSourceStart(model.frames.Windows[rankWindowID], rankViewport)
}

func rankScroll(model *Model, delta int) {
	for range max(delta, -delta) {
		step := 1
		if delta < 0 {
			step = -1
		}
		model.previewVerticalScroll(model.frames.Windows[rankWindowID], step)
	}
}

// assertRankPointer drives a click on every body row of the pane.
// The mouse packet carries the row in the committed viewport, and the text target carries the store index of the row the pane paints there.
// storeOf and lineOf give each visible rank's store index and source line.
func assertRankPointer(t *testing.T, model Model, storeOf, lineOf []int, anchor, top int) {
	t.Helper()
	window := model.frames.Windows[rankWindowID]
	model.textPresentations[rankWindowID] = 1
	for bodyRow := range rankViewport {
		x, y := model.layout.body.X+2, model.layout.body.Y+bodyRow
		// A row the committed viewport cannot hold clamps to its edge, so only rows inside it are checked here.
		if committed := bodyRow + top - anchor; committed >= 0 && committed < rankViewport {
			packet, ok := model.mousePacket(tea.MouseClickMsg(tea.Mouse{X: x, Y: y, Button: tea.MouseLeft}))
			if !ok || int(mouseRow(packet)) != committed {
				t.Fatalf("body row %d normalized to %d, want %d", bodyRow, mouseRow(packet), committed)
			}
		}
		// A click on the fill below the last row targets the last row.
		rank := min(top+bodyRow, len(lineOf)-1)
		target, ok := model.editorTextTargetAt(x, y, 0)
		if !ok || int(target.rowIndex) != storeOf[rank] {
			t.Fatalf("body row %d hit store index %d ok=%v, want %d (rank %d)", bodyRow, target.rowIndex, ok, storeOf[rank], rank)
		}
		row, _ := model.windowRow(window, int(target.rowIndex))
		if row.ID != target.rowID || int(row.BufferLine) != lineOf[rank] {
			t.Fatalf("body row %d hit line %d, want %d", bodyRow, row.BufferLine, lineOf[rank])
		}
	}
}

type rankAnchorCase struct {
	name   string
	line   uint32
	offset uint16
	rank   int
}

// rankShapes are the store shapes every rank test runs on, with anchors before, on and after each fold.
func rankShapes() []struct {
	name    string
	shape   []frametest.ShapeRow
	anchors []rankAnchorCase
} {
	type anchorCase = rankAnchorCase
	return []struct {
		name    string
		shape   []frametest.ShapeRow
		anchors []rankAnchorCase
	}{
		{"fold in the middle", frametest.FoldShape(frametest.PlainShape(15), 4, 8), []anchorCase{
			{"before the fold", 2, 0, 2}, {"on the fold", 4, 0, 4}, {"after the fold", 10, 0, 6},
		}},
		{"fold at the start", frametest.FoldShape(frametest.PlainShape(12), 0, 4), []anchorCase{
			{"on the fold", 0, 0, 0}, {"after the fold", 6, 0, 2},
		}},
		{"fold at the end", frametest.FoldShape(frametest.PlainShape(12), 7, 11), []anchorCase{
			{"before the fold", 3, 0, 3}, {"on the fold", 7, 0, 7},
		}},
		{"two adjacent folds", frametest.FoldShape(frametest.FoldShape(frametest.PlainShape(15), 3, 6), 7, 9), []anchorCase{
			{"before the folds", 1, 0, 1}, {"on the first fold", 3, 0, 3}, {"on the second fold", 7, 0, 4}, {"after the folds", 10, 0, 5},
		}},
		{"fold hiding virtual rows", []frametest.ShapeRow{frametest.N(), frametest.V(), frametest.F(1), frametest.V(), frametest.H(), frametest.HV(), frametest.H(), frametest.V(), frametest.N(), frametest.N(), frametest.N(), frametest.N()}, []anchorCase{
			// The row above line 4 belongs to hidden line 3's group but shows, so an anchor may name it.
			{"on the fold", 1, 0, 2}, {"row below the header", 1, 1, 3}, {"row above the next line", 3, 1, 4}, {"after the fold", 4, 0, 5},
		}},
		{"leading and interior virtual rows", []frametest.ShapeRow{frametest.V(), frametest.V(), frametest.N(), frametest.N(), frametest.N(), frametest.V(), frametest.N(), frametest.N(), frametest.N(), frametest.N(), frametest.N()}, []anchorCase{
			{"line 0 group start", 0, 0, 0}, {"line 0 count row", 0, 2, 2}, {"interior virtual row", 2, 1, 5}, {"after the virtual row", 3, 0, 6},
		}},
	}
}

func TestUnwrappedResidentScrollWorksInRanks(t *testing.T) {
	for _, tc := range rankShapes() {
		rows := frametest.ShapeRows(1, tc.shape...)
		storeOf, lineOf := frametest.ReferenceVisible(tc.shape)
		visible := len(storeOf)
		// Scroll-past-end: the last visible row, not the last line index, may come to the top.
		maxTop := visible - 1
		for _, anchor := range tc.anchors {
			t.Run(tc.name+"/"+anchor.name, func(t *testing.T) {
				model := rankModel(t, withHidden(rankWindow(rows, anchor.line, anchor.offset), tc.shape))
				window := model.frames.Windows[rankWindowID]

				bounds := rankBounds(t, model)
				if bounds.anchor != anchor.rank || bounds.maxTop != maxTop {
					t.Fatalf("bounds = {anchor:%d maxTop:%d}, want {anchor:%d maxTop:%d}", bounds.anchor, bounds.maxTop, anchor.rank, maxTop)
				}
				if top := rankTop(model); top != anchor.rank {
					t.Fatalf("committed top = %d, want the anchor rank %d", top, anchor.rank)
				}
				if !model.windowCoversDocument(window) {
					t.Fatal("a complete resident store must cover its document")
				}

				// The extent is the visible row count and the position is the committed anchor's visible rank.
				thumbSize := max(rankViewport*rankViewport/visible, 1)
				thumbTop := min(anchor.rank*rankViewport/visible, rankViewport-thumbSize)
				want := scrollbarState{active: true, thumbTop: thumbTop, thumbBot: thumbTop + thumbSize}
				if got := model.computeScrollbar(window, rankViewport, rankTop(model)); got != want {
					t.Fatalf("scrollbar = %+v, want %+v", got, want)
				}

				// A pointer row maps through the local offset to a rank and reports that row's line.
				step := 1
				if anchor.rank >= maxTop {
					step = -1
				}
				rankScroll(&model, step)
				top := rankTop(model)
				assertRankPointer(t, model, storeOf, lineOf, anchor.rank, top)

				// A fling stops with the last row at the top.
				rankScroll(&model, 100)
				if top := rankTop(model); top != maxTop {
					t.Fatalf("fling down stopped at %d, want the last row %d", top, maxTop)
				}
				if row, _, _ := model.windowVisibleRow(window, rankTop(model)); int(row.BufferLine) != lineOf[maxTop] {
					t.Fatalf("top row after the fling shows line %d, want %d", row.BufferLine, lineOf[maxTop])
				}
				rankScroll(&model, -100)
				if top := rankTop(model); top != 0 {
					t.Fatalf("fling up stopped at %d, want 0", top)
				}
			})
		}
	}
}

// The scrollbar of a folded store counts visible rows: 30 of 50 rows in a 10-row viewport.
func TestUnwrappedResidentScrollbarCountsRows(t *testing.T) {
	shape := frametest.FoldShape(frametest.PlainShape(50), 10, 30)
	window := withHidden(rankWindow(frametest.ShapeRows(1, shape...), 5, 0), shape)
	window.Geometry.ContentRect.Height, window.Geometry.ViewportRows = 10, 10
	model := rankModel(t, window)
	// By store rows this would be a two-cell thumb; by visible rows it is three cells.
	want := scrollbarState{active: true, thumbTop: 1, thumbBot: 4}
	if got := model.computeScrollbar(model.frames.Windows[rankWindowID], 10, 5); got != want {
		t.Fatalf("scrollbar = %+v, want rows 1 to 4", got)
	}
	// A frame without a scroll section positions the thumb from the viewport top, still in ranks.
	window.ScrollSet, window.Scroll, window.Geometry.ViewportTop = false, protocol.ScrollPresentation{}, 5
	model = rankModel(t, window)
	if got := model.computeScrollbar(model.frames.Windows[rankWindowID], 10, 0); got != want {
		t.Fatalf("scrollbar without a scroll section = %+v, want rows 1 to 4", got)
	}
}

func TestUnwrappedResidentLocalOffsetRebasesAcrossCommits(t *testing.T) {
	plain := func(firstID uint64, count int) []protocol.WindowRow {
		shape := make([]frametest.ShapeRow, count)
		for i := range shape {
			shape[i] = frametest.N()
		}
		return frametest.ShapeRows(firstID, shape...)
	}
	concat := func(parts ...[]protocol.WindowRow) []protocol.WindowRow {
		var out []protocol.WindowRow
		for _, part := range parts {
			out = append(out, part...)
		}
		return out
	}
	// The shown top row before and after the commit, by id and current line.
	shownTop := func(model Model) (uint64, uint32) {
		row, _, _ := model.windowVisibleRow(model.frames.Windows[rankWindowID], rankTop(model))
		return row.ID, row.BufferLine
	}

	// A fold over lines 2 to 6: the header replaces line 2's row and lines 3 to 6 hide.
	foldHidden := frametest.HiddenRanges(frametest.FoldShape(frametest.PlainShape(30), 2, 6))

	t.Run("closing a fold above the viewport keeps the top row", func(t *testing.T) {
		base := plain(1, 30)
		fold := base[2]
		fold.Kind, fold.ContentHash = protocol.WindowRowFoldStart, 500
		result := concat(base[:2], []protocol.WindowRow{fold}, base[3:])
		model := rankModel(t, rankWindow(base, 12, 0))
		rankScroll(&model, 3)
		id, line := shownTop(model)
		model = rankDelta(t, model, 2, base, protocol.WindowRowSplice{StartIndex: 2, DeleteCount: 1, InsertRows: []protocol.WindowRow{fold}}, result, foldHidden)
		if gotID, gotLine := shownTop(model); gotID != id || gotLine != line || rankTop(model) != 11 {
			t.Fatalf("top = {id:%d line:%d rank:%d}, want {id:%d line:%d rank:11}", gotID, gotLine, rankTop(model), id, line)
		}
	})

	t.Run("opening a fold above the viewport keeps the top row", func(t *testing.T) {
		fold := frametest.ShapeRows(3, frametest.F(1))[0]
		base := concat(plain(1, 2), []protocol.WindowRow{fold}, plain(4, 27))
		opened := plain(100, 1)
		result := concat(plain(1, 2), opened, plain(4, 27))
		window := rankWindow(base, 12, 0)
		window.HiddenRows, window.HiddenRowsSet = foldHidden, true
		model := rankModel(t, window)
		rankScroll(&model, 3)
		id, line := shownTop(model)
		if line != 15 {
			t.Fatalf("top line before the commit = %d, want 15", line)
		}
		model = rankDelta(t, model, 2, base, protocol.WindowRowSplice{StartIndex: 2, DeleteCount: 1, InsertRows: opened}, result, nil)
		if gotID, gotLine := shownTop(model); gotID != id || gotLine != line || rankTop(model) != 15 {
			t.Fatalf("top = {id:%d line:%d rank:%d}, want {id:%d line:%d rank:15}", gotID, gotLine, rankTop(model), id, line)
		}
	})

	t.Run("a typed edit keeps the local offset", func(t *testing.T) {
		base := plain(1, 30)
		edited := base[16]
		edited.ContentHash, edited.Text = 1_600, "typed"
		result := concat(base[:16], []protocol.WindowRow{edited}, base[17:])
		model := rankModel(t, rankWindow(base, 12, 0))
		rankScroll(&model, 3)
		model = rankDelta(t, model, 2, base, protocol.WindowRowSplice{StartIndex: 16, DeleteCount: 1, InsertRows: []protocol.WindowRow{edited}}, result, nil)
		if id, line := shownTop(model); id != base[15].ID || line != 15 || rankTop(model) != 15 {
			t.Fatalf("top = {id:%d line:%d rank:%d}, want {id:%d line:15 rank:15}", id, line, rankTop(model), base[15].ID)
		}
	})

	t.Run("a commit that shrinks the store clamps the local top", func(t *testing.T) {
		base := plain(1, 30)
		fold := base[26]
		fold.Kind, fold.ContentHash = protocol.WindowRowFoldStart, 2_600
		result := concat(base[:26], []protocol.WindowRow{fold}, base[27:])
		model := rankModel(t, rankWindow(base, 25, 0))
		rankScroll(&model, 100)
		if top := rankTop(model); top != 29 {
			t.Fatalf("top before the commit = %d, want 29", top)
		}
		model = rankDelta(t, model, 2, base, protocol.WindowRowSplice{StartIndex: 26, DeleteCount: 1, InsertRows: []protocol.WindowRow{fold}}, result,
			frametest.HiddenRanges(frametest.FoldShape(frametest.PlainShape(30), 26, 29)))
		if top := rankTop(model); top != 26 {
			t.Fatalf("top after the commit = %d, want the new last row 26", top)
		}
		// The pointer uses the clamped offset, so it hits the rows the pane paints.
		packet, _ := model.mousePacket(tea.MouseClickMsg(tea.Mouse{X: model.layout.body.X + 2, Y: model.layout.body.Y, Button: tea.MouseLeft}))
		if got := int(mouseRow(packet)); got != 1 {
			t.Fatalf("body row 0 normalized to %d, want 1", got)
		}
	})

	t.Run("a plain echo retires the pending rows", func(t *testing.T) {
		base := plain(1, 40)
		model := rankModel(t, rankWindow(base, 20, 0))
		rankScroll(&model, 3)
		model = rankEcho(t, model, 2, base, 23)
		if _, pending := model.localPresentation.scrolls[rankWindowID]; pending || rankTop(model) != 23 {
			t.Fatalf("top = %d pending = %v, want 23 with no pending rows", rankTop(model), pending)
		}
	})

	t.Run("an echo that closes a fold over its anchor retires the pending rows", func(t *testing.T) {
		// Lines 20 and 23 both hide in a fold over lines 18 to 30 that closes in the echo's commit, so the echo anchors on the header.
		base := plain(1, 40)
		fold := base[18]
		fold.Kind, fold.ContentHash = protocol.WindowRowFoldStart, 1_800
		result := concat(base[:18], []protocol.WindowRow{fold}, base[19:])
		model := rankModel(t, rankWindow(base, 20, 0))
		rankScroll(&model, 3)
		next := rankWindow(result, 18, 0)
		delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
			ID: rankWindowID, ContentEpoch: rankEpoch, GeometrySet: true, Geometry: next.Geometry, ScrollSet: true, Scroll: next.Scroll,
			HiddenRows: frametest.HiddenRanges(frametest.FoldShape(frametest.PlainShape(40), 18, 30)), HiddenRowsSet: true,
			RowSplicesSet: true, BaseRowCount: uint32(len(base)), ResultRowCount: uint32(len(result)),
			RowSplices: []protocol.WindowRowSplice{{StartIndex: 18, DeleteCount: 1, InsertRows: []protocol.WindowRow{fold}}},
		}}
		model = applyTo(t, model, beginFrame(2, 1), delta, commitFrame(2))
		if model.lastFrameOutcome != renderframe.Applied {
			t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
		}
		if _, pending := model.localPresentation.scrolls[rankWindowID]; pending || rankTop(model) != 18 {
			t.Fatalf("top = %d pending = %v, want the fold header 18 with no pending rows", rankTop(model), pending)
		}
	})

	t.Run("an anchor that moves within its group retires the offset", func(t *testing.T) {
		base := frametest.ShapeRows(1, frametest.N(), frametest.N(), frametest.V(), frametest.V(), frametest.N(), frametest.N(), frametest.N(), frametest.N(), frametest.N(), frametest.N())
		model := rankModel(t, rankWindow(base, 1, 0))
		rankScroll(&model, 1)
		// The echo of that scroll moves the anchor to the next row of line 1's group.
		echo := rankWindow(base, 1, 1)
		model = applyTo(t, model, beginFrame(2, 1), protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
			ID: rankWindowID, ContentEpoch: rankEpoch, GeometrySet: true, Geometry: echo.Geometry, ScrollSet: true, Scroll: echo.Scroll,
		}}, commitFrame(2))
		if top := rankTop(model); top != 2 {
			t.Fatalf("top after the echo = %d, want 2", top)
		}
	})
}

// A count-bearing row that shows owns its line's gutter entry, authorship mark and cursor-line match; a virtual row owns none, and a hidden row draws nothing.
// A cursor line whose row is hidden matches the last row that shows before it (the fold header's line), and relative numbers still count from the real cursor line.
func TestUnwrappedResidentCountRowsOwnGutterAndCursorLine(t *testing.T) {
	head := generated.TwistHead.Token().Glyph
	for _, tc := range rankShapes() {
		rows := frametest.ShapeRows(1, tc.shape...)
		storeLines, _, countRow := frametest.ReferenceLines(rows)
		storeOf, lineOf := frametest.ReferenceVisible(tc.shape)
		window := withHidden(rankWindow(rows, 0, 0), tc.shape)
		window.Geometry.ContentRect.Height, window.Geometry.ViewportRows = uint16(len(storeOf)), uint16(len(storeOf))
		// A one-line authored region on every fold header, or on the first line when there is no fold.
		var regions []protocol.AuthoredGutterRegion
		authored := map[int]bool{}
		for index, row := range rows {
			if row.Kind == protocol.WindowRowFoldStart {
				authored[storeLines[index]] = true
			}
		}
		if len(authored) == 0 {
			authored[0] = true
		}
		for line := range authored {
			regions = append(regions, protocol.AuthoredGutterRegion{Role: protocol.AuthoredGutterPending, Unit: uint64(line + 1), FirstLine: uint32(line), LastLine: uint32(line)})
		}
		for cursorLine := range countRow {
			// The line the cursor presents on: its own, or the line of the last row that shows before its hidden row.
			shown := cursorLine
			for index := countRow[cursorLine]; tc.shape[index].Hidden; index-- {
				shown = storeLines[index-1]
			}
			t.Run(fmt.Sprintf("%s/cursor on line %d", tc.name, cursorLine), func(t *testing.T) {
				gutter := residentGutterCommand(rankWindowID, rankEpoch, uint32(len(countRow)), false, nil)
				gutter.Chrome.WindowGutter.ContentHeight = uint16(len(storeOf))
				// Relative numbers, counted from the real cursor line.
				gutter.Chrome.WindowGutter.LineNumberStyle = 2
				gutter.Chrome.WindowGutter.Active = true
				gutter.Chrome.WindowGutter.CursorLine = uint32(cursorLine)
				gutter.Chrome.WindowGutter.CursorDiagnostic = "boom"
				gutter.Chrome.WindowGutter.AuthorshipUpdate = &protocol.GutterAuthorshipUpdate{Kind: protocol.GutterAuthorshipSnapshot, Revision: 1, Added: regions}
				model := applyTo(t, New(40, uint16(len(rows)+8), nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, gutter, commitFrame(1))
				if model.lastFrameOutcome != renderframe.Applied {
					t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
				}
				lines := stripRenderedLines(model.renderWindowRows(model.frames.Windows[rankWindowID]))
				for rank, index := range storeOf {
					row := rows[index]
					counted := row.SourceLines > 0
					wantNumber := ""
					if counted {
						wantNumber = fmt.Sprint(max(lineOf[rank]-cursorLine, cursorLine-lineOf[rank]))
					}
					fields := strings.Fields(strings.ReplaceAll(lines[rank], head, " "))
					got := ""
					if len(fields) > 0 && fields[0] != "row" {
						got = fields[0]
					}
					if got != wantNumber {
						t.Fatalf("rank %d number = %q, want %q (row %q)", rank, got, wantNumber, lines[rank])
					}
					if strings.Contains(lines[rank], "boom") != (counted && lineOf[rank] == shown) {
						t.Fatalf("rank %d cursor diagnostic placement is wrong, cursor shows on line %d: %q", rank, shown, lines[rank])
					}
					if strings.Contains(lines[rank], head) != (counted && authored[lineOf[rank]]) {
						t.Fatalf("rank %d authorship mark placement is wrong: %q", rank, lines[rank])
					}
					if !strings.Contains(lines[rank], row.Text) {
						t.Fatalf("rank %d shows %q, want store row %d %q", rank, lines[rank], index, row.Text)
					}
				}
			})
		}
	}
}

// A closed fold over lines 10 to 20 with the cursor on hidden line 12: distances count from line 12, and the header is the current row.
// A hybrid gutter shows the header's own absolute number there; a relative gutter shows the header's distance from the cursor.
func TestResidentGutterNumbersCountFromTheHiddenCursorLine(t *testing.T) {
	plainFile := frametest.PlainShape(30)
	foldedShape := frametest.FoldShape(plainFile, 10, 20)
	render := func(shape []frametest.ShapeRow, style byte) []string {
		rows := frametest.ShapeRows(1, shape...)
		window := withHidden(rankWindow(rows, 0, 0), shape)
		window.Geometry.ContentRect.Height, window.Geometry.ViewportRows = uint16(len(rows)), uint16(len(rows))
		gutter := residentGutterCommand(rankWindowID, rankEpoch, 30, false, nil)
		gutter.Chrome.WindowGutter.ContentHeight = uint16(len(rows))
		gutter.Chrome.WindowGutter.LineNumberStyle = style
		gutter.Chrome.WindowGutter.CursorLine = 12
		model := applyTo(t, New(40, 40, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, gutter, commitFrame(1))
		if model.lastFrameOutcome != renderframe.Applied {
			t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
		}
		return model.renderWindowRows(model.frames.Windows[rankWindowID])
	}
	number := func(line string) string { return strings.Fields(stripRenderedLines([]string{line})[0])[0] }
	numberStyle := func(line string) styleRun {
		return effectiveStyle(lipgloss.NewCanvas(40, 1).Compose(lipgloss.NewLayer(line)).CellAt(1, 0).Style, "", "")
	}
	for _, tc := range []struct {
		name        string
		style       byte
		header      string
		plainCursor string
	}{
		{"hybrid", 0, "11", "13"},
		{"relative", 2, "2", "0"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			plain, folded := render(plainFile, tc.style), render(foldedShape, tc.style)
			// Line 5 is rank 5 in both stores, the header is rank 10, and line 22 is rank 22 in the plain file and rank 12 in the folded one.
			if got := strings.Join([]string{number(plain[5]), number(plain[12]), number(plain[22])}, " "); got != "7 "+tc.plainCursor+" 10" {
				t.Fatalf("plain numbers for lines 5, 12 and 22 = %s, want 7 %s 10", got, tc.plainCursor)
			}
			if got := strings.Join([]string{number(folded[5]), number(folded[10]), number(folded[12])}, " "); got != "7 "+tc.header+" 10" {
				t.Fatalf("folded numbers for line 5, the header and line 22 = %s, want 7 %s 10", got, tc.header)
			}
			// The header is styled like a plain file's cursor row, and a row away from the cursor is not.
			if numberStyle(folded[10]) != numberStyle(plain[12]) || numberStyle(folded[5]) != numberStyle(plain[5]) {
				t.Fatalf("header style %+v, want the current-row style %+v", numberStyle(folded[10]), numberStyle(plain[12]))
			}
			if tc.style == 0 && (!strings.Contains(numberStyle(folded[10]).attrs, "bold") || strings.Contains(numberStyle(folded[12]).attrs, "bold")) {
				t.Fatal("a hybrid gutter must embolden the header and only the header")
			}
		})
	}
}

// A plain file keeps line arithmetic: rank, line and the old line-based scrollbar agree.
func TestUnwrappedResidentPlainFileMatchesLineArithmetic(t *testing.T) {
	shape := frametest.PlainShape(20)
	rows := frametest.ShapeRows(1, shape...)
	for _, anchor := range []uint32{0, 7, 16, 19} {
		t.Run(fmt.Sprintf("anchor %d", anchor), func(t *testing.T) {
			model := rankModel(t, rankWindow(rows, anchor, 0))
			window := model.frames.Windows[rankWindowID]
			if bounds := rankBounds(t, model); bounds.anchor != int(anchor) || rankTop(model) != int(anchor) {
				t.Fatalf("anchor rank = %d top = %d, want line %d", bounds.anchor, rankTop(model), anchor)
			}
			// The scrollbar the line-based formula drew before.
			total, top := int(window.Geometry.TotalLines), int(window.Scroll.VisibleStartLine)
			thumbSize := max(rankViewport*rankViewport/total, 1)
			thumbTop := min(top*rankViewport/total, rankViewport-thumbSize)
			if got := model.computeScrollbar(window, rankViewport, rankTop(model)); got != (scrollbarState{active: true, thumbTop: thumbTop, thumbBot: thumbTop + thumbSize}) {
				t.Fatalf("scrollbar = %+v, want the line-based thumb at %d", got, thumbTop)
			}
			step := 1
			if anchor >= 16 {
				step = -1
			}
			rankScroll(&model, step)
			storeOf, lineOf := frametest.ReferenceVisible(shape)
			assertRankPointer(t, model, storeOf, lineOf, int(anchor), int(anchor)+step)

			// Scroll-past-end: the last line can come to the top, as before.
			rankScroll(&model, 100)
			if row, _ := model.windowRow(window, rankTop(model)); rankTop(model) != 19 || row.BufferLine != 19 {
				t.Fatalf("fling down stopped at rank %d line %d, want 19", rankTop(model), row.BufferLine)
			}
		})
	}
}
