package ui

import (
	"bytes"
	"fmt"
	"slices"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
)

func outputDrawerFixture() generated.GuiOutputDrawerFields {
	return generated.GuiOutputDrawerFields{
		Offer: 42, StreamInstance: 7, Focused: 1, Title: "Warnings", LevelMask: 12, SubsystemMask: 255,
		Follow: 1, HeightPercent: 30, ReplaceRows: 1, FirstRetainedID: 5, SelectedID: 11,
		Rows: []generated.OutputDrawerRow{
			{ID: 5, Level: 2, Subsystem: 1, Text: "Service needs a newer version"},
			{ID: 11, Level: 3, Subsystem: 0, HasSource: 1, Text: "Format failed"},
		},
	}
}

func outputDrawerModel(width, height uint16, out chan<- []byte) Model {
	m := New(width, height, out)
	const treeWidth = 24
	m.chrome[generated.OPGuiFileTree] = protocol.ChromePayload{Tree: protocol.FileTree{Visible: true, Width: treeWidth}}
	m.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 18}}
	m.surfacePlacements = []generated.SurfacePlacement{{
		SurfaceID: surfaceIDOutputDrawer, Z: 175,
		Rect: generated.Rect{Row: height - 10, Width: width - treeWidth, Height: 7},
	}}
	m.output.apply(outputDrawerFixture())
	m.layout = m.computeLayout()
	m.viewport.SetHeight(m.layout.body.Height)
	m.viewport.SetContent(m.composeBody())
	return m
}

func outputDrawerCommand(fields generated.GuiOutputDrawerFields) protocol.Command {
	return protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiOutputDrawer, OutputDrawer: fields}}
}

func applyOutputDrawerFrame(t *testing.T, m Model, seq, base uint32, fields generated.GuiOutputDrawerFields) Model {
	t.Helper()
	commands := []protocol.Command{beginFrame(seq, base)}
	if base == 0 {
		commands = append(commands, testThemeCommand())
	}
	m = applyTo(t, m, append(commands, outputDrawerCommand(fields), commitFrame(seq))...)
	assertOutputFrameCommitted(t, m, seq)
	return m
}

func assertOutputFrameCommitted(t *testing.T, m Model, seq uint32) {
	t.Helper()
	if m.frames.Sequence() != seq || m.protocolError != "" {
		t.Fatalf("output frame %d did not commit: last committed %d, protocol error %q", seq, m.frames.Sequence(), m.protocolError)
	}
}

func TestOutputDrawerCommittedReplacementAppendAndPruning(t *testing.T) {
	m := outputDrawerModel(80, 24, nil)
	initial := outputDrawerFixture()
	initial.Rows = []generated.OutputDrawerRow{
		{ID: 5, Text: "oldest"}, {ID: 11, Text: "held row"}, {ID: 14, Text: "selected"}, {ID: 20, Text: "tail"},
	}
	initial.Follow, initial.SelectedID, initial.AnchorID = 0, 14, 11
	m = applyOutputDrawerFrame(t, m, 1, 0, initial)

	appendFrame := initial
	appendFrame.ReplaceRows, appendFrame.FirstRetainedID = 0, 11
	appendFrame.Rows = []generated.OutputDrawerRow{{ID: 24, Text: "new entry"}}
	staged, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{beginFrame(2, 1), outputDrawerCommand(appendFrame)}})
	m = staged.(Model)
	if m.output.Rows[0].ID != 5 {
		t.Fatal("uncommitted output frame mutated retained rows")
	}
	committed, _ := m.Update(port.PacketMsg{Commands: []protocol.Command{commitFrame(2)}})
	m = committed.(Model)
	assertOutputFrameCommitted(t, m, 2)
	assertOutputRows(t, m, 11, 14, 20, 24)
	if m.output.anchor != 11 {
		t.Fatalf("append moved held viewport to %d", m.output.anchor)
	}

	appendFrame.Rows, appendFrame.FirstRetainedID, appendFrame.AnchorID = nil, 14, 14
	m = applyOutputDrawerFrame(t, m, 3, 2, appendFrame)
	assertOutputRows(t, m, 14, 20, 24)
	if m.output.anchor != 14 {
		t.Fatalf("zero-row append did not clamp expired anchor to oldest: %d", m.output.anchor)
	}

	replaceFrame := initial
	replaceFrame.Rows = []generated.OutputDrawerRow{{ID: 14, Text: "complete keyframe"}, {ID: 31, Text: "keyframe tail"}}
	replaceFrame.FirstRetainedID, replaceFrame.AnchorID = 14, 14
	m = applyOutputDrawerFrame(t, m, 4, 0, replaceFrame)
	assertOutputRows(t, m, 14, 31)
	if m.output.Rows[0].Text != "complete keyframe" || m.output.anchor != 14 {
		t.Fatalf("keyframe did not replace content and preserve reading: %+v", m.output)
	}
	m = applyOutputDrawerFrame(t, m, 5, 4, generated.GuiOutputDrawerFields{})
	assertOutputRows(t, m)
	if m.output.Offer != 0 || m.output.anchor != 0 || m.presentOutputDrawer().layer != nil {
		t.Fatal("closed output drawer retained a paint or row base")
	}
	m = applyOutputDrawerFrame(t, m, 6, 5, appendFrame)
	assertOutputRows(t, m)
	if m.output.Offer != 0 {
		t.Fatal("a stale append resurrected a closed drawer")
	}
}

func TestOutputDrawerRendersNewTailFromCommittedRows(t *testing.T) {
	m := outputDrawerModel(80, 24, nil)
	d := outputDrawerFixture()
	d.Query = "developer"
	d.Rows = []generated.OutputDrawerRow{{ID: 5, Text: "one"}, {ID: 8, Text: "two"}, {ID: 11, Text: "three"}}
	m = applyOutputDrawerFrame(t, m, 1, 0, d)
	d.ReplaceRows, d.SelectedID = 0, 15
	d.Rows = []generated.OutputDrawerRow{{ID: 15, Level: 3, Text: "fourth offered row"}}
	m = applyOutputDrawerFrame(t, m, 2, 1, d)
	text := ansi.Strip(m.presentOutputDrawer().layer.GetContent())
	if !strings.Contains(text, "Search: developer") || !strings.Contains(text, "fourth offered row") || strings.Contains(text, "Debug Editor one") {
		t.Fatalf("following drawer did not show the newest offered rows:\n%s", text)
	}
}

func assertOutputRows(t *testing.T, m Model, ids ...uint32) {
	t.Helper()
	got := make([]uint32, 0, len(m.output.Rows))
	for _, row := range m.output.Rows {
		got = append(got, row.ID)
	}
	if !slices.Equal(got, ids) {
		t.Fatalf("retained rows = %v, want %v", got, ids)
	}
}

func TestOutputDrawerPaintedActionsUsePhysicalCellsWithSidebar(t *testing.T) {
	for _, size := range [][2]uint16{{80, 24}, {120, 40}} {
		t.Run(fmt.Sprintf("%dx%d", size[0], size[1]), func(t *testing.T) {
			out := make(chan []byte, 16)
			m := outputDrawerModel(size[0], size[1], out)
			view := m.View()
			grid := strings.Split(ansi.Strip(view.Content), "\n")
			box := m.layout.drawer
			if box.X == 0 || box.X != m.layout.leftPane.Width || box.Y != m.layout.grid.Y+int(size[1])-10 {
				t.Fatalf("drawer rectangle did not use the grid placement: %+v", m.layout)
			}
			if header := grid[box.Y]; !strings.Contains(header, "Warnings") || !strings.Contains(header, "Following") || !strings.Contains(header, "Close") {
				t.Fatalf("unreadable header: %q", header)
			}
			for _, item := range []struct {
				near, label string
				action      protocol.OutputDrawerAction
				value       uint32
			}{
				{"Warnings", "Close", protocol.OutputClose, 0},
				{"H Hold", "Hold", protocol.OutputScrolledAway, 5},
				{"/ Search", "Search", protocol.OutputOpenQuery, 0},
				{"/ Search", "Levels", protocol.OutputOpenLevels, 0},
				{"/ Search", "Subsystems", protocol.OutputOpenSubsystems, 0},
				{"/ Search", "Reset", protocol.OutputResetFilters, 0},
				{"Format failed", "Visit", protocol.OutputVisit, 11},
				{"WARN lsp", "WARN lsp", protocol.OutputSelect, 5},
			} {
				click := outputDrawerPaintedClick(t, view, item.near, item.label)
				if click.X < box.X {
					t.Fatalf("%s drew before drawer origin: %d < %d", item.label, click.X, box.X)
				}
				_, _ = updateFromPublishedView(m, view, click)
				if item.action == protocol.OutputScrolledAway {
					assertOutputViewport(t, out, item.action, item.value, 1)
				} else {
					assertOutputAction(t, out, item.action, item.value)
				}
			}
			for _, line := range grid {
				if strings.Contains(line, "WARN lsp") && strings.Contains(line, "Visit") {
					t.Fatal("source-less row offered Visit")
				}
			}
		})
	}
}

func outputDrawerPaintedClick(t *testing.T, view tea.View, near, label string) tea.MouseClickMsg {
	t.Helper()
	for y, line := range strings.Split(ansi.Strip(view.Content), "\n") {
		if x := visibleIndex(line, label); strings.Contains(line, near) && x >= 0 {
			return tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y})
		}
	}
	t.Fatalf("%q within %q did not paint:\n%s", label, near, ansi.Strip(view.Content))
	return tea.MouseClickMsg{}
}

func assertOutputAction(t *testing.T, out chan []byte, action protocol.OutputDrawerAction, value uint32) {
	t.Helper()
	packets := drainOutboundPackets(out)
	want := protocol.EncodeGUIOutputDrawerAction(42, 7, action, value, "")
	if len(packets) != 1 || !bytes.Equal(packets[0], want) {
		t.Fatalf("output action %d sent %x, want %x", action, packets, want)
	}
}

func assertOutputViewport(t *testing.T, out chan []byte, action protocol.OutputDrawerAction, row, stamp uint32) {
	t.Helper()
	packets := drainOutboundPackets(out)
	want := protocol.EncodeOutputViewport(42, 7, action, row, stamp)
	for _, packet := range packets {
		if bytes.Equal(packet, want) {
			return
		}
	}
	t.Fatalf("viewport packet %x absent from %x", want, packets)
}

func TestOutputDrawerUsesFlushedHitIdentityAndRejectsStaleOrCoveredRows(t *testing.T) {
	out := make(chan []byte, 16)
	m := outputDrawerModel(80, 24, out)
	old := m.View()
	click := outputDrawerPaintedClick(t, old, "Format failed", "Visit")
	view := m.presentOutputDrawer()
	overlay := lipgloss.NewLayer("covers").X(click.X).Y(click.Y).Z(outputDrawerLayerZ + 1)
	if _, claimed := view.press(click, []*lipgloss.Layer{view.layer, overlay}); claimed {
		t.Fatal("output drawer claimed a covered Visit")
	}

	m.output.apply(generated.GuiOutputDrawerFields{Offer: 42, StreamInstance: 7, ReplaceRows: 1, Rows: []generated.OutputDrawerRow{{ID: 99, HasSource: 1, Text: "new target"}}})
	_, _ = updateFromPublishedView(m, old, click)
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("evicted Visit sent packets %x", packets)
	}

	reopened := outputDrawerFixture()
	reopened.StreamInstance++
	m.output.apply(reopened)
	if next := m.View(); next.Content == old.Content {
		t.Fatal("identity-only replacement would not publish new pointer targets")
	}
	_, _ = updateFromPublishedView(m, old, click)
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("stale stream Visit sent packets %x", packets)
	}
}

func TestOutputDrawerRestoresCoveredReadingAnchorInsteadOfSelection(t *testing.T) {
	m := outputDrawerModel(80, 24, nil)
	d := outputDrawerFixture()
	d.Follow, d.SelectedID, d.AnchorID = 0, 89, 11
	d.Rows = []generated.OutputDrawerRow{{ID: 5}, {ID: 11}, {ID: 14}, {ID: 20}, {ID: 24}, {ID: 31}, {ID: 89}}
	m = applyOutputDrawerFrame(t, m, 1, 0, d)
	m = applyOutputDrawerFrame(t, m, 2, 1, generated.GuiOutputDrawerFields{})
	d.Offer++
	m = applyOutputDrawerFrame(t, m, 3, 2, d)
	first := m.output.start(m.outputDrawerRowHeight())
	if m.output.Rows[first].ID != 11 || m.output.SelectedID != 89 {
		t.Fatalf("new offer lost held position (top %d, selected %d)", m.output.Rows[first].ID, m.output.SelectedID)
	}

	d.Query, d.AnchorID = "new filter", 14
	d.Rows = []generated.OutputDrawerRow{{ID: 5}, {ID: 14}, {ID: 20}, {ID: 89}}
	m = applyOutputDrawerFrame(t, m, 4, 3, d)
	if m.output.anchor != 14 || m.output.SelectedID != 89 {
		t.Fatalf("filter did not clamp held anchor (top %d, selected %d)", m.output.anchor, m.output.SelectedID)
	}
}

func TestOutputDrawerResizePreservesOnlyPreviouslyVisibleSelection(t *testing.T) {
	d := outputDrawerFixture()
	d.Rows = []generated.OutputDrawerRow{{ID: 5}, {ID: 11}, {ID: 14}, {ID: 20}, {ID: 24}, {ID: 31}, {ID: 89}}
	d.SelectedID = 89
	var state outputDrawerState
	state.apply(d)
	state.fit(4)
	d.ReplaceRows, d.Follow, d.SelectedID, d.AnchorID, d.Rows = 0, 0, 31, 31, nil
	state.apply(d) // BEAM's keyboard selection moved into the already visible viewport.
	state.fit(4)
	if state.anchor != 20 {
		t.Fatalf("keyboard navigation shifted the viewport needlessly to %d", state.anchor)
	}

	t.Run("visible keyboard selection", func(t *testing.T) {
		next := state
		next.fit(2)
		if next.anchor != 24 {
			t.Fatalf("resize lost the visible selection: top %d, selected %d", next.anchor, next.SelectedID)
		}
	})
	t.Run("offscreen wheel-held selection", func(t *testing.T) {
		next := state
		next.anchor = 11
		next.fit(2)
		if next.anchor != 11 {
			t.Fatalf("resize snapped a held viewport to the offscreen selection: %d", next.anchor)
		}
	})
}

func TestOutputDrawerSanitizesOwnedRowsAndFitsVisiblePrefix(t *testing.T) {
	raw := "\x1b[31mLong message\x1b[0m\n" + strings.Repeat("long suffix ", 682)
	wire := outputDrawerFixture()
	wire.Rows = []generated.OutputDrawerRow{{ID: 5, Text: raw}}
	var drawer outputDrawerState
	drawer.apply(wire)
	if wire.Rows[0].Text != raw || !strings.HasPrefix(drawer.Rows[0].Text, "Long message ") {
		t.Fatal("row admission mutated wire data or kept terminal control sequences")
	}
	wire.ReplaceRows, wire.FirstRetainedID = 0, 6
	wire.Rows = []generated.OutputDrawerRow{{ID: 6, Text: "\x1b[36mApple\x1b[0m"}}
	drawer.apply(wire)
	if wire.Rows[0].Text != "\x1b[36mApple\x1b[0m" || drawer.Rows[0].Text != "Apple" {
		t.Fatal("pruning and appending shared wire storage or kept an escape")
	}
	for _, check := range []struct {
		text  string
		width int
		want  string
	}{
		{strings.Repeat("long message ", 682), 16, "long message…"},
		{"🚦🚦road", 4, "🚦…"},
		{"e\u0301clair", 3, "e\u0301c…"},
		{"fits", 4, "fits"},
	} {
		if got := fitOutputText(check.text, check.width); got != check.want {
			t.Errorf("width %d: got %q, want %q", check.width, got, check.want)
		}
	}
}

func TestOutputDrawerViewportReportsMeasuredTopAcrossHoldAndSelection(t *testing.T) {
	out := make(chan []byte, 16)
	m := outputDrawerModel(80, 24, out)
	d := outputDrawerFixture()
	d.Rows = []generated.OutputDrawerRow{{ID: 5}, {ID: 11}, {ID: 14}, {ID: 20}, {ID: 24}, {ID: 31}, {ID: 89}}
	d.SelectedID = 89
	m = applyOutputDrawerFrame(t, m, 1, 0, d)
	assertOutputViewport(t, out, protocol.OutputObserveViewport, 20, 0)

	d.ReplaceRows, d.Follow, d.AnchorID, d.Rows = 0, 0, 20, nil
	m = applyOutputDrawerFrame(t, m, 2, 1, d)
	if m.output.anchor != 20 {
		t.Fatalf("keyboard hold moved the measured top to %d", m.output.anchor)
	}
	d.SelectedID = 31
	m = applyOutputDrawerFrame(t, m, 3, 2, d)
	if m.output.anchor != 20 {
		t.Fatalf("visible selection moved the measured top to %d", m.output.anchor)
	}
	d.SelectedID = 14
	m = applyOutputDrawerFrame(t, m, 4, 3, d)
	if m.output.anchor != 14 {
		t.Fatalf("offscreen selection was not revealed: top %d", m.output.anchor)
	}
	assertOutputViewport(t, out, protocol.OutputObserveViewport, 14, 0)
}

func TestOutputDrawerWheelUsesReadingAnchorAndReturnsToLatest(t *testing.T) {
	out := make(chan []byte, 16)
	m := outputDrawerModel(80, 24, out)
	d := outputDrawerFixture()
	d.Rows = make([]generated.OutputDrawerRow, 12)
	for i := range d.Rows {
		d.Rows[i] = generated.OutputDrawerRow{ID: uint32(i + 1), Text: fmt.Sprintf("row %d", i+1)}
	}
	d.FirstRetainedID, d.SelectedID = 1, 12
	m = applyOutputDrawerFrame(t, m, 1, 0, d)
	drainOutboundPackets(out)
	box := m.layout.drawer
	wheel := func(button tea.MouseButton) {
		next, _ := m.Update(tea.MouseWheelMsg(tea.Mouse{Button: button, X: box.X + 2, Y: box.Y + 2}))
		m = next.(Model)
	}
	top := func() uint32 {
		return m.output.Rows[m.output.start(m.outputDrawerRowHeight())].ID
	}
	initialTop := top()
	m.out = nil // The transport does not accept this hold.
	wheel(tea.MouseWheelUp)
	m.out = out
	if got := top(); got != initialTop {
		t.Fatalf("failed hold moved the viewport to %d, want %d", got, initialTop)
	}

	wheel(tea.MouseWheelUp)
	assertOutputViewport(t, out, protocol.OutputScrolledAway, 6, 1)
	wheel(tea.MouseWheelUp)
	assertOutputViewport(t, out, protocol.OutputScrolledAway, 3, 2)
	m.fitOutputDrawer()
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("observed the same viewport already sent with the hold: %x", packets)
	}
	if m.output.anchor != 3 {
		t.Fatalf("wheel burst did not preserve its local anchor: %d", m.output.anchor)
	}

	d.ReplaceRows, d.Rows = 0, nil
	m = applyOutputDrawerFrame(t, m, 2, 1, d)
	drainOutboundPackets(out)
	if m.output.anchor != 3 || m.output.Follow != 1 {
		t.Fatal("unchanged following frame overwrote the pending local anchor")
	}

	wheel(tea.MouseWheelDown)
	assertOutputViewport(t, out, protocol.OutputScrolledAway, 6, 3)
	wheel(tea.MouseWheelDown)
	assertOutputAction(t, out, protocol.OutputLatest, 0)
	if m.output.anchor != 6 {
		t.Fatalf("resume intent cleared an unacknowledged anchor: %d", m.output.anchor)
	}
	// Latest reached BEAM before two more wheel events; its older reply must
	// not change what is painted as their separate acknowledgements arrive.
	wheel(tea.MouseWheelUp)
	assertOutputViewport(t, out, protocol.OutputScrolledAway, 3, 4)
	wheel(tea.MouseWheelUp)
	assertOutputViewport(t, out, protocol.OutputScrolledAway, 1, 5)
	d.ResumeGeneration, d.ScrollSequence = 1, 3
	m = applyOutputDrawerFrame(t, m, 3, 2, d)
	drainOutboundPackets(out)
	if got := top(); got != 1 {
		t.Fatalf("stale Latest replaced the held top with %d", got)
	}
	for i, anchor := range []uint32{3, 1} {
		d.Follow, d.AnchorID, d.ScrollSequence = 0, anchor, uint32(i+4)
		m = applyOutputDrawerFrame(t, m, uint32(i+4), uint32(i+3), d)
		drainOutboundPackets(out)
		if got := top(); got != 1 {
			t.Fatalf("scroll acknowledgement %d moved the held top to %d", d.ScrollSequence, got)
		}
	}

	d.ResumeGeneration, d.Follow, d.AnchorID = 2, 1, 0
	m = applyOutputDrawerFrame(t, m, 6, 5, d)
	drainOutboundPackets(out)
	if got := top(); got != 9 {
		t.Fatalf("matching resume did not return to the tail: top %d, want 9", got)
	}

	m.output.Follow, m.output.anchor = 0, 3
	view := m.View()
	click := outputDrawerPaintedClick(t, view, "G Latest", "Latest")
	_, _ = updateFromPublishedView(m, view, click)
	assertOutputAction(t, out, protocol.OutputLatest, 0)
}

func TestOutputDrawerOfferChangeResetsPendingHold(t *testing.T) {
	out := make(chan []byte, 16)
	m := outputDrawerModel(80, 24, out)
	d := outputDrawerFixture()
	d.Rows = []generated.OutputDrawerRow{{ID: 5}, {ID: 11}, {ID: 14}, {ID: 20}, {ID: 24}, {ID: 31}, {ID: 89}}
	d.SelectedID, d.ResumeGeneration = 89, 1
	m = applyOutputDrawerFrame(t, m, 1, 0, d)
	drainOutboundPackets(out)

	oldTarget := m.output.target()
	hold := outputDrawerIntent{action: protocol.OutputScrolledAway, value: 5}
	m.outputDrawerIntent(oldTarget, hold)
	assertOutputViewport(t, out, protocol.OutputScrolledAway, 5, 1)

	d.Offer++
	d.Follow, d.AnchorID, d.ResumeGeneration = 0, 11, 0
	m = applyOutputDrawerFrame(t, m, 2, 1, d)
	drainOutboundPackets(out)
	top := func() uint32 {
		return m.output.Rows[m.output.start(m.outputDrawerRowHeight())].ID
	}
	m.outputDrawerIntent(oldTarget, hold)
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("stale offer sent packets %x", packets)
	}
	if got := top(); got != 11 {
		t.Fatalf("new offer top = %d, want restored row 11", got)
	}

	d.ReplaceRows, d.Rows = 0, nil
	d.Follow, d.AnchorID, d.ResumeGeneration = 1, 0, 1
	m = applyOutputDrawerFrame(t, m, 3, 2, d)
	if got := top(); got != 20 {
		t.Fatalf("old offer's hold blocked the new offer's resume: top %d, want 20", got)
	}
}

func TestOutputDrawerLeavesKeyboardAndPanelCommandsWithBEAM(t *testing.T) {
	out := make(chan []byte, 16)
	m := outputDrawerModel(80, 24, out)
	for _, key := range []tea.Key{
		{Code: 'q', Text: "q"}, {Code: tea.KeyEsc}, {Code: 'j', Text: "j"}, {Code: tea.KeyUp}, {Code: tea.KeyEnter},
		{Code: 'G', Text: "G"}, {Code: 'H', Text: "H"}, {Code: 'l', Text: "l"}, {Code: 's', Text: "s"}, {Code: '/', Text: "/"},
		{Code: tea.KeySpace}, {Code: 'b', Text: "b"}, {Code: 'g', Text: "g"},
	} {
		next, _ := m.Update(tea.KeyPressMsg(key))
		m = next.(Model)
		packets := drainOutboundPackets(out)
		if len(packets) != 1 || packets[0][0] != generated.OPKeyPress {
			t.Fatalf("%s did not reach BEAM as a keyboard event: %x", key.String(), packets)
		}
	}
}
