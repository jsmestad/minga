package ui

import (
	"encoding/binary"
	"reflect"
	"strings"
	"testing"

	"github.com/charmbracelet/x/ansi"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/port"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// beginFrame builds a begin_frame command for a transaction (#2219).
func beginFrame(seq, base uint32) protocol.Command {
	return protocol.Command{Kind: protocol.CommandBeginFrame, FrameSeq: seq, BaseFrameSeq: base, Generation: 1}
}

// commitFrame builds a commit_frame command for a transaction (#2219).
func commitFrame(seq uint32) protocol.Command {
	return protocol.Command{Kind: protocol.CommandCommitFrame, FrameSeq: seq}
}

// windowRowsCommand builds a full window-content command carrying a single row
// of text, so a test can prove whether that text reached the rendered View.
func windowRowsCommand(id uint16, text string) protocol.Command {
	return protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
		ID:            id,
		CursorVisible: true,
		Rows:          []protocol.WindowRow{{Text: text}},
	}}
}

func transcriptCommand(frame protocol.AgentTranscript) protocol.Command {
	return protocol.Command{
		Kind: protocol.CommandChrome,
		Chrome: protocol.ChromePayload{
			Opcode:          generated.OPGuiAgentTranscript,
			AgentTranscript: frame,
		},
	}
}

func renderedBody(model Model) string {
	return ansi.Strip(model.View().Content)
}

// drainKeyframeRequests reports how many request_keyframe (0x08) packets and the
// last_good_frame_seq they carried were written to the out channel.
func drainKeyframeRequests(t *testing.T, out chan []byte) []uint32 {
	t.Helper()
	var seqs []uint32
	for _, packet := range drainOutboundPackets(out) {
		if seq, ok := decodeKeyframeRequest(packet); ok {
			seqs = append(seqs, seq)
		}
	}
	return seqs
}

func drainOutboundPackets(out chan []byte) [][]byte {
	var packets [][]byte
	for {
		select {
		case packet := <-out:
			packets = append(packets, packet)
		default:
			return packets
		}
	}
}

func decodeKeyframeRequest(packet []byte) (uint32, bool) {
	if len(packet) != 9 || packet[0] != generated.OPRequestKeyframe {
		return 0, false
	}
	return uint32(packet[1])<<24 | uint32(packet[2])<<16 | uint32(packet[3])<<8 | uint32(packet[4]), true
}

func decodeLogMessage(packet []byte) (byte, string, bool) {
	if len(packet) < 4 || packet[0] != generated.OPLogMessage {
		return 0, "", false
	}
	msgLen := int(packet[2])<<8 | int(packet[3])
	if len(packet) != 4+msgLen {
		return 0, "", false
	}
	return packet[1], string(packet[4:]), true
}

func applyTo(t *testing.T, model Model, commands ...protocol.Command) Model {
	t.Helper()
	updated, _ := model.Update(port.PacketMsg{Commands: commands})
	return updated.(Model)
}

func (m *Model) putWindow(window protocol.WindowContent) {
	store, err := renderframe.BuildWindowRowStore(window)
	if err != nil {
		m.removeWindow(window.ID)
		return
	}
	window.Rows = renderframe.CompatibilityRows(store)
	m.publishWindow(window, store)
	m.refreshCursorFromWindows()
}

func (m *Model) applyWindowDelta(delta protocol.WindowContent) {
	window, ok := m.frames.Windows[delta.ID]
	if !ok || window.ContentEpoch != delta.ContentEpoch {
		return
	}
	next := m.frames.Rows[delta.ID]
	var err error
	if delta.RowSplicesSet {
		next, _, err = next.Splice(delta, nil)
	} else if delta.Rows != nil {
		next, _, err = next.ResolveRows(delta.Rows)
	}
	if err == nil && (delta.Rows != nil || delta.RowSplicesSet) {
		next, err = next.WithWireHiddenRows(delta)
	}
	if err != nil {
		m.removeWindow(delta.ID)
		return
	}
	if delta.Rows != nil || delta.RowSplicesSet {
		window.Rows = renderframe.CompatibilityRows(next)
	}
	m.publishWindow(renderframe.MergeWindowDelta(window, delta), next)
	m.refreshCursorFromWindows()
}

func (m *Model) publishWindow(window protocol.WindowContent, store renderframe.Rows) {
	before := m.foldBasis(m.frames.Current(), window.ID)
	m.frames.Rows[window.ID] = store
	m.projectWindow(before, window, store)
	window.Scroll.ResetRequired = false
	window.HiddenRows, window.HiddenRowsSet = nil, false
	m.frames.Windows[window.ID] = window
}

func (m *Model) removeWindow(id uint16) {
	delete(m.frames.Windows, id)
	delete(m.frames.Rows, id)
	delete(m.frames.Gutters, id)
	delete(m.frames.Semantics, id)
	m.discardWindowProjection(id)
	m.lineCache.dropWindow(id)
	for index, windowID := range m.windowOrder {
		if windowID == id {
			m.windowOrder = append(m.windowOrder[:index], m.windowOrder[index+1:]...)
			return
		}
	}
}

// Automatic invalidation emits typed rejection only. Stale in-flight frames may
// reject too, but none may duplicate recovery with request_keyframe.
func TestInvalidationNeverAutomaticallyRequestsKeyframe(t *testing.T) {
	out := make(chan []byte, 8)
	m := New(80, 24, out)

	// First invalidation: commit with no open transaction.
	m = applyTo(t, m, commitFrame(7))
	if seqs := drainKeyframeRequests(t, out); len(seqs) != 0 {
		t.Fatalf("automatic invalidation must not request_keyframe, got %d", len(seqs))
	}

	// Stale in-flight frame: base mismatch while resync is already pending.
	m = applyTo(t, m, beginFrame(8, 7), windowRowsCommand(1, "stale"), commitFrame(8))
	if seqs := drainKeyframeRequests(t, out); len(seqs) != 0 {
		t.Fatalf("pending resync must not re-request, got %d", len(seqs))
	}

	// The keyframe arrives and commits: pending clears, content applies.
	m = applyTo(t, m, beginFrame(9, 0), testThemeCommand(), windowRowsCommand(1, "fresh"), commitFrame(9))
	if m.resyncPending {
		t.Fatal("valid commit should clear resyncPending")
	}
	if !strings.Contains(renderedBody(m), "fresh") {
		t.Fatal("keyframe content should render after commit")
	}
}

func TestInvalidationLogsToMessagesAndDebouncesDiagnostics(t *testing.T) {
	out := make(chan []byte, 8)
	m := New(80, 24, out)

	m = applyTo(t, m, commitFrame(7))
	packets := drainOutboundPackets(out)

	var logs []string
	var keyframes []uint32
	for _, packet := range packets {
		if seq, ok := decodeKeyframeRequest(packet); ok {
			keyframes = append(keyframes, seq)
		}
		if level, text, ok := decodeLogMessage(packet); ok {
			if level != protocol.LogLevelWarn {
				t.Fatalf("invalidation log level = %d, want warn", level)
			}
			logs = append(logs, text)
		}
	}

	if len(keyframes) != 0 {
		t.Fatalf("automatic invalidation must not request a keyframe, got %v", keyframes)
	}
	if len(logs) != 1 {
		t.Fatalf("first invalidation should send one log_message, got %d", len(logs))
	}
	if !strings.Contains(logs[0], "Go TUI frame invalidated (commit_frame with no open transaction)") {
		t.Fatalf("invalidation log should explain the reason, got %q", logs[0])
	}

	m = applyTo(t, m, beginFrame(8, 7), windowRowsCommand(1, "stale"), commitFrame(8))
	packets = drainOutboundPackets(out)
	for _, packet := range packets {
		if _, ok := decodeKeyframeRequest(packet); ok {
			t.Fatal("pending resync must debounce duplicate keyframe recovery")
		}
		if _, _, ok := decodeLogMessage(packet); ok {
			t.Fatal("pending resync must debounce duplicate diagnostics")
		}
	}
}

func TestStaleRecoveryGenerationIsConsumedWithoutPublication(t *testing.T) {
	model := New(40, 8, nil)
	freshBegin := beginFrame(1, 0)
	freshBegin.Generation = 11
	model = applyTo(t, model, freshBegin, testThemeCommand(), windowRowsCommand(1, "fresh"), commitFrame(1))
	before := renderedBody(model)

	staleBegin := beginFrame(2, 1)
	staleBegin.Generation = 10
	model = applyTo(t, model, staleBegin, windowRowsCommand(1, "stale"), commitFrame(2))
	if got := renderedBody(model); got != before {
		t.Fatalf("stale recovery generation published content: %q", got)
	}
	if model.frames.Sequence() != 1 || model.frames.Generation() != 11 {
		t.Fatalf("stale generation advanced committed lineage: seq=%d generation=%d", model.frames.Sequence(), model.frames.Generation())
	}
}

// AC-3: a begin + partial content leaves View() output unchanged until commit.

func TestStagingDoesNotPaintBeforeCommit(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)

	// Commit a first keyframe so there is a known baseline frame on screen.
	model = applyTo(t, model, beginFrame(1, 0), testThemeCommand(), windowRowsCommand(1, "committed line"), commitFrame(1))
	before := renderedBody(model)
	if !strings.Contains(before, "committed line") {
		t.Fatalf("baseline frame should render committed content: %q", before)
	}

	// Open a new transaction and feed partial content WITHOUT committing.
	model = applyTo(t, model, beginFrame(2, 1), windowRowsCommand(1, "staged but uncommitted"))

	mid := renderedBody(model)
	if strings.Contains(mid, "staged but uncommitted") {
		t.Fatalf("uncommitted staged content must not paint: %q", mid)
	}
	if mid != before {
		t.Fatalf("View output changed before commit:\n before=%q\n after =%q", before, mid)
	}
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("a healthy open transaction must not request a keyframe: %v", reqs)
	}
}

// AC-3: commit applies the staged frame atomically.
func TestStagingAppliesAtomicallyOnCommit(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model, beginFrame(1, 0), testThemeCommand(), windowRowsCommand(1, "first frame"), commitFrame(1))

	// Stage the next frame across two separate packets, committing only at the end.
	model = applyTo(t, model, beginFrame(2, 1), windowRowsCommand(1, "second frame"))
	if got := renderedBody(model); strings.Contains(got, "second frame") {
		t.Fatalf("content must not paint mid-transaction: %q", got)
	}
	model = applyTo(t, model, commitFrame(2))

	got := renderedBody(model)
	if !strings.Contains(got, "second frame") {
		t.Fatalf("commit should apply the staged frame: %q", got)
	}
	if strings.Contains(got, "first frame") {
		t.Fatalf("committed frame should replace the prior content: %q", got)
	}
	if got := model.frames.Sequence(); got != 2 {
		t.Fatalf("lastCommittedSeq = %d, want 2", got)
	}
}

func TestInvalidTranscriptRejectsCompleteFrameAndRecoveryKeyframeRestoresUpdates(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model,
		beginFrame(1, 0),
		testThemeCommand(),
		windowRowsCommand(1, "baseline"),
		transcriptCommand(replaceFrame(1, msg(1, "first"))),
		commitFrame(1),
	)
	drainOutboundPackets(out)

	model.transcript.truncated = true
	model.transcript.pinned = false
	model.transcript.anchor = transcriptAnchor{slot: model.transcript.entry(0).slot, row: 1}
	model.transcript.pendingScroll = -3
	model.transcript.pinTransition = pinScrolledAway
	beforeTheme := model.chrome[generated.OPGuiTheme].Theme.Colors[themeEditorBG]

	nextTheme := testThemeCommand()
	nextTheme.Chrome.Theme.Colors[themeEditorBG] = 0x010203
	model.applyCommands([]protocol.Command{
		beginFrame(2, 1),
		nextTheme,
		windowRowsCommand(1, "must not publish"),
		transcriptCommand(replaceFrame(2, msg(9, "replacement"))),
		transcriptCommand(appendFrame(2, 1, 1, msg(10, "invalid suffix"))),
		commitFrame(2),
	})

	packets := drainOutboundPackets(out)
	rejections := 0
	applied := 0
	for _, packet := range packets {
		switch packet[0] {
		case generated.OPFrameRejected:
			rejections++
			if len(packet) != 15 || binary.BigEndian.Uint32(packet[1:5]) != 1 || binary.BigEndian.Uint32(packet[5:9]) != 2 || binary.BigEndian.Uint32(packet[9:13]) != 1 || packet[13] != protocol.RejectTranscriptDesync || packet[14] != byte(protocol.DispositionRetryable) {
				t.Fatalf("unexpected transcript rejection: %v", packet)
			}
		case generated.OPFrameApplied:
			applied++
		}
	}
	if rejections != 1 || applied != 0 {
		t.Fatalf("invalid transcript emitted rejections=%d applied=%d packets=%v", rejections, applied, packets)
	}
	if model.frames.Sequence() != 1 {
		t.Fatalf("invalid transcript advanced commit sequence to %d", model.frames.Sequence())
	}
	if got := model.frames.Windows[1].Rows[0].Text; got != "baseline" {
		t.Fatalf("invalid transcript published sibling window %q", got)
	}
	if got := model.chrome[generated.OPGuiTheme].Theme.Colors[themeEditorBG]; got != beforeTheme {
		t.Fatalf("invalid transcript published sibling chrome %#x", got)
	}
	if model.transcript.epoch != 1 || model.transcript.len() != 1 || model.transcript.entry(0).message.ID != 1 || !model.transcript.truncated || model.transcript.pinned || model.transcript.anchor.row != 1 || model.transcript.pendingScroll != -3 || model.transcript.pinTransition != pinScrolledAway {
		t.Fatalf("invalid transcript changed live transcript state: %+v", model.transcript)
	}

	model.applyCommands([]protocol.Command{
		beginFrame(3, 0),
		testThemeCommand(),
		windowRowsCommand(1, "recovered"),
		transcriptCommand(replaceFrame(2, msg(9, "replacement"))),
		commitFrame(3),
	})
	if model.resyncPending {
		t.Fatal("recovery keyframe did not clear pending resync")
	}
	if model.frames.Sequence() != 3 || model.frames.Windows[1].Rows[0].Text != "recovered" || model.transcript.epoch != 2 || model.transcript.entry(0).message.ID != 9 || !model.transcript.pinned || model.transcript.anchor != (transcriptAnchor{}) {
		t.Fatalf("recovery keyframe did not publish complete state: seq=%d window=%q transcript=%+v", model.frames.Sequence(), model.frames.Windows[1].Rows[0].Text, model.transcript)
	}
}

func TestMultipleTranscriptCommandsFoldInOrderAndPublishOnce(t *testing.T) {
	model := New(40, 8, nil)
	model = applyTo(t, model,
		beginFrame(1, 0),
		testThemeCommand(),
		transcriptCommand(replaceFrame(7, msg(1, "first"))),
		transcriptCommand(appendFrame(7, 0, 1, msg(2, "second"))),
		transcriptCommand(appendFrame(7, 0, 2, msg(3, "third"))),
		commitFrame(1),
	)

	if got, want := ids(testTranscriptMessages(model.transcript)), []uint32{1, 2, 3}; len(got) != len(want) || got[0] != want[0] || got[1] != want[1] || got[2] != want[2] {
		t.Fatalf("ordered transcript fold = %v, want %v", got, want)
	}
}

func TestTranscriptPreparationRejectsEveryInvalidTransition(t *testing.T) {
	tests := []struct {
		name string
		seed *protocol.AgentTranscript
		bad  protocol.AgentTranscript
	}{
		{name: "append before seed", bad: appendFrame(1, 0, 0, msg(1, "early"))},
		{name: "epoch mismatch", seed: transcriptFrame(replaceFrame(1, msg(1, "seed"))), bad: appendFrame(2, 0, 1, msg(2, "wrong epoch"))},
		{name: "short retained prefix", seed: transcriptFrame(replaceFrame(1, msg(1, "seed"))), bad: appendFrame(1, 1, 1, msg(2, "orphan"))},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			out := make(chan []byte, 16)
			model := New(40, 8, out)
			seedCommands := []protocol.Command{beginFrame(1, 0), testThemeCommand(), windowRowsCommand(1, "baseline")}
			if tt.seed != nil {
				seedCommands = append(seedCommands, transcriptCommand(*tt.seed))
			}
			seedCommands = append(seedCommands, commitFrame(1))
			model.applyCommands(seedCommands)
			drainOutboundPackets(out)

			before := testTranscriptSnapshot(model.transcript)
			model.applyCommands([]protocol.Command{beginFrame(2, 1), transcriptCommand(tt.bad), commitFrame(2)})

			if model.frames.Sequence() != 1 || !reflect.DeepEqual(model.transcript, before) {
				t.Fatalf("invalid transition changed committed state: seq=%d before=%+v after=%+v", model.frames.Sequence(), before, model.transcript)
			}
			packets := drainOutboundPackets(out)
			rejections := 0
			for _, packet := range packets {
				if packet[0] == generated.OPFrameApplied {
					t.Fatalf("invalid transition emitted frame_applied: %v", packets)
				}
				if packet[0] == generated.OPFrameRejected {
					rejections++
					if packet[13] != protocol.RejectTranscriptDesync || packet[14] != byte(protocol.DispositionRetryable) {
						t.Fatalf("wrong rejection packet: %v", packet)
					}
				}
			}
			if rejections != 1 {
				t.Fatalf("rejections = %d, want 1; packets=%v", rejections, packets)
			}
		})
	}
}

func TestSameEpochFullReplacementPreservesReadingPosition(t *testing.T) {
	model := New(40, 8, nil)
	model.applyCommands([]protocol.Command{
		beginFrame(1, 0),
		testThemeCommand(),
		transcriptCommand(replaceFrame(4, msg(1, "first"), msg(2, "second"))),
		commitFrame(1),
	})
	model.transcript.pinned = false
	model.transcript.anchor = transcriptAnchor{slot: model.transcript.entry(0).slot, row: 1}
	model.transcript.pendingScroll = -2

	model.applyCommands([]protocol.Command{
		beginFrame(2, 1),
		transcriptCommand(replaceFrame(4, msg(3, "compacted"))),
		commitFrame(2),
	})

	if model.transcript.pinned || model.transcript.anchor.slot != model.transcript.entry(0).slot || model.transcript.anchor.row != 1 || model.transcript.pendingScroll != -2 {
		t.Fatalf("same-epoch replacement reset reading position: %+v", model.transcript)
	}
	if got := ids(testTranscriptMessages(model.transcript)); len(got) != 1 || got[0] != 3 {
		t.Fatalf("same-epoch replacement messages = %v, want [3]", got)
	}
}

func transcriptFrame(frame protocol.AgentTranscript) *protocol.AgentTranscript {
	return &frame
}

// AC-3: a truncated transaction does not partially paint or automatically ask
// for a keyframe; the prior committed frame stays on screen.
func TestTruncatedTransactionRejectsAndKeepsPriorFrame(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model, beginFrame(7, 0), testThemeCommand(), windowRowsCommand(1, "good frame"), commitFrame(7))
	drainKeyframeRequests(t, out) // clear

	// Open a transaction, feed content, then open ANOTHER begin before committing.
	model = applyTo(t, model, beginFrame(8, 7), windowRowsCommand(1, "doomed partial"), beginFrame(9, 7))

	got := renderedBody(model)
	if strings.Contains(got, "doomed partial") {
		t.Fatalf("truncated transaction must not paint partial content: %q", got)
	}
	if !strings.Contains(got, "good frame") {
		t.Fatalf("prior committed frame should remain on screen: %q", got)
	}
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("truncation must not automatically request a keyframe, got %v", reqs)
	}
	if !model.resyncPending {
		t.Fatal("model should mark resync pending after truncation")
	}
}

// AC-3: a malformed transaction is rejected without an automatic keyframe
// request and keeps the prior frame.
func TestStreamErrorInsideTransactionRejects(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model, beginFrame(3, 0), testThemeCommand(), windowRowsCommand(1, "stable"), commitFrame(3))
	drainKeyframeRequests(t, out)

	// The reader appends CommandStreamError at the failure point and stops, so no
	// commit_frame follows it in the batch.
	model = applyTo(t, model,
		beginFrame(4, 3),
		windowRowsCommand(1, "partial then garbage"),
		protocol.Command{Kind: protocol.CommandStreamError},
	)

	got := renderedBody(model)
	if strings.Contains(got, "partial then garbage") {
		t.Fatalf("a stream error must abort the transaction without painting: %q", got)
	}
	if !strings.Contains(got, "stable") {
		t.Fatalf("prior committed frame should remain: %q", got)
	}
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("stream error must not automatically request a keyframe, got %v", reqs)
	}
}

// A stream error OUTSIDE any transaction is harmless (transport survivor) and
// must not request a keyframe.
func TestStreamErrorOutsideTransactionIsHarmless(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model, protocol.Command{Kind: protocol.CommandStreamError})
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("out-of-band stream error must not request a keyframe: %v", reqs)
	}
}

// AC-2: a commit whose seq does not match the open begin is rejected.
func TestCommitSeqMismatchRejects(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model, beginFrame(10, 0), testThemeCommand(), windowRowsCommand(1, "base"), commitFrame(10))
	drainKeyframeRequests(t, out)

	model = applyTo(t, model, beginFrame(11, 10), windowRowsCommand(1, "mismatch"), commitFrame(99))

	if got := renderedBody(model); strings.Contains(got, "mismatch") {
		t.Fatalf("a seq-mismatched commit must not apply staged content: %q", got)
	}
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("seq mismatch must not automatically request a keyframe, got %v", reqs)
	}
	if model.frames.Sequence() != 10 {
		t.Fatalf("lastCommittedSeq should stay at 10 after a rejected commit, got %d", model.frames.Sequence())
	}
}

// AC-2: a delta transaction whose base does not match the last committed frame
// is rejected without a second automatic recovery trigger.
func TestBaseMismatchRejects(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model, beginFrame(20, 0), testThemeCommand(), windowRowsCommand(1, "committed"), commitFrame(20))
	drainKeyframeRequests(t, out)

	// base 19 was never committed (last good is 20) -> base mismatch.
	model = applyTo(t, model, beginFrame(21, 19), windowRowsCommand(1, "bad base"), commitFrame(21))

	if got := renderedBody(model); strings.Contains(got, "bad base") {
		t.Fatalf("a base-mismatched transaction must not apply: %q", got)
	}
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("base mismatch must not automatically request a keyframe, got %v", reqs)
	}
}

// AC-2: the resync indicator shows after a drop and clears when a valid keyframe
// commits.
func TestResyncIndicatorShowsThenClearsOnKeyframe(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model, beginFrame(30, 0), testThemeCommand(), windowRowsCommand(1, "ok"), commitFrame(30))

	// Force an invalidation (double begin).
	model = applyTo(t, model, beginFrame(31, 30), beginFrame(32, 30))
	if !model.resyncPending {
		t.Fatal("resyncPending should be set after a drop")
	}
	footer := ansi.Strip(strings.Join(model.footerLines(), "\n"))
	if !strings.Contains(footer, "resync") {
		t.Fatalf("footer should surface a resync indicator: %q", footer)
	}

	// A valid keyframe (base 0) arrives and commits -> indicator clears.
	model = applyTo(t, model, beginFrame(40, 0), testThemeCommand(), windowRowsCommand(1, "recovered"), commitFrame(40))
	if model.resyncPending {
		t.Fatal("resyncPending should clear after a valid commit")
	}
	footer = ansi.Strip(strings.Join(model.footerLines(), "\n"))
	if strings.Contains(footer, "resync") {
		t.Fatalf("resync indicator should clear after recovery: %q", footer)
	}
	if got := renderedBody(model); !strings.Contains(got, "recovered") {
		t.Fatalf("recovered keyframe should render: %q", got)
	}
}

// Out-of-band no-op compatibility commands, such as font setup decoded by the TUI only for sizing, must not invalidate the frame stream.
func TestOutOfBandNoopDoesNotRequestKeyframe(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)

	model = applyTo(t, model, protocol.Command{Kind: protocol.CommandNoop})

	if model.resyncPending {
		t.Fatal("out-of-band no-op must not mark resync pending")
	}
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("out-of-band no-op must not request a keyframe: %v", reqs)
	}
}

// Out-of-band allowance: set_title, set_window_bg, and clipboard_write arriving with no open transaction apply directly as sanctioned side channels and do NOT request a keyframe.
func TestOutOfBandSideChannelsApplyWithoutTransaction(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)

	model = applyTo(t, model,
		protocol.Command{Kind: protocol.CommandSetTitle, Title: "minga - file.ex"},
		protocol.Command{Kind: protocol.CommandSetWindowBg, WindowBg: 0x112233},
		protocol.Command{Kind: protocol.CommandClipboardWrite, ClipboardText: "copied text"},
	)

	if model.title != "minga - file.ex" {
		t.Fatalf("out-of-band set_title should apply directly, got %q", model.title)
	}
	if model.bg != 0x112233 {
		t.Fatalf("out-of-band set_window_bg should apply directly, got 0x%06X", model.bg)
	}
	if model.pendingClipboard != "copied text" {
		t.Fatalf("out-of-band clipboard_write should apply directly, got %q", model.pendingClipboard)
	}
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("sanctioned out-of-band commands must not request a keyframe: %v", reqs)
	}
}

// A semantic command with no open transaction is a protocol violation under the
// staged model: it must NOT apply and is reported by typed rejection only.
func TestSemanticCommandOutsideTransactionRejects(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	model = applyTo(t, model, beginFrame(50, 0), testThemeCommand(), windowRowsCommand(1, "committed"), commitFrame(50))
	drainKeyframeRequests(t, out)

	model = applyTo(t, model, windowRowsCommand(1, "stray semantic"))

	if got := renderedBody(model); strings.Contains(got, "stray semantic") {
		t.Fatalf("a stray out-of-transaction semantic command must not paint: %q", got)
	}
	if reqs := drainKeyframeRequests(t, out); len(reqs) != 0 {
		t.Fatalf("stray semantic command must not automatically request a keyframe, got %v", reqs)
	}
}

// Latency resolves at commit, not at begin: a stamped sequence echoed on
// commit_frame produces a sample.
func TestLatencyResolvesOnCommit(t *testing.T) {
	out := make(chan []byte, 16)
	model := New(40, 8, out)
	seq := model.latency.Stamp()

	model = applyTo(t, model, beginFrame(60, 0), testThemeCommand(), windowRowsCommand(1, "frame"))
	if model.latency.Snapshot().Resolved != 0 {
		t.Fatal("latency must not resolve before commit")
	}

	commit := commitFrame(60)
	commit.InputSeq = seq
	model = applyTo(t, model, commit)
	if model.latency.Snapshot().Resolved != 1 {
		t.Fatalf("commit_frame should resolve the latency sample, resolved=%d", model.latency.Snapshot().Resolved)
	}
}
