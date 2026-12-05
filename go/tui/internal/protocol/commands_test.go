package protocol

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
)

func TestEncodeReadyReportsSemanticTUI(t *testing.T) {
	packet := EncodeReady(120, 40)
	// Capability format 2 carries 20 fields plus a u16 protocol-version tail.
	if len(packet) != 29 {
		t.Fatalf("ready packet length = %d, want 29", len(packet))
	}
	if packet[0] != generated.OPReady {
		t.Fatalf("opcode = 0x%02X, want ready", packet[0])
	}
	if packet[5] != 2 || packet[6] != 20 {
		t.Fatalf("capability header = {%d,%d}, want {2,20}", packet[5], packet[6])
	}
	if packet[7] != 0 || packet[13] != 1 || packet[14] != 1 {
		t.Fatalf("capabilities should report semantic TUI resource policy: %#v", packet[7:])
	}
	if got := binary.BigEndian.Uint32(packet[15:19]); got != 64*1024*1024 {
		t.Fatalf("max_frame_bytes = %d", got)
	}
	if got := binary.BigEndian.Uint32(packet[19:23]); got != 0 {
		t.Fatalf("max_frame_commands = %d, want unadvertised", got)
	}
	if got := binary.BigEndian.Uint32(packet[23:27]); got != 0 {
		t.Fatalf("max_window_rows = %d, want unadvertised", got)
	}
	version := uint16(packet[27])<<8 | uint16(packet[28])
	if version != generated.ProtocolVersion {
		t.Fatalf("protocol_version tail = %d, want %d", version, generated.ProtocolVersion)
	}
}

func TestEncodeInputEventLayouts(t *testing.T) {
	key := EncodeKeyPress('A', 0x03, 4242)
	if len(key) != 10 || key[0] != generated.OPKeyPress || binary.BigEndian.Uint32(key[6:10]) != 4242 {
		t.Fatalf("key_press layout = %v, want 10 bytes with sequence tail", key)
	}

	mouse := EncodeMouseEvent(-1, 5, 0, 0x02, MousePress, 1)
	if len(mouse) != 9 || mouse[0] != generated.OPMouseEvent || mouse[8] != 1 {
		t.Fatalf("mouse_event layout = %v, want 9 bytes with click count", mouse)
	}

	text := EncodeEditorTextEvent(0x1234, 0x0102030405060708, 0x11223344, 0x1020304050607080, 0x55667788, 2, 0x09, MouseDrag, 3, -1, 1, 513, 276, 515)
	if len(text) != 39 || text[0] != generated.OPEditorTextEvent {
		t.Fatalf("editor_text_event layout = %v, want fixed 39 bytes", text)
	}
	if binary.BigEndian.Uint16(text[1:3]) != 0x1234 || binary.BigEndian.Uint64(text[3:11]) != 0x0102030405060708 || binary.BigEndian.Uint32(text[11:15]) != 0x11223344 || binary.BigEndian.Uint64(text[15:23]) != 0x1020304050607080 || binary.BigEndian.Uint32(text[23:27]) != 0x55667788 {
		t.Fatalf("editor_text_event big-endian identity fields = %v", text)
	}
	if text[27] != 2 || text[28] != 0x09 || text[29] != MouseDrag || text[30] != 3 || int8(text[31]) != -1 || int8(text[32]) != 1 || binary.BigEndian.Uint16(text[33:35]) != 513 || binary.BigEndian.Uint16(text[35:37]) != 276 || binary.BigEndian.Uint16(text[37:39]) != 515 {
		t.Fatalf("editor_text_event tail = %v", text[27:])
	}

	state := EncodeTextPresentationState(0x1234, 0x0102030405060708, TextPresentationActive)
	if len(state) != 12 || state[0] != generated.OPTextPresentationState || binary.BigEndian.Uint16(state[1:3]) != 0x1234 || binary.BigEndian.Uint64(state[3:11]) != 0x0102030405060708 || state[11] != TextPresentationActive {
		t.Fatalf("text_presentation_state layout = %v", state)
	}
}

func TestDecodeTextPresentation(t *testing.T) {
	packet := []byte{generated.OPGuiTextPresentation, 0x12, 0x34, 1, 2, 3, 4, 5, 6, 7, 8}
	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Kind != CommandTextPresentation || command.Size != 11 {
		t.Fatalf("decoded command = kind %v size %d", command.Kind, command.Size)
	}
	if command.TextPresentation.WindowID != 0x1234 || command.TextPresentation.PresentationID != 0x0102030405060708 {
		t.Fatalf("decoded presentation = %+v", command.TextPresentation)
	}
}

func TestDecodeAgentAlert(t *testing.T) {
	identity := make([]byte, 16)
	for _, tc := range []struct {
		kind     byte
		needsYou bool
	}{{1, true}, {2, false}} {
		packet := append([]byte{generated.OPAgentDesktopNotification, tc.kind}, identity...)
		// A trailing commit_frame proves the alert is bounded and does not swallow the rest of the stream.
		packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)
		command, err := DecodeCommand(packet)
		if err != nil {
			t.Fatalf("kind %d: DecodeCommand returned error: %v", tc.kind, err)
		}
		if command.Kind != CommandAgentAlert || command.Size != 18 || command.AgentAlertNeedsYou != tc.needsYou {
			t.Fatalf("kind %d: decoded %+v", tc.kind, command)
		}
	}
	for _, malformed := range [][]byte{
		append([]byte{generated.OPAgentDesktopNotification, 3}, identity...),
		{generated.OPAgentDesktopNotification, 1, 0, 0},
	} {
		if _, err := DecodeCommand(malformed); err == nil {
			t.Fatalf("malformed alert %v decoded without error", malformed)
		}
	}
}

func TestDecodeProtocolError(t *testing.T) {
	message := "protocol_version mismatch: frontend 1, beam 2"
	packet := []byte{generated.OPProtocolError, byte(len(message) >> 8), byte(len(message))}
	packet = append(packet, []byte(message)...)
	// A trailing commit_frame proves the len16 frame is bounded and does not swallow
	// the rest of the stream.
	packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Kind != CommandProtocolError {
		t.Fatalf("kind = %v, want protocol error", command.Kind)
	}
	if command.ProtocolError != message {
		t.Fatalf("message = %q, want %q", command.ProtocolError, message)
	}
	if command.Size != 3+len(message) {
		t.Fatalf("size = %d, want %d", command.Size, 3+len(message))
	}

	second, err := DecodeCommand(packet[command.Size:])
	if err != nil {
		t.Fatalf("DecodeCommand commit_frame returned error: %v", err)
	}
	if second.Kind != CommandCommitFrame {
		t.Fatalf("second kind = %v, want commit frame", second.Kind)
	}
}

func TestDecodeBeginFrame(t *testing.T) {
	// begin_frame (#2739): opcode + frame_seq:u32 + base_frame_seq:u32 + generation:u32.
	packet := []byte{generated.OPBeginFrame, 0, 0, 0, 7, 0, 0, 0, 3, 0, 0, 0, 9}
	cmd, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if cmd.Kind != CommandBeginFrame {
		t.Fatalf("kind = %v, want begin frame", cmd.Kind)
	}
	if cmd.Size != 13 {
		t.Fatalf("size = %d, want 13", cmd.Size)
	}
	if cmd.FrameSeq != 7 || cmd.BaseFrameSeq != 3 || cmd.Generation != 9 {
		t.Fatalf("frame_seq/base/generation = %d/%d/%d, want 7/3/9", cmd.FrameSeq, cmd.BaseFrameSeq, cmd.Generation)
	}
}

func TestDecodeCommitFrameCarriesInputSeq(t *testing.T) {
	// commit_frame (#2219): opcode + frame_seq:u32 + input_seq:u32. input_seq is
	// the echoed input correlation sequence (ticket #2215).
	packet := []byte{generated.OPCommitFrame, 0, 0, 0, 7, 0, 0, 0x10, 0x92}
	cmd, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if cmd.Kind != CommandCommitFrame {
		t.Fatalf("kind = %v, want commit frame", cmd.Kind)
	}
	if cmd.Size != 9 {
		t.Fatalf("size = %d, want 9", cmd.Size)
	}
	if cmd.FrameSeq != 7 {
		t.Fatalf("frame_seq = %d, want 7", cmd.FrameSeq)
	}
	if cmd.InputSeq != 0x1092 {
		t.Fatalf("input_seq = %d, want %d", cmd.InputSeq, 0x1092)
	}
}

func TestDecodeProtocolErrorShortPayloads(t *testing.T) {
	if _, err := DecodeCommand([]byte{generated.OPProtocolError, 0}); err == nil {
		t.Fatalf("expected error for truncated protocol_error header")
	}
	if _, err := DecodeCommand([]byte{generated.OPProtocolError, 0, 5, 'h', 'i'}); err == nil {
		t.Fatalf("expected error for truncated protocol_error message")
	}
}

func TestDecodeWindowContentRows(t *testing.T) {
	row := []byte{
		0,
		0, 0, 0, 0, 0, 0, 0, 9,
		0, 0, 0, 4,
		0, 0, 0, 5,
		0, 0, 0, 1,
		0, 0, 0, 2,
		'h', 'i',
		0, 1,
		0, 0, 0, 2,
		0xFF, 0xFF, 0xFF,
		0, 0, 0,
		1,
		2,
		0,
	}
	rowsPayload := append([]byte{0, 0, 0, 1}, row...)
	headerPayload := []byte{0, 7, 0x02, 0, 3, 0, 4, 1, 0, 0, 0, 0, 0, 11}
	packet := windowContentPacket(section32(0x01, headerPayload), section32(0x02, rowsPayload))

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Kind != CommandWindowContent {
		t.Fatalf("kind = %v, want window content", command.Kind)
	}
	if command.Window.ID != 7 || command.Window.CursorRow != 3 || command.Window.CursorCol != 4 {
		t.Fatalf("header decoded incorrectly: %+v", command.Window)
	}
	if !command.Window.CursorVisible {
		t.Fatalf("full window header should decode cursor_visible from flags: %+v", command.Window)
	}
	if command.Window.ResidentRows {
		t.Fatalf("ordinary full window should remain windowed: %+v", command.Window)
	}
	if len(command.Window.Rows) != 1 || command.Window.Rows[0].Text != "hi" {
		t.Fatalf("rows decoded incorrectly: %+v", command.Window.Rows)
	}
	if got := command.Window.Rows[0].Spans[0].FG; got != 0xFFFFFF {
		t.Fatalf("span fg = 0x%06X, want 0xFFFFFF", got)
	}
}

func TestDecodeWindowContentResidentRowsFlag(t *testing.T) {
	header := []byte{0, 7, 0x06, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 11}
	packet := windowContentPacket(section32(0x01, header), section32(0x02, []byte{0, 0, 0, 0}))

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if !command.Window.CursorVisible || !command.Window.ResidentRows {
		t.Fatalf("unwrapped residence flag decoded incorrectly: %+v", command.Window)
	}
}

func TestDecodeWindowContentWrappedResidentRowsFlag(t *testing.T) {
	header := []byte{0, 7, 0x0A, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 11}
	rows := section32(0x02, []byte{0, 0, 0, 0})
	command, err := DecodeCommand(windowContentPacket(section32(0x01, header), rows))
	if err != nil {
		t.Fatal(err)
	}
	if !command.Window.WrappedResidentRows || command.Window.ResidentRows || !command.Window.CursorVisible {
		t.Fatalf("wrapped residence flag decoded incorrectly: %+v", command.Window)
	}

	header[2] |= 0x04
	if _, err := DecodeCommand(windowContentPacket(section32(0x01, header), rows)); err == nil {
		t.Fatal("decoded a full snapshot with both residence modes set")
	}
}

func TestDecodeWindowContentRequiresOneHeaderAndRows(t *testing.T) {
	header := []byte{0, 7, 0x02, 0, 3, 0, 4, 1, 0, 0, 0, 0, 0, 11}
	rows := []byte{0, 0, 0, 0}

	tests := []struct {
		name   string
		packet []byte
	}{
		{name: "empty sections", packet: windowContentPacket()},
		{name: "missing rows", packet: windowContentPacket(section32(0x01, header))},
		{name: "missing header", packet: windowContentPacket(section32(0x02, rows))},
		{name: "duplicate header", packet: windowContentPacket(section32(0x01, header), section32(0x01, header), section32(0x02, rows))},
		{name: "duplicate rows", packet: windowContentPacket(section32(0x01, header), section32(0x02, rows), section32(0x02, rows))},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if _, err := DecodeCommand(tt.packet); err == nil {
				t.Fatal("DecodeCommand accepted an incomplete semantic window")
			}
		})
	}
}

func TestDecodeWindowContentScrollPresentation(t *testing.T) {
	headerPayload := []byte{0, 7, 0x02, 0, 3, 0, 4, 1, 0, 2, 0, 0, 0, 42}
	rowsPayload := []byte{0, 0, 0, 0}
	scrollPayload := []byte{0, 7, 0x07}
	scrollPayload = append(scrollPayload, u32Bytes(5)...)
	scrollPayload = append(scrollPayload, 0, 2)
	scrollPayload = append(scrollPayload, 0, 1)
	scrollPayload = append(scrollPayload, u32Bytes(5)...)
	scrollPayload = append(scrollPayload, u32Bytes(15)...)
	scrollPayload = append(scrollPayload, u32Bytes(4)...)
	scrollPayload = append(scrollPayload, u32Bytes(18)...)
	scrollPayload = append(scrollPayload, u32Bytes(42)...)
	scrollPayload = append(scrollPayload, u32Bytes(99)...)
	scrollPayload = append(scrollPayload, u32Bytes(3)...)          // scroll_seq (#2661)
	scrollPayload = append(scrollPayload, u32Bytes(0x12345678)...) // horizontal_pan_ack
	scrollPayload = append(scrollPayload, 0x9A, 0xBC)              // horizontal_pan_limit

	packet := windowContentPacket(
		section32(0x01, headerPayload),
		section32(0x02, rowsPayload),
		section32(0x0A, scrollPayload),
	)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Kind != CommandWindowContent {
		t.Fatalf("kind = %v, want window content", command.Kind)
	}
	if !command.Window.ScrollSet {
		t.Fatalf("scroll presentation should be marked present: %+v", command.Window)
	}
	scroll := command.Window.Scroll
	if scroll.WindowID != 7 || !scroll.ResetRequired || !scroll.Wrapped || scroll.AnchorTop != 5 || scroll.AnchorLeft != 2 || scroll.AnchorVisualRowOffset != 1 {
		t.Fatalf("scroll anchor decoded incorrectly: %+v", scroll)
	}
	if scroll.VisibleStartLine != 5 || scroll.VisibleEndLine != 15 || scroll.OverscanStartLine != 4 || scroll.OverscanEndLine != 18 {
		t.Fatalf("scroll ranges decoded incorrectly: %+v", scroll)
	}
	if scroll.ContentEpoch != 42 || scroll.LayoutGeneration != 99 {
		t.Fatalf("scroll identity decoded incorrectly: %+v", scroll)
	}
	if scroll.ScrollSeq != 3 {
		t.Fatalf("scroll_seq decoded incorrectly: %+v", scroll)
	}
	if !scroll.CanPanHorizontally || scroll.HorizontalPanAck != 0x12345678 || scroll.HorizontalPanLimit != 0x9ABC {
		t.Fatalf("horizontal pan metadata decoded incorrectly: %+v", scroll)
	}
}

func TestDecodeWindowContentDropsMismatchedScrollPresentation(t *testing.T) {
	headerPayload := []byte{0, 7, 0x02, 0, 3, 0, 4, 1, 0, 2, 0, 0, 0, 42}
	rowsPayload := []byte{0, 0, 0, 0}
	scrollPayload := []byte{0, 8, 0x01}
	scrollPayload = append(scrollPayload, u32Bytes(5)...)
	scrollPayload = append(scrollPayload, 0, 2)
	scrollPayload = append(scrollPayload, 0, 1)
	scrollPayload = append(scrollPayload, u32Bytes(5)...)
	scrollPayload = append(scrollPayload, u32Bytes(15)...)
	scrollPayload = append(scrollPayload, u32Bytes(4)...)
	scrollPayload = append(scrollPayload, u32Bytes(18)...)
	scrollPayload = append(scrollPayload, u32Bytes(42)...)
	scrollPayload = append(scrollPayload, u32Bytes(99)...)
	scrollPayload = append(scrollPayload, u32Bytes(3)...) // scroll_seq (#2661)
	scrollPayload = append(scrollPayload, u32Bytes(0)...) // horizontal_pan_ack
	scrollPayload = append(scrollPayload, 0, 0)           // horizontal_pan_limit

	packet := windowContentPacket(
		section32(0x01, headerPayload),
		section32(0x02, rowsPayload),
		section32(0x0A, scrollPayload),
	)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Window.ScrollSet {
		t.Fatalf("mismatched scroll presentation should be dropped: %+v", command.Window.Scroll)
	}
}

func TestDecodeWindowRowsAndViewportDeltasIncludeRowRefs(t *testing.T) {
	ref := []byte{
		0,
		0, 0, 0, 0, 0, 0, 0, 9,
		0, 0, 0, 5,
	}
	rowsPayload := append([]byte{0, 0, 0, 1}, ref...)
	tests := []struct {
		name              string
		opcode            byte
		header            []byte
		wantID            uint16
		wantEpoch         uint32
		wantRow           uint16
		wantCol           uint16
		wantShape         byte
		wantScroll        uint16
		wantCursorVisible bool
	}{
		{name: "rows", opcode: generated.OPGuiWindowRowsDelta, header: []byte{0, 7, 0x12, 0x34, 0x56, 0x78, 0xAA, 0, 9, 0, 11, 2, 0, 13}, wantID: 7, wantEpoch: 0x12345678, wantRow: 9, wantCol: 11, wantShape: 2, wantScroll: 13, wantCursorVisible: false},
		{name: "viewport", opcode: generated.OPGuiWindowViewportDelta, header: []byte{0, 8, 0x22, 0x33, 0x44, 0x55, 0xBB, 0, 10, 0, 12, 3, 0, 14}, wantID: 8, wantEpoch: 0x22334455, wantRow: 10, wantCol: 12, wantShape: 3, wantScroll: 14, wantCursorVisible: true},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			packet := append([]byte{tt.opcode, 2, 0x01, 0, 0, 0, byte(len(tt.header))}, tt.header...)
			packet = append(packet, 0x02, 0, 0, byte(len(rowsPayload)>>8), byte(len(rowsPayload)))
			packet = append(packet, rowsPayload...)
			packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)

			command, err := DecodeCommand(packet)
			if err != nil {
				t.Fatalf("DecodeCommand returned error: %v", err)
			}
			if command.Kind != CommandWindowDelta {
				t.Fatalf("kind = %v, want window delta", command.Kind)
			}
			window := command.Window
			if !window.ScrollLeftSet {
				t.Fatalf("scroll left should be marked present in delta header: %+v", window)
			}
			if window.ID != tt.wantID || window.ContentEpoch != tt.wantEpoch || window.CursorRow != tt.wantRow || window.CursorCol != tt.wantCol || window.CursorShape != tt.wantShape || window.ScrollLeft != tt.wantScroll {
				t.Fatalf("header decoded incorrectly: %+v", window)
			}
			if window.CursorVisible != tt.wantCursorVisible {
				t.Fatalf("cursor_visible decoded incorrectly: got %v want %v in %+v", window.CursorVisible, tt.wantCursorVisible, window)
			}
			if len(window.Rows) != 1 || !window.Rows[0].Ref {
				t.Fatalf("row ref decoded incorrectly: %+v", window.Rows)
			}
			if window.Rows[0].ID != 9 || window.Rows[0].ContentHash != 5 {
				t.Fatalf("row ref identity decoded incorrectly: %+v", window.Rows[0])
			}

			second, err := DecodeCommand(packet[command.Size:])
			if err != nil {
				t.Fatalf("DecodeCommand commit_frame returned error: %v", err)
			}
			if second.Kind != CommandCommitFrame {
				t.Fatalf("second kind = %v, want commit frame", second.Kind)
			}
		})
	}
}

func TestDecodeWindowSectionedDeltaRequiresHeaderAndRows(t *testing.T) {
	header := []byte{0, 7, 0x12, 0x34, 0x56, 0x78, 0xAA, 0, 9, 0, 11, 2, 0, 13}
	rowsPayload := []byte{0, 0, 0, 0}

	tests := []struct {
		name   string
		opcode byte
		packet []byte
	}{
		{
			name:   "rows delta missing header",
			opcode: generated.OPGuiWindowRowsDelta,
			packet: append([]byte{generated.OPGuiWindowRowsDelta, 1}, append([]byte{0x02, 0, byte(len(rowsPayload))}, rowsPayload...)...),
		},
		{
			name:   "rows delta missing rows",
			opcode: generated.OPGuiWindowRowsDelta,
			packet: append([]byte{generated.OPGuiWindowRowsDelta, 1}, append([]byte{0x01, 0, byte(len(header))}, header...)...),
		},
		{
			name:   "viewport delta missing header",
			opcode: generated.OPGuiWindowViewportDelta,
			packet: append([]byte{generated.OPGuiWindowViewportDelta, 1}, append([]byte{0x02, 0, byte(len(rowsPayload))}, rowsPayload...)...),
		},
		{
			name:   "viewport delta missing rows",
			opcode: generated.OPGuiWindowViewportDelta,
			packet: append([]byte{generated.OPGuiWindowViewportDelta, 1}, append([]byte{0x01, 0, byte(len(header))}, header...)...),
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if _, err := DecodeCommand(tt.packet); err == nil {
				t.Fatalf("DecodeCommand(%s) unexpectedly succeeded", tt.name)
			}
		})
	}
}

func TestDecodeSkipsFontCommandsWithoutDroppingFollowingCommands(t *testing.T) {
	registerFont := []byte{generated.OPRegisterFont, 1, 0, 4, 'F', 'i', 'r', 'a'}
	commitFrame := []byte{generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0}
	packet := append(registerFont, commitFrame...)

	first, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand font returned error: %v", err)
	}
	if first.Size != len(registerFont) {
		t.Fatalf("font command size = %d, want %d", first.Size, len(registerFont))
	}

	second, err := DecodeCommand(packet[first.Size:])
	if err != nil {
		t.Fatalf("DecodeCommand commit_frame returned error: %v", err)
	}
	if second.Kind != CommandCommitFrame {
		t.Fatalf("second kind = %v, want commit frame", second.Kind)
	}
}

func TestDecodeMinibufferChrome(t *testing.T) {
	packet := append([]byte{generated.OPGuiMinibuffer, 1, 2, 0, 3, 1, ':'}, string16("w")...)
	packet = append(packet, string16("write file")...)
	packet = append(packet, 0, 0, 0, 0, 0, 0)
	packet = appendWireU32(packet, 17)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	mini := command.Chrome.Mini
	if !mini.Visible || mini.Prompt != ":" || mini.Input != "w" || mini.Context != "write file" || mini.Generation != 17 {
		t.Fatalf("minibuffer decoded incorrectly: %+v", mini)
	}
	if command.Chrome.Summary != ":w write file" {
		t.Fatalf("summary = %q, want prompt/input/context", command.Chrome.Summary)
	}
}

func TestDecodeCompletionChromeDoesNotSwallowFollowingCommands(t *testing.T) {
	item := append([]byte{1}, string16("map")...)
	item = append(item, string16("Enum.map/2")...)
	item = append(item, string8("completion-map")...)
	item = append(item, string16("lsp:elixir")...)
	item = append(item, 0)
	packet := []byte{generated.OPGuiCompletion, 1, 0, 9, 0, 4, 0, 0, 0, 1}
	packet = append(packet, item...)
	// documentation string16 (selected item's doc preview) trails the item list.
	packet = append(packet, string16("Applies fun to each element.")...)
	packet = append(packet, string8("completion-map")...)
	packet = append(packet, 0, 0, 0, 1, 0, 0, 0, 1, 0)
	packet = append(packet, 0, 0, 0, 7)
	packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)

	first, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if first.Size != len(packet)-9 {
		t.Fatalf("completion size = %d, want %d", first.Size, len(packet)-9)
	}
	completion := first.Chrome.Complete
	if !completion.Visible || completion.Row != 9 || completion.Col != 4 || len(completion.Items) != 1 {
		t.Fatalf("completion decoded incorrectly: %+v", completion)
	}
	if got := completion.Items[0]; got.Kind != 1 || got.Label != "map" || got.Detail != "Enum.map/2" || got.ID != "completion-map" {
		t.Fatalf("completion item decoded incorrectly: %+v", got)
	}
	if completion.Documentation != "Applies fun to each element." {
		t.Fatalf("completion documentation = %q, want preview text", completion.Documentation)
	}
	if completion.Generation != 7 || completion.SelectedID != "completion-map" {
		t.Fatalf("completion identity decoded incorrectly: %+v", completion)
	}

	second, err := DecodeCommand(packet[first.Size:])
	if err != nil {
		t.Fatalf("DecodeCommand commit_frame returned error: %v", err)
	}
	if second.Kind != CommandCommitFrame {
		t.Fatalf("second kind = %v, want commit frame", second.Kind)
	}
}

func TestDecodeWhichKeyChromeDoesNotSwallowFollowingCommands(t *testing.T) {
	packet := []byte{generated.OPGuiWhichKey, 1}
	packet = append(packet, string16("SPC a")...)
	packet = append(packet, 2)
	packet = append(packet, string8("SPC")...)
	packet = append(packet, string16("")...)
	packet = append(packet, string16("SPC")...)
	packet = append(packet, string8("a")...)
	packet = append(packet, string16("Minga")...)
	packet = append(packet, string16("SPC a")...)
	packet = append(packet, string16("· 1 needs you")...)
	packet = append(packet, WhichKeyCountNeedsYou)
	packet = append(packet, 1)
	packet = append(packet, string8("⌫")...)
	packet = append(packet, string16("back")...)
	packet = append(packet, 0, 1)
	packet = append(packet, 1)
	packet = append(packet, string8("q")...)
	packet = append(packet, 0, 0, 0, 'q', 0)
	packet = append(packet, string16("Queue ›")...)
	packet = append(packet, string16("Conversation")...)
	packet = append(packet, string16("· 2 errors")...)
	packet = append(packet, WhichKeyCountError)
	packet = append(packet, string8("⌘.")...)
	packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)

	first, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if first.Size != len(packet)-9 {
		t.Fatalf("which-key size = %d, want %d", first.Size, len(packet)-9)
	}
	which := first.Chrome.Which
	if !which.Visible || which.Path != "SPC a" || which.Count != "· 1 needs you" || which.CountTone != WhichKeyCountNeedsYou || len(which.Breadcrumb) != 2 || len(which.Hints) != 1 || len(which.Entries) != 1 {
		t.Fatalf("which-key decoded incorrectly: %+v", which)
	}
	if crumb := which.Breadcrumb[1]; crumb.Key != "a" || crumb.Label != "Minga" || crumb.Path != "SPC a" {
		t.Fatalf("which-key crumb decoded incorrectly: %+v", crumb)
	}
	if got := which.Entries[0]; got.Kind != 1 || got.Key != "q" || got.Codepoint != 'q' || got.Label != "Queue ›" || got.Section != "Conversation" || got.Count != "· 2 errors" || got.CountTone != WhichKeyCountError || got.PlatformKey != "⌘." {
		t.Fatalf("which-key entry decoded incorrectly: %+v", got)
	}

	second, err := DecodeCommand(packet[first.Size:])
	if err != nil {
		t.Fatalf("DecodeCommand commit_frame returned error: %v", err)
	}
	if second.Kind != CommandCommitFrame {
		t.Fatalf("second kind = %v, want commit frame", second.Kind)
	}
}

func TestDecodeActMenuIsBoundedByItsLength(t *testing.T) {
	body := []byte{1, 1, 2, 3, 4, 5, 6, 7, 8, 1, 1, 0, 4, 0, 5, 0, 17}
	body = append(body, string16("Target")...)
	body = append(body, string16("ke")...)
	body = append(body, 1, 0, 17, 1, 'y')
	for _, field := range []string{"Keep", "SPC m k", "accept 4 lines", "This change"} {
		body = append(body, string16(field)...)
	}
	body = append(body, 0, 0, 0) // destructive flag, followed by zero list rows.
	packet := binary.BigEndian.AppendUint32([]byte{0xb1}, uint32(len(body)))
	packet = append(packet, body...)
	size := len(packet)
	packet = append(packet, 0xb1, 0, 0, 0, 1, 0)

	visible, err := DecodeCommand(packet)
	if err != nil || visible.Kind != CommandChrome || visible.Size != size {
		t.Fatalf("visible offer command decoded as %+v, err=%v; want size %d", visible, err, size)
	}
	menu := visible.Chrome.ActMenu
	if menu.Visible != 1 || menu.OfferID != 0x0102030405060708 || menu.Role != 1 || menu.BoundKeys != 1 || menu.AnchorRow != 4 ||
		menu.AnchorColumn != 5 || menu.Selected != 17 || menu.Title != "Target" || menu.Query != "ke" || len(menu.Lead) != 1 {
		t.Fatalf("menu offer lost identity or presentation data: %+v", menu)
	}
	want := generated.ActMenuRow{ID: 17, Key: "y", Label: "Keep", Hint: "SPC m k", Detail: "accept 4 lines", Section: "This change"}
	if menu.Lead[0] != want {
		t.Fatalf("lead = %+v, want %+v", menu.Lead[0], want)
	}
	clear, err := DecodeCommand(packet[visible.Size:])
	if err != nil || clear.Kind != CommandChrome || clear.Size != 6 || clear.Chrome.ActMenu.Visible != 0 {
		t.Fatalf("hidden command decoded as %+v, err=%v", clear, err)
	}
}

func TestDecodePickerChromeDoesNotSwallowFollowingCommands(t *testing.T) {
	header := []byte{1, 0, 0, 0, 2, 0, 4, 1}
	header = append(header, string16("Files")...)
	header = append(header, 0, 0, 0, 7)
	query := string16("main")
	item := []byte{0xAA, 0xBB, 0xCC, 0x08}
	item = append(item, string16("main.ex")...)
	item = append(item, string16("lib/main.ex")...)
	item = append(item, string16("modified")...)
	item = append(item, 0)
	item = append(item, 0, 0, 0, 11)
	item = append(item, string16("Ready")...)
	item = append(item, 1)
	item = append(item, string16("ChatGPT")...)
	item = append(item, string16("")...)
	items := []byte{0, 1}
	items = append(items, item...)
	actions := []byte{1, 0, 1}
	actions = append(actions, string16("open")...)
	actions = append(actions, 1, 0, 0, 0, 13)
	body := section32(0x01, header)
	body = append(body, section32(0x02, query)...)
	body = append(body, section32(0x03, items)...)
	body = append(body, section32(0x04, actions)...)
	body = append(body, section32(0x05, string16("find"))...)
	body = append(body, section32(0x06, []byte{0})...)
	body = append(body, section32(0x09, []byte{1})...)
	packet := []byte{generated.OPGuiPicker, 7}
	packet = append(packet, body...)
	packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)

	first, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if first.Size != len(packet)-9 {
		t.Fatalf("picker size = %d, want %d", first.Size, len(packet)-9)
	}
	picker := first.Chrome.Picker
	if !picker.Visible || picker.Title != "Files" || picker.Query != "main" || picker.Generation != 7 || len(picker.Items) != 1 {
		t.Fatalf("picker decoded incorrectly: %+v", picker)
	}
	if got := picker.Items[0]; !got.Active || got.Status != "Ready" || got.StatusTone != generated.PickerStatusToneReady || got.Group != "ChatGPT" || got.Label != "main.ex" || got.Description != "lib/main.ex" || got.Annotation != "modified" {
		t.Fatalf("picker item decoded incorrectly: %+v", got)
	}
	if picker.ModePrefix != "find" || !picker.EnterSelects {
		t.Fatalf("picker extras decoded incorrectly: %+v", picker)
	}

	second, err := DecodeCommand(packet[first.Size:])
	if err != nil {
		t.Fatalf("DecodeCommand commit_frame returned error: %v", err)
	}
	if second.Kind != CommandCommitFrame {
		t.Fatalf("second kind = %v, want commit frame", second.Kind)
	}
}

// A peer that emits a header section ending right after has_preview (no
// title, generation or revision) must decode through DecodeCommand to a
// visible picker whose optional fields take their zero values, without reading the
// bytes of the following command into the header. This proves the section
// window bounds the generated decoder on the production path, not just in the
// generated-package unit tests.
func TestDecodePickerShortHeaderSectionStopsAtWindow(t *testing.T) {
	// visible(1) selected(2) filtered(2) total(2) has_preview(1) = 8 bytes,
	// the window ends before the optional tail.
	header := []byte{1, 0, 5, 0, 9, 0, 12, 1}
	body := section32(0x01, header)
	packet := []byte{generated.OPGuiPicker, 1}
	packet = append(packet, body...)
	packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)

	first, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	// commit_frame is 9 bytes (opcode + frame_seq:u32 + input_seq:u32).
	if first.Size != len(packet)-9 {
		t.Fatalf("picker size = %d, want %d", first.Size, len(packet)-9)
	}
	picker := first.Chrome.Picker
	if !picker.Visible || picker.Selected != 5 || picker.Filtered != 9 || picker.Total != 12 || !picker.HasPreview {
		t.Fatalf("picker header decoded incorrectly: %+v", picker)
	}
	if picker.Title != "" || picker.Generation != 0 || picker.ListRevision != 0 {
		t.Fatalf("omitted tail must be zero-valued: %+v", picker)
	}

	second, err := DecodeCommand(packet[first.Size:])
	if err != nil {
		t.Fatalf("DecodeCommand batch returned error: %v", err)
	}
	if second.Kind != CommandCommitFrame {
		t.Fatalf("second kind = %v, want commit frame", second.Kind)
	}
}

func TestDecodeSwitcherPresentationAndActionHints(t *testing.T) {
	for _, tc := range []struct {
		name string
		tail []byte
		want PickerPresentation
	}{
		{"absent", nil, PickerPopup},
		{"popup", []byte{0}, PickerPopup},
		{"switcher", []byte{1}, PickerSwitcher},
		{"unknown", []byte{255}, PickerPopup},
	} {
		t.Run(tc.name, func(t *testing.T) {
			header := []byte{1, 0, 0, 0, 3, 0, 9, 0}
			header = append(header, string16("Find file")...)
			header = append(header, 0, 0, 0, 5, 0, 0, 0, 6)
			header = append(header, tc.tail...)
			hints := append([]byte{1}, string16("⌃T")...)
			hints = append(hints, string16("pin")...)
			packet := append([]byte{generated.OPGuiPicker, 2}, section32(0x01, header)...)
			packet = append(packet, section32(0x0A, hints)...)
			packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)
			command, err := DecodeCommand(packet)
			if err != nil {
				t.Fatal(err)
			}
			picker := command.Chrome.Picker
			if picker.Presentation != tc.want || picker.Generation != 5 || picker.ListRevision != 6 {
				t.Fatalf("decoded picker presentation/identity incorrectly: %+v", picker)
			}
			if len(picker.Hints) != 1 || picker.Hints[0].Keys != "⌃T" || picker.Hints[0].Word != "pin" {
				t.Fatalf("decoded hints incorrectly: %+v", picker.Hints)
			}
			next, err := DecodeCommand(packet[command.Size:])
			if err != nil || next.Kind != CommandCommitFrame {
				t.Fatalf("picker consumed following command: %+v, %v", next, err)
			}
		})
	}
}

func TestDecodePickerWideKeyOfferAndRejectsMalformedBody(t *testing.T) {
	const count = 11_000
	keys := binary.BigEndian.AppendUint32(make([]byte, 0, 4+6*count), count)
	for id := uint32(1); id <= count; id++ {
		keys = binary.BigEndian.AppendUint32(keys, 65_536+id)
		keys = append(keys, 0, byte(generated.PickerKeyPreviewNext))
	}
	command, err := DecodeCommand(append([]byte{generated.OPGuiPicker, 1}, section32(0x08, keys)...))
	if err != nil {
		t.Fatal(err)
	}
	offered := command.Chrome.Picker.Keys
	if len(offered) != count || offered[0].Codepoint != 65_537 || offered[count-1].Codepoint != 65_536+count {
		t.Fatalf("decoded %d keys, missing the keyed boundaries", len(offered))
	}
	for _, body := range [][]byte{{0, 0, 0, 1}, {0, 0, 0, 0, 0xFF}} {
		if _, err := DecodeCommand(append([]byte{generated.OPGuiPicker, 1}, section32(0x08, body)...)); err == nil {
			t.Fatalf("accepted malformed key offer %x", body)
		}
	}
}

func TestDecodePickerPreviewChromeDoesNotSwallowFollowingCommands(t *testing.T) {
	segment := []byte{0xCC, 0xDD, 0xEE, 1}
	segment = append(segment, string16("def main")...)
	packet := []byte{generated.OPGuiPickerPreview, 1, 0, 1, 1}
	packet = append(packet, segment...)
	packet = append(packet, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)

	first, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if first.Size != len(packet)-9 {
		t.Fatalf("picker preview size = %d, want %d", first.Size, len(packet)-9)
	}
	preview := first.Chrome.Preview
	if !preview.Visible || len(preview.Lines) != 1 || len(preview.Lines[0].Segments) != 1 {
		t.Fatalf("preview decoded incorrectly: %+v", preview)
	}
	got := preview.Lines[0].Segments[0]
	if got.Text != "def main" || got.FG != 0xCCDDEE || !got.Bold {
		t.Fatalf("preview segment decoded incorrectly: %+v", got)
	}

	second, err := DecodeCommand(packet[first.Size:])
	if err != nil {
		t.Fatalf("DecodeCommand commit_frame returned error: %v", err)
	}
	if second.Kind != CommandCommitFrame {
		t.Fatalf("second kind = %v, want commit frame", second.Kind)
	}
}

const (
	fileTreeVisibleFlag         byte = 0x01
	fileTreeFocusedFlag         byte = 0x02
	fileTreeLocalNavigationFlag byte = 0x20
	fileTreeReadyStatus         byte = 3
)

func TestDecodeFileTreeChromeRows(t *testing.T) {
	encodeRow := func(pathHash uint32, flags uint16, depth byte, id, path, name, icon string, token uint32, editingText string, color uint32) []byte {
		row := append(u32Bytes(pathHash), byte(flags>>8), byte(flags))
		row = append(row,
			depth,
			0,
			0, 0,
			0, 0,
			0, 0,
			0, 0,
			0,
		)
		row = append(row, string16(id)...)
		row = append(row, string16(path)...)
		row = append(row, string16(name)...)
		row = append(row, string16(name)...)
		row = append(row, byte(len(icon)))
		row = append(row, icon...)
		editingType := byte(0xFF)
		if flags&0x40 != 0 {
			editingType = 2 // rename
		}
		row = append(row, editingType)
		row = append(row, u32Bytes(token)...)
		row = append(row, string16(editingText)...)
		row = append(row, byte(color>>16), byte(color>>8), byte(color))
		row = append(row, 0xFF)
		return row
	}
	firstRow := encodeRow(1, 0x05, 1, "/repo/lib", "/repo/lib", "lib", "d", 0x01020304, "", 0x6D8086)
	secondRow := encodeRow(2, 0x40, 2, "/repo/lib/minga.ex", "/repo/lib/minga.ex", "minga.ex", "f", 0x05060708, "renamed.ex", 0xAABBCC)
	body := []byte{4, fileTreeVisibleFlag | fileTreeFocusedFlag | fileTreeLocalNavigationFlag, fileTreeReadyStatus}
	body = append(body, 0, 0, 0, 7)
	body = append(body, string16("/repo/lib")...)
	body = append(body, string16("/repo")...)
	body = append(body, 0, 30, 0, 2)
	body = append(body, 0, 0)
	body = append(body, firstRow...)
	body = append(body, secondRow...)
	packet := append([]byte{generated.OPGuiFileTree, 0, 0, 0, byte(len(body))}, body...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	tree := command.Chrome.Tree
	if !tree.Visible || !tree.Focused || tree.Generation != 7 || tree.Flags&fileTreeLocalNavigationFlag == 0 || tree.Status != fileTreeReadyStatus || tree.Root != "/repo" || len(tree.Rows) != 2 {
		t.Fatalf("file tree decoded incorrectly: %+v", tree)
	}
	if got := tree.Rows[0]; !got.Directory || !got.Selected || got.ID != "/repo/lib" || got.Name != "lib" || got.Depth != 1 || got.IconColor != 0x6D8086 {
		t.Fatalf("file tree row decoded incorrectly: %+v", got)
	}
	if got := tree.Rows[1]; got.Directory || got.Selected || got.ID != "/repo/lib/minga.ex" || got.Name != "minga.ex" || got.Depth != 2 || got.IconColor != 0xAABBCC || !got.Editing || got.EditingText != "renamed.ex" {
		t.Fatalf("second file tree row decoded incorrectly: %+v", got)
	}
}

func TestDecodeStatusChrome(t *testing.T) {
	identity := section(0x01, []byte{0, 2, 0})
	cursor := section(0x02, []byte{0, 0, 0, 12, 0, 0, 0, 8, 0, 0, 0, 90})
	file := append([]byte{1, '*', 0xAA, 0xBB, 0xCC}, string16("main.ex")...)
	file = append(file, 6, 'e', 'l', 'i', 'x', 'i', 'r')
	message := section(0x07, string16("saved"))
	packet := []byte{generated.OPGuiStatusBar, 4}
	packet = append(packet, identity...)
	packet = append(packet, cursor...)
	packet = append(packet, section(0x06, file)...)
	packet = append(packet, message...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	status := command.Chrome.Status
	if status.Filename != "main.ex" || status.Filetype != "elixir" || status.Line != 12 || status.Column != 8 || status.Message != "saved" {
		t.Fatalf("status decoded incorrectly: %+v", status)
	}
}

func TestDecodeStatusRejectsMalformedDiagnosticCounts(t *testing.T) {
	for _, size := range []int{7, 8, 10} {
		packet := append([]byte{generated.OPGuiStatusBar, 1}, section(0x03, make([]byte, size))...)
		_, err := DecodeCommand(packet)
		if got, want := err == nil, size == 8; got != want {
			t.Errorf("diagnostic counts section with %d bytes accepted=%t; want %t", size, got, want)
		}
	}
}

func TestDecodeStatusOperationUsesGeneratedMappingAndKeepsNoticeSeparate(t *testing.T) {
	operation := make([]byte, 8)
	binary.BigEndian.PutUint64(operation, 4_294_967_297)
	operation = append(operation,
		byte(generated.OperationKindLspRename),
		byte(generated.OperationStatusRunning),
		0x07,
	)
	operation = append(operation, string16("Renaming...")...)
	operation = append(operation, 0, 2, 0, 5)
	operation = append(operation, 0, 0, 0, 7, 0, 0, 0, 10)

	packet := []byte{generated.OPGuiStatusBar, 2}
	packet = append(packet, section(0x07, string16("ordinary notice"))...)
	packet = append(packet, section(0x0F, operation)...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	status := command.Chrome.Status
	if status.Message != "ordinary notice" {
		t.Fatalf("plain message was conflated with operation: %+v", status)
	}
	if status.Operation == nil {
		t.Fatal("structured operation was not decoded")
	}
	got := *status.Operation
	if got.OperationID != 4_294_967_297 || got.Kind != generated.OperationKindLspRename || got.Status != generated.OperationStatusRunning || got.Flags != 0x07 || got.Message != "Renaming..." {
		t.Fatalf("operation identity/semantic mapping = %+v", got)
	}
	if got.QueuePosition != 2 || got.QueueTotal != 5 || got.ProgressCurrent != 7 || got.ProgressTotal != 10 {
		t.Fatalf("operation metadata mapping = %+v", got)
	}
}

func TestDecodeStatusModelineSegments(t *testing.T) {
	left := []byte{3, 0, 1, 0, 1}
	left = append(left, string8("minga")...)
	left = append(left, 0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33, 1)
	left = append(left, string16("Minga working 2/3")...)
	left = append(left, string16("toggle_agent_split")...)
	left = append(left, 5, 0x01, 1)
	left = append(left, string16("2/3")...)
	left = append(left, string8("SPC a v")...)
	left = append(left, string16("Minga is working, step 2 of 3")...)
	right := []byte{}
	right = append(right, string8("position")...)
	right = append(right, 0, 0, 0, 0, 0, 0, 0)
	right = append(right, string16("1:1")...)
	right = append(right, string16("")...)
	right = append(right, 3, 0, 0)
	right = append(right, string16("")...)
	right = append(right, string8("")...)
	right = append(right, string16("Line 1, column 1")...)
	packet := []byte{generated.OPGuiStatusBar, 1}
	packet = append(packet, section(0x0B, append(left, right...))...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	status := command.Chrome.Status
	want := StatusSegment{Name: "minga", FG: 0xAABBCC, BG: 0x112233, Attrs: 1, Text: "Minga working 2/3", Command: "toggle_agent_split", Drop: 5, HasCompact: true, State: 1, Compact: "2/3", Key: "SPC a v", Label: "Minga is working, step 2 of 3"}
	if len(status.Left) != 1 || len(status.Right) != 1 || status.Left[0] != want {
		t.Fatalf("modeline segments decoded incorrectly: %+v", status)
	}
	if right := status.Right[0]; right.Text != "1:1" || right.Drop != 3 || right.HasCompact || right.Label != "Line 1, column 1" {
		t.Fatalf("right segment decoded incorrectly: %+v", right)
	}
}

func TestDecodeStatusModelineIgnoresAnotherFormat(t *testing.T) {
	section2 := []byte{2, 0, 1, 0, 0}
	section2 = append(section2, string8("mode")...)
	section2 = append(section2, 0, 0, 0, 0, 0, 0, 0)
	section2 = append(section2, string16("NORMAL")...)
	section2 = append(section2, string16("")...)
	packet := []byte{generated.OPGuiStatusBar, 1}
	packet = append(packet, section(0x0B, section2)...)
	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if status := command.Chrome.Status; len(status.Left) != 0 {
		t.Fatalf("a format this decoder does not read must not misparse: %+v", status.Left)
	}
}

func TestDecodeStatusPendingKeys(t *testing.T) {
	packet := []byte{generated.OPGuiStatusBar, 1}
	packet = append(packet, section(0x0E, string16("\"a2d"))...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Chrome.Status.PendingKeys != "\"a2d" {
		t.Fatalf("pending keys decoded incorrectly: %q", command.Chrome.Status.PendingKeys)
	}
}

func TestDecodeStatusPendingKeysAbsentSection(t *testing.T) {
	packet := []byte{generated.OPGuiStatusBar, 1}
	packet = append(packet, section(0x07, string16("ready"))...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Chrome.Status.PendingKeys != "" {
		t.Fatalf("absent pending-keys section should decode to empty, got %q", command.Chrome.Status.PendingKeys)
	}
}

func TestDecodeGutterChrome(t *testing.T) {
	window := section(0x01, []byte{0, 7, 0, 1, 0, 2, 0, 3, 1, 0, 80})
	config := section(0x02, []byte{0, 0, 0, 4, 0, 4, 2})
	entriesPayload := []byte{0, 2}
	entriesPayload = append(entriesPayload, 0, 0, 0, 4, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF)
	entriesPayload = append(entriesPayload, 0, 0, 0, 5, 3, 0, 0xFF, 0xFF, 0xFF, 0xFF)
	packet := []byte{generated.OPGuiGutter, 3}
	packet = append(packet, window...)
	packet = append(packet, config...)
	packet = append(packet, section(0x03, entriesPayload)...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	gutter := command.Chrome.WindowGutter
	if gutter.WindowID != 7 || gutter.ContentRow != 1 || gutter.ContentCol != 2 || gutter.CursorLine != 4 || gutter.LineNumberWidth != 4 || len(gutter.Entries) != 2 || gutter.Entries[1].DisplayType != 3 {
		t.Fatalf("gutter decoded incorrectly: %+v", gutter)
	}
}

func TestDecodeCursorDiagnosticOnRetainedGutter(t *testing.T) {
	resident := section(0x04, []byte{0, 0, 0, 44, 0, 0, 0, 9, 1})
	for _, tc := range []struct {
		name   string
		active byte
		line   byte
		text   string
		valid  bool
	}{
		{"active", 1, 4, "Expert: unused", true},
		{"inactive", 0, 4, "Expert: unused", false},
		{"outside the source extent", 1, 9, "Expert: unused", false},
		{"control characters", 1, 4, "Expert:\x1b[2J", false},
	} {
		window := section(0x01, []byte{0, 7, 0, 1, 0, 2, 0, 3, tc.active, 0, 80})
		config := section(0x02, []byte{0, 0, 0, tc.line, 0, 4, 2})
		packet := []byte{generated.OPGuiGutter, 4}
		packet = append(packet, window...)
		packet = append(packet, config...)
		packet = append(packet, resident...)
		packet = append(packet, section(0x09, append([]byte{0, byte(len(tc.text))}, tc.text...))...)
		command, err := DecodeCommand(packet)
		if err != nil {
			t.Fatal(err)
		}
		gutter := command.Chrome.WindowGutter
		if (gutter.DecodeError == "") != tc.valid || (tc.valid && gutter.CursorDiagnostic != tc.text) {
			t.Errorf("%s: diagnostic decoded as %q, error %q", tc.name, gutter.CursorDiagnostic, gutter.DecodeError)
		}
	}
}

func TestDecodeGutterDiagnosticOverview(t *testing.T) {
	window := section(0x01, []byte{0, 7, 0, 1, 0, 2, 0, 3, 1, 0, 80})
	config := section(0x02, []byte{0, 0, 0, 1, 1, 4, 2})
	entries := section(0x03, []byte{0, 0})
	header := func(revision, retain byte) []byte {
		return section(0x0A, []byte{0, 0, 0, 0, 0, 0, 0, revision, retain})
	}
	marks := func(pairs ...[2]byte) []byte {
		body := []byte{0, byte(len(pairs))}
		for _, pair := range pairs {
			body = append(body, 0, 0, 0, pair[0], pair[1])
		}
		return section(0x0B, body)
	}
	for _, tc := range []struct {
		name     string
		sections [][]byte
		valid    bool
	}{
		{"snapshot in two chunks", [][]byte{header(9, 0), marks([2]byte{3, 0}, [2]byte{8, 1}), marks([2]byte{40, 3})}, true},
		{"retain", [][]byte{header(9, 1)}, true},
		{"no overview", nil, true},
		{"snapshot without marks", [][]byte{header(9, 0)}, false},
		{"retain with marks", [][]byte{header(9, 1), marks([2]byte{3, 0})}, false},
		{"marks without a header", [][]byte{marks([2]byte{3, 0})}, false},
		{"revision zero", [][]byte{header(0, 0), marks()}, false},
		{"lines out of order across chunks", [][]byte{header(9, 0), marks([2]byte{8, 0}), marks([2]byte{8, 1})}, false},
		{"unknown severity", [][]byte{header(9, 0), marks([2]byte{3, 4})}, false},
	} {
		packet := []byte{generated.OPGuiGutter, byte(3 + len(tc.sections))}
		packet = append(packet, window...)
		packet = append(packet, config...)
		packet = append(packet, entries...)
		for _, s := range tc.sections {
			packet = append(packet, s...)
		}
		command, err := DecodeCommand(packet)
		if err != nil {
			t.Fatal(err)
		}
		if got := command.Chrome.WindowGutter.DecodeError; (got == "") != tc.valid {
			t.Errorf("%s: decode error %q, want valid %v", tc.name, got, tc.valid)
		}
	}
}

func TestDecodeGutterReviewMarks(t *testing.T) {
	window := section(0x01, []byte{0, 7, 0, 0, 0, 0, 0, 3, 1, 0, 80})
	config := section(0x02, []byte{0, 0, 0, 1, 1, 4, 2})
	entries := section(0x03, []byte{0, 0})
	mark := func(id uint64, kind byte) []byte {
		body := binary.BigEndian.AppendUint64([]byte{0, 1}, id)
		return section(0x0C, append(body, kind))
	}
	const removedID = 0x123456789ABCDEF0
	const addedID = 0xDEADBEEF12345678
	removed := mark(removedID, 1)
	added := mark(addedID, 2)
	for _, tc := range []struct {
		name  string
		parts [][]byte
		want  map[uint64]GutterReviewMarkKind
		valid bool
	}{
		{"multiple chunks", [][]byte{removed, added}, map[uint64]GutterReviewMarkKind{removedID: GutterReviewRemoved, addedID: GutterReviewAdded}, true},
		{"absent", nil, nil, true},
		{"empty", [][]byte{section(0x0C, []byte{0, 0})}, nil, true},
		{"duplicate across chunks", [][]byte{removed, mark(removedID, 2)}, nil, false},
		{"duplicate within chunk", [][]byte{section(0x0C, append(append([]byte{0, 2}, removed[5:]...), removed[5:]...))}, nil, false},
		{"unknown kind", [][]byte{mark(removedID, 3)}, nil, false},
		{"zero ID", [][]byte{mark(0, 1)}, nil, false},
		{"short count", [][]byte{section(0x0C, []byte{0})}, nil, false},
		{"short entry", [][]byte{section(0x0C, removed[3:len(removed)-1])}, nil, false},
		{"trailing bytes", [][]byte{section(0x0C, append([]byte{0, 0}, 0))}, nil, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			packet := []byte{generated.OPGuiGutter, byte(3 + len(tc.parts))}
			packet = append(packet, window...)
			packet = append(packet, config...)
			packet = append(packet, entries...)
			for _, part := range tc.parts {
				packet = append(packet, part...)
			}
			command, err := DecodeCommand(packet)
			if err != nil {
				t.Fatal(err)
			}
			gutter := command.Chrome.WindowGutter
			if (gutter.DecodeError == "") != tc.valid {
				t.Fatalf("decode error %q; valid = %v", gutter.DecodeError, tc.valid)
			}
			if !tc.valid {
				return
			}
			if len(gutter.ReviewMarks) != len(tc.want) {
				t.Fatalf("decoded marks %v, want %v", gutter.ReviewMarks, tc.want)
			}
			for id, kind := range tc.want {
				if gutter.ReviewMarks[id] != kind {
					t.Errorf("row %x: got %d, want %d", id, gutter.ReviewMarks[id], kind)
				}
			}
		})
	}
}

func TestDecodeResidentGutterChunksAndImplicitBaseline(t *testing.T) {
	window := section(0x01, []byte{0, 7, 0, 1, 0, 2, 0, 3, 1, 0, 80})
	config := section(0x02, []byte{0, 0, 0, 1, 1, 4, 2})
	resident := section(0x04, []byte{0, 0, 0, 44, 0, 0, 0, 4, 0})
	firstChunk := []byte{0, 1, 0, 0, 0, 1, 0, 1, 0xFF, 0xFF, 0xFF, 0xFF}
	secondChunk := []byte{0, 1, 0, 0, 0, 3, 0, 8, 0xFF, 0xFF, 0xFF, 0xFF, 0xAA, 0xBB, 0xCC, 1, 'A'}
	packet := []byte{generated.OPGuiGutter, 5}
	packet = append(packet, window...)
	packet = append(packet, config...)
	packet = append(packet, resident...)
	packet = append(packet, section(0x05, firstChunk)...)
	packet = append(packet, section(0x05, secondChunk)...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	gutter := command.Chrome.WindowGutter
	if gutter.DecodeError != "" || gutter.Resident == nil || gutter.Resident.ContentEpoch != 44 || gutter.EntryCount() != 4 || len(gutter.Resident.Overrides) != 2 {
		t.Fatalf("resident gutter decoded incorrectly: %+v", gutter)
	}
	baseline, ok := gutter.EntryAt(0)
	if !ok || baseline.BufferLine != 0 || baseline.DisplayType != 0 || baseline.SignType != 0 {
		t.Fatalf("implicit baseline = %+v, %v", baseline, ok)
	}
	annotation, ok := gutter.EntryAt(3)
	if !ok || annotation.SignType != 8 || annotation.SignFG != 0xAABBCC || annotation.SignText != "A" {
		t.Fatalf("chunked annotation override = %+v, %v", annotation, ok)
	}
}

func TestDecodeResidentGutterAcceptsExplicitEmptySnapshot(t *testing.T) {
	window := section(0x01, []byte{0, 7, 0, 0, 0, 0, 0, 3, 1, 0, 80})
	config := section(0x02, []byte{0, 0, 0, 1, 1, 4, 2})
	resident := section(0x04, []byte{0, 0, 0, 44, 0, 0, 0, 4, 0})
	packet := []byte{generated.OPGuiGutter, 4}
	packet = append(packet, window...)
	packet = append(packet, config...)
	packet = append(packet, resident...)
	packet = append(packet, section(0x05, []byte{0, 0})...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	gutter := command.Chrome.WindowGutter
	if gutter.DecodeError != "" || gutter.Resident == nil || len(gutter.Resident.Overrides) != 0 {
		t.Fatalf("explicit empty resident snapshot decoded incorrectly: %+v", gutter)
	}
}

func TestDecodeResidentGutterRequiresWindowAndConfig(t *testing.T) {
	window := section(0x01, []byte{0, 7, 0, 0, 0, 0, 0, 3, 1, 0, 80})
	config := section(0x02, []byte{0, 0, 0, 1, 1, 4, 2})
	resident := section(0x04, []byte{0, 0, 0, 44, 0, 0, 0, 4, 0})
	overrides := section(0x05, []byte{0, 0})

	for name, sections := range map[string][][]byte{
		"missing config": {window, resident, overrides},
		"missing window": {config, resident, overrides},
	} {
		t.Run(name, func(t *testing.T) {
			packet := []byte{generated.OPGuiGutter, byte(len(sections))}
			for _, section := range sections {
				packet = append(packet, section...)
			}
			command, err := DecodeCommand(packet)
			if err != nil {
				t.Fatalf("DecodeCommand returned error: %v", err)
			}
			if command.Chrome.WindowGutter.DecodeError == "" {
				t.Fatalf("resident gutter with %s was accepted", name)
			}
		})
	}
}

func TestDecodeResidentGutterRejectsSnapshotWithoutOverrideSection(t *testing.T) {
	window := section(0x01, []byte{0, 7, 0, 0, 0, 0, 0, 3, 1, 0, 80})
	resident := section(0x04, []byte{0, 0, 0, 44, 0, 0, 0, 4, 0})
	packet := []byte{generated.OPGuiGutter, 2}
	packet = append(packet, window...)
	packet = append(packet, resident...)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Chrome.WindowGutter.DecodeError == "" {
		t.Fatal("resident snapshot without section 0x05 was accepted")
	}
}

func TestDecodeGutterAuthorshipChecksRevisionAndExactRegions(t *testing.T) {
	window := section(0x01, []byte{0, 7, 0, 0, 0, 0, 0, 3, 1, 0, 80})
	config := section(0x02, []byte{0, 0, 0, 1, 1, 4, 2})
	patch := section(0x06, []byte{2, 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 6})
	keep := section(0x07, []byte{0, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 2, 0, 0, 0, 6})
	pending := section(0x08, []byte{0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 41, 0, 0, 0, 5, 0, 0, 0, 2, 0, 0, 0, 6})
	decode := func(parts ...[]byte) Gutter {
		packet := []byte{generated.OPGuiGutter, byte(len(parts) + 2)}
		for _, part := range append([][]byte{window, config}, parts...) {
			packet = append(packet, part...)
		}
		command, err := DecodeCommand(packet)
		if err != nil {
			t.Fatal(err)
		}
		return command.Chrome.WindowGutter
	}

	t.Run("keep", func(t *testing.T) {
		gutter := decode(patch, keep, pending)
		if gutter.DecodeError != "" || gutter.AuthorshipUpdate == nil {
			t.Fatalf("authorship patch was not decoded: %+v", gutter)
		}
		update := gutter.AuthorshipUpdate
		if update.Base != 5 || update.Revision != 6 || len(update.Added) != 1 || len(update.Removed) != 1 {
			t.Fatalf("wrong patch references: %+v", update)
		}
		if update.Added[0] != (AuthoredGutterRegion{Role: AuthoredGutterKept, FirstLine: 5, FirstColumn: 2, LastLine: 6}) ||
			update.Removed[0] != (AuthoredGutterRegion{Role: AuthoredGutterPending, Unit: 41, FirstLine: 5, FirstColumn: 2, LastLine: 6}) {
			t.Fatalf("wrong authored regions: %+v", update)
		}
	})

	t.Run("regions without a header", func(t *testing.T) {
		if decode(keep).DecodeError == "" {
			t.Fatal("accepted an authored region without an update")
		}
	})

	t.Run("deletion with no unit", func(t *testing.T) {
		bad := append([]byte(nil), keep...)
		bad[5] = AuthoredGutterDeletion
		if decode(patch, bad).DecodeError == "" {
			t.Fatal("accepted an unaddressable deletion")
		}
	})
}

func TestDecodeWindowOverlaySections(t *testing.T) {
	header := section32(0x01, []byte{0, 7, 3, 0, 1, 0, 2, 0, 0, 0, 0, 0, 0, 9})
	rows := section32(0x02, []byte{0, 0, 0, 0})
	selection := section32(0x03, []byte{1, 0, 0, 0, 1, 0, 0, 0, 4})
	search := section32(0x04, []byte{0, 1, 0, 0, 0, 2, 0, 5, 1})
	diagnostics := section32(0x05, []byte{0, 1, 0, 0, 0, 2, 0, 0, 0, 5, 0})
	highlights := section32(0x06, []byte{0, 1, 0, 0, 0, 3, 0, 0, 0, 6, 2})
	annotationPayload := []byte{0, 1, 0, 0, 1, 0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33}
	annotationPayload = append(annotationPayload, string16("note")...)
	annotations := section32(0x07, annotationPayload)
	geometryPayload := make([]byte, 69)
	geometryPayload[1] = 7
	binary.BigEndian.PutUint32(geometryPayload[56:60], 100_000)
	geometryPayload[65] = 3
	geometryPayload[67] = 2
	geometry := section32(0x08, geometryPayload)
	packet := windowContentPacket(header, rows, selection, search, diagnostics, highlights, annotations, geometry)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	window := command.Window
	if window.Selection.Type != 1 || len(window.SearchMatches) != 1 || len(window.Diagnostics) != 1 || len(window.Highlights) != 1 || len(window.Annotations) != 1 || !window.GeometrySet {
		t.Fatalf("overlay sections decoded incorrectly: %+v", window)
	}
	if window.Annotations[0].Text != "note" || window.Geometry.WindowID != 7 || window.Geometry.VisualRowOffset != 100_000 || window.Geometry.LineNumberWidth != 3 || window.Geometry.SignColWidth != 2 {
		t.Fatalf("annotation/geometry decoded incorrectly: %+v", window)
	}
}

func TestDecodeWindowOverlayGeometryFailureLeavesGeometryUnset(t *testing.T) {
	header := section32(0x01, []byte{0, 7, 3, 0, 1, 0, 2, 0, 0, 0, 0, 0, 0, 9})
	rows := section32(0x02, []byte{0, 0, 0, 0})
	geometryPayload := make([]byte, 69)
	geometryPayload[1] = 7
	geometryPayload[65] = 3
	geometryPayload[67] = 2
	geometryPayload[68] = 1
	geometry := section32(0x08, geometryPayload)
	packet := windowContentPacket(header, rows, geometry)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if command.Window.GeometrySet {
		t.Fatalf("malformed geometry should leave GeometrySet unset: %+v", command.Window)
	}
}

func TestDecodeWindowCursorlineSection(t *testing.T) {
	header := section32(0x01, []byte{0, 7, 3, 0, 1, 0, 2, 0, 0, 0, 0, 0, 0, 9})
	rows := section32(0x02, []byte{0, 0, 0, 0})
	cursorline := section32(0x09, []byte{0, 1, 0x11, 0x22, 0x33})
	packet := windowContentPacket(header, rows, cursorline)

	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand returned error: %v", err)
	}
	if !command.Window.Cursorline.Visible || command.Window.Cursorline.Row != 1 || command.Window.Cursorline.BG != 0x112233 {
		t.Fatalf("cursorline decoded incorrectly: %+v", command.Window.Cursorline)
	}
}

func TestDecodeGUIFocusOwner(t *testing.T) {
	if generated.ProtocolVersion < 30 {
		t.Fatal("hover and launchpad focus owners require the v30 handshake")
	}
	tests := []struct {
		name      string
		responder uint8
		surface   uint8
	}{
		{"editor", 0, 0},
		{"file_tree", 0, 1},
		{"agent", 0, 2},
		{"git_status", 0, 3},
		{"conflict", 0, 4},
		{"inline_edit", 3, 5},
		{"inline_ask", 0, 6},
		{"prompt", 0, 7},
		{"picker", 1, 8},
		{"completion", 0, 9},
		{"command_completion", 0, 10},
		{"search", 2, 11},
		{"hover_popup", 0, 12},
		{"empty_state", 0, 13},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			payload := []byte{generated.OPGuiFocusOwner, 0, 10, tt.responder, tt.surface, 0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0}
			// DecodeCommand receives the remaining batch, not just this command.
			batch := append(payload, generated.OPCommitFrame, 0, 0, 0, 7, 0, 0, 0, 0)
			command, err := DecodeCommand(batch)
			if err != nil {
				t.Fatalf("DecodeCommand returned error: %v", err)
			}
			if command.Kind != CommandChrome || command.Size != 13 || command.Chrome.Bytes != 13 {
				t.Fatalf("focus owner framing = kind %v, size %d, chrome bytes %d", command.Kind, command.Size, command.Chrome.Bytes)
			}
			if command.Chrome.Opcode != generated.OPGuiFocusOwner || command.Chrome.Name != "focus owner" || command.Chrome.Summary != "committed focus owner" {
				t.Fatalf("focus owner chrome metadata = %+v", command.Chrome)
			}
			want := generated.GuiFocusOwnerFields{
				Responder:  tt.responder,
				Surface:    tt.surface,
				WindowID:   0x12345678,
				Generation: 0x9ABCDEF0,
			}
			if command.Chrome.FocusOwner != want {
				t.Fatalf("focus owner = %+v, want %+v", command.Chrome.FocusOwner, want)
			}
			next, err := DecodeCommand(batch[command.Size:])
			if err != nil || next.Kind != CommandCommitFrame || next.FrameSeq != 7 {
				t.Fatalf("following commit = %+v, err = %v", next, err)
			}
		})
	}
}

func TestDecodeGUIFocusOwnerRejectsTruncation(t *testing.T) {
	payload := []byte{generated.OPGuiFocusOwner, 0, 10, 1, 8, 0, 0, 0, 7, 0, 0, 0, 9}
	for size := 1; size < len(payload); size++ {
		t.Run(fmt.Sprintf("bytes_%d", size), func(t *testing.T) {
			if command, err := DecodeCommand(payload[:size]); err == nil {
				t.Fatalf("truncated focus owner accepted: %+v", command)
			}
		})
	}
}

func TestDecodeGUIFocusOwnerRejectsWrongPayloadLength(t *testing.T) {
	for _, length := range []uint16{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 11, 256, 65535} {
		t.Run(fmt.Sprintf("length_%d", length), func(t *testing.T) {
			payload := make([]byte, 3+int(length))
			payload[0] = generated.OPGuiFocusOwner
			binary.BigEndian.PutUint16(payload[1:3], length)
			// Even a complete envelope followed by another command is invalid
			// unless its own body is exactly 10 bytes.
			payload = append(payload, generated.OPCommitFrame, 0, 0, 0, 7, 0, 0, 0, 0)
			if command, err := DecodeCommand(payload); err == nil {
				t.Fatalf("wrong focus owner payload length accepted: %+v", command)
			}
		})
	}
}

func TestDecodeRemainingSemanticChrome(t *testing.T) {
	cursorline := []byte{generated.OPGuiCursorline, 0, 4, 0x11, 0x22, 0x33}
	command, err := DecodeCommand(cursorline)
	if err != nil {
		t.Fatalf("DecodeCommand cursorline returned error: %v", err)
	}
	if !command.Chrome.CursorlineChrome.Visible || command.Chrome.CursorlineChrome.Row != 4 || command.Chrome.CursorlineChrome.BG != 0x112233 {
		t.Fatalf("cursorline decoded incorrectly: %+v", command.Chrome.CursorlineChrome)
	}

	indentPayload := []byte{0, 7, 2, 0xFF, 0xFF, 2, 0, 2, 0, 4, 0, 2, 1, 2}
	indent := append([]byte{generated.OPGuiIndentGuides, 0, byte(len(indentPayload))}, indentPayload...)
	command, err = DecodeCommand(indent)
	if err != nil {
		t.Fatalf("DecodeCommand indent guides returned error: %v", err)
	}
	if command.Chrome.IndentGuides.WindowID != 7 || len(command.Chrome.IndentGuides.GuideCols) != 2 || len(command.Chrome.IndentGuides.IndentLevels) != 2 {
		t.Fatalf("indent guides decoded incorrectly: %+v", command.Chrome.IndentGuides)
	}

	emptyIndentPayload := []byte{0, 7, 2, 0xFF, 0xFF, 0}
	emptyIndent := append([]byte{generated.OPGuiIndentGuides, 0, byte(len(emptyIndentPayload))}, emptyIndentPayload...)
	command, err = DecodeCommand(emptyIndent)
	if err != nil {
		t.Fatalf("DecodeCommand empty indent guides returned error: %v", err)
	}
	if command.Chrome.IndentGuides.WindowID != 7 || len(command.Chrome.IndentGuides.GuideCols) != 0 {
		t.Fatalf("empty indent guides decoded incorrectly: %+v", command.Chrome.IndentGuides)
	}

	selectionPayload := append([]byte{1, 0, 0, 0, 7}, string16("row-1")...)
	selection := append([]byte{generated.OPGuiFileTreeSelection, 0, byte(len(selectionPayload))}, selectionPayload...)
	command, err = DecodeCommand(selection)
	if err != nil {
		t.Fatalf("DecodeCommand file tree selection returned error: %v", err)
	}
	if command.Chrome.FileTreeSelection.Generation != 7 || !command.Chrome.FileTreeSelection.Focused || command.Chrome.FileTreeSelection.SelectedID != "row-1" {
		t.Fatalf("file tree selection decoded incorrectly: %+v", command.Chrome.FileTreeSelection)
	}

	completionSelectionPayload := append([]byte{0, 0, 0, 8, 6, 'c', 'm', 'p', '-', '4', '2'}, string16("docs")...)
	completionSelection := append([]byte{generated.OPGuiCompletionSelection, 0, byte(len(completionSelectionPayload))}, completionSelectionPayload...)
	command, err = DecodeCommand(completionSelection)
	if err != nil {
		t.Fatalf("DecodeCommand completion selection returned error: %v", err)
	}
	if command.Chrome.CompletionSelection.Generation != 8 || command.Chrome.CompletionSelection.SelectedID != "cmp-42" || command.Chrome.CompletionSelection.Documentation != "docs" {
		t.Fatalf("completion selection decoded incorrectly: %+v", command.Chrome.CompletionSelection)
	}

	pickerSelectionPayload := []byte{0, 0, 0, 9, 0, 0, 0, 12, 0, 0, 0, 13}
	pickerSelection := append([]byte{generated.OPGuiPickerSelection, 0, byte(len(pickerSelectionPayload))}, pickerSelectionPayload...)
	command, err = DecodeCommand(pickerSelection)
	if err != nil {
		t.Fatalf("DecodeCommand picker selection returned error: %v", err)
	}
	if command.Chrome.PickerSelection.Generation != 9 || command.Chrome.PickerSelection.SelectedID != 12 {
		t.Fatalf("picker selection decoded incorrectly: %+v", command.Chrome.PickerSelection)
	}

	lineSpacing := []byte{generated.OPGuiLineSpacing, 0, 2, 0, 120}
	command, err = DecodeCommand(lineSpacing)
	if err != nil {
		t.Fatalf("DecodeCommand line spacing returned error: %v", err)
	}
	if command.Kind != CommandNoop || command.Size != len(lineSpacing) {
		t.Fatalf("line spacing should be a bounded native-only no-op: %+v", command)
	}

	cursorAnimation := []byte{generated.OPGuiCursorAnimation, 0, 1, 1}
	command, err = DecodeCommand(cursorAnimation)
	if err != nil {
		t.Fatalf("DecodeCommand cursor animation returned error: %v", err)
	}
	if command.Kind != CommandNoop || command.Size != len(cursorAnimation) {
		t.Fatalf("cursor animation should be a bounded native-only no-op: %+v", command)
	}

	configState := []byte{generated.OPGuiConfigState, 0, 0}
	command, err = DecodeCommand(configState)
	if err != nil {
		t.Fatalf("DecodeCommand config state returned error: %v", err)
	}
	if command.Kind != CommandNoop || command.Size != len(configState) {
		t.Fatalf("config state should be a bounded native-only no-op: %+v", command)
	}
}

func TestDecodeThemeAndEverydayChrome(t *testing.T) {
	packet := []byte{generated.OPGuiTheme, 2, 0x40, 0x11, 0x22, 0x33, 0x30, 0x44, 0x55, 0x66, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0}
	first, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand theme returned error: %v", err)
	}
	if first.Size != len(packet)-9 || first.Chrome.Theme.Colors[0x40] != 0x112233 {
		t.Fatalf("theme decoded incorrectly: size=%d theme=%+v", first.Size, first.Chrome.Theme)
	}

	git := []byte{generated.OPGuiGitStatus, 1, 0, 0, 2, 0, 1}
	git = append(git, string16("main")...)
	git = append(git, 0, 1, 0, 0, 0, 7, 1, 2)
	git = append(git, string16("lib/main.ex")...)
	git = append(git, 0)
	git = append(git, string16("/repo")...)
	git = append(git, string16("last commit")...)
	git = append(git, 0, 3, 0, 0, 0, 4, 2)
	git = append(git, 0, 0, 0, 1, 0, 0, 0, 42)
	git = append(git, 0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef)
	// An empty empty_list (empty glyph, title and why; selected 0; no actions): the tree is not clean.
	git = append(git, 0, 0, 0, 0, 0, 0, 0)
	// Trailing commit_frame is a fixed:9 sentinel (opcode + frame_seq + echoed input_seq).
	git = append(git, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)
	command, err := DecodeCommand(git)
	if err != nil {
		t.Fatalf("DecodeCommand git returned error: %v", err)
	}
	if command.Size != len(git)-9 || command.Chrome.Git.Branch != "main" || command.Chrome.Git.Ahead != 2 || len(command.Chrome.Git.Entries) != 1 || command.Chrome.Git.StashCount != 3 || command.Chrome.Git.TerminalCursor != 4 || command.Chrome.Git.TerminalCollapsed != 2 {
		t.Fatalf("git decoded incorrectly: size=%d git=%+v", command.Size, command.Chrome.Git)
	}
	if command.Chrome.Git.PanelID != 0x1_0000_002a || command.Chrome.Git.CommitTargetID != 0x0123_4567_89ab_cdef {
		t.Fatalf("git identities decoded incorrectly: panel=%#x commit target=%#x", command.Chrome.Git.PanelID, command.Chrome.Git.CommitTargetID)
	}

	searchPayload := []byte{1, 0, 0, 0, 9, 0, 0, 0, 12, 0x03}
	searchPayload = append(searchPayload, string16("λ")...)
	searchPayload = append(searchPayload, 0, 0, 0, 7, 0, 0, 0, 2, 2)
	search := append([]byte{generated.OPGuiSearchState, 0, byte(len(searchPayload))}, searchPayload...)
	command, err = DecodeCommand(search)
	if err != nil {
		t.Fatalf("DecodeCommand search returned error: %v", err)
	}
	if !command.Chrome.Search.Active || command.Chrome.Search.Count != 9 || command.Chrome.Search.CurrentIndex != 12 || command.Chrome.Search.Query != "λ" || command.Chrome.Search.SessionID != 7 || command.Chrome.Search.AcknowledgedEditSeq != 2 || command.Chrome.Search.Status != 2 {
		t.Fatalf("search decoded incorrectly: %+v", command.Chrome.Search)
	}

}

func TestDecodeTransientOverlayChrome(t *testing.T) {
	segment := append([]byte{15, 1, 2}, string16("hover text")...)
	line := append([]byte{0, 0, 1}, segment...)
	hover := []byte{generated.OPGuiHoverPopup, 1, 0, 4, 0, 8, 1, 0, 0, 0, 1}
	hover = append(hover, line...)
	command, err := DecodeCommand(hover)
	if err != nil {
		t.Fatalf("DecodeCommand hover returned error: %v", err)
	}
	if !command.Chrome.Hover.Visible || command.Chrome.Hover.AnchorRow != 4 || len(command.Chrome.Hover.Lines) != 1 {
		t.Fatalf("hover decoded incorrectly: %+v", command.Chrome.Hover)
	}
	if segment := command.Chrome.Hover.Lines[0].Segments[0]; segment.LinkID != 258 || segment.Text != "hover text" || segment.Style != 15 {
		t.Fatalf("hover link decoded incorrectly: %+v", segment)
	}

	// The native Focus bit must not hide the terminal's existing actions.
	actionPayload := append([]byte{1, 0, 0, 0, 0, 0, 0, 0, 42, 0x03}, string16("Open docs")...)
	actionPayload = append(actionPayload, string16("↩")...)
	action := append([]byte{generated.OPGuiHoverAction, 0, byte(len(actionPayload))}, actionPayload...)
	command, err = DecodeCommand(action)
	if err != nil {
		t.Fatalf("DecodeCommand hover action returned error: %v", err)
	}
	if command.Chrome.HoverAction != (HoverAction{Offer: 42, Actions: true, OpenLabel: "Open docs", OpenKey: "↩"}) {
		t.Fatalf("hover action decoded incorrectly: %+v", command.Chrome.HoverAction)
	}

	param := append(string16("arg"), string16("argument docs")...)
	sig := append(string16("fun(arg)"), string16("signature docs")...)
	sig = append(sig, 1)
	sig = append(sig, param...)
	signature := []byte{generated.OPGuiSignatureHelp, 1, 0, 2, 0, 3, 0, 0, 1}
	signature = append(signature, sig...)
	command, err = DecodeCommand(signature)
	if err != nil {
		t.Fatalf("DecodeCommand signature returned error: %v", err)
	}
	if !command.Chrome.Signature.Visible || len(command.Chrome.Signature.Signatures) != 1 || command.Chrome.Signature.Signatures[0].Label != "fun(arg)" {
		t.Fatalf("signature decoded incorrectly: %+v", command.Chrome.Signature)
	}

	float := []byte{generated.OPGuiFloatPopup, 1, 0, 20, 0, 5}
	float = append(float, string16("Menu")...)
	float = append(float, 0, 1)
	float = append(float, string16("one line")...)
	command, err = DecodeCommand(float)
	if err != nil {
		t.Fatalf("DecodeCommand float returned error: %v", err)
	}
	if !command.Chrome.Float.Visible || command.Chrome.Float.Title != "Menu" || len(command.Chrome.Float.Lines) != 1 {
		t.Fatalf("float decoded incorrectly: %+v", command.Chrome.Float)
	}
}

func TestDecodeNotificationsAndSidebarChrome(t *testing.T) {
	note := string16("n1")
	note = append(note, 0, 1)
	note = append(note, make([]byte, 8)...)
	note = append(note, make([]byte, 8)...)
	note = append(note, 0, 0, 0, 10)
	note = append(note, string16("Build passed")...)
	note = append(note, string16("all checks green")...)
	note = append(note, string16("ci")...)
	note = append(note, 0)
	notesPayload := []byte{1, 0, 1}
	notesPayload = append(notesPayload, note...)
	packet := append([]byte{generated.OPGuiNotifications, byte(len(notesPayload) >> 8), byte(len(notesPayload))}, notesPayload...)
	command, err := DecodeCommand(packet)
	if err != nil {
		t.Fatalf("DecodeCommand notifications returned error: %v", err)
	}
	if !command.Chrome.Notifications.Visible || len(command.Chrome.Notifications.Items) != 1 || command.Chrome.Notifications.Items[0].Title != "Build passed" {
		t.Fatalf("notifications decoded incorrectly: %+v", command.Chrome.Notifications)
	}

	sidebarEntry := string16("files")
	sidebarEntry = append(sidebarEntry, string16("Files")...)
	sidebarEntry = append(sidebarEntry, string16("file_tree")...)
	sidebarEntry = append(sidebarEntry, string16("*")...)
	sidebarEntry = append(sidebarEntry, 0, 1, 0x03, 0, 32, 0, 2)
	sidebarsPayload := []byte{1, 0, 1}
	sidebarsPayload = append(sidebarsPayload, string16("files")...)
	sidebarsPayload = append(sidebarsPayload, sidebarEntry...)
	sidebars := append([]byte{generated.OPGuiSidebars, 0, 0, 0, byte(len(sidebarsPayload))}, sidebarsPayload...)
	command, err = DecodeCommand(sidebars)
	if err != nil {
		t.Fatalf("DecodeCommand sidebars returned error: %v", err)
	}
	if command.Chrome.Name != "sidebars" || len(command.Chrome.Sidebars.Items) != 1 || !command.Chrome.Sidebars.Items[0].Focused {
		t.Fatalf("sidebars decoded incorrectly: name=%q sidebars=%+v", command.Chrome.Name, command.Chrome.Sidebars)
	}

	overlayEntry := string8("gitlens")
	overlayEntry = append(overlayEntry, string8("cursor")...)
	overlayEntry = append(overlayEntry, 0, 7, 0, 2, 0, 4, 2, 0xAA, 0xBB, 0xCC, 200)
	overlayEntry = append(overlayEntry, string16("branch")...)
	overlayPayload := append([]byte{1}, overlayEntry...)
	overlay := append([]byte{generated.OPGuiExtensionOverlay, byte(len(overlayPayload) >> 8), byte(len(overlayPayload))}, overlayPayload...)
	command, err = DecodeCommand(overlay)
	if err != nil {
		t.Fatalf("DecodeCommand extension overlay returned error: %v", err)
	}
	if len(command.Chrome.Overlay.Entries) != 1 || command.Chrome.Overlay.Entries[0].Content != "branch" {
		t.Fatalf("extension overlay decoded incorrectly: %+v", command.Chrome.Overlay)
	}

	panelEntry := string8("ext")
	panelEntry = append(panelEntry, string8("panel")...)
	panelEntry = append(panelEntry, string8("Panel")...)
	panelEntry = append(panelEntry, 0, 1, 12, 1, 1, 0)
	panelEntry = append(panelEntry, string16("hello")...)
	extPayload := append([]byte{1}, panelEntry...)
	extPanel := append([]byte{generated.OPGuiExtensionPanel, byte(len(extPayload) >> 8), byte(len(extPayload))}, extPayload...)
	command, err = DecodeCommand(extPanel)
	if err != nil {
		t.Fatalf("DecodeCommand extension panel returned error: %v", err)
	}
	if len(command.Chrome.Extensions.Panels) != 1 || command.Chrome.Extensions.Panels[0].Title != "Panel" || len(command.Chrome.Extensions.Panels[0].Blocks) != 1 {
		t.Fatalf("extension panel decoded incorrectly: %+v", command.Chrome.Extensions)
	}

	node := string8("<0.1.0>")
	node = append(node, string8("")...)
	node = append(node, string16("Editor")...)
	node = append(node, 4, 0, 0, 0, 0, 100, 0, 2, 0, 0, 0, 50)
	obsPayload := section(0x01, []byte{1, 0, 1})
	obsPayload = append(obsPayload, section(0x02, node)...)
	obs := append([]byte{generated.OPGuiObservatory, 0, 0, 0, byte(len(obsPayload))}, obsPayload...)
	command, err = DecodeCommand(obs)
	if err != nil {
		t.Fatalf("DecodeCommand observatory returned error: %v", err)
	}
	if !command.Chrome.Observatory.Visible || len(command.Chrome.Observatory.Nodes) != 1 || command.Chrome.Observatory.Nodes[0].Name != "Editor" {
		t.Fatalf("observatory decoded incorrectly: %+v", command.Chrome.Observatory)
	}
}

func TestDecodeAgentChatSkipsRetiredMessagesSection(t *testing.T) {
	chat := []byte{generated.OPGuiAgentChat, 5}
	prompt := string16("fix")
	prompt = append(prompt, 2, 0, 1, 0, 3, 1, 4)
	retired := []byte{0xFF, 1, 0, 1}
	messageBody := append([]byte{0x01}, u32Bytes(2)...)
	messageBody = append(messageBody, []byte("hi")...)
	retired = append(retired, u32Bytes(uint32(4+len(messageBody)))...)
	retired = append(retired, u32Bytes(1)...)
	retired = append(retired, messageBody...)
	chat = append(chat, section(0x01, []byte{1, 1})...)
	chat = append(chat, section(0x02, string16("gpt"))...)
	chat = append(chat, section(0x06, retired)...)
	chat = append(chat, section(0x03, prompt)...)
	chat = append(chat, section(0x09, []byte{1})...)
	command, err := DecodeCommand(chat)
	if err != nil {
		t.Fatalf("DecodeCommand chat returned error: %v", err)
	}
	if command.Size != len(chat) {
		t.Fatalf("consumed = %d, want %d", command.Size, len(chat))
	}
	got := command.Chrome.AgentChat
	if !got.Visible || got.Status != 1 || got.ModelName != "gpt" || got.Prompt != "fix" || got.PromptLineCount != 2 || got.PromptCursorLine != 1 || got.PromptCursorCol != 3 || got.PromptVimMode != 1 || got.PromptVisibleRows != 4 || !got.InputFocused || got.ThinkingLevel != "" || got.Pending != "" || len(got.Completion) != 0 {
		t.Fatalf("agent chat decoded incorrectly: %+v", got)
	}
	if command.Chrome.Summary != "gpt" {
		t.Fatalf("agent chat summary = %q, want %q", command.Chrome.Summary, "gpt")
	}
}

func TestDecodeAgentChatInputFocusedSectionRoundTripAndDefault(t *testing.T) {
	for _, test := range []struct {
		name     string
		sections [][]byte
		want     bool
	}{
		{name: "focused", sections: [][]byte{section(0x01, []byte{1, 0}), section(0x09, []byte{1})}, want: true},
		{name: "not focused", sections: [][]byte{section(0x01, []byte{1, 0}), section(0x09, []byte{0})}, want: false},
		{name: "absent defaults false", sections: [][]byte{section(0x01, []byte{1, 0})}, want: false},
	} {
		t.Run(test.name, func(t *testing.T) {
			payload := []byte{generated.OPGuiAgentChat, byte(len(test.sections))}
			for _, encoded := range test.sections {
				payload = append(payload, encoded...)
			}
			command, err := DecodeCommand(payload)
			if err != nil {
				t.Fatalf("DecodeCommand returned error: %v", err)
			}
			if command.Size != len(payload) {
				t.Fatalf("consumed = %d, want %d", command.Size, len(payload))
			}
			if got := command.Chrome.AgentChat.InputFocused; got != test.want {
				t.Fatalf("InputFocused = %v, want %v", got, test.want)
			}
		})
	}
}

func TestDecodeAgentChatKeepsDraftAndExplicitAvailability(t *testing.T) {
	retry := AgentStartRemedy{Kind: AgentStartRemedyRetry, Label: "Retry", KeyHint: "r"}
	setUp := AgentStartRemedy{Kind: AgentStartRemedySetUpProvider, Label: "Set up provider", KeyHint: "s"}
	saved := "Your draft is saved. SPC a n starts a new session."
	for _, fixture := range []struct {
		kind   AgentChatLifecycle
		reason string
		remedy AgentStartRemedy
		notice AgentLifecycleNotice
	}{
		{AgentChatConversation, "", AgentStartRemedy{}, AgentLifecycleNotice{}},
		{AgentChatStarting, "", AgentStartRemedy{}, AgentLifecycleNotice{Headline: "Starting Agent"}},
		{AgentChatFailed, "Could not connect to café.", retry, AgentLifecycleNotice{Headline: "Agent session stopped", Note: saved}},
		{AgentChatFailed, "No Agent provider is set up yet.", setUp, AgentLifecycleNotice{Headline: "Agent needs setup", Note: "Your draft is saved."}},
		{AgentChatFailed, "The composer is unavailable.", AgentStartRemedy{}, AgentLifecycleNotice{Headline: "Agent unavailable"}},
		{AgentChatUnavailable, "", AgentStartRemedy{}, AgentLifecycleNotice{Headline: "No active Agent session", Note: saved}},
	} {
		payload := []byte{generated.OPGuiAgentChat, 2}
		payload = append(payload, section(0x01, []byte{1, 0})...)
		payload = append(payload, section(0x03, string16("unfinished"))...)
		if fixture.kind != AgentChatConversation {
			payload[1]++
			payload = append(payload, section(0x0F, lifecycleBody(fixture.kind, fixture.reason, fixture.remedy, fixture.notice))...)
		}
		cmd, err := DecodeCommand(payload)
		if err != nil {
			t.Fatal(err)
		}
		chat := cmd.Chrome.AgentChat
		if cmd.Size != len(payload) || !chat.Visible || chat.Prompt != "unfinished" ||
			chat.Lifecycle != fixture.kind || chat.LifecycleReason != fixture.reason ||
			chat.LifecycleRemedy != fixture.remedy || chat.LifecycleNotice != fixture.notice {
			t.Fatalf("expected %v with the draft preserved, got %+v", fixture.kind, chat)
		}
	}
}

func TestDecodeAgentChatIgnoresMalformedLifecycle(t *testing.T) {
	retry := AgentStartRemedy{Kind: AgentStartRemedyRetry, Label: "Retry", KeyHint: "r"}
	notice := AgentLifecycleNotice{Headline: "Agent could not start", Note: "Your draft is saved."}
	valid := lifecycleBody(AgentChatFailed, "The Agent took too long to start.", retry, notice)
	for name, body := range map[string][]byte{
		"truncated note":       valid[:len(valid)-1],
		"trailing byte":        append(append([]byte{}, valid...), 0),
		"unknown remedy":       lifecycleBody(AgentChatFailed, "x.", AgentStartRemedy{Kind: 3, Label: "Go"}, notice),
		"remedy without label": lifecycleBody(AgentChatFailed, "x.", AgentStartRemedy{Kind: AgentStartRemedyRetry}, notice),
		"reason only (v42)":    append([]byte{byte(AgentChatFailed)}, string16("old")...),
		"no notice (v43)":      valid[:len(valid)-len(string16(notice.Headline))-len(string16(notice.Note))],
	} {
		payload := []byte{generated.OPGuiAgentChat, 1}
		payload = append(payload, section(0x0F, body)...)
		cmd, err := DecodeCommand(payload)
		if err != nil {
			t.Fatal(err)
		}
		if chat := cmd.Chrome.AgentChat; chat.Lifecycle != AgentChatConversation || chat.LifecycleRemedy != (AgentStartRemedy{}) ||
			chat.LifecycleNotice != (AgentLifecycleNotice{}) {
			t.Fatalf("%s: expected the malformed lifecycle to be ignored, got %+v", name, chat)
		}
	}
}

func TestEncodeGUIAgentStartRemedySendsOnlyKnownRemedies(t *testing.T) {
	for kind, want := range map[AgentStartRemedyKind][]byte{
		AgentStartRemedyNone:          nil,
		AgentStartRemedyRetry:         {generated.OPGuiAction, generated.GUIActionAgentStartRemedy, 1},
		AgentStartRemedySetUpProvider: {generated.OPGuiAction, generated.GUIActionAgentStartRemedy, 2},
		3:                             nil,
	} {
		if got := EncodeGUIAgentStartRemedy(kind); !bytes.Equal(got, want) {
			t.Fatalf("remedy %d: got %v, want %v", kind, got, want)
		}
	}
}

func lifecycleBody(kind AgentChatLifecycle, reason string, remedy AgentStartRemedy, notice AgentLifecycleNotice) []byte {
	body := append([]byte{byte(kind)}, string16(reason)...)
	body = append(body, byte(remedy.Kind))
	body = append(body, string16(remedy.Label)...)
	body = append(body, string16(remedy.KeyHint)...)
	body = append(body, string16(notice.Headline)...)
	return append(body, string16(notice.Note)...)
}

func TestDecodeAgentTimelineChrome(t *testing.T) {
	timelinePayload := []byte{1, 0xFF, 0xFF, 1, 3}
	timelinePayload = append(timelinePayload, string8("apply_patch")...)
	timelinePayload = append(timelinePayload, 0, 0, 0, 4)
	timelinePayload = append(timelinePayload, 0) // file count
	timelinePayload = appendWireU32(timelinePayload, 23)
	timelinePayload = append(timelinePayload, string16("path:call-2")...)
	timeline := append([]byte{generated.OPGuiEditTimeline, byte(len(timelinePayload) >> 8), byte(len(timelinePayload))}, timelinePayload...)
	command, err := DecodeCommand(timeline)
	if err != nil {
		t.Fatalf("DecodeCommand timeline returned error: %v", err)
	}
	if !command.Chrome.Timeline.Visible || command.Chrome.Timeline.Generation != 23 || len(command.Chrome.Timeline.Entries) != 1 || command.Chrome.Timeline.Entries[0].ToolName != "apply_patch" || command.Chrome.Timeline.Entries[0].EntryID != "path:call-2" {
		t.Fatalf("timeline decoded incorrectly: %+v", command.Chrome.Timeline)
	}
}

func u32Bytes(value uint32) []byte {
	out := make([]byte, 4)
	binary.BigEndian.PutUint32(out, value)
	return out
}

func section(id byte, payload []byte) []byte {
	out := []byte{id, byte(len(payload) >> 8), byte(len(payload))}
	return append(out, payload...)
}

func section32(id byte, payload []byte) []byte {
	out := []byte{id}
	out = append(out, u32Bytes(uint32(len(payload)))...)
	return append(out, payload...)
}

func windowContentPacket(sections ...[]byte) []byte {
	body := []byte{byte(len(sections))}
	for _, section := range sections {
		body = append(body, section...)
	}
	packet := []byte{generated.OPGuiWindowContent}
	packet = append(packet, u32Bytes(uint32(len(body)))...)
	return append(packet, body...)
}

func string16(value string) []byte {
	out := []byte{byte(len(value) >> 8), byte(len(value))}
	return append(out, []byte(value)...)
}

func string8(value string) []byte {
	out := []byte{byte(len(value))}
	return append(out, []byte(value)...)
}

func TestDecodeRejectsOpcodesWithoutForwardCompatibleFraming(t *testing.T) {
	for _, opcode := range []byte{0x00, 0x13, generated.OPMeasureText, 0x70} {
		t.Run(opcodeName(opcode), func(t *testing.T) {
			_, err := DecodeCommand([]byte{opcode, 0, 0, 0, 0, 0, 0})
			if err == nil {
				t.Fatalf("undeclared opcode 0x%02X was silently accepted", opcode)
			}
		})
	}
}

func TestDecodeRejectsTruncatedUnknownCommands(t *testing.T) {
	for _, payload := range [][]byte{
		{0xFF},
		{0xFF, 0},
		{0xFF, 0, 2, 'x'},
	} {
		if _, err := DecodeCommand(payload); err == nil {
			t.Fatalf("truncated unknown command was accepted: %v", payload)
		}
	}
}

func TestSizingOnlyPathsRejectRequiredOpcodes(t *testing.T) {
	tests := []struct {
		name   string
		decode func() (Command, error)
	}{
		{"set_title", func() (Command, error) {
			return skipString16([]byte{generated.OPSetTitle, 0, 0}, 1, "set_title")
		}},
		{"set_cursor_shape", func() (Command, error) {
			return skipFontFallback([]byte{generated.OPSetCursorShape, 0})
		}},
		{"begin_frame", func() (Command, error) {
			return decodeSkipOrChrome([]byte{generated.OPBeginFrame, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1})
		}},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			_, err := test.decode()
			if err == nil {
				t.Fatal("sizing-only path accepted a required opcode without a consumer")
			}
		})
	}
}
