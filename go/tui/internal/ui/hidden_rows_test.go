package ui

import (
	"fmt"
	"strings"
	"testing"

	xansi "github.com/charmbracelet/x/ansi"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/frame/frametest"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const foldWindowID, foldEpoch, foldViewport = 7, 3, 6

// foldWindow is an unwrapped resident window over a shape, anchored at a line.
func foldWindow(shape []frametest.ShapeRow, anchorTop uint32) protocol.WindowContent {
	rows := frametest.ShapeRows(1, shape...)
	_, _, countRow := frametest.ReferenceLines(rows)
	lines := uint32(len(countRow))
	return protocol.WindowContent{
		ID: foldWindowID, ContentEpoch: foldEpoch, Rows: rows, ResidentRows: true, GeometrySet: true,
		HiddenRows: frametest.HiddenRanges(shape), HiddenRowsSet: true,
		Geometry: protocol.PaneGeometry{
			ContentRect:  protocol.Rect{Width: 30, Height: foldViewport},
			TextRect:     protocol.Rect{Width: 30, Height: foldViewport},
			ViewportRows: foldViewport, TotalLines: lines, TotalVisualRows: uint32(len(rows)),
		},
		ScrollSet: true,
		Scroll: protocol.ScrollPresentation{
			WindowID: foldWindowID, ContentEpoch: foldEpoch, LayoutGeneration: 1,
			AnchorTop: anchorTop, VisibleStartLine: anchorTop, OverscanEndLine: lines,
		},
	}
}

// foldDelta is an A2 frame of one row splice that carries the list of the resulting shape.
func foldDelta(window protocol.WindowContent, after []frametest.ShapeRow, index int) protocol.Command {
	row := frametest.ShapeRows(1, after...)[index]
	row.ContentHash += 1_000_000
	return protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: foldWindowID, ContentEpoch: foldEpoch, GeometrySet: true, Geometry: window.Geometry, ScrollSet: true, Scroll: window.Scroll,
		HiddenRows: frametest.HiddenRanges(after), HiddenRowsSet: true,
		RowSplicesSet: true, BaseRowCount: uint32(len(after)), ResultRowCount: uint32(len(after)),
		RowSplices: []protocol.WindowRowSplice{{StartIndex: uint32(index), DeleteCount: 1, InsertRows: []protocol.WindowRow{row}}},
	}}
}

func paintedTexts(model Model) []string {
	lines := stripRenderedLines(model.renderWindowRows(model.frames.Windows[foldWindowID]))
	for i, line := range lines {
		// The row text is two words; the scrollbar cell follows it.
		lines[i] = strings.Join(strings.Fields(line)[:2], " ")
	}
	return lines
}

// Closing and opening a 10,000-line fold changes one row and the list. Nothing visits the hidden rows: the splice touches two rows, and the paint draws only the viewport.
func TestTogglingATenThousandLineFoldDoesNoPerRowWork(t *testing.T) {
	const lines, first, last = 10_050, 20, 10_019
	open := frametest.PlainShape(lines)
	closed := frametest.FoldShape(open, first, last)
	window := foldWindow(open, 18)
	// The committed paint is the subject here; TestFoldRevealOfATenThousandRowFoldFetchesOnlyTheViewport covers the reveal.
	model := applyTo(t, withoutMotion(New(40, 12, nil)), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("keyframe was not applied: %v", model.lastFrameOutcome)
	}
	toggle := func(seq uint32, after []frametest.ShapeRow) {
		t.Helper()
		model.renderWork.reset()
		model = applyTo(t, model, beginFrame(seq, seq-1), foldDelta(window, after, first), commitFrame(seq))
		if model.lastFrameOutcome != renderframe.Applied {
			t.Fatalf("toggle frame was not applied: %v", model.lastFrameOutcome)
		}
		if work := *model.renderWork; work.rowsFetched != 2 || work.rowChunksTouched != 1 {
			t.Fatalf("toggle store work = %+v, want one deleted and one inserted row", work)
		}
		model.renderWork.reset()
		model.renderWindowRows(model.frames.Windows[foldWindowID])
		if visits := model.renderWork.editorRowVisits; visits != foldViewport {
			t.Fatalf("paint visited %d rows, want the %d-row viewport", visits, foldViewport)
		}
	}

	toggle(2, closed)
	store := model.frames.Rows[foldWindowID]
	if store.Count() != lines || store.VisibleCount() != lines-(last-first) {
		t.Fatalf("closed store = %d rows, %d visible", store.Count(), store.VisibleCount())
	}
	_, indices := store.VisibleRows(18, foldViewport)
	if fmt.Sprint(indices) != fmt.Sprint([]int{18, 19, 20, last + 1, last + 2, last + 3}) {
		t.Fatalf("paint indices = %v", indices)
	}
	if got := paintedTexts(model); fmt.Sprint(got) != fmt.Sprint([]string{"row 19", "row 20", "row 21", "row 10021", "row 10022", "row 10023"}) {
		t.Fatalf("closed paint = %q, want the header then the row after the fold", got)
	}

	toggle(3, open)
	if store := model.frames.Rows[foldWindowID]; store.VisibleCount() != lines || !store.Hidden().Empty() {
		t.Fatal("opening the fold left hidden rows")
	}
	if got := paintedTexts(model); got[3] != "row 22" {
		t.Fatalf("open paint = %q, want line 21 after the header line", got)
	}
}

// Below a closed fold every presentation quantity counts visible rows, while the BEAM still names rows by store index.
func TestPresentationBelowAFoldCountsVisibleRows(t *testing.T) {
	// 40 lines with a fold over lines 5 to 24: 21 visible rows.
	shape := frametest.FoldShape(frametest.PlainShape(40), 5, 24)
	window := foldWindow(shape, 30)
	window.Geometry.TextRect.Col = 2
	semantics := wrappedTestSemantics(window)
	// The cursor is store row 32, line 32, which is visible rank 13.
	semantics.ResidentSemantics.Cursor = protocol.ResidentCursor{Eligible: true, Row: 32, Col: 4}
	lease := protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: foldWindowID, PresentationID: 70}}
	model := applyTo(t, New(40, 12, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, semantics, lease, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
	}
	committed := model.frames.Windows[foldWindowID]

	bounds, ok := model.unwrappedResidentScroll(committed)
	if !ok || bounds.anchor != 11 || bounds.maxTop != 20 {
		t.Fatalf("scroll bounds = %+v ok=%v, want anchor rank 11 and last top 20", bounds, ok)
	}
	// 21 visible rows in a 6-row viewport: a one-cell thumb at the anchor's rank.
	if got := model.computeScrollbar(committed, foldViewport, 11); got != (scrollbarState{active: true, thumbTop: 3, thumbBot: 4}) {
		t.Fatalf("scrollbar = %+v, want rows 3 to 4", got)
	}
	cursor := model.residentCursor()
	if cursor == nil || cursor.Y != model.layout.grid.Y+2 || cursor.X != 6 {
		t.Fatalf("cursor = %+v, want two rows below the top at column 6", cursor)
	}

	// A click on the third row hits store row 32 with its id.
	assertTextTarget(t, model, model.layout.body.X+4, model.layout.body.Y+2, foldWindowID, 70, 32, 33, 4)

	// A cursor on a hidden row draws nothing.
	hiddenCursor := semantics
	hiddenCursor.ResidentSemantics.Cursor.Row = 10
	model = applyTo(t, New(40, 12, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, hiddenCursor, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied || model.residentCursor() != nil {
		t.Fatalf("a cursor on a hidden row was drawn: %+v", model.residentCursor())
	}
}

// The list belongs to the store: every 0x80, A1 and A2 frame replaces it, and an overlay delta keeps it.
func TestHiddenRowsFollowTheFramesThatCarryThem(t *testing.T) {
	shape := frametest.FoldShape(frametest.PlainShape(12), 2, 5)
	window := foldWindow(shape, 0)
	model := applyTo(t, New(40, 12, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, commitFrame(1))
	listOf := func() string { return fmt.Sprint(committedHiddenRanges(model.frames.Rows[foldWindowID])) }
	if model.lastFrameOutcome != renderframe.Applied || listOf() != "[{3 3}]" {
		t.Fatalf("keyframe list = %s outcome %v", listOf(), model.lastFrameOutcome)
	}
	if model.frames.Windows[foldWindowID].HiddenRowsSet {
		t.Fatal("the committed window kept a second copy of the list")
	}

	overlay := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{ID: foldWindowID, ContentEpoch: foldEpoch, CursorVisible: true, CursorRow: 1}}
	model = applyTo(t, model, beginFrame(2, 1), overlay, commitFrame(2))
	if model.lastFrameOutcome != renderframe.Applied || listOf() != "[{3 3}]" {
		t.Fatalf("an overlay delta changed the list to %s", listOf())
	}

	// A rows delta without the section has no hidden rows.
	edit := foldDelta(window, frametest.PlainShape(12), 2)
	edit.Window.HiddenRows, edit.Window.HiddenRowsSet = nil, false
	model = applyTo(t, model, beginFrame(3, 2), edit, commitFrame(3))
	if model.lastFrameOutcome != renderframe.Applied || listOf() != "[]" {
		t.Fatalf("a rows delta without the section kept %s", listOf())
	}

	// A viewport delta carries its own list.
	viewport := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: foldWindowID, ContentEpoch: foldEpoch, Rows: refRows(model.frames.Rows[foldWindowID].Materialize()),
		GeometrySet: true, Geometry: window.Geometry, ScrollSet: true, Scroll: window.Scroll,
		HiddenRows: []protocol.HiddenRowRange{{StartRow: 8, RowCount: 2}}, HiddenRowsSet: true,
	}}
	model = applyTo(t, model, beginFrame(4, 3), viewport, commitFrame(4))
	if model.lastFrameOutcome != renderframe.Applied || listOf() != "[{8 2}]" {
		t.Fatalf("a viewport delta list = %s outcome %v", listOf(), model.lastFrameOutcome)
	}
}

func refRows(rows []protocol.WindowRow) []protocol.WindowRow {
	refs := make([]protocol.WindowRow, len(rows))
	for i, row := range rows {
		refs[i] = protocol.WindowRow{Ref: true, ID: row.ID, ContentHash: row.ContentHash}
	}
	return refs
}

// A frame whose final store breaks rule 5 is rejected and the committed store keeps its list.
func TestHiddenRowsRejectAFinalStoreThatBreaksTheList(t *testing.T) {
	shape := frametest.FoldShape(frametest.PlainShape(12), 2, 5)
	for name, mutate := range map[string]func(*protocol.WindowContent){
		"a range runs past the store": func(w *protocol.WindowContent) {
			w.HiddenRows = []protocol.HiddenRowRange{{StartRow: 10, RowCount: 3}}
		},
		"the anchor's row is hidden": func(w *protocol.WindowContent) {
			w.Scroll.AnchorTop, w.Scroll.VisibleStartLine = 4, 4
		},
		"the list on a windowed store": func(w *protocol.WindowContent) {
			w.ResidentRows = false
		},
	} {
		t.Run(name, func(t *testing.T) {
			window := foldWindow(shape, 0)
			model := applyTo(t, New(40, 12, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, commitFrame(1))
			if model.lastFrameOutcome != renderframe.Applied {
				t.Fatalf("keyframe was not applied: %v", model.lastFrameOutcome)
			}
			bad := foldWindow(shape, 0)
			mutate(&bad)
			model = applyTo(t, model, beginFrame(2, 1), protocol.Command{Kind: protocol.CommandWindowContent, Window: bad}, commitFrame(2))
			if model.lastFrameOutcome != renderframe.Rejected {
				t.Fatalf("frame outcome %v, want rejected", model.lastFrameOutcome)
			}
			if got := fmt.Sprint(committedHiddenRanges(model.frames.Rows[foldWindowID])); got != "[{3 3}]" {
				t.Fatalf("a rejected frame changed the list to %s", got)
			}
		})
	}
}

// A delta header carries no store mode, so the model rejects the section against a retained store that cannot hold it.
func TestHiddenRowsOnADeltaNeedAnUnwrappedResidentStore(t *testing.T) {
	for name, window := range map[string]protocol.WindowContent{
		"windowed": {ID: foldWindowID, ContentEpoch: foldEpoch, Rows: frametest.ShapeRows(1, frametest.N(), frametest.N(), frametest.N())},
		"wrapped":  wrappedTestWindow(2, 1, 1, 1),
	} {
		t.Run(name, func(t *testing.T) {
			window.ID, window.ContentEpoch = foldWindowID, foldEpoch
			window.Scroll.WindowID, window.Scroll.ContentEpoch = foldWindowID, foldEpoch
			commands := []protocol.Command{beginFrame(1, 0), testThemeCommand(), {Kind: protocol.CommandWindowContent, Window: window}}
			if window.WrappedResidentRows {
				commands = append(commands, wrappedTestSemantics(window))
			}
			model := applyTo(t, New(40, 12, nil), append(commands, commitFrame(1))...)
			if model.lastFrameOutcome != renderframe.Applied {
				t.Fatalf("keyframe was not applied: %v", model.lastFrameOutcome)
			}
			delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
				ID: foldWindowID, ContentEpoch: foldEpoch, RowSplicesSet: true, BaseRowCount: 3, ResultRowCount: 3,
				GeometrySet: window.GeometrySet, Geometry: window.Geometry, ScrollSet: window.ScrollSet, Scroll: window.Scroll,
			}}
			// The same delta without the section commits, so only the section is at fault.
			model = applyTo(t, model, beginFrame(2, 1), delta, commitFrame(2))
			if model.lastFrameOutcome != renderframe.Applied {
				t.Fatalf("control delta outcome %v, want applied", model.lastFrameOutcome)
			}
			delta.Window.HiddenRowsSet = true
			model = applyTo(t, model, beginFrame(3, 2), delta, commitFrame(3))
			if model.lastFrameOutcome != renderframe.Rejected {
				t.Fatalf("frame outcome %v, want rejected", model.lastFrameOutcome)
			}
		})
	}
}

// A fold inside the viewport moves the rows below it up the screen.
// A hover highlight names a row by its offset from the visible top, and an A9 cursorline names a store index; each must land on the row the user sees.
func TestOverlaysBelowAnInViewFoldLandOnTheirRows(t *testing.T) {
	// Lines 3 to 10 fold, so the viewport shows store rows 0 to 3, then 11 and 12.
	shape := frametest.FoldShape(frametest.PlainShape(20), 3, 10)
	window := foldWindow(shape, 0)
	render := func(highlights []protocol.DocumentHighlight, cursorline protocol.ResidentCursorline) []string {
		t.Helper()
		semantics := wrappedTestSemantics(window)
		semantics.ResidentSemantics.Cursorline = cursorline
		model := applyTo(t, New(40, 12, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, semantics, commitFrame(1))
		if model.lastFrameOutcome != renderframe.Applied {
			t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
		}
		committed := model.frames.Windows[foldWindowID]
		committed.Highlights, committed.HighlightsSet = highlights, highlights != nil
		return model.renderWindowRows(committed)
	}
	changedRows := func(before, after []string) []int {
		var changed []int
		for i := range before {
			if before[i] != after[i] {
				if xansi.Strip(before[i]) != xansi.Strip(after[i]) {
					t.Fatalf("row %d changed its text: %q to %q", i, xansi.Strip(before[i]), xansi.Strip(after[i]))
				}
				changed = append(changed, i)
			}
		}
		return changed
	}
	plain := render(nil, protocol.ResidentCursorline{})
	if got := xansi.Strip(plain[4]); !strings.Contains(got, "row 12") {
		t.Fatalf("screen row 4 shows %q, want store row 11", got)
	}

	hover := render([]protocol.DocumentHighlight{{StartRow: 4, StartCol: 0, EndRow: 4, EndCol: 3, Kind: documentHighlightHover}}, protocol.ResidentCursorline{})
	if got := changedRows(plain, hover); fmt.Sprint(got) != "[4]" {
		t.Fatalf("hover on visible row 4 changed screen rows %v", got)
	}
	cursorline := render(nil, protocol.ResidentCursorline{Present: true, Row: 12, BG: 0x223344})
	if got := changedRows(plain, cursorline); fmt.Sprint(got) != "[5]" {
		t.Fatalf("cursorline on store row 12 changed screen rows %v", got)
	}
}

// A wrapped store keeps fold headers that stand for their hidden lines, with no hidden list.
// A cursor on a line inside such a fold still shows on the fold's group.
func TestWrappedFoldShowsAHiddenCursorLineOnItsGroup(t *testing.T) {
	window := wrappedTestWindow(5, 1, 2, 1)
	// Line 1's group becomes a fold over lines 1 to 3 that keeps its continuation.
	window.Rows[1].Kind, window.Rows[1].SourceLines = protocol.WindowRowFoldStart, 3
	window.Geometry.TotalLines, window.Scroll.VisibleEndLine, window.Scroll.OverscanEndLine = 5, 5, 5
	gutter := residentGutterCommand(7, 9, 5, false, nil)
	gutter.Chrome.WindowGutter.Active = true
	gutter.Chrome.WindowGutter.CursorLine = 2
	gutter.Chrome.WindowGutter.CursorDiagnostic = "boom"
	model := applyTo(t, New(40, 8, nil), beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, wrappedTestSemantics(window), gutter, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
	}
	// The diagnostic follows the group's last row, the fold header's continuation; the narrow pane shows its first letters.
	lines := stripRenderedLines(model.renderWindowRows(model.frames.Windows[7]))
	for rank, line := range lines {
		if strings.Contains(line, "bo") != (rank == 2) {
			t.Fatalf("rank %d cursor diagnostic placement is wrong: %q", rank, lines)
		}
	}
}
