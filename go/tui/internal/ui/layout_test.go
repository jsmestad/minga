package ui

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestTerminalGridReportsCommittedHeaderFit(t *testing.T) {
	out := make(chan []byte, 32)
	model := New(100, 16, out)
	if ready := model.ReadyPacket(); !bytes.Equal(ready, protocol.EncodeReady(100, 15)) {
		t.Fatalf("ready must exclude the startup title row: %x", ready)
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

	resize(100, 16)
	assertResize(0, 0)
	workspaces := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiWorkspaces, Spaces: protocol.WorkspaceBar{Spaces: []protocol.Workspace{{ID: 1, Label: "one"}, {ID: 2, Label: "two"}}},
	}}
	model = applyTo(t, model, beginFrame(1, 0), testThemeCommand(), workspaces)
	assertResize(0, 0) // Uncommitted chrome cannot change the measured grid.
	model = applyTo(t, model, commitFrame(1))
	assertResize(0, 0) // The workspace row replaces the title rather than expanding the header.
	if model.layout.grid.Y != 1 || model.layout.body.Height != 14 || model.layout.footer.Y != 15 {
		t.Fatalf("one header row plus explicit footer does not fit 16 screen rows: %+v", model.layout)
	}

	resize(99, 16)
	assertResize(99, 15)
	resize(99, 16)
	assertResize(0, 0)

	timeline := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiEditTimeline, Timeline: protocol.EditTimeline{Visible: true},
	}}
	placement := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiSurfaceLayout, Placements: []generated.SurfacePlacement{{
			SurfaceID: surfaceIDEditTimeline, Rect: generated.Rect{Row: 9, Width: 99, Height: 3},
		}},
	}}
	model = applyTo(t, model, beginFrame(2, 1), timelineMinibufferCommand(t, true), timeline, placement, commitFrame(2))
	assertResize(0, 0)
	if model.layout.body.Height != 9 || model.layout.timeline.Y != 10 || model.layout.footer.Y != 14 {
		t.Fatalf("timeline and minibuffer reservations must remain inside the grid: %+v", model.layout)
	}
	resize(99, 1)
	assertResize(99, 1)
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
