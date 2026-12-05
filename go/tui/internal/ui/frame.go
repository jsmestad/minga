package ui

import (
	"fmt"
	"image"
	"image/color"
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/colorprofile"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func (m Model) composeFrameWithLayers(content string, menu *lipgloss.Layer) (string, []*lipgloss.Layer, []gutterActHit) {
	_, covers := frameLines(content, m.width, m.height)
	return m.composeFrameCovering(content, menu, covers, m.presentOutputDrawer().layer)
}

// composeFrameCovering composes content over the window background and any overlay layers. covers says content has exactly
// one full-width line per row, so it paints every cell of the frame.
func (m Model) composeFrameCovering(content string, menu *lipgloss.Layer, covers bool, output *lipgloss.Layer) (string, []*lipgloss.Layer, []gutterActHit) {
	var overlays []*lipgloss.Layer
	if timeline := m.timelineLayer(); timeline != nil {
		overlays = append(overlays, timeline)
	}
	if drawer := m.tasksDrawerLayer(); drawer != nil {
		overlays = append(overlays, drawer)
	}
	if drawer := m.diagnosticsDrawerLayer(); drawer != nil {
		overlays = append(overlays, drawer)
	}
	if drawer := m.quickfixDrawerLayer(); drawer != nil {
		overlays = append(overlays, drawer)
	}
	if output != nil {
		overlays = append(overlays, output)
	}
	overlays = append(overlays, m.floatingOverlayLayers()...)
	indexed := m.colorProfile == colorprofile.ANSI256 || m.colorProfile == colorprofile.ANSI
	if covers && len(overlays) == 0 && menu == nil && frameFastPath {
		// Full-width content hides the background layer. Only indexed color needs to inspect those cells before output.
		if indexed {
			canvas := lipgloss.NewCanvas(m.width, m.height)
			uv.NewStyledString(content).Draw(canvas, canvas.Bounds())
			content = m.renderFrameCanvas(canvas, indexed)
		}
		return content, nil, gutterHitsShown(m.gutterHits, strings.Split(content, "\n"))
	}
	layers := append([]*lipgloss.Layer{
		lipgloss.NewLayer(m.windowBackground()).X(0).Y(0).Z(0),
		lipgloss.NewLayer(content).X(0).Y(0).Z(1),
	}, overlays...)
	compositor := lipgloss.NewCompositor(layers...)
	dimSource := m.switcherVisible() || m.tasksDrawerFocusDimming()
	if menu == nil && len(m.gutterHits) == 0 && !indexed && !dimSource {
		return compositor.Render(), layers[2:], nil
	}
	size := compositor.Bounds().Size()
	if menu != nil {
		size = image.Pt(m.width, m.height)
	}
	canvas := lipgloss.NewCanvas(size.X, size.Y)
	if dimSource {
		// Fade source cells before painting chrome/overlays, preserving the
		// underlying content, cursor, and presented hit coordinates.
		canvas.Compose(lipgloss.NewCompositor(layers[:2]...))
		m.dimEditorSource(canvas)
		canvas.Compose(lipgloss.NewCompositor(overlays...))
	} else {
		canvas.Compose(compositor)
	}
	if menu != nil {
		dimActMenuBackdrop(canvas, m.palette().Text(), m.palette().Role(generated.ColorRoleTextMuted), m.editorBackground())
		x, y := menu.GetX(), menu.GetY()
		menu.Draw(canvas, image.Rect(x, y, x+menu.Width(), y+menu.Height()))
		return m.renderFrameCanvas(canvas, indexed), append(layers[2:], menu), nil
	}
	// Check the final cells: split separators, clipping, and higher layers
	// can replace a sign after the editor row renderer emitted it.
	hits := m.gutterHits
	for i, hit := range m.gutterHits {
		cell := canvas.CellAt(hit.x, hit.y)
		if cell == nil || cell.Content != hit.glyph {
			hits = append([]gutterActHit(nil), m.gutterHits[:i]...)
			for _, next := range m.gutterHits[i+1:] {
				if cell := canvas.CellAt(next.x, next.y); cell != nil && cell.Content == next.glyph {
					hits = append(hits, next)
				}
			}
			break
		}
	}
	return m.renderFrameCanvas(canvas, indexed), layers[2:], hits
}

func (m Model) renderFrameCanvas(canvas *lipgloss.Canvas, indexed bool) string {
	if indexed {
		// Terminal-wide RGB defaults bypass Bubble Tea's cell color profile, and not every terminal accepts them.
		// Fill missing colors as cell styles so whitespace and text use the same palette, including custom ANSI colors.
		fg, bg := m.palette().Text(), m.editorBackground()
		for y := range canvas.Height() {
			for x := range canvas.Width() {
				cell := canvas.CellAt(x, y)
				if cell.Width == 0 {
					continue
				}
				if cell.Style.Bg == nil {
					cell.Style.Bg = bg
				}
				if cell.Style.Fg == nil {
					cell.Style.Fg = fg
				}
			}
		}
	}
	return canvas.Render()
}

// A visible, focused Tasks split dims source (as does the switcher). A
// conversation beside source, the modeline, sidebar and drawer are not source.
func (m Model) tasksDrawerFocusDimming() bool {
	drawer, visible := m.tasksDrawer()
	return visible && drawer.Focused != 0 && m.layout.drawer.Width > 0 && m.layout.drawer.Height > 0
}

func (m Model) dimEditorSource(canvas *lipgloss.Canvas) {
	text, background := m.palette().Text(), m.editorBackground()
	type shadeKey struct{ fg, bg uint32 }
	colors := make(map[shadeKey]color.Color)
	dim := func(rect uiRect) {
		bounds := image.Rect(rect.X, rect.Y, rect.X+rect.Width, rect.Y+rect.Height).Intersect(canvas.Bounds())
		for y := bounds.Min.Y; y < bounds.Max.Y; y++ {
			for x := bounds.Min.X; x < bounds.Max.X; x++ {
				cell := canvas.CellAt(x, y)
				if cell == nil || cell.Width == 0 || cell.Content == "" || cell.Content == " " {
					continue
				}
				// Do not recolour a reversed cursor/selection cell.
				if cell.Style.Attrs&uv.AttrReverse != 0 {
					continue
				}
				fg, bg := cell.Style.Fg, cell.Style.Bg
				if fg == nil {
					fg = text
				}
				if bg == nil {
					bg = background
				}
				fr, fgreen, fb, _ := fg.RGBA()
				br, bgreen, bb, _ := bg.RGBA()
				key := shadeKey{(fr>>8)<<16 | (fgreen>>8)<<8 | fb>>8, (br>>8)<<16 | (bgreen>>8)<<8 | bb>>8}
				shade, ok := colors[key]
				if !ok {
					shade = ansi.RGBColor{R: uint8((fr + br) / 2 >> 8), G: uint8((fgreen + bgreen) / 2 >> 8), B: uint8((fb + bb) / 2 >> 8)}
					colors[key] = shade
				}
				cell.Style.Fg = shade
			}
		}
	}
	if !m.agentChatVisible() {
		dim(m.layout.body)
		return
	}
	for _, id := range m.windowOrder {
		if id == protocol.AgentPromptWindowID {
			continue
		}
		window := m.windows[id]
		if placement, ok := m.semanticWindowPlacement(window); ok {
			dim(uiRect{X: m.layout.body.X + placement.col, Y: m.layout.body.Y + placement.row, Width: placement.width, Height: placement.height})
		}
		if label := m.windowLabelRect(window); label.Width > 0 {
			dim(label)
		}
	}
}

// Tint composed cells instead of replacing them with an opaque layer, toward
// the editor's own background. Every glyph behind the menu draws in ink, the
// theme's text_muted role.
func dimActMenuBackdrop(canvas *lipgloss.Canvas, text, ink, background color.Color) {
	r, g, b, _ := background.RGBA()
	type shadeKey struct {
		r, g, b, keep uint32
	}
	colors := make(map[shadeKey]color.Color)
	mix := func(value color.Color, keep uint32) color.Color {
		cr, cg, cb, _ := value.RGBA()
		if cr == r && cg == g && cb == b {
			return background
		}
		key := shadeKey{cr, cg, cb, keep}
		if mixed, ok := colors[key]; ok {
			return mixed
		}
		rr := ((cr*keep + r*(4-keep)) / 4) >> 8
		gg := ((cg*keep + g*(4-keep)) / 4) >> 8
		bb := ((cb*keep + b*(4-keep)) / 4) >> 8
		mixed := ansi.RGBColor{R: uint8(rr), G: uint8(gg), B: uint8(bb)}
		colors[key] = mixed
		return mixed
	}
	for y := range canvas.Height() {
		for x := range canvas.Width() {
			cell := canvas.CellAt(x, y)
			if cell == nil || cell.Width == 0 {
				continue
			}
			style := &cell.Style
			if style.Fg == nil {
				style.Fg = text
			}
			if style.Bg == nil {
				style.Bg = background
			}
			if style.Attrs&uv.AttrReverse != 0 {
				style.Fg, style.Bg = style.Bg, style.Fg
				style.Attrs &^= uv.AttrReverse
			}
			style.Fg = mix(style.Fg, 2)
			style.Bg = mix(style.Bg, 1)
			if cell.Content != "" && cell.Content != " " {
				style.Fg = ink
				style.Attrs &^= uv.AttrFaint
			}
			if style.UnderlineColor != nil {
				style.UnderlineColor = mix(style.UnderlineColor, 2)
			}
		}
	}
}

func (m Model) windowBackground() string {
	width := max(m.width, 1)
	height := max(m.height, 1)
	background := m.editorBackground()
	// View runs after every message, and the background only changes with the size or the editor background.
	key := fmt.Sprint(width, "x", height, " ", background)
	return m.lineCache.windowBackground(key, func() string {
		line := strings.Repeat(" ", width)
		lines := make([]string, height)
		style := lipgloss.NewStyle().Background(background).Width(width)
		for i := range lines {
			lines[i] = style.Render(line)
		}
		return strings.Join(lines, "\n")
	})
}

// frameFastPath lets tests compare the frame View returns without the compositor against the composed one.
var frameFastPath = true

// frameLines returns content's lines when it has exactly height lines, each exactly width cells wide, so it paints
// every cell of the frame.
func frameLines(content string, width, height int) ([]string, bool) {
	if width <= 0 || height <= 0 {
		return nil, false
	}
	lines := make([]string, 0, height)
	for line := range strings.SplitSeq(content, "\n") {
		if len(lines) == height || ansi.StringWidth(line) != width {
			return nil, false
		}
		lines = append(lines, line)
	}
	return lines, len(lines) == height
}

// gutterHitsShown keeps the gutter hits whose glyph is still in their cell, as the canvas check does: the final cells
// of a frame can replace a sign the editor row renderer emitted. lines are the frame's rows, each filling its row.
func gutterHitsShown(hits []gutterActHit, lines []string) []gutterActHit {
	shown := hits
	for i, hit := range hits {
		if gutterGlyphAt(lines, hit) {
			continue
		}
		shown = append([]gutterActHit(nil), hits[:i]...)
		for _, next := range hits[i+1:] {
			if gutterGlyphAt(lines, next) {
				shown = append(shown, next)
			}
		}
		break
	}
	if len(shown) == 0 {
		return nil
	}
	return shown
}

func gutterGlyphAt(lines []string, hit gutterActHit) bool {
	if hit.y < 0 || hit.y >= len(lines) || hit.x < 0 {
		return false
	}
	return ansi.Strip(ansi.Cut(lines[hit.y], hit.x, hit.x+1)) == hit.glyph
}
