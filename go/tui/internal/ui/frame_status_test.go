package ui

import (
	"encoding/binary"
	"testing"

	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestCommitEmitsAppliedOnlyAfterCompletePublication(t *testing.T) {
	out := make(chan []byte, 16)
	m := New(40, 8, out)
	m = applyTo(t, m, beginFrame(1, 0), testThemeCommand(), windowRowsCommand(1, "committed"), commitFrame(1))
	packets := drainOutboundPackets(out)
	if len(packets) == 0 {
		t.Fatal("missing frame_applied")
	}
	last := packets[len(packets)-1]
	if len(last) != 9 || last[0] != generated.OPFrameApplied || binary.BigEndian.Uint32(last[1:5]) != 1 || binary.BigEndian.Uint32(last[5:9]) != 1 {
		t.Fatalf("last packet should acknowledge committed generation/frame: %v", last)
	}
	if got := renderedBody(m); got == "" {
		t.Fatal("frame must be published before applied is emitted")
	}
}

func TestRejectedTransactionEmitsOnlyTypedRejectionAndDoesNotPublish(t *testing.T) {
	out := make(chan []byte, 16)
	m := New(40, 8, out)
	beforeWindows := len(m.frames.Windows)
	beforeCommitted := m.frames.Sequence()
	m = applyTo(t, m, beginFrame(9, 4), commitFrame(9))
	packets := drainOutboundPackets(out)
	if len(packets) != 2 || packets[0][0] != generated.OPFrameRejected || packets[1][0] != generated.OPLogMessage {
		t.Fatalf("automatic recovery must emit one rejection plus diagnostics only: %v", packets)
	}
	for _, packet := range packets {
		if packet[0] == generated.OPRequestKeyframe {
			t.Fatalf("automatic rejection must not also request a keyframe: %v", packets)
		}
	}
	if len(m.frames.Windows) != beforeWindows || m.frames.Sequence() != beforeCommitted {
		t.Fatal("rejected frame partially published semantic state")
	}
}

func TestTerminalResourcePolicyRejectionPreservesLastGoodAndEmitsOnce(t *testing.T) {
	out := make(chan []byte, 16)
	m := New(40, 8, out)
	m = applyTo(t, m, beginFrame(1, 0), testThemeCommand(), windowRowsCommand(1, "baseline"), commitFrame(1))
	drainOutboundPackets(out)

	reject := func() {
		m.frames.Push(beginFrame(2, 1))
		m.frames.Push(windowRowsCommand(1, "must not publish"))
		result := m.frames.Push(commitFrame(2))
		m.reportFrameResult(m.frames.Reject(result.Candidate, renderframe.Rejection{
			Reason: protocol.RejectResourcePolicy, Description: "resource policy",
		}))
	}
	reject()
	packets := drainOutboundPackets(out)
	if len(packets) != 2 || packets[0][0] != generated.OPFrameRejected || packets[0][13] != protocol.RejectResourcePolicy || packets[0][14] != byte(protocol.DispositionTerminal) {
		t.Fatalf("expected terminal resource rejection plus one diagnostic: %v", packets)
	}
	if m.frames.Sequence() != 1 || m.frames.Generation() != 1 {
		t.Fatalf("terminal rejection changed last-good frame: generation=%d seq=%d", m.frames.Generation(), m.frames.Sequence())
	}
	if got := m.frames.Windows[1].Rows[0].Text; got != "baseline" {
		t.Fatalf("terminal rejection partially published %q", got)
	}

	// Re-processing the same correlated terminal intent must not emit again.
	reject()
	if duplicate := drainOutboundPackets(out); len(duplicate) != 0 {
		t.Fatalf("duplicate terminal rejection emitted again: %v", duplicate)
	}
}

func TestWrongWindowEpochRejectsTransactionWithoutPartialApply(t *testing.T) {
	out := make(chan []byte, 16)
	m := New(40, 8, out)
	m = applyTo(t, m, beginFrame(1, 0), testThemeCommand(), windowRowsCommand(1, "baseline"), commitFrame(1))
	drainOutboundPackets(out)

	wrongEpoch := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: 1, ContentEpoch: 99,
		Rows: []protocol.WindowRow{{ID: 2, ContentHash: 2, Text: "must not publish"}},
	}}
	m = applyTo(t, m, beginFrame(2, 1), wrongEpoch, commitFrame(2))
	packets := drainOutboundPackets(out)
	if len(packets) != 2 || packets[0][0] != generated.OPFrameRejected || packets[0][13] != protocol.RejectWindowEpoch {
		t.Fatalf("expected window-epoch frame rejection plus diagnostic, got %v", packets)
	}
	if got := m.frames.Windows[1].Rows[0].Text; got != "baseline" {
		t.Fatalf("wrong-epoch transaction partially published: %q", got)
	}
	if m.frames.Sequence() != 1 {
		t.Fatalf("wrong-epoch frame advanced commit sequence to %d", m.frames.Sequence())
	}
}

func TestWindowReferenceMissReportsTargetWithoutPublishingSiblingState(t *testing.T) {
	out := make(chan []byte, 16)
	m := New(40, 8, out)
	m = applyTo(t, m, beginFrame(1, 0), testThemeCommand(), windowRowsCommand(1, "baseline"), commitFrame(1))
	drainOutboundPackets(out)

	missing := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: 2, ContentEpoch: 1,
		Rows: []protocol.WindowRow{{Ref: true, ID: 999, ContentHash: 999}},
	}}
	m = applyTo(t, m, beginFrame(2, 1), missing, commitFrame(2))
	packets := drainOutboundPackets(out)
	if len(packets) != 1 || len(packets[0]) != 15 || packets[0][0] != generated.OPWindowRefMiss {
		t.Fatalf("expected one targeted window_ref_miss, got %v", packets)
	}
	if got := binary.BigEndian.Uint16(packets[0][13:15]); got != 2 {
		t.Fatalf("window id = %d, want 2", got)
	}
	if _, ok := m.frames.Windows[2]; ok {
		t.Fatal("missing-window delta must not publish")
	}
	if m.resyncPending {
		t.Fatal("targeted ref recovery must not enter global base-zero resync")
	}
	if got := m.frames.Windows[1].Rows[0].Text; got != "baseline" {
		t.Fatalf("sibling window changed: %q", got)
	}
}
