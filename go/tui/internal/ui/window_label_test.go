package ui

import (
	"bytes"
	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"encoding/binary"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"strings"
	"testing"
)

const rightLabelGeneration = 0x0102030405060708

func splitLabelWindow(id, col, width, lineNumberWidth uint16, qualifier, text string, rowID, generation uint64, flags byte) protocol.Command {
	window := textMouseWindow(id, int(col), text, rowID)
	window.Geometry.WindowID = id
	window.Geometry.TotalRect = protocol.Rect{Col: col, Width: width, Height: 22}
	window.Geometry.ContentRect = protocol.Rect{Row: 1, Col: col, Width: width, Height: 21}
	window.Geometry.TextRect = window.Geometry.ContentRect
	if lineNumberWidth > 0 {
		const signWidth = 2
		gutterWidth := lineNumberWidth + signWidth
		window.Geometry.LineNumberWidth, window.Geometry.SignColWidth = lineNumberWidth, signWidth
		window.Geometry.GutterRect = protocol.Rect{Row: 1, Col: col, Width: gutterWidth, Height: 21}
		window.Geometry.TextRect.Col += gutterWidth
		window.Geometry.TextRect.Width -= gutterWidth
	}
	window.Geometry.ViewportRows = 21
	window.Geometry.ViewportCols = window.Geometry.TextRect.Width
	window.Geometry.HitRegions = []protocol.HitRegion{{Kind: protocol.HitRegionWindowLabel, ID: id, Rect: protocol.Rect{Col: col, Width: width, Height: 1}}}
	window.FileIdentity = generated.PaneFileIdentity{
		Flags:     protocol.FileIdentityLabelVisible | flags,
		Basename:  "config.exs",
		Directory: "services/a-very-long-common-workspace-directory/" + qualifier,
		Qualifier: qualifier,
	}
	window.FileIdentitySet = true
	window.AccessibilityGeneration, window.AccessibilitySet = generation, true
	return protocol.Command{Kind: protocol.CommandWindowContent, Window: window}
}

func splitLabelGutter(window protocol.WindowContent) protocol.Command {
	rect := window.Geometry.ContentRect
	return protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiGutter,
		WindowGutter: protocol.Gutter{
			WindowID: window.ID, ContentRow: rect.Row, ContentCol: rect.Col, ContentWidth: rect.Width, ContentHeight: rect.Height,
			LineNumberWidth: byte(window.Geometry.LineNumberWidth), SignColWidth: byte(window.Geometry.SignColWidth),
		},
	}}
}

func verticalFileLabels(t *testing.T, out chan []byte) Model {
	t.Helper()
	left := splitLabelWindow(1, 0, 39, 3, "api/config", "first left row", 1001, 10, protocol.FileIdentityFocused|protocol.FileIdentityModified)
	right := splitLabelWindow(2, 40, 40, 4, "web/config", "first right row", 1002, rightLabelGeneration, 0)
	model := applyTo(t, New(80, 24, out), beginFrame(1, 0), testThemeCommand(),
		left, right, splitLabelGutter(left.Window), splitLabelGutter(right.Window),
		protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 2002}},
		protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode: generated.OPGuiSplitSeparators,
			Splits: protocol.SplitSeparators{Verticals: []protocol.VerticalSeparator{{Col: 39, StartRow: 0, EndRow: 21}}},
		}},
		commitFrame(1))
	if model.lastCommittedSeq != 1 {
		t.Fatalf("split fixture failed to commit: protocol error %q, rejection %+v", model.protocolError, model.lastTerminalRejection)
	}
	return model
}

func TestWindowFileLabelsKeepDuplicateNamesDistinctAt80Columns(t *testing.T) {
	model := verticalFileLabels(t, nil)
	view := model.View()
	lines := strings.Split(ansi.Strip(view.Content), "\n")
	row := model.layout.grid.Y
	if row != 0 || model.layout.grid.Height != 24 || len(lines) != 24 {
		t.Fatalf("split label must not resize the grid: layout=%+v, %d screen rows", model.layout, len(lines))
	}
	left, right := "config.exs  api/config ●", "config.exs  web/config"
	if !strings.Contains(lines[row], left) || !strings.Contains(lines[row], right) || strings.Contains(lines[row], "workspace-directory") {
		t.Fatalf("label row must keep both basenames, qualifiers and the unsaved dot: %q", lines[row])
	}
	if got := visibleIndex(lines[row], "│"); got != 39 {
		t.Fatalf("split divider moved to column %d: %q", got, lines[row])
	}
	if !strings.Contains(lines[row+1], "first left row") || !strings.Contains(lines[row+1], "first right row") {
		t.Fatalf("first text row did not follow the labels: %q", lines[row+1])
	}
	for _, want := range []struct {
		label string
		text  string
		col   int
	}{
		{left, "first left row", 5},
		{right, "first right row", 46},
	} {
		if labelCol, textCol := visibleIndex(lines[row], want.label), visibleIndex(lines[row+1], want.text); labelCol != want.col || textCol != want.col {
			t.Fatalf("%q must align at the pane's first text cell %d, got label=%d text=%d", want.label, want.col, labelCol, textCol)
		}
	}
	canvas := lipgloss.NewCanvas(80, 24).Compose(lipgloss.NewLayer(view.Content))
	primary, secondary, unfocused := canvas.CellAt(5, row), canvas.CellAt(17, row), canvas.CellAt(46, row)
	if primary == nil || secondary == nil || unfocused == nil || primary.Content != "c" || secondary.Content != "a" || unfocused.Content != "c" ||
		primary.Style.Fg == secondary.Style.Fg || secondary.Style.Fg != unfocused.Style.Fg {
		t.Fatalf("focused basename should use primary ink, directory and unfocused basename secondary: %v %v %v", primary, secondary, unfocused)
	}
}

func TestOutsideProjectWindowLabelUsesQualifierWithoutDirectory(t *testing.T) {
	model := New(80, 24, nil)
	identity := generated.PaneFileIdentity{Basename: "config.exs", Qualifier: "api/config"}
	if got := strings.TrimSpace(ansi.Strip(model.renderWindowLabel(identity, 39))); got != "config.exs  api/config" {
		t.Fatalf("outside-project collision must display its qualifier: %q", got)
	}
}

func TestReviewSourceLabelKeepsPositionAndLinksTheExactDirectory(t *testing.T) {
	model := New(80, 24, nil)
	identity := generated.PaneFileIdentity{Basename: "chrome_state.ex", Directory: "lib/minga_editor/session", Qualifier: "not the folder"}
	source := generated.PaneReviewSource{Ordinal: 1, Total: 2, Path: "/project/Ω  work/lib/minga_editor/session/chrome_state.ex"}
	full := model.renderReviewWindowLabel(identity, source, 80)
	if !strings.Contains(full, "file:///project/%CE%A9%20%20work/lib/minga_editor/session") ||
		ansi.Strip(full) != "chrome_state.ex  lib/minga_editor/session  change 1 of 2" {
		t.Fatalf("full label loses the exact linked directory or position: %q", full)
	}
	narrow := model.renderReviewWindowLabel(identity, source, 32)
	if strings.Contains(narrow, "file:") || ansi.Strip(narrow) != "chrome_state.ex  change 1 of 2" {
		t.Fatalf("compact label did not keep basename and position: %q", narrow)
	}
}

func TestReviewSourceClearsOnlyAtCommittedDelta(t *testing.T) {
	model := verticalFileLabels(t, nil)
	source := generated.PaneReviewSource{Ordinal: 2, Total: 7, Path: "/project/web/config/config.exs"}
	delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{ID: 2, ContentEpoch: 1}}
	delta.Window.ReviewSourceSet, delta.Window.ReviewSource = true, source
	model = applyTo(t, model, beginFrame(2, 1), delta, commitFrame(2))
	assertPosition := func(want bool) {
		t.Helper()
		if got := strings.Contains(renderedBody(model), "change 2 of 7"); got != want {
			t.Fatalf("source label visibility = %v, want %v", got, want)
		}
	}
	assertPosition(true)
	delta.Window.ReviewSourceSet = false
	model = applyTo(t, model, beginFrame(3, 2), delta, commitFrame(3))
	assertPosition(true)
	delta.Window.ReviewSourceSet = true
	delta.Window.ReviewSource = generated.PaneReviewSource{}
	model = applyTo(t, model, beginFrame(4, 3), delta)
	assertPosition(true)
	model = applyTo(t, model, commitFrame(4))
	assertPosition(false)
	if !strings.Contains(renderedBody(model), "config.exs  web/config") {
		t.Fatal("clearing a review removed the pane's normal file identity")
	}
}

func TestReviewFramesPinFooterWithoutCoveringSourceRows(t *testing.T) {
	review := splitLabelWindow(1, 0, 39, 0, "", "Unreviewed changes", 1001, 10, 0)
	source := splitLabelWindow(2, 40, 40, 0, "web/config", "first editable row", 1002, 11, 0)
	review.Window.ReviewFrame = generated.PaneReviewFrame{Flags: 3}
	source.Window.ReviewFrame = generated.PaneReviewFrame{Flags: 1}
	source.Window.ReviewSource = generated.PaneReviewSource{Path: "/prj/web/config/config.exs", Ordinal: 1, Total: 2}
	for _, window := range []*protocol.WindowContent{&review.Window, &source.Window} {
		rect := &window.Geometry.ContentRect
		rect.Col++
		rect.Width -= 2
		rect.Height--
		window.Geometry.TextRect = *rect
		window.Geometry.ViewportRows, window.Geometry.ViewportCols = rect.Height, rect.Width
	}
	nodes := append(reviewTestToolbar(), reviewNode("pending", "", 0, generated.TaskReviewNodeKindSection, 0, reviewField(generated.TaskReviewFieldRoleSection, "Unreviewed changes", 0)))
	model := applyTo(t, New(80, 24, nil), beginFrame(1, 0), testThemeCommand(), review, source, reviewTestChrome(1, 0, protocol.TaskReviewNoSelection, true, nodes...), commitFrame(1))
	lines := strings.Split(ansi.Strip(renderedBody(model)), "\n")
	if !strings.Contains(lines[0], "╭") || !strings.Contains(lines[0], "Review") ||
		!strings.Contains(lines[0], "config.exs  change 1 of 2") {
		t.Fatalf("top borders lost their committed labels: %q", lines[0])
	}
	if !strings.Contains(lines[1], "first editable row") || !strings.HasPrefix(lines[1], "│") ||
		!strings.Contains(lines[21], "y Keep q Close") || strings.Contains(lines[21], "first editable row") {
		t.Fatalf("review chrome covered source or lost the pinned footer:\n%s\n%s", lines[1], lines[21])
	}
	if strings.Contains(lines[21], "change 1 of 2") {
		t.Fatalf("source ordinal leaked into the footer: %q", lines[21])
	}
}

func TestWindowFileLabelClickUsesDisplayedGenerationAndLeavesTextRow(t *testing.T) {
	out := make(chan []byte, 64)
	model := verticalFileLabels(t, out)
	shown := model.View()
	x, y := 41, model.layout.grid.Y
	// Column 41 is in the label's gutter-width inset, before text begins at 46.
	if _, ok := model.editorTextTargetAt(x, y, 0); ok {
		t.Fatal("label row accepted a source target")
	}
	model = applyTo(t, model, beginFrame(2, 1), protocol.Command{
		Kind: protocol.CommandWindowDelta,
		Window: protocol.WindowContent{
			ID: 2, ContentEpoch: 1, AccessibilitySet: true, AccessibilityGeneration: rightLabelGeneration + 1,
		},
	}, protocol.Command{
		Kind:             protocol.CommandTextPresentation,
		TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 2002},
	}, commitFrame(2))
	fresh := model.View()
	if shown.Content == fresh.Content {
		t.Fatal("an accessibility-generation-only update did not publish a new view")
	}

	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: y})
	for _, test := range []struct {
		shown tea.View
		want  []byte
	}{
		{shown, []byte{0x07, 0x64, 0, 2, 1, 2, 3, 4, 5, 6, 7, 8}},
		{fresh, []byte{0x07, 0x64, 0, 2, 1, 2, 3, 4, 5, 6, 7, 9}},
	} {
		drainOutboundPackets(out)
		updated, _ := updateFromPublishedView(model, test.shown, click)
		model = updated.(Model)
		packets := drainOutboundPackets(out)
		if len(packets) != 1 || !bytes.Equal(packets[0], test.want) || model.textDrag != nil {
			t.Fatalf("label press sent %x with drag %v, want only %x", packets, model.textDrag, test.want)
		}
	}

	// A press with no displayed-view claim must not become a raw editor click.
	_, _ = model.Update(click)
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("unpublished label sent %x", packets)
	}

	divider := tea.Mouse{Button: tea.MouseLeft, X: 39, Y: y}
	updated, _ := updateFromPublishedView(model, fresh, tea.MouseClickMsg(divider))
	model = updated.(Model)
	updateFromPublishedView(model, fresh, tea.MouseMotionMsg(divider))
	packets := drainOutboundPackets(out)
	if len(packets) != 2 || !bytes.Equal(packets[0], protocol.EncodeMouseEvent(0, 39, 0, 0, protocol.MousePress, 1)) ||
		!bytes.Equal(packets[1], protocol.EncodeMouseEvent(0, 39, 0, 0, protocol.MouseDrag, 1)) {
		t.Fatalf("divider press and drag must retain raw grid coordinates, got %x", packets)
	}

	click.Y++
	click.X = 47
	updated, _ = updateFromPublishedView(model, fresh, click)
	want := protocol.EncodeEditorTextEvent(2, 2002, 0, 1002, 1, 0, 0, protocol.MousePress, 1, 0, 0, 0, 0, protocol.NoTerminalCaretRow)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], want) || updated.(Model).textDrag == nil {
		t.Fatalf("first text row sent %x, want only %x and a captured drag", packets, want)
	}
}

func TestDividerDragKeepsScreenCoordinatesAfterHorizontalWheelPan(t *testing.T) {
	out := make(chan []byte, 16)
	model := verticalFileLabels(t, out)
	right := model.windows[2]
	right.ScrollSet = true
	right.Scroll = protocol.ScrollPresentation{
		WindowID: 2, ContentEpoch: 1, LayoutGeneration: 1,
		CanPanHorizontally: true, HorizontalPanLimit: 8,
	}
	model.windows[2] = right
	shown := model.View()
	drainOutboundPackets(out)

	wheel := tea.MouseWheelMsg(tea.Mouse{
		Button: tea.MouseWheelDown, Mod: tea.ModShift,
		X: 50, Y: model.layout.body.Y + 1,
	})
	updated, _ := model.Update(wheel)
	model = updated.(Model)
	if packets := drainOutboundPackets(out); len(packets) != 1 ||
		!bytes.Equal(packets[0], protocol.EncodeHorizontalPan(2, 1, 1)) {
		t.Fatalf("horizontal wheel did not pan the displayed right pane: %x", packets)
	}
	if scroll := model.localPresentation.scrolls[2]; scroll.colOffset != 1 {
		t.Fatalf("horizontal wheel offset = %d, want 1", scroll.colOffset)
	}

	shown = model.View()
	_, row := model.layout.grid.Translate(39, model.layout.body.Y+1)
	divider := tea.Mouse{Button: tea.MouseLeft, X: 39, Y: model.layout.body.Y + 1}
	updated, _ = updateFromPublishedView(model, shown, tea.MouseClickMsg(divider))
	model = updated.(Model)
	updated, _ = updateFromPublishedView(model, shown, tea.MouseMotionMsg(tea.Mouse{
		Button: tea.MouseLeft, X: 50, Y: model.layout.body.Y + 1,
	}))
	model = updated.(Model)
	updated, _ = updateFromPublishedView(model, shown, tea.MouseReleaseMsg(tea.Mouse{
		Button: tea.MouseLeft, X: 50, Y: model.layout.body.Y + 1,
	}))
	model = updated.(Model)
	wantPress := protocol.EncodeMouseEvent(int16(row), 39, 0, 0, protocol.MousePress, 1)
	wantDrag := protocol.EncodeMouseEvent(int16(row), 50, 0, 0, protocol.MouseDrag, 1)
	wantRelease := protocol.EncodeMouseEvent(int16(row), 50, 0, 0, protocol.MouseRelease, 1)
	if packets := drainOutboundPackets(out); len(packets) != 3 ||
		!bytes.Equal(packets[0], wantPress) || !bytes.Equal(packets[1], wantDrag) ||
		!bytes.Equal(packets[2], wantRelease) {
		t.Fatalf("divider drag crossed a horizontally panned pane with translated coordinates: %x, want %x", packets, [][]byte{wantPress, wantDrag, wantRelease})
	}
}

func TestCapturedDividerReleaseSurvivesCommittedMenu(t *testing.T) {
	out := make(chan []byte, 16)
	model := verticalFileLabels(t, out)
	shown := model.View()
	drainOutboundPackets(out)
	row := model.layout.body.Y + 1
	divider := tea.Mouse{Button: tea.MouseLeft, X: 39, Y: row}
	updated, _ := updateFromPublishedView(model, shown, tea.MouseClickMsg(divider))
	model = updated.(Model)
	if !model.rawMouseDrag {
		t.Fatal("divider press did not capture the raw pointer")
	}
	drainOutboundPackets(out)

	model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{
		Opcode:  generated.OPGuiActMenu,
		ActMenu: reviewActMenuFixture(),
	}
	menu := model.View()
	drainOutboundPackets(out)
	updated, _ = updateFromPublishedView(model, menu, tea.MouseReleaseMsg(tea.Mouse{
		Button: tea.MouseLeft, X: 50, Y: row,
	}))
	model = updated.(Model)
	want := protocol.EncodeMouseEvent(1, 50, 0, 0, protocol.MouseRelease, 1)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], want) {
		t.Fatalf("menu swallowed captured divider release: %x, want %x", packets, want)
	}
	if model.rawMouseDrag {
		t.Fatal("captured divider release left frontend ownership active")
	}
}

func TestOrdinaryRawDragStillUsesPresentationCoordinates(t *testing.T) {
	model := verticalFileLabels(t, nil)
	right := model.windows[2]
	right.ScrollSet = true
	right.Scroll = protocol.ScrollPresentation{
		WindowID: 2, ContentEpoch: 1, LayoutGeneration: 1,
		CanPanHorizontally: true, HorizontalPanLimit: 8,
	}
	model.windows[2] = right
	scroll := capturePresentationScroll(right, 0)
	scroll.colOffset = 1
	model.localPresentation.scrolls[2] = scroll
	packet, ok := model.mousePacket(tea.MouseMotionMsg(tea.Mouse{
		Button: tea.MouseLeft, X: 50, Y: model.layout.body.Y + 1,
	}))
	if !ok {
		t.Fatal("ordinary raw drag was not routed")
	}
	if got := binary.BigEndian.Uint16(packet[3:5]); got != 51 {
		t.Fatalf("ordinary raw drag lost presentation normalization: got col %d, want 51", got)
	}
}

func TestWindowFileIdentityRetainsOnDeltaOmissionAndClearsOnReplacement(t *testing.T) {
	model := verticalFileLabels(t, nil)
	initial := model.windows[2].FileIdentity
	check := func(want generated.PaneFileIdentity, labelVisible bool) {
		t.Helper()
		if got := model.windows[2].FileIdentity; got != want {
			t.Fatalf("committed file identity = %+v, want %+v", got, want)
		}
		if visible := strings.Contains(renderedBody(model), "config.exs  web/config"); visible != labelVisible {
			t.Fatalf("window label visibility = %v, want %v", visible, labelVisible)
		}
	}
	delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{ID: 2, ContentEpoch: 1}}
	model = applyTo(t, model, beginFrame(2, 1), delta, commitFrame(2))
	check(initial, true)
	delta.Window.FileIdentitySet = true
	model = applyTo(t, model, beginFrame(3, 2), delta)
	check(initial, true)
	model = applyTo(t, model, commitFrame(3))
	check(generated.PaneFileIdentity{}, false)

	// A single-pane frame retains file identity but has no label reservation.
	full := splitLabelWindow(2, 0, 80, 0, "web/config", "now one pane", 1003, rightLabelGeneration, protocol.FileIdentityFocused)
	full.Window.FileIdentity.Flags &^= protocol.FileIdentityLabelVisible
	full.Window.Geometry.HitRegions = nil
	full.Window.Geometry.ContentRect = full.Window.Geometry.TotalRect
	full.Window.Geometry.TextRect = full.Window.Geometry.ContentRect
	model = applyTo(t, model, beginFrame(4, 0), testThemeCommand(), full, commitFrame(4))
	check(full.Window.FileIdentity, false)
	if line := strings.Split(renderedBody(model), "\n")[model.layout.grid.Y]; !strings.Contains(line, "now one pane") {
		t.Fatalf("single-pane first text row must move back to the top: %q", line)
	}
	full.Window.FileIdentity, full.Window.FileIdentitySet = generated.PaneFileIdentity{}, false
	model = applyTo(t, model, beginFrame(5, 4), full, commitFrame(5))
	check(generated.PaneFileIdentity{}, false)
}

func TestModelineKeepsQualifiedFileAndCommandWithoutTerminalTitle(t *testing.T) {
	status := boardModeline()
	status.Left[2].Text = "config.exs  api/config ●"
	model := applyTo(t, New(48, 24, nil), beginFrame(1, 0), testThemeCommand(), protocol.Command{
		Kind:   protocol.CommandChrome,
		Chrome: protocol.ChromePayload{Opcode: generated.OPGuiStatusBar, Status: status},
	}, commitFrame(1))
	view := model.View()
	if view.WindowTitle != "" {
		t.Fatal("fixture must not rely on a terminal title")
	}
	x, y := actMenuCell(t, view, status.Left[2].Text)
	if y != model.layout.footer.Y {
		t.Fatalf("qualified identity should be visible in the modeline, not at row %d", y)
	}
	packet, ok := model.semanticMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x + 1, Y: y}))
	if !ok || !bytes.Equal(packet, protocol.EncodeGUIExecuteCommand("buffer_list")) {
		t.Fatalf("filename slot lost its file command: %x", packet)
	}
}

func TestSidebarGridPlacesLabelsDividersAndFirstScrolledTextRow(t *testing.T) {
	const width = 120
	tree := protocol.ChromePayload{Tree: protocol.FileTree{Visible: true, Width: 24}}
	for _, tc := range []struct {
		name   string
		left   int
		chrome map[byte]protocol.ChromePayload
	}{
		{"file tree", 24, map[byte]protocol.ChromePayload{generated.OPGuiFileTree: tree}},
		{"Git sidebar", 25, gitSidebarChrome(protocol.GitStatus{PanelID: 23, Branch: "topic"})},
	} {
		t.Run(tc.name, func(t *testing.T) {
			out := make(chan []byte, 32)
			model := New(width, 24, out)
			open := []protocol.Command{beginFrame(1, 0), testThemeCommand()}
			for opcode, payload := range tc.chrome {
				payload.Opcode = opcode
				open = append(open, protocol.Command{Kind: protocol.CommandChrome, Chrome: payload})
			}
			model = applyTo(t, model, append(open, commitFrame(1))...)
			cols := uint16(width - tc.left)
			wantResize := protocol.EncodeResize(cols, 24)
			var resize []byte
			for _, packet := range drainOutboundPackets(out) {
				if packet[0] == generated.OPResize {
					resize = packet
				}
			}
			if !bytes.Equal(resize, wantResize) || model.layout.grid.X != tc.left {
				t.Fatalf("sidebar opened without fitting the grid once: origin=%d resize=%x, want %x", model.layout.grid.X, resize, wantResize)
			}

			divider := (cols - 1) / 2
			rightCol := divider + 1
			left := splitLabelWindow(1, 0, divider, 3, "api/config", "first left row", 1001, 10, protocol.FileIdentityFocused)
			right := splitLabelWindow(2, rightCol, cols-rightCol, 4, "web/config", "Xfirst right row", 1002, rightLabelGeneration, 0)
			right.Window.Rows[0].BufferLine = 1
			right.Window.Geometry.ViewportTop, right.Window.Geometry.TotalLines = 1, 2
			right.Window.Rows = append([]protocol.WindowRow{{ID: 1000, Text: "hidden overscan row"}}, right.Window.Rows...)
			right.Window.ScrollLeft, right.Window.ScrollLeftSet, right.Window.ScrollSet = 1, true, true
			right.Window.Scroll = protocol.ScrollPresentation{
				WindowID: 2, ContentEpoch: 1, AnchorTop: 1, AnchorLeft: 1, LayoutGeneration: 1,
				VisibleStartLine: 1, VisibleEndLine: 2, OverscanEndLine: 2,
			}
			model = applyTo(t, model, beginFrame(2, 1), left, right, splitLabelGutter(left.Window), splitLabelGutter(right.Window),
				protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 2002}},
				protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
					Opcode: generated.OPGuiSplitSeparators,
					Splits: protocol.SplitSeparators{Verticals: []protocol.VerticalSeparator{{Col: divider, EndRow: 21}}},
				}}, commitFrame(2))
			view := model.View()
			y := model.layout.grid.Y
			lines := strings.Split(ansi.Strip(view.Content), "\n")
			leftText, rightText := tc.left+5, tc.left+int(rightCol)+6
			if visibleIndex(lines[y], "config.exs  api/config") != leftText ||
				visibleIndex(lines[y], "config.exs  web/config") != rightText ||
				visibleIndex(lines[y+1], "first right row") != rightText || strings.Contains(lines[y+1], "hidden overscan row") {
				t.Fatalf("labels and the scrolled row must share the fitted grid:\n%s\n%s", lines[y], lines[y+1])
			}
			dividerX := tc.left + int(divider)
			cells := []rune(lines[y])
			if len(cells) <= dividerX || cells[tc.left-1] != '│' || cells[dividerX] != '│' {
				t.Fatalf("sidebar and split dividers must paint at %d and %d: %q", tc.left-1, dividerX, lines[y])
			}
			for _, click := range []struct {
				x, y int
				want []byte
			}{
				{tc.left, y, protocol.EncodeGUIFocusWindow(1, 10)},
				{tc.left + int(rightCol), y, protocol.EncodeGUIFocusWindow(2, rightLabelGeneration)},
				{dividerX, y, protocol.EncodeMouseEvent(0, int16(divider), 0, 0, protocol.MousePress, 1)},
				{rightText, y + 1, protocol.EncodeEditorTextEvent(2, 2002, 1, 1002, 1, 0, 0, protocol.MousePress, 1, 0, 0, 0, 0, protocol.NoTerminalCaretRow)},
			} {
				drainOutboundPackets(out)
				updated, _ := updateFromPublishedView(model, view, tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: click.x, Y: click.y}))
				model = updated.(Model)
				if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], click.want) {
					t.Fatalf("screen (%d,%d) sent %x, want only %x", click.x, click.y, packets, click.want)
				}
			}
		})
	}
}

func TestWindowLabelFocusBeatsDiagnosticsDismissalButNotOverlay(t *testing.T) {
	out := make(chan []byte, 32)
	model := verticalFileLabels(t, out)
	drawer := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode:            generated.OPGuiDiagnosticsDrawer,
		DiagnosticsDrawer: generated.GuiDiagnosticsDrawerFields{Offer: 32, Focused: 1, ReplaceRows: 1, Title: "Diagnostics"},
	}}
	placement := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiSurfaceLayout,
		Placements: []generated.SurfacePlacement{{
			SurfaceID: surfaceIDDiagnostics, Rect: generated.Rect{Row: 12, Width: 80, Height: 9}, Z: 175,
		}},
	}}
	model = applyTo(t, model, beginFrame(2, 1), drawer, placement, commitFrame(2))
	view := model.View()
	if !strings.Contains(ansi.Strip(view.Content), "Diagnostics") || !strings.Contains(ansi.Strip(view.Content), "config.exs  web/config") {
		t.Fatal("the drawer and split labels must both be displayed")
	}
	drainOutboundPackets(out)
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: 42, Y: model.layout.grid.Y})
	updated, _ := updateFromPublishedView(model, view, click)
	model = updated.(Model)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIFocusWindow(2, rightLabelGeneration)) {
		t.Fatalf("uncovered label sent %x instead of focus_window alone", packets)
	}

	placement.Chrome.Placements = append(placement.Chrome.Placements, generated.SurfacePlacement{
		SurfaceID: surfaceIDHoverPopup, Rect: generated.Rect{Col: 40, Width: 20, Height: 1}, Z: 290,
	})
	hover := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiHoverPopup,
		Hover: protocol.HoverPopup{Visible: true, Focused: true, Lines: []protocol.RichLine{{
			Segments: []protocol.RichSegment{{LinkID: 2, Text: "Overlay link"}},
		}}},
	}}
	action := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiHoverAction, HoverAction: protocol.HoverAction{Offer: 51},
	}}
	model = applyTo(t, model, beginFrame(3, 2), hover, action, placement, commitFrame(3))
	view = model.View()
	if !strings.Contains(ansi.Strip(view.Content), "Overlay link") {
		t.Fatal("the overlay must be painted over the inactive pane's label")
	}
	drainOutboundPackets(out)
	updateFromPublishedView(model, view, click)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeGUIHoverOpenAction(51, 2)) {
		t.Fatalf("covered label sent %x instead of the hover link action alone", packets)
	}
}
