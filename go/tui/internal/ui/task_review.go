package ui

import (
	"fmt"
	"hash/maphash"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"github.com/rivo/uniseg"
)

type taskReviewHit struct {
	box    uiRect
	target taskReviewTarget
	line   uint32
	field  uint16
	action byte
	bulk   bool
}

type taskReviewPane struct {
	box             uiRect
	target          taskReviewTarget
	focusGeneration uint64
	selected        uint32
}

type taskReviewCursor struct {
	window  uint16
	x, y    int
	visible bool
}

type taskReviewPaint struct {
	panes  []taskReviewPane
	hits   []taskReviewHit
	cursor taskReviewCursor
}

func (m Model) addTaskReviewBody(window protocol.WindowContent, review taskReviewState, box uiRect, add func(uiRect, []string)) {
	width, height := box.Width-2, box.Height-2
	x, y := box.X+1, box.Y+1
	screen := uiRect{X: m.layout.body.X + box.X, Y: m.layout.body.Y + box.Y, Width: box.Width, Height: box.Height}
	if p := m.taskReviewPaint; p != nil {
		p.panes = append(p.panes, taskReviewPane{screen, review.target, window.AccessibilityGeneration, review.selected})
	}
	start := m.presentationSourceStart(window, height)
	// Paint the exact committed row order and local presentation offset.
	// Stationary header and action nodes have reserved non-body line IDs.
	painted := m.windowVisibleRows(window, start, height)
	lines := make([]string, 0, height)
	selectedFile := review.selectedFile()
	blank := lipgloss.NewStyle().Background(m.editorBackground()).Render(strings.Repeat(" ", width))
	for offset, row := range painted.rows {
		node, exists := review.byLine[row.BufferLine]
		if !exists || reviewPinned(node) {
			lines = append(lines, blank)
			continue
		}
		line := m.renderTaskReviewNode(window, review, node, row, painted.index(offset), start+offset-m.presentationPayloadStart(window), start+offset, width, m.layout.body.X+x, m.layout.body.Y+y+offset, selectedFile)
		lines = append(lines, line)
	}
	for len(lines) < height {
		lines = append(lines, blank)
	}
	add(uiRect{X: x, Y: y}, lines)
}

func (m Model) reviewFieldStyle(base lipgloss.Style, field generated.TaskReviewField, selected bool) lipgloss.Style {
	p := m.palette()
	switch field.Role {
	case generated.TaskReviewFieldRoleTitle, generated.TaskReviewFieldRoleSection:
		return base.Bold(true)
	case generated.TaskReviewFieldRoleMeta, generated.TaskReviewFieldRoleConnector, generated.TaskReviewFieldRolePosition:
		return base.Foreground(p.Muted())
	case generated.TaskReviewFieldRoleDone, generated.TaskReviewFieldRoleAdded, generated.TaskReviewFieldRoleAddition, generated.TaskReviewFieldRoleKeepKey:
		return base.Foreground(p.GitAdded())
	case generated.TaskReviewFieldRoleRemoved, generated.TaskReviewFieldRoleRemoval, generated.TaskReviewFieldRoleRejectKey:
		return base.Foreground(p.GitDeleted())
	case generated.TaskReviewFieldRoleBlocked:
		return base.Foreground(p.Warning())
	case generated.TaskReviewFieldRoleCurrent:
		if selected {
			return base.Foreground(p.Role(generated.ColorRoleMinga)).Bold(true)
		}
	case generated.TaskReviewFieldRoleKey, generated.TaskReviewFieldRolePrimaryKey, generated.TaskReviewFieldRolePrimaryAction:
		return base.Foreground(p.Accent()).Bold(true)
	case generated.TaskReviewFieldRoleState:
		if state, ok := generated.SpineStateFromWire(field.State); ok {
			return base.Foreground(p.State(state))
		}
	}
	return base
}

// A clipped field keeps only real graphemes in its source-column mapping.
// The ellipsis is presentation chrome, never a hidden logical character.
type reviewFieldSlice struct {
	text          string
	offset        int
	before, after string
}

func reviewFieldClip(text string, room int, suffix bool) reviewFieldSlice {
	if room <= 0 {
		return reviewFieldSlice{}
	}
	width := displayWidth(text)
	if width <= room {
		return reviewFieldSlice{text: text}
	}
	if suffix {
		for gs := uniseg.NewGraphemes(text); gs.Next(); {
			width -= displayWidth(gs.Str())
			if width <= room-1 {
				_, end := gs.Positions()
				return reviewFieldSlice{text: text[end:], offset: end, before: "…"}
			}
		}
		return reviewFieldSlice{offset: len(text), before: "…"}
	}
	end, cells := 0, 0
	for gs := uniseg.NewGraphemes(text); gs.Next(); {
		cells += displayWidth(gs.Str())
		if cells > room-1 {
			break
		}
		_, end = gs.Positions()
	}
	return reviewFieldSlice{text: text[:end], after: "…"}
}

func (m Model) renderTaskReviewNode(window protocol.WindowContent, review taskReviewState, node generated.TaskReviewNode, row protocol.WindowRow, index, content, rank, width, x, y int, selectedFile string) string {
	p := m.palette()
	selected := node.Line == review.selected
	bg := m.editorBackground()
	if node.Kind == generated.TaskReviewNodeKindFile && node.ID == selectedFile {
		bg = p.Role(generated.ColorRoleMingaShade)
	} else if node.Kind == generated.TaskReviewNodeKindDiff {
		for _, field := range node.Fields {
			switch field.Role {
			case generated.TaskReviewFieldRoleAdded:
				bg = p.blendSlots(themeEditorBG, themeGitAddedFG, .15)
			case generated.TaskReviewFieldRoleRemoved:
				bg = p.blendSlots(themeEditorBG, themeGitDeletedFG, .15)
			}
		}
	}
	base := lipgloss.NewStyle().Background(bg).Foreground(p.Text())
	var b strings.Builder
	col := 0
	// File totals are pinned at the right, independently of path length.
	trailing, trailingWidth := -1, 0
	for i, field := range node.Fields {
		if field.Role != generated.TaskReviewFieldRoleFile {
			continue
		}
		// All metadata after the path (counts, signed totals, or an
		// outcome) is one trailing run. A compact path gives way to it first.
		for j := i + 1; j < len(node.Fields); j++ {
			next := node.Fields[j]
			if trailing < 0 && next.Role != generated.TaskReviewFieldRolePlain {
				trailing = j
			}
			if trailing >= 0 {
				trailingWidth += displayWidth(next.Text)
			}
		}
		break
	}
	trailingWidth = min(trailingWidth, width/2)
	end := width
	if trailing >= 0 {
		end -= trailingWidth + spaceSM.cols()
	}
	current := ""
	if selected && node.Kind == generated.TaskReviewNodeKindChange && width >= 24 {
		current = "current"
		end -= displayWidth(current) + spaceSM.cols()
	}
	cursorRank, cursorCol, hasCursor := m.windowCursorRankAndColumn(window)
	for i, field := range node.Fields {
		limit := end
		if trailing >= 0 && i >= trailing {
			limit = width
			if i == trailing {
				pad := max(width-trailingWidth-col, 0)
				b.WriteString(base.Render(strings.Repeat(" ", pad)))
				col += pad
			}
		}
		if col >= limit {
			continue
		}
		lead := ""
		if field.Role == generated.TaskReviewFieldRoleConnector {
			if node.Kind == generated.TaskReviewNodeKindFile && node.Flags&protocol.TaskReviewExpandable != 0 {
				lead = "▾ "
				if review.closed[node.Line] {
					lead = "▸ "
				}
			} else if selected && node.Kind == generated.TaskReviewNodeKindChange {
				lead = "› "
			}
		}
		fieldStart := col
		style := m.reviewFieldStyle(base, field, selected)
		if node.Kind == generated.TaskReviewNodeKindOutcome && field.Role == generated.TaskReviewFieldRoleDone {
			style = style.Bold(textCompletion.treatment() == treatmentBold)
		}
		text := sanitizeTerminalText(field.Text)
		clipped := reviewFieldClip(text, max(limit-col-displayWidth(lead), 0), field.Role == generated.TaskReviewFieldRoleFile)
		if clipped.before != "" {
			b.WriteString(style.Render(clipped.before))
			col += displayWidth(clipped.before)
		}
		// The raw row supplies only the original source-column mapping and
		// BEAM-authored highlight spans, never the semantic text or hierarchy.
		sourceCol := displayWidth(row.Text[:min(int(field.FirstByte), len(row.Text))])
		sourceCol += displayWidth(text[:clipped.offset])
		for gs := uniseg.NewGraphemes(clipped.text); gs.Next(); {
			glyph := gs.Str()
			cells := displayWidth(glyph)
			cellStyle := style
			// Preserve the BEAM's baked search/document highlights, but not the
			// old logical Review cursor band (the file/current tree conveys it).
			span := spanAt(row.Spans, uint16(sourceCol))
			if span.BG != 0 && span.BG != p.colors[themeEditorBG] && span.BG != p.colors[byte(generated.ColorRoleMingaShade)] {
				cellStyle = cellStyle.Background(lipgloss.Color(fmt.Sprintf("#%06X", span.BG)))
				if span.FG != 0 {
					cellStyle = cellStyle.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", span.FG)))
				}
			}
			cellStyle = m.applyWindowOverlaysAt(cellStyle, window, index, content, sourceCol)
			if hasCursor && rank == cursorRank && sourceCol <= cursorCol && cursorCol < sourceCol+cells && m.taskReviewPaint != nil {
				m.taskReviewPaint.cursor = taskReviewCursor{window.ID, x + col, y, true}
			}
			b.WriteString(renderCell(cellStyle, glyph))
			col += cells
			sourceCol += cells
		}
		if clipped.after != "" {
			b.WriteString(style.Render(clipped.after))
			col += displayWidth(clipped.after)
		}
		if lead != "" && col+displayWidth(lead) <= limit {
			ink := p.Muted()
			if selected || node.ID == selectedFile {
				ink = p.Role(generated.ColorRoleMinga)
			}
			b.WriteString(base.Foreground(ink).Render(lead))
			col += displayWidth(lead)
		}
		m.addTaskReviewHit(review.target, node.Line, i, field, x+fieldStart, y, col-fieldStart)
	}
	if hasCursor && rank == cursorRank && cursorCol == displayWidth(row.Text) && col < end && m.taskReviewPaint != nil && !m.taskReviewPaint.cursor.visible {
		m.taskReviewPaint.cursor = taskReviewCursor{window.ID, x + col, y, true}
	}
	if current != "" {
		pad := max(width-displayWidth(current)-col, 0)
		b.WriteString(base.Render(strings.Repeat(" ", pad)))
		b.WriteString(base.Foreground(p.Role(generated.ColorRoleMinga)).Render(current))
		col += pad + displayWidth(current)
	}
	b.WriteString(base.Render(strings.Repeat(" ", max(width-col, 0))))
	return b.String()
}

func (m Model) addTaskReviewHit(target taskReviewTarget, line uint32, index int, field generated.TaskReviewField, x, y, width int) {
	if m.taskReviewPaint != nil && width > 0 && field.Action != 0 {
		m.taskReviewPaint.hits = append(m.taskReviewPaint.hits, taskReviewHit{box: uiRect{X: x, Y: y, Width: width, Height: 1}, target: target, line: line, field: uint16(index), action: field.Action})
	}
}

type reviewBorderPair struct {
	node       generated.TaskReviewNode
	key, label int
	labelText  string
	width      int
	priority   int
}

func (m Model) taskReviewBorderLabels(review taskReviewState, box uiRect, room, inset int) (string, string) {
	base := lipgloss.NewStyle().Background(m.editorBackground()).Foreground(m.palette().Text())
	x, y := m.layout.body.X+box.X+inset, m.layout.body.Y+box.Y
	var header, footer strings.Builder
	var pairs []reviewBorderPair
	hcol := 0
	for _, line := range review.pinnedLines() {
		node := review.pinned[line]
		if node.Kind == generated.TaskReviewNodeKindActions && line != 0xfffffff1 {
			continue // Secondary actions retain their BEAM keyboard bindings.
		}
		for i, field := range node.Fields {
			if node.Kind == generated.TaskReviewNodeKindHeader {
				text := ansi.TruncateWc(sanitizeTerminalText(field.Text), max(room-hcol, 0), "…")
				width := displayWidth(text)
				header.WriteString(m.reviewFieldStyle(base, field, false).Render(text))
				m.addTaskReviewHit(review.target, node.Line, i, field, x+hcol, y, width)
				hcol += width
				continue
			}
			if field.Action == 0 || i+1 >= len(node.Fields) {
				continue
			}
			switch field.Role {
			case generated.TaskReviewFieldRoleKey, generated.TaskReviewFieldRolePrimaryKey, generated.TaskReviewFieldRoleKeepKey, generated.TaskReviewFieldRoleRejectKey:
			default:
				continue
			}
			// The bottom border prioritizes decision, close, and diff controls
			// on a compact pane, never a second row or a bare list of keys.
			priority := 2
			switch field.Text {
			case "y", "n", "Y", "q":
				priority = 0
			case "=", "]h":
				priority = 1
			}
			label := strings.TrimSpace(node.Fields[i+1].Text)
			pairs = append(pairs, reviewBorderPair{node: node, key: i, label: i + 1, labelText: label, width: displayWidth(field.Text) + spaceSM.cols() + displayWidth(label), priority: priority})
		}
	}
	total := max(len(pairs)-1, 0) * spaceSM.cols()
	for _, pair := range pairs {
		total += pair.width
	}
	if total > room {
		// Keep the bulk action readable and available beside source at
		// compact widths; its hit still names the full logical label.
		for i := range pairs {
			pair := &pairs[i]
			if pair.node.Fields[pair.key].Text == "Y" {
				compact := strings.TrimPrefix(pair.labelText, "Keep ")
				pair.width -= displayWidth(pair.labelText) - displayWidth(compact)
				pair.labelText = compact
			}
		}
	}
	show := make([]bool, len(pairs))
	used := 0
	for priority := 0; priority <= 2; priority++ {
		for i, pair := range pairs {
			if pair.priority != priority {
				continue
			}
			gapWidth := 0
			if used != 0 {
				gapWidth = spaceSM.cols()
			}
			if used+gapWidth+pair.width <= room {
				show[i] = true
				used += gapWidth + pair.width
			}
		}
	}
	fcol := 0
	fy := y + box.Height - 1
	for i, pair := range pairs {
		if !show[i] {
			continue
		}
		if fcol != 0 {
			footer.WriteString(gap(spaceSM))
			fcol += spaceSM.cols()
		}
		key := pair.node.Fields[pair.key]
		label := pair.node.Fields[pair.label]
		k := sanitizeTerminalText(key.Text)
		l := gap(spaceSM) + sanitizeTerminalText(pair.labelText)
		keyStyle, labelStyle := m.reviewFieldStyle(base, key, false), m.reviewFieldStyle(base, label, false)
		if key.Action == protocol.TaskReviewSelectedCommand && (review.target.offer == 0 || !reviewSelectionVisible(m.taskReviewPaint, review.target, review.selected, nil)) {
			keyStyle, labelStyle = base.Foreground(m.palette().Muted()), base.Foreground(m.palette().Muted())
		}
		footer.WriteString(keyStyle.Render(k))
		m.addTaskReviewBorderHit(review.target, pair.node.Line, pair.key, key, x+fcol, fy, displayWidth(k), key.Text == "Y")
		fcol += displayWidth(k)
		footer.WriteString(labelStyle.Render(l))
		m.addTaskReviewBorderHit(review.target, pair.node.Line, pair.label, label, x+fcol, fy, displayWidth(l), key.Text == "Y")
		fcol += displayWidth(l)
	}
	return header.String(), footer.String()
}

func (m Model) addTaskReviewBorderHit(target taskReviewTarget, line uint32, index int, field generated.TaskReviewField, x, y, width int, bulk bool) {
	if m.taskReviewPaint == nil {
		return
	}
	before := len(m.taskReviewPaint.hits)
	m.addTaskReviewHit(target, line, index, field, x, y, width)
	if bulk && len(m.taskReviewPaint.hits) > before {
		m.taskReviewPaint.hits[before].bulk = true
	}
}

var taskReviewHitSeed = maphash.MakeSeed()

func reviewLayerCovers(layers []*lipgloss.Layer, x, y int) bool {
	for _, layer := range layers {
		if layer.GetZ() > 1 && (uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}).Contains(x, y) {
			return true
		}
	}
	return false
}

func (m Model) presentedTaskReviewHandler(layers []*lipgloss.Layer) (func(tea.MouseClickMsg) ([]byte, bool), uint64) {
	paint := m.taskReviewPaint
	if paint == nil || len(paint.panes) == 0 || m.pickerVisible() || m.whichKeyVisible() {
		return nil, 0
	}
	// Stamp exact value targets, even when only the decision offer changes.
	var stamp uint64
	for _, pane := range paint.panes {
		stamp ^= maphash.Comparable(taskReviewHitSeed, pane)
	}
	for _, hit := range paint.hits {
		stamp ^= maphash.Comparable(taskReviewHitSeed, hit)
	}
	return func(click tea.MouseClickMsg) ([]byte, bool) {
		if reviewLayerCovers(layers, click.X, click.Y) {
			return nil, false
		}
		for _, pane := range paint.panes {
			if !pane.box.Contains(click.X, click.Y) {
				continue
			}
			if click.Button != tea.MouseLeft {
				return nil, true
			}
			for _, hit := range paint.hits {
				if hit.box.Contains(click.X, click.Y) {
					target := hit.target
					selected := reviewSelectionVisible(paint, target, pane.selected, layers)
					if hit.action == protocol.TaskReviewSelectedCommand && (!selected || target.offer == 0) || hit.bulk && target.offer == 0 {
						return nil, true
					}
					if !selected && !hit.bulk {
						target.offer = 0
					}
					return protocol.EncodeTaskReviewField(target.window, target.generation, target.offer, hit.line, hit.field), true
				}
			}
			// Whitespace is still part of the pane, never a raw editor click
			// against the unpainted logical buffer rows below it.
			if pane.focusGeneration != 0 {
				return protocol.EncodeGUIFocusWindow(pane.target.window, pane.focusGeneration), true
			}
			return nil, true
		}
		return nil, false
	}, stamp
}

type presentedTaskReviewKey struct {
	target taskReviewTarget
	kind   byte
}

// The binding is reused until the exact displayed decision context changes.
type taskReviewKeyPresentation struct {
	current *taskReviewKeyBinding
}

type taskReviewKeyBinding struct {
	target       taskReviewTarget
	single, bulk bool
	binding      *tea.InputBinding
}

func (b *taskReviewKeyBinding) capture(key tea.KeyPressMsg) tea.Msg {
	cp, mods, ordinary := keyIdentity(key.Key())
	if !ordinary || mods != 0 {
		return key
	}
	var kind byte
	switch cp {
	case 'y':
		kind = protocol.TaskReviewKeep
	case 'n':
		kind = protocol.TaskReviewReject
	case 'Y':
		kind = protocol.TaskReviewKeepAll
	default:
		return key
	}
	if key.IsRepeat {
		return presentedTaskReviewKey{}
	}
	if kind == protocol.TaskReviewKeepAll && !b.bulk || kind != protocol.TaskReviewKeepAll && !b.single {
		return presentedTaskReviewKey{}
	}
	return presentedTaskReviewKey{b.target, kind}
}

func reviewSelectionVisible(paint *taskReviewPaint, target taskReviewTarget, selected uint32, layers []*lipgloss.Layer) bool {
	if paint == nil {
		return false
	}
	for _, hit := range paint.hits {
		if hit.target == target && hit.line == selected && !reviewLayerCovers(layers, hit.box.X, hit.box.Y) {
			return true
		}
	}
	return false
}

func (m Model) taskReviewKeyboard(layers []*lipgloss.Layer) *tea.InputBinding {
	component, _ := m.focusedComponent()
	owner, _ := m.committedFocusOwner()
	review, ok := m.taskReviews[uint16(owner.WindowID)]
	status, _ := m.statusBar()
	if !ok || component != "editor" || status.Mode != 0 || status.PendingKeys != "" || m.protocolError != "" || m.taskReviewPaint == nil || m.pickerVisible() || m.whichKeyVisible() || m.actMenu().Visible != 0 {
		m.taskReviewKeys.current = nil
		return nil
	}
	target := review.target
	// Keep/Reject require a visible current change. Bulk decisions instead
	// require the exact visible, uncovered Keep All control BEAM supplied.
	single := target.offer != 0 && reviewSelectionVisible(m.taskReviewPaint, target, review.selected, layers)
	bulk := false
	if target.offer != 0 {
		for _, hit := range m.taskReviewPaint.hits {
			if hit.target == target && hit.bulk && !reviewLayerCovers(layers, hit.box.X, hit.box.Y) {
				bulk = true
				break
			}
		}
	}
	if current := m.taskReviewKeys.current; current != nil && current.target == target && current.single == single && current.bulk == bulk {
		return current.binding
	}
	binding := &taskReviewKeyBinding{target: target, single: single, bulk: bulk}
	binding.binding = tea.NewInputBinding(binding.capture, nil)
	m.taskReviewKeys.current = binding
	return binding.binding
}
