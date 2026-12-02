package ui

import (
	"hash/maphash"
	"image/color"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"github.com/rivo/uniseg"
)

var outputLevelNames = [protocol.OutputLevelCount]string{"DEBUG", "INFO", "WARN", "ERROR"}
var outputSubsystemNames = [protocol.OutputSubsystemCount]string{"editor", "lsp", "parser", "git", "render", "agent", "zig", "gui"}

const outputDrawerLayerZ = 2

type outputDrawerHit struct {
	box    uiRect
	intent outputDrawerIntent
}

type outputDrawerPress struct {
	target outputDrawerTarget
	intent outputDrawerIntent
}

type outputDrawerPresentation struct {
	box    uiRect
	target outputDrawerTarget
	hits   []outputDrawerHit
	layer  *lipgloss.Layer
}

func (p *outputDrawerPresentation) hit(x, y, width int, intent outputDrawerIntent) {
	p.hits = append(p.hits, outputDrawerHit{uiRect{p.box.X + x, p.box.Y + y, width, 1}, intent})
}

func (m Model) outputDrawerControlRows() int {
	body := m.layout.drawer.Height - 2
	if body < 2 {
		return 0
	}
	if body >= 3 && m.output.Query != "" {
		return 2
	}
	return 1
}

func (m Model) outputDrawerRowHeight() int {
	return max(m.layout.drawer.Height-2-m.outputDrawerControlRows(), 0)
}

func (m Model) presentOutputDrawer() outputDrawerPresentation {
	d, box := m.output, m.layout.drawer
	if d.Offer == 0 || box.Width < 3 || box.Height == 0 {
		return outputDrawerPresentation{}
	}
	view := outputDrawerPresentation{box: box, target: d.target()}
	p := m.palette()
	focused := m.outputDrawerFocused()
	frame := m.tasksDrawerFrame(focused)
	edge := lipgloss.RoundedBorder()
	width, bodyHeight := frame.contentWidth(box.Width), frame.contentHeight(box.Height)
	text := frame.surface.Foreground(p.Text())
	button := text.Bold(true)
	inset := gap(drawerHeaderInset)
	state := "On hold"
	other := outputControl{"G Latest", outputDrawerIntent{action: protocol.OutputLatest}}
	if d.Follow != 0 && d.anchor == 0 {
		state = "Following"
		if len(d.Rows) > 0 && m.outputDrawerRowHeight() > 0 {
			other = outputControl{"H Hold", outputDrawerIntent{action: protocol.OutputScrolledAway, value: d.Rows[d.start(m.outputDrawerRowHeight())].ID}}
		} else {
			other = outputControl{}
		}
	}
	close := outputControl{"q Close", outputDrawerIntent{action: protocol.OutputClose}}
	if width < displayWidth(close.label)+drawerHeaderInset.cols() {
		close.label = "Close"
	}
	var header string
	if displayWidth(close.label) <= width {
		start := width - displayWidth(close.label)
		view.hit(1+start, 0, displayWidth(close.label), close.intent)
		left := drawerTitleText.style(p).Background(p.Surface()).Render(inset + sanitizeTerminalText(d.Title))
		left += text.Render(gap(drawerTitleToCounts) + state)
		header = padTo(clipText(left, max(start-drawerHeaderInset.cols(), 0)), start, frame.surface) + button.Render(close.label)
	} else {
		header = text.Render(clipText(sanitizeTerminalText(d.Title), width))
	}
	top := diagnosticsEdge(frame, edge.TopLeft, edge.Top, edge.TopRight, header, width)
	lines := []string{top}
	if box.Height == 1 {
		view.layer = lipgloss.NewLayer(top).X(box.X).Y(box.Y).Z(outputDrawerLayerZ)
		return view
	}

	body := make([]string, 0, bodyHeight)
	controls := m.outputDrawerControlRows()
	var controlsFit bool
	if controls > 0 {
		var line string
		line, controlsFit = view.controls(button, width, 1,
			outputControl{"/ Search", outputDrawerIntent{action: protocol.OutputOpenQuery}},
			outputControl{"l Levels", outputDrawerIntent{action: protocol.OutputOpenLevels}},
			outputControl{"s Subsystems", outputDrawerIntent{action: protocol.OutputOpenSubsystems}},
			outputControl{"r Reset", outputDrawerIntent{action: protocol.OutputResetFilters}}, other)
		body = append(body, line)
		if controls == 2 {
			body = append(body, text.Render(clipWithEllipsis(inset+"Search:"+gap(promptLabelToQuery)+sanitizeTerminalText(d.Query), width)))
		}
	}
	height := m.outputDrawerRowHeight()
	if len(d.Rows) == 0 && height > 0 {
		body = append(body, text.Render(clipText(inset+"No matching messages", width)))
	}
	first := d.start(height)
	for _, row := range d.Rows[first:min(first+height, len(d.Rows))] {
		body = append(body, view.row(p, row, d.SelectedID == row.ID, focused, 1+len(body), width))
	}
	var footer string
	if !controlsFit && other.label != "" {
		footer, _ = view.controls(button, width, box.Height-1, other)
	}
	if focused && len(d.Rows) > 0 {
		hint := "j/k Move"
		if selected, ok := d.row(d.SelectedID); ok && selected.HasSource != 0 {
			hint += gap(drawerHintToHint) + "Enter Visit"
		}
		footer += text.Render(gap(drawerHintToHint) + hint)
	}
	for len(body) < bodyHeight {
		body = append(body, "")
	}
	lines = append(lines, frame.renderSides(box.Width, body)...)
	lines = append(lines, diagnosticsEdge(frame, edge.BottomLeft, edge.Bottom, edge.BottomRight, footer, width))
	view.layer = lipgloss.NewLayer(strings.Join(lines, "\n")).X(box.X).Y(box.Y).Z(outputDrawerLayerZ)
	return view
}

type outputControl struct {
	label  string
	intent outputDrawerIntent
}

func (p *outputDrawerPresentation) controls(style lipgloss.Style, width, y int, controls ...outputControl) (string, bool) {
	var line strings.Builder
	x := drawerBodyInset.cols()
	for _, control := range controls {
		if control.label == "" {
			continue
		}
		cells := displayWidth(control.label)
		if x+cells > width {
			return line.String(), false
		}
		if line.Len() == 0 {
			line.WriteString(style.Render(gap(drawerBodyInset)))
		} else {
			line.WriteString(style.Render(gap(drawerHintToHint)))
		}
		key, action, _ := strings.Cut(control.label, " ")
		line.WriteString(style.Bold(true).Render(key))
		line.WriteString(style.Bold(false).Render(" " + action))
		p.hit(1+x, y, cells, control.intent)
		x += cells + drawerHintToHint.cols()
	}
	return line.String(), true
}

func (v *outputDrawerPresentation) row(p palette, row generated.OutputDrawerRow, selected, focused bool, y, width int) string {
	background := p.Surface()
	foreground := p.Text()
	if selected {
		background = p.SurfaceAlt()
		if focused {
			background = p.AccentWash()
		}
	}
	style := lipgloss.NewStyle().Background(background).Foreground(foreground)
	mark := gap(listRowGlyphToTitle)
	if selected {
		mark = style.Foreground(outputLevelColor(p, row.Level)).Render("▌")
	}
	lead := mark + style.Render(gap(listRowGlyphToTitle))
	levelStyle := style.Bold(true)
	if row.Level >= 2 {
		levelStyle = levelStyle.Foreground(outputLevelColor(p, row.Level))
	}
	label := levelStyle.Render(outputLevelNames[row.Level]) + style.Render(gap(listRowGlyphToTitle)+outputSubsystemNames[row.Subsystem])
	if row.TsSecs != 0 && width >= 72 {
		label = style.Render(time.Unix(int64(row.TsSecs), 0).UTC().Format("15:04:05")+gap(listRowGlyphToTitle)) + label
	}
	room := width - displayWidth(lead)
	visit := "Visit"
	visitWidth := displayWidth(visit) + listRowTitleToMeta.cols() + listRowTrailingInset.cols()
	source := row.HasSource != 0 && room > visitWidth
	if source {
		room -= visitWidth
	}
	label = clipText(label, room)
	lead += label
	messageWidth := max(room-displayWidth(label)-listRowGlyphToTitle.cols(), 0)
	line := lead
	if messageWidth > 0 {
		line += style.Render(gap(listRowGlyphToTitle) + fitOutputText(row.Text, messageWidth))
	}
	v.hit(1, y, width, outputDrawerIntent{action: protocol.OutputSelect, value: row.ID})
	if source {
		x := width - displayWidth(visit) - listRowTrailingInset.cols()
		line = padTo(line, x, style) + style.Bold(true).Underline(true).Render(visit)
		v.hit(1+x, y, displayWidth(visit), outputDrawerIntent{action: protocol.OutputVisit, value: row.ID})
	}
	return padTo(line, width, style)
}

// Log rows are already plain text. Read only enough graphemes to establish
// the clipped prefix instead of measuring the full retained message.
func fitOutputText(text string, width int) string {
	if width <= 0 {
		return ""
	}
	cells, prefix := 0, 0
	for g := uniseg.NewGraphemes(text); g.Next(); {
		cells += g.Width()
		if cells > width {
			if next, _ := utf8.DecodeRuneInString(text[prefix:]); !unicode.IsSpace(next) {
				if gap := strings.LastIndexFunc(text[:prefix], unicode.IsSpace); gap > 0 {
					prefix = gap
				}
			}
			return strings.TrimRightFunc(text[:prefix], unicode.IsSpace) + "…"
		}
		if cells < width {
			_, prefix = g.Positions()
		}
	}
	return text
}

func outputLevelColor(p palette, level byte) color.Color {
	switch level {
	case 0:
		return p.Muted()
	case 1:
		return p.Info()
	case 2:
		return p.Warning()
	default:
		return p.Error()
	}
}

func (v outputDrawerPresentation) press(click tea.MouseClickMsg, layers []*lipgloss.Layer) (outputDrawerPress, bool) {
	if !v.box.Contains(click.X, click.Y) || v.layer == nil {
		return outputDrawerPress{}, false
	}
	for _, layer := range layers {
		box := uiRect{layer.GetX(), layer.GetY(), layer.Width(), layer.Height()}
		if layer.GetZ() > outputDrawerLayerZ && box.Contains(click.X, click.Y) {
			return outputDrawerPress{}, false
		}
	}
	// A row's explicit Visit action wins over its wider selection hit.
	for i := len(v.hits) - 1; i >= 0; i-- {
		if hit := v.hits[i]; hit.box.Contains(click.X, click.Y) {
			return outputDrawerPress{v.target, hit.intent}, true
		}
	}
	return outputDrawerPress{}, true
}

func (v outputDrawerPresentation) stamp() uint64 {
	if v.layer == nil {
		return 0
	}
	stamp := maphash.Comparable(actMenuHitSeed, v.target) ^ maphash.Comparable(actMenuHitSeed, v.box)
	for _, hit := range v.hits {
		stamp ^= maphash.Comparable(actMenuHitSeed, hit)
	}
	return stamp
}
