package ui

import (
	"image/color"
	"math"
	"strings"

	tea "charm.land/bubbletea/v2"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// A fold that opens or closes in view does not jump. Its hidden rows unroll beneath the header, or roll up into it,
// whole rows at a time on the shared motion spring, and the header's capsule fades out or in. The BEAM has already
// committed the final store and hidden list; the animation only paints a different hidden list for a few frames, so
// every frame is a valid screen of whole rows. An authoritative update, a key, a wheel or a resize shows the final
// state at once; a pointer press first resolves against the frame on screen, then does the same.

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
	painted renderframe.HiddenRows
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
func (f foldMotion) paint(committed renderframe.HiddenRows) foldMotion {
	f.painted = committed.WithRange(f.start, f.start+f.shown(), f.end)
	return f
}

// headerRow returns the row the header paints this frame. With blending, the capsule and its tail fade toward the row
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
	store       renderframe.Rows
	known       bool
	localScroll bool
}

func (m Model) foldBasis(previous renderframe.Snapshot, id uint16) foldBasis {
	store, known := previous.Rows[id]
	_, localScroll := m.localPresentation.scrolls[id]
	return foldBasis{window: previous.Windows[id], store: store, known: known, localScroll: localScroll}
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
	motion.run = m.motion.start(m.currentTime())
	m.foldMotion = motion.paint(m.frames.Rows[window.ID].Hidden())
}

// foldChange finds the fold a frame opened or closed, when every condition for animating it holds.
// A window scrolled sideways shows the frame at once, as macOS does, so a gutter press never needs a column offset.
func (m Model) foldChange(before foldBasis, window protocol.WindowContent, spliced bool) (foldMotion, bool) {
	after, ok := m.frames.Rows[window.ID]
	if !m.motion.enabled() || !spliced || !ok || !before.known || before.localScroll ||
		before.store.Mode() != renderframe.Resident || after.Mode() != renderframe.Resident || before.store.Count() != after.Count() ||
		before.store.Hidden().Digest() == after.Hidden().Digest() || !sameScrollBasis(before.window, window) ||
		before.window.ScrollLeft != 0 || m.frames.Windows[window.ID].ScrollLeft != 0 {
		return foldMotion{}, false
	}
	start, end, closing := renderframe.OneRangeAdded(after.Hidden(), before.store.Hidden())
	opening := false
	if !closing {
		if start, end, opening = renderframe.OneRangeAdded(before.store.Hidden(), after.Hidden()); !opening {
			return foldMotion{}, false
		}
	}
	// A range is the same fold in both stores when the same row is the first it hides. The header row is not a
	// witness: the fold change replaces it.
	first, _ := before.store.Get(start)
	next, _ := after.Get(start)
	if first.ID != next.ID {
		return foldMotion{}, false
	}
	top, height := m.presentationPayloadStart(window), presentationVisibleRows(window)
	rank := after.Hidden().RankAtOrAfter(start - 1)
	if rank < top || rank >= top+height {
		return foldMotion{}, false
	}
	outgoing, _ := before.store.Get(start - 1)
	return foldMotion{
		window: window.ID, opening: opening, start: start, end: end,
		reveal: min(end-start, top+height-1-rank), outgoing: outgoing,
	}, true
}

// endFoldMotion drops the running reveal, so the next frame paints the committed state.
func (m *Model) endFoldMotion() { m.foldMotion = foldMotion{} }

// endFoldMotionForInput ends the reveal before input that acts on the whole screen is resolved, so a key, a paste, a
// resize or a wheel always meets the final layout. A pointer press is not among them: it names the row painted under
// the pointer, so it resolves against the reveal's frame and ends it afterwards (endFoldMotionAfterPress). Pointer
// motion and releases resolve against the painted frame too, and leave the reveal running: the click that opens a
// fold releases after the BEAM's answer has started the reveal, and that release must not stop it.
func (m *Model) endFoldMotionForInput(msg tea.Msg) {
	switch msg.(type) {
	case tea.KeyPressMsg, tea.PasteMsg, tea.WindowSizeMsg, tea.MouseWheelMsg:
		m.endFoldMotion()
	}
}

// endFoldMotionAfterPress ends the reveal once a pointer press has been resolved against the frame it painted, so
// the next frame shows the committed layout the BEAM will answer from.
func (m *Model) endFoldMotionAfterPress(msg tea.Msg) {
	if _, press := msg.(tea.MouseClickMsg); press {
		m.endFoldMotion()
	}
}

// advanceFoldMotion takes a frame tick of the running reveal.
func (m *Model) advanceFoldMotion(msg motionTickMsg) {
	if !m.foldMotion.run.receive(msg, m.currentTime()) {
		return
	}
	store, ok := m.frames.Rows[m.foldMotion.window]
	if !ok || !m.foldMotion.run.animating() {
		m.endFoldMotion()
		return
	}
	m.foldMotion = m.foldMotion.paint(store.Hidden())
}

// paintedStore returns a window's store as this frame paints it: the committed store, with the running reveal's
// hidden list in place of the committed one.
func (m Model) paintedStore(id uint16) (renderframe.Rows, bool) {
	store, ok := m.frames.Rows[id]
	if ok && m.foldMotion.animates(id) {
		store = store.WithHidden(m.foldMotion.painted)
	}
	return store, ok
}

// revealGutterTextX returns the screen column where text starts on the row under a pointer in the gutter of a window
// whose fold reveal is running. The BEAM places a gutter press at the start of the line it computes from the committed
// layout, which a reveal paints differently, so such a press is sent instead as a text press at the start of the row
// painted under the pointer.
func (m Model) revealGutterTextX(screenX, screenY int) (int, bool) {
	if !m.foldMotion.run.animating() || m.editorTextOccluded(screenX, screenY) {
		return 0, false
	}
	if chat, ok := m.agentChat(); ok && chat.Visible {
		return 0, false
	}
	bodyX, bodyY := m.layout.body.Translate(screenX, screenY)
	id, ok := m.presentationScrollWindowAtBody(bodyX, bodyY)
	if !ok || !m.foldMotion.animates(id) {
		return 0, false
	}
	placement, ok := m.semanticWindowPlacement(m.frames.Windows[id])
	gutter, hasGutter := m.windowGutter(id)
	if !ok || !hasGutter {
		return 0, false
	}
	textStart := placement.col + gutterRenderWidth(gutter)
	if bodyX < placement.col || bodyX >= textStart {
		return 0, false
	}
	return screenX + textStart - bodyX, true
}

// lineStartPressPlacesCursor reports whether a text press at the start of a target's painted row only places the
// cursor there, as a gutter press does. A block decoration or a virtual line has no line start, and a fold header whose
// capsule starts the row would open the fold, so a gutter press on those rows during a reveal sends nothing.
func (m Model) lineStartPressPlacesCursor(target editorTextTarget) bool {
	store, ok := m.paintedStore(target.windowID)
	if !ok {
		return false
	}
	row, ok := store.Get(int(target.rowIndex))
	switch {
	case !ok:
		return false
	case row.Kind == protocol.WindowRowNormal:
		return true
	case row.Kind == protocol.WindowRowFoldStart:
		capsule, hasCapsule := foldCapsuleColumn(row)
		return !hasCapsule || capsule > 0
	}
	return false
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
	rank, shown := m.frames.Rows[window].Hidden().RankOf(index)
	if !shown {
		return -1
	}
	return rank - top
}
