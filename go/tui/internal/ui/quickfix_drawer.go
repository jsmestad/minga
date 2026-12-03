package ui

import (
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"

	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const (
	quickfixCloseZone = "quickfix-drawer-close"
	quickfixMinRows   = 4
)

func (m Model) quickfixDrawer() (generated.GuiQuickfixDrawerFields, bool) {
	drawer := m.chrome[generated.OPGuiQuickfixDrawer].QuickfixDrawer
	return drawer, drawer.Offer != 0
}

// quickfixVisibleRows returns the first row index shown and the rows that fit, keeping the highlighted row in view.
// Row ids are a row's index plus one.
func quickfixVisibleRows(drawer generated.GuiQuickfixDrawerFields, height int) (int, []generated.QuickfixDrawerRow) {
	selected := max(int(drawer.SelectedID)-1, 0)
	first := max(0, min(selected-height+1, len(drawer.Rows)-height))
	return first, drawer.Rows[first:min(first+height, len(drawer.Rows))]
}

func (m Model) quickfixDrawerLayer() *lipgloss.Layer {
	drawer, visible := m.quickfixDrawer()
	rect := m.layout.drawer
	if !visible || rect.Width < 2 || rect.Height < quickfixMinRows {
		return nil
	}
	focused := drawer.Focused != 0
	frame := m.tasksDrawerFrame(focused)
	width, height := frame.contentWidth(rect.Width), frame.contentHeight(rect.Height)
	p := m.palette()
	text := frame.surface.Foreground(p.Text())
	body := make([]string, 0, height)
	first, rows := quickfixVisibleRows(drawer, height)
	metaGap := gap(listRowTitleToMeta)
	for offset, row := range rows {
		id := uint32(first + offset + 1)
		base := frame.surface.Foreground(p.Text())
		edge := " "
		if id == drawer.SelectedID && focused {
			edge = "▌"
			base = base.Background(m.editorBackground()).Bold(true)
		}
		marker := " "
		if id == drawer.CurrentID {
			marker = "→"
		}
		lead := base.Foreground(p.Accent()).Render(edge+marker) + base.Render(gap(listRowGlyphToTitle))
		location := clipWithEllipsis(sanitizeTerminalText(row.Location), max(width/2, 0))
		locationText := base.Foreground(p.Accent()).Render(location)
		textWidth := max(width-displayWidth(lead)-displayWidth(location)-listRowTitleToMeta.cols(), 0)
		found := clipWithEllipsis(sanitizeTerminalText(row.Text), textWidth)
		line := lead + locationText + base.Render(metaGap) + padTo(base.Foreground(p.Muted()).Render(found), textWidth, base)
		body = append(body, padTo(clipText(line, width), width, base))
	}
	body = takeLines(body, height)
	for len(body) < height {
		body = append(body, frame.surface.Render(strings.Repeat(" ", width)))
	}
	edge := lipgloss.RoundedBorder()
	title := drawerTitleText.style(p).Background(p.Surface()).Render(" " + sanitizeTerminalText(drawer.Title) + " ")
	top := diagnosticsEdge(frame, edge.TopLeft, edge.Top, edge.TopRight, title, width)
	hints := make([]string, 0, len(drawer.Hints))
	for _, hint := range drawer.Hints {
		label := text.Bold(true).Render(sanitizeTerminalText(hint.Key)) + text.Render(gap(drawerKeyToHint)+sanitizeTerminalText(hint.Label))
		if hint.Key == "q" {
			label = m.zones.Mark(quickfixCloseZone, label)
		}
		hints = append(hints, label)
	}
	bottom := diagnosticsEdge(frame, edge.BottomLeft, edge.Bottom, edge.BottomRight, strings.Join(hints, gap(drawerHintToHint)), width)
	lines := append([]string{top}, frame.renderSides(rect.Width, body)...)
	content := m.zones.ScanInto(strings.Join(append(lines, bottom), "\n"), rect.X, rect.Y)
	return lipgloss.NewLayer(content).X(rect.X).Y(rect.Y).Z(tasksDrawerLayerZ)
}

// presentedQuickfixHandler claims clicks on the drawer: a row jumps to its item, the close hint closes the drawer, and a click
// outside the focused drawer closes it. The drawer stays on screen after a jump, so its rows answer clicks without the keyboard.
func (m Model) presentedQuickfixHandler(layers []*lipgloss.Layer) (func(tea.MouseClickMsg), uint64) {
	drawer, visible := m.quickfixDrawer()
	rect := m.layout.drawer
	if !visible || rect.Width < 2 || rect.Height < quickfixMinRows || m.pickerVisible() || m.whichKeyVisible() {
		return nil, 0
	}
	claim := m.presentedClick
	closeZone := m.zones.Get(quickfixCloseZone)
	first, rows := quickfixVisibleRows(drawer, rect.Height-2)
	focused := drawer.Focused != 0
	return func(click tea.MouseClickMsg) {
		for _, layer := range layers {
			box := uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}
			if layer.GetZ() > tasksDrawerLayerZ && box.Contains(click.X, click.Y) {
				return
			}
		}
		inside := rect.Contains(click.X, click.Y)
		if closeZone != nil && closeZone.InBounds(click) || !inside && focused {
			claim.claimed = true
			claim.packet = protocol.EncodeGUIQuickfixDrawerAction(drawer.Offer, 0, 0)
			return
		}
		if !inside {
			return
		}
		claim.claimed = true
		if click.X <= rect.X || click.X >= rect.X+rect.Width-1 {
			return
		}
		row := click.Y - rect.Y - 1
		if row >= 0 && row < len(rows) {
			claim.packet = protocol.EncodeGUIQuickfixDrawerAction(drawer.Offer, 1, uint32(first+row+1))
		}
	}, drawer.Offer ^ uint64(drawer.SelectedID)<<32 ^ uint64(drawer.Focused)
}
