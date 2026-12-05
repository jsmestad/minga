package ui

import (
	"bytes"
	"slices"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/port"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestCompletionEnterUsesPreviewOnlyWithPredictableInput(t *testing.T) {
	ctrlN := tea.KeyPressMsg(tea.Key{Code: 'n', Mod: tea.ModCtrl})
	escape := tea.KeyPressMsg(tea.Key{Code: tea.KeyEsc})
	down := tea.KeyPressMsg(tea.Key{Code: tea.KeyDown})
	up := tea.KeyPressMsg(tea.Key{Code: tea.KeyUp})
	enter := tea.KeyPressMsg(tea.Key{Code: tea.KeyEnter})
	ack := func(frameSeq, inputSeq uint32) port.PacketMsg {
		commit := commitFrame(frameSeq)
		commit.InputSeq = inputSeq
		selection := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode:              generated.OPGuiCompletionSelection,
			CompletionSelection: protocol.CompletionSelection{Generation: 7, SelectedID: "completion-1"},
		}}
		return port.PacketMsg{Commands: []protocol.Command{beginFrame(frameSeq, frameSeq-1), selection, commit}}
	}
	closeCommit := commitFrame(2)
	closeCommit.InputSeq = 1
	closeFrame := port.PacketMsg{Commands: []protocol.Command{
		beginFrame(2, 1),
		{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiCompletion}},
		focusOwnerCommand(0, 0),
		closeCommit,
	}}
	reopenCommit := commitFrame(3)
	reopenCommit.InputSeq = 2
	reopenFrame := port.PacketMsg{Commands: []protocol.Command{
		beginFrame(3, 2),
		{Kind: protocol.CommandChrome, Chrome: completionChrome(3, 0)},
		focusOwnerCommand(0, 9),
		reopenCommit,
	}}
	activate := func(item string) []byte {
		return protocol.EncodeGUISemanticItemActivate(byte(presentationCompletion), 1, 7, []byte(item))
	}
	first := protocol.EncodeKeyPress('n', protocol.ModCtrl, 1)
	cancel := protocol.EncodeKeyPress(27, 0, 2)
	for _, test := range []struct {
		name string
		msgs []tea.Msg
		want [][]byte
	}{
		{
			name: "immediate activation without waiting for the navigation receipt",
			msgs: []tea.Msg{ctrlN, enter},
			want: [][]byte{first, activate("completion-1")},
		},
		{
			name: "second Enter stays raw if the acceptance frame is delayed",
			msgs: []tea.Msg{ctrlN, enter, enter},
			want: [][]byte{first, activate("completion-1"), protocol.EncodeKeyPress(13, 0, 2)},
		},
		{
			name: "a receipt predating activation cannot rearm navigation",
			msgs: []tea.Msg{ctrlN, enter, ack(2, 1), down, enter},
			want: [][]byte{
				first, activate("completion-1"), protocol.EncodeFrameApplied(1, 2),
				protocol.EncodeKeyPress(arrowDown, 0, 2), protocol.EncodeKeyPress(13, 0, 3),
			},
		},
		{
			name: "second Enter stays raw after closure and its receipt allows fresh prediction",
			msgs: []tea.Msg{ctrlN, enter, closeFrame, enter, reopenFrame, ctrlN, enter},
			want: [][]byte{
				first, activate("completion-1"), protocol.EncodeFrameApplied(1, 2), protocol.EncodeKeyPress(13, 0, 2),
				protocol.EncodeFrameApplied(1, 3), protocol.EncodeKeyPress('n', protocol.ModCtrl, 3), activate("completion-1"),
			},
		},
		{
			name: "Escape then Enter before the close frame",
			msgs: []tea.Msg{ctrlN, escape, enter},
			want: [][]byte{first, cancel, protocol.EncodeKeyPress(13, 0, 3)},
		},
		{
			name: "an older receipt cannot rearm navigation or Enter",
			msgs: []tea.Msg{ctrlN, escape, ack(2, 1), down, ack(3, 2), up, enter},
			want: [][]byte{
				first, cancel, protocol.EncodeFrameApplied(1, 2), protocol.EncodeKeyPress(arrowDown, 0, 3),
				protocol.EncodeFrameApplied(1, 3), protocol.EncodeKeyPress(arrowUp, 0, 4), protocol.EncodeKeyPress(13, 0, 5),
			},
		},
		{
			name: "a current receipt for typed input restores prediction",
			msgs: []tea.Msg{ctrlN, tea.KeyPressMsg(tea.Key{Code: 'c', Text: "c"}), down, ack(2, 3), down, enter},
			want: [][]byte{
				first, protocol.EncodeKeyPress('c', 0, 2), protocol.EncodeKeyPress(arrowDown, 0, 3),
				protocol.EncodeFrameApplied(1, 2), protocol.EncodeKeyPress(arrowDown, 0, 4), activate("completion-2"),
			},
		},
		{
			name: "a receipt predating bracketed paste cannot rearm navigation",
			msgs: []tea.Msg{ctrlN, tea.PasteMsg{Content: "ca"}, ack(2, 1), down, enter},
			want: [][]byte{
				first, protocol.EncodePaste("ca"), protocol.EncodeFrameApplied(1, 2),
				protocol.EncodeKeyPress(arrowDown, 0, 2), protocol.EncodeKeyPress(13, 0, 3),
			},
		},
		{
			name: "multi-rune key text also sends unsequenced paste",
			msgs: []tea.Msg{ctrlN, tea.KeyPressMsg(tea.Key{Code: tea.KeyExtended, Text: "ca"}), ack(2, 1), down, enter},
			want: [][]byte{
				first, protocol.EncodePaste("ca"), protocol.EncodeFrameApplied(1, 2),
				protocol.EncodeKeyPress(arrowDown, 0, 3), protocol.EncodeKeyPress(13, 0, 4),
			},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			out := make(chan []byte, 16)
			completion := protocol.Command{Kind: protocol.CommandChrome, Chrome: completionChrome(3, 0)}
			model := applyTo(t, New(80, 24, out), frame(completion, focusOwnerCommand(0, 9))...)
			drainOutboundPackets(out)

			for _, msg := range test.msgs {
				updated, _ := model.Update(msg)
				model = updated.(Model)
			}
			if got := drainOutboundPackets(out); !slices.EqualFunc(got, test.want, bytes.Equal) {
				t.Fatalf("outbound packets\n got %x\nwant %x", got, test.want)
			}
		})
	}
}

func TestCompletionRetainsHighlightAtOfferEdgeUntilCurrentReceipt(t *testing.T) {
	out := make(chan []byte, 16)
	completion := protocol.Command{Kind: protocol.CommandChrome, Chrome: completionChrome(3, 1)}
	model := applyTo(t, New(80, 24, out), frame(completion, focusOwnerCommand(0, 9))...)
	drainOutboundPackets(out)
	press := func(code rune) {
		updated, _ := model.Update(tea.KeyPressMsg(tea.Key{Code: code}))
		model = updated.(Model)
	}
	assertHighlight := func(want int) {
		t.Helper()
		if got := model.effectiveCompletionIndex(model.chrome[generated.OPGuiCompletion].Complete); got != want {
			t.Fatalf("highlighted row = %d, want %d", got, want)
		}
	}
	applySelectionReceipt := func(frameSeq, inputSeq uint32) {
		commit := commitFrame(frameSeq)
		commit.InputSeq = inputSeq
		selection := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode:              generated.OPGuiCompletionSelection,
			CompletionSelection: protocol.CompletionSelection{Generation: 7, SelectedID: "completion-0"},
		}}
		model = applyTo(t, model, beginFrame(frameSeq, frameSeq-1), selection, commit)
	}
	press(tea.KeyDown) // Advance from the committed middle row to the last offered row.
	assertHighlight(2)
	press(tea.KeyDown) // The next row is for the BEAM to resolve.
	assertHighlight(2)
	applySelectionReceipt(2, 1)
	assertHighlight(2)
	press(tea.KeyEnter)
	assertHighlight(2)
	applySelectionReceipt(3, 3)
	assertHighlight(0)

	want := [][]byte{
		protocol.EncodeKeyPress(arrowDown, 0, 1), protocol.EncodeKeyPress(arrowDown, 0, 2),
		protocol.EncodeFrameApplied(1, 2), protocol.EncodeKeyPress(13, 0, 3), protocol.EncodeFrameApplied(1, 3),
	}
	if got := drainOutboundPackets(out); !slices.EqualFunc(got, want, bytes.Equal) {
		t.Fatalf("outbound packets\n got %x\nwant %x", got, want)
	}
}

func TestCompletionClickLeavesEnterRawUntilTheCloseFrame(t *testing.T) {
	out := make(chan []byte, 16)
	completion := protocol.Command{Kind: protocol.CommandChrome, Chrome: completionChrome(3, 0)}
	placement := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiSurfaceLayout,
		Placements: []generated.SurfacePlacement{
			{SurfaceID: surfaceIDCompletionMenu, Rect: generated.Rect{Row: 10, Col: 0, Width: 60, Height: 6}, Z: 301, HitKind: 8},
		},
	}}
	model := applyTo(t, New(80, 24, out), frame(completion, placement, focusOwnerCommand(0, 9))...)
	drainOutboundPackets(out)
	updated, _ := model.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyDown}))
	model = updated.(Model)
	view := model.View()
	zone := waitForZone(t, model, zoneIDCompletionItem(2))
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY})
	updated, _ = updateFromPublishedView(model, view, click)
	updated.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyEnter}))

	want := [][]byte{
		protocol.EncodeKeyPress(arrowDown, 0, 1),
		protocol.EncodeGUISemanticItemActivate(byte(presentationCompletion), 1, 7, []byte("completion-2")),
		protocol.EncodeKeyPress(13, 0, 2),
	}
	if got := drainOutboundPackets(out); !slices.EqualFunc(got, want, bytes.Equal) {
		t.Fatalf("outbound packets\n got %x\nwant %x", got, want)
	}
}

func TestVerticalWheelTargetsPaintedCompletionOrUncoveredPane(t *testing.T) {
	out := make(chan []byte, 16)
	window := textMouseWindow(7, 0, "under the menu", 91)
	window.Geometry.ContentRect = protocol.Rect{Width: 72, Height: 18}
	window.Geometry.TextRect = window.Geometry.ContentRect
	window.Geometry.ViewportRows = 18
	placement := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiSurfaceLayout,
		Placements: []generated.SurfacePlacement{
			{SurfaceID: surfaceIDCompletionMenu, Rect: generated.Rect{Row: 4, Col: 4, Width: 30, Height: 6}, Z: 301, HitKind: 8},
		},
	}}
	model := applyTo(t, New(80, 24, out), frame(protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, protocol.Command{Kind: protocol.CommandChrome, Chrome: completionChrome(3, 0)}, placement, focusOwnerCommand(0, 9))...)
	view := model.View()
	item := waitForZone(t, model, zoneIDCompletionItem(1))
	x, y := item.StartX+1, item.StartY
	col, row := model.layout.grid.Translate(x, y)
	drainOutboundPackets(out)
	updated, _ := model.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyDown}))
	model = updated.(Model)
	if _, ready := model.localPresentation.identityPreview(presentationCompletion); !ready {
		t.Fatal("Down did not establish a preview for Enter")
	}
	drainOutboundPackets(out)
	updated, _ = updateFromPublishedView(model, model.View(), tea.MouseWheelMsg{X: x, Y: y, Button: tea.MouseWheelDown})
	updated.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyEnter}))
	want := [][]byte{protocol.EncodeMouseEvent(int16(row), int16(col), 0x41, 0, protocol.MousePress, 1), protocol.EncodeKeyPress(13, 0, 2)}
	if got := drainOutboundPackets(out); !slices.EqualFunc(got, want, bytes.Equal) {
		t.Fatalf("Enter before the wheel receipt must follow BEAM selection: got %x, want %x", got, want)
	}

	for _, tc := range []struct {
		x      int
		button tea.MouseButton
		want   []byte
	}{
		{x, tea.MouseWheelDown, protocol.EncodeMouseEvent(int16(row), int16(col), 0x41, 0, protocol.MousePress, 1)},
		{x, tea.MouseWheelUp, protocol.EncodeMouseEvent(int16(row), int16(col), 0x40, 0, protocol.MousePress, 1)},
		{50, tea.MouseWheelDown, protocol.EncodeScrollBatch(window.ID, 1, 0)},
	} {
		updated, _ := updateFromPublishedView(model, view, tea.MouseWheelMsg{X: tc.x, Y: y, Button: tc.button})
		model = updated.(Model)
		if got := drainOutboundPackets(out); len(got) != 1 || !bytes.Equal(got[0], tc.want) {
			t.Fatalf("wheel %v at (%d,%d): got %x, want only %x", tc.button, tc.x, y, got, tc.want)
		}
	}

	model = applyTo(t, model, beginFrame(2, 1), actMenuCommand(reviewActMenuFixture()), commitFrame(2))
	covered := model.View()
	drainOutboundPackets(out)
	updateFromPublishedView(model, covered, tea.MouseWheelMsg{X: x, Y: y, Button: tea.MouseWheelDown})
	if got := drainOutboundPackets(out); len(got) != 0 {
		t.Fatalf("a modal over the completion allowed a wheel through: %x", got)
	}

	which := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiWhichKey, Which: protocol.WhichKey{
		Visible: true, Path: "SPC", Entries: []generated.WhichKeyEntry{{Key: "f", Label: "file"}},
	}}}
	model = applyTo(t, model, beginFrame(3, 2), actMenuCommand(generated.GuiActMenuFields{}), which, commitFrame(3))
	model.View()
	box := model.zones.whichKey.box
	placement.Chrome.Placements[0].Rect = generated.Rect{Row: uint16(box.Y), Col: uint16(box.X), Width: 30, Height: 3}
	model = applyTo(t, model, beginFrame(4, 3), placement, commitFrame(4))
	covered = model.View()
	item = waitForZone(t, model, zoneIDCompletionItem(1))
	x, y = item.StartX+1, item.StartY
	if !box.Contains(x, y) {
		t.Fatalf("which-key %v does not cover the completion item at (%d,%d)", box, x, y)
	}
	covered.OnMouse(tea.MouseWheelMsg{X: x, Y: y, Button: tea.MouseWheelDown})
	if hit := model.presentedClick.take(); hit.completionWheel {
		t.Fatal("covered completion item claimed a wheel from which-key")
	}
}
