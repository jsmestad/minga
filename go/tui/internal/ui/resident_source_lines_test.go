package ui

import (
	"fmt"
	xansi "github.com/charmbracelet/x/ansi"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/frame/frametest"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"strings"
	"testing"
)

func TestResidentFrameRejectsCountMismatch(t *testing.T) {
	content := residentWindowCommand(7, 1, 3, protocol.CommandWindowContent)
	content.Window.Rows[1].Kind = protocol.WindowRowFoldStart
	content.Window.Geometry.TotalLines = 5
	model := applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Rejected {
		t.Fatal("a store whose counts sum short of total_lines was published")
	}
	content.Window.Geometry.TotalLines = 3
	model = applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatal("a store whose counts sum to total_lines was rejected")
	}
	// An unwrapped fold header that stands for its hidden lines is the version 65 shape, and version 66 rejects it.
	content.Window.Rows[1].SourceLines, content.Window.Geometry.TotalLines = 3, 5
	model = applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Rejected {
		t.Fatal("an unwrapped fold header standing for more than its own line was published")
	}
}

// The gutter entry and the line number sit on a group's count-bearing row: a fold header gets its own line, and virtual rows get none.
func TestResidentGutterUsesCountBearingRows(t *testing.T) {
	const windowID, epoch = 7, 1
	// A fold over lines 1 to 3 keeps the row below its header and hides lines 2 and 3.
	shape := []frametest.ShapeRow{frametest.V(), frametest.N(), frametest.F(1), frametest.V(), frametest.H(), frametest.H(), frametest.N()}
	rows := frametest.ShapeRows(1, shape...)
	content := protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
		ID: windowID, ContentEpoch: epoch, Rows: rows, ResidentRows: true, GeometrySet: true,
		HiddenRows: frametest.HiddenRanges(shape), HiddenRowsSet: true,
		Geometry: protocol.PaneGeometry{ContentRect: protocol.Rect{Width: 24, Height: 5}, ViewportRows: 5, TotalLines: 5, TotalVisualRows: 7},
	}}
	gutter := residentGutterCommand(windowID, epoch, 5, false, nil)
	gutter.Chrome.WindowGutter.ContentHeight = 5
	// Absolute numbers, so each row shows its own source line plus one.
	gutter.Chrome.WindowGutter.LineNumberStyle = 1
	model := applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, gutter, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatal("frame rejected")
	}
	lines := model.renderWindowRows(model.frames.Windows[windowID])
	want := []string{"", "1", "2", "", "5"}
	for i, number := range want {
		fields := strings.Fields(xansi.Strip(lines[i]))
		got := ""
		if len(fields) > 0 && fields[0] != "row" {
			got = fields[0]
		}
		if got != number {
			t.Fatalf("row %d gutter = %q, want %q (line %q)", i, got, number, xansi.Strip(lines[i]))
		}
	}
}

// Two folds trade a line, so the total and the retained gutter stay the same.
// Every line keeps its row; the second fold's header moves down one row and the hidden list changes, and the painted numbers must follow the list.
func TestResidentRowBetweenFoldsRepaintsItsMovedLine(t *testing.T) {
	const windowID, epoch = 7, 1
	before := frametest.FoldShape(frametest.FoldShape(frametest.PlainShape(10), 1, 4), 6, 8)
	after := frametest.FoldShape(frametest.FoldShape(frametest.PlainShape(10), 1, 5), 7, 8)
	rows := frametest.ShapeRows(1, before...)
	geometry := protocol.PaneGeometry{ContentRect: protocol.Rect{Width: 24, Height: 5}, ViewportRows: 5, TotalLines: 10, TotalVisualRows: 10}
	content := protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
		ID: windowID, ContentEpoch: epoch, Rows: rows, ResidentRows: true, GeometrySet: true, Geometry: geometry,
		HiddenRows: frametest.HiddenRanges(before), HiddenRowsSet: true,
	}}
	gutter := residentGutterCommand(windowID, epoch, 10, false, nil)
	gutter.Chrome.WindowGutter.ContentHeight = 5
	gutter.Chrome.WindowGutter.LineNumberStyle = 1
	model := applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, gutter, commitFrame(1))
	numbers := func() []string {
		var out []string
		for _, line := range model.renderWindowRows(model.frames.Windows[windowID]) {
			out = append(out, strings.Fields(xansi.Strip(line))[0])
		}
		return out
	}
	if got := fmt.Sprint(numbers()); got != "[1 2 6 7 10]" {
		t.Fatalf("first frame numbers = %s", got)
	}
	// The first header keeps its text and gets a new hash; line 6 opens and line 7 becomes the second header.
	grown, opened, header := rows[1], rows[6], rows[7]
	grown.ContentHash = 500
	opened.Kind, opened.ContentHash, opened.ID = frametest.Normal, 600, 600
	header.Kind, header.ContentHash, header.ID = frametest.FoldStart, 700, 700
	delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: windowID, ContentEpoch: epoch, GeometrySet: true, Geometry: geometry,
		HiddenRows: frametest.HiddenRanges(after), HiddenRowsSet: true,
		RowSplicesSet: true, BaseRowCount: 10, ResultRowCount: 10, RowSplices: []protocol.WindowRowSplice{
			{StartIndex: 1, DeleteCount: 1, InsertRows: []protocol.WindowRow{grown}},
			{StartIndex: 6, DeleteCount: 2, InsertRows: []protocol.WindowRow{opened, header}},
		},
	}}
	retained := residentGutterCommand(windowID, epoch, 10, true, nil)
	retained.Chrome.WindowGutter.ContentHeight = 5
	retained.Chrome.WindowGutter.LineNumberStyle = 1
	model = applyTo(t, model, beginFrame(2, 1), delta, retained, commitFrame(2))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatal("frame rejected")
	}
	if got := fmt.Sprint(numbers()); got != "[1 2 7 8 10]" {
		t.Fatalf("second frame numbers = %s, want [1 2 7 8 10]", got)
	}
}

// A wrapped store that begins with a virtual row and holds a fold with continuations passes the whole frame transaction.
func TestWrappedResidentFrameAcceptsFoldsAndLeadingVirtualRows(t *testing.T) {
	window := wrappedTestWindow(3, 1, 2, 1)
	// Line 1's group becomes a fold over lines 1 to 3 that keeps its continuation.
	window.Rows[1].Kind, window.Rows[1].SourceLines = protocol.WindowRowFoldStart, 3
	window.Rows = append(frametest.ShapeRows(100, frametest.V()), window.Rows...)
	window.Geometry.TotalLines, window.Geometry.TotalVisualRows = 5, uint32(len(window.Rows))
	window.Scroll.VisibleEndLine, window.Scroll.OverscanEndLine = 5, 5
	gutter := residentGutterCommand(7, 9, 5, false, nil)
	gutter.Chrome.WindowGutter.LineNumberStyle = 1
	model := applyTo(t, New(20, 8, nil), beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, wrappedTestSemantics(window), gutter, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatal("a valid wrapped store with a fold and a leading virtual row was rejected")
	}
	store := model.frames.Rows[7]
	if got := fmt.Sprint(store.LineGroupStart(0), store.LineCountRank(0), store.LineCountRank(3), store.LineGroupStart(4)); got != "0 1 2 4" {
		t.Fatalf("line ranks = %s, want 0 1 2 4", got)
	}

	window.Geometry.TotalLines = 3
	model = applyTo(t, New(20, 8, nil), beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, wrappedTestSemantics(window), commitFrame(1))
	if model.lastFrameOutcome != renderframe.Rejected {
		t.Fatal("a wrapped store that counts rows instead of source lines was published")
	}
}
