package protocol

import (
	"fmt"

	"github.com/getminga/minga/go/tui/internal/generated"
)

func decodeChrome(payload []byte) (ChromePayload, bool, error) {
	opcode := payload[0]
	chrome := ChromePayload{Opcode: opcode, Name: opcodeName(opcode), Bytes: len(payload)}

	switch opcode {
	case generated.OPGuiMinibuffer:
		chrome.Mini, chrome.Summary, chrome.Bytes = decodeMinibuffer(payload)
	case generated.OPGuiCompletion:
		chrome.Complete, chrome.Summary, chrome.Bytes = decodeCompletion(payload)
	case generated.OPGuiWhichKey:
		chrome.Which, chrome.Summary, chrome.Bytes = decodeWhichKey(payload)
	case generated.OPGuiPicker:
		var err error
		chrome.Picker, chrome.Summary, chrome.Bytes, err = decodePicker(payload)
		if err != nil {
			return ChromePayload{}, true, err
		}
	case generated.OPGuiActMenu:
		size := payloadLen32Size(payload)
		if size == 0 {
			return ChromePayload{}, true, fmt.Errorf("malformed gui_act_menu: truncated payload")
		}
		menu, end, err := generated.DecodeGuiActMenuFields(payload, 5, size)
		if err != nil {
			return ChromePayload{}, true, fmt.Errorf("malformed gui_act_menu: %w", err)
		}
		if end != size || menu.Visible > 1 || menu.Role > 2 || menu.BoundKeys > 1 || len(menu.Lead) > 2 ||
			(menu.Visible == 1 && menu.OfferID == 0) {
			return ChromePayload{}, true, fmt.Errorf("malformed gui_act_menu: invalid offer, flags, or trailing data")
		}
		chrome.ActMenu, chrome.Summary, chrome.Bytes = menu, menu.Title, size
	case generated.OPGuiPickerPreview:
		chrome.Preview, chrome.Summary, chrome.Bytes = decodePickerPreview(payload)
	case generated.OPGuiFileTree:
		chrome.Tree, chrome.Summary, chrome.Bytes = decodeFileTree(payload)
	case generated.OPGuiStatusBar:
		var err error
		chrome.Status, chrome.Summary, chrome.Bytes, err = decodeStatus(payload)
		if err != nil {
			return ChromePayload{}, true, err
		}
	case generated.OPGuiTheme:
		chrome.Theme, chrome.Summary, chrome.Bytes = decodeTheme(payload)
	case generated.OPGuiGitStatus:
		chrome.Git, chrome.Summary, chrome.Bytes = decodeGitStatus(payload)
	case generated.OPGuiSearchState:
		chrome.Search, chrome.Summary, chrome.Bytes = decodeSearchState(payload)
	case generated.OPGuiHoverPopup:
		chrome.Hover, chrome.Summary, chrome.Bytes = decodeHoverPopup(payload)
	case generated.OPGuiHoverAction:
		chrome.HoverAction, chrome.Summary, chrome.Bytes = decodeHoverAction(payload)
	case generated.OPGuiSignatureHelp:
		chrome.Signature, chrome.Summary, chrome.Bytes = decodeSignatureHelp(payload)
	case generated.OPGuiFloatPopup:
		chrome.Float, chrome.Summary, chrome.Bytes = decodeFloatPopup(payload)
	case generated.OPGuiExtensionOverlay:
		chrome.Overlay, chrome.Summary, chrome.Bytes = decodeExtensionOverlay(payload)
	case generated.OPGuiNotifications:
		chrome.Notifications, chrome.Summary, chrome.Bytes = decodeNotifications(payload)
	case generated.OPGuiExtensionPanel:
		chrome.Extensions, chrome.Summary, chrome.Bytes = decodeExtensionPanel(payload)
	case generated.OPGuiSidebars:
		chrome.Sidebars, chrome.Summary, chrome.Bytes = decodeSidebars(payload)
	case generated.OPGuiObservatory:
		chrome.Observatory, chrome.Summary, chrome.Bytes = decodeObservatory(payload)
	case generated.OPGuiAgentChat:
		chrome.AgentChat, chrome.Summary, chrome.Bytes = decodeAgentChat(payload)
	case generated.OPGuiAgentHelp:
		var err error
		chrome.AgentHelp, chrome.Bytes, err = decodeAgentHelp(payload)
		if err != nil {
			return ChromePayload{}, true, err
		}
		chrome.Summary = "agent help"
	case generated.OPGuiAgentQueue:
		size := payloadLen32Size(payload)
		if size == 0 {
			return ChromePayload{}, true, fmt.Errorf("malformed gui_agent_queue: truncated payload")
		}
		queue, end, err := generated.DecodeGuiAgentQueueFields(payload, 5, size)
		if err != nil {
			return ChromePayload{}, true, fmt.Errorf("malformed gui_agent_queue: %w", err)
		}
		if end != size || queue.Visible > 1 || queue.Focused > 1 {
			return ChromePayload{}, true, fmt.Errorf("malformed gui_agent_queue: invalid flag or trailing data")
		}
		for _, rows := range [2][]generated.AgentQueueRow{queue.Pending, queue.Removed} {
			for _, row := range rows {
				if row.ID == 0 || row.Revision == 0 || row.Kind > 1 {
					return ChromePayload{}, true, fmt.Errorf("malformed gui_agent_queue: invalid row")
				}
			}
		}
		chrome.AgentQueue, chrome.Summary, chrome.Bytes = queue, "agent queue", size
	case generated.OPGuiSubagentPeek:
		size := payloadLen32Size(payload)
		if size == 0 {
			return ChromePayload{}, true, fmt.Errorf("malformed subagent peek: truncated payload")
		}
		peek, end, err := generated.DecodeGuiSubagentPeekFields(payload, 5, size)
		if err != nil {
			return ChromePayload{}, true, fmt.Errorf("malformed subagent peek: %w", err)
		}
		if end != size || len(peek.Panes) > 1 {
			return ChromePayload{}, true, fmt.Errorf("malformed subagent peek: invalid panes or trailing data")
		}
		for _, pane := range peek.Panes {
			if peek.ParentWindowID == 0 || pane.WindowID == 0 || pane.Token == "" ||
				pane.Index == 0 || int(pane.Index) > len(pane.Siblings) ||
				pane.Siblings[pane.Index-1].Token != pane.Token {
				return ChromePayload{}, true, fmt.Errorf("malformed subagent peek: invalid target")
			}
		}
		chrome.SubagentPeek, chrome.Summary, chrome.Bytes = peek, "subagent peek", size
	case generated.OPGuiAgentTranscript, generated.OPGuiSubagentPeekTranscript:
		chrome.AgentTranscript, chrome.Summary, chrome.Bytes = decodeAgentTranscript(payload)
	case generated.OPGuiEditTimeline:
		chrome.Timeline, chrome.Summary, chrome.Bytes = decodeEditTimeline(payload)
	case generated.OPGuiTasksDrawer:
		size := payloadLen32Size(payload)
		if size == 0 {
			return ChromePayload{}, true, fmt.Errorf("malformed gui_tasks_drawer: truncated payload")
		}
		drawer, _, err := generated.DecodeGuiTasksDrawerFields(payload, 5, size)
		if err != nil {
			return ChromePayload{}, true, err
		}
		chrome.TasksDrawer, chrome.Summary, chrome.Bytes = drawer, "tasks drawer", size
	case generated.OPGuiDiagnosticsDrawer:
		size := payloadLen32Size(payload)
		if size == 0 {
			return ChromePayload{}, true, fmt.Errorf("malformed diagnostics drawer: truncated payload")
		}
		drawer, end, err := generated.DecodeGuiDiagnosticsDrawerFields(payload, 5, size)
		if err != nil {
			return ChromePayload{}, true, err
		}
		if end != size || drawer.ReplaceRows > 1 || drawer.ReplaceRows == 0 && len(drawer.Rows) != 0 {
			return ChromePayload{}, true, fmt.Errorf("malformed diagnostics drawer: invalid row update")
		}
		var last uint64
		for _, row := range drawer.Rows {
			if row.ID <= last || row.Severity < 1 || row.Severity > 4 {
				return ChromePayload{}, true, fmt.Errorf("malformed diagnostics drawer: invalid row")
			}
			last = row.ID
		}
		chrome.DiagnosticsDrawer, chrome.Summary, chrome.Bytes = drawer, "diagnostics drawer", size
	case generated.OPGuiQuickfixDrawer:
		size := payloadLen32Size(payload)
		if size == 0 {
			return ChromePayload{}, true, fmt.Errorf("malformed quickfix drawer: truncated payload")
		}
		drawer, end, err := generated.DecodeGuiQuickfixDrawerFields(payload, 5, size)
		if err != nil {
			return ChromePayload{}, true, err
		}
		if end != size || drawer.ReplaceRows > 1 || drawer.ReplaceRows == 0 && len(drawer.Rows) != 0 {
			return ChromePayload{}, true, fmt.Errorf("malformed quickfix drawer: invalid row update")
		}
		chrome.QuickfixDrawer, chrome.Summary, chrome.Bytes = drawer, "quickfix drawer", size
	case generated.OPGuiTaskReview:
		review, size, err := decodeTaskReview(payload)
		if err != nil {
			return ChromePayload{}, true, err
		}
		chrome.TaskReview, chrome.Summary, chrome.Bytes = review, "task review", size
	case generated.OPGuiOutputDrawer:
		drawer, size, err := decodeOutputDrawer(payload)
		if err != nil {
			return ChromePayload{}, true, err
		}
		chrome.OutputDrawer, chrome.Summary, chrome.Bytes = drawer, "output drawer", size
	case generated.OPGuiGutterSep:
		chrome.Gutter, chrome.Summary, chrome.Bytes = decodeGutterSeparator(payload)
	case generated.OPGuiCursorline:
		chrome.CursorlineChrome, chrome.Summary, chrome.Bytes = decodeCursorlineChrome(payload)
	case generated.OPGuiGutter:
		chrome.WindowGutter, chrome.Summary, chrome.Bytes = decodeGutter(payload)
	case generated.OPGuiIndentGuides:
		chrome.IndentGuides, chrome.Summary, chrome.Bytes = decodeIndentGuides(payload)
	case generated.OPGuiFileTreeSelection:
		chrome.FileTreeSelection, chrome.Summary, chrome.Bytes = decodeFileTreeSelection(payload)
	case generated.OPGuiCompletionSelection:
		chrome.CompletionSelection, chrome.Summary, chrome.Bytes = decodeCompletionSelection(payload)
	case generated.OPGuiPickerSelection:
		chrome.PickerSelection, chrome.Summary, chrome.Bytes = decodePickerSelection(payload)
	case generated.OPGuiFocusOwner:
		size := payloadLen16Size(payload)
		if size != 13 {
			return ChromePayload{}, true, fmt.Errorf("malformed gui_focus_owner: expected 10-byte payload")
		}
		owner, _, err := generated.DecodeGuiFocusOwnerFields(payload, 3, size)
		if err != nil {
			return ChromePayload{}, true, err
		}
		chrome.FocusOwner, chrome.Summary, chrome.Bytes = owner, "committed focus owner", size
	case generated.OPGuiSplitSeparators:
		var err error
		chrome.Splits, chrome.Summary, chrome.Bytes, err = decodeSplitSeparators(payload)
		if err != nil {
			return ChromePayload{}, true, err
		}
	case generated.OPGuiSurfaceLayout:
		chrome.Placements, chrome.Summary, chrome.Bytes = decodeSurfaceLayout(payload)
	case generated.OPGuiEmptyState:
		chrome.EmptyState, chrome.Summary, chrome.Bytes = decodeEmptyState(payload)
	default:
		return ChromePayload{}, false, nil
	}

	return chrome, true, nil
}
