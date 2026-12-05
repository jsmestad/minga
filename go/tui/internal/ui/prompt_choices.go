package ui

import (
	"fmt"
	"net/url"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func zoneIDPromptChoice(generation uint32, itemID string) string {
	return fmt.Sprintf("minibuffer:choice:%d:%s", generation, url.QueryEscape(itemID))
}

const reviewConfirmationMode = 11

type presentedReviewChoice struct {
	generation uint32
	choice     string
}

type reviewConfirmationKeys struct {
	generation uint32
	question   string
	yes, no    bool
}

func (keys reviewConfirmationKeys) capture(key tea.KeyPressMsg) tea.Msg {
	cp, mods, ordinary := keyIdentity(key.Key())
	if !ordinary || mods & ^protocol.ModShift != 0 {
		return key
	}
	switch cp {
	case 'y', 'Y':
		if keys.yes && !key.Key().IsRepeat {
			return presentedReviewChoice{keys.generation, "Yes"}
		}
		return nil
	case 'n', 'N':
		if keys.no && !key.Key().IsRepeat {
			return presentedReviewChoice{keys.generation, "No"}
		}
		return nil
	default:
		return key
	}
}

type reviewConfirmationPresentation struct {
	keys    reviewConfirmationKeys
	binding *tea.InputBinding
}

func (m Model) reviewConfirmationInput() *tea.InputBinding {
	mini, _ := m.minibuffer()
	component, _ := m.focusedComponent()
	if m.protocolError != "" || component != "prompt" || !mini.Visible || mini.Mode != reviewConfirmationMode || mini.Generation == 0 {
		m.reviewConfirm.binding = nil
		return nil
	}
	yes, no := m.reviewConfirmationChoices(mini)
	keys := reviewConfirmationKeys{mini.Generation, mini.Prompt, yes != nil, no != nil}
	cache := m.reviewConfirm
	if cache.binding == nil || cache.keys != keys {
		cache.keys = keys
		cache.binding = tea.NewInputBinding(keys.capture, nil)
	}
	return cache.binding
}

func (m Model) reviewConfirmationChoices(mini protocol.Minibuffer) (yes, no *zoneInfo) {
	if m.framedReviewConfirmation(mini) && m.completeReviewQuestion(mini) {
		yes = m.zones.Get(zoneIDPromptChoice(mini.Generation, "Yes"))
	}
	return yes, m.zones.Get(zoneIDPromptChoice(mini.Generation, "No"))
}

func (m Model) completeReviewQuestion(mini protocol.Minibuffer) bool {
	_, complete := m.reviewQuestionLines(mini)
	return complete
}

// Use the top border for the first line when the question needs two rows.
// The committed prompt retains its existing three-row frame and choice row;
// an affirmative choice still requires the entire question to be displayed.
func (m Model) reviewQuestionLines(mini protocol.Minibuffer) ([]string, bool) {
	room := max(0, m.width-2-spaceSM.cols())
	question := sanitizeTerminalText(mini.Prompt)
	if displayWidth(question) <= room {
		return []string{question}, true
	}
	if room > 0 {
		// Prefer a break between question and consequence if both fit.
		if first, rest, ok := strings.Cut(question, "? "); ok && displayWidth(first+"?") <= room && displayWidth(rest) <= room {
			return []string{first + "?", rest}, true
		}
		wrapped := strings.Split(ansi.WrapWc(question, room, ""), "\n")
		if len(wrapped) <= 2 && displayWidth(wrapped[0]) <= room && displayWidth(wrapped[len(wrapped)-1]) <= room {
			return wrapped, true
		}
	}
	return []string{ansi.TruncateWc(question, room, "…")}, false
}

// On very short grids keep the single-row confirmation rather than hiding the editor.
func (m Model) framedReviewConfirmation(mini protocol.Minibuffer) bool {
	return mini.Mode == reviewConfirmationMode && m.height >= 5
}

func (m Model) renderReviewConfirmation(mini protocol.Minibuffer) []string {
	border := lipgloss.RoundedBorder()
	palette := m.palette()
	surface := lipgloss.NewStyle().Background(palette.PopupSurface())
	edge := surface.Foreground(palette.Accent())
	text := surface.Foreground(palette.PopupText())
	room := max(0, m.width-2)
	inset := gap(spaceSM)
	question, complete := m.reviewQuestionLines(mini)
	top := edge.Render(border.TopLeft + strings.Repeat(border.Top, room) + border.TopRight)
	if len(question) == 2 {
		title := inset + question[0]
		top = edge.Render(border.TopLeft) + text.Render(title) +
			edge.Render(strings.Repeat(border.Top, room-displayWidth(title))+border.TopRight)
	}
	lines := []string{
		top,
		edge.Render(border.Left) + text.Render(fitStyled(inset+question[len(question)-1], room)) + edge.Render(border.Right),
	}
	choices := make([]string, 0, len(mini.Items))
	used := 0
	for _, item := range mini.Items {
		if item.ID == "Yes" && !complete {
			continue
		}
		label := sanitizeTerminalText(item.Annotation + " " + item.Label)
		if used+displayWidth(label)+len(inset) > room {
			break
		}
		used += displayWidth(label) + len(inset)
		choices = append(choices, m.zones.Mark(zoneIDPromptChoice(mini.Generation, item.ID), text.Bold(true).Render(label)))
	}
	fill := strings.Repeat(border.Bottom, room-used)
	lines = append(lines, edge.Render(border.BottomLeft+fill)+
		strings.Join(choices, edge.Render(inset))+edge.Render(strings.Repeat(border.Bottom, min(len(inset), used))+border.BottomRight))
	return lines
}

// The narrowest confirmable review reserves eight cells for the value.
const minPromptReviewValueWidth = 8

// Bubble Tea exposes its last flushed View only to concrete mouse messages.
// This out-of-bounds, buttonless press carries Return through that callback.
// It never moves the pointer or enters normal click routing.
func promptReviewReturn() tea.MouseClickMsg {
	return tea.MouseClickMsg{X: -1, Y: -1, Button: tea.MouseNone}
}

func isPromptReviewReturn(msg tea.MouseMsg) bool {
	click, ok := msg.(tea.MouseClickMsg)
	return ok && click.X == -1 && click.Y == -1 && click.Button == tea.MouseNone
}

// Generic prompt choices share the BEAM-authored single minibuffer row. Keep
// both choices reachable at narrow widths by shrinking the input first, then
// sharing the available cells between choices. Input comes from the committed minibuffer.
func (m Model) renderPromptChoices(mini protocol.Minibuffer) string {
	width := max(m.width, 1)
	if mini.Mode == reviewConfirmationMode && len(mini.Items) > 0 && mini.Items[0].ID == "Yes" {
		mini.Items = mini.Items[1:] // The compressed row retains cancellation, not affirmative consent.
	}
	isReview := promptReviewGeneration(mini) != 0
	if isReview && width < len("[Confirm] [Cancel]")+1+minPromptReviewValueWidth {
		mini.Items = mini.Items[1:] // Keep Cancel; the value cannot yet be reviewed.
	}
	wanted := len(mini.Items) - 1
	shortcutWidth := 0
	for _, item := range mini.Items {
		wanted += displayWidth(item.Label) + 2
		if item.Annotation != "" {
			shortcutWidth += displayWidth(item.Annotation) + 1
		}
	}
	// The prompt explains what the actions do. Show the authored shortcuts
	// together when they fit without taking cells from the question or input.
	showShortcuts := wanted+shortcutWidth+1+displayWidth(mini.Prompt)+displayWidth(mini.Input) <= width
	if showShortcuts {
		wanted += shortcutWidth
	}
	budget := min(wanted, width)
	inputWidth := max(width-budget-1, 0)
	if isReview && inputWidth-displayWidth(mini.Prompt) < minPromptReviewValueWidth {
		mini.Prompt = "" // Keep the path and cursor rather than the heading.
	}
	parts := make([]string, 0, len(mini.Items)+1)
	palette := m.palette()
	textStyle := lipgloss.NewStyle().Foreground(palette.PopupText()).Background(palette.PopupSurface())
	actionStyle := textStyle.Bold(true)
	if inputWidth > 0 {
		if mini.CursorPos == 0xFFFF {
			parts = append(parts, textStyle.Render(fit(mini.Prompt, inputWidth)))
		} else {
			inputModel := m
			inputModel.width = inputWidth
			parts = append(parts, inputModel.charmInput(mini.Prompt, mini.Input, mini.CursorPos))
		}
	}
	for index, item := range mini.Items {
		remaining := len(mini.Items) - index
		gap := 0
		if budget >= remaining*2-1 {
			gap = remaining - 1
		}
		label := item.Label
		if showShortcuts && item.Annotation != "" {
			label += " " + item.Annotation
		}
		cells := displayWidth(label) + 2
		if wanted > width {
			cells = min(cells, max((budget-gap)/remaining, 0))
		}
		if cells == 0 {
			continue
		}
		caption := fit("["+label+"]", cells)
		parts = append(parts, m.zones.Mark(zoneIDPromptChoice(mini.Generation, item.ID), actionStyle.Render(caption)))

		budget -= cells
		if gap > 0 {
			budget--
		}
	}
	separator := " "
	if width < len(mini.Items)*2-1 {
		separator = ""
	}
	return strings.Join(parts, separator)
}

func promptReviewGeneration(mini protocol.Minibuffer) uint32 {
	if mini.Visible && mini.Mode == 10 && len(mini.Items) > 0 && mini.Items[0].ID == "Confirm" {
		return mini.Generation
	}
	return 0
}

func (m Model) presentedPromptReviewHandler() (func(tea.MouseMsg) ([]byte, bool), uint64) {
	mini, _ := m.minibuffer()
	if mini.Visible && mini.Mode == reviewConfirmationMode && mini.Generation != 0 {
		component, _ := m.focusedComponent()
		if component != "prompt" {
			return nil, 0
		}
		yes, no := m.reviewConfirmationChoices(mini)
		if yes == nil && no == nil {
			return nil, 0
		}
		generation := mini.Generation
		return func(msg tea.MouseMsg) ([]byte, bool) {
			click, ok := msg.(tea.MouseClickMsg)
			if !ok || click.Button != tea.MouseLeft {
				return nil, false
			}
			switch {
			case yes != nil && yes.InBounds(click):
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("Yes")), true
			case no != nil && no.InBounds(click):
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("No")), true
			default:
				return nil, false
			}
		}, uint64(generation)
	}
	generation := promptReviewGeneration(mini)
	if generation == 0 {
		return nil, 0
	}
	zone := m.zones.Get(zoneIDPromptChoice(generation, "Confirm"))
	if zone == nil {
		return nil, 0
	}
	return func(msg tea.MouseMsg) ([]byte, bool) {
		switch msg := msg.(type) {
		case tea.MouseClickMsg:
			if isPromptReviewReturn(msg) || (msg.Button == tea.MouseLeft && zone.InBounds(msg)) {
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("Confirm")), true
			}
		}
		return nil, false
	}, uint64(generation)
}

func (m Model) promptChoiceMousePacket(msg tea.MouseMsg) ([]byte, bool) {
	mini, ok := m.minibuffer()
	if !ok || !mini.Visible || mini.Mode != 10 || mini.Generation == 0 {
		return nil, false
	}
	for _, item := range mini.Items {
		if item.ID == "Confirm" {
			continue // Only the flushed View can accept a review.
		}
		zone := m.zones.Get(zoneIDPromptChoice(mini.Generation, item.ID))
		if zone != nil && zone.InBounds(msg) {
			return protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID)), true
		}
	}
	return nil, false
}
