package ui

import (
	"fmt"
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"github.com/rivo/uniseg"
)

// The rounded border and the prompt use three rows; the remaining rows are
// shared by the explanation, section headers and activatable items.
const switcherChromeRows = 3

type switcherLayout struct {
	width, height int
	detailRows    []string
}

func (l switcherLayout) rowBudget() int {
	return max(l.height-switcherChromeRows-len(l.detailRows), 0)
}

// Fit the floating drawer against the actual footer reservation, not the
// editor body (which may have a covered drawer of its own).
func (m Model) switcherLayout(picker protocol.Picker) switcherLayout {
	frame := m.tasksDrawerFrame(true)
	width := m.floatingPickerWidth()
	available := m.layout.footer.Y
	if width < 3 {
		return switcherLayout{width: width}
	}
	height := min(available, max(switcherChromeRows+1, min(available/2, maxPopupRows+switcherChromeRows)))
	bodyWidth := frame.contentWidth(width)
	var errorRows, emptyHeader []string
	if picker.LoadStatus == 2 && picker.LoadError != "" {
		// A long no-project remedy must remain readable, rather than being
		// clipped next to the count in the border.
		room := max(bodyWidth-drawerBodyInset.cols()-listRowTrailingInset.cols(), 1)
		style := m.popupLineStyle(bodyWidth)
		for _, line := range wrapText(sanitizeTerminalText(picker.LoadError), room) {
			errorRows = append(errorRows, renderPadded(style, gap(drawerBodyInset)+line, bodyWidth))
		}
	}
	if picker.Empty != nil {
		emptyHeader = emptyListHeader(*picker.Empty, bodyWidth, m.pickerEmptyColors(), m.palette())
	}
	if len(errorRows) > 0 || picker.Empty != nil {
		needed := switcherChromeRows + len(errorRows) + len(emptyHeader) + len(picker.Items)
		height = min(available, max(height, needed))
		if needed > height {
			errorRows = errorRows[:min(len(errorRows), max(height-switcherChromeRows-len(picker.Items), 0))]
			emptyHeader = m.pickerEmptyHeaderInRows(picker, max(height-switcherChromeRows-len(errorRows), 0), bodyWidth)
		}
	}
	return switcherLayout{width: width, height: height, detailRows: append(errorRows, emptyHeader...)}
}

func (m Model) renderSwitcher(picker protocol.Picker) string {
	layout := m.switcherLayout(picker)
	if layout.height < switcherChromeRows || layout.width < 3 {
		return ""
	}
	p := m.palette()
	frame := m.tasksDrawerFrame(true)
	edge := lipgloss.RoundedBorder()
	width := frame.contentWidth(layout.width)
	base := frame.surface.ColorWhitespace(true)
	title := drawerTitleText.style(p).Foreground(p.PopupText()).Background(p.PopupSurface())
	muted := base.Foreground(p.PopupMutedText())
	key := base.Foreground(p.Accent())
	inset := gap(drawerHeaderInset)
	count := fmt.Sprintf("%d of %d", picker.Filtered, picker.Total)
	header := title.Render(inset+sanitizeTerminalText(picker.Title)) + muted.Render(gap(drawerTitleToCounts)+count+inset)
	if picker.LoadStatus == 1 {
		header += muted.Render(m.feedback.spinner() + " loading" + inset)
	}
	top := diagnosticsEdge(frame, edge.TopLeft, edge.Top, edge.TopRight, header, width)
	prompt := key.Render(gap(drawerBodyInset)+"›"+gap(promptLabelToQuery)) + base.Foreground(p.PopupText()).Render(sanitizeTerminalText(picker.Query))
	body := []string{renderPadded(base, prompt, width)}
	body = append(body, layout.detailRows...)
	body = m.appendPickerRows(body, picker.Title, picker, layout.rowBudget(), width)

	// Use whole BEAM-authored hints. Never invent a key for a rebound action,
	// nor clip a shortcut in half on a narrower terminal.
	var hints []string
	used := 2 * drawerHeaderInset.cols()
	for _, hint := range picker.Hints {
		part := key.Render(sanitizeTerminalText(hint.Keys)) + muted.Render(gap(drawerKeyToHint)+sanitizeTerminalText(hint.Word))
		needed := displayWidth(part)
		if len(hints) > 0 {
			needed += drawerHintToHint.cols()
		}
		if used+needed > width {
			continue
		}
		hints = append(hints, part)
		used += needed
	}
	footer := ""
	if len(hints) > 0 {
		footer = base.Render(inset) + strings.Join(hints, base.Render(gap(drawerHintToHint))) + base.Render(inset)
	}
	bottom := diagnosticsEdge(frame, edge.BottomLeft, edge.Bottom, edge.BottomRight, footer, width)
	lines := append([]string{top}, frame.renderSides(layout.width, body)...)
	return strings.Join(append(lines, bottom), "\n")
}

// A switcher file row retains both the directory (inline) and the row's
// status/annotation (trailing), including the pin's real shortcut.
func (m Model) renderSwitcherItemRow(item protocol.PickerItem, selected bool, width int) string {
	p := m.palette()
	fg, bg := p.PopupText(), p.PopupSurface()
	if selected {
		fg, bg = p.PopupSelectionText(), p.PopupSelection()
	}
	base := lipgloss.NewStyle().Foreground(fg).Background(bg).ColorWhitespace(true)
	muted := base.Foreground(p.PopupMutedText())
	marker := " "
	if selected {
		marker = "▌"
		muted = base
	}
	lead := base.Render(gap(drawerBodyInset)) + base.Foreground(p.Accent()).Render(marker) + base.Render(gap(listRowGlyphToTitle))
	room := max(width-displayWidth(lead)-listRowTrailingInset.cols(), 0)
	annotation := strings.TrimSpace(item.Annotation)
	status := ""
	if item.HasStatus() {
		status = pickerStatusGlyph(item.StatusTone) + item.Status
	}
	// Reserve status and then annotation, while leaving a readable filename.
	metaRoom := max(room-min(room, pickerMinLabel)-listRowTitleToMeta.cols(), 0)
	status = ansi.TruncateWc(status, metaRoom, "…")
	annotationRoom := metaRoom - displayWidth(status)
	if status != "" && annotation != "" {
		annotationRoom -= listRowTitleToMeta.cols()
	}
	annotation = ansi.TruncateWc(annotation, max(annotationRoom, 0), "…")
	metaWidth := displayWidth(status) + displayWidth(annotation)
	if status != "" && annotation != "" {
		metaWidth += listRowTitleToMeta.cols()
	}
	leftRoom := room
	if metaWidth > 0 {
		leftRoom -= metaWidth + listRowTitleToMeta.cols()
	}
	label := ansi.TruncateWc(item.Label, max(leftRoom, 0), "…")
	labelStyle := base.Bold(selected)
	matchStyle := labelStyle.Bold(true).Underline(true)
	if !selected {
		matchStyle = matchStyle.Foreground(p.Accent())
	}
	var text strings.Builder
	text.WriteString(lead)
	text.WriteString(switcherMatchedLabel(label, item.MatchPositions, labelStyle, matchStyle))
	leftUsed := displayWidth(label)
	if description := strings.TrimSpace(item.Description); description != "" {
		if available := leftRoom - displayWidth(label) - listRowTitleToMeta.cols(); available > 0 {
			description = ansi.TruncateWc(description, available, "…")
			text.WriteString(muted.Render(gap(listRowTitleToMeta) + description))
			leftUsed += listRowTitleToMeta.cols() + displayWidth(description)
		}
	}
	if metaWidth > 0 {
		text.WriteString(base.Render(strings.Repeat(" ", max(room-leftUsed-metaWidth, 0))))
		if annotation != "" {
			text.WriteString(muted.Render(annotation))
			if status != "" {
				text.WriteString(base.Render(gap(listRowTitleToMeta)))
			}
		}
		if status != "" {
			style := base
			if !selected {
				style = style.Foreground(p.pickerStatusColor(item.StatusTone))
			}
			text.WriteString(style.Render(status))
		}
	}
	return renderPadded(base.Width(width), text.String(), width)
}

// Render runs of matching graphemes from the authored positions, not from
// another fuzzy matcher. Keep an unfiltered label in a single style run.
func switcherMatchedLabel(label string, matches []uint16, plain, match lipgloss.Style) string {
	if len(matches) == 0 {
		return plain.Render(label)
	}
	var result strings.Builder
	graphemes := uniseg.NewGraphemes(label)
	runStart, matching := 0, false
	appendRun := func(end int) {
		if end > runStart {
			style := plain
			if matching {
				style = match
			}
			result.WriteString(style.Render(label[runStart:end]))
		}
	}
	for index := 0; graphemes.Next(); index++ {
		for len(matches) > 0 && int(matches[0]) < index {
			matches = matches[1:]
		}
		nextMatching := len(matches) > 0 && int(matches[0]) == index
		if nextMatching != matching {
			start, _ := graphemes.Positions()
			appendRun(start)
			runStart, matching = start, nextMatching
		}
	}
	appendRun(len(label))
	return result.String()
}
