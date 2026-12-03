package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestQuickfixDrawerShowsTheListAndJumpsToTheClickedRow(t *testing.T) {
	model := New(100, 24, nil)
	paint := func(drawer generated.GuiQuickfixDrawerFields) tea.View {
		model.applyMutation(protocol.Command{
			Kind:   protocol.CommandChrome,
			Chrome: protocol.ChromePayload{Opcode: generated.OPGuiQuickfixDrawer, QuickfixDrawer: drawer},
		})
		model.surfacePlacements = []generated.SurfacePlacement{{
			SurfaceID: surfaceIDQuickfix, Rect: generated.Rect{Row: 12, Width: 100, Height: 9}, Z: 175,
		}}
		model.layout = model.computeLayout()
		model.viewport.SetHeight(model.layout.body.Height)
		model.viewport.SetContent(model.content())
		return model.View()
	}
	list := generated.GuiQuickfixDrawerFields{
		Offer: 44, Focused: 1, SelectedID: 1, Title: "Quickfix 2 · from :Minga review", ReplaceRows: 1,
		Hints: []generated.TasksDrawerHint{{Key: "↩", Label: "jump"}, {Key: "]q [q", Label: "next / prev"}, {Key: "q", Label: "close"}},
		Rows: []generated.QuickfixDrawerRow{
			{Location: "lib/session/chrome_state.ex:234", Text: "Minga change"},
			{Location: "lib/minga_agent/usage_limit.ex:1", Text: "Minga change"},
		},
	}
	shown := paint(list)
	view := ansi.Strip(shown.Content)
	for _, visible := range []string{"Quickfix 2 · from :Minga review", "lib/session/chrome_state.ex:234", "usage_limit.ex:1", "]q [q", "next / prev"} {
		if !strings.Contains(view, visible) {
			t.Fatalf("drawer is missing %q:\n%s", visible, view)
		}
	}
	if model.layout.body.Y+model.layout.body.Height > model.layout.drawer.Y {
		t.Fatalf("drawer covers the editor: %+v", model.layout)
	}
	second := tea.MouseClickMsg(tea.Mouse{X: 5, Y: model.layout.drawer.Y + 2, Button: tea.MouseLeft})
	shown.OnMouse(second)
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIQuickfixDrawerAction(44, 1, 2)) {
		t.Fatalf("click did not visit the second row: %+v", hit)
	}

	// After a jump the drawer keeps its rows and stays clickable, and a click in the file leaves it open.
	jumped := list
	jumped.ReplaceRows, jumped.Rows, jumped.Focused, jumped.SelectedID, jumped.CurrentID = 0, nil, 0, 2, 2
	shown = paint(jumped)
	view = ansi.Strip(shown.Content)
	if !strings.Contains(view, "→") || !strings.Contains(view, "usage_limit.ex:1") {
		t.Fatalf("drawer lost its rows or current marker after a jump:\n%s", view)
	}
	shown.OnMouse(tea.MouseClickMsg(tea.Mouse{X: 5, Y: model.layout.body.Y, Button: tea.MouseLeft}))
	if hit := model.presentedClick.take(); bytes.Equal(hit.packet, protocol.EncodeGUIQuickfixDrawerAction(44, 0, 0)) {
		t.Fatalf("a click in the file closed the unfocused drawer: %+v", hit)
	}
	shown.OnMouse(tea.MouseClickMsg(tea.Mouse{X: 5, Y: model.layout.drawer.Y + 1, Button: tea.MouseLeft}))
	if hit := model.presentedClick.take(); !bytes.Equal(hit.packet, protocol.EncodeGUIQuickfixDrawerAction(44, 1, 1)) {
		t.Fatalf("an unfocused drawer row did not visit: %+v", hit)
	}

	// The focused drawer closes on a click outside it.
	shown = paint(list)
	shown.OnMouse(tea.MouseClickMsg(tea.Mouse{X: 5, Y: model.layout.body.Y, Button: tea.MouseLeft}))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIQuickfixDrawerAction(44, 0, 0)) {
		t.Fatalf("click-away did not close the focused drawer: %+v", hit)
	}
}
