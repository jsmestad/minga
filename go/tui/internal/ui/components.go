package ui

import (
	"charm.land/bubbles/v2/textinput"
	"charm.land/lipgloss/v2"
)

func (m Model) charmInput(prompt string, value string, cursor uint16) string {
	theme := m.palette()
	input := textinput.New()
	input.Prompt = prompt
	styles := input.Styles()
	styles.Focused.Prompt = lipgloss.NewStyle().Foreground(theme.Accent()).Bold(true)
	styles.Focused.Text = lipgloss.NewStyle().Foreground(theme.PopupText()).Background(theme.PopupSurface())
	styles.Cursor.Color = theme.Accent()
	input.SetStyles(styles)
	input.SetWidth(max(m.width-displayWidth(prompt), 1))
	input.SetValue(value)
	input.SetCursor(int(cursor))
	input.Focus()
	return lipgloss.NewStyle().Foreground(theme.PopupText()).Background(theme.PopupSurface()).Render(fitStyled(input.View(), m.width))
}
