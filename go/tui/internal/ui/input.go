package ui

import (
	"regexp"
	"strconv"
	"unicode"
	"unicode/utf8"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"github.com/getminga/minga/go/tui/internal/terminal"
)

var sgrMouseTailPattern = regexp.MustCompile(`^<?(\d+);(\d+);(\d+)([Mm])$`)

// keyPacket encodes a key press, stamping the latency correlation sequence
// (ticket #2215) into every actual key_press packet so the resulting frame's
// commit_frame can resolve a keystroke-to-write sample. Paste packets carry no sequence.
func keyPacket(msg tea.KeyPressMsg, seq uint32, composer ...uint64) ([]byte, bool) {
	key := msg.Key()
	if cp, mods, ok := keyIdentity(key); ok {
		if len(composer) > 0 && composer[0] != 0 && (cp == 13 || cp == 'f' && key.Text == "f") {
			return protocol.EncodeComposerKeyPress(cp, mods, seq, composer[0]), true
		}
		return protocol.EncodeKeyPress(cp, mods, seq), true
	}
	if key.Text != "" {
		return protocol.EncodePaste(key.Text), true
	}
	return nil, false
}

// keyIdentity resolves an ordinary key without encoding a packet or breaking up text.
func keyIdentity(key tea.Key) (rune, byte, bool) {
	var cp rune
	switch key.Code {
	case tea.KeyEnter, tea.KeyKpEnter:
		cp = 13
	case tea.KeyBackspace:
		cp = 127
	case tea.KeyEsc:
		cp = 27
	case tea.KeyTab:
		cp = 9
	case tea.KeyUp:
		cp = arrowUp
	case tea.KeyDown:
		cp = arrowDown
	case tea.KeyLeft:
		cp = arrowLeft
	case tea.KeyRight:
		cp = arrowRight
	case tea.KeyHome:
		cp = homeKeyCode
	case tea.KeyEnd:
		cp = endKeyCode
	case tea.KeyPgUp:
		cp = pageUp
	case tea.KeyPgDown:
		cp = pageDown
	case tea.KeySpace:
		cp = ' '
	default:
		if key.Text != "" {
			scalar, size := utf8.DecodeRuneInString(key.Text)
			if size == len(key.Text) {
				return scalar, printableTextModifiers(key), true
			}
			return 0, 0, false
		}
		// Terminals report Command and Control with punctuation only with Kitty.
		if chordModifier(key) && isCharacterKey(key.Code) {
			cp = key.Code
		} else {
			return 0, 0, false
		}
	}
	return cp, keyModifiers(key), true
}

// chordModifier reports whether a key is held with a modifier that makes it a command instead of text.
func chordModifier(key tea.Key) bool {
	return key.Mod.Contains(tea.ModCtrl) || key.Mod.Contains(tea.ModAlt) || key.Mod.Contains(tea.ModSuper)
}

// isCharacterKey reports whether a key code is a character, not one of Bubble Tea's codes for a key without one
// (function keys, media keys, a modifier pressed alone), which sit above the last Unicode code point.
func isCharacterKey(code rune) bool {
	return code < tea.KeyExtended && unicode.IsPrint(code)
}

// resolveKeyBoundary turns the mark the terminal's input puts after a lone ESC into the key it stands for.
// See terminal.KeyInput for the rule.
func resolveKeyBoundary(msg tea.Msg) tea.Msg {
	if paste, ok := msg.(tea.PasteMsg); ok {
		return tea.PasteMsg{Content: terminal.StripKeyBoundaryMarks(paste.Content)}
	}
	key, ok := msg.(tea.KeyPressMsg)
	if !ok {
		return msg
	}
	mark, escape := terminal.BoundaryKey(key.Code, key.Mod.Contains(tea.ModAlt))
	if !mark {
		return msg
	}
	if !escape {
		// The Esc key was already delivered when the escape timeout ended.
		return nil
	}
	return tea.KeyPressMsg(tea.Key{Code: tea.KeyEsc})
}

func pastePacket(msg tea.PasteMsg) []byte {
	return protocol.EncodePaste(msg.String())
}

// normalizeTerminalInput restores fragmented SGR reports to physical mouse events before filtering or surface dispatch.
func normalizeTerminalInput(msg tea.Msg) tea.Msg {
	key, ok := msg.(tea.KeyPressMsg)
	if !ok {
		return msg
	}
	text := key.Key().Text
	if len(text) < 5 {
		return msg
	}
	matches := sgrMouseTailPattern.FindStringSubmatch(text)
	if len(matches) != 5 {
		return msg
	}
	code, err := strconv.Atoi(matches[1])
	if err != nil {
		return msg
	}
	x, err := strconv.Atoi(matches[2])
	if err != nil {
		return msg
	}
	y, err := strconv.Atoi(matches[3])
	if err != nil {
		return msg
	}
	mouse := tea.Mouse{X: x - 1, Y: y - 1}
	if code&0x04 != 0 {
		mouse.Mod |= tea.ModShift
	}
	if code&0x08 != 0 {
		mouse.Mod |= tea.ModAlt
	}
	if code&0x10 != 0 {
		mouse.Mod |= tea.ModCtrl
	}
	if code&0x40 != 0 {
		mouse.Button = tea.MouseWheelUp + tea.MouseButton(code&0x03)
		return tea.MouseWheelMsg(mouse)
	}
	buttons := [4]tea.MouseButton{tea.MouseLeft, tea.MouseMiddle, tea.MouseRight, tea.MouseNone}
	mouse.Button = buttons[code&0x03]
	if code&0x20 != 0 {
		return tea.MouseMotionMsg(mouse)
	}
	if matches[4] == "m" {
		return tea.MouseReleaseMsg(mouse)
	}
	return tea.MouseClickMsg(mouse)
}

func printableTextModifiers(key tea.Key) byte {
	mods := keyModifiers(key)
	if key.Mod.Contains(tea.ModShift) && !key.Mod.Contains(tea.ModCtrl) && !key.Mod.Contains(tea.ModAlt) {
		mods &^= protocol.ModShift
	}
	return mods
}

func keyModifiers(key tea.Key) byte {
	var mods byte
	if key.Mod.Contains(tea.ModAlt) {
		mods |= protocol.ModAlt
	}
	if key.Mod.Contains(tea.ModCtrl) {
		mods |= protocol.ModCtrl
	}
	if key.Mod.Contains(tea.ModShift) {
		mods |= protocol.ModShift
	}
	if key.Mod.Contains(tea.ModSuper) {
		mods |= protocol.ModSuper
	}
	return mods
}

// mousePacket translates the physical pointer into the primary grid shared
// with the BEAM. Locally rendered chrome is handled before this route.
func (m Model) mousePacket(msg tea.MouseMsg) ([]byte, bool) {
	mouse := msg.Mouse()
	if _, isPress := msg.(tea.MouseClickMsg); isPress &&
		!m.floatingOverlayContains(mouse.X, mouse.Y) && m.windowLabelContains(mouse.X, mouse.Y) {
		// Only the displayed view may focus a label. Never fall back to a raw
		// document click when the new model places a label here.
		return nil, false
	}
	// Sticky hover (#2629): free pointer motion inside the hover popup's rect is
	// not forwarded, so the BEAM never sees motion over the popup and cannot
	// dismiss it. Wheel, press, and drag still forward (wheel scrolls the popup
	// content via the BEAM; a press focuses it), so only free motion is dropped.
	if _, isMotion := msg.(tea.MouseMotionMsg); isMotion && mouse.Button == tea.MouseNone &&
		m.mouseInHoverPopup(mouse.X, mouse.Y) {
		return nil, false
	}
	col, row := m.layout.grid.Translate(mouse.X, mouse.Y)
	if !isWheelButton(mouse.Button) && (row < 0 || col < 0) {
		// Unrouted presses outside the grid must not become buffer clicks.
		// Releases and drags still need to reach the BEAM if the pointer
		// crosses the sidebar while resizing a divider.
		if _, isPress := msg.(tea.MouseClickMsg); isPress {
			return nil, false
		}
	}
	button := byte(3)
	eventType := byte(0)
	switch mouse.Button {
	case tea.MouseLeft:
		button = 0
	case tea.MouseMiddle:
		button = 1
	case tea.MouseRight:
		button = 2
	case tea.MouseWheelUp:
		button = 0x40
	case tea.MouseWheelDown:
		button = 0x41
	}
	switch msg.(type) {
	case tea.MouseReleaseMsg:
		col = max(col, 0)
		eventType = protocol.MouseRelease
	case tea.MouseMotionMsg:
		// DECSET 1003 reports both free and held-button motion. Only the
		// held-button event extends a BEAM selection, as on macOS.
		if mouse.Button == tea.MouseNone {
			eventType = protocol.MouseMotion
		} else {
			eventType = protocol.MouseDrag
			col = max(col, 0)
		}
	}
	row = max(row, 0)
	if m.rawMouseDrag && (eventType == protocol.MouseDrag || eventType == protocol.MouseRelease) {
		// A captured divider keeps screen-grid coordinates while crossing
		// another pane's local presentation scroll.
		return protocol.EncodeMouseEvent(int16(row), int16(col), button, keyModToProtocol(mouse.Mod), eventType, 1), true
	}
	row, col = m.normalizePresentationMouse(row, col)
	return protocol.EncodeMouseEvent(int16(row), int16(col), button, keyModToProtocol(mouse.Mod), eventType, 1), true
}

func (m Model) splitSeparatorAt(screenX, screenY int) bool {
	bodyX, bodyY := m.layout.body.Translate(screenX, screenY)
	splits, ok := m.splitSeparators()
	if !ok {
		return false
	}
	for _, vertical := range splits.Verticals {
		if bodyX == int(vertical.Col) && bodyY >= int(vertical.StartRow) && bodyY <= int(vertical.EndRow) {
			return true
		}
	}
	for _, horizontal := range splits.Horizontals {
		if bodyY == int(horizontal.Row) &&
			bodyX >= int(horizontal.Col) &&
			bodyX < int(horizontal.Col)+int(horizontal.Width) {
			return true
		}
	}
	return false
}
func isRawDividerContinuation(msg tea.MouseMsg) bool {
	switch event := msg.(type) {
	case tea.MouseMotionMsg:
		return event.Mouse().Button == tea.MouseLeft
	case tea.MouseReleaseMsg:
		return true
	default:
		return false
	}
}

func (m Model) normalizePresentationMouse(row int, col int) (int, int) {
	windowID, ok := m.presentationScrollWindowAtBody(col, row)
	if !ok {
		return row, col
	}
	window := m.windows[windowID]
	placement, ok := m.semanticWindowPlacement(window)
	if !ok {
		return row, col
	}
	scroll, ok := m.localPresentation.scrolls[windowID]
	if !ok || !scroll.keysMatch(window.Scroll) {
		return row, col
	}
	rowOffset := scroll.rowOffset
	if bounds, ok := m.unwrappedResidentScroll(window); ok {
		// Use the offset the pane paints with, which a commit may have clamped to the current store.
		rowOffset = bounds.top(rowOffset) - bounds.anchor
	}
	normalizedRow := clampInt(row+rowOffset, placement.row, placement.row+placement.height-1)
	normalizedCol := clampInt(col+m.presentationColumnOffset(scroll.colOffset), placement.col, placement.col+placement.width-1)
	return normalizedRow, normalizedCol
}

func clampInt(value int, low int, high int) int {
	if high < low {
		return low
	}
	return min(max(value, low), high)
}

// wheelScroll normalizes modified and physical wheel events to a single axis
// and signed step, before routing to a scroll target.
func wheelScroll(mouse tea.Mouse) (delta int, horizontal bool) {
	switch mouse.Button {
	case tea.MouseWheelDown:
		return 1, mouse.Mod.Contains(tea.ModShift)
	case tea.MouseWheelUp:
		return -1, mouse.Mod.Contains(tea.ModShift)
	case tea.MouseWheelRight:
		return 1, true
	case tea.MouseWheelLeft:
		return -1, true
	default:
		return 0, false
	}
}

// isWheelButton reports whether a Bubble Tea mouse button is a scroll-wheel
// button. Wheel events are forwarded as viewport scrolls and bypass the
// header-region suppression that protects buffer hit-test rows (ticket #2256).
func isWheelButton(button tea.MouseButton) bool {
	switch button {
	case tea.MouseWheelUp, tea.MouseWheelDown, tea.MouseWheelLeft, tea.MouseWheelRight:
		return true
	default:
		return false
	}
}

func keyModToProtocol(mod tea.KeyMod) byte {
	var mods byte
	if mod.Contains(tea.ModShift) {
		mods |= protocol.ModShift
	}
	if mod.Contains(tea.ModAlt) {
		mods |= protocol.ModAlt
	}
	if mod.Contains(tea.ModCtrl) {
		mods |= protocol.ModCtrl
	}
	return mods
}
