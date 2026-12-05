package ui

import (
	"image/color"
	"strconv"
	"strings"

	"github.com/charmbracelet/x/ansi"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"

	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// The tasks drawer (`*minga-tasks*`) is a real split along the bottom of the window: the BEAM reserves its rows, so the
// editor above never sits under it. Its anatomy follows docs/design/anatomy.md "Drawer" and "List row": a rounded border
// that takes the focus colour only while the drawer has the keyboard, the buffer name and title with the state counts in
// the top border, the key hints in the bottom border, and one list row per task or subagent. Everything it says comes
// from the BEAM; the TUI only lays it out and turns clicks into tasks_drawer_action with the row's identity.

const (
	tasksDrawerViewList        = 0
	tasksDrawerViewDiff        = 1
	tasksDrawerRowFlagLast     = 0x01
	tasksDrawerRowFlagSelected = 0x02
	tasksDrawerCloseZone       = "tasks-drawer-close"
	tasksDrawerWitnessZone     = "tasks-drawer-visible-request"
	tasksStopWitnessZone       = "tasks-drawer-visible-stop"
	tasksDrawerLayerZ          = 2
)

func zoneIDTasksDrawerRow(id string) string { return "tasks-drawer-row:" + id }

func zoneIDTasksDrawerAction(id, key string) string { return "tasks-drawer-action:" + id + ":" + key }

func zoneIDTasksDrawerEmptyAction(index int) string {
	return "tasks-drawer-empty-action:" + strconv.Itoa(index)
}

func (m Model) tasksDrawer() (generated.GuiTasksDrawerFields, bool) {
	payload, ok := m.chrome[generated.OPGuiTasksDrawer]
	if !ok || payload.TasksDrawer.Visible == 0 {
		return generated.GuiTasksDrawerFields{}, false
	}
	return payload.TasksDrawer, true
}

// A key acquired by the terminal belongs to the drawer that was flushed when its bytes arrived, not to a later model.
type presentedTasksKey struct {
	key           tea.KeyPressMsg
	offer         uint64
	menu          bool
	targetVisible bool
}

type presentedTasksPaste struct {
	offer uint64
	text  string
}

type tasksKeyboardBinding struct {
	offer         uint64
	menu          bool
	targetVisible bool
	binding       *tea.InputBinding
}

// The event loop reuses the binding across paints with the same origin and offer.
type tasksKeyboardPresentation struct {
	current *tasksKeyboardBinding
}

func (b *tasksKeyboardBinding) capture(key tea.KeyPressMsg) tea.Msg {
	if key.Key().IsRepeat {
		if b.menu {
			return presentedTasksKey{key: key, offer: b.offer, menu: true}
		}
		return presentedTasksKey{key: key}
	}
	return presentedTasksKey{key: key, offer: b.offer, menu: b.menu, targetVisible: b.targetVisible}
}

func (b *tasksKeyboardBinding) capturePaste(paste tea.PasteMsg) tea.Msg {
	if b.menu {
		return presentedTasksPaste{offer: b.offer, text: paste.Content}
	}
	return presentedTasksPaste{}
}

func (m Model) tasksKeyboardForView(paintedMenu actMenuPresentation) *tasksKeyboardBinding {
	component, _ := m.focusedComponent()
	menu := m.actMenu()
	menuOwns := component == "act_menu" && menu.Visible == 1 && menu.BoundKeys == 1
	if m.protocolError != "" || (component != "tasks_drawer" && !menuOwns) {
		m.tasksKeyboard.current = nil
		return nil
	}
	var offer uint64
	var targetVisible bool
	if menuOwns {
		if paintedMenu.box.Height > 0 {
			offer = paintedMenu.offer
			targetVisible = paintedMenu.targetVisible
		}
	} else if drawer, visible := m.tasksDrawer(); visible && drawer.Focused != 0 && m.layout.drawer.Height > 0 {
		offer = drawer.KeyOffer
		if drawer.Prompt != "" {
			targetVisible = m.zones.Get(tasksStopWitnessZone) != nil
		} else {
			targetVisible = offer != 0 && m.zones.Get(tasksDrawerWitnessZone) != nil
		}
	}
	if current := m.tasksKeyboard.current; current != nil && current.offer == offer &&
		current.menu == menuOwns && current.targetVisible == targetVisible {
		return current
	}
	next := &tasksKeyboardBinding{offer: offer, menu: menuOwns, targetVisible: targetVisible}
	next.binding = tea.NewInputBinding(next.capture, next.capturePaste)
	m.tasksKeyboard.current = next
	return next
}

// tasksDrawerLayer paints the drawer in its reserved rows. Like the timeline it is persistent chrome, not a popup.
func (m Model) tasksDrawerLayer() *lipgloss.Layer {
	drawer, visible := m.tasksDrawer()
	rect := m.layout.drawer
	if !visible || rect.Width == 0 || rect.Height == 0 {
		return nil
	}
	content := m.zones.ScanInto(strings.Join(m.renderTasksDrawer(drawer, rect.Width, rect.Height), "\n"), rect.X, rect.Y)
	return lipgloss.NewLayer(content).X(rect.X).Y(rect.Y).Z(tasksDrawerLayerZ)
}

func (m Model) renderTasksDrawer(drawer generated.GuiTasksDrawerFields, width, height int) []string {
	if width <= 0 || height <= 0 {
		return nil
	}
	p := m.palette()
	frame := m.tasksDrawerFrame(drawer.Focused != 0)
	innerWidth := frame.contentWidth(width)
	innerHeight := frame.contentHeight(height)

	body := m.tasksDrawerBody(drawer, innerWidth, innerHeight)
	top := m.tasksDrawerTopBorder(drawer, width, p)
	bottom := m.tasksDrawerBottomBorder(drawer, width, p)
	middle := frame.renderSides(width, body)
	lines := append([]string{top}, middle...)
	return takeLines(append(lines, bottom), height)
}

// tasksDrawerBody is the list: one row per task or subagent, the needs-you row expanded with its request and answers.
func (m Model) tasksDrawerBody(drawer generated.GuiTasksDrawerFields, width, height int) []string {
	p := m.palette()
	surface := lipgloss.NewStyle().Background(p.PopupSurface()).Foreground(p.PopupText())
	bodyHeight := height
	prompt := ""
	if drawer.Prompt != "" && height > 0 {
		bodyHeight--
		promptWidth := max(width-listRowGlyphToTitle.cols(), 0)
		label := sanitizeTerminalText(drawer.Prompt)
		prompt = padTo(surface.Foreground(p.Role(generated.ColorRoleNeedsYou)).Bold(true).Render(gap(listRowGlyphToTitle)+clipText(label, promptWidth)), width, surface)
		if displayWidth(label) <= promptWidth {
			prompt = m.zones.Mark(tasksStopWitnessZone, prompt)
		}
	}
	var lines []string
	switch {
	case drawer.View != tasksDrawerViewList:
		lines = m.tasksDrawerViewLines(drawer, width, bodyHeight)
	case drawer.HasEmpty != 0:
		lines = m.tasksDrawerEmptyLines(drawer.Empty, width)
	default:
		lines = m.tasksDrawerListLines(drawer, width, bodyHeight)
	}
	lines = takeLines(lines, bodyHeight)
	blank := surface.Render(strings.Repeat(" ", max(width, 0)))
	for len(lines) < bodyHeight {
		lines = append(lines, blank)
	}
	if prompt != "" {
		lines = append(lines, prompt)
	}
	return lines
}

// tasksDrawerEmptyLines draws the empty state (docs/design/anatomy.md, "Empty state"): what happened, why, and the next
// steps with the selected one barred. Each step is a click zone that runs its command.
func (m Model) tasksDrawerEmptyLines(empty generated.EmptyList, width int) []string {
	colors := m.tasksDrawerEmptyColors()
	lines := emptyListHeader(empty, width, colors, m.palette())
	for index, row := range emptyListActions(empty, width, colors) {
		lines = append(lines, m.zones.Mark(zoneIDTasksDrawerEmptyAction(index), row))
	}
	return lines
}

// tasksDrawerEmptyColors are the drawer's own colour roles, so its empty state reads as part of the drawer.
func (m Model) tasksDrawerEmptyColors() emptyListColors {
	p := m.palette()
	return emptyListColors{
		surface:       p.PopupSurface(),
		text:          p.PopupText(),
		muted:         p.PopupMutedText(),
		accent:        p.Accent(),
		selection:     p.tasksSelection(true),
		selectionText: p.PopupText(),
	}
}

// tasksDrawerListLines draws the rows, starting low enough that the selected row and its expanded lines are on screen,
// so a key never acts on a task the user cannot see.
func (m Model) tasksDrawerListLines(drawer generated.GuiTasksDrawerFields, width, height int) []string {
	columns := tasksDrawerColumnsForRows(drawer.Rows, width)
	var lines []string
	selectedStart, selectedEnd := -1, -1
	for _, row := range drawer.Rows {
		rowLines := m.tasksDrawerRowLines(row, width, drawer.Focused != 0, columns)
		if row.Flags&tasksDrawerRowFlagSelected != 0 {
			selectedStart, selectedEnd = len(lines), len(lines)+len(rowLines)
		}
		lines = append(lines, rowLines...)
	}
	if selectedEnd > height && height > 0 {
		start := min(selectedEnd-height, selectedStart)
		lines = lines[start:]
	}
	return lines
}

// tasksDrawerViewLines draws one task's request diff or output: its title, then its lines from the BEAM's scroll offset,
// a diff's added and removed lines in their colours.
func (m Model) tasksDrawerViewLines(drawer generated.GuiTasksDrawerFields, width, height int) []string {
	p := m.palette()
	base := lipgloss.NewStyle().Background(p.PopupSurface()).Foreground(p.PopupText())
	inset := base.Render(gap(listRowGlyphToTitle))
	budget := max(width-listRowGlyphToTitle.cols()-listRowTrailingInset.cols(), 1)
	label := []string{sanitizeTerminalText(drawer.ViewTitle)}
	if drawer.View == tasksDrawerViewDiff && drawer.ViewTitle != "" {
		label = requestLabelLines(drawer.ViewTitle, budget)
	}
	lines := make([]string, 0, min(len(label), height))
	complete := len(label) <= height
	for index, part := range takeLines(label, height) {
		complete = complete && displayWidth(part) <= budget
		title := padTo(inset+base.Bold(true).Render(clipWithEllipsis(part, budget)), width, base)
		if drawer.View == tasksDrawerViewDiff && complete && index == len(label)-1 && part != "" {
			title = m.zones.Mark(tasksDrawerWitnessZone, title)
		}
		lines = append(lines, title)
	}
	start := min(int(drawer.ViewOffset), len(drawer.ViewLines))
	for _, line := range drawer.ViewLines[start:] {
		if len(lines) >= height {
			break
		}
		text := sanitizeTerminalText(line.Text)
		style := base
		if drawer.View == tasksDrawerViewDiff {
			switch {
			case strings.HasPrefix(text, "+"):
				style = base.Foreground(p.GitAdded())
			case strings.HasPrefix(text, "-"):
				style = base.Foreground(p.GitDeleted())
			case strings.HasPrefix(text, "@@"):
				style = base.Foreground(p.Muted())
			}
		}
		lines = append(lines, padTo(inset+style.Render(clipText(text, budget)), width, base))
	}
	return lines
}

// Reserve the shared trailing columns before fitting a goal. The largest state
// description that fits beside an identifiable goal determines the state
// column, including on indented child rows.
type tasksDrawerColumns struct {
	stateStart, stateWidth, actionWidth, ageWidth int
}

func tasksDrawerColumnsForRows(rows []generated.TasksDrawerRow, width int) tasksDrawerColumns {
	var columns tasksDrawerColumns
	leadWidth := 0
	for _, row := range rows {
		leadWidth = max(leadWidth, displayWidth(tasksDrawerIndent(row))+2*listRowGlyphToTitle.cols()+2)
		columns.stateWidth = max(columns.stateWidth, displayWidth(sanitizeTerminalText(row.Words)))
		columns.ageWidth = max(columns.ageWidth, displayWidth(sanitizeTerminalText(row.Age)))
		if tasksDrawerHasInlineAction(row) {
			action := row.Actions[0]
			columns.actionWidth = max(columns.actionWidth, displayWidth(sanitizeTerminalText(action.Key))+drawerKeyToHint.cols()+displayWidth(sanitizeTerminalText(action.Label)))
		}
	}
	metaGap := listRowTitleToMeta.cols()
	trailing := columns.ageWidth + listRowTrailingInset.cols()
	if columns.ageWidth > 0 {
		trailing += metaGap
	}
	if columns.actionWidth > 0 {
		trailing += columns.actionWidth + metaGap
	}
	room := max(width-leadWidth-metaGap-trailing, 0)
	columns.stateWidth = min(columns.stateWidth, max(room-room/3, 1))
	columns.stateStart = max(width-trailing-columns.stateWidth, leadWidth+metaGap)
	return columns
}

func tasksDrawerHasInlineAction(row generated.TasksDrawerRow) bool {
	return len(row.Actions) > 0 && !(row.Flags&tasksDrawerRowFlagSelected != 0 && len(row.Detail) > 0)
}

func tasksDrawerIndent(row generated.TasksDrawerRow) string {
	if row.Depth == 0 {
		return ""
	}
	branch := "├─"
	if row.Flags&tasksDrawerRowFlagLast != 0 {
		branch = "└─"
	}
	return gap(listRowGlyphToTitle) + branch
}

func (p palette) tasksSelection(focused bool) color.Color {
	// Use a restrained tint of the popup selection role. It keeps the popup
	// foreground readable without competing with the state-coloured edge.
	amount := 0.2
	if focused {
		amount = 0.45
	}
	return p.blendSlots(themePopupBG, themePopupSelBG, amount)
}

func (m Model) tasksDrawerRowLines(row generated.TasksDrawerRow, width int, focused bool, columns tasksDrawerColumns) []string {
	p := m.palette()
	selected := row.Flags&tasksDrawerRowFlagSelected != 0
	background := p.PopupSurface()
	if selected {
		background = p.tasksSelection(focused)
	}
	base := lipgloss.NewStyle().Background(background)
	text := base.Foreground(p.PopupText())
	muted := base.Foreground(p.PopupMutedText())
	stateColor := p.PopupMutedText()
	glyph := " "
	if state, ok := generated.SpineStateFromWire(row.State); ok {
		stateColor = p.Role(state.Token().Role)
		glyph = state.Token().Glyph
	}
	glyphStyle := base.Foreground(stateColor)
	stateStyle := glyphStyle
	if selected {
		muted, stateStyle = text, text
	}

	// The selection edge is drawn in the row's state role, like its glyph (anatomy: List row, selection edge).
	edge := base.Render(" ")
	if selected {
		edge = glyphStyle.Render("▌")
	}
	lead := edge + muted.Render(tasksDrawerIndent(row)) + base.Render(gap(listRowGlyphToTitle)) + glyphStyle.Render(glyph) + base.Render(gap(listRowGlyphToTitle))
	titleBudget := max(columns.stateStart-lipgloss.Width(lead)-listRowTitleToMeta.cols(), 0)
	title := text.Bold(selected).Render(clipWithEllipsis(sanitizeTerminalText(row.Title), titleBudget))
	left := padTo(lead+title, columns.stateStart, base)
	words := stateStyle.Render(clipWithEllipsis(sanitizeTerminalText(row.Words), columns.stateWidth))
	left += padTo(words, columns.stateWidth, base)
	if columns.actionWidth > 0 {
		action := ""
		if tasksDrawerHasInlineAction(row) {
			action, _ = m.tasksDrawerActions(row, row.Actions[:1], base, columns.actionWidth)
		}
		left += base.Render(gap(listRowTitleToMeta)) + padTo(action, columns.actionWidth, base)
	}
	if columns.ageWidth > 0 {
		age := muted.Render(sanitizeTerminalText(row.Age))
		left += base.Render(gap(listRowTitleToMeta)+strings.Repeat(" ", max(columns.ageWidth-lipgloss.Width(age), 0))) + age
	}
	first := m.zones.Mark(zoneIDTasksDrawerRow(row.ID), padTo(left, width, base))
	lines := []string{first}
	if !selected || len(row.Detail) == 0 {
		return lines
	}
	// The expanded needs-you row: the request on its own line, then its answers, aligned to the title.
	// The expanded row's lines carry the same selection edge as its first line.
	detailLead := edge + base.Render(strings.Repeat(" ", max(lipgloss.Width(lead)-lipgloss.Width(edge), 0)))
	detailBudget := max(width-lipgloss.Width(detailLead)-listRowTrailingInset.cols(), 1)
	for index, line := range row.Detail {
		label := []string{sanitizeTerminalText(line.Text)}
		approval := index == 0 && row.ApprovalOffer != 0 && line.Text != ""
		if approval {
			label = requestLabelLines(line.Text, detailBudget)
		}
		for partIndex, part := range label {
			approval = approval && displayWidth(part) <= detailBudget
			content := padTo(detailLead+text.Render(clipWithEllipsis(part, detailBudget)), width, base)
			if approval && partIndex == len(label)-1 {
				content = m.zones.Mark(tasksDrawerWitnessZone, content)
			}
			lines = append(lines, content)
		}
	}
	// Answers that do not fit on one line wrap onto the next, so every answer stays visible and clickable.
	for actions := row.Actions; len(actions) > 0; {
		answers, kept := m.tasksDrawerActions(row, actions, base, detailBudget)
		lines = append(lines, padTo(detailLead+answers, width, base))
		actions = actions[kept:]
	}
	return lines
}

// tasksDrawerActions draws `key Label` pairs, each its own click target that names the row and the key.
// Within `budget` columns (0 for no limit) it keeps whole hints, always at least one, and returns how
// many it kept so the caller can draw the rest on another line.
func (m Model) tasksDrawerActions(row generated.TasksDrawerRow, actions []generated.TasksDrawerHint, base lipgloss.Style, budget int) (string, int) {
	p := m.palette()
	keyColor, labelColor := p.Accent(), p.PopupText()
	if row.Flags&tasksDrawerRowFlagSelected != 0 {
		keyColor = labelColor
	}
	key := base.Foreground(keyColor).Bold(true)
	label := base.Foreground(labelColor)
	parts := make([]string, 0, len(actions))
	used := 0
	for _, action := range actions {
		hint := key.Render(sanitizeTerminalText(action.Key)) + base.Render(gap(drawerKeyToHint)) + label.Render(sanitizeTerminalText(action.Label))
		need := lipgloss.Width(hint)
		if len(parts) > 0 {
			need += drawerHintToHint.cols()
		}
		if budget > 0 && len(parts) > 0 && used+need > budget {
			break
		}
		used += need
		parts = append(parts, m.zones.Mark(zoneIDTasksDrawerAction(row.ID, action.Key), hint))
	}
	return strings.Join(parts, base.Render(gap(drawerHintToHint))), len(parts)
}

// clipWithEllipsis cuts text to width cells, ending in "…" when it was cut, so a reader sees that text is missing.
func clipWithEllipsis(value string, width int) string {
	if width <= 0 {
		return ""
	}
	if displayWidth(value) <= width {
		return value
	}
	return ansi.TruncateWc(value, width, "…")
}

// tasksDrawerTopBorder carries the buffer name, the title and any hidden drawer's note on the left and the state counts on
// the right, inside the rounded border's top edge.
func (m Model) tasksDrawerTopBorder(drawer generated.GuiTasksDrawerFields, width int, p palette) string {
	border := m.tasksDrawerBorderStyle(drawer.Focused != 0)
	edge := lipgloss.RoundedBorder()
	muted := lipgloss.NewStyle().Foreground(p.PopupMutedText()).Background(p.PopupSurface())
	title := drawerTitleText.style(p).Foreground(p.PopupText()).Background(p.PopupSurface())
	left := muted.Render(" "+sanitizeTerminalText(drawer.Name)) + muted.Render(gap(drawerTitleToCounts)) + title.Render(sanitizeTerminalText(drawer.Title)+" ")
	if drawer.Note != "" {
		left += muted.Render(gap(drawerTitleToCounts) + sanitizeTerminalText(drawer.Note) + " ")
	}
	counts := make([]string, 0, len(drawer.Counts))
	for _, count := range drawer.Counts {
		state, ok := generated.SpineStateFromWire(count.State)
		if !ok {
			continue
		}
		style := lipgloss.NewStyle().Foreground(p.Role(state.Token().Role)).Background(p.PopupSurface())
		counts = append(counts, style.Render(state.Token().Glyph+gap(spaceXS)+strconv.Itoa(int(count.Count))))
	}
	right := ""
	if len(counts) > 0 {
		// A glyph sits next to its number; count groups sit apart like hints, so each pair reads as one.
		right = muted.Render(" ") + strings.Join(counts, muted.Render(gap(drawerHintToHint))) + muted.Render(" ")
	}
	inner := max(width-2, 0)
	left = clipText(left, max(inner-lipgloss.Width(right), 0))
	fill := border.Render(strings.Repeat(edge.Top, max(inner-lipgloss.Width(left)-lipgloss.Width(right), 0)))
	return border.Render(edge.TopLeft) + left + fill + right + border.Render(edge.TopRight)
}

// tasksDrawerBottomBorder carries the key hints while the drawer has the keyboard, and a click target to close it.
func (m Model) tasksDrawerBottomBorder(drawer generated.GuiTasksDrawerFields, width int, p palette) string {
	border := m.tasksDrawerBorderStyle(drawer.Focused != 0)
	edge := lipgloss.RoundedBorder()
	key := lipgloss.NewStyle().Foreground(p.Accent()).Background(p.PopupSurface())
	label := drawerHintText.style(p).Foreground(p.PopupText()).Background(p.PopupSurface())
	parts := make([]string, 0, len(drawer.Hints))
	for _, hint := range drawer.Hints {
		part := key.Render(sanitizeTerminalText(hint.Key)) + label.Render(gap(drawerKeyToHint)+sanitizeTerminalText(hint.Label))
		if hint.Key == "q" {
			part = m.zones.Mark(tasksDrawerCloseZone, part)
		}
		parts = append(parts, part)
	}
	hints := ""
	if len(parts) > 0 {
		hints = label.Render(" ") + strings.Join(parts, label.Render(gap(drawerHintToHint))) + label.Render(" ")
	}
	inner := max(width-2, 0)
	hints = clipText(hints, inner)
	fill := border.Render(strings.Repeat(edge.Bottom, max(inner-lipgloss.Width(hints), 0)))
	return border.Render(edge.BottomLeft) + hints + fill + border.Render(edge.BottomRight)
}

func (m Model) tasksDrawerBorderStyle(focused bool) lipgloss.Style {
	p := m.palette()
	color := p.PopupBorder()
	if focused {
		color = p.Accent()
	}
	return lipgloss.NewStyle().Foreground(color).Background(p.PopupSurface())
}

// tasksDrawerFrame is the drawer's border and body inset; its content budget follows them.
func (m Model) tasksDrawerFrame(focused bool) tasksDrawerBox {
	return tasksDrawerBox{border: m.tasksDrawerBorderStyle(focused), surface: lipgloss.NewStyle().Background(m.palette().PopupSurface())}
}

type tasksDrawerBox struct {
	border  lipgloss.Style
	surface lipgloss.Style
}

func (b tasksDrawerBox) contentWidth(outer int) int { return max(outer-2, 0) }

func (b tasksDrawerBox) contentHeight(outer int) int { return max(outer-2, 0) }

func (b tasksDrawerBox) renderSides(outer int, body []string) []string {
	edge := lipgloss.RoundedBorder()
	lines := make([]string, 0, len(body))
	for _, line := range body {
		lines = append(lines, b.border.Render(edge.Left)+padTo(line, b.contentWidth(outer), b.surface)+b.border.Render(edge.Right))
	}
	return lines
}

// The terminal renderer may lag the committed model. Resolve clicks using the
// cells and request offers of the View it actually flushed.
func (m Model) presentedTasksHandler(layers []*lipgloss.Layer) (func(tea.MouseClickMsg), uint64) {
	drawer, visible := m.tasksDrawer()
	rect := m.layout.drawer
	if !visible || rect.Width == 0 || rect.Height == 0 {
		return nil, 0
	}

	type target struct {
		box               uiRect
		row, key, command string
		offer             uint64
		targetVisible     bool
	}
	var hits []target
	var stamp uint64
	add := func(zoneID string, hit target) {
		if zone := m.zones.Get(zoneID); zone != nil {
			hit.box = actMenuZoneRect(zone)
			hits = append(hits, hit)
			stamp = stamp*31 + hit.offer*2 + uint64(boolCell(hit.targetVisible))
		}
	}
	add(tasksDrawerCloseZone, target{key: "q"})
	if drawer.View == tasksDrawerViewList {
		for _, row := range drawer.Rows {
			targetVisible := row.ApprovalOffer != 0 && drawer.Prompt == "" && m.zones.Get(tasksDrawerWitnessZone) != nil
			for _, action := range row.Actions {
				add(zoneIDTasksDrawerAction(row.ID, action.Key), target{row: row.ID, key: action.Key, offer: row.ApprovalOffer, targetVisible: targetVisible})
			}
			add(zoneIDTasksDrawerRow(row.ID), target{row: row.ID, key: "select"})
		}
		if drawer.HasEmpty != 0 {
			for index, action := range drawer.Empty.Actions {
				add(zoneIDTasksDrawerEmptyAction(index), target{command: action.ID})
			}
		}
	}
	claim := m.presentedClick
	return func(click tea.MouseClickMsg) {
		if !rect.Contains(click.X, click.Y) {
			return
		}
		for _, layer := range layers {
			box := uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}
			if layer.GetZ() > tasksDrawerLayerZ && box.Contains(click.X, click.Y) {
				return
			}
		}
		claim.claimed = true
		for _, hit := range hits {
			if hit.box.Contains(click.X, click.Y) {
				if hit.command != "" {
					claim.packet = protocol.EncodeGUIExecuteCommand(hit.command)
				} else {
					claim.packet = protocol.EncodeGUITasksDrawerAction(hit.row, hit.key, hit.offer, hit.targetVisible)
				}
				return
			}
		}
		claim.packet = protocol.EncodeGUITasksDrawerAction("", "focus", 0, false)
	}, stamp
}

func (m Model) appendTasksActMenuHits(hits []actMenuChromeHit) []actMenuChromeHit {
	drawer, ok := m.tasksDrawer()
	if !ok || m.layout.drawer.Height == 0 || drawer.View != tasksDrawerViewList {
		return hits
	}
	for _, row := range drawer.Rows {
		state, ok := generated.SpineStateFromWire(row.State)
		if row.ID == "" || !ok || state != generated.StateNeedsYou {
			continue
		}
		if zone := m.zones.Get(zoneIDTasksDrawerRow(row.ID)); zone != nil {
			hits = append(hits, actMenuChromeHit{box: actMenuZoneRect(zone), kind: actMenuTargetTask, key: row.ID, offer: row.ApprovalOffer})
		}
		for _, action := range row.Actions {
			if zone := m.zones.Get(zoneIDTasksDrawerAction(row.ID, action.Key)); zone != nil {
				hits = append(hits, actMenuChromeHit{box: actMenuZoneRect(zone), kind: actMenuTargetTask, key: row.ID, offer: row.ApprovalOffer})
			}
		}
	}
	return hits
}

// A hard wrap preserves every character, including within a path or shell argument.
func requestLabelLines(label string, width int) []string {
	if sanitizeTerminalText(label) != label {
		label = strconv.QuoteToGraphic(label)
	}
	return strings.Split(ansi.Hardwrap(label, width, true), "\n")
}

func padTo(line string, width int, style lipgloss.Style) string {
	return fit(line+style.Render(strings.Repeat(" ", max(width-lipgloss.Width(line), 0))), width)
}

// clipText cuts text to width cells without padding it, so the caller's own styled fill follows.
func clipText(value string, width int) string {
	if width <= 0 {
		return ""
	}
	if displayWidth(value) <= width {
		return value
	}
	return ansi.TruncateWc(value, width, "")
}
