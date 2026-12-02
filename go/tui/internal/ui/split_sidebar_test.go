package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestSidebarKeepsSplitGridCoordinates(t *testing.T) {
	for _, tc := range []struct {
		name, kind    string
		cols, left    uint16
		first, second uint16 // primary-grid divider columns
	}{
		{name: "closed", cols: 80, first: 39, second: 59},
		{name: "file tree", kind: "file_tree", cols: 80, left: 30, first: 39, second: 59},
		{name: "git status", kind: "git_status", cols: 80, left: 21, first: 39, second: 59},
		{name: "extension", kind: "deployments", cols: 80, left: 21, first: 39, second: 59},
		{name: "narrow hides tree", kind: "file_tree", cols: 48, first: 23, second: 35},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out := make(chan []byte, 32)
			model := New(tc.cols, 24, out)
			var providers []protocol.Sidebar
			if tc.kind != "" {
				providers = []protocol.Sidebar{{ID: "panel", SemanticKind: tc.kind, DisplayName: "Panel", Visible: true, PreferredWidth: 30}}
			}
			height := uint16(model.layout.body.Height)
			panes := []struct {
				rect protocol.Rect
				text string
			}{
				{protocol.Rect{Width: tc.first, Height: height}, "left code needs clipping to its pane"},
				{protocol.Rect{Col: tc.first + 1, Width: tc.second - tc.first - 1, Height: height}, "middle code"},
				{protocol.Rect{Col: tc.second + 1, Width: tc.cols - tc.second - 1, Height: height}, "right code"},
			}
			commands := []protocol.Command{
				{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiSidebars, Sidebars: protocol.Sidebars{ActiveID: "panel", Items: providers}}},
				{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiFileTree, Tree: protocol.FileTree{Visible: true, Width: 30, Rows: []protocol.FileTreeRow{{ID: "file", Name: "tracked.ex"}}}}},
				{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiGitStatus, Git: protocol.GitStatus{PanelID: 9}}},
				{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiSplitSeparators, Splits: protocol.SplitSeparators{
					Verticals: []protocol.VerticalSeparator{{Col: tc.first, EndRow: height - 1}, {Col: tc.second, EndRow: height - 1}},
				}}},
			}
			for i, pane := range panes {
				id := uint16(i + 1)
				commands = append(commands,
					protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
						ID: id, GeometrySet: true, Geometry: protocol.PaneGeometry{ContentRect: pane.rect, TextRect: pane.rect},
						Rows: []protocol.WindowRow{{ID: uint64(id), ContentHash: 1, SourceLines: 1, Text: pane.text}},
					}},
					protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: id, PresentationID: uint64(id) + 100}},
				)
			}
			model = applyTo(t, model, frame(commands...)...)
			drainOutboundPackets(out)
			shown := model.View()
			lines := strings.Split(ansi.Strip(shown.Content), "\n")
			y := model.layout.grid.Y
			for _, want := range []struct {
				row, col uint16
				text     string
			}{
				{0, tc.left, "left code"},
				{0, tc.first, "│middle code"},
				{0, tc.second, "│right code"},
				{1, tc.first, "│"},
			} {
				line := lines[y+int(want.row)]
				if got := ansi.Cut(line, int(want.col), int(want.col)+displayWidth(want.text)); got != want.text {
					t.Fatalf("grid (%d,%d) paints %q, want %q in %q", want.row, want.col, got, want.text, line)
				}
			}

			pointer := func(msg tea.MouseMsg, want []byte) {
				t.Helper()
				updated, _ := updateFromPublishedView(model, shown, msg)
				model = updated.(Model)
				if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], want) {
					t.Fatalf("%T at %+v sent %x, want only %x", msg, msg.Mouse(), packets, want)
				}
			}
			mouse := tea.Mouse{X: int(tc.first), Y: y, Button: tea.MouseLeft}
			pointer(tea.MouseClickMsg(mouse), protocol.EncodeMouseEvent(0, int16(tc.first), 0, 0, protocol.MousePress, 1))
			mouse.Y++
			pointer(tea.MouseMotionMsg(mouse), protocol.EncodeMouseEvent(1, int16(tc.first), 0, 0, protocol.MouseDrag, 1))
			pointer(tea.MouseReleaseMsg(mouse), protocol.EncodeMouseEvent(1, int16(tc.first), 0, 0, protocol.MouseRelease, 1))
			mouse.X, mouse.Y = int(tc.second)+3, y // "g" in "right code"
			pointer(tea.MouseClickMsg(mouse), protocol.EncodeEditorTextEvent(3, 103, 0, 3, 2, 0, 0, protocol.MousePress, 1, 0, 0, 0, 0, protocol.NoTerminalCaretRow))
		})
	}
}

func TestSidebarKeepsResidentCursorInPaintedPane(t *testing.T) {
	model, window := residentSemanticFixture(t)
	window.Geometry.ContentRect.Width = 39
	window.Geometry.TextRect.Width = 39
	model.windows[window.ID] = window
	model.chrome[generated.OPGuiFileTree] = protocol.ChromePayload{Tree: protocol.FileTree{Visible: true, Width: 30}}
	updated, _ := model.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	model = updated.(Model)
	model.localPresentation.scrolls[window.ID] = presentationScroll{contentEpoch: 9, layoutGeneration: 1, rowOffset: 3}
	if cursor := model.View().Cursor; cursor == nil || cursor.X != 33 || cursor.Y != model.layout.grid.Y+1 {
		t.Fatalf("resident cursor should follow text to column 33 beside the File Tree: %+v", cursor)
	}
	model.residentSemantics[window.ID].cursor.Col = 9
	if cursor := model.View().Cursor; cursor != nil {
		t.Fatalf("resident cursor must not draw past the clipped pane: %+v", cursor)
	}
}
