package ui

import (
	"reflect"
	"strings"
	"testing"

	"charm.land/lipgloss/v2"
)

// A frame whose content fills every cell skips the compositor. It must paint the same cells and keep the same gutter
// hits as the composed frame, including a hit whose glyph is gone from its cell.
func TestFrameWithoutCompositorMatchesComposedFrame(t *testing.T) {
	model := New(10, 3, nil)
	style := lipgloss.NewStyle().Foreground(lipgloss.Color("#AABBCC")).Background(lipgloss.Color("#112233"))
	rows := []string{"▸ fold one", "  plain   ", "界 wide  x"}
	lines := make([]string, len(rows))
	for i, row := range rows {
		lines[i] = style.Render(row)
	}
	content := strings.Join(lines, "\n")
	model.gutterHits = []gutterActHit{
		{x: 0, y: 0, glyph: "▸", window: 1}, // shown
		{x: 0, y: 1, glyph: "▸", window: 1}, // replaced by a space
		{x: 1, y: 2, glyph: "x", window: 1}, // the second cell of a wide character
		{x: 9, y: 2, glyph: "x", window: 1}, // shown
		{x: 3, y: 7, glyph: "▸", window: 1}, // off the frame
	}

	fast, _, fastHits := model.composeFrameWithLayers(content, nil)
	frameFastPath = false
	composed, _, composedHits := model.composeFrameWithLayers(content, nil)
	frameFastPath = true

	if fast != content {
		t.Fatal("a frame that fills every cell was composed")
	}
	if !sameCells(fast, composed, 10, 3) {
		t.Fatal("the frame without the compositor paints different cells")
	}
	if !reflect.DeepEqual(fastHits, composedHits) {
		t.Fatalf("gutter hits = %+v, composed frame keeps %+v", fastHits, composedHits)
	}
}
