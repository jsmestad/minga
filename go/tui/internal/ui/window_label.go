package ui

import (
	"hash/maphash"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// windowLabelRect translates the BEAM's reserved grid row to the screen.
// ContentRect still starts at the first editor row, not at the label.
func (m Model) windowLabelRect(window protocol.WindowContent) uiRect {
	if !window.GeometrySet || window.FileIdentity.Flags&protocol.FileIdentityLabelVisible == 0 || window.FileIdentity.Basename == "" {
		return uiRect{}
	}
	for _, region := range window.Geometry.HitRegions {
		if region.Kind != protocol.HitRegionWindowLabel || region.ID != window.ID || region.Rect.Height != 1 {
			continue
		}
		return m.layout.body.screenRect(region.Rect)
	}
	return uiRect{}
}

func (m Model) renderWindowLabel(identity generated.PaneFileIdentity, width int) string {
	palette := m.palette()
	muted := palette.slotOr(byte(generated.ColorRoleTextMuted), themeTabInactiveFG)
	base := lipgloss.NewStyle().Background(m.editorBackground())
	secondary := base.Foreground(muted)
	nameStyle := secondary
	if identity.Flags&protocol.FileIdentityFocused != 0 {
		nameStyle = base.Foreground(palette.slotOr(byte(generated.ColorRoleText), themeEditorFG))
	}

	separation := gap(spaceXL)
	marker, markerWidth := "", 0
	if identity.Flags&protocol.FileIdentityModified != 0 {
		marker = gap(spaceSM) + "●"
		markerWidth = displayWidth(marker)
		if width <= markerWidth {
			marker, markerWidth = "", 0
		}
	}
	room := width - markerWidth
	name := sanitizeTerminalText(identity.Basename)
	directory := sanitizeTerminalText(identity.Directory)
	nameWidth, dirWidth := displayWidth(name), displayWidth(directory)
	nameRoom := room
	if identity.Qualifier != "" && (directory == "" || nameWidth+len(separation)+dirWidth > room) {
		// A qualifier starts with the component that distinguishes this basename.
		// Spend the limited cells on that component, not the common path prefix.
		directory = sanitizeTerminalText(identity.Qualifier)
		dirWidth = displayWidth(directory)
		if nameWidth+len(separation)+dirWidth > room {
			pathRoom := min(dirWidth, max(room-nameWidth-len(separation), (room-len(separation))/2))
			if pathRoom > 0 {
				nameRoom -= len(separation) + pathRoom
			}
		}
	}
	if nameWidth > nameRoom {
		name = ansi.TruncateWc(name, nameRoom, "…")
		nameWidth = displayWidth(name)
	}
	dirRoom := room - nameWidth - len(separation)
	path := ""
	if directory != "" && dirRoom > 0 {
		if dirWidth > dirRoom {
			directory = ansi.TruncateWc(directory, dirRoom, "…")
		}
		path = secondary.Render(separation + directory)
	}
	return fitStyled(nameStyle.Render(name)+path+nameStyle.Render(marker), width)
}

func (m Model) windowLabelCanvasVisible() bool {
	home, _ := m.emptyState()
	return !home.Visible && !m.agentChatVisible()
}

func (m Model) windowLabelContains(x, y int) bool {
	if !m.windowLabelCanvasVisible() {
		return false
	}
	for _, id := range m.windowOrder {
		if m.windowLabelRect(m.windows[id]).Contains(x, y) {
			return true
		}
	}
	return false
}

type windowLabelHit struct {
	box        uiRect
	id         uint16
	generation uint64
}

var windowLabelHitSeed = maphash.MakeSeed()

func (m Model) presentedWindowLabelHandler(layers []*lipgloss.Layer) (func(tea.MouseClickMsg) ([]byte, bool), uint64) {
	if !m.windowLabelCanvasVisible() || m.pickerVisible() || m.whichKeyVisible() {
		return nil, 0
	}
	var hits []windowLabelHit
	var stamp uint64
	for _, id := range m.windowOrder {
		window := m.windows[id]
		if box := m.windowLabelRect(window); box.Width > 0 && box.Height > 0 {
			hit := windowLabelHit{box: box, id: id, generation: window.AccessibilityGeneration}
			hits = append(hits, hit)
			stamp ^= maphash.Comparable(windowLabelHitSeed, hit)
		}
	}
	if len(hits) == 0 {
		return nil, 0
	}
	// Capture value targets, not m.windows: the view on screen can outlive a commit.
	return func(click tea.MouseClickMsg) ([]byte, bool) {
		for _, hit := range hits {
			if !hit.box.Contains(click.X, click.Y) {
				continue
			}
			for _, layer := range layers {
				if layer.GetZ() <= 1 { // Base content.
					continue
				}
				box := uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}
				if box.Contains(click.X, click.Y) {
					return nil, false
				}
			}
			if click.Button != tea.MouseLeft || hit.generation == 0 {
				return nil, true
			}
			return protocol.EncodeGUIFocusWindow(hit.id, hit.generation), true
		}
		return nil, false
	}, stamp
}
