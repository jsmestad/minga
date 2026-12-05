package protocol

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
)

func TestDecodePaneFileIdentity(t *testing.T) {
	const id, section = 7, 0x0E
	want := generated.PaneFileIdentity{Flags: 7, Basename: "config.exs", Directory: "clients/Ω/api/config", Qualifier: "api/config"}
	identity := appendString16([]byte{want.Flags}, want.Basename)
	identity = appendString16(identity, want.Directory)
	identity = appendString16(identity, want.Qualifier)
	clear := section32(section, []byte{0, 0, 0, 0, 0, 0, 0})
	tests := []struct {
		name   string
		opcode byte
	}{
		{"full", generated.OPGuiWindowContent},
		{"viewport", generated.OPGuiWindowViewportDelta},
		{"rows", generated.OPGuiWindowRowsDelta},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			packet := func(extra ...[]byte) []byte {
				// Both existing header layouts are 14 bytes and start with the pane ID.
				header := make([]byte, 14)
				binary.BigEndian.PutUint16(header, id)
				sections := append([][]byte{section32(0x01, header), section32(0x02, make([]byte, 4))}, extra...)
				if tc.opcode == generated.OPGuiWindowContent {
					return windowContentPacket(sections...)
				}
				out := []byte{tc.opcode, byte(len(sections))}
				for _, item := range sections {
					out = append(out, item...)
				}
				return out
			}
			for _, input := range []struct {
				name string
				data []byte
				want generated.PaneFileIdentity
				set  bool
			}{
				{"present", packet(section32(section, identity)), want, true},
				{"omitted", packet(), generated.PaneFileIdentity{}, false},
				{"clear", packet(clear), generated.PaneFileIdentity{}, true},
			} {
				command, err := DecodeCommand(append(input.data, generated.OPCommitFrame))
				if err != nil || command.Size != len(input.data) || command.Window.ID != id || command.Window.FileIdentity != input.want || command.Window.FileIdentitySet != input.set {
					t.Errorf("%s: command=%+v (%v), want size %d, pane %d, identity %+v (set=%t)", input.name, command, err, len(input.data), id, input.want, input.set)
				}
			}
			for name, data := range map[string][]byte{
				"truncated string": packet(section32(section, identity[:len(identity)-1])),
				"trailing bytes":   packet(section32(section, append(identity[:len(identity):len(identity)], 0))),
				"duplicate":        packet(clear, clear),
			} {
				if _, err := DecodeCommand(data); err == nil {
					t.Errorf("accepted %s in file identity", name)
				}
			}
		})
	}
}

func TestDecodePaneReviewSource(t *testing.T) {
	want := generated.PaneReviewSource{Ordinal: 2, Total: 3, Path: "/project/Ω/a.ex"}
	source := binary.BigEndian.AppendUint32(nil, want.Ordinal)
	source = appendString16(binary.BigEndian.AppendUint32(source, want.Total), want.Path)
	clear := make([]byte, 10)
	header := section32(1, make([]byte, 14))
	rows := section32(2, make([]byte, 4))
	packet := func(op byte, values ...[]byte) []byte {
		sections := [][]byte{header, rows}
		for _, value := range values {
			sections = append(sections, section32(0x0F, value))
		}
		if op == generated.OPGuiWindowContent {
			return windowContentPacket(sections...)
		}
		out := []byte{op, byte(len(sections))}
		for _, section := range sections {
			out = append(out, section...)
		}
		return out
	}
	for _, op := range []byte{generated.OPGuiWindowContent, generated.OPGuiWindowViewportDelta, generated.OPGuiWindowRowsDelta} {
		initial, err := DecodeCommand(packet(op, source))
		if err != nil || !initial.Window.ReviewSourceSet || initial.Window.ReviewSource != want {
			t.Fatalf("opcode %x losing offered source: %+v (%v)", op, initial.Window.ReviewSource, err)
		}
		absent, err := DecodeCommand(packet(op))
		if err != nil || absent.Window.ReviewSourceSet {
			t.Fatalf("opcode %x treats omission as an update: %v", op, err)
		}
		cleared, err := DecodeCommand(packet(op, clear))
		if err != nil || !cleared.Window.ReviewSourceSet || cleared.Window.ReviewSource.Ordinal != 0 {
			t.Fatalf("opcode %x missing explicit clear: %+v (%v)", op, cleared.Window.ReviewSource, err)
		}
		if _, err := DecodeCommand(packet(op, clear, source)); err == nil {
			t.Fatalf("opcode %x accepted duplicate review source", op)
		}
		invalid := bytes.Clone(source)
		binary.BigEndian.PutUint32(invalid, want.Total+1)
		if _, err := DecodeCommand(packet(op, invalid)); err == nil {
			t.Fatalf("opcode %x accepted ordinal outside the file's changes", op)
		}
	}
}

func TestDecodeWindowLabelHitRegion(t *testing.T) {
	const id = 513
	geometry := binary.BigEndian.AppendUint16(nil, id)
	geometry = append(geometry, make([]byte, 5*8+22+4)...)
	geometry = append(geometry, 1, 7, 0, 6, 0, 40, 0, 39, 0, 1, 2, 1)
	header := binary.BigEndian.AppendUint16(make([]byte, 0, 14), id)
	header = append(header, make([]byte, 12)...)
	command, err := DecodeCommand(windowContentPacket(section32(1, header), section32(2, make([]byte, 4)), section32(8, geometry)))
	regions := command.Window.Geometry.HitRegions
	want := HitRegion{Kind: HitRegionWindowLabel, ID: id, Rect: Rect{Row: 6, Col: 40, Width: 39, Height: 1}}
	if err != nil || !command.Window.GeometrySet || len(regions) != 1 || regions[0] != want {
		t.Fatalf("decoded hit regions=%+v (%v), want %+v", regions, err, want)
	}
}

func TestDecodeGeometryOnlySplitSeparators(t *testing.T) {
	packet := []byte{
		generated.OPGuiSplitSeparators, 0x12, 0x34, 0x56, 1,
		0, 39, 0, 0, 0, 22, // Vertical column and inclusive row range.
		2,
		0, 9, 0, 0, 0, 39,
		0, 11, 0, 40, 0, 40,
	}
	batch := append(packet, generated.OPCommitFrame, 0, 0, 0, 1, 0, 0, 0, 0)
	command, err := DecodeCommand(batch)
	splits := command.Chrome.Splits
	if err != nil || command.Size != len(packet) || splits.Color != 0x123456 || len(splits.Verticals) != 1 ||
		splits.Verticals[0] != (VerticalSeparator{Col: 39, EndRow: 22}) || len(splits.Horizontals) != 2 ||
		splits.Horizontals[0] != (HorizontalSeparator{Row: 9, Width: 39}) ||
		splits.Horizontals[1] != (HorizontalSeparator{Row: 11, Col: 40, Width: 40}) {
		t.Fatalf("decode split geometry: size=%d splits=%+v err=%v", command.Size, splits, err)
	}
	next, err := DecodeCommand(batch[command.Size:])
	if err != nil || next.Kind != CommandCommitFrame || next.FrameSeq != 1 {
		t.Fatalf("split separator decoder did not leave the following commit: %+v (%v)", next, err)
	}
	if _, err := DecodeCommand(packet[:len(packet)-1]); err == nil {
		t.Fatal("accepted a truncated horizontal divider")
	}
}
