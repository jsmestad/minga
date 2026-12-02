package ui

import (
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/port"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// A footer band sits directly above the status row and command line, so the
// overlay stack must not paint a drop shadow over those rows (#3786).
func TestFooterBandOverlayLeavesRowsBelowItUnpainted(t *testing.T) {
	popup := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiFloatPopup,
		Float:  protocol.FloatPopup{Visible: true, Title: "Inspect", Lines: []string{"pid <0.1.0>"}},
	}}
	placement := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiSurfaceLayout,
		Placements: []generated.SurfacePlacement{{
			SurfaceID: surfaceIDFloatPopup, Rect: generated.Rect{Row: 15, Col: 0, Width: 80, Height: 7}, Z: 270, HitKind: 8,
		}},
	}}

	model := New(80, 24, nil)
	updated, _ := model.Update(port.PacketMsg{Commands: frame(popup, placement)})
	model = updated.(Model)

	overlay := model.overlayLayer()
	if overlay == nil {
		t.Fatal("float popup did not render over the editor")
	}
	layers := model.floatingOverlayLayers()
	if len(layers) != 1 {
		t.Fatalf("footer band painted %d layers; a shadow covers the rows below it", len(layers))
	}
	rect, ok := model.surfaceScreenRect(surfaceIDFloatPopup)
	if !ok {
		t.Fatal("placed float popup has no screen rect")
	}
	if bottom := layers[0].GetY() + layers[0].Height(); bottom > rect.Y+rect.Height {
		t.Fatalf("footer band paints row %d below its placement bottom %d", bottom, rect.Y+rect.Height)
	}
}
