package ui

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	renderframe "github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestTerminalGridFitsTheWholeScreen(t *testing.T) {
	out := make(chan []byte, 32)
	model := New(120, 40, out)
	if ready := model.ReadyPacket(); !bytes.Equal(ready, protocol.EncodeReady(120, 40)) {
		t.Fatalf("ready must report all screen rows: %x", ready)
	}
	assertResize := func(cols, rows uint16) {
		t.Helper()
		var resizes [][]byte
		for _, packet := range drainOutboundPackets(out) {
			if packet[0] == generated.OPResize {
				resizes = append(resizes, packet)
			}
		}
		if cols == 0 {
			if len(resizes) != 0 {
				t.Fatalf("unchanged grid emitted resize: %x", resizes)
			}
		} else if len(resizes) != 1 || !bytes.Equal(resizes[0], protocol.EncodeResize(cols, rows)) {
			t.Fatalf("resize packets = %x, want one %dx%d resize", resizes, cols, rows)
		}
	}
	resize := func(cols, rows int) {
		updated, _ := model.Update(tea.WindowSizeMsg{Width: cols, Height: rows})
		model = updated.(Model)
	}

	resize(120, 40)
	assertResize(0, 0)
	firstRow := func() {
		t.Helper()
		lines := strings.Split(renderedBody(model), "\n")
		if !strings.Contains(lines[0], "first editable row") {
			t.Fatalf("first screen row is not editable: %q", lines[0])
		}
		packet, ok := model.mousePacket(tea.MouseClickMsg(tea.Mouse{X: 7, Y: 0, Button: tea.MouseLeft}))
		if !ok || mouseRow(packet) != 0 || mouseCol(packet) != 7 {
			t.Fatalf("first-row click did not reach the matching editor cell: %x", packet)
		}
	}
	model = applyTo(t, model, beginFrame(1, 0), testThemeCommand(), protocol.Command{
		Kind: protocol.CommandWindowContent,
		Window: protocol.WindowContent{ID: 1, Rows: []protocol.WindowRow{{Text: "first editable row"}}, GeometrySet: true,
			Geometry: protocol.PaneGeometry{ContentRect: protocol.Rect{Width: 24, Height: 1}}},
	}, commitFrame(1))
	assertResize(0, 0)
	firstRow()
	resize(80, 24)
	assertResize(80, 24)
	firstRow()
	resize(80, 24)
	assertResize(0, 0)

	timeline := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiEditTimeline, Timeline: protocol.EditTimeline{Visible: true},
	}}
	placement := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiSurfaceLayout, Placements: []generated.SurfacePlacement{{
			SurfaceID: surfaceIDEditTimeline, Rect: generated.Rect{Row: 9, Width: 80, Height: 3},
		}},
	}}
	model = applyTo(t, model, beginFrame(2, 1), timelineMinibufferCommand(t, true), timeline, placement, commitFrame(2))
	assertResize(0, 0)
	if model.layout.body.Height != 9 || model.layout.timeline.Y != 9 || model.layout.footer.Y != 22 {
		t.Fatalf("timeline and minibuffer reservations must remain inside the grid: %+v", model.layout)
	}
	resize(80, 1)
	assertResize(80, 1)
	if model.layout.body.Height != 0 || len(strings.Split(renderedBody(model), "\n")) != 1 {
		t.Fatalf("one-row screen must not compose a phantom body or footer: %+v", model.layout)
	}
}

func TestTerminalFittedGridShowsLastWindowedWrappedRowAboveStatus(t *testing.T) {
	const width, height = 58, 16
	model := New(width, height, nil)
	ready := model.ReadyPacket()
	// Author the pane using the advertised primary grid, just as terminal layout
	// does. Its last row must be the last drawable screen row above the status.
	paneRows := binary.BigEndian.Uint16(ready[3:5]) - 1
	window := wrappedTestWindow(paneRows, 20)
	window.WrappedResidentRows = false
	window.Geometry.TotalVisualRows = 0
	window.Scroll.AnchorVisualRowOffset = uint16(len(window.Rows)) - paneRows
	window.Geometry.VisualRowOffset = uint32(window.Scroll.AnchorVisualRowOffset)
	window.Rows[len(window.Rows)-1].Text = "last wrapped row"
	model = applyTo(t, model, beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, commitFrame(1))
	lines := strings.Split(renderedBody(model), "\n")
	if model.lastFrameOutcome != renderframe.Applied || len(lines) != height ||
		!strings.Contains(lines[height-2], "last wrapped row") || !strings.Contains(lines[height-1], "row 1 col 1") {
		t.Fatalf("fitted grid (%d pane rows) did not display the final wrapped row and status: %q", paneRows, lines)
	}
}
