package ui

import (
	"fmt"
	"math/rand"
	"strings"
	"testing"

	xansi "github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// randomHiddenList draws a store size and a valid 0x0D list for it: ranges start after row 0, ascend, and leave a visible row between two ranges.
func randomHiddenList(random *rand.Rand) (int, []protocol.HiddenRowRange) {
	storeCount := random.Intn(200)
	var ranges []protocol.HiddenRowRange
	for index := 1; index < storeCount; {
		index += random.Intn(6)
		if index >= storeCount || random.Intn(3) == 0 {
			index++
			continue
		}
		count := 1 + random.Intn(min(storeCount-index, 12))
		ranges = append(ranges, protocol.HiddenRowRange{StartRow: uint32(index), RowCount: uint32(count)})
		index += count + 1
	}
	return storeCount, ranges
}

// bruteForceHidden marks every hidden row and lists the visible ones in order.
func bruteForceHidden(storeCount int, ranges []protocol.HiddenRowRange) (hidden []bool, visible []int) {
	hidden = make([]bool, storeCount)
	for _, r := range ranges {
		for index := int(r.StartRow); index < int(r.StartRow+r.RowCount); index++ {
			hidden[index] = true
		}
	}
	for index, isHidden := range hidden {
		if !isHidden {
			visible = append(visible, index)
		}
	}
	return hidden, visible
}

func TestHiddenRowsProjectionMatchesABruteForceWalk(t *testing.T) {
	random := rand.New(rand.NewSource(4388))
	for trial := 0; trial < 500; trial++ {
		storeCount, ranges := randomHiddenList(random)
		projection := newHiddenRows(ranges)
		hidden, visible := bruteForceHidden(storeCount, ranges)
		name := fmt.Sprintf("trial %d store %d ranges %v", trial, storeCount, ranges)
		if err := projection.validate(storeCount); err != nil {
			t.Fatalf("%s: a list inside the store was rejected: %v", name, err)
		}
		if got := storeCount - projection.hiddenCount(); got != len(visible) {
			t.Fatalf("%s: visible count %d, want %d", name, got, len(visible))
		}
		for rank, index := range visible {
			if got := projection.indexOf(rank); got != index {
				t.Fatalf("%s: rank %d maps to store index %d, want %d", name, rank, got, index)
			}
			if got, ok := projection.rankOf(index); !ok || got != rank {
				t.Fatalf("%s: store index %d has rank %d ok=%v, want %d", name, index, got, ok, rank)
			}
		}
		// Past the last visible row the ranks continue past the store's end.
		if got := projection.indexOf(len(visible) + 2); got != storeCount+2 {
			t.Fatalf("%s: rank past the end maps to %d, want %d", name, got, storeCount+2)
		}
		next := 0
		for index := 0; index < storeCount; index++ {
			if projection.hidden(index) != hidden[index] {
				t.Fatalf("%s: store index %d hidden = %v, want %v", name, index, projection.hidden(index), hidden[index])
			}
			if _, ok := projection.rankOf(index); ok == hidden[index] {
				t.Fatalf("%s: store index %d has a rank while hidden, or none while visible", name, index)
			}
			// rankAtOrAfter is the rank of the first visible row at or after the index.
			for next < len(visible) && visible[next] < index {
				next++
			}
			if got := projection.rankAtOrAfter(index); got != next {
				t.Fatalf("%s: rank at or after %d = %d, want %d", name, index, got, next)
			}
			if start, ok := projection.rangeStart(index); ok != hidden[index] || (ok && (start == 0 || hidden[start-1] || !hidden[start])) {
				t.Fatalf("%s: range start of %d = %d ok=%v", name, index, start, ok)
			}
		}
		for probe := 0; probe < 10 && len(visible) > 0; probe++ {
			rank, count := random.Intn(len(visible)), 1+random.Intn(len(visible))
			var got []int
			for _, run := range projection.runs(rank, count) {
				if run.count <= 0 {
					t.Fatalf("%s: empty run %+v", name, run)
				}
				for index := run.start; index < run.start+run.count; index++ {
					got = append(got, index)
				}
			}
			want := append([]int(nil), visible[rank:min(rank+count, len(visible))]...)
			for extra := len(want); extra < count; extra++ {
				want = append(want, storeCount+extra-(len(visible)-rank))
			}
			if fmt.Sprint(got) != fmt.Sprint(want) {
				t.Fatalf("%s: runs(%d, %d) cover %v, want %v", name, rank, count, got, want)
			}
		}
	}
}

func TestHiddenRowsListMustEndInsideTheStore(t *testing.T) {
	projection := newHiddenRows([]protocol.HiddenRowRange{{StartRow: 2, RowCount: 3}})
	if projection.validate(5) != nil || projection.validate(4) == nil {
		t.Fatal("a list ending at the store's end must pass and one past it must fail")
	}
	if newHiddenRows(nil).digest == projection.digest || newHiddenRows([]protocol.HiddenRowRange{{StartRow: 2, RowCount: 4}}).digest == projection.digest {
		t.Fatal("two different lists share a digest")
	}
}

const foldWindowID, foldEpoch, foldViewport = 7, 3, 6

// foldWindow is an unwrapped resident window over a shape, anchored at a line.
func foldWindow(shape []shapeRow, anchorTop uint32) protocol.WindowContent {
	rows := shapeRows(1, shape...)
	_, _, countRow := referenceLines(rows)
	lines := uint32(len(countRow))
	return protocol.WindowContent{
		ID: foldWindowID, ContentEpoch: foldEpoch, Rows: rows, ResidentRows: true, GeometrySet: true,
		HiddenRows: hiddenRanges(shape), HiddenRowsSet: true,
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
func foldDelta(window protocol.WindowContent, after []shapeRow, index int) protocol.Command {
	row := shapeRows(1, after...)[index]
	row.ContentHash += 1_000_000
	return protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: foldWindowID, ContentEpoch: foldEpoch, GeometrySet: true, Geometry: window.Geometry, ScrollSet: true, Scroll: window.Scroll,
		HiddenRows: hiddenRanges(after), HiddenRowsSet: true,
		RowSplicesSet: true, BaseRowCount: uint32(len(after)), ResultRowCount: uint32(len(after)),
		RowSplices: []protocol.WindowRowSplice{{StartIndex: uint32(index), DeleteCount: 1, InsertRows: []protocol.WindowRow{row}}},
	}}
}

func paintedTexts(model Model) []string {
	lines := stripRenderedLines(model.renderWindowRows(model.windows[foldWindowID]))
	for i, line := range lines {
		// The row text is two words; the scrollbar cell follows it.
		lines[i] = strings.Join(strings.Fields(line)[:2], " ")
	}
	return lines
}

// Closing and opening a 10,000-line fold changes one row and the list. Nothing visits the hidden rows: the splice touches two rows, and the paint draws only the viewport.
func TestTogglingATenThousandLineFoldDoesNoPerRowWork(t *testing.T) {
	const lines, first, last = 10_050, 20, 10_019
	open := plainShape(lines)
	closed := foldShape(open, first, last)
	window := foldWindow(open, 18)
	// The committed paint is the subject here; TestFoldRevealOfATenThousandRowFoldFetchesOnlyTheViewport covers the reveal.
	model := applyTo(t, withoutMotion(New(40, 12, nil)), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeApplied {
		t.Fatalf("keyframe was not applied: %v", model.lastFrameOutcome)
	}
	toggle := func(seq uint32, after []shapeRow) {
		t.Helper()
		model.renderWork.reset()
		model = applyTo(t, model, beginFrame(seq, seq-1), foldDelta(window, after, first), commitFrame(seq))
		if model.lastFrameOutcome != frameOutcomeApplied {
			t.Fatalf("toggle frame was not applied: %v", model.lastFrameOutcome)
		}
		if work := *model.renderWork; work.rowsFetched != 2 || work.rowChunksTouched != 1 {
			t.Fatalf("toggle store work = %+v, want one deleted and one inserted row", work)
		}
		model.renderWork.reset()
		model.renderWindowRows(model.windows[foldWindowID])
		if visits := model.renderWork.editorRowVisits; visits != foldViewport {
			t.Fatalf("paint visited %d rows, want the %d-row viewport", visits, foldViewport)
		}
	}

	toggle(2, closed)
	store := model.residentRows[foldWindowID]
	if store.count() != lines || store.visibleCount() != lines-(last-first) {
		t.Fatalf("closed store = %d rows, %d visible", store.count(), store.visibleCount())
	}
	// The paint fetches two runs, the rows before the fold and the rows after it, and never the hidden ones.
	if runs := store.hidden.runs(18, foldViewport); fmt.Sprint(runs) != fmt.Sprint([]visibleRun{{18, 3}, {last + 1, 3}}) {
		t.Fatalf("paint runs = %v", runs)
	}
	if got := paintedTexts(model); fmt.Sprint(got) != fmt.Sprint([]string{"row 19", "row 20", "row 21", "row 10021", "row 10022", "row 10023"}) {
		t.Fatalf("closed paint = %q, want the header then the row after the fold", got)
	}

	toggle(3, open)
	if store := model.residentRows[foldWindowID]; store.visibleCount() != lines || !store.hidden.empty() {
		t.Fatal("opening the fold left hidden rows")
	}
	if got := paintedTexts(model); got[3] != "row 22" {
		t.Fatalf("open paint = %q, want line 21 after the header line", got)
	}
}

// Below a closed fold every presentation quantity counts visible rows, while the BEAM still names rows by store index.
func TestPresentationBelowAFoldCountsVisibleRows(t *testing.T) {
	// 40 lines with a fold over lines 5 to 24: 21 visible rows.
	shape := foldShape(plainShape(40), 5, 24)
	window := foldWindow(shape, 30)
	window.Geometry.TextRect.Col = 2
	semantics := wrappedTestSemantics(window)
	// The cursor is store row 32, line 32, which is visible rank 13.
	semantics.ResidentSemantics.Cursor = protocol.ResidentCursor{Eligible: true, Row: 32, Col: 4}
	lease := protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: foldWindowID, PresentationID: 70}}
	model := applyTo(t, New(40, 12, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, semantics, lease, commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeApplied {
		t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
	}
	committed := model.windows[foldWindowID]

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
	if model.lastFrameOutcome != frameOutcomeApplied || model.residentCursor() != nil {
		t.Fatalf("a cursor on a hidden row was drawn: %+v", model.residentCursor())
	}
}

// The list belongs to the store: every 0x80, A1 and A2 frame replaces it, and an overlay delta keeps it.
func TestHiddenRowsFollowTheFramesThatCarryThem(t *testing.T) {
	shape := foldShape(plainShape(12), 2, 5)
	window := foldWindow(shape, 0)
	model := applyTo(t, New(40, 12, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, commitFrame(1))
	listOf := func() string { return fmt.Sprint(committedHiddenRanges(model.residentRows[foldWindowID])) }
	if model.lastFrameOutcome != frameOutcomeApplied || listOf() != "[{3 3}]" {
		t.Fatalf("keyframe list = %s outcome %v", listOf(), model.lastFrameOutcome)
	}
	if model.windows[foldWindowID].HiddenRowsSet {
		t.Fatal("the committed window kept a second copy of the list")
	}

	overlay := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{ID: foldWindowID, ContentEpoch: foldEpoch, CursorVisible: true, CursorRow: 1}}
	model = applyTo(t, model, beginFrame(2, 1), overlay, commitFrame(2))
	if model.lastFrameOutcome != frameOutcomeApplied || listOf() != "[{3 3}]" {
		t.Fatalf("an overlay delta changed the list to %s", listOf())
	}

	// A rows delta without the section has no hidden rows.
	edit := foldDelta(window, plainShape(12), 2)
	edit.Window.HiddenRows, edit.Window.HiddenRowsSet = nil, false
	model = applyTo(t, model, beginFrame(3, 2), edit, commitFrame(3))
	if model.lastFrameOutcome != frameOutcomeApplied || listOf() != "[]" {
		t.Fatalf("a rows delta without the section kept %s", listOf())
	}

	// A viewport delta carries its own list.
	viewport := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: foldWindowID, ContentEpoch: foldEpoch, Rows: refRows(model.residentRows[foldWindowID].materialize()),
		GeometrySet: true, Geometry: window.Geometry, ScrollSet: true, Scroll: window.Scroll,
		HiddenRows: []protocol.HiddenRowRange{{StartRow: 8, RowCount: 2}}, HiddenRowsSet: true,
	}}
	model = applyTo(t, model, beginFrame(4, 3), viewport, commitFrame(4))
	if model.lastFrameOutcome != frameOutcomeApplied || listOf() != "[{8 2}]" {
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
	shape := foldShape(plainShape(12), 2, 5)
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
			if model.lastFrameOutcome != frameOutcomeApplied {
				t.Fatalf("keyframe was not applied: %v", model.lastFrameOutcome)
			}
			bad := foldWindow(shape, 0)
			mutate(&bad)
			model = applyTo(t, model, beginFrame(2, 1), protocol.Command{Kind: protocol.CommandWindowContent, Window: bad}, commitFrame(2))
			if model.lastFrameOutcome != frameOutcomeRejected {
				t.Fatalf("frame outcome %v, want rejected", model.lastFrameOutcome)
			}
			if got := fmt.Sprint(committedHiddenRanges(model.residentRows[foldWindowID])); got != "[{3 3}]" {
				t.Fatalf("a rejected frame changed the list to %s", got)
			}
		})
	}
}

// A delta header carries no store mode, so the model rejects the section against a retained store that cannot hold it.
func TestHiddenRowsOnADeltaNeedAnUnwrappedResidentStore(t *testing.T) {
	for name, window := range map[string]protocol.WindowContent{
		"windowed": {ID: foldWindowID, ContentEpoch: foldEpoch, Rows: shapeRows(1, n(), n(), n())},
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
			if model.lastFrameOutcome != frameOutcomeApplied {
				t.Fatalf("keyframe was not applied: %v", model.lastFrameOutcome)
			}
			delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
				ID: foldWindowID, ContentEpoch: foldEpoch, RowSplicesSet: true, BaseRowCount: 3, ResultRowCount: 3,
				GeometrySet: window.GeometrySet, Geometry: window.Geometry, ScrollSet: window.ScrollSet, Scroll: window.Scroll,
			}}
			// The same delta without the section commits, so only the section is at fault.
			model = applyTo(t, model, beginFrame(2, 1), delta, commitFrame(2))
			if model.lastFrameOutcome != frameOutcomeApplied {
				t.Fatalf("control delta outcome %v, want applied", model.lastFrameOutcome)
			}
			delta.Window.HiddenRowsSet = true
			model = applyTo(t, model, beginFrame(3, 2), delta, commitFrame(3))
			if model.lastFrameOutcome != frameOutcomeRejected {
				t.Fatalf("frame outcome %v, want rejected", model.lastFrameOutcome)
			}
		})
	}
}

// A fold inside the viewport moves the rows below it up the screen.
// A hover highlight names a row by its offset from the visible top, and an A9 cursorline names a store index; each must land on the row the user sees.
func TestOverlaysBelowAnInViewFoldLandOnTheirRows(t *testing.T) {
	// Lines 3 to 10 fold, so the viewport shows store rows 0 to 3, then 11 and 12.
	shape := foldShape(plainShape(20), 3, 10)
	window := foldWindow(shape, 0)
	render := func(highlights []protocol.DocumentHighlight, cursorline protocol.ResidentCursorline) []string {
		t.Helper()
		semantics := wrappedTestSemantics(window)
		semantics.ResidentSemantics.Cursorline = cursorline
		model := applyTo(t, New(40, 12, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, semantics, commitFrame(1))
		if model.lastFrameOutcome != frameOutcomeApplied {
			t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
		}
		committed := model.windows[foldWindowID]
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
	if model.lastFrameOutcome != frameOutcomeApplied {
		t.Fatalf("frame was not applied: %v", model.lastFrameOutcome)
	}
	// The diagnostic follows the group's last row, the fold header's continuation; the narrow pane shows its first letters.
	lines := stripRenderedLines(model.renderWindowRows(model.windows[7]))
	for rank, line := range lines {
		if strings.Contains(line, "bo") != (rank == 2) {
			t.Fatalf("rank %d cursor diagnostic placement is wrong: %q", rank, lines)
		}
	}
}
