package ui

import (
	"sort"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"

	"github.com/jsmestad/minga/go/tui/internal/generated"
	"github.com/jsmestad/minga/go/tui/internal/protocol"
)

const (
	diagnosticsCloseZone = "diagnostics-drawer-close"
	diagnosticsMinRows   = 5
)

func (m Model) diagnosticsDrawer() (generated.GuiDiagnosticsDrawerFields, bool) {
	drawer := m.chrome[generated.OPGuiDiagnosticsDrawer].DiagnosticsDrawer
	return drawer, drawer.Offer != 0
}

// Selection only controls which part of the resident list fits. IDs increase in document order within one offer.
func diagnosticsVisibleRows(drawer generated.GuiDiagnosticsDrawerFields, height int) []generated.DiagnosticsDrawerRow {
	selected := sort.Search(len(drawer.Rows), func(i int) bool { return drawer.Rows[i].ID >= drawer.SelectedID })
	first := max(0, min(selected-height+1, len(drawer.Rows)-height))
	return drawer.Rows[first:min(first+height, len(drawer.Rows))]
}

func (m Model) diagnosticsDrawerLayer() *lipgloss.Layer {
	drawer, visible := m.diagnosticsDrawer()
	rect := m.layout.drawer
	if !visible || rect.Width < 2 || rect.Height < diagnosticsMinRows {
		return nil
	}
	frame := m.tasksDrawerFrame(drawer.Focused != 0)
	width, height := frame.contentWidth(rect.Width), frame.contentHeight(rect.Height)
	p := m.palette()
	text := frame.surface.Foreground(p.Text())
	body := make([]string, 0, height)
	if drawer.Empty.Title != "" {
		empty := drawer.Empty
		actionTop, first, last := diagnosticsRemedyWindow(height, len(empty.Actions), int(empty.Selected))
		inset := gap(emptyStateInset)
		labelWidth := max(width-emptyStateInset.cols()-drawerBodyInset.cols(), 0)
		line := func(value string) string {
			return padTo(text.Render(inset+clipWithEllipsis(sanitizeTerminalText(value), labelWidth)), width, text)
		}
		if actionTop == 4 {
			body = append(body, padTo("", width, text))
		}
		body = append(body, line(empty.Title), line(empty.Why))
		if actionTop == 4 {
			body = append(body, padTo("", width, text))
		}
		colors := m.tasksDrawerEmptyColors()
		colors.accent, colors.muted = p.Text(), p.Text()
		colors.selection, colors.selectionText = m.editorBackground(), p.Text()
		body = append(body, emptyListActions(empty, width, colors)[first:last]...)
	} else {
		metaGap := gap(listRowTitleToMeta)
		// The entire painted row is clickable; no historical row IDs enter the zone table.
		for _, row := range diagnosticsVisibleRows(drawer, height) {
			role, glyph := p.Muted(), "H"
			switch row.Severity {
			case 1:
				role, glyph = p.Error(), "E"
			case 2:
				role, glyph = p.Warning(), "W"
			case 3:
				glyph = "I"
			}
			base := frame.surface.Foreground(p.Text())
			edge := " "
			if row.ID == drawer.SelectedID {
				edge = "▌"
				base = base.Background(m.editorBackground()).Bold(true)
			}
			meta := row.Location
			if row.Producer != "" {
				meta += " " + sanitizeTerminalText(row.Producer)
			}
			meta = clipWithEllipsis(meta, max(width/3, 0))
			lead := base.Foreground(role).Render(edge) + base.Render(glyph+gap(listRowGlyphToTitle))
			textWidth := max(width-displayWidth(lead)-displayWidth(meta)-listRowTitleToMeta.cols(), 0)
			message := clipWithEllipsis(sanitizeTerminalText(row.Message), textWidth)
			line := lead + padTo(base.Render(message), textWidth, base) + base.Render(metaGap+meta)
			body = append(body, padTo(clipText(line, width), width, base))
		}
	}
	body = takeLines(body, height)
	for len(body) < height {
		body = append(body, frame.surface.Render(strings.Repeat(" ", width)))
	}
	edge := lipgloss.RoundedBorder()
	title := drawerTitleText.style(p).Background(p.Surface()).Render(" " + sanitizeTerminalText(drawer.Title) + " ")
	top := diagnosticsEdge(frame, edge.TopLeft, edge.Top, edge.TopRight, title, width)
	var hints []string
	if drawer.Focused != 0 {
		hints = make([]string, 0, len(drawer.Hints))
		for _, hint := range drawer.Hints {
			label := text.Bold(true).Render(sanitizeTerminalText(hint.Key)) + text.Render(gap(drawerKeyToHint)+sanitizeTerminalText(hint.Label))
			if hint.Key == "q" {
				label = m.zones.Mark(diagnosticsCloseZone, label)
			}
			hints = append(hints, label)
		}
	}
	bottom := diagnosticsEdge(frame, edge.BottomLeft, edge.Bottom, edge.BottomRight, strings.Join(hints, gap(drawerHintToHint)), width)
	lines := append([]string{top}, frame.renderSides(rect.Width, body)...)
	content := m.zones.ScanInto(strings.Join(append(lines, bottom), "\n"), rect.X, rect.Y)
	return lipgloss.NewLayer(content).X(rect.X).Y(rect.Y).Z(tasksDrawerLayerZ)
}

func diagnosticsEdge(frame tasksDrawerBox, left, fill, right, text string, width int) string {
	text = clipText(text, width)
	return frame.border.Render(left) + text + frame.border.Render(strings.Repeat(fill, max(width-displayWidth(text), 0))) + frame.border.Render(right)
}

// A short drawer omits the blank lines before hiding the unselected remedy.
func diagnosticsRemedyWindow(height, count, selected int) (top, first, last int) {
	top = 2
	if height >= 4+count {
		top = 4
	}
	shown := min(count, height-top)
	first = max(0, min(selected-shown+1, count-shown))
	return top, first, first + shown
}

func (m Model) presentedDiagnosticsHandler(layers []*lipgloss.Layer) (func(tea.MouseClickMsg), uint64) {
	drawer, visible := m.diagnosticsDrawer()
	rect := m.layout.drawer
	if !visible || drawer.Focused == 0 || rect.Width < 2 || rect.Height < diagnosticsMinRows || m.pickerVisible() || m.whichKeyVisible() {
		return nil, 0
	}
	claim := m.presentedClick
	close := m.zones.Get(diagnosticsCloseZone)
	height := rect.Height - 2
	rows := diagnosticsVisibleRows(drawer, height)
	actions := drawer.Empty.Actions
	top, first, last := diagnosticsRemedyWindow(height, len(actions), int(drawer.Empty.Selected))
	return func(click tea.MouseClickMsg) {
		for _, layer := range layers {
			box := uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}
			if layer.GetZ() > tasksDrawerLayerZ && box.Contains(click.X, click.Y) {
				return
			}
		}
		claim.claimed = true
		if !rect.Contains(click.X, click.Y) || (close != nil && close.InBounds(click)) {
			claim.packet = protocol.EncodeGUIDiagnosticsDrawerAction(drawer.Offer, 0, 0)
			return
		}
		if click.X <= rect.X || click.X >= rect.X+rect.Width-1 {
			return
		}
		row := click.Y - rect.Y - 1
		if row >= 0 && row < len(rows) {
			claim.packet = protocol.EncodeGUIDiagnosticsDrawerAction(drawer.Offer, 1, rows[row].ID)
			return
		}
		index := first + row - top
		if row >= top && index < last {
			switch actions[index].ID {
			case "lsp_restart":
				claim.packet = protocol.EncodeGUIDiagnosticsDrawerAction(drawer.Offer, 2, 0)
			case "tool_manage":
				claim.packet = protocol.EncodeGUIDiagnosticsDrawerAction(drawer.Offer, 3, 0)
			case "lsp_info":
				claim.packet = protocol.EncodeGUIDiagnosticsDrawerAction(drawer.Offer, 4, 0)
			}
		}
	}, drawer.Offer
}
