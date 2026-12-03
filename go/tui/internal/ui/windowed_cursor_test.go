package ui

import (
	"testing"

	"github.com/getminga/minga/go/tui/internal/protocol"
)

// windowedCursorFixture is a window committed as a windowed payload: no resident rows and no resident semantics.
// The BEAM sends one for the first frame of a newly eligible window (first paint, then promote) and for a document over the resident limit.
func windowedCursorFixture(visible bool) Model {
	rows := make([]protocol.WindowRow, 4)
	for i := range rows {
		rows[i] = protocol.WindowRow{ID: uint64(i + 1), BufferLine: uint32(i), ContentHash: uint32(i + 11), SourceLines: 1, Text: "row text"}
	}
	window := protocol.WindowContent{
		ID: 2, ContentEpoch: 3, CursorShape: 0, CursorVisible: visible, CursorRow: 2, CursorCol: 5,
		Rows: rows, GeometrySet: true,
		Geometry: protocol.PaneGeometry{WindowID: 2, ContentRect: protocol.Rect{Col: 6, Width: 20, Height: 4}, TextRect: protocol.Rect{Col: 6, Width: 20, Height: 4}, ViewportRows: 4, TotalLines: 4, TotalVisualRows: 4},
	}
	model := New(40, 10, nil)
	model.putWindow(window)
	return model
}

func TestWindowedWindowDrawsTheCursorItsHeaderCarries(t *testing.T) {
	model := windowedCursorFixture(true)
	if model.residentSemanticsFor(model.frames.Windows[2]) != nil {
		t.Fatal("the fixture must have no resident semantics")
	}
	cursor := model.View().Cursor
	if cursor == nil {
		t.Fatal("a windowed window lost the cursor its header carries")
	}
	if cursor.X != 6+5 || cursor.Y != model.layout.grid.Y+2 {
		t.Fatalf("windowed cursor at %d,%d, want %d,%d", cursor.X, cursor.Y, 6+5, model.layout.grid.Y+2)
	}
}

func TestWindowedWindowHidesTheCursorItsHeaderHides(t *testing.T) {
	model := windowedCursorFixture(false)
	if cursor := model.View().Cursor; cursor != nil {
		t.Fatalf("a hidden header cursor was drawn: %+v", cursor)
	}
}
