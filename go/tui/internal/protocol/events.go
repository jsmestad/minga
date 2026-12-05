package protocol

import (
	"encoding/binary"
	"unicode/utf8"

	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/terminal"
)

const (
	ModShift byte = 0x01
	ModCtrl  byte = 0x02
	ModAlt   byte = 0x04
	ModSuper byte = 0x08
)

// Mouse event types for the eventType byte of EncodeMouseEvent, matching the
// BEAM's decode_mouse_event_type (frontend/protocol.ex) and the macOS encoder
// (ProtocolConstants.swift). The BEAM treats a held-button drag (MouseDrag)
// and a free-pointer motion (MouseMotion) differently: only MouseDrag extends
// a selection; MouseMotion drives hover. The frontend must send the correct one.
const (
	MousePress   byte = 0x00
	MouseRelease byte = 0x01
	MouseMotion  byte = 0x02
	MouseDrag    byte = 0x03
)

const (
	TextPresentationDiscarded byte = 0
	TextPresentationActive    byte = 1
)

// Log levels for EncodeLogMessage, matching the BEAM's decode_log_level.
const (
	LogLevelErr   byte = 0
	LogLevelWarn  byte = 1
	LogLevelInfo  byte = 2
	LogLevelDebug byte = 3
)

// EncodeLogMessage encodes a log_message event so the BEAM routes renderer
// diagnostics into Minga's *Messages* buffer, matching the Zig renderer.
// Wire format: <0x60, level:u8, msg_len:u16, msg>. The message is truncated to
// the u16 length ceiling.
func EncodeLogMessage(level byte, msg string) []byte {
	if len(msg) > 0xFFFF {
		msg = msg[:0xFFFF]
	}
	out := make([]byte, 0, 4+len(msg))
	out = append(out, generated.OPLogMessage, level, byte(len(msg)>>8), byte(len(msg)))
	return append(out, msg...)
}

func EncodeReady(width, height uint16) []byte {
	return []byte{
		generated.OPReady,
		byte(width >> 8), byte(width),
		byte(height >> 8), byte(height),
		2,          // capability format version
		20,         // original 7 fields plus resource-policy tail
		0,          // frontend_type: tui
		2,          // color_depth: rgb
		1,          // unicode_width: unicode_15
		0,          // image_support: none
		0,          // float_support: emulated
		0,          // text_rendering: monospace
		1,          // semantic_ui: true
		1,          // resource_policy_version
		4, 0, 0, 0, // max_frame_bytes: 64 MiB, enforced by ReadPacket
		0, 0, 0, 0, // max_frame_commands: unadvertised
		0, 0, 0, 0, // max_window_rows: unadvertised
		// protocol_version (u16): the wire contract this frontend was generated
		// against. The BEAM rejects a mismatch with an explicit protocol_error.
		byte(generated.ProtocolVersion >> 8), byte(generated.ProtocolVersion),
	}
}

// EncodeFrontendForeground encodes whether the terminal has the window focus: 1 in the foreground, 0 in the background.
func EncodeFrontendForeground(foreground bool) []byte {
	if foreground {
		return []byte{generated.OPFrontendForeground, 1}
	}
	return []byte{generated.OPFrontendForeground, 0}
}

// EncodeTerminalReport encodes the frontend's complete report of its host terminal's features.
// Wire format: <0x62, body_len:u16, count:u8, count x (feature:u8, status:u8)>.
// The capabilities value is the only input, so the report cannot say anything the frontend does not act on.
func EncodeTerminalReport(capabilities terminal.Capabilities) []byte {
	entries := capabilities.Entries()
	bodyLen := 1 + 3*len(entries)
	out := make([]byte, 0, 3+bodyLen)
	out = append(out, generated.OPTerminalReport, byte(bodyLen>>8), byte(bodyLen), byte(len(entries)))
	for _, entry := range entries {
		out = append(out, byte(entry.Feature), byte(entry.Status), byte(entry.Source))
	}
	return out
}

func EncodeResize(width, height uint16) []byte {
	return []byte{generated.OPResize, byte(width >> 8), byte(width), byte(height >> 8), byte(height)}
}

// EncodeRequestKeyframe asks the BEAM to manually retry with a full keyframe.
// Automatic invalidation recovery uses frame_rejected alone; emitting both would
// advance the BEAM recovery generation twice. last_good_frame_seq is the last
// frame the frontend committed cleanly (informational under single-client scope;
// the BEAM forces the next frame full regardless). Wire format: fixed:5 =
// opcode(1) + last_good_frame_seq(u32), matching protocol.ex decode_event/1.
func EncodeRequestKeyframe(lastGoodFrameSeq, generation uint32) []byte {
	return []byte{
		generated.OPRequestKeyframe,
		byte(lastGoodFrameSeq >> 24), byte(lastGoodFrameSeq >> 16), byte(lastGoodFrameSeq >> 8), byte(lastGoodFrameSeq),
		byte(generation >> 24), byte(generation >> 16), byte(generation >> 8), byte(generation),
	}
}

const (
	RejectTruncation             byte = 1
	RejectCommitSequence         byte = 2
	RejectFrameSequence          byte = 3
	RejectBaseSequence           byte = 4
	RejectMissingTheme           byte = 5
	RejectIncompleteTheme        byte = 6
	RejectMissingWindowReference byte = 7
	RejectWindowEpoch            byte = 8
	RejectInvalidRetainedRows    byte = 9
	RejectMissingFont            byte = 10
	RejectTranscriptDesync       byte = 11
	RejectDecodeFailure          byte = 12
	RejectOutOfTransaction       byte = 13
	RejectInvalidRowSplice       byte = byte(generated.FrameRejectionReasonInvalidRowSplice)
	RejectResourcePolicy         byte = byte(generated.FrameRejectionReasonResourcePolicy)
)

// RejectionDisposition is generated from the shared schema vocabulary.
type RejectionDisposition = generated.FrameRejectionDisposition

const (
	DispositionRetryable = generated.FrameRejectionDispositionRetryableRecovery
	DispositionTargeted  = generated.FrameRejectionDispositionTargetedReplacement
	DispositionAdapted   = generated.FrameRejectionDispositionAdaptedRetry
	DispositionTerminal  = generated.FrameRejectionDispositionTerminalFrontendFailure
)

func EncodeFrameApplied(generation, frameSeq uint32) []byte {
	return encodeFrameStatus(generated.OPFrameApplied, generation, frameSeq)
}

func EncodeFrameRejected(generation, frameSeq, lastApplied uint32, reason byte, disposition RejectionDisposition) []byte {
	out := encodeFrameStatus(generated.OPFrameRejected, generation, frameSeq)
	out = append(out, byte(lastApplied>>24), byte(lastApplied>>16), byte(lastApplied>>8), byte(lastApplied), reason, byte(disposition))
	return out
}

// DefaultRejectionDisposition makes deterministic resource-policy failure terminal.
func DefaultRejectionDisposition(reason byte) RejectionDisposition {
	if reason == RejectResourcePolicy {
		return DispositionTerminal
	}
	return DispositionRetryable
}

func EncodeWindowRefMiss(generation, frameSeq, lastApplied uint32, windowID uint16) []byte {
	out := encodeFrameStatus(generated.OPWindowRefMiss, generation, frameSeq)
	return append(out, byte(lastApplied>>24), byte(lastApplied>>16), byte(lastApplied>>8), byte(lastApplied), byte(windowID>>8), byte(windowID))
}

func encodeFrameStatus(op byte, generation, frameSeq uint32) []byte {
	return []byte{op,
		byte(generation >> 24), byte(generation >> 16), byte(generation >> 8), byte(generation),
		byte(frameSeq >> 24), byte(frameSeq >> 16), byte(frameSeq >> 8), byte(frameSeq),
	}
}

// EncodeKeyPress encodes a key press carrying a u32 input correlation sequence
// (ticket #2215) appended after the modifiers byte. The BEAM echoes the sequence
// on commit_frame so the frontend can resolve an end-to-end keystroke-to-write
// latency sample. A sequence of 0 means "no correlation".
func EncodeKeyPress(codepoint rune, modifiers byte, seq uint32) []byte {
	value := uint32(codepoint)
	return []byte{
		generated.OPKeyPress,
		byte(value >> 24), byte(value >> 16), byte(value >> 8), byte(value),
		modifiers,
		byte(seq >> 24), byte(seq >> 16), byte(seq >> 8), byte(seq),
	}
}

// KeyPressIdentity returns the codepoint and modifiers of an encoded key_press packet, the pair the BEAM resolves in a keymap scope.
// It reports false for any other packet, such as paste text.
func KeyPressIdentity(packet []byte) (uint32, byte, bool) {
	if len(packet) < 6 || packet[0] != generated.OPKeyPress {
		return 0, 0, false
	}
	return binary.BigEndian.Uint32(packet[1:5]), packet[5], true
}

// PickerFit reports how many result rows the picker list of one picker generation shows.
type PickerFit struct {
	Generation uint32
	Rows       uint16
}

// EncodeGUIPickerFit encodes a picker_fit gui_action: generation(u32) + rows(u16).
// The BEAM pages the picker by Rows, so the count must be the rows this frontend draws.
func EncodeGUIPickerFit(fit PickerFit) []byte {
	out := make([]byte, 8)
	out[0], out[1] = generated.OPGuiAction, generated.GUIActionPickerFit
	binary.BigEndian.PutUint32(out[2:6], fit.Generation)
	binary.BigEndian.PutUint16(out[6:8], fit.Rows)
	return out
}

// EncodeComposerKeyPress keeps the physical key and echoes its displayed composer offer.
func EncodeComposerKeyPress(codepoint rune, modifiers byte, seq uint32, offer uint64) []byte {
	var packet [18]byte
	packet[0] = generated.OPKeyPress
	binary.BigEndian.PutUint32(packet[1:], uint32(codepoint))
	packet[5] = modifiers
	binary.BigEndian.PutUint32(packet[6:], seq)
	binary.BigEndian.PutUint64(packet[10:], offer)
	return packet[:]
}

func EncodeMouseEvent(row, col int16, button, mods, eventType, clickCount byte) []byte {
	return []byte{
		generated.OPMouseEvent,
		byte(uint16(row) >> 8), byte(row),
		byte(uint16(col) >> 8), byte(col),
		button,
		mods,
		eventType,
		clickCount,
	}
}

const NoTerminalCaretRow uint16 = 0xffff

func EncodeEditorTextEvent(windowID uint16, presentationID uint64, rowIndex uint32, rowID uint64, utf16Offset uint32, button, mods, eventType, clickCount byte, scrollX, scrollY int8, anchorRow, anchorCol, terminalCaretRow uint16) []byte {
	return []byte{
		generated.OPEditorTextEvent,
		byte(windowID >> 8), byte(windowID),
		byte(presentationID >> 56), byte(presentationID >> 48), byte(presentationID >> 40), byte(presentationID >> 32),
		byte(presentationID >> 24), byte(presentationID >> 16), byte(presentationID >> 8), byte(presentationID),
		byte(rowIndex >> 24), byte(rowIndex >> 16), byte(rowIndex >> 8), byte(rowIndex),
		byte(rowID >> 56), byte(rowID >> 48), byte(rowID >> 40), byte(rowID >> 32),
		byte(rowID >> 24), byte(rowID >> 16), byte(rowID >> 8), byte(rowID),
		byte(utf16Offset >> 24), byte(utf16Offset >> 16), byte(utf16Offset >> 8), byte(utf16Offset),
		button, mods, eventType, clickCount, byte(scrollX), byte(scrollY),
		byte(anchorRow >> 8), byte(anchorRow), byte(anchorCol >> 8), byte(anchorCol),
		byte(terminalCaretRow >> 8), byte(terminalCaretRow),
	}
}

func EncodeTextPresentationState(windowID uint16, presentationID uint64, state byte) []byte {
	return []byte{
		generated.OPTextPresentationState,
		byte(windowID >> 8), byte(windowID),
		byte(presentationID >> 56), byte(presentationID >> 48), byte(presentationID >> 40), byte(presentationID >> 32),
		byte(presentationID >> 24), byte(presentationID >> 16), byte(presentationID >> 8), byte(presentationID),
		state,
	}
}

// EncodeGUIFileTreeDrop encodes a file_tree_drop action. Wire format:
// <gui_action, 0x40, target_index:u16, target_path_hash:u32, target_kind:u8,
// modifiers:u8, target_id(string16), target_path(string16), source_count:u16,
// source_paths(string16)..., generation:u32>. target_kind is 1 for a directory, 0 for a file.
// The BEAM validates the drop against its own tree by re-hashing the target
// path, so target_path_hash must be the per-row hash the BEAM emitted for the
// target row (FileTreeRow.PathHash), and target_id/target_path must match that
// row. Mirrors the macOS encoder (ProtocolEncoder.swift sendFileTreeDrop) and
// the BEAM decoder (gui.ex decode_file_tree_drop).
func EncodeGUIFileTreeDrop(targetIndex uint16, targetPathHash uint32, targetIsDir bool, modifiers byte, targetID, targetPath string, sourcePaths []string, generation uint32) []byte {
	out := []byte{generated.OPGuiAction, generated.GUIActionFileTreeDrop}
	out = append(out, byte(targetIndex>>8), byte(targetIndex))
	out = append(out, byte(targetPathHash>>24), byte(targetPathHash>>16), byte(targetPathHash>>8), byte(targetPathHash))
	if targetIsDir {
		out = append(out, 1)
	} else {
		out = append(out, 0)
	}
	out = append(out, modifiers)
	out = appendString16(out, targetID)
	out = appendString16(out, targetPath)
	count := len(sourcePaths)
	if count > 0xFFFF {
		count = 0xFFFF
	}
	out = append(out, byte(count>>8), byte(count))
	for _, path := range sourcePaths[:count] {
		out = appendString16(out, path)
	}
	out = append(out, byte(generation>>24), byte(generation>>16), byte(generation>>8), byte(generation))
	return out
}

func EncodeGUIExecuteCommand(command string) []byte {
	payload := []byte(command)
	if len(payload) > 65535 {
		payload = payload[:65535]
	}
	out := []byte{generated.OPGuiAction, generated.GUIActionExecuteCommand, byte(len(payload) >> 8), byte(len(payload))}
	return append(out, payload...)
}

// EncodeGUIWhichKeyPress presses a which-key row's key while the panel on path is still open (docs/GUI_PROTOCOL.md).
func EncodeGUIWhichKeyPress(path string, codepoint uint32, modifiers byte) []byte {
	out := append([]byte{generated.OPGuiAction, generated.GUIActionWhichKeyPress}, encodeString16(path)...)
	out = binary.BigEndian.AppendUint32(out, codepoint)
	return append(out, modifiers)
}

// EncodeGUIWhichKeyBack goes back up the which-key breadcrumb to the crumb on path.
func EncodeGUIWhichKeyBack(path string) []byte {
	return append([]byte{generated.OPGuiAction, generated.GUIActionWhichKeyBack}, encodeString16(path)...)
}

func encodeString16(value string) []byte {
	payload := []byte(value)
	if len(payload) > 65535 {
		payload = payload[:65535]
	}
	return append([]byte{byte(len(payload) >> 8), byte(len(payload))}, payload...)
}

// EncodeGUITasksDrawerAction identifies a clicked row and its displayed approval, if any.
func EncodeGUITasksDrawerAction(rowID, action string, offer uint64, targetVisible bool) []byte {
	if len(rowID) > 255 || len(action) == 0 || len(action) > 255 {
		return nil
	}
	out := make([]byte, 12, 13+len(rowID)+len(action))
	out[0], out[1], out[11] = generated.OPGuiAction, generated.GUIActionTasksDrawerAction, byte(len(rowID))
	if targetVisible {
		out[2] = 2
	}
	binary.BigEndian.PutUint64(out[3:11], offer)
	out = append(out, rowID...)
	out = append(out, byte(len(action)))
	return append(out, action...)
}

// EncodeGUITasksDrawerKey carries the raw key and the displayed offer for the BEAM to resolve.
func EncodeGUITasksDrawerKey(codepoint uint32, modifiers byte, offer uint64, targetVisible bool) []byte {
	packet := [16]byte{generated.OPGuiAction, generated.GUIActionTasksDrawerAction, 1}
	if targetVisible {
		packet[2] |= 2
	}
	binary.BigEndian.PutUint64(packet[3:11], offer)
	binary.BigEndian.PutUint32(packet[11:15], codepoint)
	packet[15] = modifiers
	return packet[:]
}

// EncodeGUIDiagnosticsDrawerAction targets the offer the user clicked and, for a visit, its exact row.
func EncodeGUIDiagnosticsDrawerAction(offer uint64, kind byte, row uint64) []byte {
	packet := [19]byte{generated.OPGuiAction, generated.GUIActionDiagnosticsDrawerAction}
	binary.BigEndian.PutUint64(packet[2:10], offer)
	packet[10] = kind
	binary.BigEndian.PutUint64(packet[11:19], row)
	return packet[:]
}

// EncodeGUIQuickfixDrawerAction targets the offered quickfix list and, for a visit, the row id (its index plus one).
func EncodeGUIQuickfixDrawerAction(offer uint64, kind byte, row uint32) []byte {
	packet := [15]byte{generated.OPGuiAction, generated.GUIActionQuickfixDrawerAction}
	binary.BigEndian.PutUint64(packet[2:10], offer)
	packet[10] = kind
	binary.BigEndian.PutUint32(packet[11:15], row)
	return packet[:]
}

type OutputDrawerAction byte

const (
	OutputClose OutputDrawerAction = iota
	OutputVisit
	OutputToggleLevel
	OutputToggleSubsystem
	OutputQuery
	OutputResetFilters
	OutputScrolledAway
	OutputLatest
	OutputResize
	OutputSelect
	OutputOpenQuery
	OutputOpenLevels
	OutputOpenSubsystems
	OutputObserveViewport
)

// EncodeGUIOutputDrawerAction addresses the exact offer and stream. Row
// actions carry a retained ID, never a path or a position in the viewport.
func EncodeGUIOutputDrawerAction(offer uint64, stream uint32, action OutputDrawerAction, value uint32, query string) []byte {
	if offer == 0 || stream == 0 {
		return nil
	}
	size := 15
	switch action {
	case OutputClose, OutputResetFilters, OutputLatest, OutputOpenQuery, OutputOpenLevels, OutputOpenSubsystems:
	case OutputVisit, OutputSelect:
		if value == 0 {
			return nil
		}
		size += 4
	case OutputToggleLevel, OutputToggleSubsystem, OutputResize:
		if action == OutputToggleLevel && value >= OutputLevelCount ||
			action == OutputToggleSubsystem && value >= OutputSubsystemCount ||
			action == OutputResize && (value == 0 || value > 100) {
			return nil
		}
		size++
	case OutputQuery:
		if len(query) > 65535 || !utf8.ValidString(query) {
			return nil
		}
		size += 2 + len(query)
	default:
		return nil
	}
	packet := make([]byte, size)
	packet[0], packet[1] = generated.OPGuiAction, generated.GUIActionOutputDrawerAction
	binary.BigEndian.PutUint64(packet[2:10], offer)
	binary.BigEndian.PutUint32(packet[10:14], stream)
	packet[14] = byte(action)
	switch action {
	case OutputVisit, OutputSelect:
		binary.BigEndian.PutUint32(packet[15:], value)
	case OutputToggleLevel, OutputToggleSubsystem, OutputResize:
		packet[15] = byte(value)
	case OutputQuery:
		binary.BigEndian.PutUint16(packet[15:17], uint16(len(query)))
		copy(packet[17:], query)
	}
	return packet
}

// EncodeOutputViewport reports a measured top row or requests a local wheel hold.
// The stamp is the scroll sequence for a hold and the observed resume generation otherwise.
func EncodeOutputViewport(offer uint64, stream uint32, action OutputDrawerAction, row, stamp uint32) []byte {
	if offer == 0 || stream == 0 || row == 0 ||
		(action != OutputScrolledAway && action != OutputObserveViewport) ||
		(action == OutputScrolledAway && stamp == 0) {
		return nil
	}
	var packet [23]byte
	packet[0], packet[1] = generated.OPGuiAction, generated.GUIActionOutputDrawerAction
	binary.BigEndian.PutUint64(packet[2:10], offer)
	binary.BigEndian.PutUint32(packet[10:14], stream)
	packet[14] = byte(action)
	binary.BigEndian.PutUint32(packet[15:19], row)
	binary.BigEndian.PutUint32(packet[19:23], stamp)
	return packet[:]
}

// EncodeGUIActMenuAction activates a displayed action, or dismisses its offer when id is zero.
func EncodeGUIActMenuAction(offer uint64, id uint16) []byte {
	packet := [12]byte{generated.OPGuiAction, generated.GUIActionActMenuAction}
	binary.BigEndian.PutUint64(packet[2:10], offer)
	binary.BigEndian.PutUint16(packet[10:], id)
	return packet[:]
}

func EncodeGUIBoundActMenuAction(offer uint64, id uint16, targetVisible bool) []byte {
	packet := [13]byte{generated.OPGuiAction, generated.GUIActionActMenuAction}
	binary.BigEndian.PutUint64(packet[2:10], offer)
	binary.BigEndian.PutUint16(packet[10:12], id)
	if targetVisible {
		packet[12] = 1
	}
	return packet[:]
}

// EncodeGUIActMenuKey carries the raw binding with the Tasks menu that was shown.
func EncodeGUIActMenuKey(offer uint64, cp uint32, modifiers uint8, targetVisible bool) []byte {
	packet := [16]byte{generated.OPGuiAction, generated.GUIActionActMenuAction}
	binary.BigEndian.PutUint64(packet[2:10], offer)
	binary.BigEndian.PutUint32(packet[10:14], cp)
	packet[14] = modifiers
	if targetVisible {
		packet[15] = 1
	}
	return packet[:]
}

// EncodeGUIActMenuFilterText forwards the whole text to the exact displayed filter.
func EncodeGUIActMenuFilterText(offer uint64, text string) []byte {
	packet := make([]byte, 15+len(text))
	packet[0], packet[1] = generated.OPGuiAction, generated.GUIActionActMenuAction
	binary.BigEndian.PutUint64(packet[2:10], offer)
	packet[10] = 0xff
	binary.BigEndian.PutUint32(packet[11:15], uint32(len(text)))
	copy(packet[15:], text)
	return packet
}

// EncodeGUIReviewRibbonAct names the exact authored head; the screen point is only its popup anchor.
func EncodeGUIReviewRibbonAct(windowID uint16, revision uint64, head AuthoredGutterRegion, screenRow, screenCol uint16) []byte {
	packet := [33]byte{generated.OPGuiAction, generated.GUIActionReviewRibbonAct}
	binary.BigEndian.PutUint16(packet[2:4], windowID)
	binary.BigEndian.PutUint64(packet[4:12], revision)
	packet[12] = head.Role // Pending and deletion are wire kinds 0 and 1.
	binary.BigEndian.PutUint64(packet[13:21], head.Unit)
	binary.BigEndian.PutUint32(packet[21:25], head.FirstLine)
	binary.BigEndian.PutUint32(packet[25:29], head.FirstColumn)
	binary.BigEndian.PutUint16(packet[29:31], screenRow)
	binary.BigEndian.PutUint16(packet[31:], screenCol)
	return packet[:]
}

func EncodeGUIActMenuPickerTarget(generation, id uint32) []byte {
	packet := [11]byte{generated.OPGuiAction, generated.GUIActionActMenuTarget, 0}
	binary.BigEndian.PutUint32(packet[3:7], generation)
	binary.BigEndian.PutUint32(packet[7:], id)
	return packet[:]
}

func EncodeGUIActMenuFoldTarget(windowID uint16, generation uint64, line uint32) []byte {
	packet := [17]byte{generated.OPGuiAction, generated.GUIActionActMenuTarget, 1}
	binary.BigEndian.PutUint16(packet[3:5], windowID)
	binary.BigEndian.PutUint64(packet[5:13], generation)
	binary.BigEndian.PutUint32(packet[13:], line)
	return packet[:]
}

func EncodeGUIActMenuFileTreeTarget(generation uint64, id string) []byte {
	packet := make([]byte, 3, 13+len(id))
	packet[0], packet[1], packet[2] = generated.OPGuiAction, generated.GUIActionActMenuTarget, 2
	packet = binary.BigEndian.AppendUint64(packet, generation)
	return appendString16(packet, id)
}

func EncodeGUIActMenuAgentApprovalTarget(target AgentApprovalTarget) []byte {
	if !target.Valid() {
		return nil
	}
	out := make([]byte, 3, 9+len(target.SessionID)+len(target.RequestID)+len(target.ToolCallID))
	out[0], out[1], out[2] = generated.OPGuiAction, generated.GUIActionActMenuTarget, 3
	return appendAgentApprovalTarget(out, target)
}

func EncodeGUIActMenuTasksTarget(id string, offer uint64) []byte {
	out := make([]byte, 3, 13+len(id))
	out[0], out[1], out[2] = generated.OPGuiAction, generated.GUIActionActMenuTarget, 4
	return binary.BigEndian.AppendUint64(appendString16(out, id), offer)
}

func EncodeGUIAgentComposerSubmit(generation, offer uint64) []byte {
	packet := [18]byte{generated.OPGuiAction, generated.GUIActionAgentComposerSubmit}
	binary.BigEndian.PutUint64(packet[2:], generation)
	binary.BigEndian.PutUint64(packet[10:], offer)
	return packet[:]
}

// EncodeGUIAgentComposerQueue binds a queued prompt to its displayed draft and turn.
func EncodeGUIAgentComposerQueue(generation, offer uint64, followUp bool, target AgentQueueTarget) []byte {
	if generation == 0 || target.Sequence == 0 ||
		len(target.SessionID) == 0 || len(target.SessionID) > 65535 ||
		len(target.RequestID) == 0 || len(target.RequestID) > 65535 {
		return nil
	}
	packet := make([]byte, 19, 31+len(target.SessionID)+len(target.RequestID))
	packet[0], packet[1] = generated.OPGuiAction, generated.GUIActionAgentComposerQueue
	binary.BigEndian.PutUint64(packet[2:10], generation)
	binary.BigEndian.PutUint64(packet[10:18], offer)
	if followUp {
		packet[18] = 1
	}
	packet = appendString16(packet, target.SessionID)
	packet = appendString16(packet, target.RequestID)
	return binary.BigEndian.AppendUint64(packet, target.Sequence)
}

// AgentQueueRowRef is the identity and revision of one displayed queue row.
// Its zero value denotes an absent row.
type AgentQueueRowRef struct {
	ID, Revision uint64
}

// EncodeGUIAgentQueueAction uses only the scope and row offers from the view
// the user clicked. An action without its required offers cannot be sent.
func EncodeGUIAgentQueueAction(action generated.AgentQueueAction, workspaceID uint32, recordID string, row, removed AgentQueueRowRef) []byte {
	valid := func(ref AgentQueueRowRef) bool { return ref.ID != 0 && ref.Revision != 0 }
	switch action {
	case generated.AgentQueueActionSelect, generated.AgentQueueActionRemove, generated.AgentQueueActionEdit:
		if !valid(row) || removed != (AgentQueueRowRef{}) {
			return nil
		}
	case generated.AgentQueueActionPasteAfter, generated.AgentQueueActionPasteBefore:
		if !valid(row) || !valid(removed) {
			return nil
		}
	case generated.AgentQueueActionClose, generated.AgentQueueActionComposer:
		if row != (AgentQueueRowRef{}) || removed != (AgentQueueRowRef{}) {
			return nil
		}
	default:
		return nil
	}
	if len(recordID) == 0 || len(recordID) > 65535 {
		return nil
	}
	packet := make([]byte, 3, 41+len(recordID))
	packet[0], packet[1], packet[2] = generated.OPGuiAction, generated.GUIActionAgentQueueAction, byte(action)
	packet = binary.BigEndian.AppendUint32(packet, workspaceID)
	packet = appendString16(packet, recordID)
	packet = binary.BigEndian.AppendUint64(packet, row.ID)
	packet = binary.BigEndian.AppendUint64(packet, row.Revision)
	packet = binary.BigEndian.AppendUint64(packet, removed.ID)
	return binary.BigEndian.AppendUint64(packet, removed.Revision)
}

// SubagentPeekAction names one activation of committed peek metadata.
type SubagentPeekAction byte

const (
	SubagentPeekStarted SubagentPeekAction = iota
	SubagentPeekSibling
	SubagentPeekBrief
	SubagentPeekCompose
	SubagentPeekSubmit
	SubagentPeekClose
	SubagentPeekInspect
	SubagentPeekStartedKey
)

// EncodeGUISubagentPeekAction addresses the exact parent or displayed child.
func EncodeGUISubagentPeekAction(action SubagentPeekAction, window uint16, displayed, target string, row, column uint32) []byte {
	if window == 0 || len(displayed) > 65535 || len(target) > 65535 {
		return nil
	}
	packet := make([]byte, 3, 17+len(displayed)+len(target))
	packet[0], packet[1], packet[2] = generated.OPGuiAction, generated.GUIActionSubagentPeekAction, byte(action)
	packet = binary.BigEndian.AppendUint16(packet, window)
	packet = appendString16(packet, displayed)
	packet = appendString16(packet, target)
	packet = binary.BigEndian.AppendUint32(packet, row)
	return binary.BigEndian.AppendUint32(packet, column)
}

// EncodeGUIAgentOpenQuestion opens the exact question shown in the committed chat.
func EncodeGUIAgentOpenQuestion(offer uint64) []byte {
	packet := [10]byte{generated.OPGuiAction, generated.GUIActionAgentOpenQuestion}
	binary.BigEndian.PutUint64(packet[2:], offer)
	return packet[:]
}

// EncodeGUIAgentStartRemedy runs the remedy the displayed failed Agent start
// offers. The BEAM ignores it once the tab no longer offers that remedy.
func EncodeGUIAgentStartRemedy(kind AgentStartRemedyKind) []byte {
	if kind != AgentStartRemedyRetry && kind != AgentStartRemedySetUpProvider {
		return nil
	}
	return []byte{generated.OPGuiAction, generated.GUIActionAgentStartRemedy, byte(kind)}
}

// EncodeGUIAgentStopTurn stops only the identified active turn.
func EncodeGUIAgentStopTurn(target AgentStopTarget) []byte {
	return encodeGUIAgentTurnAction(generated.GUIActionAgentStopTurn, target)
}

// EncodeGUIAgentContinueTurn resumes only the identified interrupted request.
func EncodeGUIAgentContinueTurn(target AgentStopTarget) []byte {
	return encodeGUIAgentTurnAction(generated.GUIActionAgentContinueTurn, target)
}

func encodeGUIAgentTurnAction(opcode byte, target AgentStopTarget) []byte {
	if len(target.SessionID) == 0 || len(target.SessionID) > 65535 ||
		len(target.RequestID) == 0 || len(target.RequestID) > 65535 {
		return nil
	}
	packet := make([]byte, 2, 6+len(target.SessionID)+len(target.RequestID))
	packet[0], packet[1] = generated.OPGuiAction, opcode
	packet = appendString16(packet, target.SessionID)
	return appendString16(packet, target.RequestID)
}

func EncodeGUIAgentToolToggle(messageID uint32) []byte {
	return []byte{generated.OPGuiAction, generated.GUIActionAgentToolToggle, byte(messageID >> 24), byte(messageID >> 16), byte(messageID >> 8), byte(messageID)}
}

// EncodeGUIAgentReadRetainedOutput echoes the exact immutable offer on the tool card.
func EncodeGUIAgentReadRetainedOutput(messageID uint32, offer [16]byte) []byte {
	return encodeGUIAgentToolOffer(generated.GUIActionAgentReadRetainedOutput, messageID, offer)
}

// EncodeGUIAgentFolderRecovery echoes the exact folder recovery offer on the tool row.
func EncodeGUIAgentFolderRecovery(messageID uint32, offer [16]byte) []byte {
	return encodeGUIAgentToolOffer(generated.GUIActionAgentFolderRecovery, messageID, offer)
}

// EncodeGUIAgentOpenTranscriptSource echoes the exact offered source of the displayed step.
func EncodeGUIAgentOpenTranscriptSource(messageID uint32, offer [16]byte) []byte {
	return encodeGUIAgentToolOffer(generated.GUIActionAgentOpenTranscriptSource, messageID, offer)
}

func encodeGUIAgentToolOffer(action byte, messageID uint32, offer [16]byte) []byte {
	if messageID == 0 || offer == [16]byte{} {
		return nil
	}
	packet := [22]byte{generated.OPGuiAction, action,
		byte(messageID >> 24), byte(messageID >> 16), byte(messageID >> 8), byte(messageID)}
	copy(packet[6:], offer[:])
	return packet[:]
}

// EncodeGUIAgentToolApproval echoes the displayed approval's immutable identity.
// Invalid decisions or identities cannot become approvals or truncated targets.
func EncodeGUIAgentToolApproval(target AgentApprovalTarget, decision generated.AgentApprovalDecision) []byte {
	if !target.Valid() {
		return nil
	}
	switch decision {
	case generated.AgentApprovalDecisionApprove, generated.AgentApprovalDecisionApproveSession,
		generated.AgentApprovalDecisionApproveTurn, generated.AgentApprovalDecisionReject:
	default:
		return nil
	}
	out := make([]byte, 2, 9+len(target.SessionID)+len(target.RequestID)+len(target.ToolCallID))
	out[0], out[1] = generated.OPGuiAction, generated.GUIActionAgentToolApproval
	return append(appendAgentApprovalTarget(out, target), byte(decision))
}

func appendAgentApprovalTarget(out []byte, target AgentApprovalTarget) []byte {
	out = appendString16(out, target.SessionID)
	out = appendString16(out, target.RequestID)
	return appendString16(out, target.ToolCallID)
}

// EncodeGUISemanticItemActivate activates one exact BEAM-authored item identity.
// The frontend treats itemID as opaque bytes and echoes it with the surface,
// intent, and generation captured from the committed semantic model.
func EncodeGUISemanticItemActivate(surface, intent byte, generation uint32, itemID []byte) []byte {
	if len(itemID) > 0xFFFF {
		return nil
	}
	out := []byte{
		generated.OPGuiAction, generated.GUIActionSemanticItemActivate,
		surface, intent,
		byte(generation >> 24), byte(generation >> 16), byte(generation >> 8), byte(generation),
		byte(len(itemID) >> 8), byte(len(itemID)),
	}
	return append(out, itemID...)
}

// EncodeGUIHoverOpenAction names the exact hover offer and action the frontend drew.
func EncodeGUIHoverOpenAction(offer uint64, action uint16) []byte {
	out := make([]byte, 12)
	out[0], out[1] = generated.OPGuiAction, generated.GUIActionHoverOpenAction
	binary.BigEndian.PutUint64(out[2:10], offer)
	binary.BigEndian.PutUint16(out[10:12], action)
	return out
}

// EncodeGUINotificationDismiss encodes a notification_dismiss action. Wire
// format: <gui_action, 0x45, id_len:u16, id>. Mirrors the macOS dismiss button
// (ProtocolEncoder.swift:1085 sendNotificationDismiss).
func EncodeGUINotificationDismiss(id string) []byte {
	out := []byte{generated.OPGuiAction, generated.GUIActionNotificationDismiss}
	return appendString16(out, id)
}

// EncodeGUINotificationAction encodes a notification_action. Wire format:
// <gui_action, 0x46, id_len:u16, id, action_len:u16, action_id>. Mirrors the
// macOS per-action button (ProtocolEncoder.swift:1094 sendNotificationAction).
func EncodeGUINotificationAction(id, actionID string) []byte {
	out := []byte{generated.OPGuiAction, generated.GUIActionNotificationAction}
	out = appendString16(out, id)
	return appendString16(out, actionID)
}

// EncodeGUIGitOpenDiff opens the clicked row in the displayed panel instance.
func EncodeGUIGitOpenDiff(panelID uint64, path string, section byte) []byte {
	out := make([]byte, 2, 13+len(path))
	out[0], out[1] = generated.OPGuiAction, generated.GUIActionGitOpenDiff
	out = binary.BigEndian.AppendUint64(out, panelID)
	return append(appendString16(out, path), section)
}

// EncodeGUIGitPullAndRetry activates the exact displayed remote-error toast.
func EncodeGUIGitPullAndRetry(id uint64) []byte {
	return binary.BigEndian.AppendUint64([]byte{generated.OPGuiAction, generated.GUIActionGitPullAndRetry}, id)
}

// EncodeGUIObservatoryInspect encodes an observatory_inspect action. Wire
// format: <gui_action, 0x4D, pid_len:u16, pid>. Mirrors the macOS info-circle
// button (ProtocolEncoder.swift:1104 sendObservatoryInspect): a click on an
// observatory row sends the node's BEAM PID string, which the BEAM resolves into
// the inspection float popup. An empty pid dismisses the inspection.
func EncodeGUIObservatoryInspect(pid string) []byte {
	out := []byte{generated.OPGuiAction, generated.GUIActionObservatoryInspect}
	return appendString16(out, pid)
}

// EncodeGUIFloatPopupDismiss encodes a float_popup_dismiss action. Wire format:
// <gui_action, 0x59> with an empty payload (#2338). There is no macOS sender:
// the macOS FloatPopupOverlay is display-only with no dismiss gesture, so this
// is a TUI-originated intent that maps to the same BEAM dismiss the keyboard
// quit key reaches (MingaEditor.Input.Popup). A click in the float popup's
// overlay band but outside the rendered popup content sends it; the BEAM clears
// the observatory inspection float or closes the :float popup window.
func EncodeGUIFloatPopupDismiss() []byte {
	return []byte{generated.OPGuiAction, generated.GUIActionFloatPopupDismiss}
}

// EncodeGUIEmptyStateActivate encodes an empty_state_activate action. Wire
// format: <gui_action, 0x5B, id_len:u8, id> (#2689). The BEAM decodes the item
// id as a string8 (gui.ex decode_gui_action @gui_action_empty_state_activate:
// <<len::8, id::binary-size(len)>>), so the id is u8-prefixed, unlike the
// string16 gui_actions. Activation is authoritative on the BEAM: the frontend
// only echoes the clicked/selected row's item id.
func EncodeGUIEmptyStateActivate(itemID string) []byte {
	payload := []byte(itemID)
	if len(payload) > 255 {
		payload = payload[:255]
	}
	out := []byte{generated.OPGuiAction, generated.GUIActionEmptyStateActivate, byte(len(payload))}
	return append(out, payload...)
}

// EncodeGUIChatScrolledAwayFromBottom reports that the agent-chat transcript
// left the bottom (the reader scrolled up), so the BEAM disengages follow-bottom
// (#2654). Zero payload: the frontend owns the local scroll offset and only
// reports the pin transition so the BEAM's authoritative state matches.
func EncodeGUIChatScrolledAwayFromBottom() []byte {
	return []byte{generated.OPGuiAction, generated.GUIActionChatScrolledAwayFromBottom}
}

// EncodeGUIChatReturnedToBottom reports that the transcript returned to the
// bottom (follow-bottom re-engaged). Pairs with the scrolled-away report (#2654).
func EncodeGUIChatReturnedToBottom() []byte {
	return []byte{generated.OPGuiAction, generated.GUIActionChatReturnedToBottom}
}

// appendString16 appends a length-prefixed string (len:u16 big-endian, then
// utf8 bytes) to out, truncating to the u16 ceiling, matching the macOS
// appendString16 helper used by every string-bearing gui_action.
func appendString16(out []byte, value string) []byte {
	payload := []byte(value)
	if len(payload) > 65535 {
		payload = payload[:65535]
	}
	out = append(out, byte(len(payload)>>8), byte(len(payload)))
	return append(out, payload...)
}

// EncodeGUIFoldToggleAtLine encodes a fold_toggle_at_line action. Wire format:
// <gui_action, 0x41, window_id:u16, generation:u64, buffer_line:u32>, matching the macOS encoder
// (ProtocolEncoder.swift sendFoldToggleAtLine) and the BEAM decoder
// (gui.ex decode_gui_action @gui_action_fold_toggle_at_line).
func EncodeGUIFoldToggleAtLine(windowID uint16, generation uint64, bufferLine uint32) []byte {
	return []byte{
		generated.OPGuiAction, generated.GUIActionFoldToggleAtLine,
		byte(windowID >> 8), byte(windowID),
		byte(generation >> 56), byte(generation >> 48), byte(generation >> 40), byte(generation >> 32),
		byte(generation >> 24), byte(generation >> 16), byte(generation >> 8), byte(generation),
		byte(bufferLine >> 24), byte(bufferLine >> 16), byte(bufferLine >> 8), byte(bufferLine),
	}
}

// EncodeGUIFocusWindow focuses the pane named by a displayed accessibility generation.
func EncodeGUIFocusWindow(windowID uint16, generation uint64) []byte {
	packet := make([]byte, 12)
	packet[0], packet[1] = generated.OPGuiAction, generated.GUIActionFocusWindow
	binary.BigEndian.PutUint16(packet[2:4], windowID)
	binary.BigEndian.PutUint64(packet[4:], generation)
	return packet
}

func EncodeScrollBatch(windowID uint16, deltaLines int16, direction byte) []byte {
	return []byte{
		generated.OPScrollBatch,
		byte(windowID >> 8), byte(windowID),
		byte(uint16(deltaLines) >> 8), byte(deltaLines),
		direction,
	}
}

// EncodeHorizontalPan sends a signed column displacement and its intent sequence.
func EncodeHorizontalPan(windowID uint16, deltaCols int16, seq uint32) []byte {
	return []byte{
		generated.OPHorizontalPan,
		byte(windowID >> 8), byte(windowID),
		byte(uint16(deltaCols) >> 8), byte(deltaCols),
		byte(seq >> 24), byte(seq >> 16), byte(seq >> 8), byte(seq),
	}
}

func EncodePaste(text string) []byte {
	payload := []byte(text)
	if len(payload) > 65535 {
		payload = payload[:65535]
	}
	return append([]byte{generated.OPPasteEvent, byte(len(payload) >> 8), byte(len(payload))}, payload...)
}
