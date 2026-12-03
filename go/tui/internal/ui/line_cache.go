package ui

import (
	"hash/fnv"
	"sort"

	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// lineCache memoizes the rendered string of each window body row so that a
// window-content delta whose rows are mostly refs (#2288, the ref-or-full wire
// format) reuses the previously composed lines instead of re-running the
// lipgloss tree for every row on every frame. The protocol's granularity is
// rows, so the cache is line-level.
//
// Correctness over cleverness: a cached line is only ever returned when EVERY
// input that produced it is identical. A row's rendered string depends on more
// than its own text/spans (content_hash); it also depends on per-window state
// (scroll, cursorline, selection, search, diagnostics, highlights, annotations,
// gutter, indent guides, geometry width) and global state (theme/palette,
// editor background, terminal width). All of that is folded into a per-window
// "context" fingerprint. When the context changes, the window's whole row map
// is dropped, so the cache can never serve a stale line. Within a stable
// context, a row hits the cache only when its row_id, content_hash, and row
// index all match, because the rendered output is also a function of the row's
// position (cursorline row, gutter entry index, indent levels indexed by row,
// per-row overlays). This makes patched output byte-identical to a from-scratch
// compose by construction (AC 4): the cache stores exactly what the full path
// produced, under an identical-inputs guarantee.
//
// The cache is a pointer field on Model so it survives the value-copied Model
// the Bubbletea Update loop produces, the same lifetime trick latency.Recorder
// uses.
type lineCache struct {
	windows map[uint16]*windowLineCache

	// hits/misses count cached-vs-recomposed body lines for the in-progress
	// compose. They are reset at the start of each compose (resetCounters) and
	// read back after it (takeCounters) so the model can fold them into the
	// latency HUD and tests can assert hit/miss behavior per frame.
	//
	// These counters are intentionally plain (non-atomic) fields: compose is
	// single-threaded. It runs inside the Bubbletea Update loop (composeBody),
	// and View() only reads the already-composed viewport content. No second
	// goroutine ever touches the cache during a compose, so this invariant is
	// load-bearing but implicit; do not read or mutate the cache off the Update
	// goroutine.
	hits   uint64
	misses uint64

	// filled memoizes the body lines fillBody fits to the terminal width and paints with the editor style. A filled
	// line is a function of the composed line, the width and the editor style only, so it is reused whenever all three
	// match. It keeps this frame's and the previous frame's lines, which bounds it at about two viewports.
	filled filledLines

	// background is the last window background View painted, keyed by its size and color, which are all it depends on.
	background struct {
		key   string
		value string
	}
}

// filledLines holds fitted, painted body lines for one width and editor style.
type filledLines struct {
	width int
	style string
	prev  map[string]string
	cur   map[string]string
}

// windowLineCache holds one window's cached rows under a single context
// fingerprint. A context change drops the whole map. The map is rebuilt fresh
// on every window render (see beginWindowRender + builder.commit) and holds
// exactly the rows rendered this frame, so it stays bounded at viewport size
// even across vertical scroll, where the BEAM re-emits a row at a new index and
// its old key would otherwise linger forever.
type windowLineCache struct {
	context        uint64
	residentGutter *protocol.ResidentGutterEntries
	rows           map[lineCacheKey]string
}

// lineCacheKey identifies a cached rendered row within a window context. The
// rowIndex is zero for position-independent rows and the actual index when
// cursorline, gutter, indent guides, or overlays make composition positional.
type lineCacheKey struct {
	rowID    uint64
	hash     uint32
	twist    uint8
	rowIndex int
	// line is the row's current source line when a gutter paints it.
	// A resident row can move to another line while its id, hash and rank stay the same.
	line  uint32
	hover [2]uint16
	// semantic digests the resident semantics this row reads: whether the cursorline is on it, the part of the
	// selection on it, its diagnostics and annotations, and its indent guide level. A semantic change elsewhere in the
	// window leaves the row's cached line valid.
	semantic uint64
}

func newLineCache() *lineCache {
	return &lineCache{windows: map[uint16]*windowLineCache{}}
}

// reset clears every cached line. It is the full-invalidation sink used by
// resize, structural commands, and keyframe resync (#2288 AC 2, AC 5).
func (c *lineCache) reset() {
	if c == nil {
		return
	}
	c.windows = map[uint16]*windowLineCache{}
}

// dropWindow removes one window's cached lines when the window goes away, so a
// closed split does not leak its row map for the life of the session.
func (c *lineCache) dropWindow(windowID uint16) {
	if c == nil {
		return
	}
	delete(c.windows, windowID)
}

// beginFill starts a frame of fillBody lines for one width and editor style. A different width or style drops every
// memoized line; otherwise the previous frame's lines stay available and this frame's start empty.
func (c *lineCache) beginFill(width int, style string) {
	if c == nil {
		return
	}
	if c.filled.width != width || c.filled.style != style {
		c.filled = filledLines{width: width, style: style, prev: map[string]string{}, cur: map[string]string{}}
		return
	}
	c.filled.prev, c.filled.cur = c.filled.cur, map[string]string{}
}

// filledLine returns the memoized painted form of raw for the frame beginFill started, or paints it with paint.
func (c *lineCache) filledLine(raw string, paint func(string) string) string {
	if c == nil || c.filled.cur == nil {
		return paint(raw)
	}
	if out, ok := c.filled.cur[raw]; ok {
		return out
	}
	out, ok := c.filled.prev[raw]
	if !ok {
		out = paint(raw)
	}
	c.filled.cur[raw] = out
	return out
}

// windowBackground returns the memoized background for key, or paints and keeps it.
func (c *lineCache) windowBackground(key string, paint func() string) string {
	if c == nil {
		return paint()
	}
	if c.background.key != key || c.background.value == "" {
		c.background.key = key
		c.background.value = paint()
	}
	return c.background.value
}

// resetCounters zeroes the per-compose hit/miss counters at the start of a
// compose so each frame reports only its own cache activity.
func (c *lineCache) resetCounters() {
	if c == nil {
		return
	}
	c.hits = 0
	c.misses = 0
}

// takeCounters returns the per-compose hit/miss counts gathered since the last
// resetCounters.
func (c *lineCache) takeCounters() (hits, misses uint64) {
	if c == nil {
		return 0, 0
	}
	return c.hits, c.misses
}

// windowRenderBuilder accumulates the lines rendered for a single window during
// one compose. It reads hits from the window's previous-frame map (prev) and
// writes every row it touches into a fresh map (next). commit swaps
// next in, so the stored map holds exactly the rows rendered this frame and can
// never grow past the viewport. Without this rebuild, vertical scroll (the BEAM
// re-emits a stable row at a shifted index) would keep adding new {id,hash,idx}
// keys while the old-index entries lingered for the life of the session.
type windowRenderBuilder struct {
	cache          *lineCache
	windowID       uint16
	context        uint64
	residentGutter *protocol.ResidentGutterEntries
	prev           map[lineCacheKey]string // previous frame's rows, read-only lookups
	next           map[lineCacheKey]string // this frame's rows, populated as we render
}

// beginWindowRender starts a fresh per-frame map for the window. It captures the
// prior map for lookups only when the context still matches; a context change
// means no prior line is reusable, so prev stays nil and every row misses.
func (c *lineCache) beginWindowRender(windowID uint16, context uint64, residentGutter *protocol.ResidentGutterEntries) *windowRenderBuilder {
	if c == nil {
		return nil
	}
	b := &windowRenderBuilder{
		cache:          c,
		windowID:       windowID,
		context:        context,
		residentGutter: residentGutter,
		next:           map[lineCacheKey]string{},
	}
	if entry, ok := c.windows[windowID]; ok && entry.context == context && entry.residentGutter == residentGutter {
		b.prev = entry.rows
	}
	return b
}

// lookup returns a previously cached rendered row for the key, or ("", false) on
// a miss. On a hit it also carries the line forward into this frame's map so the
// row survives the per-frame rebuild without recomposing.
func (b *windowRenderBuilder) lookup(key lineCacheKey) (string, bool) {
	if b == nil || b.prev == nil {
		return "", false
	}
	line, ok := b.prev[key]
	if ok {
		b.next[key] = line
	}
	return line, ok
}

// store records a freshly rendered row into this frame's map.
func (b *windowRenderBuilder) store(key lineCacheKey, line string) {
	if b == nil {
		return
	}
	b.next[key] = line
}

// commit swaps this frame's map in as the window's cache, discarding
// any prior-frame keys that were not rendered (and thus not carried forward).
// This is what keeps the map bounded at the rendered row count.
func (b *windowRenderBuilder) commit() {
	if b == nil || b.cache == nil {
		return
	}
	b.cache.windows[b.windowID] = &windowLineCache{context: b.context, residentGutter: b.residentGutter, rows: b.next}
}

// windowContextFingerprint folds every input that affects a window's row
// rendering EXCEPT the per-row text/spans/id/hash (which are the cache key)
// into one hash. Any change here invalidates the whole window's cached rows.
// It is deliberately conservative: it mixes in the full per-window overlay and
// chrome state, the global theme/background/width, and the placement geometry,
// so a cached line is reused only under byte-for-byte identical render inputs.
func (m Model) windowContextFingerprint(window protocol.WindowContent, width int, gutter protocol.Gutter, hasGutter bool) uint64 {
	h := fnv.New64a()
	writeUint := func(v uint64) {
		var buf [8]byte
		for i := 0; i < 8; i++ {
			buf[i] = byte(v >> (8 * i))
		}
		h.Write(buf[:])
	}
	writeStr := func(s string) {
		writeUint(uint64(len(s)))
		h.Write([]byte(s))
	}
	writeBool := func(b bool) {
		if b {
			writeUint(1)
		} else {
			writeUint(0)
		}
	}

	// Terminal/global render inputs.
	writeUint(uint64(uint32(width)))
	writeUint(uint64(m.bg))
	// The active palette is the source of every color the row render reads
	// (text, selection, search, diagnostic, gutter, indent guide). Fold its
	// identity in so a theme swap invalidates cached lines. paletteFingerprint
	// returns a stable digest of the palette's resolved colors.
	writeUint(m.paletteFingerprint())

	residentSemantics := m.residentSemanticsFor(window)

	// Per-window scroll and cursorline.
	writeUint(uint64(window.ScrollLeft))
	writeUint(uint64(m.presentationScrollEffectiveLeft(window)))
	if residentSemantics != nil {
		// What a resident row reads from the semantics is in its key (residentRowDigest); only window-wide settings
		// stay here, so an edit or a cursor move recomposes only the rows it changed.
		writeUint(uint64(residentSemantics.ContentEpoch()))
		writeUint(uint64(residentSemantics.TabWidth))
		writeUint(uint64(residentSemantics.ActiveGuideCol))
		writeUint(uint64(len(residentSemantics.GuideCols)))
		for _, col := range residentSemantics.GuideCols {
			writeUint(uint64(col))
		}
	} else {
		writeBool(window.Cursorline.Visible)
		if window.Scroll.Wrapped {
			writeUint(uint64(m.presentationPayloadStart(window)))
		}
		// Without resident semantics a row's overlays follow its offset from the visible top, which a hidden-list change moves.
		// Resident semantics name store indices, which the list never moves, so those rows stay cached.
		if store, ok := m.paintedStore(window.ID); ok {
			writeUint(store.Hidden().Digest())
		}
		writeUint(uint64(window.Cursorline.Row))
		writeUint(uint64(window.Cursorline.BG))
	}

	// Per-window overlays. These shift a row's background/foreground per
	// column, so any change recomposes the affected window's lines.
	if residentSemantics == nil {
		writeUint(uint64(window.Selection.Type))
		writeUint(uint64(window.Selection.StartRow))
		writeUint(uint64(window.Selection.StartCol))
		writeUint(uint64(window.Selection.EndRow))
		writeUint(uint64(window.Selection.EndCol))
		for _, hl := range window.Highlights {
			if hl.Kind == documentHighlightHover {
				break // Tracked separately on the row cache key.
			}
			writeUint(uint64(hl.Kind))
			writeUint(uint64(hl.StartRow))
			writeUint(uint64(hl.StartCol))
			writeUint(uint64(hl.EndRow))
			writeUint(uint64(hl.EndCol))
		}
		for _, match := range window.SearchMatches {
			writeUint(uint64(match.Row))
			writeUint(uint64(match.StartCol))
			writeUint(uint64(match.EndCol))
			writeBool(match.Current)
		}
		for _, diag := range window.Diagnostics {
			writeUint(uint64(diag.Severity))
			writeUint(uint64(diag.StartRow))
			writeUint(uint64(diag.StartCol))
			writeUint(uint64(diag.EndRow))
			writeUint(uint64(diag.EndCol))
		}
		for _, ann := range window.Annotations {
			writeUint(uint64(ann.Row))
			writeUint(uint64(ann.Kind))
			writeUint(uint64(ann.FG))
			writeUint(uint64(ann.BG))
			writeStr(ann.Text)
		}
	}

	// The cache compares immutable sparse gutter snapshots by identity. Their
	// per-frame display metadata and dense windowed entries are hashed here.
	writeBool(hasGutter)
	if hasGutter {
		writeUint(uint64(gutter.SignColWidth))
		writeUint(uint64(gutter.LineNumberWidth))
		writeUint(uint64(gutter.LineNumberStyle))
		writeUint(uint64(gutter.CursorLine))
		// A hidden-list change can move the row that presents the cursor line without changing that row.
		if store, ok := m.paintedStore(window.ID); ok {
			writeUint(uint64(store.ShownLine(int(gutter.CursorLine))))
		}
		writeUint(uint64(gutter.ContentHeight))
		writeUint(uint64(gutter.EntryCount()))
		if gutter.Resident == nil {
			for _, entry := range gutter.Entries {
				writeUint(uint64(entry.BufferLine))
				writeUint(uint64(entry.SignType))
				writeUint(uint64(entry.DisplayType))
				writeUint(uint64(entry.FoldEndLine))
				writeUint(uint64(entry.SignFG))
				writeStr(entry.SignText)
			}
		}
	}

	// Indent guides are indexed by row and column and change the rendered glyph
	// of whitespace cells, so fold their full identity in too.
	if residentSemantics == nil {
		if guides, ok := m.indentGuides[window.ID]; ok {
			writeUint(uint64(guides.TabWidth))
			writeUint(uint64(guides.ActiveGuideCol))
			for _, col := range guides.GuideCols {
				writeUint(uint64(col))
			}
			for _, level := range guides.IndentLevels {
				writeUint(uint64(level))
			}
		}
	}

	return h.Sum64()
}

// paletteFingerprint returns a stable digest of the active palette so any theme
// change invalidates cached lines. It hashes the raw color slots directly (the
// single source of every color the row render path resolves), sorted by slot so
// the digest is deterministic regardless of Go's map iteration order.
func (m Model) paletteFingerprint() uint64 {
	colors := m.activePalette.colors
	slots := make([]int, 0, len(colors))
	for slot := range colors {
		slots = append(slots, int(slot))
	}
	sort.Ints(slots)

	h := fnv.New64a()
	var buf [12]byte
	for _, slot := range slots {
		v := colors[byte(slot)]
		buf[0] = byte(slot)
		buf[1] = byte(v)
		buf[2] = byte(v >> 8)
		buf[3] = byte(v >> 16)
		buf[4] = byte(v >> 24)
		h.Write(buf[:5])
	}
	return h.Sum64()
}

// residentRowDigest folds everything a resident row's render reads from the window's semantics, at store index row:
// the cursorline (applyWindowOverlaysAt, cursorlineForRow), the selection, diagnostics and annotations on that row,
// and the row's indent guide level. Window-wide guide settings are in the context fingerprint.
func residentRowDigest(semantics *renderframe.ResidentSemantics, row uint32) uint64 {
	h := fnv.New64a()
	var buf [8]byte
	write := func(v uint64) {
		for i := range buf {
			buf[i] = byte(v >> (8 * i))
		}
		h.Write(buf[:])
	}
	const outside = ^uint64(0)
	edge := func(onEdge bool, col uint16) uint64 {
		if onEdge {
			return uint64(col)
		}
		return outside
	}

	if semantics.Cursorline.Present && semantics.Cursorline.Row == row {
		write(1)
		write(uint64(semantics.Cursorline.BG))
	} else {
		write(0)
	}

	selection := semantics.Selection
	if selection.Present && row >= selection.StartRow && row <= selection.EndRow {
		write(uint64(selection.Type))
		write(edge(row == selection.StartRow, selection.StartCol))
		write(edge(row == selection.EndRow, selection.EndCol))
	} else {
		write(outside)
	}

	for _, diagnostic := range semantics.RowDiagnostics(row) {
		write(uint64(diagnostic.Severity))
		write(edge(row == diagnostic.StartRow, diagnostic.StartCol))
		write(edge(row == diagnostic.EndRow, diagnostic.EndCol))
		if row < diagnostic.StartRow || row > diagnostic.EndRow {
			write(outside)
		}
	}
	write(outside)

	for _, annotation := range semantics.RowAnnotations(row) {
		write(uint64(annotation.Kind))
		write(uint64(annotation.FG))
		write(uint64(annotation.BG))
		write(uint64(len(annotation.Text)))
		h.Write([]byte(annotation.Text))
	}
	write(outside)

	if level, ok := semantics.GuideLevel(row); ok {
		write(uint64(level))
	} else {
		write(outside)
	}
	return h.Sum64()
}
