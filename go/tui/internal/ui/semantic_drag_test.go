package ui

import (
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func clickAt(zone *zoneInfo) tea.MouseClickMsg {
	return tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY})
}

func dragAt(zone *zoneInfo) tea.MouseMotionMsg {
	return tea.MouseMotionMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY})
}

func releaseAt(zone *zoneInfo) tea.MouseReleaseMsg {
	return tea.MouseReleaseMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY})
}

func fileTreeDragModel(t *testing.T) Model {
	t.Helper()
	model := New(80, 16, nil)
	model.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiFileTree: {Tree: protocol.FileTree{Visible: true, Generation: 7, Width: 30, Rows: []protocol.FileTreeRow{
			{ID: "/p/src", Path: "src", PathHash: 0x11111111, Name: "src", Directory: true},
			{ID: "/p/a.ex", Path: "a.ex", PathHash: 0x22222222, Name: "a.ex"},
			{ID: "/p/b.ex", Path: "b.ex", PathHash: 0x33333333, Name: "b.ex"},
		}}},
	}
	model.layout = model.computeLayout()
	model.viewport.SetContent(model.content())
	_ = model.View()
	return model
}

func TestChromeDragDropsFileOntoDirectoryRow(t *testing.T) {
	out := make(chan []byte, 16)
	model := fileTreeDragModel(t)
	model.out = out
	shown := model.View()
	// Drag row 1 (a.ex) onto row 0 (src directory).
	origin := waitForZone(t, model, zoneIDFileTreeRow(1))
	target := waitForZone(t, model, zoneIDFileTreeRow(0))

	model = updateSidebarPointer(model, shown, clickAt(origin))
	assertSidebarPointerPackets(t, out, protocol.EncodeGUISemanticItemActivate(byte(presentationFileTree), 1, 7, []byte("/p/a.ex")))
	model = updateSidebarPointer(model, shown, dragAt(target))
	assertSidebarPointerPackets(t, out)
	model = updateSidebarPointer(model, shown, releaseAt(target))
	assertSidebarPointerPackets(t, out, protocol.EncodeGUIFileTreeDrop(0, 0x11111111, true, 0, "/p/src", "src", []string{"a.ex"}, 7))
	if model.mouseDrag != nil {
		t.Fatal("release did not finish the File Tree drag")
	}
}

func TestChromeDragDropOntoSameRowDoesNothing(t *testing.T) {
	out := make(chan []byte, 16)
	model := fileTreeDragModel(t)
	model.out = out
	shown := model.View()
	origin := waitForZone(t, model, zoneIDFileTreeRow(2))

	model = updateSidebarPointer(model, shown, clickAt(origin))
	assertSidebarPointerPackets(t, out, protocol.EncodeGUISemanticItemActivate(byte(presentationFileTree), 1, 7, []byte("/p/b.ex")))
	model = updateSidebarPointer(model, shown, dragAt(origin))
	model = updateSidebarPointer(model, shown, releaseAt(origin))
	assertSidebarPointerPackets(t, out)
	if model.mouseDrag != nil {
		t.Fatal("same-row release did not finish the File Tree drag")
	}
}

func TestChromeDragRejectsReplacedFileTreeGeneration(t *testing.T) {
	out := make(chan []byte, 16)
	model := fileTreeDragModel(t)
	model.out = out
	model = applyTo(t, model)
	shown := model.View()
	drainOutboundPackets(out)
	origin := waitForZone(t, model, zoneIDFileTreeRow(1))
	target := waitForZone(t, model, zoneIDFileTreeRow(0))
	model = updateSidebarPointer(model, shown, clickAt(origin))
	assertSidebarPointerPackets(t, out, protocol.EncodeGUISemanticItemActivate(byte(presentationFileTree), 1, 7, []byte("/p/a.ex")))
	model = updateSidebarPointer(model, shown, dragAt(target))
	assertSidebarPointerPackets(t, out)
	chrome := model.chrome[generated.OPGuiFileTree]
	chrome.Tree.Generation++
	chrome.Tree.Rows[1].Path = "replacement.ex"
	model.chrome[generated.OPGuiFileTree] = chrome
	model = applyTo(t, model)
	_ = model.View() // Compose the replacement, but release on the displayed generation.
	drainOutboundPackets(out)
	model = updateSidebarPointer(model, shown, releaseAt(target))
	assertSidebarPointerPackets(t, out)
	if model.mouseDrag != nil {
		t.Fatal("stale release did not finish the File Tree drag")
	}
}

func TestAnotherButtonReleaseCannotFinishALeftDrag(t *testing.T) {
	out := make(chan []byte, 16)
	model := fileTreeDragModel(t)
	model.out = out
	shown := model.View()
	origin := waitForZone(t, model, zoneIDFileTreeRow(1))
	target := waitForZone(t, model, zoneIDFileTreeRow(0))
	model = updateSidebarPointer(model, shown, clickAt(origin))
	model = updateSidebarPointer(model, shown, dragAt(target))
	drainOutboundPackets(out)

	model = updateSidebarPointer(model, shown, tea.MouseReleaseMsg(tea.Mouse{
		Button: tea.MouseRight, X: target.StartX + 1, Y: target.StartY,
	}))
	assertSidebarPointerPackets(t, out)
	if model.mouseDrag == nil {
		t.Fatal("another button's release must stay with the captured drag without completing it")
	}
	model = updateSidebarPointer(model, shown, releaseAt(target))
	assertSidebarPointerPackets(t, out, protocol.EncodeGUIFileTreeDrop(0, 0x11111111, true, 0, "/p/src", "src", []string{"a.ex"}, 7))
	if model.mouseDrag != nil {
		t.Fatal("the matching left release did not finish the original drag")
	}
}

func TestChromeDragWithoutMotionIsNotADrop(t *testing.T) {
	out := make(chan []byte, 16)
	model := fileTreeDragModel(t)
	model.out = out
	shown := model.View()
	origin := waitForZone(t, model, zoneIDFileTreeRow(1))

	// The press still activates the row, and records a drag origin.
	model = updateSidebarPointer(model, shown, clickAt(origin))
	assertSidebarPointerPackets(t, out, protocol.EncodeGUISemanticItemActivate(byte(presentationFileTree), 1, 7, []byte("/p/a.ex")))
	if model.mouseDrag == nil {
		t.Fatal("a row press should record a drag origin")
	}

	// Release on the same row with no intervening motion: a plain click, no drop.
	model = updateSidebarPointer(model, shown, releaseAt(origin))
	assertSidebarPointerPackets(t, out)
	if model.mouseDrag != nil {
		t.Fatal("the release did not finish the press")
	}
}

func TestChromeDragMotionWithoutOriginIsIgnored(t *testing.T) {
	model := fileTreeDragModel(t)
	// Motion with no prior press over a draggable zone: not consumed, falls
	// through to the normal (buffer/hover) path.
	_, packet, handled := model.handleChromeDrag(tea.MouseMotionMsg(tea.Mouse{Button: tea.MouseLeft, X: 2, Y: 4}))
	if handled || packet != nil {
		t.Fatal("drag motion without a recorded origin should fall through")
	}
}
