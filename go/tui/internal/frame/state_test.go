package frame_test

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestPreparedSceneCanBeRejectedBeforeClientPublication(t *testing.T) {
	var state frame.State
	theme := protocol.Theme{Colors: map[byte]uint32{}}
	for slot := range frame.RequiredThemeSlots() {
		theme.Colors[slot] = uint32(slot)
	}
	prepare := func(gen, seq, base uint32, text string, signWidth byte) *frame.Candidate {
		t.Helper()
		state.Push(protocol.Command{Kind: protocol.CommandBeginFrame, Generation: gen, FrameSeq: seq, BaseFrameSeq: base})
		if base == 0 {
			state.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTheme, Theme: theme}})
		}
		state.Push(protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
			ID: 1, Rows: []protocol.WindowRow{{ID: uint64(seq), Text: text}},
		}})
		state.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiGutter, WindowGutter: protocol.Gutter{WindowID: 1, SignColWidth: signWidth},
		}})
		result := state.Push(protocol.Command{Kind: protocol.CommandCommitFrame, FrameSeq: seq})
		if result.Candidate == nil {
			t.Fatalf("frame envelope rejected: %+v", result)
		}
		prepared := state.Prepare(result.Candidate)
		if prepared.Candidate == nil || prepared.Status != nil {
			t.Fatalf("preparation must return a candidate without an acknowledgement: %+v", prepared)
		}
		return prepared.Candidate
	}
	assertScene := func(scene frame.Snapshot, text string, signWidth byte, id uint64) {
		t.Helper()
		rows, indices := scene.Rows[1].VisibleRows(0, 1)
		if len(rows) != 1 || rows[0].Text != text || rows[0].ID != id || indices[0] != 0 || scene.Gutters[1].SignColWidth != signWidth {
			t.Fatalf("unexpected rows, indices, or gutter: %+v %v %+v", rows, indices, scene.Gutters[1])
		}
	}
	baseline := prepare(1, 1, 0, "last good", 1)
	state.Commit(baseline)
	candidate := prepare(1, 2, 1, "invalid chrome", 2)
	assertScene(candidate.Snapshot, "invalid chrome", 2, 2)
	assertScene(state.Current(), "last good", 1, 1)
	result := state.Reject(candidate, frame.Rejection{Reason: protocol.RejectDecodeFailure, Description: "invalid client chrome"})
	want := protocol.EncodeFrameRejected(1, 2, 1, protocol.RejectDecodeFailure, protocol.DispositionRetryable)
	if !bytes.Equal(result.Status, want) {
		t.Fatalf("rejected status = %x, want %x", result.Status, want)
	}
	assertScene(state.Current(), "last good", 1, 1)

	replacement := prepare(2, 3, 0, "recovered", 3)
	if ack := state.Commit(replacement); !bytes.Equal(ack, protocol.EncodeFrameApplied(2, 3)) {
		t.Fatalf("replacement ack = %x", ack)
	}
	assertScene(state.Current(), "recovered", 3, 3)
	assertScene(baseline.Snapshot, "last good", 1, 1)
}
