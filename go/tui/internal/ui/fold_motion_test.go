package ui

import (
	"bytes"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/frame/frametest"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/port"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// foldScene is an unwrapped resident window of plain lines with one fold, from line first to line last, that the
// BEAM closes and opens with one-row A2 frames. A closed header carries the capsule as the BEAM sends it.
type foldScene struct {
	lines, first, last, viewport int
	anchor                       uint32
}

func (s foldScene) shape(closed bool) []frametest.ShapeRow {
	shape := frametest.PlainShape(s.lines)
	if closed {
		shape = frametest.FoldShape(shape, s.first, s.last)
	}
	return shape
}

func (s foldScene) rows(closed bool) []protocol.WindowRow {
	rows := frametest.ShapeRows(1, s.shape(closed)...)
	if closed {
		rows[s.first] = capsuleHeader(rows[s.first])
	}
	return rows
}

// capsuleHeader appends the capsule to a window fold header the way the BEAM does; a window fold draws no count.
func capsuleHeader(row protocol.WindowRow) protocol.WindowRow {
	col := uint16(displayWidth(row.Text)) + 1
	row.Text += "  ⋯ "
	row.Spans = foldTail(col, "")
	row.ContentHash += 1_000_000
	return row
}

func (s foldScene) window(closed bool) protocol.WindowContent {
	shape := s.shape(closed)
	rows := s.rows(closed)
	window := foldWindow(shape, s.anchor)
	window.Rows = rows
	window.Geometry.ContentRect.Height, window.Geometry.TextRect.Height = uint16(s.viewport), uint16(s.viewport)
	window.Geometry.ViewportRows = uint16(s.viewport)
	window.HiddenRowsSet = len(window.HiddenRows) > 0
	return window
}

// toggle is the A2 frame that brings the fold to the closed or open state: the header row and the list.
func (s foldScene) toggle(closed bool) protocol.Command {
	window := s.window(closed)
	return protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: foldWindowID, ContentEpoch: foldEpoch, GeometrySet: true, Geometry: window.Geometry, ScrollSet: true, Scroll: window.Scroll,
		HiddenRows: window.HiddenRows, HiddenRowsSet: window.HiddenRowsSet,
		RowSplicesSet: true, BaseRowCount: uint32(s.lines), ResultRowCount: uint32(s.lines),
		RowSplices: []protocol.WindowRowSplice{{StartIndex: uint32(s.first), DeleteCount: 1, InsertRows: []protocol.WindowRow{window.Rows[s.first]}}},
	}}
}

func (s foldScene) model(t *testing.T, closed bool) Model {
	t.Helper()
	model := applyTo(t, animatedModel(40, uint16(s.viewport+8)), beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: s.window(closed)}, commitFrame(1))
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("keyframe was not applied: %v", model.lastFrameOutcome)
	}
	model.capabilities.Resolve(generated.TerminalFeatureTrueColor, true)
	return model
}

// commit applies one frame and returns the model and the command Update returned.
func commit(t *testing.T, model Model, seq uint32, commands ...protocol.Command) (Model, tea.Cmd) {
	t.Helper()
	frame := append([]protocol.Command{beginFrame(seq, seq-1)}, commands...)
	updated, cmd := model.Update(port.PacketMsg{Commands: append(frame, commitFrame(seq))})
	model = updated.(Model)
	if model.lastFrameOutcome != renderframe.Applied {
		t.Fatalf("frame %d was not applied: %v", seq, model.lastFrameOutcome)
	}
	return model, cmd
}

// tick delivers the running reveal's next frame tick on time: one frame time after the step the reveal shows.
func tick(model Model) (Model, tea.Cmd) {
	run := model.foldMotion.run
	at := run.started.Add(time.Duration(run.progress.steps) * motionFrame)
	model.now = func() time.Time { return at }
	updated, cmd := model.Update(motionTickMsg{generation: run.generation})
	return updated.(Model), cmd
}

// paintedGrid is the window's text, one line per row, without colour or trailing blanks.
func paintedGrid(model Model) []string {
	lines := stripRenderedLines(model.renderWindowRows(model.frames.Windows[foldWindowID]))
	for i, line := range lines {
		lines[i] = strings.TrimRight(line, " ▐")
	}
	return lines
}

// revealFrames toggles the scene's fold and returns every painted frame: the one the toggle commits, then one per tick
// until the reveal ends. Each tick must have been scheduled by the frame before it.
func revealFrames(t *testing.T, model Model, seq uint32, toggle protocol.Command) (Model, [][]string) {
	t.Helper()
	model, cmd := commit(t, model, seq, toggle)
	frames := [][]string{paintedGrid(model)}
	for model.foldMotion.animates(foldWindowID) {
		if cmd == nil {
			t.Fatalf("frame %d of a running reveal scheduled no tick", len(frames))
		}
		if len(frames) > int(motionLimit/motionFrame)+1 {
			t.Fatal("the reveal outlived its time limit")
		}
		model, cmd = tick(model)
		frames = append(frames, paintedGrid(model))
	}
	if cmd != nil {
		t.Fatal("a reveal that ended scheduled another tick")
	}
	return model, frames
}

// shownBeneath counts the rows painted between the header and the first row after the fold.
func shownBeneath(frame []string, header, after int) int {
	at := slices.IndexFunc(frame, func(line string) bool { return paintsRow(line, header) })
	for i := at + 1; i < len(frame); i++ {
		if paintsRow(frame[i], after) {
			return i - at - 1
		}
	}
	return len(frame) - at - 1
}

// paintsRow reports whether a painted line shows the scene row with an id.
func paintsRow(line string, id int) bool {
	fields := strings.Fields(line)
	return len(fields) >= 2 && fields[0] == "row" && fields[1] == fmt.Sprint(id)
}

func TestFoldRevealUnrollsAndRollsUpWholeRowsOnTheSpring(t *testing.T) {
	for _, tc := range []struct {
		name   string
		scene  foldScene
		frames int
	}{
		{"six rows", foldScene{lines: 40, first: 3, last: 9, viewport: 14}, 9},
		{"thirty rows", foldScene{lines: 80, first: 3, last: 33, viewport: 40}, 9},
	} {
		t.Run(tc.name, func(t *testing.T) {
			scene, hidden := tc.scene, tc.scene.last-tc.scene.first
			header, after := scene.first+1, scene.last+2
			closedGrid, openGrid := paintedGrid(scene.model(t, true)), paintedGrid(scene.model(t, false))

			model, opening := revealFrames(t, scene.model(t, true), 2, scene.toggle(false))
			model, closing := revealFrames(t, model, 3, scene.toggle(true))
			writeFoldStrip(t, tc.name, "open", opening)
			writeFoldStrip(t, tc.name, "close", closing)
			for _, run := range []struct {
				name        string
				frames      [][]string
				start, last []string
				from, to    int
			}{{"open", opening, closedGrid, openGrid, 0, hidden}, {"close", closing, openGrid, closedGrid, hidden, 0}} {
				if len(run.frames) != tc.frames {
					t.Errorf("%s took %d frames; want %d", run.name, len(run.frames), tc.frames)
				}
				if slices.Equal(stripCapsule(run.frames[0]), stripCapsule(run.start)) {
					t.Errorf("%s: the first frame is the screen before the toggle", run.name)
				}
				if got := run.frames[len(run.frames)-1]; !slices.Equal(got, run.last) {
					t.Errorf("%s: the last frame is\n%s\nwant the committed screen\n%s", run.name, strings.Join(got, "\n"), strings.Join(run.last, "\n"))
				}
				previous := run.from
				for i, frame := range run.frames {
					shown := shownBeneath(frame, header, after)
					if (run.to > run.from && shown < previous) || (run.to < run.from && shown > previous) {
						t.Errorf("%s frame %d shows %d rows after %d; want a monotonic reveal", run.name, i, shown, previous)
					}
					previous = shown
				}
				if previous != run.to {
					t.Errorf("%s ends showing %d rows; want %d", run.name, previous, run.to)
				}
			}
		})
	}
}

// stripCapsule drops the capsule, so a comparison sees only which rows show.
func stripCapsule(frame []string) []string {
	out := make([]string, len(frame))
	for i, line := range frame {
		out[i], _, _ = strings.Cut(line, "  ⋯")
	}
	return out
}

// writeFoldStrip writes a reveal's frames as text grids, with each frame's time, when MINGA_FOLD_MOTION_DIR names a directory.
func writeFoldStrip(t *testing.T, scene, direction string, frames [][]string) {
	t.Helper()
	dir := os.Getenv("MINGA_FOLD_MOTION_DIR")
	if dir == "" {
		return
	}
	var strip strings.Builder
	for i, frame := range frames {
		fmt.Fprintf(&strip, "t=%d ms\n%s\n\n", i*1000/motionFPS, strings.Join(frame, "\n"))
	}
	name := strings.ReplaceAll(scene, " ", "-") + "-" + direction + ".txt"
	if err := os.WriteFile(filepath.Join(dir, name), []byte(strip.String()), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestFoldRevealOfATenThousandRowFoldFetchesOnlyTheViewport(t *testing.T) {
	scene := foldScene{lines: 10_050, first: 20, last: 10_019, viewport: 12, anchor: 16}
	model, cmd := commit(t, scene.model(t, true), 2, scene.toggle(false))
	if !model.foldMotion.animates(foldWindowID) || cmd == nil {
		t.Fatal("opening the fold in view did not start a reveal")
	}
	// The header is the 5th row of 12, so 7 rows can show beneath it; the other 9,992 never paint.
	if model.foldMotion.reveal != 7 {
		t.Fatalf("the reveal shows up to %d rows; want the 7 below the header", model.foldMotion.reveal)
	}
	for frame := 0; model.foldMotion.animates(foldWindowID); frame++ {
		window := model.frames.Windows[foldWindowID]
		top := model.presentationSourceStart(window, scene.viewport)
		painted := model.windowVisibleRows(window, top, scene.viewport+1)
		if len(painted.rows) > scene.viewport+1 {
			t.Fatalf("frame %d fetched %d rows; want at most the viewport and one more", frame, len(painted.rows))
		}
		gaps := 0
		for i := 1; i < len(painted.indices); i++ {
			if painted.indices[i] != painted.indices[i-1]+1 {
				gaps++
			}
		}
		if gaps > 1 {
			t.Fatalf("frame %d skips %d ranges; want at most the hidden portion of the fold", frame, gaps)
		}
		model.renderWork.reset()
		model.renderWindowRows(window)
		if visits := model.renderWork.editorRowVisits; visits != scene.viewport {
			t.Fatalf("frame %d visited %d rows; want the %d-row viewport", frame, visits, scene.viewport)
		}
		model, _ = tick(model)
	}
}

func TestFoldChangesThatSnapShowTheCommittedFrameAtOnce(t *testing.T) {
	scene := foldScene{lines: 40, first: 10, last: 16, viewport: 8, anchor: 6}
	withSplice := func(command protocol.Command, splices ...protocol.WindowRowSplice) protocol.Command {
		command.Window.RowSplices = append(command.Window.RowSplices, splices...)
		slices.SortFunc(command.Window.RowSplices, func(a, b protocol.WindowRowSplice) int { return int(a.StartIndex) - int(b.StartIndex) })
		return command
	}
	// The control: in this scene a plain toggle animates, so each case below snaps for its own reason.
	if model, _ := commit(t, scene.model(t, false), 2, scene.toggle(true)); !model.foldMotion.animates(foldWindowID) {
		t.Fatal("the control toggle started no reveal")
	}
	above := scene
	above.anchor = 17
	for _, tc := range []struct {
		name    string
		prepare func(Model) Model
		frame   func() protocol.Command
		scene   *foldScene
	}{
		{"motion is reduced", withoutMotion, func() protocol.Command { return scene.toggle(true) }, nil},
		{"the header is above the viewport", nil, func() protocol.Command { return above.toggle(true) }, &above},
		{"the header is below the viewport", nil, func() protocol.Command {
			moved := scene
			moved.first, moved.last = 30, 36
			return moved.toggle(true)
		}, nil},
		{"the frame replaces every row (0x80)", nil, func() protocol.Command {
			return protocol.Command{Kind: protocol.CommandWindowContent, Window: scene.window(true)}
		}, nil},
		{"the frame resends every row (A1)", nil, func() protocol.Command {
			command := scene.toggle(true)
			command.Window.RowSplicesSet, command.Window.RowSplices = false, nil
			command.Window.Rows = scene.rows(true)
			return command
		}, nil},
		{"the layout generation changes", nil, func() protocol.Command {
			command := scene.toggle(true)
			command.Window.Scroll.LayoutGeneration++
			return command
		}, nil},
		{"the scroll's content epoch changes", nil, func() protocol.Command {
			command := scene.toggle(true)
			command.Window.Scroll.ContentEpoch++
			return command
		}, nil},
		{"the window is scrolled sideways", nil, func() protocol.Command {
			command := scene.toggle(true)
			command.Window.ScrollLeftSet, command.Window.ScrollLeft = true, 4
			return command
		}, nil},
		{"the BEAM moves the scroll", nil, func() protocol.Command {
			command := scene.toggle(true)
			command.Window.Scroll.ScrollSeq++
			return command
		}, nil},
		{"the anchor moves", nil, func() protocol.Command {
			command := scene.toggle(true)
			command.Window.Scroll.AnchorTop--
			command.Window.Scroll.VisibleStartLine--
			return command
		}, nil},
		{"a local scroll is pending", func(model Model) Model {
			model.previewVerticalScroll(model.frames.Windows[foldWindowID], 1)
			return model
		}, func() protocol.Command { return scene.toggle(true) }, nil},
		{"two folds close", nil, func() protocol.Command {
			command := scene.toggle(true)
			second := frametest.PlainShape(scene.lines)
			second = frametest.FoldShape(frametest.FoldShape(second, scene.first, scene.last), 20, 24)
			command.Window.HiddenRows = frametest.HiddenRanges(second)
			header := frametest.ShapeRows(1, second...)[20]
			return withSplice(command, protocol.WindowRowSplice{StartIndex: 20, DeleteCount: 1, InsertRows: []protocol.WindowRow{header}})
		}, nil},
		{"the fold's first hidden row is replaced too", nil, func() protocol.Command {
			command := scene.toggle(true)
			command.Window.RowSplices[0].DeleteCount = 2
			replaced := frametest.ShapeRows(900, frametest.H())[0]
			command.Window.RowSplices[0].InsertRows = append(command.Window.RowSplices[0].InsertRows, replaced)
			return command
		}, nil},
	} {
		t.Run(tc.name, func(t *testing.T) {
			start := scene
			if tc.scene != nil {
				start = *tc.scene
			}
			model := start.model(t, false)
			if tc.prepare != nil {
				model = tc.prepare(model)
			}
			model, _ = commit(t, model, 2, tc.frame())
			if model.foldMotion.run.animating() {
				t.Fatalf("the frame started a reveal: %+v", model.foldMotion)
			}
			if store := model.frames.Rows[foldWindowID]; model.windowVisibleRowCount(model.frames.Windows[foldWindowID]) != store.VisibleCount() {
				t.Fatal("the paint does not count the committed rows")
			}
		})
	}
}

func TestFoldRevealOfAnEditAboveTheFoldNeverAnimates(t *testing.T) {
	scene := foldScene{lines: 40, first: 10, last: 16, viewport: 8, anchor: 6}
	model := scene.model(t, true)
	// A typed line above the fold moves every range down a row; the list changes but no fold opened or closed.
	inserted := frametest.ShapeRows(500, frametest.N())[0]
	shape := append(append(frametest.PlainShape(8), frametest.N()), frametest.FoldShape(frametest.PlainShape(scene.lines), scene.first, scene.last)[8:]...)
	command := scene.toggle(true)
	command.Window.HiddenRows = frametest.HiddenRanges(shape)
	command.Window.ResultRowCount++
	command.Window.Geometry.TotalLines++
	command.Window.Geometry.TotalVisualRows++
	command.Window.RowSplices = []protocol.WindowRowSplice{{StartIndex: 8, InsertRows: []protocol.WindowRow{inserted}}}
	model, _ = commit(t, model, 2, command)
	if model.foldMotion.run.animating() {
		t.Fatal("an edit above a closed fold started a reveal")
	}
}

func TestFoldRevealEndsAtTheCommittedStateOnInput(t *testing.T) {
	scene := foldScene{lines: 40, first: 3, last: 9, viewport: 14}
	press := func(model Model) tea.Msg {
		return tea.MouseClickMsg(tea.Mouse{X: model.layout.body.X + 8, Y: model.layout.body.Y + 12, Button: tea.MouseLeft})
	}
	for _, tc := range []struct {
		name  string
		input func(Model) tea.Msg
		ends  bool
	}{
		{"a key", func(Model) tea.Msg { return tea.KeyPressMsg(tea.Key{Code: 'j', Text: "j"}) }, true},
		{"a mouse press", press, true},
		{"a wheel", func(model Model) tea.Msg {
			return tea.MouseWheelMsg(tea.Mouse{X: model.layout.body.X + 8, Y: model.layout.body.Y + 2, Button: tea.MouseWheelDown})
		}, true},
		{"a resize", func(Model) tea.Msg { return tea.WindowSizeMsg{Width: 50, Height: 30} }, true},
		{"pointer motion without a button", func(model Model) tea.Msg {
			return tea.MouseMotionMsg(tea.Mouse{X: model.layout.body.X + 8, Y: model.layout.body.Y + 2})
		}, false},
		// A click on the capsule opens the fold; its release arrives after the BEAM's answer started the reveal.
		{"the release of the click that opened the fold", func(model Model) tea.Msg {
			return tea.MouseReleaseMsg(tea.Mouse{X: model.layout.body.X + 8, Y: model.layout.body.Y + 3, Button: tea.MouseLeft})
		}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			model, _ := commit(t, scene.model(t, true), 2, scene.toggle(false))
			if !model.foldMotion.animates(foldWindowID) {
				t.Fatal("the toggle started no reveal")
			}
			updated, _ := model.Update(tc.input(model))
			model = updated.(Model)
			if ended := !model.foldMotion.run.animating(); ended != tc.ends {
				t.Fatalf("the reveal ended %t; want %t", ended, tc.ends)
			}
			if tc.ends && model.windowVisibleRowCount(model.frames.Windows[foldWindowID]) != scene.lines {
				t.Fatal("the input met a layout other than the committed one")
			}
		})
	}

	t.Run("a new store for the window", func(t *testing.T) {
		model, _ := commit(t, scene.model(t, true), 2, scene.toggle(false))
		edited := scene.rows(false)[20]
		edited.ContentHash, edited.Text = 7_777, "typed"
		command := scene.toggle(false)
		command.Window.RowSplices = []protocol.WindowRowSplice{{StartIndex: 20, DeleteCount: 1, InsertRows: []protocol.WindowRow{edited}}}
		model, _ = commit(t, model, 3, command)
		if model.foldMotion.run.animating() {
			t.Fatal("a new store did not end the reveal")
		}
		if got := paintedGrid(model); len(got) < 13 || !paintsRow(got[12], 13) {
			t.Fatalf("the window paints\n%s\nwant the committed open fold", strings.Join(got, "\n"))
		}
	})
}

// sentTextEvent returns the one editor text event among the packets a model sent.
func sentTextEvent(t *testing.T, out <-chan []byte) (rowIndex uint32, rowID uint64, utf16 uint32) {
	t.Helper()
	var event []byte
	for _, packet := range drainPackets(out) {
		if packet[0] == generated.OPEditorTextEvent {
			if event != nil {
				t.Fatal("the press sent two editor text events")
			}
			event = packet
		}
	}
	if event == nil {
		t.Fatal("the press sent no editor text event")
	}
	return binary.BigEndian.Uint32(event[11:15]), binary.BigEndian.Uint64(event[15:23]), binary.BigEndian.Uint32(event[23:27])
}

// pressMidReveal presses the left button on a cell of the window body while a reveal runs, the way the terminal
// delivers it: the frame on screen resolves its own targets first, then Update. It returns the model after the press
// and the packets it sent.
func pressMidReveal(t *testing.T, model Model, col, row int) (Model, chan []byte) {
	t.Helper()
	if !model.foldMotion.animates(foldWindowID) {
		t.Fatal("no reveal runs")
	}
	out := make(chan []byte, 64)
	model.out = out
	model.textPresentations[foldWindowID] = 1
	click := tea.MouseClickMsg(tea.Mouse{X: model.layout.body.X + col, Y: model.layout.body.Y + row, Button: tea.MouseLeft})
	if onMouse := model.View().OnMouse; onMouse != nil {
		onMouse(click)
	}
	updated, _ := model.Update(click)
	return updated.(Model), out
}

// assertRevealEnded checks that a press ended the reveal and the next frame paints the committed layout.
func assertRevealEnded(t *testing.T, model Model, committed []string) {
	t.Helper()
	if model.foldMotion.run.animating() {
		t.Fatal("the press left the reveal running")
	}
	if got := paintedGrid(model); !slices.Equal(got, committed) {
		t.Fatalf("after the press the window paints\n%s\nwant the committed layout\n%s", strings.Join(got, "\n"), strings.Join(committed, "\n"))
	}
}

// A press during a reveal names the row the user saw under the pointer, not the row the committed layout puts there.
func TestFoldRevealPressNamesThePaintedRow(t *testing.T) {
	// A ten-row fold below a header on store row 3 (id 4); the frame that starts a reveal moves two of its rows.
	scene := foldScene{lines: 40, first: 3, last: 13, viewport: 20}
	for _, tc := range []struct {
		name          string
		closed        bool
		row           int
		shown         int
		index         uint32
		committedRows int
	}{
		// Opening: two fold rows show, so five rows below the header is the third row after the fold, store row 16.
		// The committed open fold puts fold row 5, store row 8, there.
		{"open, five rows below the header", false, 8, 2, 16, 40},
		// Closing: eight fold rows still show, so five rows below the header is fold row 5, store row 8. The committed
		// closed fold puts store row 18 there.
		{"close, five rows below the header", true, 8, 8, 8, 30},
		{"open, on the header", false, 3, 2, 3, 40},
		{"close, on the header", true, 3, 8, 3, 30},
	} {
		t.Run(tc.name, func(t *testing.T) {
			model, _ := commit(t, scene.model(t, !tc.closed), 2, scene.toggle(tc.closed))
			if shown := model.foldMotion.shown(); shown != tc.shown {
				t.Fatalf("the first frame shows %d fold rows; want %d", shown, tc.shown)
			}
			if painted := paintedGrid(model); !paintsRow(painted[tc.row], int(tc.index)+1) {
				t.Fatalf("body row %d paints %q; want store row %d", tc.row, painted[tc.row], tc.index)
			}
			model, out := pressMidReveal(t, model, 8, tc.row)
			if index, id, _ := sentTextEvent(t, out); index != tc.index || id != uint64(tc.index)+1 {
				t.Fatalf("the press named store row %d (id %d); want the painted row %d (id %d)", index, id, tc.index, tc.index+1)
			}
			if count := model.windowVisibleRowCount(model.frames.Windows[foldWindowID]); count != tc.committedRows {
				t.Fatalf("after the press %d rows show; want the committed %d", count, tc.committedRows)
			}
			assertRevealEnded(t, model, paintedGrid(scene.model(t, tc.closed)))
		})
	}

	// The release of the click that closed the fold arrives mid-reveal: it names the painted row and the reveal goes on.
	t.Run("a release names the painted row and leaves the reveal running", func(t *testing.T) {
		model, _ := commit(t, scene.model(t, false), 2, scene.toggle(true))
		out := make(chan []byte, 64)
		model.out = out
		model.textPresentations[foldWindowID] = 1
		release := tea.MouseReleaseMsg(tea.Mouse{X: model.layout.body.X + 8, Y: model.layout.body.Y + 8, Button: tea.MouseLeft})
		updated, _ := model.Update(release)
		model = updated.(Model)
		if index, id, _ := sentTextEvent(t, out); index != 8 || id != 9 {
			t.Fatalf("the release named store row %d (id %d); want the painted fold row 8 (id 9)", index, id)
		}
		if !model.foldMotion.animates(foldWindowID) {
			t.Fatal("the release ended the reveal")
		}
	})
}

// A gutter press during a reveal also names the row painted beside it: the fold mark through its painted target, and
// any other gutter cell as a press at the start of that row's text.
func TestFoldRevealGutterPressNamesThePaintedRow(t *testing.T) {
	scene := foldScene{lines: 40, first: 3, last: 9, viewport: 14}
	gutterFor := func(closed bool) protocol.Command {
		overrides := map[uint32]protocol.GutterEntry{3: {BufferLine: 3, DisplayType: 4, FoldEndLine: 9}, 12: {BufferLine: 12, DisplayType: 1, FoldEndLine: 13}}
		if closed {
			overrides[3] = protocol.GutterEntry{BufferLine: 3, DisplayType: 1, FoldEndLine: 9}
		}
		command := residentGutterCommand(foldWindowID, foldEpoch, uint32(scene.lines), false, overrides)
		command.Chrome.WindowGutter.LineNumberWidth, command.Chrome.WindowGutter.SignColWidth = 4, 3
		return command
	}
	opening := func(t *testing.T) Model {
		keyframe := scene.window(true)
		keyframe.AccessibilityGeneration = 41
		model := applyTo(t, animatedModel(40, uint16(scene.viewport+8)), beginFrame(1, 0), testThemeCommand(),
			protocol.Command{Kind: protocol.CommandWindowContent, Window: keyframe}, gutterFor(true), commitFrame(1))
		model, _ = commit(t, model, 2, scene.toggle(false), gutterFor(false))
		// Two of the six fold rows show, so store row 12 paints on body row 8; the committed open fold puts it on row 12.
		if shown := model.foldMotion.shown(); shown != 2 {
			t.Fatalf("the first frame shows %d fold rows; want 2", shown)
		}
		return model
	}
	committed := func(t *testing.T) []string {
		model := applyTo(t, animatedModel(40, uint16(scene.viewport+8)), beginFrame(1, 0), testThemeCommand(),
			protocol.Command{Kind: protocol.CommandWindowContent, Window: scene.window(false)}, gutterFor(false), commitFrame(1))
		return paintedGrid(model)
	}

	t.Run("the fold mark of a moving row", func(t *testing.T) {
		model := opening(t)
		gutter, _ := model.windowGutter(foldWindowID)
		model, out := pressMidReveal(t, model, gutterFoldCell(gutter), 8)
		want := protocol.EncodeGUIFoldToggleAtLine(foldWindowID, 41, 12)
		if sent := drainPackets(out); !slices.ContainsFunc(sent, func(packet []byte) bool { return bytes.Equal(packet, want) }) {
			t.Fatalf("the fold mark press sent %x; want %x, the fold on the painted row", sent, want)
		}
		assertRevealEnded(t, model, committed(t))
	})

	t.Run("a line number of a moving row", func(t *testing.T) {
		model, out := pressMidReveal(t, opening(t), 1, 8)
		if index, id, offset := sentTextEvent(t, out); index != 12 || id != 13 || offset != 0 {
			t.Fatalf("the line number press named store row %d (id %d) at %d; want the start of the painted row 12 (id 13)", index, id, offset)
		}
		assertRevealEnded(t, model, committed(t))
	})
}

func TestFoldRevealLeavesNoStaleCachedRow(t *testing.T) {
	scene := foldScene{lines: 40, first: 3, last: 9, viewport: 14}
	for _, closed := range []bool{false, true} {
		model, _ := commit(t, scene.model(t, !closed), 2, scene.toggle(closed))
		for model.foldMotion.animates(foldWindowID) {
			window := model.frames.Windows[foldWindowID]
			cached := model.renderWindowRows(window)
			model.lineCache.reset()
			if fresh := model.renderWindowRows(window); !slices.Equal(cached, fresh) {
				t.Fatalf("closed=%t: a reveal frame served a stale cached line", closed)
			}
			model, _ = tick(model)
		}
		settled := model.renderWindowRows(model.frames.Windows[foldWindowID])
		want := scene.model(t, closed)
		if fresh := want.renderWindowRows(want.frames.Windows[foldWindowID]); !slices.Equal(settled, fresh) {
			t.Fatalf("closed=%t: the settled frame differs from a fresh compose of the committed state", closed)
		}
	}
}

// headerTint returns the background of the capsule's middle cell on the header row, or "" when the header has no capsule.
func headerTint(t *testing.T, model Model, scene foldScene) string {
	t.Helper()
	lines := model.renderWindowRows(model.frames.Windows[foldWindowID])
	canvas := lipgloss.NewCanvas(40, len(lines)).Compose(lipgloss.NewLayer(strings.Join(lines, "\n")))
	text := gutterRenderWidth(model.frames.Gutters[foldWindowID])
	// "row 4", one unpainted cell, then the capsule: its ⋯ is the capsule's middle cell.
	row, col := scene.first-int(scene.anchor), text+len(fmt.Sprintf("row %d", scene.first+1))+2
	if cell := canvas.CellAt(col, row); cell == nil || cell.Content != "⋯" {
		return ""
	}
	return effectiveStyle(canvas.CellAt(col, row).Style, "", "").bg
}

func TestFoldCapsuleFadesOnlyWhereTheTerminalDrawsTheBlend(t *testing.T) {
	scene := foldScene{lines: 40, first: 3, last: 9, viewport: 14}
	const capsule, background = "#4e5369", "#1e1f2a"
	for _, tc := range []struct {
		name      string
		truecolor bool
		closed    bool
		// want reports whether a frame's tint is allowed, given its index and the frame count.
		want func(tint string, i, n int) bool
	}{
		{"opening blends out", true, false, func(tint string, i, n int) bool {
			return (i < n-1 && tint != "" && tint != capsule && tint != background) || (i == n-1 && tint == "")
		}},
		{"closing blends in", true, true, func(tint string, i, n int) bool {
			return (i < n-1 && tint != "" && tint != capsule) || (i == n-1 && tint == capsule)
		}},
		{"opening without truecolor drops the capsule at the start", false, false, func(tint string, _, _ int) bool { return tint == "" }},
		{"closing without truecolor shows the capsule at the end", false, true, func(tint string, i, n int) bool {
			return (i < n-1 && tint == "") || (i == n-1 && tint == capsule)
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			model := scene.model(t, !tc.closed)
			model.capabilities.Resolve(generated.TerminalFeatureTrueColor, tc.truecolor)
			model, _ = commit(t, model, 2, scene.toggle(tc.closed))
			var tints []string
			for {
				tints = append(tints, headerTint(t, model, scene))
				if !model.foldMotion.animates(foldWindowID) {
					break
				}
				model, _ = tick(model)
			}
			for i, tint := range tints {
				if !tc.want(tint, i, len(tints)) {
					t.Fatalf("frame %d of %d has capsule tint %q: %v", i, len(tints), tint, tints)
				}
			}
		})
	}
}

// The BEAM's own encoder produced these frames (mix conformance.gen): closing and opening a fold must start a reveal,
// so no real fold change trips a snap condition that a hand-made fixture would miss.
func TestFoldRevealStartsOnTheBEAMsFoldFrames(t *testing.T) {
	transcript := loadConformanceTranscript(t, "store/resident_fold_toggle_hidden_rows.json")
	model := animatedModel(80, 24)
	started := 0
	for i, step := range transcript.Steps {
		if step.Kind != "frame" {
			continue
		}
		payload, err := base64.StdEncoding.DecodeString(step.PayloadBase64)
		if err != nil {
			t.Fatal(err)
		}
		command, err := protocol.DecodeCommand(payload)
		if err != nil {
			t.Fatalf("step %d: %v", i, err)
		}
		seq := uint32(i + 1)
		frame := []protocol.Command{beginFrame(seq, seq-1), command, commitFrame(seq)}
		if command.Kind == protocol.CommandWindowContent {
			frame = []protocol.Command{beginFrame(seq, 0), testThemeCommand(), command, commitFrame(seq)}
		}
		model = applyTo(t, model, frame...)
		if model.lastFrameOutcome != renderframe.Applied {
			t.Fatalf("step %d (%s) was not applied: %v", i, step.Note, model.lastFrameOutcome)
		}
		if model.foldMotion.run.animating() {
			started++
			for model.foldMotion.run.animating() {
				model, _ = tick(model)
			}
		}
	}
	if started != 2 {
		t.Fatalf("the BEAM's close and open started %d reveals; want 2", started)
	}
}

// The shape production sends: a resident gutter and resident semantics with every frame, the cursor and its line on
// the header. The cursor stays on the header's cell, the capsule fades toward the cursor line, and no frame serves a
// stale cached line.
func TestFoldRevealWithResidentSemanticsKeepsTheCursorAndFadesIntoTheCursorLine(t *testing.T) {
	scene := foldScene{lines: 40, first: 3, last: 9, viewport: 14}
	const cursorlineBG, capsuleBG = 0x414559, foldTestCapsule
	frame := func(closed bool) []protocol.Command {
		window := scene.window(closed)
		window.Geometry.TextRect.Col = 6
		semantics := wrappedTestSemantics(window)
		semantics.ResidentSemantics.Cursor = protocol.ResidentCursor{Eligible: true, Row: uint32(scene.first), Col: 2}
		semantics.ResidentSemantics.Cursorline = protocol.ResidentCursorline{Present: true, Row: uint32(scene.first), BG: cursorlineBG}
		display := byte(4)
		if closed {
			display = 1
		}
		gutter := residentGutterCommand(foldWindowID, foldEpoch, uint32(scene.lines), false,
			map[uint32]protocol.GutterEntry{uint32(scene.first): {BufferLine: uint32(scene.first), DisplayType: display, FoldEndLine: uint32(scene.last)}})
		gutter.Chrome.WindowGutter.LineNumberWidth, gutter.Chrome.WindowGutter.SignColWidth = 4, 3
		gutter.Chrome.WindowGutter.CursorLine = uint32(scene.first)
		return []protocol.Command{semantics, gutter}
	}
	for _, closed := range []bool{false, true} {
		keyframe := scene.window(!closed)
		keyframe.Geometry.TextRect.Col = 6
		model := applyTo(t, animatedModel(40, uint16(scene.viewport+8)),
			append(append([]protocol.Command{beginFrame(1, 0), testThemeCommand(), {Kind: protocol.CommandWindowContent, Window: keyframe}}, frame(!closed)...), commitFrame(1))...)
		model.capabilities.Resolve(generated.TerminalFeatureTrueColor, true)
		_, cursorY, _, ok := model.residentCursorPosition()
		if !ok {
			t.Fatal("the keyframe draws no cursor")
		}
		toggle := scene.toggle(closed)
		toggle.Window.Geometry.TextRect.Col = 6
		model, _ = commit(t, model, 2, append([]protocol.Command{toggle}, frame(closed)...)...)
		if !model.foldMotion.animates(foldWindowID) {
			t.Fatalf("closed=%t: the toggle started no reveal", closed)
		}
		for model.foldMotion.animates(foldWindowID) {
			if _, y, _, ok := model.residentCursorPosition(); !ok || y != cursorY {
				t.Fatalf("closed=%t: the cursor is at y=%d ok=%t mid-reveal; want y=%d", closed, y, ok, cursorY)
			}
			strength := model.foldMotion.run.progress.value()
			if !closed {
				strength = 1 - strength
			}
			header, _ := model.foldHeaderRow(foldWindowID, scene.first, model.frames.Rows[foldWindowID].Materialize()[scene.first], true, cursorlineBG)
			if capsule := header.Spans[0]; capsule.BG != mixRGB(cursorlineBG, capsuleBG, strength) {
				t.Fatalf("closed=%t: the capsule is #%06X at strength %.3f; want a blend toward the cursor line", closed, capsule.BG, strength)
			}
			window := model.frames.Windows[foldWindowID]
			cached := model.renderWindowRows(window)
			model.lineCache.reset()
			if fresh := model.renderWindowRows(window); !slices.Equal(cached, fresh) {
				t.Fatalf("closed=%t: a reveal frame served a stale cached line", closed)
			}
			model, _ = tick(model)
		}
	}
}

// A window without resident semantics numbers rows from the committed top; a closing fold paints rows the committed
// list hides, which have no number, beside legacy indent guides.
func TestFoldRevealPaintsRowsTheCommittedListHidesBesideLegacyIndentGuides(t *testing.T) {
	scene := foldScene{lines: 40, first: 3, last: 9, viewport: 14}
	model := scene.model(t, false)
	model.indentGuides[foldWindowID] = protocol.IndentGuides{WindowID: foldWindowID, TabWidth: 2, GuideCols: []uint16{0, 2}, IndentLevels: make([]byte, scene.viewport)}
	model, _ = commit(t, model, 2, scene.toggle(true))
	for model.foldMotion.animates(foldWindowID) {
		window := model.frames.Windows[foldWindowID]
		cached := model.renderWindowRows(window)
		model.lineCache.reset()
		if fresh := model.renderWindowRows(window); !slices.Equal(cached, fresh) {
			t.Fatal("a reveal frame served a stale cached line")
		}
		model, _ = tick(model)
	}
}

// A header's closer fades with its capsule; its own line keeps its colours. The closer's spans cover all of its cells,
// so a closer in the default colour fades from the text colour.
func TestFoldTailFadeTakesTheCloserWithTheCapsule(t *testing.T) {
	row := protocol.WindowRow{Kind: protocol.WindowRowFoldStart, Text: "def merge(a, b) do  ⋯  end;",
		Spans: []protocol.Span{
			{StartCol: 0, EndCol: 3, FG: 0xCA9EE6},
			{StartCol: 19, EndCol: 22, FG: foldTestText, BG: foldTestCapsule},
			{StartCol: 23, EndCol: 26, FG: 0xCA9EE6},
			{StartCol: 26, EndCol: 27},
		}}
	tones := foldTones{background: 0x101010, text: 0xF0F0F0}
	faded := fadeFoldTail(row, tones, 0)
	if faded.Spans[0] != row.Spans[0] {
		t.Fatalf("the header's own text faded: %+v", faded.Spans[0])
	}
	for _, span := range faded.Spans[1:] {
		if span.FG != tones.background {
			t.Fatalf("a tail span at %d..%d kept its colour: %+v", span.StartCol, span.EndCol, span)
		}
	}
}
