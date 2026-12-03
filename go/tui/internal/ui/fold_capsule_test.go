package ui

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"charm.land/lipgloss/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// Catppuccin Frappé, as the BEAM sends a closed fold's capsule and count.
const (
	foldTestText    = 0xC6D0F5
	foldTestMuted   = 0x949CBB
	foldTestCapsule = 0x4E5369
)

// foldTail returns the spans the BEAM appends to a fold header whose capsule starts at col: the capsule, then the count
// when count is not empty. Only a decoration fold has a count; a window fold's header ends with its capsule or closer.
func foldTail(col uint16, count string) []generated.Span {
	spans := []generated.Span{{StartCol: col, EndCol: col + 3, FG: foldTestText, BG: foldTestCapsule}}
	if count == "" {
		return spans
	}
	return append(spans, generated.Span{StartCol: col + 4, EndCol: col + 4 + uint16(len(count)), FG: foldTestMuted})
}

// renderFoldWindow draws one windowed pane and returns its rows as cells, writing a text grid when
// MINGA_FOLD_CAPTURE_DIR names a directory.
func renderFoldWindow(t *testing.T, name string, rows []protocol.WindowRow, entries []protocol.GutterEntry, cursor uint32, cursorRow uint16) *lipgloss.Canvas {
	t.Helper()
	model := applyTo(t, New(48, uint16(len(rows)+2), nil), beginFrame(1, 0), testThemeCommand(), commitFrame(1))
	model.frames.Gutters = map[uint16]protocol.Gutter{7: {
		WindowID: 7, ContentHeight: uint16(len(rows)), CursorLine: cursor, LineNumberStyle: 1,
		LineNumberWidth: 3, SignColWidth: 3, Entries: entries,
	}}
	model.putWindow(protocol.WindowContent{ID: 7, Rows: rows, Cursorline: protocol.Cursorline{Visible: true, Row: cursorRow, BG: 0x414559}})
	lines := model.renderWindowRows(model.frames.Windows[7])
	canvas := lipgloss.NewCanvas(48, len(lines)).Compose(lipgloss.NewLayer(strings.Join(lines, "\n")))
	if dir := os.Getenv("MINGA_FOLD_CAPTURE_DIR"); dir != "" {
		var grid strings.Builder
		for y := range lines {
			for x := 0; x < 48; x++ {
				if cell := canvas.CellAt(x, y); cell != nil && cell.Content != "" {
					grid.WriteString(cell.Content)
				}
			}
			grid.WriteString("\n")
		}
		if err := os.WriteFile(filepath.Join(dir, name+".txt"), []byte(grid.String()), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return canvas
}

func TestFoldCapsuleIsATintedThreeCellBlockBeforeItsCloser(t *testing.T) {
	header := "def merge(a, b) do  ⋯  end"
	rows := []protocol.WindowRow{
		{ID: 1, ContentHash: 1, BufferLine: 28, SourceLines: 1, Text: "@spec merge(t(), t()) :: t()"},
		{ID: 2, ContentHash: 2, BufferLine: 29, SourceLines: 7, Kind: protocol.WindowRowFoldStart, Text: header,
			Spans: append(foldTail(19, ""), generated.Span{StartCol: 23, EndCol: 26, FG: 0xCA9EE6})},
		{ID: 3, ContentHash: 3, BufferLine: 36, SourceLines: 1, Text: "@doc false"},
	}
	entries := []protocol.GutterEntry{{BufferLine: 28}, {BufferLine: 29, DisplayType: 1, FoldEndLine: 35}, {BufferLine: 36}}
	// The cursor sits on the closed header, as it does right after zc, so the capsule must keep its tint on the cursor line.
	canvas := renderFoldWindow(t, "tui-closed-fold", rows, entries, 29, 1)

	gutter := protocol.Gutter{LineNumberWidth: 3, SignColWidth: 3}
	text := gutterRenderWidth(gutter)
	if fold := canvas.CellAt(gutterFoldCell(gutter), 1); fold == nil || fold.Content != "▸" {
		t.Fatalf("the closed fold's mark is %+v; want ▸", fold)
	}
	// Number, sign, fold mark, then the padding cell before the text, as on macOS.
	if got, want := canvasRowText(canvas, 1, text+len([]rune(header))), "30  ▸ "+header; got != want {
		t.Fatalf("the closed fold's row reads %q; want %q", got, want)
	}
	for col := 0; col < 3; col++ {
		cell := canvas.CellAt(text+19+col, 1)
		if cell == nil || effectiveStyle(cell.Style, "", "").bg != "#4e5369" {
			t.Errorf("capsule cell %d is %+v; want the capsule tint", col, cell)
		}
	}
	if cell := canvas.CellAt(text+20, 1); cell == nil || cell.Content != "⋯" {
		t.Errorf("the capsule's middle cell is %+v; want ⋯", cell)
	}
	for _, col := range []int{18, 22, 23} {
		if cell := canvas.CellAt(text+col, 1); cell != nil && effectiveStyle(cell.Style, "", "").bg == "#4e5369" {
			t.Errorf("cell %d beside the capsule is tinted", col)
		}
	}
	if cell := canvas.CellAt(text+18, 1); cell == nil || effectiveStyle(cell.Style, "", "").bg != "#414559" {
		t.Errorf("the unpainted cell before the capsule is %+v; want the cursor line", cell)
	}
	// A window fold draws no count: its closer, in the closing line's colours, ends the row.
	if cell := canvas.CellAt(text+23, 1); cell == nil || effectiveStyle(cell.Style, "", "").fg != "#ca9ee6" || cell.Content != "e" {
		t.Errorf("the closer starts %+v; want e in the keyword colour", cell)
	}
	if cell := canvas.CellAt(text+27, 1); cell != nil && cell.Content != " " && cell.Content != "" {
		t.Errorf("the cell after the closer holds %q; want nothing", cell.Content)
	}
}

func TestOpenFoldShowsItsMarkOnTheCursorRowOnly(t *testing.T) {
	rows := []protocol.WindowRow{
		{ID: 1, ContentHash: 1, BufferLine: 29, SourceLines: 1, Text: "def merge(a, b) do"},
		{ID: 2, ContentHash: 2, BufferLine: 30, SourceLines: 1, Text: "  Enum.map(a, fn line ->"},
		{ID: 3, ContentHash: 3, BufferLine: 31, SourceLines: 1, Text: "    line + 1"},
		{ID: 4, ContentHash: 4, BufferLine: 32, SourceLines: 1, Text: "  end)"},
		{ID: 5, ContentHash: 5, BufferLine: 33, SourceLines: 1, Text: "end"},
	}
	entries := []protocol.GutterEntry{
		{BufferLine: 29, DisplayType: 4, FoldEndLine: 33}, {BufferLine: 30, DisplayType: 4, FoldEndLine: 32},
		{BufferLine: 31}, {BufferLine: 32}, {BufferLine: 33},
	}
	canvas := renderFoldWindow(t, "tui-open-fold-cursor", rows, entries, 29, 0)
	fold := gutterFoldCell(protocol.Gutter{LineNumberWidth: 3, SignColWidth: 3})
	if cell := canvas.CellAt(fold, 0); cell == nil || cell.Content != "▾" {
		t.Fatalf("the cursor row's open fold shows %+v; want ▾", cell)
	}
	if cell := canvas.CellAt(fold, 1); cell == nil || cell.Content != " " {
		t.Fatalf("an open fold off the cursor row shows %+v; want a blank cell", cell)
	}
}

func TestDecorationFoldRowStartsWithItsCapsule(t *testing.T) {
	rows := []protocol.WindowRow{
		{ID: 1, ContentHash: 1, BufferLine: 4, SourceLines: 1, Text: "Read lib/minga/fold.ex"},
		{ID: 2, ContentHash: 2, BufferLine: 5, SourceLines: 7, Kind: protocol.WindowRowFoldStart, Text: " ⋯  6 lines", Spans: foldTail(0, "6 lines")},
		{ID: 3, ContentHash: 3, BufferLine: 12, SourceLines: 1, Text: "Done."},
	}
	entries := []protocol.GutterEntry{{BufferLine: 4}, {BufferLine: 5, DisplayType: 1, FoldEndLine: 11}, {BufferLine: 12}}
	canvas := renderFoldWindow(t, "tui-decoration-fold", rows, entries, 12, 2)
	text := gutterRenderWidth(protocol.Gutter{LineNumberWidth: 3, SignColWidth: 3})
	if cell := canvas.CellAt(text, 1); cell == nil || effectiveStyle(cell.Style, "", "").bg != "#4e5369" {
		t.Fatalf("the decoration fold's first cell is %+v; want the capsule tint", cell)
	}
}

// canvasRowText reads the first width cells of a canvas row as text.
func canvasRowText(canvas *lipgloss.Canvas, y, width int) string {
	var row strings.Builder
	for x := 0; x < width; x++ {
		if cell := canvas.CellAt(x, y); cell != nil {
			row.WriteString(cell.Content)
		}
	}
	return row.String()
}
