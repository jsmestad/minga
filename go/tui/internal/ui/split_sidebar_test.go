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
		name, kind string
		cols, left uint16
	}{
		{name: "closed", cols: 80},
		{name: "file tree", kind: "file_tree", cols: 80, left: 30},
		{name: "git status", kind: "git_status", cols: 80, left: 21},
		{name: "extension", kind: "deployments", cols: 80, left: 21},
		{name: "narrow hides tree", kind: "file_tree", cols: 48},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out := make(chan []byte, 32)
			model := New(tc.cols, 24, out)
			var providers []protocol.Sidebar
			if tc.kind != "" {
				providers = []protocol.Sidebar{{ID: "panel", SemanticKind: tc.kind, DisplayName: "Panel", Visible: true, PreferredWidth: 30}}
			}
			height := uint16(model.layout.body.Height)
			gridCols := tc.cols - tc.left
			first := (gridCols - 1) / 2
			second := (first + gridCols) / 2
			panes := []struct {
				rect protocol.Rect
				text string
			}{
				{protocol.Rect{Width: first, Height: height}, "left code needs clipping to its pane"},
				{protocol.Rect{Col: first + 1, Width: second - first - 1, Height: height}, "middle code"},
				{protocol.Rect{Col: second + 1, Width: gridCols - second - 1, Height: height}, "right code"},
			}
			commands := []protocol.Command{
				{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiSidebars, Sidebars: protocol.Sidebars{ActiveID: "panel", Items: providers}}},
				{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiFileTree, Tree: protocol.FileTree{Visible: true, Width: 30, Rows: []protocol.FileTreeRow{{ID: "file", Name: "tracked.ex"}}}}},
				{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiGitStatus, Git: protocol.GitStatus{PanelID: 9}}},
				{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiSplitSeparators, Splits: protocol.SplitSeparators{
					Verticals: []protocol.VerticalSeparator{{Col: first, EndRow: height - 1}, {Col: second, EndRow: height - 1}},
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
				{0, tc.left + first, "│middle code"},
				{0, tc.left + second, "│right code"},
				{1, tc.left + first, "│"},
			} {
				line := lines[y+int(want.row)]
				if got := ansi.Cut(line, int(want.col), int(want.col)+displayWidth(want.text)); got != want.text {
					t.Fatalf("screen (%d,%d) paints %q, want %q in %q", y+int(want.row), want.col, got, want.text, line)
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
			mouse := tea.Mouse{X: int(tc.left + first), Y: y, Button: tea.MouseLeft}
			pointer(tea.MouseClickMsg(mouse), protocol.EncodeMouseEvent(0, int16(first), 0, 0, protocol.MousePress, 1))
			mouse.Y++
			pointer(tea.MouseMotionMsg(mouse), protocol.EncodeMouseEvent(1, int16(first), 0, 0, protocol.MouseDrag, 1))
			pointer(tea.MouseReleaseMsg(mouse), protocol.EncodeMouseEvent(1, int16(first), 0, 0, protocol.MouseRelease, 1))
			if tc.left > 0 {
				mouse.X, mouse.Y = int(tc.left+first), y
				pointer(tea.MouseClickMsg(mouse), protocol.EncodeMouseEvent(0, int16(first), 0, 0, protocol.MousePress, 1))
				mouse.X, mouse.Y = int(tc.left)-1, y+1
				pointer(tea.MouseMotionMsg(mouse), protocol.EncodeMouseEvent(1, 0, 0, 0, protocol.MouseDrag, 1))
				pointer(tea.MouseReleaseMsg(mouse), protocol.EncodeMouseEvent(1, 0, 0, 0, protocol.MouseRelease, 1))
			}
			mouse.X, mouse.Y = int(tc.left+second)+3, y // "g" in "right code"
			pointer(tea.MouseClickMsg(mouse), protocol.EncodeEditorTextEvent(3, 103, 0, 3, 2, 0, 0, protocol.MousePress, 1, 0, 0, 0, 0, protocol.NoTerminalCaretRow))
		})
	}
}

func TestSidebarKeepsResidentCursorInPaintedPane(t *testing.T) {
	model, window := residentSemanticFixture(t)
	// Simulate a stale second-pane width until the BEAM answers the sidebar resize.
	window.Geometry.ContentRect.Col, window.Geometry.ContentRect.Width = 41, 39
	window.Geometry.TextRect.Col, window.Geometry.TextRect.Width = 41, 39
	model.windows[window.ID] = window
	model.chrome[generated.OPGuiFileTree] = protocol.ChromePayload{Tree: protocol.FileTree{Visible: true, Width: 30}}
	updated, _ := model.Update(tea.WindowSizeMsg{Width: 80, Height: 24})
	model = updated.(Model)
	model.localPresentation.scrolls[window.ID] = presentationScroll{contentEpoch: 9, layoutGeneration: 1, rowOffset: 3}
	if cursor := model.View().Cursor; cursor == nil || cursor.X != 74 || cursor.Y != model.layout.grid.Y+1 {
		t.Fatalf("resident cursor should follow text to column 74 beside the File Tree: %+v", cursor)
	}
	model.residentSemantics[window.ID].cursor.Col = 9
	if cursor := model.View().Cursor; cursor != nil {
		t.Fatalf("resident cursor must not draw past the clipped pane: %+v", cursor)
	}
}

func TestSidebarClippedSplitMarginDoesNotTargetHiddenText(t *testing.T) {
	out := make(chan []byte, 32)
	model := New(80, 24, out)
	pane := func(id uint16, geometry protocol.PaneGeometry, text string) protocol.Command {
		return protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
			ID: id, GeometrySet: true, Geometry: geometry,
			Rows: []protocol.WindowRow{{ID: uint64(id), ContentHash: 1, SourceLines: 1, Text: text}},
		}}
	}
	left := protocol.Rect{Width: 46, Height: 10}
	right := protocol.Rect{Col: 47, Width: 33, Height: 10}
	text := protocol.Rect{Col: 49, Width: 30, Height: 10}
	model = applyTo(t, model, frame(
		pane(1, protocol.PaneGeometry{ContentRect: left, TextRect: left}, "left pane"),
		pane(2, protocol.PaneGeometry{ContentRect: right, TextRect: text}, "hidden text"),
		protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 102}},
		protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiGutter, WindowGutter: protocol.Gutter{WindowID: 2, LineNumberWidth: 2}}},
		protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiSplitSeparators, Splits: protocol.SplitSeparators{
			Verticals: []protocol.VerticalSeparator{{Col: 46, EndRow: 9}},
		}}},
	)...)
	if !strings.Contains(ansi.Strip(model.View().Content), "hidden text") {
		t.Fatal("right pane text should be visible before opening the sidebar")
	}

	// Open the tree without a replacement layout. The right pane is clipped to
	// its two gutter cells and one trailing margin at the old text column.
	model = applyTo(t, model,
		protocol.Command{Kind: protocol.CommandBeginFrame, FrameSeq: 2, BaseFrameSeq: 1},
		protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiFileTree, Tree: protocol.FileTree{Visible: true, Width: 30},
		}},
		protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 103}},
		protocol.Command{Kind: protocol.CommandCommitFrame, FrameSeq: 2},
	)
	drainOutboundPackets(out)
	shown := model.View()
	if strings.Contains(ansi.Strip(shown.Content), "hidden text") {
		t.Fatal("clipped pane should not paint its text")
	}
	point := tea.Mouse{X: 79, Y: model.layout.grid.Y}
	model = updateSidebarPointer(model, shown, tea.MouseMotionMsg(point))
	assertSidebarPointerPackets(t, out)
	point.Button = tea.MouseLeft
	model = updateSidebarPointer(model, shown, tea.MouseClickMsg(point))
	assertSidebarPointerPackets(t, out)

	divider := tea.Mouse{X: 76, Y: point.Y, Button: tea.MouseLeft}
	model = updateSidebarPointer(model, shown, tea.MouseClickMsg(divider))
	assertSidebarPointerPackets(t, out, protocol.EncodeMouseEvent(0, 46, 0, 0, protocol.MousePress, 1))
	model = updateSidebarPointer(model, shown, tea.MouseMotionMsg(point))
	assertSidebarPointerPackets(t, out, protocol.EncodeMouseEvent(0, 49, 0, 0, protocol.MouseDrag, 1))
	_ = updateSidebarPointer(model, shown, tea.MouseReleaseMsg(point))
	assertSidebarPointerPackets(t, out, protocol.EncodeMouseEvent(0, 49, 0, 0, protocol.MouseRelease, 1))
}
