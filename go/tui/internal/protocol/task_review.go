package protocol

import (
	"encoding/binary"
	"fmt"
	"unicode/utf8"

	"github.com/getminga/minga/go/tui/internal/generated"
)

const (
	TaskReviewSelect          byte   = 1
	TaskReviewDisclose        byte   = 2
	TaskReviewCommand         byte   = 3
	TaskReviewSelectedCommand byte   = 4
	TaskReviewKeep            byte   = 1
	TaskReviewReject          byte   = 2
	TaskReviewKeepAll         byte   = 3
	TaskReviewExpandable      byte   = 1
	TaskReviewNoSelection     uint32 = 0xffffffff
)

func decodeTaskReview(payload []byte) (generated.GuiTaskReviewFields, int, error) {
	size := payloadLen32Size(payload)
	if size == 0 {
		return generated.GuiTaskReviewFields{}, 0, fmt.Errorf("malformed gui_task_review: truncated payload")
	}
	review, end, err := generated.DecodeGuiTaskReviewFields(payload, 5, size)
	if err != nil {
		return review, 0, err
	}
	if end != size || review.ReplaceNodes > 1 ||
		(review.Generation == 0 && (review.WindowID != 0 || review.Offer != 0 || review.SelectedLine != TaskReviewNoSelection || len(review.Nodes) != 0 || len(review.ClosedGroups) != 0)) ||
		(review.Generation != 0 && review.WindowID == 0) {
		return review, 0, fmt.Errorf("malformed gui_task_review: invalid header")
	}
	ids := make(map[string]struct{}, len(review.Nodes))
	lines := make(map[uint32]struct{}, len(review.Nodes))
	for _, node := range review.Nodes {
		_, idExists := ids[node.ID]
		_, lineExists := lines[node.Line]
		if idExists || lineExists || node.ID == "" || node.ID == node.ParentID || node.Line == TaskReviewNoSelection || node.Kind > generated.TaskReviewNodeKindSpace || node.Flags&^3 != 0 {
			return review, 0, fmt.Errorf("malformed gui_task_review: invalid node identity")
		}
		ids[node.ID], lines[node.Line] = struct{}{}, struct{}{}
		var last uint32
		for _, field := range node.Fields {
			if field.Role > generated.TaskReviewFieldRoleConnector || field.Action > TaskReviewSelectedCommand || field.FirstByte < last || field.LastByte < field.FirstByte || uint64(field.LastByte-field.FirstByte) != uint64(len(field.Text)) || !utf8.ValidString(field.Text) {
				return review, 0, fmt.Errorf("malformed gui_task_review: invalid field range or role")
			}
			last = field.LastByte
		}
	}
	return review, size, nil
}

func taskReviewAction(window uint16, generation, offer uint64, kind byte, trailing int) []byte {
	packet := make([]byte, 21+trailing)
	packet[0], packet[1] = generated.OPGuiAction, generated.GUIActionTaskReviewAction
	binary.BigEndian.PutUint16(packet[2:], window)
	binary.BigEndian.PutUint64(packet[4:], generation)
	binary.BigEndian.PutUint64(packet[12:], offer)
	packet[20] = kind
	return packet
}

// EncodeTaskReviewField names the exact field in the displayed document.
func EncodeTaskReviewField(window uint16, generation, offer uint64, line uint32, field uint16) []byte {
	packet := taskReviewAction(window, generation, offer, 0, 6)
	binary.BigEndian.PutUint32(packet[21:], line)
	binary.BigEndian.PutUint16(packet[25:], field)
	return packet
}

// EncodeTaskReviewDecision carries the offer painted when the key was pressed.
func EncodeTaskReviewDecision(window uint16, generation, offer uint64, kind byte) []byte {
	return taskReviewAction(window, generation, offer, kind, 0)
}

// EncodeTaskReviewFit reports the content capacity, never the scroll position.
func EncodeTaskReviewFit(window uint16, generation uint64, cols, rows uint16) []byte {
	packet := taskReviewAction(window, generation, 0, 4, 4)
	binary.BigEndian.PutUint16(packet[21:], cols)
	binary.BigEndian.PutUint16(packet[23:], rows)
	return packet
}
