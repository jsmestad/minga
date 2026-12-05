package protocol

import (
	"bytes"
	"fmt"
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
)

func TestDecodeAgentTranscriptSourceLink(t *testing.T) {
	const id uint32 = 0xFE100029
	const label = "révision.txt"
	source := [16]byte{0xA9, 0, 0x97, 0x88, 0xF1, 0, 0x11, 0x5C, 0, 8, 0, 2, 0x7F, 0x80, 0, 0xF2}
	retained := [16]byte{0xFF, 3, 0, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2, 0x81, 3}
	decode := func(messageID uint32, body []byte) AgentTranscript {
		got, _, _ := decodeAgentTranscript(replaceFrameBytes(9, false, []transcriptEntry{
			{id: 17, body: userBody("edit the project")},
			{id: messageID, body: body},
		}))
		return got
	}
	for _, kind := range []byte{0x0E, 0x0F} {
		t.Run(fmt.Sprintf("kind_%x", kind), func(t *testing.T) {
			ordinary := []byte{1, 0, 1, 0, 0, 0, 25}
			ordinary = append(ordinary, string16("edit_file")...)
			ordinary = append(ordinary, string16("lib/"+label)...)
			ordinary = append(ordinary, 6)
			ordinary = append(ordinary, string16("Edited")...)
			wantKind := byte(4)
			if kind == 0x0E {
				ordinary = append(ordinary, u32Bytes(4)...)
				ordinary = append(ordinary, "done"...)
			} else {
				wantKind = 8
				ordinary = append(ordinary, 0, 1, 0, 1)
				ordinary = append(ordinary, string16("done")...)
				ordinary = append(ordinary, 0x98, 0xBE, 0x65, 0x21, 0x24, 0x2B, 0x10)
			}
			ordinary = append(ordinary, 2, 1, 0, 1)
			ordinary = append(ordinary, string16("+new line")...)
			body := func(offer [16]byte, text string, presence byte, output []byte) []byte {
				result := append([]byte{kind}, offer[:]...)
				result = append(result, string16(text)...)
				result = append(result, presence)
				result = append(result, output...)
				return append(result, ordinary...)
			}
			for _, hasOutput := range []bool{false, true} {
				var presence byte
				var wantOutput [16]byte
				var output []byte
				if hasOutput {
					presence, wantOutput, output = 1, retained, retained[:]
				}
				got := decode(id, body(source, label, presence, output))
				if !got.Present || len(got.Messages) != 2 {
					t.Fatalf("source tool missing from transcript: %+v", got)
				}
				msg := got.Messages[1]
				if msg.ID != id || msg.SourceLink == nil || *msg.SourceLink != (AgentTranscriptSourceLink{Offer: source, Label: label}) || msg.RetainedOutputOffer != wantOutput || msg.FolderRecovery != nil {
					t.Fatalf("offers not independent: %+v", msg)
				}
				if msg.Kind != wantKind || msg.Status != 1 || msg.State != 6 || !msg.Collapsed || msg.DurationMS != 25 || msg.Name != "edit_file" || msg.Step != "Edited" || msg.Summary != "lib/"+label || msg.Result != "done" || msg.AutoApprovedScope != 2 || msg.PreviewKind != 1 || len(msg.PreviewLines) != 1 || msg.PreviewLines[0] != "+new line" {
					t.Fatalf("ordinary tool body changed: %+v", msg)
				}
				if kind == 0x0F && (len(msg.StyledLines) != 1 || len(msg.StyledLines[0]) != 1 || msg.StyledLines[0][0].FG != 0x98BE65 || !msg.StyledLines[0][0].Code()) {
					t.Fatalf("styled result lost: %+v", msg.StyledLines)
				}
			}
			valid := body(source, label, 1, retained[:])
			labelEnd := 1 + len(source) + 2 + len(label)
			var zero [16]byte
			for _, tc := range []struct {
				name string
				id   uint32
				body []byte
			}{
				{"zero ID", 0, valid},
				{"zero source offer", id, body(zero, label, 1, retained[:])},
				{"short offer", id, valid[:16]},
				{"empty label", id, body(source, "", 0, nil)},
				{"invalid UTF-8 label", id, body(source, "\xff", 0, nil)},
				{"short label", id, valid[:labelEnd-1]},
				{"missing presence", id, valid[:labelEnd]},
				{"invalid presence", id, body(source, label, 2, retained[:])},
				{"short retained offer", id, valid[:labelEnd+16]},
				{"zero retained offer", id, body(source, label, 1, zero[:])},
				{"missing ordinary body", id, valid[:labelEnd+17]},
				{"short preview", id, valid[:len(valid)-1]},
				{"trailing body", id, append(bytes.Clone(valid), 0)},
			} {
				t.Run(tc.name, func(t *testing.T) {
					if got := decode(tc.id, tc.body); got.Present {
						t.Fatalf("malformed offered source published a transcript: %+v", got)
					}
				})
			}
		})
	}
}

func TestEncodeGUIAgentOpenTranscriptSource(t *testing.T) {
	offer := [16]byte{3, 0, 0x80, 1, 2, 3, 4, 5, 0xFF, 7, 8, 9, 0, 11, 12, 13}
	want := append([]byte{generated.OPGuiAction, 0x81, 0xFE, 0x10, 0, 0x29}, offer[:]...)
	if got := EncodeGUIAgentOpenTranscriptSource(0xFE100029, offer); !bytes.Equal(got, want) {
		t.Fatalf("source packet = %x, want %x", got, want)
	}
	if got := EncodeGUIAgentOpenTranscriptSource(0, offer); got != nil {
		t.Fatalf("zero message ID produced %x", got)
	}
	if got := EncodeGUIAgentOpenTranscriptSource(45, [16]byte{}); got != nil {
		t.Fatalf("zero source offer produced %x", got)
	}
}
