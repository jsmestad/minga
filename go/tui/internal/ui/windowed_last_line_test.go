package ui

import (
	"github.com/getminga/minga/go/tui/internal/protocol"
	"testing"
)

// A windowed payload that reaches the end of the document finds the last line of text from its rows. When a closed fold
// ends on the line before the empty last line, the fold's header carries it, as FoldMap.buffer_to_visible/2 decides on
// the BEAM, so a scroll stops on the header instead of one row further, on the empty line alone.
func TestWindowedLastTextLineRankFindsAFoldEndingOnTheLastLineOfText(t *testing.T) {
	row := func(line int, kind byte, text string) protocol.WindowRow {
		return protocol.WindowRow{Kind: kind, SourceLines: 1, ID: uint64(line + 1), BufferLine: uint32(line), Text: text}
	}
	payload := func(rows ...protocol.WindowRow) protocol.WindowContent {
		return protocol.WindowContent{ID: 7, Rows: rows, GeometrySet: true, Geometry: protocol.PaneGeometry{TotalLines: 61, ViewportRows: 3}}
	}
	model := New(20, 8, make(chan []byte, 1))
	cases := []struct {
		name   string
		window protocol.WindowContent
		want   int
	}{
		{"a fold over lines 50 to 59, then the empty line 60", payload(
			row(48, protocol.WindowRowNormal, "line 48"), row(49, protocol.WindowRowNormal, "line 49"),
			row(50, protocol.WindowRowFoldStart, "fold 50"), row(60, protocol.WindowRowNormal, "")), 2},
		{"line 59, then the empty line 60", payload(
			row(58, protocol.WindowRowNormal, "line 58"), row(59, protocol.WindowRowNormal, "line 59"),
			row(60, protocol.WindowRowNormal, "")), 1},
		{"a last line of text", payload(
			row(58, protocol.WindowRowNormal, "line 58"), row(59, protocol.WindowRowNormal, "line 59"),
			row(60, protocol.WindowRowNormal, "line 60")), 2},
	}
	for _, tc := range cases {
		if got := model.lastTextLineRank(tc.window); got != tc.want {
			t.Errorf("%s: last line of text at rank %d, want %d", tc.name, got, tc.want)
		}
	}
}
