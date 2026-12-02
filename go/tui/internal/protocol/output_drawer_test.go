package protocol

import (
	"bytes"
	"strings"
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
)

const outputWireOffer = 0x0102030405060708
const outputWireStream = 0x090a0b0c

func appendWireU64(data []byte, value uint64) []byte {
	return append(data,
		byte(value>>56), byte(value>>48), byte(value>>40), byte(value>>32),
		byte(value>>24), byte(value>>16), byte(value>>8), byte(value),
	)
}
func outputWireRow(id uint32, level, subsystem, source byte, text string) []byte {
	row := appendWireU32(nil, id)
	row = append(row, level, subsystem)
	row = appendWireU32(row, 73)
	row = append(row, source)
	row = appendWireU32(row, uint32(len(text)))
	return append(row, text...)
}

func outputWirePacket(offer uint64, focused byte, rows ...[]byte) []byte {
	body := appendWireU64(nil, offer)
	body = appendWireU32(body, outputWireStream)
	body = append(body, focused)
	body = append(body, string16("Warnings")...)
	body = append(body, 12, 255)
	body = append(body, string16("error")...)
	body = appendWireU32(body, 21)
	body = append(body, 0, 30, 1)
	body = appendWireU32(body, 19)
	body = appendWireU16(body, uint16(len(rows)))
	for _, row := range rows {
		body = append(body, row...)
	}
	body = appendWireU32(body, 21)
	body = appendWireU32(body, 3)
	body = appendWireU32(body, 4)
	return section32(0xb4, body)
}

func TestDecodeOutputDrawerExactFrame(t *testing.T) {
	// A string32 must retain the complete text, including data past 64 KiB.
	text := strings.Repeat("x", 65536) + "end"
	packet := outputWirePacket(outputWireOffer, 1, outputWireRow(21, 3, 4, 1, text))
	command, err := DecodeCommand(append(packet, generated.OPGuiMinibuffer, 0))
	if err != nil {
		t.Fatal(err)
	}
	got := command.Chrome.OutputDrawer
	if command.Kind != CommandChrome || command.Size != len(packet) || got.Offer != outputWireOffer || got.StreamInstance != outputWireStream ||
		got.Focused != 1 || got.Title != "Warnings" || got.LevelMask != 12 || got.SubsystemMask != 255 || got.Query != "error" ||
		got.SelectedID != 21 || got.Follow != 0 || got.HeightPercent != 30 || got.ReplaceRows != 1 ||
		got.FirstRetainedID != 19 || got.AnchorID != 21 || got.ResumeGeneration != 3 || got.ScrollSequence != 4 {
		t.Fatalf("output drawer fields or frame boundary lost: size=%d title=%q offer=%x stream=%x", command.Size, got.Title, got.Offer, got.StreamInstance)
	}
	want := generated.OutputDrawerRow{ID: 21, Level: 3, Subsystem: 4, TsSecs: 73, HasSource: 1, Text: text}
	if len(got.Rows) != 1 || got.Rows[0] != want {
		t.Fatalf("output drawer row lost: rows=%d", len(got.Rows))
	}
	if _, err := DecodeCommand(packet[:len(packet)-1]); err == nil {
		t.Fatal("truncated scroll sequence was accepted")
	}
}

func TestDecodeOutputDrawerRejectsInvalidRowsAndFlags(t *testing.T) {
	row := outputWireRow(21, 2, 7, 1, "warning")
	fixtures := map[string][]byte{
		"invalid focus flag":  outputWirePacket(outputWireOffer, 2, row),
		"rows while hidden":   outputWirePacket(0, 0, row),
		"duplicate id":        outputWirePacket(outputWireOffer, 1, row, row),
		"evicted id":          outputWirePacket(outputWireOffer, 1, outputWireRow(18, 2, 7, 1, "old")),
		"invalid level":       outputWirePacket(outputWireOffer, 1, outputWireRow(21, 4, 7, 1, "warning")),
		"invalid subsystem":   outputWirePacket(outputWireOffer, 1, outputWireRow(21, 2, 8, 1, "warning")),
		"invalid source flag": outputWirePacket(outputWireOffer, 1, outputWireRow(21, 2, 7, 2, "warning")),
	}
	for name, packet := range fixtures {
		t.Run(name, func(t *testing.T) {
			if _, err := DecodeCommand(packet); err == nil {
				t.Fatal("malformed output drawer decoded")
			}
		})
	}
}

func TestEncodeOutputDrawerActionExactWire(t *testing.T) {
	fixtures := []struct {
		action  OutputDrawerAction
		value   uint32
		query   string
		payload []byte
	}{
		{OutputClose, 0, "", []byte{0}},
		{OutputVisit, 0x10203040, "", []byte{1, 0x10, 0x20, 0x30, 0x40}},
		{OutputToggleLevel, 3, "", []byte{2, 3}},
		{OutputToggleSubsystem, 7, "", []byte{3, 7}},
		{OutputQuery, 0, "é", []byte{4, 0, 2, 0xc3, 0xa9}},
		{OutputResetFilters, 0, "", []byte{5}},
		{OutputLatest, 0, "", []byte{7}},
		{OutputResize, 35, "", []byte{8, 35}},
		{OutputSelect, 21, "", []byte{9, 0, 0, 0, 21}},
		{OutputOpenQuery, 0, "", []byte{10}},
		{OutputOpenLevels, 0, "", []byte{11}},
		{OutputOpenSubsystems, 0, "", []byte{12}},
	}
	for _, fixture := range fixtures {
		want := append([]byte{0x07, 0x7c, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}, fixture.payload...)
		got := EncodeGUIOutputDrawerAction(outputWireOffer, outputWireStream, fixture.action, fixture.value, fixture.query)
		if !bytes.Equal(got, want) {
			t.Errorf("kind %d packet = %x, want %x", fixture.action, got, want)
		}
	}
	for _, fixture := range []struct {
		action OutputDrawerAction
		value  uint32
	}{
		{OutputVisit, 0}, {OutputSelect, 0}, {OutputToggleLevel, 4}, {OutputToggleSubsystem, 8}, {OutputResize, 101}, {255, 0},
	} {
		if got := EncodeGUIOutputDrawerAction(outputWireOffer, outputWireStream, fixture.action, fixture.value, ""); got != nil {
			t.Errorf("invalid kind %d value %d encoded as %x", fixture.action, fixture.value, got)
		}
	}
}

func TestEncodeOutputViewportExactWire(t *testing.T) {
	prefix := []byte{0x07, 0x7c, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
	for _, fixture := range []struct {
		action  OutputDrawerAction
		stamp   uint32
		payload []byte
	}{
		{OutputScrolledAway, 2, []byte{6, 0, 0, 0, 19, 0, 0, 0, 2}},
		{OutputObserveViewport, 0, []byte{13, 0, 0, 0, 19, 0, 0, 0, 0}},
	} {
		got := EncodeOutputViewport(outputWireOffer, outputWireStream, fixture.action, 19, fixture.stamp)
		if want := append(prefix, fixture.payload...); !bytes.Equal(got, want) {
			t.Errorf("kind %d packet = %x, want %x", fixture.action, got, want)
		}
	}
	if EncodeOutputViewport(outputWireOffer, outputWireStream, OutputScrolledAway, 19, 0) != nil {
		t.Fatal("zero scroll sequence was accepted")
	}
}
