package port

import (
	"bytes"
	"errors"
	"io"
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestReadPacketsReportsTruncatedPacket(t *testing.T) {
	truncated := []byte{0, 0, 0, 2, generated.OPSetCursorShape}
	err := ReadPackets(bytes.NewReader(truncated), func(PacketMsg) {}, func(LogMsg) {})
	if !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("ReadPackets error = %v, want io.ErrUnexpectedEOF", err)
	}
}

func TestReadPacketsReportsCleanEOFWithoutSending(t *testing.T) {
	sent := 0
	err := ReadPackets(bytes.NewReader(nil), func(PacketMsg) { sent++ }, func(LogMsg) { sent++ })
	if err != nil {
		t.Fatalf("ReadPackets error = %v, want nil", err)
	}
	if sent != 0 {
		t.Fatalf("readPackets sent %d messages for clean EOF, want 0", sent)
	}
}

func TestReadPacketsDeliversDecodeMarkerWithoutDroppingNextPacket(t *testing.T) {
	var input bytes.Buffer
	for _, payload := range [][]byte{
		{generated.OPSetCursorShape, 1, 0xff},
		{generated.OPSetCursorShape, 2},
	} {
		if err := protocol.WritePacket(&input, payload); err != nil {
			t.Fatal(err)
		}
	}
	step := 0
	err := ReadPackets(&input, func(packet PacketMsg) {
		switch step {
		case 1:
			if len(packet.Commands) != 2 || packet.Commands[0].CursorShape != 1 || packet.Commands[1].Kind != protocol.CommandStreamError {
				t.Fatalf("malformed packet lost its valid prefix or stream marker: %+v", packet.Commands)
			}
		case 2:
			if len(packet.Commands) != 1 || packet.Commands[0].CursorShape != 2 {
				t.Fatalf("next packet was not delivered intact: %+v", packet.Commands)
			}
		default:
			t.Fatalf("packet delivered out of order at step %d", step)
		}
		step++
	}, func(log LogMsg) {
		if step != 0 || log.Level != protocol.LogLevelWarn {
			t.Fatalf("unexpected decode diagnostic at step %d: %+v", step, log)
		}
		step++
	})
	if err != nil || step != 3 {
		t.Fatalf("stream stopped at step %d: %v", step, err)
	}
}

// Regression for the gui_indent_guides (0x91) desync: an opcode the Go renderer
// does not explicitly decode must advance by its real framed length, not swallow
// the rest of the batch. Before the schema-driven CommandSize authority, 0x91 was
// mis-sized to 2 bytes and a stray byte consumed every following chrome command.
func TestDecodePacketDoesNotSwallowAfterIndentGuides(t *testing.T) {
	var batch []byte
	batch = append(batch, generated.OPSetCursorShape, 0)                             // fixed:2
	batch = append(batch, generated.OPGuiIndentGuides, 0x00, 0x06, 1, 2, 3, 4, 5, 6) // len16, 9 bytes
	batch = append(batch, generated.OPGuiStatusBar, 1, 0x01, 0x00, 0x02, 0xAA, 0xBB) // sectioned, 7 bytes
	batch = append(batch, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)           // fixed:9 (frame_seq + echoed input_seq)

	var warnings []string
	cmds := decodePacket(batch, func(_ byte, text string) { warnings = append(warnings, text) })
	if len(warnings) != 0 {
		t.Fatalf("unexpected warnings: %v", warnings)
	}

	// All four commands must survive: cursor, indent-guides (chrome), status bar, commit_frame.
	if len(cmds) != 4 {
		t.Fatalf("got %d commands, want 4: %+v", len(cmds), cmds)
	}
	if cmds[0].Kind != protocol.CommandSetCursorShape {
		t.Errorf("cmd[0] = %v, want SetCursorShape", cmds[0].Kind)
	}
	if cmds[len(cmds)-1].Kind != protocol.CommandCommitFrame {
		t.Errorf("last cmd = %v, want CommitFrame (frame not swallowed)", cmds[len(cmds)-1].Kind)
	}
}

// gui_window_overlay_delta (0xA0) is custom-framed: its decoder owns sizing.
// It must return a bounded size (17 bytes, or 22 with a cursorline) rather than
// len(payload); otherwise an overlay-only cursor update swallows commit_frame and
// any following chrome, the same blank/stale-frame failure this PR prevents.
func TestDecodePacketDoesNotSwallowAfterOverlayDelta(t *testing.T) {
	for _, tc := range []struct {
		name  string
		flags byte
		extra []byte
	}{
		{"no cursorline", 0x01, nil},
		{"with cursorline", 0x01 | 0x02, []byte{0, 5, 0x11, 0x22, 0x33}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var batch []byte
			// opcode + window_id(2) + content_epoch(4) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1)
			batch = append(batch, generated.OPGuiWindowOverlayDelta, 0, 1, 0, 0, 0, 2, tc.flags, 0, 3, 0, 4, 1)
			batch = append(batch, tc.extra...)
			batch = append(batch, 0, 0, 0, 4)                                                // mandatory accessibility_cursor_utf16
			batch = append(batch, generated.OPGuiStatusBar, 1, 0x01, 0x00, 0x02, 0xAA, 0xBB) // sectioned
			batch = append(batch, generated.OPCommitFrame, 0, 0, 0, 0, 0, 0, 0, 0)           // fixed:9 (frame_seq + echoed input_seq)

			cmds := decodePacket(batch, func(_ byte, text string) { t.Fatalf("unexpected warning: %s", text) })
			if len(cmds) != 3 {
				t.Fatalf("got %d commands, want 3 (overlay delta did not swallow): %+v", len(cmds), cmds)
			}
			if cmds[0].Kind != protocol.CommandWindowDelta {
				t.Errorf("cmd[0] = %v, want WindowDelta", cmds[0].Kind)
			}
			if cmds[len(cmds)-1].Kind != protocol.CommandCommitFrame {
				t.Errorf("last cmd = %v, want CommitFrame", cmds[len(cmds)-1].Kind)
			}
		})
	}
}

// A sizing/decode failure mid-batch must surface a CommandStreamError marker
// at the failure point and stop, rather than silently swallowing the rest (#2219).
// The model uses the marker to abort an open frame transaction and resync.
func TestDecodePacketSurfacesStreamErrorOnUnknownOpcode(t *testing.T) {
	var batch []byte
	batch = append(batch, generated.OPBeginFrame, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 1) // seq 5, base 0, generation 1
	batch = append(batch, generated.OPSetCursorShape, 0)                              // a valid command before the failure
	batch = append(batch, 0x6F)                                                       // unknown opcode (below chrome range, no schema size)

	var warnings []string
	cmds := decodePacket(batch, func(_ byte, text string) { warnings = append(warnings, text) })

	if len(cmds) != 3 {
		t.Fatalf("got %d commands, want 3 (begin, cursor, stream error): %+v", len(cmds), cmds)
	}
	if cmds[len(cmds)-1].Kind != protocol.CommandStreamError {
		t.Fatalf("last command should be a stream error marker, got %v", cmds[len(cmds)-1].Kind)
	}
	if len(warnings) != 1 {
		t.Fatalf("a stream error should warn exactly once, got %v", warnings)
	}
}

func TestDecodePacketContinuesAfterUnknownLengthPrefixedOpcode(t *testing.T) {
	for _, unknown := range [][]byte{
		{0xFF, 0, 0},
		{0xFF, 0, 3, generated.OPSetCursorShape, 1, generated.OPBeginFrame},
	} {
		batch := []byte{generated.OPBeginFrame, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 1}
		batch = append(batch, generated.OPSetCursorShape, 0)
		batch = append(batch, unknown...)
		batch = append(batch, generated.OPSetCursorShape, 2)
		batch = append(batch, generated.OPCommitFrame, 0, 0, 0, 5, 0, 0, 0, 0)

		commands := decodePacket(batch, func(_ byte, text string) {
			t.Fatalf("forward-compatible command invalidated the frame: %s", text)
		})
		var shapes []byte
		for _, command := range commands {
			if command.Kind == protocol.CommandSetCursorShape {
				shapes = append(shapes, command.CursorShape)
			}
			if command.Kind == protocol.CommandStreamError {
				t.Fatal("complete length-prefixed command produced a stream error")
			}
		}
		if !bytes.Equal(shapes, []byte{0, 2}) {
			t.Fatalf("cursor commands before/after unknown payload = %v, want [0 2]", shapes)
		}
		last := commands[len(commands)-1]
		if last.Kind != protocol.CommandCommitFrame || last.FrameSeq != 5 {
			t.Fatalf("following frame commit was not preserved: %+v", last)
		}
	}
}
