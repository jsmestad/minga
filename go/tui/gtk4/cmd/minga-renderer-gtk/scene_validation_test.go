package main

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestPaneGeometryRetainedByDeltaAndReplacedByShortPane(t *testing.T) {
	var f frontend
	full := paneGeometryWindow()
	commitPaneCandidate(t, &f, 1, 1, 0, full)

	delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: full.Window.ID, ContentEpoch: full.Window.ContentEpoch, CursorVisible: true,
	}}
	commitPaneCandidate(t, &f, 1, 2, 1, delta)
	if got := f.scene.Windows[full.Window.ID]; !got.CursorVisible || got.Geometry.TextRect != full.Window.Geometry.TextRect {
		t.Fatalf("overlay delta changed the presented text rect or lost the cursor: %+v", got)
	}

	// The separator consumes the top pane's only row. The gutter can also
	// consume the full width, leaving the text rect at the outer edge.
	short := full
	paneRect := protocol.Rect{Row: 2, Col: 8, Width: 3}
	textRect := protocol.Rect{Row: 2, Col: 11}
	short.Window.Geometry = protocol.PaneGeometry{
		WindowID: full.Window.ID, TotalRect: paneRect, ContentRect: paneRect,
		TextRect: textRect, GutterRect: paneRect, ClipRect: textRect, ViewportRows: 1,
	}
	commitPaneCandidate(t, &f, 2, 3, 0, short)
	if got := f.scene.Windows[full.Window.ID].Geometry.TextRect; got != textRect {
		t.Fatalf("replacement text rect = %+v, want %+v", got, textRect)
	}
}

func TestPaneGeometryRejectionKeepsLastScene(t *testing.T) {
	for _, tt := range []struct {
		name   string
		change func(*protocol.Command)
	}{
		{"replacement without geometry", func(c *protocol.Command) { c.Window.GeometrySet = false }},
		{"delta geometry for a different pane", func(c *protocol.Command) {
			c.Kind = protocol.CommandWindowDelta
			c.Window.Rows = nil
			c.Window.Geometry.WindowID++
		}},
		{"text outside pane", func(c *protocol.Command) { c.Window.Geometry.TextRect.Width++ }},
	} {
		t.Run(tt.name, func(t *testing.T) {
			var sent [][]byte
			f := frontend{send: func(message []byte) bool {
				if len(message) != 0 {
					sent = append(sent, message)
				}
				return true
			}}
			full := paneGeometryWindow()
			commitPaneCandidate(t, &f, 1, 1, 0, full)
			invalid := full
			tt.change(&invalid)
			f.accept([]protocol.Command{
				{Kind: protocol.CommandBeginFrame, Generation: 1, FrameSeq: 2, BaseFrameSeq: 1},
				invalid,
				{Kind: protocol.CommandCommitFrame, FrameSeq: 2},
			})
			want := protocol.EncodeFrameRejected(1, 2, 1, protocol.RejectDecodeFailure, protocol.DispositionRetryable)
			if len(sent) == 0 || !bytes.Equal(sent[0], want) || f.frames.Sequence() != 1 {
				t.Fatalf("invalid candidate advanced frame %d or failed to reject it: %x", f.frames.Sequence(), sent)
			}
			if got := f.scene.Windows[full.Window.ID]; !got.GeometrySet || got.Geometry.WindowID != full.Window.ID || got.Geometry.TextRect != full.Window.Geometry.TextRect {
				t.Fatalf("rejection overwrote displayed pane geometry: %+v", got.Geometry)
			}
			commitPaneCandidate(t, &f, 2, 3, 0, full)
		})
	}
}

func paneGeometryWindow() protocol.Command {
	total := protocol.Rect{Row: 4, Col: 8, Width: 20, Height: 12}
	content := protocol.Rect{Row: 5, Col: 8, Width: 20, Height: 11}
	text := protocol.Rect{Row: 5, Col: 11, Width: 17, Height: 11}
	return protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
		ID: 7, ContentEpoch: 9, GeometrySet: true,
		Geometry: protocol.PaneGeometry{
			WindowID: 7, TotalRect: total, ContentRect: content, TextRect: text, ClipRect: text,
			GutterRect: protocol.Rect{Row: 5, Col: 8, Width: 3, Height: 11}, ViewportRows: 11, ViewportCols: 17,
		},
	}}
}

func commitPaneCandidate(t *testing.T, f *frontend, generation, seq, base uint32, window protocol.Command) {
	t.Helper()
	f.frames.Push(protocol.Command{Kind: protocol.CommandBeginFrame, Generation: generation, FrameSeq: seq, BaseFrameSeq: base})
	if base == 0 {
		colors := make(map[byte]uint32)
		for slot := range frame.RequiredThemeSlots() {
			colors[slot] = uint32(slot)
		}
		f.frames.Push(protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiTheme, Theme: protocol.Theme{Colors: colors},
		}})
	}
	f.frames.Push(window)
	result := f.frames.Push(protocol.Command{Kind: protocol.CommandCommitFrame, FrameSeq: seq})
	if result.Candidate == nil {
		t.Fatalf("frame envelope rejected: %+v", result)
	}
	if prepared := f.frames.Prepare(result.Candidate); prepared.Candidate == nil {
		t.Fatalf("shared frame preparation failed: %+v", prepared)
	}
	next, err := f.prepareScene(result.Candidate)
	if err != nil {
		t.Fatalf("GTK pane preparation failed: %v", err)
	}
	// Install the next model without opening GTK widgets. The negative path
	// uses frontend.accept to check the wire rejection before publication.
	f.scene = next
	f.frames.Commit(result.Candidate)
}
