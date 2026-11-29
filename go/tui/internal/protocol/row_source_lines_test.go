package protocol

import (
	"encoding/binary"
	"reflect"
	"testing"

	"github.com/jsmestad/minga/go/tui/internal/generated"
)

// encodeTestRow writes one full row in the protocol 64 layout.
func encodeTestRow(kind byte, id uint64, line, hash, sourceLines uint32, text string, spans []generated.Span) []byte {
	out := []byte{kind}
	out = binary.BigEndian.AppendUint64(out, id)
	out = binary.BigEndian.AppendUint32(out, line)
	out = binary.BigEndian.AppendUint32(out, hash)
	out = binary.BigEndian.AppendUint32(out, sourceLines)
	out = binary.BigEndian.AppendUint32(out, uint32(len(text)))
	out = append(out, text...)
	out = binary.BigEndian.AppendUint16(out, uint16(len(spans)))
	for _, span := range spans {
		out = binary.BigEndian.AppendUint16(out, span.StartCol)
		out = binary.BigEndian.AppendUint16(out, span.EndCol)
		out = append(out, byte(span.FG>>16), byte(span.FG>>8), byte(span.FG))
		out = append(out, byte(span.BG>>16), byte(span.BG>>8), byte(span.BG))
		out = append(out, span.Attrs, span.FontWeight, span.FontID)
	}
	return out
}

func residentContentPacket(row []byte) []byte {
	header := []byte{0, 7, 0x04, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 11}
	return windowContentPacket(section32(0x01, header), section32(0x02, append([]byte{0, 0, 0, 1}, row...)))
}

func TestDecodeRowRoundTripsEveryKindWithItsCount(t *testing.T) {
	spans := []generated.Span{{StartCol: 1, EndCol: 3, FG: 0xABCDEF, BG: 0x010203, Attrs: 1, FontWeight: 2, FontID: 1}}
	for _, tc := range []struct {
		kind  byte
		count uint32
	}{
		{WindowRowNormal, 1},
		{WindowRowFoldStart, 1},
		{WindowRowFoldStart, 4},
		{WindowRowFoldStart, MaxFoldSourceLines},
		{WindowRowVirtualLine, 0},
		{WindowRowBlockDecoration, 0},
		{WindowRowWrapContinuation, 0},
	} {
		encoded := encodeTestRow(tc.kind, 9, 3, 77, tc.count, "text", spans)
		want := WindowRow{Kind: tc.kind, ID: 9, BufferLine: 3, ContentHash: 77, SourceLines: tc.count, Text: "text", Spans: spans}
		// Trailing bytes must not be consumed.
		row, next, ok := decodeRow(append(encoded, 0xEE), 0)
		if !ok || next != len(encoded) || !reflect.DeepEqual(row, want) {
			t.Fatalf("kind %d count %d: row = %+v ok=%v next=%d, want %+v", tc.kind, tc.count, row, ok, next, want)
		}
		// A2 splice inserts and A1 rows use the same full-row entry after tag 1.
		entry, next, ok := decodeDeltaRowEntry(append([]byte{1}, encoded...), 0)
		if !ok || next != len(encoded)+1 || !reflect.DeepEqual(entry, want) {
			t.Fatalf("kind %d count %d: delta entry = %+v ok=%v", tc.kind, tc.count, entry, ok)
		}
		command, err := DecodeCommand(residentContentPacket(encoded))
		if err != nil || len(command.Window.Rows) != 1 || !reflect.DeepEqual(command.Window.Rows[0], want) {
			t.Fatalf("kind %d count %d: window content = %+v err=%v", tc.kind, tc.count, command.Window.Rows, err)
		}
	}
}

func TestDecodeRowRejectsCountThatDoesNotFitItsKind(t *testing.T) {
	for _, tc := range []struct {
		name  string
		kind  byte
		count uint32
	}{
		{"normal standing for no line", WindowRowNormal, 0},
		{"normal standing for two lines", WindowRowNormal, 2},
		{"fold without a line", WindowRowFoldStart, 0},
		{"fold past the limit", WindowRowFoldStart, MaxFoldSourceLines + 1},
		{"virtual line with a line", WindowRowVirtualLine, 1},
		{"block decoration with a line", WindowRowBlockDecoration, 1},
		{"wrap continuation with a line", WindowRowWrapContinuation, 1},
		{"unknown kind", 5, 0},
		{"unknown kind with a line", 5, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			encoded := encodeTestRow(tc.kind, 9, 3, 77, tc.count, "text", nil)
			if _, _, ok := decodeRow(encoded, 0); ok {
				t.Fatal("decodeRow accepted the row")
			}
			if _, _, ok := decodeDeltaRowEntry(append([]byte{1}, encoded...), 0); ok {
				t.Fatal("delta full-row entry accepted the row")
			}
			if _, err := DecodeCommand(residentContentPacket(encoded)); err == nil {
				t.Fatal("window content accepted the row")
			}
		})
	}
	if _, _, ok := decodeRow(encodeTestRow(WindowRowNormal, 9, 3, 77, 1, "", nil)[:20], 0); ok {
		t.Fatal("decoded a row truncated inside source_lines")
	}
}
