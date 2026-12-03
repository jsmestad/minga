package main

import (
	"testing"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/diamondburned/gotk4/pkg/pangocairo"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestPresentedPointerUsesScrolledRowAndComposedBoundary(t *testing.T) {
	const text = "A🦊e\u0301中"
	canvas := cairo.CreateImageSurface(cairo.FormatARGB32, 200, 30)
	ctx := cairo.Create(canvas)
	layout := pango.NewLayout(pangocairo.CreateContext(ctx))
	layout.SetText(text)
	width, _ := layout.PixelSize()
	shown := presentedPane{
		token: 37, gutter: 40, textY: 20, horizontal: 14,
		rows: []paintedRow{{index: 605, row: protocol.WindowRow{ID: 996, Text: text}, layout: layout}},
	}
	hit, ok := shown.hit(float64(shown.gutter-shown.horizontal+width+4), 26, 20)
	if !ok || hit != (textHit{37, 605, 996, 6}) {
		t.Fatalf("hit after composed text = %+v; ok=%v", hit, ok)
	}
	if _, ok := shown.hit(float64(shown.gutter-1), 26, 20); ok {
		t.Fatal("a text hit must not claim the gutter")
	}
	if count := characterOffset(text, 3); count != 2 {
		t.Fatalf("UTF-16 offset after astral character maps to character %d, want 2", count)
	}
}

func TestTextCaretUsesVisualOrderInBidirectionalText(t *testing.T) {
	const text = "A אב B"
	surface := cairo.CreateImageSurface(cairo.FormatARGB32, 160, 30)
	cr := cairo.Create(surface)
	layout := pango.NewLayout(pangocairo.CreateContext(cr))
	layout.SetText(text)
	columns := textColumns(text)
	first, width := textCaret(layout, columns, 2, 0, 8)
	second, _ := textCaret(layout, columns, 3, 0, 8)
	if first <= second || width <= 0 {
		t.Fatalf("two right-to-left letters have x = %f, %f and width %f", first, second, width)
	}
}

func TestGutterLineNumberModes(t *testing.T) {
	for _, tc := range []struct {
		style byte
		line  uint32
		want  string
	}{
		{0, 19, "20"}, {0, 21, "2"}, {1, 21, "22"}, {2, 19, "0"}, {2, 17, "2"},
	} {
		if got := gutterNumber(tc.style, tc.line, 19); got != tc.want {
			t.Fatalf("mode %d, zero-based line %d: %s, want %s", tc.style, tc.line, got, tc.want)
		}
	}
}

func TestSelectionPaintStopsAtExclusiveEndColumn(t *testing.T) {
	for _, kind := range []byte{1, 3} {
		const text = "abc"
		surface := cairo.CreateImageSurface(cairo.FormatARGB32, 160, 30)
		cr := cairo.Create(surface)
		layout := pango.NewLayout(pangocairo.CreateContext(cr))
		layout.SetText(text)
		columns := textColumns(text)
		p := pane{window: protocol.WindowContent{Selection: protocol.Selection{Type: kind, EndCol: 1}}}
		start, end, ok := p.selectionAt(0, 0)
		if !ok {
			t.Fatalf("selection type %d was not painted", kind)
		}
		fillTextRange(cr, layout, columns, 0xffffff, start, end, 0, 0, 8, 20)
		surface.Flush()
		for col, want := range []bool{true, false} {
			x, width := textCaret(layout, columns, col, 0, 8)
			i := 5*surface.Stride() + 4*int(x+width/2)
			data := surface.Data()
			painted := data[i] != 0 || data[i+1] != 0 || data[i+2] != 0 || data[i+3] != 0
			if painted != want {
				t.Fatalf("selection type %d painted column %d: %t, want %t", kind, col, painted, want)
			}
		}
	}
}
