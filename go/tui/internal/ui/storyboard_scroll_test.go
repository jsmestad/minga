package ui

// Scrolling the storyboard's realistic file in the TUI (test/fixtures/storyboard/project).
//
// The BEAM commits the scroll position; the TUI moves a local presentation offset for each wheel tick, sends one
// scroll_batch intent, and keeps its view when the BEAM's echo of that intent arrives. These tests drive the
// production Model.Update with wheel messages over a resident store built from the real file, and check the view the
// TUI paints. test/storyboard/scroll_test.exs checks the BEAM half of the same contracts.

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const (
	storyWindowID = 1
	storyEpoch    = 4
	storyRows     = 35
	storyCols     = 100
	// The start file opens with line 264 at the top (test/support/storyboard/session.ex).
	storyStartTop = 264
	storyHalfPage = storyRows / 2
)

// storyFileLines reads the realistic start file the storyboard scenarios open.
func storyFileLines(t *testing.T) []string {
	t.Helper()
	path := filepath.Join("..", "..", "..", "..", "test", "fixtures", "storyboard", "project", "lib", "ledger", "search", "project_search.ex")
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return strings.Split(string(raw), "\n")
}

// storyWindow is the BEAM's resident store for the file: one row per line, or, wrapped, one row per wrapCols-wide
// fragment, anchored at a line and a fragment of it.
func storyWindow(lines []string, wrapCols int, anchorTop uint32, anchorOffset uint16, scrollSeq uint32) protocol.WindowContent {
	window := protocol.WindowContent{
		ID: storyWindowID, ContentEpoch: storyEpoch, GeometrySet: true, ScrollSet: true,
		Geometry: protocol.PaneGeometry{
			WindowID: storyWindowID, ContentRect: protocol.Rect{Width: storyCols, Height: storyRows},
			ViewportRows: storyRows, ViewportCols: storyCols, TotalLines: uint32(len(lines)),
			ViewportTop: anchorTop, VisualRowOffset: uint32(anchorOffset),
		},
		Scroll: protocol.ScrollPresentation{
			WindowID: storyWindowID, ContentEpoch: storyEpoch, LayoutGeneration: 1, ScrollSeq: scrollSeq,
			AnchorTop: anchorTop, AnchorVisualRowOffset: anchorOffset, VisibleStartLine: anchorTop,
			VisibleEndLine: uint32(len(lines)), OverscanEndLine: uint32(len(lines)),
		},
	}
	if wrapCols > 0 {
		window.WrappedResidentRows, window.Scroll.Wrapped = true, true
	} else {
		window.ResidentRows = true
	}
	for line, text := range lines {
		for ordinal, fragment := range storyFragments(text, wrapCols) {
			kind, sourceLines := protocol.WindowRowNormal, uint32(1)
			if ordinal > 0 {
				kind, sourceLines = protocol.WindowRowWrapContinuation, 0
			}
			rank := len(window.Rows)
			window.Rows = append(window.Rows, protocol.WindowRow{
				Kind: kind, SourceLines: sourceLines, ID: uint64(rank + 1), ContentHash: uint32(rank + 101),
				BufferLine: uint32(line), Text: fragment,
			})
		}
	}
	window.Geometry.TotalVisualRows = uint32(len(window.Rows))
	return window
}

// storyFragments splits a line into the fragments a wrapped store holds; an empty line is one empty fragment.
func storyFragments(text string, wrapCols int) []string {
	runes := []rune(text)
	if wrapCols <= 0 || len(runes) <= wrapCols {
		return []string{text}
	}
	var fragments []string
	for start := 0; start < len(runes); start += wrapCols {
		fragments = append(fragments, string(runes[start:min(start+wrapCols, len(runes))]))
	}
	return fragments
}

// storyModel commits the store as a keyframe in a TUI tall enough to show the whole 35-row window. A wrapped store
// comes with its resident semantics, as the BEAM sends it.
func storyModel(t *testing.T, window protocol.WindowContent, out chan []byte) Model {
	t.Helper()
	commands := []protocol.Command{beginFrame(1, 0), testThemeCommand(), {Kind: protocol.CommandWindowContent, Window: window}}
	if window.WrappedResidentRows {
		commands = append(commands, wrappedTestSemantics(window))
	}
	model := applyTo(t, New(storyCols, storyRows+4, out), append(commands, commitFrame(1))...)
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("the realistic store was not applied: %v", model.lastFrameOutcome)
	}
	drainOutboundPackets(out)
	return model
}

// storyCommit applies the BEAM's next frame for the window: the same rows, the viewport the BEAM committed.
func storyCommit(t *testing.T, model Model, seq uint32, window protocol.WindowContent) Model {
	t.Helper()
	delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: storyWindowID, ContentEpoch: storyEpoch, GeometrySet: true, Geometry: window.Geometry,
		ScrollSet: true, Scroll: window.Scroll,
	}}
	model = applyTo(t, model, beginFrame(seq, seq-1), delta, commitFrame(seq))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("frame %d was not applied: %v", seq, model.lastFrameOutcome)
	}
	return model
}

// storyWheel turns the wheel over the window, one tick per line, and returns the intents the TUI sent.
func storyWheel(t *testing.T, model Model, out chan []byte, ticks int) (Model, [][]byte) {
	t.Helper()
	button := tea.MouseWheelDown
	if ticks < 0 {
		button = tea.MouseWheelUp
	}
	var sent [][]byte
	for range max(ticks, -ticks) {
		updated, _ := model.Update(tea.MouseWheelMsg(tea.Mouse{Button: button, X: 10, Y: model.layout.body.Y + 3}))
		model = updated.(Model)
		sent = append(sent, drainOutboundPackets(out)...)
	}
	return model, sent
}

func storyTop(model Model) int {
	return model.presentationSourceStart(model.frames.Windows[storyWindowID], storyRows)
}

// storyPainted is the text of each row the TUI paints for the window, without padding or the scrollbar thumb the
// TUI shows while the wheel turns.
func storyPainted(model Model) []string {
	painted := stripRenderedLines(model.renderWindowRows(model.frames.Windows[storyWindowID]))
	for i, row := range painted {
		painted[i] = strings.TrimSpace(strings.TrimSuffix(strings.TrimRight(row, " "), "▐"))
	}
	return painted
}

// assertStoryRows checks that the TUI paints the store's rows from rank top down: the file's own text, not blank or
// stale rows.
func assertStoryRows(t *testing.T, model Model, window protocol.WindowContent, top int) {
	t.Helper()
	painted := storyPainted(model)
	if len(painted) != storyRows {
		t.Fatalf("painted %d rows, want %d", len(painted), storyRows)
	}
	for i, row := range painted {
		want := strings.TrimSpace(window.Rows[top+i].Text)
		if len([]rune(want)) > 40 {
			want = string([]rune(want)[:40])
		}
		if !strings.Contains(row, want) {
			t.Fatalf("row %d paints %q, want the text of rank %d (line %d): %q", i, row, top+i, window.Rows[top+i].BufferLine, want)
		}
	}
}

// Bug 1: the wheel must scroll the view the way the keyboard does. A key reaches the TUI as the BEAM's committed
// frame; a wheel tick moves the TUI's own offset and reports it.
func TestStoryboardWheelScrollsLikeTheKeyboard(t *testing.T) {
	lines := storyFileLines(t)
	out := make(chan []byte, 64)
	window := storyWindow(lines, 0, storyStartTop, 0, 5)

	byWheel, sent := storyWheel(t, storyModel(t, window, out), out, storyHalfPage)
	if len(sent) != storyHalfPage {
		t.Fatalf("the wheel sent %d intents for %d ticks", len(sent), storyHalfPage)
	}
	for _, packet := range sent {
		if !bytes.Equal(packet, protocol.EncodeScrollBatch(storyWindowID, 1, 0)) {
			t.Fatalf("a wheel tick sent %x, want a one-line scroll_batch", packet)
		}
	}

	// ⌃d: the BEAM moves the view half a window and says so with a new scroll sequence.
	byKeys := storyCommit(t, storyModel(t, window, out), 2, storyWindow(lines, 0, storyStartTop+storyHalfPage, 0, 6))

	if storyTop(byWheel) != storyStartTop+storyHalfPage || storyTop(byKeys) != storyTop(byWheel) {
		t.Fatalf("the wheel shows line %d and ⌃d line %d, want both at %d", storyTop(byWheel), storyTop(byKeys), storyStartTop+storyHalfPage)
	}
	got, want := storyPainted(byWheel), storyPainted(byKeys)
	for i := range want {
		if i >= len(got) || got[i] != want[i] {
			t.Fatalf("row %d: the wheel paints %q and ⌃d paints %q", i, got[min(i, len(got)-1)], want[i])
		}
	}
}

// Bug 2: at every step of a scroll the TUI paints the file's lines at the new position.
func TestStoryboardLongWheelScrollPaintsTheFile(t *testing.T) {
	lines := storyFileLines(t)
	out := make(chan []byte, 512)
	window := storyWindow(lines, 0, storyStartTop, 0, 5)
	model := storyModel(t, window, out)

	for step := range 12 {
		model, _ = storyWheel(t, model, out, 3)
		top := min(storyStartTop+3*(step+1), len(lines)-storyRows)
		if storyTop(model) != top {
			t.Fatalf("step %d shows line %d, want %d", step, storyTop(model), top)
		}
		assertStoryRows(t, model, window, top)
	}

	// Back up past where the wheel started: the rows above were never painted in this session.
	model, _ = storyWheel(t, model, out, -200)
	top := storyStartTop + 36 - 200
	if storyTop(model) != top {
		t.Fatalf("scrolling back up shows line %d, want %d", storyTop(model), top)
	}
	assertStoryRows(t, model, window, top)
}

// Bug 3: the wheel moves the view and never the cursor. The BEAM's echo of the wheel, and frames that do not move
// the cursor, keep the scrolled view.
func TestStoryboardWheelViewSurvivesTheEcho(t *testing.T) {
	lines := storyFileLines(t)
	out := make(chan []byte, 256)
	window := storyWindow(lines, 0, storyStartTop, 0, 5)
	model, _ := storyWheel(t, storyModel(t, window, out), out, 100)
	scrolled := storyStartTop + 100
	if storyTop(model) != scrolled {
		t.Fatalf("the wheel shows line %d, want %d", storyTop(model), scrolled)
	}

	// The BEAM commits the reported position without a new scroll sequence: it is not a jump.
	model = storyCommit(t, model, 2, storyWindow(lines, 0, uint32(scrolled), 0, 5))
	if storyTop(model) != scrolled {
		t.Fatalf("the echo snapped the view from line %d to %d", scrolled, storyTop(model))
	}
	// A later frame that changes nothing about the scroll, such as a status update, keeps the view.
	model = storyCommit(t, model, 3, storyWindow(lines, 0, uint32(scrolled), 0, 5))
	if storyTop(model) != scrolled {
		t.Fatalf("an unrelated frame snapped the view from line %d to %d", scrolled, storyTop(model))
	}
	assertStoryRows(t, model, window, scrolled)
}

// Bugs 2 and 3, at the end of the file: like Neovim, Zed and VS Code, the BEAM lets a scroll go past the end until
// the last line of text is the top row. The file ends with a newline, and the empty line after it is not a line of
// text, so the view never shows only that empty line (#4687). A TUI that stops anywhere else disagrees with the BEAM's
// echo, which then moves the view the user is reading.
func TestStoryboardWheelStopsWhereTheBeamStops(t *testing.T) {
	lines := storyFileLines(t)
	if lines[len(lines)-1] != "" {
		t.Fatal("the story file should end with a newline")
	}
	out := make(chan []byte, 512)
	window := storyWindow(lines, 0, storyStartTop, 0, 5)
	model, _ := storyWheel(t, storyModel(t, window, out), out, 400)
	shown := storyTop(model)
	bottom := len(lines) - 2
	if shown != bottom {
		t.Errorf("a long wheel scroll shows line %d at the top; the BEAM's last top is line %d, the last line of text", shown, bottom)
	}
	if painted := storyPainted(model); len(painted) == 0 || !strings.Contains(painted[0], strings.TrimSpace(lines[bottom])) {
		t.Errorf("the top row paints %q, want the last line of text %q", painted, lines[bottom])
	}

	// The BEAM's echo: the same scroll sequence, the view at the bottom window.
	model = storyCommit(t, model, 2, storyWindow(lines, 0, uint32(bottom), 0, 5))
	if storyTop(model) != shown {
		t.Errorf("the BEAM's echo moved the view from line %d to %d without a key press", shown, storyTop(model))
	}
}

// Bug 4: with wrap on, both the wheel and G reach the last visual row of the file. Like Neovim, Zed and VS Code, and
// like an unwrapped pane, the wheel goes on past the end until the first row of the last line of text is the top row,
// so the whole line shows; G puts the last row on the bottom row.
func TestStoryboardWrappedBottomIsReachable(t *testing.T) {
	lines := storyFileLines(t)
	// Narrow fragments, so the last window of the file is mostly continuation rows.
	const wrapCols = 40
	out := make(chan []byte, 4096)
	window := storyWindow(lines, wrapCols, storyStartTop, 0, 5)
	total := len(window.Rows)
	if total <= len(lines)+storyRows {
		t.Fatalf("the wrapped store has %d rows for %d lines; it should wrap a lot", total, len(lines))
	}
	lastPage := total - storyRows
	lastTop := storyLastTextTop(lines, window)

	byWheel, _ := storyWheel(t, storyModel(t, window, out), out, 2000)
	if storyTop(byWheel) != lastTop {
		t.Fatalf("the wheel stopped at visual row %d; the last line of text starts at %d", storyTop(byWheel), lastTop)
	}

	// G: the BEAM commits the last line's group with the window ending on its last row.
	jump := storyWrappedAnchor(lines, wrapCols, window, lastPage, 6)
	byKeys := storyCommit(t, storyModel(t, window, out), 2, jump)
	if storyTop(byKeys) != lastPage {
		t.Fatalf("G shows visual row %d; the last window starts at %d", storyTop(byKeys), lastPage)
	}
	assertStoryRows(t, byKeys, window, lastPage)
}

// Bugs 2 and 3, wrapped and at the end of the file: the TUI stops a wheel scroll at the BEAM's last top, the first
// visual row of the last line of text, so the BEAM's echo never moves the view.
func TestStoryboardWrappedWheelStopsWhereTheBeamStops(t *testing.T) {
	lines := storyFileLines(t)
	const wrapCols = 40
	out := make(chan []byte, 4096)
	window := storyWindow(lines, wrapCols, storyStartTop, 0, 5)
	lastTop := storyLastTextTop(lines, window)

	model, _ := storyWheel(t, storyModel(t, window, out), out, 2000)
	shown := storyTop(model)
	if shown != lastTop {
		t.Fatalf("a long wheel scroll shows visual row %d at the top; the BEAM's last top is row %d", shown, lastTop)
	}
	if painted := storyPainted(model); len(painted) == 0 || !strings.Contains(painted[0], strings.TrimSpace(window.Rows[lastTop].Text)) {
		t.Fatalf("the top row paints %q, want the first row of the last line of text %q", painted, window.Rows[lastTop].Text)
	}

	// The BEAM's echo: the same scroll sequence, the view at the last line of text.
	model = storyCommit(t, model, 2, storyWrappedAnchor(lines, wrapCols, window, lastTop, 5))
	if storyTop(model) != shown {
		t.Errorf("the BEAM's echo moved the view from visual row %d to %d without a key press", shown, storyTop(model))
	}
}

// storyLastTextTop is the rank of the first row of the file's last line of text: the line before the empty line its
// final newline leaves.
func storyLastTextTop(lines []string, window protocol.WindowContent) int {
	for rank, row := range window.Rows {
		if int(row.BufferLine) == len(lines)-2 {
			return rank
		}
	}
	return len(window.Rows) - 1
}

// storyWrappedAnchor is the BEAM's wrapped store anchored at visual rank `rank`: its line and the row within it.
func storyWrappedAnchor(lines []string, wrapCols int, window protocol.WindowContent, rank int, scrollSeq uint32) protocol.WindowContent {
	groupStart := rank
	for groupStart > 0 && window.Rows[groupStart].Kind == protocol.WindowRowWrapContinuation {
		groupStart--
	}
	return storyWindow(lines, wrapCols, window.Rows[rank].BufferLine, uint16(rank-groupStart), scrollSeq)
}
