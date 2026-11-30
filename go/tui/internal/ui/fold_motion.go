package ui

import (
	"image/color"
	"math"
	"strings"

	tea "charm.land/bubbletea/v2"
	"github.com/jsmestad/minga/go/tui/internal/generated"
	"github.com/jsmestad/minga/go/tui/internal/protocol"
)

// A fold that opens or closes in view does not jump. Its hidden rows unroll beneath the header, or roll up into it, a
// whole row per frame on the shared motion spring, and the header's capsule fades out or in. The BEAM has already
// committed the final store and hidden list; the animation only paints a different hidden list for a few frames, so
// every frame is a valid screen of whole rows and any authoritative update or input shows the final state at once.

// foldMotion is the running reveal of one fold in one window. The zero value animates nothing.
type foldMotion struct {
	window  uint16
	opening bool
	// start and end bound the store rows the fold hides; the header is the row before start.
	start, end int
	// reveal is how many of those rows can show beneath the header inside the viewport.
	reveal int
	// outgoing is the header row as the frame before the fold change painted it.
	outgoing protocol.WindowRow
	run      motionRun
	// painted is the hidden list this frame paints in place of the committed one.
	painted hiddenRows
}

// animates reports whether the reveal is running in a window.
func (f foldMotion) animates(window uint16) bool { return f.run.animating() && f.window == window }

// header is the store index of the fold's header row.
func (f foldMotion) header() int { return f.start - 1 }

// shown is how many of the fold's rows this frame shows beneath the header.
// It rounds the moved distance up, so the first frame of a run already moves a row.
func (f foldMotion) shown() int {
	moved := int(math.Ceil(f.run.progress.value()*float64(f.reveal) - 1e-9))
	moved = clampInt(moved, 0, f.reveal)
	if f.opening {
		return moved
	}
	return f.reveal - moved
}

// paint derives this frame's hidden list from the committed one: the fold hides all of its rows but the shown ones.
func (f foldMotion) paint(committed hiddenRows) foldMotion {
	f.painted = committed.withRange(f.start, f.start+f.shown(), f.end)
	return f
}

// headerRow returns the row the header paints this frame. With blending, the capsule and count fade toward the row
// background as an opening fold advances, and out of it as a closing fold advances. Without blending (a terminal that
// cannot draw the blend exactly) the capsule leaves at the start of an opening and arrives at the end of a closing.
func (f foldMotion) headerRow(committed protocol.WindowRow, tones foldTones, blend bool) protocol.WindowRow {
	progress := f.run.progress.value()
	switch {
	case !blend && f.opening:
		return committed
	case !blend:
		return f.outgoing
	case f.opening:
		return fadeFoldTail(f.outgoing, tones, 1-progress)
	default:
		return fadeFoldTail(committed, tones, progress)
	}
}

// foldTones are the colours a fading capsule blends between: the row's background and the default text colour.
type foldTones struct{ background, text uint32 }

// fadeFoldTail blends a fold header's capsule, and everything after it on the row, toward the row background.
// Strength 1 keeps their colours and 0 makes them the background. A row without a capsule is returned unchanged.
func fadeFoldTail(row protocol.WindowRow, tones foldTones, strength float64) protocol.WindowRow {
	capsule, ok := foldCapsuleColumn(row)
	if !ok {
		return row
	}
	spans := make([]protocol.Span, len(row.Spans))
	copy(spans, row.Spans)
	for i := range spans {
		if spans[i].StartCol < capsule {
			continue
		}
		if spans[i].BG != 0 {
			spans[i].BG = mixRGB(tones.background, spans[i].BG, strength)
		}
		fg := spans[i].FG
		if fg == 0 {
			fg = tones.text
		}
		spans[i].FG = mixRGB(tones.background, fg, strength)
	}
	row.Spans = spans
	return row
}

// foldCapsuleColumn returns the first column of a closed fold header's capsule: the tinted span that holds its ⋯.
func foldCapsuleColumn(row protocol.WindowRow) (uint16, bool) {
	if row.Kind != protocol.WindowRowFoldStart {
		return 0, false
	}
	at := strings.LastIndex(row.Text, "⋯")
	if at < 0 {
		return 0, false
	}
	col := uint16(displayWidth(row.Text[:at]))
	for _, span := range row.Spans {
		if span.BG != 0 && span.StartCol <= col && col < span.EndCol {
			return span.StartCol, true
		}
	}
	return 0, false
}

// mixRGB blends two 0xRRGGBB colours channel by channel: weight 0 is from, 1 is to.
// Zero means "no colour" on the wire, so a blend that lands on black keeps the lowest non-zero value.
func mixRGB(from, to uint32, weight float64) uint32 {
	weight = math.Max(0, math.Min(1, weight))
	var mixed uint32
	for shift := 0; shift <= 16; shift += 8 {
		a, b := float64(from>>shift&0xFF), float64(to>>shift&0xFF)
		mixed |= uint32(math.Round(a+(b-a)*weight)) << shift
	}
	if mixed == 0 {
		return 1
	}
	return mixed
}

// rgbOf converts a colour to 0xRRGGBB.
func rgbOf(c color.Color) uint32 {
	r, g, b, _ := c.RGBA()
	return (r>>8)<<16 | (g>>8)<<8 | b>>8
}

// foldBasis is what a window held before a frame published over it.
type foldBasis struct {
	window      protocol.WindowContent
	store       residentRows
	known       bool
	localScroll bool
}

func (m Model) foldBasis(id uint16) foldBasis {
	store, known := m.residentRows[id]
	_, localScroll := m.localPresentation.scrolls[id]
	return foldBasis{window: m.windows[id], store: store, known: known, localScroll: localScroll}
}

// sameScrollBasis reports whether a frame kept a window's scroll: the same content epoch, layout generation and
// anchor, and no BEAM-authoritative move.
func sameScrollBasis(before, after protocol.WindowContent) bool {
	b, a := before.Scroll, after.Scroll
	return before.ScrollSet && after.ScrollSet && !a.ResetRequired &&
		before.ContentEpoch == after.ContentEpoch && b.ContentEpoch == a.ContentEpoch &&
		b.LayoutGeneration == a.LayoutGeneration && a.ScrollSeq <= b.ScrollSeq &&
		b.AnchorTop == a.AnchorTop && b.AnchorVisualRowOffset == a.AnchorVisualRowOffset
}

// beginFoldMotion starts a reveal when a frame opened or closed one fold in view; otherwise the frame shows at once.
// window is the frame's window as it arrived, and spliced says the frame changed the store only through row splices.
func (m *Model) beginFoldMotion(before foldBasis, window protocol.WindowContent, spliced bool) {
	motion, ok := m.foldChange(before, window, spliced)
	if !ok {
		return
	}
	motion.run = m.motion.start()
	m.foldMotion = motion.paint(m.residentRows[window.ID].hidden)
}

// foldChange finds the fold a frame opened or closed, when every condition for animating it holds.
func (m Model) foldChange(before foldBasis, window protocol.WindowContent, spliced bool) (foldMotion, bool) {
	after, ok := m.residentRows[window.ID]
	if !m.motion.enabled() || !spliced || !ok || !before.known || before.localScroll ||
		before.store.mode != residentMode || after.mode != residentMode || before.store.count() != after.count() ||
		before.store.hidden.digest == after.hidden.digest || !sameScrollBasis(before.window, window) {
		return foldMotion{}, false
	}
	start, end, closing := oneRangeAdded(after.hidden, before.store.hidden)
	opening := false
	if !closing {
		if start, end, opening = oneRangeAdded(before.store.hidden, after.hidden); !opening {
			return foldMotion{}, false
		}
	}
	// A range is the same fold in both stores when the same row is the first it hides. The header row is not a
	// witness: the fold change replaces it.
	if first, _ := ropeGet(before.store.root, start); first.ID != ropeGetID(after.root, start) {
		return foldMotion{}, false
	}
	top, height := m.presentationPayloadStart(window), presentationVisibleRows(window)
	rank := after.hidden.rankAtOrAfter(start - 1)
	if rank < top || rank >= top+height {
		return foldMotion{}, false
	}
	outgoing, _ := before.store.get(start - 1)
	return foldMotion{
		window: window.ID, opening: opening, start: start, end: end,
		reveal: min(end-start, top+height-1-rank), outgoing: outgoing,
	}, true
}

func ropeGetID(root *rowRope, index int) uint64 {
	row, _ := ropeGet(root, index)
	return row.ID
}

// endFoldMotion drops the running reveal, so the next frame paints the committed state.
func (m *Model) endFoldMotion() { m.foldMotion = foldMotion{} }

// endFoldMotionForInput ends the reveal before input that acts on the screen is resolved, so a key, a paste, a
// resize, a pointer press or a wheel always meets the final layout.
func (m *Model) endFoldMotionForInput(msg tea.Msg) {
	switch msg.(type) {
	case tea.KeyPressMsg, tea.PasteMsg, tea.WindowSizeMsg, tea.MouseClickMsg, tea.MouseWheelMsg:
		m.endFoldMotion()
	}
}

// setFoldMotionAside takes the reveal out of the model while a pointer release or pointer motion is resolved, so
// those also meet the final layout, and returns it to put back afterwards. A click that opens a fold releases after
// the BEAM's answer has started the reveal, and that release must not stop it.
func (m *Model) setFoldMotionAside(msg tea.Msg) (foldMotion, bool) {
	switch msg.(type) {
	case tea.MouseReleaseMsg, tea.MouseMotionMsg:
		held := m.foldMotion
		m.endFoldMotion()
		return held, held.run.animating()
	}
	return foldMotion{}, false
}

// advanceFoldMotion takes a frame tick of the running reveal.
func (m *Model) advanceFoldMotion(msg motionTickMsg) {
	if !m.foldMotion.run.receive(msg) {
		return
	}
	store, ok := m.residentRows[m.foldMotion.window]
	if !ok || !m.foldMotion.run.animating() {
		m.endFoldMotion()
		return
	}
	m.foldMotion = m.foldMotion.paint(store.hidden)
}

// paintedStore returns a window's store as this frame paints it: the committed store, with the running reveal's
// hidden list in place of the committed one.
func (m Model) paintedStore(id uint16) (residentRows, bool) {
	store, ok := m.residentRows[id]
	if ok && m.foldMotion.animates(id) {
		store.hidden = m.foldMotion.painted
	}
	return store, ok
}

// foldMotionMoves reports whether a store row of a window is on its way to another screen row, so a pointer target
// painted on it would not match the final layout.
func (m Model) foldMotionMoves(window uint16, index int) bool {
	return m.foldMotion.animates(window) && index >= m.foldMotion.start
}

// foldHeaderRow returns the row a window's store row paints this frame, and false when the reveal does not touch it.
func (m Model) foldHeaderRow(window uint16, index int, row protocol.WindowRow, cursorline bool, cursorlineBG uint32) (protocol.WindowRow, bool) {
	if !m.foldMotion.animates(window) || index != m.foldMotion.header() {
		return row, false
	}
	tones := foldTones{background: rgbOf(m.editorBackground()), text: rgbOf(m.palette().Text())}
	if cursorline && cursorlineBG != 0 {
		tones.background = cursorlineBG
	}
	return m.foldMotion.headerRow(row, tones, m.capabilities.Supports(generated.TerminalFeatureTrueColor)), true
}

// committedContentRow returns the row number the BEAM gives a store row, counted from the committed visible top.
// While a reveal runs, rows paint at other offsets, and a row the committed list hides has no number.
func (m Model) committedContentRow(window uint16, index, paintedRow, top int) int {
	if !m.foldMotion.animates(window) {
		return paintedRow
	}
	rank, shown := m.residentRows[window].hidden.rankOf(index)
	if !shown {
		return -1
	}
	return rank - top
}
