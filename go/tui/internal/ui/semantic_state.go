package ui

import (
	"fmt"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const (
	fileTreeVisibleFlag            byte = 0x01
	fileTreeFocusedFlag            byte = 0x02
	fileTreeLocalNavigationFlag    byte = 0x20
	fileTreeReadyStatus            byte = 3
	fileTreeLocalNavigationDownKey rune = 'j'
	fileTreeLocalNavigationUpKey   rune = 'k'
)

// committedFocusOwner reads the one retained wire fact. TUI input continues
// through the BEAM; this is the focused component, not a native responder.
func (m *Model) committedFocusOwner() (generated.GuiFocusOwnerFields, bool) {
	payload, ok := m.chrome[generated.OPGuiFocusOwner]
	return payload.FocusOwner, ok
}

func (m *Model) focusedComponent() (string, bool) {
	owner, ok := m.committedFocusOwner()
	if !ok {
		return "", false
	}
	expectedResponder := byte(0)
	switch owner.Surface {
	case 5:
		expectedResponder = 3
	case 8:
		expectedResponder = 1
		// A picker with nothing to filter takes no text, so the BEAM gives the keys to the editor view (responder 0); it is still the picker's list.
		if owner.Responder == 0 {
			expectedResponder = 0
		}
	case 11:
		expectedResponder = 2
	}
	if owner.Responder != expectedResponder {
		return "", false
	}
	switch owner.Surface {
	case 0:
		return "editor", true
	case 1:
		return "file_tree", true
	case 2:
		return "agent", true
	case 3:
		return "git_status", true
	case 4:
		return "conflict", true
	case 5:
		return "inline_edit", true
	case 6:
		return "inline_ask", true
	case 7:
		return "prompt", true
	case 8:
		return "picker", true
	case 9:
		return "completion", true
	case 10:
		return "command_completion", true
	case 11:
		return "search", true
	case 12:
		return "hover_popup", true
	case 13:
		return "empty_state", true
	case 14:
		return "tasks_drawer", true
	case 15:
		return "agent_queue", true
	case 16:
		return "act_menu", true
	case 18:
		return "output_drawer", true
	default:
		return "", false
	}
}

func (m *Model) reconcileFileTree(tree protocol.FileTree) {
	retained := make(map[string]struct{}, len(tree.Rows))
	for _, row := range tree.Rows {
		retained[row.ID] = struct{}{}
	}
	m.localPresentation.reconcileIdentity(presentationFileTree, presentationIdentity{generation: tree.Generation, itemID: tree.Selected}, retained, tree.Visible)
}

func (m *Model) reconcileCompletion(completion protocol.Completion) {
	retained := make(map[string]struct{}, len(completion.Items))
	for _, item := range completion.Items {
		retained[item.ID] = struct{}{}
	}
	m.localPresentation.reconcileIdentity(presentationCompletion, presentationIdentity{generation: completion.Generation, itemID: completion.SelectedID}, retained, completion.Visible)
}

func (m *Model) reconcilePicker(picker protocol.Picker) {
	retained := make(map[string]struct{}, len(picker.Items))
	for _, item := range picker.Items {
		retained[pickerItemID(item)] = struct{}{}
	}
	committedID := ""
	if picker.SelectedID != 0 {
		committedID = fmt.Sprintf("%d", picker.SelectedID)
	} else if int(picker.Selected) < len(picker.Items) {
		committedID = pickerItemID(picker.Items[picker.Selected])
	}
	m.localPresentation.reconcileIdentity(presentationPicker, presentationIdentity{generation: picker.Generation, listRevision: picker.ListRevision, itemID: committedID}, retained, picker.Visible)
}

func (m *Model) applyFileTreeSelection(selection protocol.FileTreeSelection) {
	payload, ok := m.chrome[generated.OPGuiFileTree]
	if !ok || len(payload.Tree.Rows) == 0 || selection.Generation != payload.Tree.Generation {
		m.localPresentation.discardIdentity(presentationFileTree)
		return
	}
	payload.Tree.Focused = selection.Focused
	payload.Tree.Selected = selection.SelectedID
	for i := range payload.Tree.Rows {
		selected := payload.Tree.Rows[i].ID == selection.SelectedID
		payload.Tree.Rows[i].Selected = selected
		payload.Tree.Rows[i].Focused = selected && selection.Focused
	}
	m.chrome[generated.OPGuiFileTree] = payload
	m.reconcileFileTree(payload.Tree)
}

func (m *Model) applyCompletionSelection(selection protocol.CompletionSelection) {
	payload, ok := m.chrome[generated.OPGuiCompletion]
	if !ok || selection.Generation != payload.Complete.Generation || completionItemIndex(payload.Complete, selection.SelectedID) < 0 {
		m.localPresentation.discardIdentity(presentationCompletion)
		return
	}
	payload.Complete.SelectedID = selection.SelectedID
	payload.Complete.Selected = uint16(completionItemIndex(payload.Complete, selection.SelectedID))
	payload.Complete.Documentation = selection.Documentation
	m.chrome[generated.OPGuiCompletion] = payload
	m.reconcileCompletion(payload.Complete)
}

func (m *Model) applyPickerSelection(selection protocol.PickerSelection) {
	payload, ok := m.chrome[generated.OPGuiPicker]
	if !ok || selection.Generation != payload.Picker.Generation {
		m.localPresentation.discardIdentity(presentationPicker)
		return
	}
	if index := pickerItemIndex(payload.Picker, selection.SelectedID); index >= 0 {
		payload.Picker.Selected = uint16(index)
		payload.Picker.SelectedID = selection.SelectedID
	} else {
		m.localPresentation.discardIdentity(presentationPicker)
	}
	m.chrome[generated.OPGuiPicker] = payload
	m.reconcilePicker(payload.Picker)
}

func (m *Model) previewFileTreeNavigation(msg tea.KeyPressMsg) bool {
	key := msg.Key()
	if key.Mod.Contains(tea.ModShift) || key.Mod.Contains(tea.ModAlt) || key.Mod.Contains(tea.ModCtrl) || key.Mod.Contains(tea.ModSuper) {
		return false
	}

	delta, ok := fileTreeNavigationDelta(key)
	if !ok {
		return false
	}

	payload, ok := m.presentedFileTree()
	if !ok || !payload.Visible || payload.Flags&fileTreeLocalNavigationFlag == 0 || payload.Status != fileTreeReadyStatus || len(payload.Rows) == 0 {
		return false
	}

	selectedIndex := m.effectiveFileTreeIndex(payload)
	if selectedIndex < 0 {
		return false
	}

	nextIndex := selectedIndex + delta
	if nextIndex < 0 {
		nextIndex = 0
	} else if nextIndex >= len(payload.Rows) {
		nextIndex = len(payload.Rows) - 1
	}
	if nextIndex == selectedIndex {
		return false
	}

	m.localPresentation.setIdentityPreview(presentationFileTree, presentationIdentity{generation: payload.Generation, itemID: payload.Rows[nextIndex].ID})
	return true
}

func fileTreeNavigationDelta(key tea.Key) (int, bool) {
	switch key.Code {
	case fileTreeLocalNavigationDownKey, tea.KeyDown:
		return 1, true
	case fileTreeLocalNavigationUpKey, tea.KeyUp:
		return -1, true
	default:
		return 0, false
	}
}

func fileTreeSelectedIndex(tree protocol.FileTree) int {
	if tree.Selected != "" {
		for i, row := range tree.Rows {
			if row.ID == tree.Selected {
				return i
			}
		}
	}
	for i, row := range tree.Rows {
		if row.Selected {
			return i
		}
	}
	return -1
}

func fileTreeItemIndex(tree protocol.FileTree, itemID string) int {
	for index, row := range tree.Rows {
		if row.ID == itemID {
			return index
		}
	}
	return -1
}

func (m Model) effectiveFileTreeIndex(tree protocol.FileTree) int {
	if preview, ok := m.localPresentation.identityPreview(presentationFileTree); ok && preview.generation == tree.Generation {
		for index, row := range tree.Rows {
			if row.ID == preview.itemID {
				return index
			}
		}
	}
	return fileTreeSelectedIndex(tree)
}

func inputSeqCovers(committed, pending uint32) bool {
	return pending != 0 && committed != 0 && int32(committed-pending) >= 0
}

func (m Model) completionInputPending() bool {
	return m.completionPendingInputSeq != 0 || m.completionAwaitingSequence
}

// Paste, pointer navigation, and activation carry no sequence. Only a later sequenced key receipt can cover them.
func (m *Model) fenceCompletionInput(seq uint32) {
	m.completionAwaitingSequence = seq == 0
	m.completionPendingInputSeq = seq
}

func (m *Model) sendSemanticInput(packet []byte) {
	if m.send(packet) && len(packet) >= 4 && packet[0] == generated.OPGuiAction &&
		packet[1] == generated.GUIActionSemanticItemActivate && packet[2] == byte(presentationCompletion) && packet[3] == 1 {
		m.fenceCompletionInput(0)
	}
}

func (m *Model) discardUnsequencedCompletionPreview() {
	m.fenceCompletionInput(0)
	m.localPresentation.discardIdentity(presentationCompletion)
}

func (m *Model) previewCompletionKey(msg tea.KeyPressMsg, packet []byte, seq uint32, focused bool) {
	if packet[0] == generated.OPPasteEvent {
		m.discardUnsequencedCompletionPreview()
		return
	}
	if focused && !m.completionInputPending() {
		if delta := completionNavigationDelta(msg.Key()); delta == 0 {
			m.localPresentation.discardIdentity(presentationCompletion)
		} else if m.previewCompletionNavigation(delta) {
			return
		}
		// Navigation beyond the retained rows keeps the last highlight on
		// screen, but only the BEAM can pick the next row or accept Enter.
	}
	m.fenceCompletionInput(seq)
}

func completionNavigationDelta(key tea.Key) int {
	switch key.Mod & (tea.ModCtrl | tea.ModAlt | tea.ModShift | tea.ModSuper) {
	case tea.ModCtrl:
		switch key.Code {
		case 'n':
			return 1
		case 'p':
			return -1
		}
	case 0:
		switch key.Code {
		case tea.KeyDown:
			return 1
		case tea.KeyUp:
			return -1
		}
	}
	return 0
}

func (m *Model) previewCompletionNavigation(delta int) bool {
	payload, ok := m.chrome[generated.OPGuiCompletion]
	if !ok || !payload.Complete.Visible || len(payload.Complete.Items) == 0 {
		return false
	}

	next := m.effectiveCompletionIndex(payload.Complete) + delta
	if next < 0 || next >= len(payload.Complete.Items) {
		return false
	}

	m.localPresentation.setIdentityPreview(presentationCompletion, presentationIdentity{generation: payload.Complete.Generation, itemID: payload.Complete.Items[next].ID})
	return true
}

func (m Model) effectiveCompletionIndex(completion protocol.Completion) int {
	if preview, ok := m.localPresentation.identityPreview(presentationCompletion); ok && preview.generation == completion.Generation {
		if index := completionItemIndex(completion, preview.itemID); index >= 0 {
			return index
		}
	}
	if index := completionItemIndex(completion, completion.SelectedID); index >= 0 {
		return index
	}
	return min(max(int(completion.Selected), 0), max(len(completion.Items)-1, 0))
}

func (m *Model) localPreviewActivationPacket(msg tea.KeyPressMsg, component string) ([]byte, bool) {
	key := msg.Key()
	if key.Code != tea.KeyEnter && key.Code != tea.KeyKpEnter {
		return nil, false
	}
	if key.Mod.Contains(tea.ModCtrl) || key.Mod.Contains(tea.ModShift) || key.Mod.Contains(tea.ModAlt) || key.Mod.Contains(tea.ModSuper) {
		return nil, false
	}
	if preview, ok := m.localPresentation.identityPreview(presentationCompletion); component == "completion" && ok && !m.completionInputPending() {
		if completion, present := m.completion(); present && completion.Visible && preview.generation == completion.Generation && completionItemIndex(completion, preview.itemID) >= 0 {
			return protocol.EncodeGUISemanticItemActivate(byte(presentationCompletion), 1, preview.generation, []byte(preview.itemID)), true
		}
	}
	if preview, ok := m.localPresentation.identityPreview(presentationPicker); component == "picker" && ok && m.pickerPendingInputSeq == 0 && !m.pickerAwaitingPaste {
		// Remapped Enter and key sequences stay with the BEAM.
		if picker, present := m.picker(); present && picker.Visible && picker.EnterSelects && picker.ModePrefix == "" && preview.generation == picker.Generation && preview.listRevision == picker.ListRevision {
			index := pickerItemIndexByID(picker, preview.itemID)
			if index >= 0 {
				return pickerActivationPacket(preview.generation, picker.Items[index].ActivationID), true
			}
		}
	}
	if component == "file_tree" {
		if preview, ok := m.localPresentation.identityPreview(presentationFileTree); ok {
			if tree, present := m.presentedFileTree(); present && tree.Visible && preview.generation == tree.Generation && fileTreeItemIndex(tree, preview.itemID) >= 0 {
				return protocol.EncodeGUISemanticItemActivate(byte(presentationFileTree), 1, preview.generation, []byte(preview.itemID)), true
			}
		}
	}
	return nil, false
}

// previewPickerNavigation moves the local picker highlight for a key press already sent to the BEAM.
// Unpredicted input leaves selection to the BEAM until a sequenced key is acknowledged.
func (m *Model) previewPickerNavigation(keyPress []byte, sequence uint32) bool {
	if m.pickerPendingInputSeq != 0 || m.pickerAwaitingPaste {
		m.pickerAwaitingPaste = false
		m.pickerPendingInputSeq = sequence
		return false
	}
	payload, ok := m.chrome[generated.OPGuiPicker]
	if !ok || !payload.Picker.Visible {
		return false
	}

	delta, ok := pickerNavigationDelta(payload.Picker.Keys, keyPress)
	if !ok || len(payload.Picker.Items) == 0 {
		m.pickerPendingInputSeq = sequence
		m.localPresentation.discardIdentity(presentationPicker)
		return false
	}

	current := m.effectivePickerIndex(payload.Picker)
	next, inWindow := pickerPreviewTarget(payload.Picker, current, delta)
	if !inWindow {
		// Keep the last visible highlight, but Return must follow the BEAM past this window.
		m.pickerPendingInputSeq = sequence
		return false
	}
	if next == current {
		return false
	}

	m.localPresentation.setIdentityPreview(presentationPicker, presentationIdentity{
		generation: payload.Picker.Generation, listRevision: payload.Picker.ListRevision,
		itemID: pickerItemID(payload.Picker.Items[next]),
	})
	return true
}

// pickerPreviewTarget returns the next row, or false when the BEAM moves beyond the window this frontend holds.
func pickerPreviewTarget(picker protocol.Picker, current, delta int) (int, bool) {
	count := len(picker.Items)
	next := current + delta
	if next >= 0 && next < count {
		return next, true
	}
	if !pickerHoldsWholeList(picker) {
		return 0, false
	}
	if next < 0 {
		return count - 1, true
	}
	return 0, true
}

// pickerHoldsWholeList reports whether Items are every row the BEAM's selection can reach.
// The BEAM offers at most a window of a long result list, and counts no matches while the rows are a source's next steps.
func pickerHoldsWholeList(picker protocol.Picker) bool {
	return picker.Empty != nil || len(picker.Items) == int(picker.Filtered)
}

// pickerNavigationDelta returns the row delta of an encoded key press when the BEAM listed that exact codepoint and modifiers as picker movement.
func pickerNavigationDelta(keys []generated.PickerKey, keyPress []byte) (int, bool) {
	codepoint, modifiers, ok := protocol.KeyPressIdentity(keyPress)
	if !ok {
		return 0, false
	}
	for _, key := range keys {
		if key.Codepoint != codepoint || key.Modifiers != modifiers {
			continue
		}
		switch key.Preview {
		case generated.PickerKeyPreviewNext:
			return 1, true
		case generated.PickerKeyPreviewPrevious:
			return -1, true
		default:
			return 0, false
		}
	}
	return 0, false
}

// previewEmptyStateNavigation locally echoes launchpad focus movement (#2689):
// j/k/arrows move the highlighted row immediately so there is no perceptible
// latency, while the key still travels to the BEAM (which stays authoritative
// for activation and re-broadcasts focused_id in the next frame). It is scoped
// to focus movement only; it never activates a row. Returns true when it moved
// the local focus.
func (m *Model) previewEmptyStateNavigation(msg tea.KeyPressMsg) bool {
	key := msg.Key()
	if key.Mod.Contains(tea.ModShift) || key.Mod.Contains(tea.ModAlt) || key.Mod.Contains(tea.ModCtrl) || key.Mod.Contains(tea.ModSuper) {
		return false
	}

	delta, ok := emptyStateNavigationDelta(key)
	if !ok {
		return false
	}

	state, ok := m.emptyState()
	if !ok || !state.Visible {
		return false
	}

	items := focusableEmptyStateItems(state)
	if len(items) == 0 {
		return false
	}

	current := emptyStateFocusedIndex(items, state.FocusedID)
	if m.localPresentation.previewEmptyStateIndex != nil {
		current = *m.localPresentation.previewEmptyStateIndex
	}
	if current < 0 {
		current = 0
	}

	next := current + delta
	if next < 0 {
		next = 0
	} else if next >= len(items) {
		next = len(items) - 1
	}
	if next == current {
		return false
	}

	m.localPresentation.previewEmptyStateIndex = &next
	return true
}

func emptyStateNavigationDelta(key tea.Key) (int, bool) {
	switch key.Code {
	case 'j', tea.KeyDown:
		return 1, true
	case 'k', tea.KeyUp:
		return -1, true
	default:
		return 0, false
	}
}

func (m Model) effectivePickerIndex(picker protocol.Picker) int {
	if preview, ok := m.localPresentation.identityPreview(presentationPicker); ok && preview.generation == picker.Generation && preview.listRevision == picker.ListRevision {
		if index := pickerItemIndexByID(picker, preview.itemID); index >= 0 {
			return index
		}
	}
	if index := pickerItemIndex(picker, picker.SelectedID); index >= 0 {
		return index
	}
	return min(max(int(picker.Selected), 0), max(len(picker.Items)-1, 0))
}

func completionItemIndex(completion protocol.Completion, itemID string) int {
	for index, item := range completion.Items {
		if item.ID == itemID {
			return index
		}
	}
	return -1
}

func pickerItemID(item protocol.PickerItem) string {
	return fmt.Sprintf("%d", item.ActivationID)
}

func pickerItemIndex(picker protocol.Picker, activationID uint32) int {
	for index, item := range picker.Items {
		if item.ActivationID == activationID {
			return index
		}
	}
	return -1
}

func pickerItemIndexByID(picker protocol.Picker, itemID string) int {
	for index, item := range picker.Items {
		if pickerItemID(item) == itemID {
			return index
		}
	}
	return -1
}

func (m Model) applyIndentGuide(window protocol.WindowContent, style lipgloss.Style, sourceRowIndex int, contentRowIndex int, col int, text string) (lipgloss.Style, string) {
	if semantics := m.residentSemanticsFor(window); semantics != nil {
		level, ok := semantics.guideLevel(uint32(sourceRowIndex))
		if !ok || text != " " || semantics.tabWidth == 0 || !residentGuideColumnVisible(semantics.guideCols, col) || col/int(semantics.tabWidth) >= int(level) {
			return style, text
		}
		guideStyle := style.Foreground(m.palette().GutterText())
		if uint16(col) == semantics.activeGuideCol {
			guideStyle = guideStyle.Foreground(m.palette().GutterCurrentText())
		}
		return guideStyle, "│"
	}
	guides, ok := m.indentGuides[window.ID]
	if !ok || text != " " || !guideColumnVisible(guides, col) || !guideEnabledOnRow(guides, contentRowIndex, col) {
		return style, text
	}
	guideStyle := style.Foreground(m.palette().GutterText())
	if uint16(col) == guides.ActiveGuideCol {
		guideStyle = guideStyle.Foreground(m.palette().GutterCurrentText())
	}
	return guideStyle, "│"
}

func residentGuideColumnVisible(cols []uint16, col int) bool {
	for _, guideCol := range cols {
		if int(guideCol) == col {
			return true
		}
	}
	return false
}

func guideColumnVisible(guides protocol.IndentGuides, col int) bool {
	for _, guideCol := range guides.GuideCols {
		if int(guideCol) == col {
			return true
		}
	}
	return false
}

func guideEnabledOnRow(guides protocol.IndentGuides, rowIndex int, col int) bool {
	if len(guides.IndentLevels) == 0 || rowIndex < 0 || rowIndex >= len(guides.IndentLevels) || guides.TabWidth == 0 {
		return true
	}
	return col/int(guides.TabWidth) <= int(guides.IndentLevels[rowIndex])
}

func isWhitespace(value string) bool {
	return strings.TrimSpace(value) == ""
}
