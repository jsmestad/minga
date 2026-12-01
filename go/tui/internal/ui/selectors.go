package ui

import (
	"github.com/jsmestad/minga/go/tui/internal/generated"
	"github.com/jsmestad/minga/go/tui/internal/protocol"
)

func (m Model) workspaceBar() (protocol.WorkspaceBar, bool) {
	for _, payload := range m.chrome {
		if len(payload.Spaces.Spaces) > 0 {
			return payload.Spaces, true
		}
	}
	return protocol.WorkspaceBar{}, false
}

func (m Model) tabBar() (protocol.TabBar, bool) {
	for _, payload := range m.chrome {
		if len(payload.Tabs.Tabs) > 0 {
			return payload.Tabs, true
		}
	}
	return protocol.TabBar{}, false
}

func (m Model) minibuffer() (protocol.Minibuffer, bool) {
	for _, payload := range m.chrome {
		if payload.Mini.Visible {
			return payload.Mini, true
		}
	}
	return protocol.Minibuffer{}, false
}

func (m Model) completion() (protocol.Completion, bool) {
	for _, payload := range m.chrome {
		if payload.Complete.Visible {
			return payload.Complete, true
		}
	}
	return protocol.Completion{}, false
}

func (m Model) whichKey() (protocol.WhichKey, bool) {
	for _, payload := range m.chrome {
		if payload.Which.Visible {
			return payload.Which, true
		}
	}
	return protocol.WhichKey{}, false
}

func (m Model) picker() (protocol.Picker, bool) {
	for _, payload := range m.chrome {
		if payload.Picker.Visible {
			return payload.Picker, true
		}
	}
	return protocol.Picker{}, false
}

func (m Model) pickerPreview() (protocol.PickerPreview, bool) {
	for _, payload := range m.chrome {
		if payload.Preview.Visible {
			return payload.Preview, true
		}
	}
	return protocol.PickerPreview{}, false
}

func (m Model) fileTree() (protocol.FileTree, bool) {
	payload := m.chrome[generated.OPGuiFileTree]
	return payload.Tree, payload.Tree.Visible || len(payload.Tree.Rows) > 0
}

func (m Model) presentedFileTree() (protocol.FileTree, bool) {
	if m.layout.leftPane.Width == 0 || (m.layout.sidebar != nil && m.layout.sidebar.SemanticKind != "file_tree") {
		return protocol.FileTree{}, false
	}
	return m.fileTree()
}

func (m Model) statusBar() (protocol.StatusBar, bool) {
	for _, payload := range m.chrome {
		if payload.Status.Review != nil || payload.Status.Filename != "" || payload.Status.Message != "" || payload.Status.Operation != nil || payload.Status.Line != 0 || len(payload.Status.Left) > 0 || len(payload.Status.Right) > 0 {
			return payload.Status, true
		}
	}
	return protocol.StatusBar{}, false
}

func (m Model) windowGutter(windowID uint16) (protocol.Gutter, bool) {
	gutter, ok := m.gutters[windowID]
	if ok && (gutter.EntryCount() > 0 || gutter.LineNumberWidth > 0 || gutter.SignColWidth > 0 || gutter.CursorDiagnostic != "") {
		return gutter, true
	}
	return protocol.Gutter{}, false
}

func (m Model) breadcrumb() (protocol.Breadcrumb, bool) {
	for _, payload := range m.chrome {
		if len(payload.Breadcrumb.Segments) > 0 {
			return payload.Breadcrumb, true
		}
	}
	return protocol.Breadcrumb{}, false
}

// agentMessageTotal returns the BEAM-owned message total for the Agent chat
// (the status bar agent section). The resident transcript holds only a suffix
// once the cap is exceeded, so its length is not the conversation total.
func (m Model) agentMessageTotal() (uint32, bool) {
	payload, ok := m.chrome[generated.OPGuiStatusBar]
	if !ok || payload.Status.Agent == nil {
		return 0, false
	}
	return payload.Status.Agent.MessageCount, true
}

func (m Model) gitStatus() (protocol.GitStatus, bool) {
	payload, ok := m.chrome[generated.OPGuiGitStatus]
	return payload.Git, ok
}

func (m Model) searchState() (protocol.SearchState, bool) {
	for _, payload := range m.chrome {
		if payload.Search.Active {
			return payload.Search, true
		}
	}
	return protocol.SearchState{}, false
}

func (m Model) hoverPopup() (protocol.HoverPopup, bool) {
	for _, payload := range m.chrome {
		if payload.Hover.Visible {
			return payload.Hover, true
		}
	}
	return protocol.HoverPopup{}, false
}

func (m Model) hoverAction() (protocol.HoverAction, bool) {
	action := m.chrome[generated.OPGuiHoverAction].HoverAction
	return action, action.Offer != 0
}

func (m Model) signatureHelp() (protocol.SignatureHelp, bool) {
	for _, payload := range m.chrome {
		if payload.Signature.Visible {
			return payload.Signature, true
		}
	}
	return protocol.SignatureHelp{}, false
}

func (m Model) floatPopup() (protocol.FloatPopup, bool) {
	for _, payload := range m.chrome {
		if payload.Float.Visible {
			return payload.Float, true
		}
	}
	return protocol.FloatPopup{}, false
}

func (m Model) extensionOverlay() (protocol.ExtensionOverlay, bool) {
	for _, payload := range m.chrome {
		if len(payload.Overlay.Entries) > 0 {
			return payload.Overlay, true
		}
	}
	return protocol.ExtensionOverlay{}, false
}

func (m Model) notifications() (protocol.Notifications, bool) {
	for _, payload := range m.chrome {
		if payload.Notifications.Visible || len(payload.Notifications.Items) > 0 {
			return payload.Notifications, true
		}
	}
	return protocol.Notifications{}, false
}

func (m Model) bottomPanel() (protocol.BottomPanel, bool) {
	for _, payload := range m.chrome {
		if payload.Bottom.Visible {
			return payload.Bottom, true
		}
	}
	return protocol.BottomPanel{}, false
}

func (m Model) extensionPanel() (protocol.ExtensionPanel, bool) {
	for _, payload := range m.chrome {
		if len(payload.Extensions.Panels) > 0 {
			return payload.Extensions, true
		}
	}
	return protocol.ExtensionPanel{}, false
}

// Select the same visible provider as the BEAM and macOS, without building or sorting a list.
func selectedSidebar(sidebars protocol.Sidebars) *protocol.Sidebar {
	var focused, visible *protocol.Sidebar
	for i := range sidebars.Items {
		item := &sidebars.Items[i]
		if !item.Visible {
			continue
		}
		if item.ID == sidebars.ActiveID {
			return item
		}
		if item.Focused && (focused == nil || item.Order > focused.Order) {
			focused = item
		}
		if visible == nil || item.Order > visible.Order {
			visible = item
		}
	}
	if focused != nil {
		return focused
	}
	return visible
}

func (m Model) observatory() (protocol.Observatory, bool) {
	// Observatory has its own BEAM placement, not a terminal left column.
	if _, hasMetadata := m.chrome[generated.OPGuiSidebars]; hasMetadata {
		if m.layout.sidebar == nil || m.layout.sidebar.SemanticKind != "observatory" {
			return protocol.Observatory{}, false
		}
	}
	payload := m.chrome[generated.OPGuiObservatory]
	return payload.Observatory, payload.Observatory.Visible || len(payload.Observatory.Nodes) > 0
}

func (m Model) agentContext() (protocol.AgentContext, bool) {
	for _, payload := range m.chrome {
		if payload.AgentContext.Visible || payload.AgentContext.Task != "" {
			return payload.AgentContext, true
		}
	}
	return protocol.AgentContext{}, false
}

func (m Model) agentChat() (protocol.AgentChat, bool) {
	for _, payload := range m.chrome {
		if payload.AgentChat.Visible {
			return payload.AgentChat, true
		}
	}
	return protocol.AgentChat{}, false
}

func (m Model) agentChatVisible() bool {
	chat, ok := m.agentChat()
	return ok && chat.Visible
}

func (m Model) editTimeline() (protocol.EditTimeline, bool) {
	for _, payload := range m.chrome {
		if payload.Timeline.Visible {
			return payload.Timeline, true
		}
	}
	return protocol.EditTimeline{}, false
}

func (m Model) emptyState() (protocol.EmptyState, bool) {
	for _, payload := range m.chrome {
		if payload.EmptyState.Visible {
			return payload.EmptyState, true
		}
	}
	return protocol.EmptyState{}, false
}

func (m Model) splitSeparators() (protocol.SplitSeparators, bool) {
	for _, payload := range m.chrome {
		if len(payload.Splits.Verticals) > 0 || len(payload.Splits.Horizontals) > 0 {
			return payload.Splits, true
		}
	}
	return protocol.SplitSeparators{}, false
}
