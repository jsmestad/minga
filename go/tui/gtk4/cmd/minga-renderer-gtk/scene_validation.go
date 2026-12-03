package main

import (
	"fmt"

	"github.com/getminga/minga/go/tui/internal/protocol"
)

// Validate the resolved scene so a delta can retain geometry, but a replacement
// cannot inherit it from a pane it superseded. The TUI does not require it.
func validatePaneGeometry(windows map[uint16]protocol.WindowContent) error {
	for id, window := range windows {
		g := window.Geometry
		switch {
		case !window.GeometrySet:
			return fmt.Errorf("window %d is missing pane geometry", id)
		case g.WindowID != id:
			return fmt.Errorf("window %d supplied pane geometry for window %d", id, g.WindowID)
		case !paneContainsRect(g.TotalRect, g.ContentRect), !paneContainsRect(g.TotalRect, g.TextRect),
			!paneContainsRect(g.TotalRect, g.GutterRect), !paneContainsRect(g.TotalRect, g.ClipRect):
			return fmt.Errorf("window %d supplied geometry outside its pane", id)
		}
	}
	return nil
}

func paneContainsRect(pane, rect protocol.Rect) bool {
	// A narrow pane can have a zero-width text rect at its right edge; a
	// horizontal split can leave no rows above the separator in a short grid.
	return rect.Row >= pane.Row && rect.Col >= pane.Col &&
		uint32(rect.Row)+uint32(rect.Height) <= uint32(pane.Row)+uint32(pane.Height) &&
		uint32(rect.Col)+uint32(rect.Width) <= uint32(pane.Col)+uint32(pane.Width)
}
