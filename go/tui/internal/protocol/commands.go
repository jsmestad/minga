package protocol

import (
	"encoding/binary"
	"fmt"

	"github.com/getminga/minga/go/tui/internal/generated"
)

type CommandKind int

const (
	CommandNoop CommandKind = iota
	// CommandBeginFrame opens a frame transaction (#2219). The frontend opens a
	// staging buffer keyed by frame_seq/base_frame_seq and accumulates the
	// transaction's commands until commit_frame.
	CommandBeginFrame
	// CommandCommitFrame closes a frame transaction (#2219), carrying the echoed
	// input correlation sequence (input_seq). The frontend gates the frame and
	// resolves keystroke latency on it.
	CommandCommitFrame
	CommandSetCursorShape
	CommandSetTitle
	CommandSetWindowBg
	CommandWindowContent
	CommandWindowDelta
	CommandResidentSemantics
	CommandTextPresentation
	CommandChrome
	CommandClipboardWrite
	CommandExtensionRuntime
	CommandProtocolError
	// CommandRendererShutdown is the BEAM's request that the renderer restore
	// the terminal and exit (renderer_shutdown). It is out of band.
	CommandRendererShutdown
	// CommandAgentAlert is the BEAM's "a task needs you" alert, or its withdrawal (agent_desktop_notification). It is
	// out of band. The BEAM sends it only when the user asked for the terminal bell and Minga is in the background.
	CommandAgentAlert
	// CommandStreamError is a synthetic, in-band marker the reader injects when a
	// command in a batch cannot be sized or decoded (#2219). It carries no wire
	// payload; the model treats it as a transaction invalidation when a frame
	// transaction is open, so a partial/garbled frame triggers request_keyframe
	// instead of warn-and-continue swallowing the rest of the open transaction.
	CommandStreamError
)

type Command struct {
	Kind CommandKind
	Size int
	// FrameSeq is the strictly monotonic global frame sequence carried by both
	// begin_frame and commit_frame (#2219). The staging buffer matches a commit's
	// FrameSeq against the open begin's to validate the transaction.
	FrameSeq uint32
	// BaseFrameSeq is the frame a begin_frame transaction's deltas assume; 0 means
	// keyframe (#2219). A non-zero base must equal the last committed frame_seq or
	// the transaction is invalidated.
	BaseFrameSeq uint32
	// Generation is the BEAM-owned recovery generation echoed by frame status.
	Generation uint32
	// InputSeq is the echoed input correlation sequence carried by a
	// CommandCommitFrame (ticket #2215, wire field input_seq). 0 means "no correlation".
	InputSeq          uint32
	CursorShape       byte
	Title             string
	WindowBg          uint32
	Window            WindowContent
	ResidentSemantics ResidentSemantics
	TextPresentation  TextPresentation
	Chrome            ChromePayload
	ClipboardText     string
	// AgentAlertNeedsYou is true for a CommandAgentAlert that rings the bell, and false for a withdrawal.
	AgentAlertNeedsYou bool
	ExtensionRuntime   ExtensionRuntimePayload
	// ProtocolError carries the UTF-8 reason from a protocol_error (0x18)
	// command. The BEAM emits it when a frontend's handshake protocol_version
	// does not match the BEAM's, so the frontend shows a blocking error instead
	// of decoding a stream it cannot parse (ticket #2237).
	ProtocolError string
}

type TextPresentation struct {
	WindowID       uint16
	PresentationID uint64
}

type ExtensionRuntimePayload struct {
	ExtensionID string
	Channel     string
	Payload     []byte
	Bytes       int
}

type ChromePayload struct {
	Opcode              byte
	Name                string
	Summary             string
	Bytes               int
	Mini                Minibuffer
	Complete            Completion
	Which               WhichKey
	Picker              Picker
	ActMenu             generated.GuiActMenuFields
	Preview             PickerPreview
	Tree                FileTree
	Status              StatusBar
	Theme               Theme
	Git                 GitStatus
	Search              SearchState
	Hover               HoverPopup
	HoverAction         HoverAction
	Signature           SignatureHelp
	Float               FloatPopup
	Overlay             ExtensionOverlay
	Notifications       Notifications
	Extensions          ExtensionPanel
	Sidebars            Sidebars
	Observatory         Observatory
	AgentChat           AgentChat
	AgentHelp           AgentHelp
	AgentQueue          generated.GuiAgentQueueFields
	AgentTranscript     AgentTranscript
	SubagentPeek        generated.GuiSubagentPeekFields
	Timeline            EditTimeline
	TasksDrawer         generated.GuiTasksDrawerFields
	DiagnosticsDrawer   generated.GuiDiagnosticsDrawerFields
	QuickfixDrawer      generated.GuiQuickfixDrawerFields
	TaskReview          generated.GuiTaskReviewFields
	OutputDrawer        generated.GuiOutputDrawerFields
	Gutter              GutterSeparator
	CursorlineChrome    CursorlineChrome
	WindowGutter        Gutter
	IndentGuides        IndentGuides
	FileTreeSelection   FileTreeSelection
	CompletionSelection CompletionSelection
	PickerSelection     PickerSelection
	FocusOwner          generated.GuiFocusOwnerFields
	Splits              SplitSeparators
	EmptyState          EmptyState
	// Placements carries the authoritative per-frame surface layout from
	// gui_surface_layout (0xA4, #2268): the BEAM's one rect+z list that drives
	// compositing order (sort by Z) and is the same list BEAM mouse hit-testing
	// uses. Empty when the opcode is absent.
	Placements []generated.SurfacePlacement
}

type WindowContent struct {
	ID                      uint16
	CursorRow               uint16
	CursorCol               uint16
	CursorShape             byte
	CursorVisible           bool
	ScrollLeft              uint16
	ScrollLeftSet           bool
	ContentEpoch            uint32
	AccessibilityGeneration uint64
	AccessibilitySet        bool
	FileIdentity            generated.PaneFileIdentity
	FileIdentitySet         bool
	ReviewSource            generated.PaneReviewSource
	ReviewSourceSet         bool
	ReviewFrame             generated.PaneReviewFrame
	ReviewFrameSet          bool
	Cursorline              Cursorline
	Selection               Selection
	SearchMatches           []SearchMatch
	Diagnostics             []DiagnosticRange
	Highlights              []DocumentHighlight
	Annotations             []LineAnnotation
	Geometry                PaneGeometry
	Scroll                  ScrollPresentation
	Rows                    []WindowRow
	BaseRowCount            uint32
	ResultRowCount          uint32
	RowSplices              []WindowRowSplice
	RowSplicesSet           bool
	SelectionSet            bool
	SearchSet               bool
	DiagnosticsSet          bool
	HighlightsSet           bool
	AnnotationsSet          bool
	GeometrySet             bool
	ScrollSet               bool
	// ResidentRows marks a complete row store with an unwrapped presentation.
	// A row's current source line is the sum of the source-line counts before its group, so a retained BufferLine can be historical.
	// Deltas keep the mode.
	ResidentRows bool
	// WrappedResidentRows marks a complete row store with a wrapped presentation.
	// It uses the same source-line rule as ResidentRows.
	WrappedResidentRows bool
	// HiddenRows is section 0x0D: the hidden store-row ranges of an unwrapped resident store after this frame, strictly ascending with a visible row between two ranges.
	// It is wire input only. The frontend keeps the applied list with the window's row store; an absent section on 0x80, A1 or A2 means no hidden rows, and A0 never carries it.
	HiddenRows []HiddenRowRange
	// HiddenRowsSet records that the frame carried section 0x0D, which is legal only on an unwrapped resident store, even with no ranges.
	HiddenRowsSet bool
}

// HiddenRowRange is one run of hidden rows, in store indices.
type HiddenRowRange = generated.HiddenRowRange

type Cursorline struct {
	Visible bool
	Row     uint16
	BG      uint32
}

type WindowRowSplice struct {
	StartIndex  uint32
	DeleteCount uint32
	InsertRows  []WindowRow
}

const (
	WindowRowNormal           byte = 0
	WindowRowFoldStart        byte = 1
	WindowRowVirtualLine      byte = 2
	WindowRowBlockDecoration  byte = 3
	WindowRowWrapContinuation byte = 4
)

// MaxFoldSourceLines is the largest source-line count a fold_start row may carry.
const MaxFoldSourceLines = 67_108_862

type WindowRow struct {
	Ref         bool
	Kind        byte
	ID          uint64
	BufferLine  uint32
	ContentHash uint32
	// SourceLines is the number of source lines the row stands for.
	// The decoder accepts it only when it fits the row kind; see ValidSourceLines.
	SourceLines uint32
	Text        string
	Spans       []generated.Span
}

// ValidSourceLines reports whether the row's source-line count fits its kind.
// A normal row stands for 1 line, a fold_start row for 1 to MaxFoldSourceLines, and wrap_continuation, virtual_line and block_decoration rows for 0.
// An unknown kind is never valid.
func (r WindowRow) ValidSourceLines() bool {
	switch r.Kind {
	case WindowRowNormal:
		return r.SourceLines == 1
	case WindowRowFoldStart:
		return r.SourceLines >= 1 && r.SourceLines <= MaxFoldSourceLines
	case WindowRowVirtualLine, WindowRowBlockDecoration, WindowRowWrapContinuation:
		return r.SourceLines == 0
	default:
		return false
	}
}

// Span is a type alias for the generated span structure.
type Span = generated.Span

func DecodeCommand(payload []byte) (Command, error) {
	if len(payload) == 0 {
		return Command{}, fmt.Errorf("empty command")
	}

	switch payload[0] {
	case generated.OPBeginFrame:
		// begin_frame (#2739): frame_seq:u32 + base_frame_seq:u32 + generation:u32.
		if len(payload) < 13 {
			return Command{}, fmt.Errorf("short begin_frame")
		}
		return Command{
			Kind:         CommandBeginFrame,
			Size:         13,
			FrameSeq:     binary.BigEndian.Uint32(payload[1:5]),
			BaseFrameSeq: binary.BigEndian.Uint32(payload[5:9]),
			Generation:   binary.BigEndian.Uint32(payload[9:13]),
		}, nil
	case generated.OPCommitFrame:
		// commit_frame closes a frame transaction (#2219): <opcode, frame_seq:u32,
		// input_seq:u32>. input_seq is the echoed input correlation sequence
		// (ticket #2215).
		if len(payload) < 9 {
			return Command{}, fmt.Errorf("short commit_frame")
		}
		return Command{
			Kind:     CommandCommitFrame,
			Size:     9,
			FrameSeq: binary.BigEndian.Uint32(payload[1:5]),
			InputSeq: binary.BigEndian.Uint32(payload[5:9]),
		}, nil
	case generated.OPSetCursorShape:
		if len(payload) < 2 {
			return Command{}, fmt.Errorf("short set_cursor_shape")
		}
		return Command{Kind: CommandSetCursorShape, Size: 2, CursorShape: payload[1]}, nil
	case generated.OPSetTitle:
		if len(payload) < 3 {
			return Command{}, fmt.Errorf("short set_title")
		}
		textLen := int(u16(payload, 1))
		if len(payload) < 3+textLen {
			return Command{}, fmt.Errorf("short set_title text")
		}
		return Command{Kind: CommandSetTitle, Size: 3 + textLen, Title: string(payload[3 : 3+textLen])}, nil
	case generated.OPSetWindowBg:
		if len(payload) < 4 {
			return Command{}, fmt.Errorf("short set_window_bg")
		}
		return Command{Kind: CommandSetWindowBg, Size: 4, WindowBg: u24(payload, 1)}, nil
	case generated.OPSetFont:
		return skipString16(payload, 5, "set_font")
	case generated.OPRegisterFont:
		return skipString16(payload, 2, "register_font")
	case generated.OPSetFontFallback:
		return skipFontFallback(payload)
	case generated.OPProtocolError:
		return decodeProtocolError(payload)
	case generated.OPRendererShutdown:
		return Command{Kind: CommandRendererShutdown, Size: 1}, nil
	case generated.OPAgentDesktopNotification:
		return decodeAgentAlert(payload)
	case generated.OPClipboardWrite:
		return decodeClipboardWrite(payload)
	case generated.OPGuiWindowContent, generated.OPGuiWindowViewportDelta, generated.OPGuiWindowRowsDelta:
		return decodeWindowContent(payload)
	case generated.OPGuiResidentSemantics:
		return decodeResidentSemantics(payload)
	case generated.OPGuiTextPresentation:
		if len(payload) < 11 {
			return Command{}, fmt.Errorf("short text presentation")
		}
		return Command{
			Kind: CommandTextPresentation,
			Size: 11,
			TextPresentation: TextPresentation{
				WindowID:       binary.BigEndian.Uint16(payload[1:3]),
				PresentationID: binary.BigEndian.Uint64(payload[3:11]),
			},
		}, nil
	case generated.OPGuiWindowOverlayDelta:
		return decodeOverlayDelta(payload)
	case generated.OPGuiExtensionRuntime:
		return decodeExtensionRuntime(payload)
	default:
		return decodeSkipOrChrome(payload)
	}
}

func decodeWindowContent(payload []byte) (Command, error) {
	if len(payload) < 2 {
		return Command{}, fmt.Errorf("short semantic window")
	}

	opcode := payload[0]
	sectionCount := 0
	offset := 0
	end := 0
	sectionLenBytes := 4

	if opcode == generated.OPGuiWindowContent {
		if len(payload) < 6 {
			return Command{}, fmt.Errorf("short semantic window")
		}
		payloadLen := int(u32(payload, 1))
		end = 5 + payloadLen
		if payloadLen < 1 || len(payload) < end {
			return Command{}, fmt.Errorf("short semantic window payload")
		}
		sectionCount = int(payload[5])
		offset = 6
		sectionLenBytes = 4
	} else {
		sectionCount = int(payload[1])
		offset = 2
		end = len(payload)
	}

	sawHeader := false
	sawRows := false
	sawRowSplices := false
	window := WindowContent{}

	for i := 0; i < sectionCount; i++ {
		if end < offset+1+sectionLenBytes {
			return Command{}, fmt.Errorf("short semantic section")
		}
		sectionID := payload[offset]
		sectionLen := int(u32(payload, offset+1))
		offset += 1 + sectionLenBytes
		if end < offset+sectionLen {
			return Command{}, fmt.Errorf("short semantic section payload")
		}
		section := payload[offset : offset+sectionLen]
		offset += sectionLen

		switch sectionID {
		case 0x01:
			if sawHeader || !decodeWindowHeader(opcode, section, &window) {
				return Command{}, fmt.Errorf("malformed semantic window header")
			}
			sawHeader = true
		case 0x02:
			if sawRows || sawRowSplices || !decodeRows(section, &window, opcode != generated.OPGuiWindowContent) {
				return Command{}, fmt.Errorf("malformed semantic window rows")
			}
			sawRows = true
		case 0x0B:
			if opcode != generated.OPGuiWindowRowsDelta || sawRows || sawRowSplices || !decodeRowSplices(section, &window) {
				return Command{}, fmt.Errorf("malformed semantic window row splices")
			}
			sawRowSplices = true
		case 0x03:
			decodeSelection(section, &window)
		case 0x04:
			decodeSearchMatches(section, &window)
		case 0x05:
			decodeDiagnosticRanges(section, &window)
		case 0x06:
			decodeDocumentHighlights(section, &window)
		case 0x07:
			decodeLineAnnotations(section, &window)
		case 0x08:
			decodePaneGeometry(section, &window)
		case 0x09:
			decodeCursorline(section, &window)
		case 0x0A:
			decodeScrollPresentation(section, &window)
		case 0x0C:
			if len(section) < 18 {
				return Command{}, fmt.Errorf("malformed semantic window accessibility")
			}
			window.AccessibilityGeneration = binary.BigEndian.Uint64(section[:8])
			window.AccessibilitySet = true
		case 0x0D:
			if window.HiddenRowsSet || !decodeHiddenRows(section, &window) {
				return Command{}, fmt.Errorf("malformed semantic window hidden rows")
			}
		case 0x0E:
			identity, used, err := generated.DecodePaneFileIdentity(section, 0, len(section))
			if window.FileIdentitySet || err != nil || used != len(section) {
				return Command{}, fmt.Errorf("malformed semantic window file identity")
			}
			window.FileIdentity = identity
			window.FileIdentitySet = true
		case 0x0F:
			source, used, err := generated.DecodePaneReviewSource(section, 0, len(section))
			clear := source == (generated.PaneReviewSource{})
			if window.ReviewSourceSet || err != nil || used != len(section) ||
				(!clear && (source.Ordinal == 0 || source.Ordinal > source.Total || source.Path == "")) {
				return Command{}, fmt.Errorf("malformed semantic window review source")
			}
			window.ReviewSource = source
			window.ReviewSourceSet = true
		case 0x10:
			frame, used, err := generated.DecodePaneReviewFrame(section, 0, len(section))
			clear := frame == (generated.PaneReviewFrame{})
			if window.ReviewFrameSet || err != nil || used != len(section) ||
				(!clear && frame.Flags != 1 && frame.Flags != 3) {
				return Command{}, fmt.Errorf("malformed semantic window review frame")
			}
			window.ReviewFrame = frame
			window.ReviewFrameSet = true
		}
	}

	if !sawHeader {
		return Command{}, fmt.Errorf("missing required semantic window header")
	}
	if sawRows == sawRowSplices {
		return Command{}, fmt.Errorf("missing or ambiguous semantic window rows")
	}
	// A delta header carries no store mode, so the model judges a delta's section against its retained store.
	if opcode == generated.OPGuiWindowContent && window.HiddenRowsSet && (!window.ResidentRows || window.WrappedResidentRows) {
		return Command{}, fmt.Errorf("hidden rows outside an unwrapped resident store")
	}

	validateScrollPresentation(&window)

	kind := CommandWindowContent
	if opcode != generated.OPGuiWindowContent {
		kind = CommandWindowDelta
	}
	if opcode == generated.OPGuiWindowContent && offset != end {
		return Command{}, fmt.Errorf("trailing semantic window bytes")
	}
	return Command{Kind: kind, Size: offset, Window: window}, nil
}

func validateScrollPresentation(window *WindowContent) {
	if !window.ScrollSet {
		return
	}
	if window.Scroll.WindowID == window.ID && window.Scroll.ContentEpoch == window.ContentEpoch {
		return
	}
	window.Scroll = ScrollPresentation{}
	window.ScrollSet = false
}

// overlayDeltaCursorlineFlag marks a trailing cursorline section in an overlay
// delta (see WindowEncoder.encode_overlay_delta/1).
const overlayDeltaCursorlineFlag = 0x02
const overlayDeltaHighlightsFlag = 0x04

func decodeOverlayDelta(payload []byte) (Command, error) {
	// opcode(1) + window_id(2) + content_epoch(4) + flags(1) + cursor_row(2) +
	// cursor_col(2) + cursor_shape(1), optional cursorline(5), the mandatory
	// accessibility_cursor_utf16(4), then optional resident source highlights.
	// The TUI must consume the AX trailer even though it does not expose native AX.
	const base = 13
	if len(payload) < base {
		return Command{}, fmt.Errorf("short overlay delta")
	}

	window := WindowContent{
		ID:            u16(payload, 1),
		ContentEpoch:  u32(payload, 3),
		CursorRow:     u16(payload, 8),
		CursorCol:     u16(payload, 10),
		CursorShape:   payload[12],
		CursorVisible: payload[7]&0x01 != 0,
	}

	size := base
	if payload[7]&overlayDeltaCursorlineFlag != 0 {
		size += 5
		if len(payload) < size {
			return Command{}, fmt.Errorf("short overlay delta cursorline")
		}
		window.Cursorline = Cursorline{Visible: true, Row: u16(payload, base), BG: u24(payload, base+2)}
	}
	size += 4
	if len(payload) < size {
		return Command{}, fmt.Errorf("short overlay delta accessibility cursor")
	}

	if payload[7]&overlayDeltaHighlightsFlag != 0 {
		if len(payload)-size < 2 {
			return Command{}, fmt.Errorf("short overlay delta highlight count")
		}
		end := size + 2 + int(u16(payload, size))*9
		if len(payload) < end {
			return Command{}, fmt.Errorf("short overlay delta highlights")
		}
		decodeDocumentHighlights(payload[size:end], &window)
		size = end
	}

	return Command{Kind: CommandWindowDelta, Size: size, Window: window}, nil
}

func decodeWindowHeader(opcode byte, section []byte, window *WindowContent) bool {
	if opcode == generated.OPGuiWindowContent {
		hdr, _, err := generated.DecodeGuiWindowContentHeader(section, 0, len(section))
		if err != nil {
			return false
		}
		window.ID = hdr.WindowID
		window.CursorRow = hdr.CursorRow
		window.CursorCol = hdr.CursorCol
		window.CursorShape = hdr.CursorShape
		window.CursorVisible = hdr.Flags&0x02 != 0
		window.ScrollLeft = hdr.ScrollLeft
		window.ScrollLeftSet = true
		window.ContentEpoch = hdr.ContentEpoch
		window.ResidentRows = hdr.Flags&0x04 != 0
		window.WrappedResidentRows = hdr.Flags&0x08 != 0
		return !window.ResidentRows || !window.WrappedResidentRows
	}

	// Delta header has a different wire layout from the full header.
	if len(section) < 14 {
		return false
	}
	window.ID = u16(section, 0)
	window.ContentEpoch = u32(section, 2)
	window.CursorVisible = section[6]&0x01 != 0
	window.CursorRow = u16(section, 7)
	window.CursorCol = u16(section, 9)
	window.CursorShape = section[11]
	window.ScrollLeft = u16(section, 12)
	window.ScrollLeftSet = true
	return true
}

func decodeCursorline(section []byte, window *WindowContent) {
	cl, _, err := generated.DecodeGuiWindowContentCursorline(section, 0, len(section))
	if err != nil {
		return
	}
	window.Cursorline = Cursorline{Visible: true, Row: cl.Row, BG: cl.BG}
}

func decodeRowSplices(section []byte, window *WindowContent) bool {
	if len(section) < 12 {
		return false
	}
	baseCount := u32(section, 0)
	resultCount := u32(section, 4)
	spliceCount := int(u32(section, 8))
	offset := 12
	if spliceCount > (len(section)-offset)/12 {
		return false
	}
	splices := make([]WindowRowSplice, 0, spliceCount)
	var previousStart uint32
	var previousEnd uint64
	var havePrevious bool
	computed := int64(baseCount)
	for i := 0; i < spliceCount; i++ {
		if len(section) < offset+12 {
			return false
		}
		start := u32(section, offset)
		deleteCount := u32(section, offset+4)
		insertCount := int(u32(section, offset+8))
		offset += 12
		deleteEnd := uint64(start) + uint64(deleteCount)
		if deleteEnd > uint64(baseCount) || (havePrevious && start <= previousStart) ||
			uint64(start) < previousEnd || (deleteCount == 0 && insertCount == 0) ||
			insertCount > (len(section)-offset)/13 {
			return false
		}
		insertRows := make([]WindowRow, 0, insertCount)
		for j := 0; j < insertCount; j++ {
			row, next, ok := decodeDeltaRowEntry(section, offset)
			if !ok {
				return false
			}
			insertRows = append(insertRows, row)
			offset = next
		}
		splices = append(splices, WindowRowSplice{StartIndex: start, DeleteCount: deleteCount, InsertRows: insertRows})
		previousStart = start
		previousEnd = deleteEnd
		havePrevious = true
		computed = computed - int64(deleteCount) + int64(insertCount)
		if computed < 0 || computed > int64(^uint32(0)) {
			return false
		}
	}
	if offset != len(section) || computed != int64(resultCount) {
		return false
	}
	window.BaseRowCount = baseCount
	window.ResultRowCount = resultCount
	window.RowSplices = splices
	window.RowSplicesSet = true
	return true
}

// decodeHiddenRows reads section 0x0D and checks the shape of its list.
// Bounds that need the store, the row count and the anchor, are checked on the final store.
func decodeHiddenRows(section []byte, window *WindowContent) bool {
	ranges, next, err := generated.DecodeGuiWindowContentHiddenRows(section, 0, len(section))
	if err != nil || next != len(section) || !validHiddenRowShape(ranges) {
		return false
	}
	window.HiddenRows = ranges
	window.HiddenRowsSet = true
	return true
}

// validHiddenRowShape reports ranges that are non-empty, start after row 0, and ascend with at least one visible row between two ranges.
func validHiddenRowShape(ranges []HiddenRowRange) bool {
	end := uint64(0)
	for i, r := range ranges {
		start := uint64(r.StartRow)
		if r.RowCount == 0 || start == 0 || (i > 0 && start <= end) {
			return false
		}
		end = start + uint64(r.RowCount)
	}
	return true
}

func decodeRows(section []byte, window *WindowContent, delta bool) bool {
	if len(section) < 4 {
		return false
	}

	count := int(u32(section, 0))
	offset := 4
	minimumRowSize := 27
	if delta {
		minimumRowSize = 13
	}
	if count > (len(section)-offset)/minimumRowSize {
		return false
	}
	rows := make([]WindowRow, 0, count)

	for i := 0; i < count; i++ {
		if delta {
			row, next, ok := decodeDeltaRowEntry(section, offset)
			if !ok {
				return false
			}
			rows = append(rows, row)
			offset = next
			continue
		}

		row, next, ok := decodeRow(section, offset)
		if !ok {
			return false
		}
		rows = append(rows, row)
		offset = next
	}

	if offset != len(section) {
		return false
	}
	window.Rows = rows
	return true
}

func decodeDeltaRowEntry(section []byte, offset int) (WindowRow, int, bool) {
	if offset >= len(section) {
		return WindowRow{}, offset, false
	}
	switch section[offset] {
	case 0:
		if len(section) < offset+13 {
			return WindowRow{}, offset, false
		}
		return WindowRow{
			Ref:         true,
			ID:          binary.BigEndian.Uint64(section[offset+1 : offset+9]),
			ContentHash: u32(section, offset+9),
		}, offset + 13, true
	case 1:
		return decodeRow(section, offset+1)
	default:
		return WindowRow{}, offset, false
	}
}

func decodeRow(section []byte, offset int) (WindowRow, int, bool) {
	genRow, nextOffset, err := generated.DecodeRow(section, offset, len(section))
	if err != nil {
		return WindowRow{}, offset, false
	}
	row := WindowRow{
		Kind:        genRow.RowType,
		ID:          genRow.RowID,
		BufferLine:  genRow.BufLine,
		ContentHash: genRow.ContentHash,
		SourceLines: genRow.SourceLines,
		Text:        genRow.Text,
		Spans:       genRow.Spans,
	}
	if !row.ValidSourceLines() {
		return WindowRow{}, offset, false
	}
	return row, nextOffset, true
}

// decodeProtocolError decodes a protocol_error (0x18) command. The BEAM emits it
// when a frontend's handshake protocol_version does not match the BEAM's; the
// frontend displays the UTF-8 reason as a blocking error instead of decoding a
// stream it cannot parse (ticket #2237). Wire format: opcode(1) + len(u16) +
// UTF-8 message.
func decodeProtocolError(payload []byte) (Command, error) {
	if len(payload) < 3 {
		return Command{}, fmt.Errorf("short protocol_error")
	}
	messageLen := int(u16(payload, 1))
	size := 3 + messageLen
	if len(payload) < size {
		return Command{}, fmt.Errorf("short protocol_error message")
	}
	return Command{Kind: CommandProtocolError, Size: size, ProtocolError: string(payload[3:size])}, nil
}

func decodeClipboardWrite(payload []byte) (Command, error) {
	if len(payload) < 10 {
		return Command{}, fmt.Errorf("short clipboard_write")
	}
	payloadLen := int(u32(payload, 1))
	size := 5 + payloadLen
	if len(payload) < size || payloadLen < 5 {
		return Command{}, fmt.Errorf("short clipboard_write payload")
	}
	textLen := int(u32(payload, 6))
	if 5+textLen != payloadLen {
		return Command{}, fmt.Errorf("inconsistent clipboard_write text length")
	}
	text := string(payload[10 : 10+textLen])
	return Command{Kind: CommandClipboardWrite, Size: size, ClipboardText: text}, nil
}

func decodeExtensionRuntime(payload []byte) (Command, error) {
	if len(payload) < 5 {
		return Command{}, fmt.Errorf("short extension runtime")
	}
	payloadLen := int(u32(payload, 1))
	end := 5 + payloadLen
	if len(payload) < end {
		return Command{}, fmt.Errorf("short extension runtime payload")
	}
	offset := 5
	extensionID, next, ok := readString16(payload, offset)
	if !ok || next > end {
		return Command{}, fmt.Errorf("malformed extension runtime extension id")
	}
	offset = next
	channel, next, ok := readString16(payload, offset)
	if !ok || next > end {
		return Command{}, fmt.Errorf("malformed extension runtime channel")
	}
	offset = next
	raw := append([]byte(nil), payload[offset:end]...)
	return Command{Kind: CommandExtensionRuntime, Size: end, ExtensionRuntime: ExtensionRuntimePayload{ExtensionID: extensionID, Channel: channel, Payload: raw, Bytes: end}}, nil
}

// decodeAgentAlert reads agent_desktop_notification: kind (1 needs you, 2 withdrawn) and a 16-byte identity the
// terminal does not use, because a bell cannot be withdrawn.
func decodeAgentAlert(payload []byte) (Command, error) {
	if len(payload) < 18 {
		return Command{}, fmt.Errorf("short agent_desktop_notification")
	}
	switch payload[1] {
	case 1:
		return Command{Kind: CommandAgentAlert, Size: 18, AgentAlertNeedsYou: true}, nil
	case 2:
		return Command{Kind: CommandAgentAlert, Size: 18}, nil
	default:
		return Command{}, fmt.Errorf("unknown agent_desktop_notification kind %d", payload[1])
	}
}

func decodeSkipOrChrome(payload []byte) (Command, error) {
	opcode := payload[0]
	if opcode >= 0x70 {
		chrome, handled, err := decodeChrome(payload)
		if err != nil {
			return Command{}, err
		}
		if handled {
			return Command{Kind: CommandChrome, Size: chrome.Bytes, Chrome: chrome}, nil
		}
	}

	// Known opcodes require a concrete decoder or declared skip; unknown high opcodes retain their forward-compatible length framing.
	if size, status := generated.CommandSize(payload); status == generated.CommandSizeOK {
		if opcode >= 0x90 {
			if _, required := generated.GoRequiredOpcodes[opcode]; !required {
				return Command{Kind: CommandNoop, Size: size}, nil
			}
		}
		return skippedCommand(opcode, size)
	}
	if _, skipped := generated.GoSkippedOpcodes[opcode]; skipped {
		return Command{}, fmt.Errorf("cannot size skipped opcode 0x%02X", opcode)
	}
	return Command{}, unhandledOpcodeError(opcode)
}
