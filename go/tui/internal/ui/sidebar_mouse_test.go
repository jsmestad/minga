package ui

import (
	"bytes"
	"slices"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func updateSidebarPointer(model Model, view tea.View, msg tea.MouseMsg) Model {
	updated, _ := updateFromPublishedView(model, view, msg)
	return updated.(Model)
}

func assertSidebarPointerPackets(t *testing.T, out chan []byte, want ...[]byte) {
	t.Helper()
	if got := drainOutboundPackets(out); !slices.EqualFunc(got, want, bytes.Equal) {
		t.Fatalf("pointer sent %x, want %x", got, want)
	}
}

func sidebarExtensionChrome() protocol.ChromePayload {
	return protocol.ChromePayload{Sidebars: protocol.Sidebars{ActiveID: "test-extension", Items: []protocol.Sidebar{
		{ID: "test-extension", SemanticKind: "extension", DisplayName: "Test extension", PreferredWidth: 24, Visible: true},
	}}}
}

func TestPublishedSidebarContainsClosedGenericPanel(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(80, 12, out)
	model.chrome[generated.OPGuiSidebars] = sidebarExtensionChrome()
	model = applyTo(t, model, frame(protocol.Command{
		Kind: protocol.CommandWindowContent,
		Window: protocol.WindowContent{
			ID:          1,
			Rows:        []protocol.WindowRow{{ID: 11, ContentHash: 19, SourceLines: 1, Text: "editor-body"}},
			GeometrySet: true,
			Geometry:    protocol.PaneGeometry{ContentRect: protocol.Rect{Width: 16, Height: 1}},
		},
	})...)
	model.textPresentations[1] = 101
	shown := model.View()
	click := tea.MouseClickMsg{X: 2, Y: model.layout.leftPane.Y, Button: tea.MouseLeft}
	if !model.layout.leftPane.Contains(click.X, click.Y) {
		t.Fatal("the original view must paint the generic panel at the press cell")
	}
	model.chrome[generated.OPGuiSidebars] = protocol.ChromePayload{}
	model = applyTo(t, model)
	pending := model.View()
	drainOutboundPackets(out)

	for _, button := range []tea.MouseButton{tea.MouseLeft, tea.MouseRight} {
		click.Button = button
		model = updateSidebarPointer(model, shown, click)
		assertSidebarPointerPackets(t, out)
		if model.textDrag != nil {
			t.Fatal("a press on the displayed panel started an editor drag")
		}
	}
	click.Button = tea.MouseLeft
	updateSidebarPointer(model, pending, click)
	assertSidebarPointerPackets(t, out, protocol.EncodeEditorTextEvent(1, 101, 0, 11, 2, 0, 0, protocol.MousePress, 1, 0, 0, 0, 0, protocol.NoTerminalCaretRow))
}

func TestPublishedSidebarUsesExactTreeIdentity(t *testing.T) {
	out := make(chan []byte, 16)
	model := fileTreeDragModel(t)
	model.out = out
	model = applyTo(t, model)
	shown := model.View()
	click := clickAt(waitForZone(t, model, zoneIDFileTreeRow(0)))
	chrome := model.chrome[generated.OPGuiFileTree]
	chrome.Tree.Rows = slices.Clone(chrome.Tree.Rows)
	chrome.Tree.Rows[0].ID = "/replacement/src"
	model.chrome[generated.OPGuiFileTree] = chrome
	model = applyTo(t, model)
	pending := model.View()
	if ansi.Strip(shown.Content) != ansi.Strip(pending.Content) || shown.Content == pending.Content {
		t.Fatal("an identity-only replacement must republish the callback without changing visible cells")
	}
	drainOutboundPackets(out)

	filter := NewInputFilter()
	admitted := filter.Filter(model, click).(tea.MouseClickMsg)
	filter.outputEpoch.Add(2) // A terminal write overlapped target selection.
	model = updateSidebarPointer(model, shown, admitted)
	assertSidebarPointerPackets(t, out)
	if model.mouseDrag != nil {
		t.Fatal("an ambiguous press started a File Tree drag")
	}

	model = updateSidebarPointer(model, shown, click)
	assertSidebarPointerPackets(t, out, protocol.EncodeGUISemanticItemActivate(byte(presentationFileTree), 1, 7, []byte("/p/src")))
	model = updateSidebarPointer(model, shown, tea.MouseReleaseMsg(tea.Mouse(click)))
	assertSidebarPointerPackets(t, out)
	click.Button = tea.MouseRight
	model = updateSidebarPointer(model, shown, click)
	assertSidebarPointerPackets(t, out, protocol.EncodeGUIActMenuFileTreeTarget(7, "/p/src"))
	click.Button = tea.MouseLeft
	updateSidebarPointer(model, pending, click)
	assertSidebarPointerPackets(t, out, protocol.EncodeGUISemanticItemActivate(byte(presentationFileTree), 1, 7, []byte("/replacement/src")))
}

func TestPublishedSidebarCannotOpenFileBehindNewModal(t *testing.T) {
	for _, modal := range []protocol.ChromePayload{pickerChrome(2, 0), actMenuCommand(reviewActMenuFixture()).Chrome} {
		out := make(chan []byte, 16)
		model := fileTreeDragModel(t)
		model.out = out
		model = applyTo(t, model)
		shown := model.View()
		click := clickAt(waitForZone(t, model, zoneIDFileTreeRow(0)))
		model = applyTo(t, model, frame(protocol.Command{Kind: protocol.CommandChrome, Chrome: modal})...)
		drainOutboundPackets(out)
		for _, button := range []tea.MouseButton{tea.MouseLeft, tea.MouseRight} {
			click.Button = button
			model = updateSidebarPointer(model, shown, click)
			assertSidebarPointerPackets(t, out)
			if model.mouseDrag != nil {
				t.Fatal("a stale File Tree press started a drag behind the modal")
			}
		}
	}
}

func sidebarHover(model Model) Model {
	model.chrome[generated.OPGuiHoverPopup] = protocol.ChromePayload{Hover: protocol.HoverPopup{
		Visible: true, Lines: []protocol.RichLine{{Segments: []protocol.RichSegment{{Text: "plain hover body"}}}},
	}}
	model.surfacePlacements = []generated.SurfacePlacement{
		{SurfaceID: surfaceIDHoverPopup, Rect: generated.Rect{Width: 20, Height: 2}, Z: 290},
	}
	return model
}

func TestPublishedSidebarForwardsOrdinaryHoverBody(t *testing.T) {
	for _, name := range []string{"file tree", "extension"} {
		t.Run(name, func(t *testing.T) {
			out := make(chan []byte, 16)
			model := fileTreeDragModel(t)
			model.out = out
			if name == "extension" {
				model.chrome[generated.OPGuiSidebars] = sidebarExtensionChrome()
			}
			model = applyTo(t, sidebarHover(model))
			shown := model.View()
			x, y := actMenuCell(t, shown, "plain hover body")
			click := tea.MouseClickMsg{X: x, Y: y, Button: tea.MouseLeft, Mod: tea.ModShift}
			if !model.layout.leftPane.Contains(x, y) {
				t.Fatal("hover must overlap the sidebar")
			}
			if name == "file tree" && !waitForZone(t, model, zoneIDFileTreeRow(1)).InBounds(click) {
				t.Fatal("ordinary hover text must cover an actionable tree row")
			}
			drainOutboundPackets(out)

			model = updateSidebarPointer(model, shown, click)
			assertSidebarPointerPackets(t, out, protocol.EncodeMouseEvent(int16(y-model.layout.grid.Y), int16(x), 0, protocol.ModShift, protocol.MousePress, 1))
			if model.mouseDrag != nil || model.textDrag != nil {
				t.Fatal("focusing hover armed a drag below it")
			}

			delete(model.chrome, generated.OPGuiHoverPopup)
			model.surfacePlacements = nil
			model = applyTo(t, model)
			_ = model.View() // No raw fallback into the newly exposed content.
			updateSidebarPointer(model, shown, click)
			assertSidebarPointerPackets(t, out)
		})
	}
}

func TestPublishedSidebarDropUsesDisplayedTarget(t *testing.T) {
	for _, covered := range []bool{false, true} {
		name := "unflushed replacement"
		if covered {
			name = "hover above target"
		}
		t.Run(name, func(t *testing.T) {
			out := make(chan []byte, 16)
			model := fileTreeDragModel(t)
			model.out = out
			if covered {
				model = applyTo(t, sidebarHover(model))
			}
			shown := model.View()
			origin := waitForZone(t, model, zoneIDFileTreeRow(2))
			target := waitForZone(t, model, zoneIDFileTreeRow(0))
			drainOutboundPackets(out)
			model = updateSidebarPointer(model, shown, clickAt(origin))
			assertSidebarPointerPackets(t, out, protocol.EncodeGUISemanticItemActivate(byte(presentationFileTree), 1, 7, []byte("/p/b.ex")))
			model = updateSidebarPointer(model, shown, dragAt(target))
			assertSidebarPointerPackets(t, out)

			chrome := model.chrome[generated.OPGuiFileTree]
			chrome.Tree.Rows = slices.Clone(chrome.Tree.Rows)
			chrome.Tree.Rows[0] = protocol.FileTreeRow{ID: "/p/replacement", Path: "replacement", PathHash: 123, Name: "replacement"}
			model.chrome[generated.OPGuiFileTree] = chrome
			delete(model.chrome, generated.OPGuiHoverPopup)
			model.surfacePlacements = nil
			model = applyTo(t, model)
			_ = model.View()
			model = updateSidebarPointer(model, shown, releaseAt(target))
			if covered {
				assertSidebarPointerPackets(t, out)
			} else {
				assertSidebarPointerPackets(t, out, protocol.EncodeGUIFileTreeDrop(0, 0x11111111, true, 0, "/p/src", "src", []string{"b.ex"}, 7))
			}
			if model.mouseDrag != nil {
				t.Fatal("release did not finish the File Tree drag")
			}
		})
	}
}
