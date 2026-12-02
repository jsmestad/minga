package protocol

import (
	"reflect"
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
)

// hiddenSection encodes section 0x0D from start and count pairs.
func hiddenSection(pairs ...uint32) []byte {
	body := u32be(uint32(len(pairs) / 2))
	for _, value := range pairs {
		body = append(body, u32be(value)...)
	}
	return section32(0x0D, body)
}

// contentWithHidden builds a 0x80 frame with the given header flags, one normal row and the extra sections.
func contentWithHidden(flags byte, extra ...[]byte) []byte {
	header := []byte{0, 7, flags, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 11}
	row := encodeTestRow(WindowRowNormal, 9, 0, 77, 1, "text", nil)
	sections := append([][]byte{section32(0x01, header), section32(0x02, append(u32be(1), row...))}, extra...)
	return windowContentPacket(sections...)
}

func TestDecodeHiddenRowsOnAnUnwrappedResidentKeyframe(t *testing.T) {
	command, err := DecodeCommand(contentWithHidden(0x04, hiddenSection(3, 2, 6, 10_000)))
	if err != nil {
		t.Fatalf("DecodeCommand: %v", err)
	}
	want := []HiddenRowRange{{StartRow: 3, RowCount: 2}, {StartRow: 6, RowCount: 10_000}}
	if !command.Window.HiddenRowsSet || !reflect.DeepEqual(command.Window.HiddenRows, want) {
		t.Fatalf("hidden rows = %+v set=%v, want %+v", command.Window.HiddenRows, command.Window.HiddenRowsSet, want)
	}

	// The section may come before the header, and an empty list is still a present section.
	header := []byte{0, 7, 0x04, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 11}
	row := encodeTestRow(WindowRowNormal, 9, 0, 77, 1, "text", nil)
	command, err = DecodeCommand(windowContentPacket(hiddenSection(), section32(0x01, header), section32(0x02, append(u32be(1), row...))))
	if err != nil || !command.Window.HiddenRowsSet || len(command.Window.HiddenRows) != 0 {
		t.Fatalf("empty leading section = %+v err=%v", command.Window, err)
	}

	// An absent section means no hidden rows.
	command, err = DecodeCommand(contentWithHidden(0x04))
	if err != nil || command.Window.HiddenRowsSet || command.Window.HiddenRows != nil {
		t.Fatalf("absent section = %+v err=%v", command.Window, err)
	}
}

func TestDecodeHiddenRowsRejectsAMalformedList(t *testing.T) {
	for name, section := range map[string][]byte{
		"a range hides no rows":                {0x0D, 0, 0, 0, 12, 0, 0, 0, 1, 0, 0, 0, 3, 0, 0, 0, 0},
		"a range starts at store row 0":        hiddenSection(0, 2),
		"the ranges are out of order":          hiddenSection(8, 1, 3, 2),
		"two ranges overlap":                   hiddenSection(3, 4, 5, 1),
		"no visible row separates two ranges":  hiddenSection(3, 2, 5, 1),
		"the same range twice":                 hiddenSection(3, 2, 3, 2),
		"the count runs past the section":      {0x0D, 0, 0, 0, 12, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 2},
		"a trailing byte after the last range": append(hiddenSection(3, 2)[:1], append(u32be(13), append(hiddenSection(3, 2)[5:], 0)...)...),
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := DecodeCommand(contentWithHidden(0x04, section)); err == nil {
				t.Fatal("DecodeCommand accepted the list")
			}
		})
	}
	if _, err := DecodeCommand(contentWithHidden(0x04, hiddenSection(3, 2), hiddenSection(8, 1))); err == nil {
		t.Fatal("DecodeCommand accepted a second hidden-rows section")
	}
}

func TestDecodeHiddenRowsOnlyOnAnUnwrappedResidentStore(t *testing.T) {
	for name, flags := range map[string]byte{"windowed": 0x00, "wrapped resident": 0x08} {
		t.Run(name, func(t *testing.T) {
			if _, err := DecodeCommand(contentWithHidden(flags, hiddenSection(3, 2))); err == nil {
				t.Fatal("DecodeCommand accepted hidden rows")
			}
			// An empty section is still a section the store cannot hold.
			if _, err := DecodeCommand(contentWithHidden(flags, hiddenSection())); err == nil {
				t.Fatal("DecodeCommand accepted an empty hidden-rows section")
			}
			if _, err := DecodeCommand(contentWithHidden(flags)); err != nil {
				t.Fatalf("the same frame without the section was rejected: %v", err)
			}
		})
	}
}

// A delta header carries no store mode, so the decoder keeps the list and the model judges it against the retained store.
func TestDecodeHiddenRowsOnDeltas(t *testing.T) {
	header := []byte{0, 1, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0}
	splices := append(append(append(u32be(3), u32be(3)...), u32be(1)...), u32be(1)...)
	splices = append(append(append(splices, u32be(1)...), u32be(1)...), 0)
	splices = append(append(splices, u64be(2)...), u32be(22)...)
	for name, packet := range map[string][]byte{
		"rows delta":     append(append(append([]byte{generated.OPGuiWindowRowsDelta, 3}, section32(0x01, header)...), section32(0x0B, splices)...), hiddenSection(1, 1)...),
		"viewport delta": append(append(append([]byte{generated.OPGuiWindowViewportDelta, 3}, section32(0x01, header)...), section32(0x02, u32be(0))...), hiddenSection(1, 1)...),
	} {
		t.Run(name, func(t *testing.T) {
			command, err := DecodeCommand(packet)
			if err != nil || !command.Window.HiddenRowsSet || !reflect.DeepEqual(command.Window.HiddenRows, []HiddenRowRange{{StartRow: 1, RowCount: 1}}) {
				t.Fatalf("delta hidden rows = %+v err=%v", command.Window, err)
			}
		})
	}
}
