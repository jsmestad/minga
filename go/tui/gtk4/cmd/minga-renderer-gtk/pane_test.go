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
