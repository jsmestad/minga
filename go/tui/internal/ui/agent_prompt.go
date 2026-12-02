package ui

import (
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/jsmestad/minga/go/tui/internal/protocol"
)

// agentComposerPlacement is the one physical transform used for drawing, pointer input, fit observations and the terminal insertion cursor.
type agentComposerPlacement struct {
	row, col, width, rows                       int
	maxRows, height, border, prefix, innerWidth int
	controlsRow                                 int
}

func agentPanelHeaderRows(limit int) int {
	if limit <= 2 {
		return 0
	}
	return 1
}

func agentComposerAllocation(chat protocol.AgentChat, width, budget int) agentComposerPlacement {
	p := agentComposerPlacement{}
	if chat.Lifecycle != protocol.AgentChatConversation {
		if chat.PromptVisibleRows == 0 {
			return p
		}
		budget--
	}
	if budget <= 0 {
		return p
	}
	p.border = 0
	if budget >= 4 && width >= 4 {
		p.border = 1
	}
	p.innerWidth = max(width-2*p.border, 1)
	if p.innerWidth >= 24 {
		p.prefix = lipgloss.Width(" ❯ " + agentPromptModeName(chat.PromptVimMode) + gap(spaceXL))
	} else if p.innerWidth >= 4 {
		p.prefix = 1
	}
	padding := 0
	if p.innerWidth-p.prefix >= 2 {
		padding = 1
	}
	p.width = max(p.innerWidth-p.prefix-padding, 1)
	p.maxRows = max(budget-2*p.border-1, 0)
	p.rows = min(max(int(chat.PromptVisibleRows), 1), p.maxRows)
	p.height = p.rows + 2*p.border + 1
	p.row, p.col = p.border, p.border+p.prefix
	p.controlsRow = p.border + p.rows
	return p
}

func (m Model) agentPromptPlacement() (agentComposerPlacement, bool) {
	chat, ok := m.agentChat()
	body := m.parentAgentBody()
	if !ok || !chat.Visible || body.Height <= 0 || body.Width <= 0 {
		return agentComposerPlacement{}, false
	}
	limit := body.Height
	width := agentMainWidth(chat, max(body.Width-2, 1), limit)
	p := agentComposerAllocation(chat, width, m.agentComposerBudget(chat, limit-agentPanelHeaderRows(limit)))
	if p.height == 0 {
		return p, false
	}
	// The main column bottom-aligns its complete composer after allocating the transcript.
	// The outer chat body contributes a one-cell left inset.
	p.row += body.Y + limit - p.height
	p.controlsRow += body.Y + limit - p.height
	p.col += body.X
	if body.Width > 1 {
		p.col++
	}
	return p, true
}

func (m Model) renderAgentComposerWithLimit(chat protocol.AgentChat, width, budget int) []string {
	placement := agentComposerAllocation(chat, width, budget)
	if placement.height == 0 {
		return nil
	}
	p := m.palette()
	// Everything inside the frame is the editor background, the colour the terminal shows behind the prompt's text.
	// Only the border changes with the mode.
	bg := m.editorBackground()
	border := lipgloss.NewStyle().Foreground(p.AgentInputBorder()).Background(bg)
	base := lipgloss.NewStyle().Background(bg).Width(max(width, 1))
	lines := make([]string, 0, placement.height)
	if placement.border != 0 {
		title := " " + agentComposerTitle(chat) + " "
		if chat.QuestionOffer != 0 {
			title = " Question: " + strings.Join(strings.Fields(chat.QuestionPrompt), " ") + " "
		}
		rounded := lipgloss.RoundedBorder()
		title = fit(title, max(width-lipgloss.Width(rounded.TopLeft+rounded.TopRight), 0))
		lines = append(lines, base.Render(border.Render(rounded.TopLeft+title+strings.Repeat(rounded.Top, max(width-lipgloss.Width(rounded.TopLeft+title+rounded.TopRight), 0))+rounded.TopRight)))
	}
	window, committed := m.windows[protocol.AgentPromptWindowID]
	start := m.presentationSourceStart(window, placement.rows)
	var painted presentedRows
	if committed {
		painted = m.windowVisibleRows(window, start, placement.rows)
	}
	for index := range placement.rows {
		prefix := strings.Repeat(" ", placement.prefix)
		if index == 0 && placement.prefix > 1 {
			prefix = lipgloss.NewStyle().Bold(true).Foreground(p.Accent()).Background(bg).Render(" ❯ " + agentPromptModeName(chat.PromptVimMode) + gap(spaceXL))
		}
		text := ""
		if committed {
			if row, ok := painted.row(index); ok {
				text = m.renderRowAt(window, row, painted.index(index), index, placement.width, false, 0, nil, "")
				if index == 0 && row.Text == "" && chat.Prompt == "" {
					text = lipgloss.NewStyle().Foreground(p.AgentInputPlaceholder()).Background(bg).Italic(true).Render(fit("Ask Minga to edit, explain, search, or run tools", placement.width))
				}
			}
		}
		inner := lipgloss.NewStyle().Background(bg).Width(placement.innerWidth).Render(fitStyled(prefix+text, placement.innerWidth))
		if placement.border != 0 {
			inner = border.Render("│") + inner + border.Render("│")
		}
		lines = append(lines, base.Render(fitStyled(inner, width)))
	}
	controlsWidth := agentControlsWidth(chat, placement.innerWidth)
	_, question, attachments := agentComposerControls(chat, controlsWidth)
	controls := agentTurnControls(chat, controlsWidth)
	var labels [4]string
	for i, control := range controls {
		labels[i] = control.label
		if !control.enabled {
			labels[i] = lipgloss.NewStyle().Foreground(p.Muted()).Background(bg).Render(control.label)
		}
	}
	label := strings.Join(labels[:], agentTurnControlSeparator(controlsWidth))
	for _, part := range []string{question, attachments} {
		if part != "" {
			label += " · " + part
		}
	}
	if placement.innerWidth >= 48 {
		// Hints are whole or absent, and they are lost from the end: the BEAM sends the most important first.
		for _, hint := range agentComposerKeyHints(chat) {
			if lipgloss.Width(label)+lipgloss.Width(hint) > placement.innerWidth {
				break
			}
			label += hint
		}
	}
	inner := lipgloss.NewStyle().Foreground(p.Accent()).Background(bg).Width(placement.innerWidth).Render(fitStyled(label, placement.innerWidth))
	if placement.border != 0 {
		inner = border.Render("│") + inner + border.Render("│")
	}
	lines = append(lines, base.Render(fitStyled(inner, width)))
	if placement.border != 0 {
		lines = append(lines, base.Render(border.Render("╰"+strings.Repeat("─", max(width-2, 0))+"╯")))
	}
	return lines
}

// agentComposerKeyHints returns the composer's key hints, most important first; each is shown while it fits.
// The BEAM authors the hints for the composer's mode and the turn's state, so the TUI and the GUI say the same
// keys. During a failed start the remedy's key comes first.
func agentComposerKeyHints(chat protocol.AgentChat) []string {
	hints := make([]string, 0, len(chat.ComposerHints)+1)
	if chat.Lifecycle == protocol.AgentChatFailed && chat.LifecycleRemedy.Kind != protocol.AgentStartRemedyNone {
		hints = append(hints, " · "+chat.LifecycleRemedy.KeyHint+" "+strings.ToLower(chat.LifecycleRemedy.Label))
	}
	for _, hint := range chat.ComposerHints {
		hints = append(hints, " · "+hint.Keys+" "+hint.Action)
	}
	return hints
}

// agentControlsWidth is the width the composer's controls lay themselves out in.
// The first key hint is the one the BEAM ranks highest (the stop key while Minga works), so the controls leave
// room for it: in a narrow composer their words shorten, as they do in a narrower one, before that hint is lost.
// The drawn row and the mouse zones both use this width, so a click lands on the control it shows.
func agentControlsWidth(chat protocol.AgentChat, width int) int {
	hints := agentComposerKeyHints(chat)
	if width < agentFullTurnLabelsWidth || len(hints) == 0 {
		return width
	}
	return max(width-lipgloss.Width(hints[0]), 1)
}

func agentComposerControls(chat protocol.AgentChat, width int) (control, question, attachments string) {
	controls := agentTurnControls(chat, width)
	control = strings.Join([]string{controls[0].label, controls[1].label, controls[2].label, controls[3].label}, agentTurnControlSeparator(width))
	used := lipgloss.Width(control)
	if chat.QuestionOffer != 0 {
		remaining := width - used
		// Reserve the smallest visible attachment action whenever both can fit.
		attachmentWidth := 3 + len(shortAgentAttachmentLabel(chat.DraftAttachmentCount))
		if remaining >= attachmentWidth+4 {
			remaining -= attachmentWidth
		}
		switch {
		case remaining >= 3+len("Answer question"):
			question = "Answer question"
		case remaining >= 3+len("Question"):
			question = "Question"
		case remaining >= 4:
			question = "?"
		}
		if question != "" {
			used += lipgloss.Width(" · ") + len(question)
		}
	}
	attachments = agentComposerAttachmentLabel(width, used, chat.DraftAttachmentCount)
	return control, question, attachments
}

func agentComposerAttachmentLabel(width, actionWidth int, count byte) string {
	full := "Attachments"
	if count > 0 {
		full += " (" + strconv.Itoa(int(count)) + ")"
	}
	available := width - actionWidth - 3
	if available >= len(full) {
		return full
	}
	short := shortAgentAttachmentLabel(count)
	if available >= len(short) {
		return short
	}
	return ""
}

func shortAgentAttachmentLabel(count byte) string {
	if count == 0 {
		return "A"
	}
	return "+" + strconv.Itoa(int(count))
}

const agentFullTurnLabelsWidth = 48

type agentTurnControl struct {
	label   string
	enabled bool
}

func agentTurnControlSeparator(width int) string {
	if width >= agentFullTurnLabelsWidth {
		return " · "
	}
	if width >= 7 {
		return " "
	}
	return ""
}

func agentTurnControls(chat protocol.AgentChat, width int) [4]agentTurnControl {
	active := agentHasActiveTurn(chat.Status)
	labels := [4]string{"Send", "Steer", "Queue Next", "Stop"}
	switch {
	case width == 1 && active:
		labels = [4]string{"", "", "", "■"}
	case width == 1:
		labels = [4]string{"↑", "", "", ""}
	case width < 4:
		labels = [4]string{"↑", "", "", "■"}
	case width < agentFullTurnLabelsWidth:
		labels = [4]string{"↑", "↪", "+", "■"}
	}
	continuable := !active && chat.ContinueTarget.SessionID != "" && chat.Lifecycle == protocol.AgentChatConversation
	if continuable {
		labels[0] = "▶"
		if width >= agentFullTurnLabelsWidth {
			labels[0] = "Continue"
		}
	}
	draft := chat.PromptPresentation != 0 && chat.Prompt != ""
	queue := active && draft && chat.QueueTarget.Sequence != 0
	// Send waits for a live conversation: while the session starts, the draft
	// is kept and the starting notice explains why Send is unavailable.
	sendable := draft && !active && chat.Lifecycle == protocol.AgentChatConversation
	return [4]agentTurnControl{
		{labels[0], continuable || sendable},
		{labels[1], queue},
		{labels[2], queue},
		{labels[3], active && chat.StopTarget.SessionID != ""},
	}
}

func (m *Model) reportAgentPromptFit() {
	p, ok := m.agentPromptPlacement()
	generation := m.textPresentations[protocol.AgentPromptWindowID]
	if !ok || p.maxRows <= 0 || generation == 0 {
		m.agent.lastPromptFit = protocol.AgentPromptFit{}
		return
	}
	if _, ok := m.windows[protocol.AgentPromptWindowID]; !ok {
		return
	}
	fit := protocol.AgentPromptFit{WindowID: protocol.AgentPromptWindowID, Generation: generation, Columns: uint16(min(p.width, 65535)), MaxRows: uint16(min(p.maxRows, 65535))}
	if fit != m.agent.lastPromptFit && m.send(protocol.EncodeGUIAgentPromptFit(fit)) {
		m.agent.lastPromptFit = fit
	}
}

func (m Model) agentPromptCursor() *tea.Cursor {
	p, ok := m.agentPromptPlacement()
	window, exists := m.windows[protocol.AgentPromptWindowID]
	if !ok || !exists || !window.CursorVisible || int(window.CursorRow) >= p.rows || int(window.CursorCol) > p.width {
		return nil
	}
	x := m.layout.body.X + p.col + int(window.CursorCol)
	y := m.layout.body.Y + p.row + int(window.CursorRow)
	if x >= int(m.width) || y >= int(m.height) {
		return nil
	}
	cursor := tea.NewCursor(x, y)
	switch window.CursorShape {
	case 1:
		cursor.Shape = tea.CursorBar
	case 2:
		cursor.Shape = tea.CursorUnderline
	default:
		cursor.Shape = tea.CursorBlock
	}
	return cursor
}

func (m *Model) sendAgentPromptScroll(msg tea.MouseMsg, delta int) bool {
	p, ok := m.agentPromptPlacement()
	mouse := msg.Mouse()
	x, y := m.layout.body.Translate(mouse.X, mouse.Y)
	if !ok || x < p.col || x >= p.col+p.width || y < p.row || y >= p.row+p.rows {
		return false
	}
	generation := m.textPresentations[protocol.AgentPromptWindowID]
	if generation != 0 && delta != 0 && (mouse.Button == tea.MouseWheelDown || mouse.Button == tea.MouseWheelUp) {
		m.send(protocol.EncodeGUIAgentPromptScroll(protocol.AgentPromptScroll{WindowID: protocol.AgentPromptWindowID, Generation: generation, DeltaRows: int32(clampInt(delta, -2147483648, 2147483647))}))
	}
	// No horizontal scrolling or frontend-local draft/caret mutation.
	return true
}

func (m Model) presentedComposerHandler() func(tea.MouseClickMsg) {
	chat, _ := m.agentChat()
	p, ok := m.agentPromptPlacement()
	if !ok {
		return nil
	}
	start, y := m.layout.body.X+p.col-p.prefix, m.layout.body.Y+p.controlsRow
	controlsWidth := agentControlsWidth(chat, p.innerWidth)
	controls := agentTurnControls(chat, controlsWidth)
	var startCells, endCells [4]int
	separator := lipgloss.Width(agentTurnControlSeparator(controlsWidth))
	width := 0
	for i, control := range controls {
		startCells[i] = width
		endCells[i] = width + lipgloss.Width(control.label)
		width = endCells[i] + separator
	}
	width = min(endCells[3], p.innerWidth)
	var cells uint64
	for cell := range width {
		x := start + cell
		if m.layout.body.Contains(x, y) && !m.editorTextOccluded(x, y) {
			cells |= 1 << cell
		}
	}
	if cells == 0 {
		return nil
	}
	generation, offer := chat.PromptPresentation, chat.DraftAttachmentOffer
	stopTarget, queueTarget := chat.StopTarget, chat.QueueTarget
	continueTarget := chat.ContinueTarget
	claim := m.presentedClick
	return func(click tea.MouseClickMsg) {
		if click.Y == y {
			cell := click.X - start
			if cell >= 0 && cell < width && cells&(1<<cell) != 0 {
				claim.claimed = true
				for i, control := range controls {
					if !control.enabled || cell < startCells[i] || cell >= endCells[i] {
						continue
					}
					switch i {
					case 0:
						if continueTarget.SessionID != "" {
							claim.packet = protocol.EncodeGUIAgentContinueTurn(continueTarget)
						} else {
							claim.packet = protocol.EncodeGUIAgentComposerSubmit(generation, offer)
						}
					case 1, 2:
						claim.packet = protocol.EncodeGUIAgentComposerQueue(generation, offer, i == 2, queueTarget)
					case 3:
						claim.packet = protocol.EncodeGUIAgentStopTurn(stopTarget)
					}
					break
				}
			}
		}
	}
}

func (m Model) agentComposerControlPacket(msg tea.MouseMsg) ([]byte, bool) {
	p, ok := m.agentPromptPlacement()
	mouse := msg.Mouse()
	x, y := m.layout.body.Translate(mouse.X, mouse.Y)
	if !ok {
		return nil, false
	}
	chat, _ := m.agentChat()
	control, question, attachments := agentComposerControls(chat, agentControlsWidth(chat, p.innerWidth))
	controlWidth := lipgloss.Width(control)
	start := p.col - p.prefix
	if y != p.controlsRow || x < start {
		return nil, false
	}
	attachmentStart := start + controlWidth + lipgloss.Width(" · ")
	if question != "" {
		if x >= attachmentStart && x < attachmentStart+len(question) {
			return protocol.EncodeGUIAgentOpenQuestion(chat.QuestionOffer), true
		}
		attachmentStart += len(question) + lipgloss.Width(" · ")
	}
	if attachments != "" && x >= attachmentStart && x < attachmentStart+len(attachments) {
		return protocol.EncodeGUIExecuteCommand("agent_draft_attachments"), true
	}
	if x >= start+controlWidth {
		return nil, false
	}
	return nil, true // Turn controls use the last flushed View, never the newer model.
}

func (m Model) agentPromptTextTargetAt(screenX, screenY int, captured bool) (editorTextTarget, bool) {
	p, ok := m.agentPromptPlacement()
	window, exists := m.windows[protocol.AgentPromptWindowID]
	generation := m.textPresentations[protocol.AgentPromptWindowID]
	if !ok || !exists || generation == 0 || p.rows <= 0 {
		return editorTextTarget{}, false
	}
	x, y := m.layout.body.Translate(screenX, screenY)
	if !captured && (x < p.col || x >= p.col+p.width || y < p.row || y >= p.row+p.rows) {
		return editorTextTarget{}, false
	}
	localRow := clampInt(y-p.row, 0, p.rows-1)
	row, source, exists := m.windowVisibleRow(window, m.presentationSourceStart(window, p.rows)+localRow)
	if !exists || row.ID == 0 {
		return editorTextTarget{}, false
	}
	column := clampInt(x-p.col, 0, p.width-1)
	return editorTextTarget{
		windowID: protocol.AgentPromptWindowID, presentationID: generation,
		rowIndex: uint32(source), rowID: row.ID,
		utf16Offset: uint32(composedUTF16OffsetAtCell(row.Text, 0, column)),
		scrollY:     edgeDirection(y, p.row, p.row+p.rows),
	}, true
}
