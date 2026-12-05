package protocol

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
)

func taskReviewPacket() []byte {
	body := binary.BigEndian.AppendUint16(nil, 7)
	body = binary.BigEndian.AppendUint64(body, 0x102030405060708)
	body = binary.BigEndian.AppendUint64(body, 0x908070605040302)
	body = binary.BigEndian.AppendUint32(body, 12)
	body = binary.BigEndian.AppendUint32(body, 1)
	body = binary.BigEndian.AppendUint32(body, 13)
	body = append(body, 1)
	body = binary.BigEndian.AppendUint32(body, 1)
	body = append(body, string16("opaque/Ω")...)
	body = append(body, string16("parent")...)
	body = append(body, byte(generated.TaskReviewNodeKindFile))
	body = binary.BigEndian.AppendUint32(body, 12)
	body = append(body, 3)
	body = binary.BigEndian.AppendUint16(body, 1)
	body = append(body, byte(generated.TaskReviewFieldRoleFile), 0, TaskReviewSelect)
	body = binary.BigEndian.AppendUint32(body, 3)
	body = binary.BigEndian.AppendUint32(body, 3+uint32(len("é.go")))
	body = binary.BigEndian.AppendUint32(body, uint32(len("é.go")))
	body = append(body, "é.go"...)
	packet := binary.BigEndian.AppendUint32([]byte{generated.OPGuiTaskReview}, uint32(len(body)))
	return append(packet, body...)
}

func TestTaskReviewDecodeClear(t *testing.T) {
	body := binary.BigEndian.AppendUint16(nil, 0)
	body = binary.BigEndian.AppendUint64(body, 0)
	body = binary.BigEndian.AppendUint64(body, 0)
	body = binary.BigEndian.AppendUint32(body, TaskReviewNoSelection)
	body = binary.BigEndian.AppendUint32(body, 0)
	body = append(body, 1)
	body = binary.BigEndian.AppendUint32(body, 0)
	packet := append(binary.BigEndian.AppendUint32([]byte{generated.OPGuiTaskReview}, uint32(len(body))), body...)
	command, err := DecodeCommand(packet)
	if err != nil || command.Chrome.TaskReview.Generation != 0 {
		t.Fatalf("clear rejected: %v", err)
	}
}

func TestTaskReviewDecodeKeepsNodeIdentityAndFieldByteRange(t *testing.T) {
	packet := taskReviewPacket()
	command, err := DecodeCommand(append(packet, generated.OPGuiTaskReview))
	if err != nil || command.Size != len(packet) {
		t.Fatalf("decode size=%d err=%v", command.Size, err)
	}
	review := command.Chrome.TaskReview
	if review.WindowID != 7 || review.Generation != 0x102030405060708 || review.Offer != 0x908070605040302 || review.SelectedLine != 12 || len(review.ClosedGroups) != 1 || review.ClosedGroups[0].Line != 13 || review.ReplaceNodes != 1 || len(review.Nodes) != 1 {
		t.Fatalf("lost review model: %+v", review)
	}
	node := review.Nodes[0]
	if node.ID != "opaque/Ω" || node.ParentID != "parent" || node.Kind != generated.TaskReviewNodeKindFile || node.Line != 12 || node.Flags != 3 || len(node.Fields) != 1 {
		t.Fatalf("lost node: %+v", node)
	}
	field := node.Fields[0]
	if field.Text != "é.go" || field.FirstByte != 3 || field.LastByte != 8 || field.Action != TaskReviewSelect {
		t.Fatalf("lost field: %+v", field)
	}
	for end := 1; end < len(packet); end++ {
		if _, err := DecodeCommand(packet[:end]); err == nil {
			t.Fatalf("accepted truncated review at %d", end)
		}
	}
	bad := bytes.Clone(packet)
	bad[len(bad)-len(field.Text)-5]++ // corrupt the field's last-byte endpoint
	if _, err := DecodeCommand(bad); err == nil {
		t.Fatal("accepted invalid field range")
	}
}

func TestTaskReviewActionsUseExactWireIdentity(t *testing.T) {
	const generation = 0x102030405060708
	const offer = 0x908070605040302
	prefix := []byte{generated.OPGuiAction, 0x80, 0, 7, 1, 2, 3, 4, 5, 6, 7, 8, 9, 8, 7, 6, 5, 4, 3, 2}
	for _, test := range []struct{ got, want []byte }{
		{EncodeTaskReviewField(7, generation, offer, 0xfffffff1, 321), append(bytes.Clone(prefix), 0, 255, 255, 255, 241, 1, 65)},
		{EncodeTaskReviewDecision(7, generation, offer, TaskReviewReject), append(bytes.Clone(prefix), 2)},
		{EncodeTaskReviewFit(7, generation, 39, 20), []byte{generated.OPGuiAction, 0x80, 0, 7, 1, 2, 3, 4, 5, 6, 7, 8, 0, 0, 0, 0, 0, 0, 0, 0, 4, 0, 39, 0, 20}},
	} {
		if !bytes.Equal(test.got, test.want) {
			t.Fatalf("got %x want %x", test.got, test.want)
		}
	}
}
