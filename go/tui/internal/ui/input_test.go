package ui

import (
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestKeyPacketPreservesCtrlLetter(t *testing.T) {
	packet, ok := keyPacket(tea.KeyPressMsg(tea.Key{Code: 'c', Mod: tea.ModCtrl}), 0)
	if !ok {
		t.Fatal("ctrl-c should encode a key packet")
	}
	if packet[0] != generated.OPKeyPress || codepoint(packet) != 'c' || packet[5] != protocol.ModCtrl {
		t.Fatalf("ctrl-c packet = %#v", packet)
	}
}

func TestKeyPacketPreservesCtrlPeriod(t *testing.T) {
	packet, ok := keyPacket(tea.KeyPressMsg(tea.Key{Code: '.', Mod: tea.ModCtrl}), 0)
	if !ok {
		t.Fatal("ctrl-. should encode a key packet")
	}
	if packet[0] != generated.OPKeyPress || codepoint(packet) != '.' || packet[5] != protocol.ModCtrl {
		t.Fatalf("ctrl-. packet = %#v", packet)
	}
}

// TestKeyPacketStampsCorrelationSequence verifies the latency sequence (ticket
// #2215) is appended as a big-endian u32 after the modifiers byte.
func TestKeyPacketStampsCorrelationSequence(t *testing.T) {
	const seq = 0x01020304
	packet, ok := keyPacket(tea.KeyPressMsg(tea.Key{Code: 'a', Text: "a"}), seq)
	if !ok {
		t.Fatal("printable key should encode a key packet")
	}
	if len(packet) != 10 {
		t.Fatalf("key packet len = %d, want 10 (opcode + codepoint + mods + seq)", len(packet))
	}
	got := uint32(packet[6])<<24 | uint32(packet[7])<<16 | uint32(packet[8])<<8 | uint32(packet[9])
	if got != seq {
		t.Fatalf("stamped seq = %#x, want %#x", got, uint32(seq))
	}
}

func TestKeyPacketEncodesSpace(t *testing.T) {
	packet, ok := keyPacket(tea.KeyPressMsg(tea.Key{Code: tea.KeySpace, Text: " "}), 0)
	if !ok {
		t.Fatal("space should encode a key packet")
	}
	if packet[0] != generated.OPKeyPress || codepoint(packet) != ' ' || packet[5] != 0 {
		t.Fatalf("space packet = %#v", packet)
	}
}

func TestKeyPacketPageNavigation(t *testing.T) {
	for _, test := range []struct {
		name string
		code rune
		want rune
	}{
		{"home", tea.KeyHome, 57360},
		{"end", tea.KeyEnd, 57361},
		{"page up", tea.KeyPgUp, pageUp},
		{"page down", tea.KeyPgDown, pageDown},
	} {
		t.Run(test.name, func(t *testing.T) {
			packet, ok := keyPacket(tea.KeyPressMsg(tea.Key{Code: test.code}), 0)
			if !ok || codepoint(packet) != test.want {
				t.Fatalf("key packet = %v, want codepoint %d", packet, test.want)
			}
		})
	}
}

func TestKeyPacketEncodesPrintableUppercaseWithoutShiftModifier(t *testing.T) {
	for _, key := range []tea.Key{
		{Code: 'T', Text: "T"},
		{Code: 'T', Text: "T", Mod: tea.ModShift},
	} {
		packet, ok := keyPacket(tea.KeyPressMsg(key), 0)
		if !ok {
			t.Fatal("uppercase printable should encode a key packet")
		}
		if packet[0] != generated.OPKeyPress || codepoint(packet) != 'T' || packet[5] != 0 {
			t.Fatalf("uppercase printable packet = %#v", packet)
		}
	}
}

func TestKeyPacketEncodesLoggedInsertSentence(t *testing.T) {
	for _, ch := range "This is the thing that we're doing" {
		packet, ok := keyPacket(tea.KeyPressMsg(tea.Key{Code: ch, Text: string(ch)}), 0)
		if !ok {
			t.Fatalf("char %q should encode a key packet", ch)
		}
		if packet[0] != generated.OPKeyPress || codepoint(packet) != ch || packet[5] != 0 {
			t.Fatalf("char %q packet = %#v", ch, packet)
		}
	}
}

func TestTerminalInputParsesFragmentedSGRMouseTail(t *testing.T) {
	msg := normalizeTerminalInput(tea.KeyPressMsg(tea.Key{Code: tea.KeyExtended, Text: "<65;57;23M"}))
	wheel, ok := msg.(tea.MouseWheelMsg)
	if !ok {
		t.Fatalf("SGR wheel tail normalized as %T, want a mouse event", msg)
	}
	mouse := wheel.Mouse()
	if mouse.X != 56 || mouse.Y != 22 || mouse.Button != tea.MouseWheelDown {
		t.Fatalf("SGR physical mouse coordinates/button = %+v", mouse)
	}
}

// A held-button motion is a drag (event_type 0x03) and a free-pointer motion is
// a hover (event_type 0x02). The BEAM only extends a selection on a drag, so the
// distinction is load-bearing for drag selection (ticket #2229, AC2).
func TestMousePacketDistinguishesDragFromMotion(t *testing.T) {
	for _, tc := range []struct {
		name          string
		msg           tea.MouseMsg
		wantEventType byte
		wantButton    byte
	}{
		{
			name:          "left-button held motion is a drag",
			msg:           tea.MouseMotionMsg(tea.Mouse{X: 5, Y: 3, Button: tea.MouseLeft}),
			wantEventType: protocol.MouseDrag,
			wantButton:    0,
		},
		{
			name:          "free pointer motion is a hover",
			msg:           tea.MouseMotionMsg(tea.Mouse{X: 5, Y: 3, Button: tea.MouseNone}),
			wantEventType: protocol.MouseMotion,
			wantButton:    3,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			packet, ok := New(80, 24, nil).mousePacket(tc.msg)
			if !ok {
				t.Fatal("motion should encode a mouse packet")
			}
			if packet[7] != tc.wantEventType {
				t.Fatalf("event type = %#x, want %#x", packet[7], tc.wantEventType)
			}
			if packet[5] != tc.wantButton {
				t.Fatalf("button = %#x, want %#x", packet[5], tc.wantButton)
			}
		})
	}
}

// The SGR-tail decode path (used when the terminal mouse report arrives as
// fragmented key text) must make the same drag/motion distinction.
func TestSGRMouseTailDistinguishesDragFromMotion(t *testing.T) {
	for _, tc := range []struct {
		name          string
		text          string
		wantEventType byte
	}{
		// Button code 32 = left button (0) + motion bit (0x20): a left-drag.
		{name: "left drag", text: "<32;10;5M", wantEventType: protocol.MouseDrag},
		// Button code 35 = none (0x03) + motion bit (0x20): free motion.
		{name: "free motion", text: "<35;10;5M", wantEventType: protocol.MouseMotion},
	} {
		t.Run(tc.name, func(t *testing.T) {
			mouse := normalizeTerminalInput(tea.KeyPressMsg(tea.Key{Code: tea.KeyExtended, Text: tc.text})).(tea.MouseMsg)
			packet, ok := New(80, 24, nil).mousePacket(mouse)
			if !ok {
				t.Fatal("SGR motion tail should encode a mouse packet")
			}
			if packet[7] != tc.wantEventType {
				t.Fatalf("event type = %#x, want %#x", packet[7], tc.wantEventType)
			}
		})
	}
}

func TestPastePacketEncodesBracketedPasteAsPasteEvent(t *testing.T) {
	packet := pastePacket(tea.PasteMsg{Content: "hello\nworld"})
	if packet[0] != generated.OPPasteEvent {
		t.Fatalf("opcode = 0x%02X, want paste", packet[0])
	}
	if string(packet[3:]) != "hello\nworld" {
		t.Fatalf("paste body = %q", string(packet[3:]))
	}
}

func TestKeyPacketPreservesNavigationModifiers(t *testing.T) {
	packet, ok := keyPacket(tea.KeyPressMsg(tea.Key{Code: tea.KeyRight, Mod: tea.ModCtrl | tea.ModShift}), 0)
	if !ok {
		t.Fatal("ctrl-shift-right should encode a key packet")
	}
	if codepoint(packet) != arrowRight || packet[5] != protocol.ModCtrl|protocol.ModShift {
		t.Fatalf("ctrl-shift-right packet = %#v", packet)
	}
}

func TestFitUsesTerminalCellWidth(t *testing.T) {
	if got := fit("界a", 2); got != "界" {
		t.Fatalf("fit wide text = %q, want one wide grapheme", got)
	}
}

func codepoint(packet []byte) rune {
	return rune(uint32(packet[1])<<24 | uint32(packet[2])<<16 | uint32(packet[3])<<8 | uint32(packet[4]))
}

func mouseRow(packet []byte) int16 {
	return int16(uint16(packet[1])<<8 | uint16(packet[2]))
}

func mouseCol(packet []byte) int16 {
	return int16(uint16(packet[3])<<8 | uint16(packet[4]))
}

func TestMousePacketNormalizesPresentationScrollOffset(t *testing.T) {
	model := New(20, 6, nil)
	model.putWindow(protocol.WindowContent{
		ID:           7,
		ContentEpoch: 9,
		GeometrySet:  true,
		Geometry:     protocol.PaneGeometry{ContentRect: protocol.Rect{Row: 0, Col: 0, Width: 10, Height: 3}},
		ScrollSet:    true,
		Scroll: protocol.ScrollPresentation{
			WindowID: 7, ContentEpoch: 9, AnchorTop: 10, AnchorLeft: 2, LayoutGeneration: 5,
		},
	})
	model.localPresentation.scrolls[7] = presentationScroll{anchorTop: 10, anchorLeft: 2, contentEpoch: 9, layoutGeneration: 5, rowOffset: 1, colOffset: 2}

	packet, ok := model.mousePacket(tea.MouseClickMsg(tea.Mouse{X: 3, Button: tea.MouseLeft}))
	if !ok {
		t.Fatal("click should encode a mouse packet")
	}
	if got := mouseRow(packet); got != 1 {
		t.Fatalf("presentation-normalized row = %d, want 1", got)
	}
	if got := mouseCol(packet); got != 5 {
		t.Fatalf("presentation-normalized col = %d, want 5", got)
	}
}

func TestMousePacketClampsPresentationScrollOffsetInsideWindow(t *testing.T) {
	model := New(20, 6, nil)
	model.putWindow(protocol.WindowContent{
		ID:           7,
		ContentEpoch: 9,
		GeometrySet:  true,
		Geometry:     protocol.PaneGeometry{ContentRect: protocol.Rect{Row: 0, Col: 0, Width: 10, Height: 3}},
		ScrollSet:    true,
		Scroll: protocol.ScrollPresentation{
			WindowID: 7, ContentEpoch: 9, AnchorTop: 10, AnchorLeft: 2, LayoutGeneration: 5,
		},
	})
	model.localPresentation.scrolls[7] = presentationScroll{anchorTop: 10, anchorLeft: 2, contentEpoch: 9, layoutGeneration: 5, rowOffset: 1, colOffset: 2}

	packet, ok := model.mousePacket(tea.MouseClickMsg(tea.Mouse{X: 9, Y: 2, Button: tea.MouseLeft}))
	if !ok {
		t.Fatal("click should encode a mouse packet")
	}
	if got := mouseRow(packet); got != 2 {
		t.Fatalf("presentation-normalized row should stay inside window, got %d", got)
	}
	if got := mouseCol(packet); got != 9 {
		t.Fatalf("presentation-normalized col should stay inside window, got %d", got)
	}
}

func TestMousePacketTranslatesWheelOverBody(t *testing.T) {
	model := New(120, 24, nil)

	bodyWheel := tea.MouseWheelMsg(tea.Mouse{X: 4, Y: 5, Button: tea.MouseWheelDown})
	packet, ok := model.mousePacket(bodyWheel)
	if !ok {
		t.Fatal("body wheel should encode a packet")
	}
	if got := mouseRow(packet); got != 5 {
		t.Fatalf("body wheel row = %d, want 5", got)
	}
	if packet[5] != 0x41 {
		t.Fatalf("wheel button = %#x, want wheel-down 0x41", packet[5])
	}
}
