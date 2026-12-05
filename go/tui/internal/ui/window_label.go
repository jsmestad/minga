package ui

import (
	"fmt"
	"hash/maphash"
	"net/url"
	"path"
	"strings"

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

// Review keeps the basename and position legible before spending cells on a directory.
func (m Model) renderReviewWindowLabel(identity generated.PaneFileIdentity, source generated.PaneReviewSource, width int) string {
	palette := m.palette()
	base := lipgloss.NewStyle().Background(m.editorBackground())
	nameStyle := base.Bold(true).Foreground(palette.slotOr(byte(generated.ColorRoleText), themeEditorFG))
	directoryStyle := base.Foreground(palette.slotOr(byte(generated.ColorRoleTextMuted), themeTabInactiveFG))
	positionStyle := base.Foreground(palette.slotOr(byte(generated.ColorRoleMinga), themeEditorFG))
	separation := gap(spaceXL)
	name := sanitizeTerminalText(identity.Basename)
	if identity.Flags&protocol.FileIdentityModified != 0 {
		name = "●" + gap(spaceSM) + name
	}
	directory := sanitizeTerminalText(identity.Directory)
	position := fmt.Sprintf("change %d of %d", source.Ordinal, source.Total)
	nameWidth, positionWidth := displayWidth(name), displayWidth(position)
	labelWidth := nameWidth + len(separation) + positionWidth
	if directory != "" && labelWidth+len(separation)+displayWidth(directory) <= width {
		folder := url.URL{Scheme: "file", Path: path.Dir(source.Path)}
		return nameStyle.Render(name) + base.Render(separation) +
			directoryStyle.Hyperlink(folder.String()).Render(directory) +
			base.Render(separation) + positionStyle.Render(position)
	}
	if labelWidth > width {
		position = fmt.Sprintf("%d/%d", source.Ordinal, source.Total)
		positionWidth = displayWidth(position)
	}
	nameRoom := width - positionWidth - len(separation)
	if nameRoom <= 0 {
		return positionStyle.Render(ansi.TruncateWc(position, width, "…"))
	}
	return nameStyle.Render(ansi.TruncateWc(name, nameRoom, "…")) +
		base.Render(separation) + positionStyle.Render(position)
}

func (m Model) paneLabel(window protocol.WindowContent, width int) string {
	if window.ReviewSource.Ordinal != 0 {
		return fitStyled(m.renderReviewWindowLabel(window.FileIdentity, window.ReviewSource, width), width)
	}
	return m.renderWindowLabel(window.FileIdentity, width)
}

func (m Model) reviewFrameRect(window protocol.WindowContent) (uiRect, bool) {
	if !window.GeometrySet || window.ReviewFrame.Flags&1 == 0 {
		return uiRect{}, false
	}
	box := m.layout.body.screenRect(window.Geometry.TotalRect)
	// The BEAM reserves the border separately from the editable rectangle.
	box.X -= m.layout.body.X
	box.Y -= m.layout.body.Y
	return box, box.Width >= 4 && box.Height >= 3
}

func framedReviewCell(frames []uiRect, col, row int) bool {
	for _, box := range frames {
		if box.Contains(col, row) {
			return true
		}
	}
	return false
}

func (m Model) addReviewFrame(window protocol.WindowContent, box uiRect, add func(uiRect, []string)) {
	palette := m.palette()
	border := palette.PopupBorder()
	if window.ReviewFrame.Flags&2 != 0 {
		border = palette.slotOr(byte(generated.ColorRoleFocus), themePopupBorder)
	}
	base := lipgloss.NewStyle().Background(m.editorBackground())
	edge := base.Foreground(border)
	textStyle := base.Foreground(palette.slotOr(byte(generated.ColorRoleTextMuted), themeTabInactiveFG))
	shape := lipgloss.RoundedBorder()
	inner := box.Width - 2
	inset := gap(spaceSM)
	room := max(0, inner-2*len(inset))
	rule := func(left, fill, right, label string) string {
		if label == "" {
			return edge.Render(left + strings.Repeat(fill, inner) + right)
		}
		used := displayWidth(ansi.Strip(label)) + 2*len(inset)
		return edge.Render(left+strings.Repeat(fill, len(inset))) + label +
			edge.Render(strings.Repeat(fill, max(0, inner-used)+len(inset))+right)
	}

	title := sanitizeTerminalText(window.ReviewFrame.Title)
	if title != "" {
		title = textStyle.Bold(true).Render(ansi.TruncateWc(title, room, "…"))
	} else if room > 0 && window.FileIdentity.Basename != "" {
		title = strings.TrimRight(m.paneLabel(window, room), " ")
	}
	footer := sanitizeTerminalText(window.ReviewFrame.Footer)
	if displayWidth(footer) > room {
		footer = sanitizeTerminalText(window.ReviewFrame.Keys)
	}
	footer = textStyle.Render(ansi.TruncateWc(footer, room, "…"))
	add(uiRect{X: box.X, Y: box.Y}, []string{rule(shape.TopLeft, shape.Top, shape.TopRight, title)})
	add(uiRect{X: box.X, Y: box.Y + box.Height - 1}, []string{rule(shape.BottomLeft, shape.Bottom, shape.BottomRight, footer)})

	left, right := edge.Render(shape.Left), edge.Render(shape.Right)
	for row := box.Y + 1; row < box.Y+box.Height-1; row++ {
		add(uiRect{X: box.X, Y: row}, []string{left})
		add(uiRect{X: box.X + box.Width - 1, Y: row}, []string{right})
	}
}

func (m Model) windowLabelCanvasVisible() bool {
	home, _ := m.emptyState()
	return !home.Visible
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
