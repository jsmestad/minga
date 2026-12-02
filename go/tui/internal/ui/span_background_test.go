package ui

import (
	"strings"
	"testing"

	xansi "github.com/charmbracelet/x/ansi"

	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestSpanBackgroundTintsCellsPastRowText(t *testing.T) {
	model := New(12, 3, nil)
	const tint = 0x2C3A2C
	code := protocol.Span{StartCol: 0, EndCol: 4, FG: 0x98BE65, BG: tint}
	fill := protocol.Span{StartCol: 4, EndCol: 10, BG: tint}

	tinted := model.renderRow(protocol.WindowContent{}, protocol.WindowRow{Text: "+ ab", Spans: []protocol.Span{code, fill}}, 0, 10, false, 0)
	untinted := model.renderRow(protocol.WindowContent{}, protocol.WindowRow{Text: "+ ab", Spans: []protocol.Span{code}}, 0, 10, false, 0)

	if xansi.Strip(tinted) != xansi.Strip(untinted) || xansi.StringWidth(tinted) != 10 {
		t.Fatalf("tint must not change row text or width: %q vs %q", xansi.Strip(tinted), xansi.Strip(untinted))
	}
	if tinted == untinted {
		t.Fatal("a background span past the row text must paint its cells")
	}
	if strings.Count(xansi.Strip(tinted), " ") != 7 {
		t.Fatalf("row should keep one text space and six tinted blanks: %q", xansi.Strip(tinted))
	}
}

func TestForegroundOnlySpanPastRowTextLeavesCellsUnpainted(t *testing.T) {
	model := New(12, 3, nil)
	row := protocol.WindowRow{Text: "ab", Spans: []protocol.Span{{StartCol: 0, EndCol: 10, FG: 0x98BE65}}}
	plain := protocol.WindowRow{Text: "ab", Spans: []protocol.Span{{StartCol: 0, EndCol: 2, FG: 0x98BE65}}}

	if model.renderRow(protocol.WindowContent{}, row, 0, 10, false, 0) != model.renderRow(protocol.WindowContent{}, plain, 0, 10, false, 0) {
		t.Fatal("only a span background extends past the row text")
	}
}

// The BEAM sends bg 0 for a span with no background of its own (a syntax token on the editor surface) and a non-zero
// bg only for a deliberate fill such as a search match or review tint. The cursorline band shows under the first and
// yields to the second.
func TestCursorlineBandShowsUnderSpansWithoutTheirOwnBackground(t *testing.T) {
	model := New(12, 3, nil)
	const band = 0x414559
	const fill = 0xE5C890
	bandSGR := "48;2;65;69;89"
	fillSGR := "48;2;229;200;144"
	for _, tc := range []struct {
		name     string
		span     protocol.Span
		cursor   bool
		wantBand bool
		wantFill bool
	}{
		{"syntax token on the cursorline takes the band", protocol.Span{StartCol: 0, EndCol: 4, FG: 0xCA9EE6}, true, true, false},
		{"deliberate background wins over the band", protocol.Span{StartCol: 0, EndCol: 4, FG: 0x232634, BG: fill}, true, false, true},
		{"syntax token off the cursorline has no band", protocol.Span{StartCol: 0, EndCol: 4, FG: 0xCA9EE6}, false, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			row := model.renderRow(protocol.WindowContent{}, protocol.WindowRow{Text: "defm", Spans: []protocol.Span{tc.span}}, 0, 10, tc.cursor, band)
			// The SGR sequence written immediately before the first token cell.
			at := strings.Index(row, "md")
			token := row[strings.LastIndex(row[:at], "\x1b["):at]
			if got := strings.Contains(token, bandSGR); got != tc.wantBand {
				t.Fatalf("token cells band = %v, want %v: %q", got, tc.wantBand, row)
			}
			if got := strings.Contains(token, fillSGR); got != tc.wantFill {
				t.Fatalf("token cells fill = %v, want %v: %q", got, tc.wantFill, row)
			}
		})
	}
}
