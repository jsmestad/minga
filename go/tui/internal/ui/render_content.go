package ui

import (
	"fmt"
	"image/color"
	"sort"
	"strings"

	"charm.land/lipgloss/v2"
	xansi "github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"github.com/rivo/uniseg"
)

// renderBody composes the resident source and conversation panes into one grid.
func (m Model) renderBody(gutterHits *[]gutterActHit) (string, *gitStatusHits, []string) {
	// The launchpad (#2689) takes over the editor region when the workspace has
	// zero buffers, exactly as the zero-windows path below takes over: its
	// content replaces window content, not overlays it.
	if state, ok := m.emptyState(); ok && state.Visible {
		lines, hits := m.withSelectedSidebar(m.renderEmptyState(state))
		return strings.Join(lines, "\n"), hits, nil
	}
	var lines []string
	if len(m.windows) > 0 || m.agentChatVisible() {
		lines = m.semanticLines(gutterHits)
	} else {
		// Startup/teardown still composes chrome over the empty semantic canvas.
		lines = m.withLegacyCursorline(nil)
	}
	lines, hits := m.withSelectedSidebar(m.withSplitSeparators(lines))
	filled := m.fillBody(lines)
	return strings.Join(filled, "\n"), hits, filled
}

func (m Model) semanticLines(gutterHits *[]gutterActHit) []string {
	// composedSemanticLines renders every window's rows exactly once. When no
	// window carries geometry it returns those same rendered lines as the
	// no-geometry fallback, so reuse them directly instead of re-rendering the
	// windows a second time (which would also double-count the line cache
	// hit/miss counters, #2288).
	lines, _ := m.composedSemanticLines(gutterHits)
	if len(lines) == 0 {
		return nil
	}
	return lines
}

func (m Model) composedSemanticLines(gutterHits *[]gutterActHit) ([]string, bool) {
	segmentsByRow := map[int][]semanticLineSegment{}
	fallback := make([]string, 0, len(m.windowOrder))
	maxRow := 0
	hasGeometry := false
	add := func(rect uiRect, lines []string) {
		for offset, line := range lines {
			row := rect.Y + offset
			if row < 0 {
				continue
			}
			segmentsByRow[row] = append(segmentsByRow[row], semanticLineSegment{col: rect.X, text: line})
			maxRow = max(maxRow, row+1)
		}
	}
	if chat, ok := m.agentChat(); ok && chat.Visible {
		if parent := m.parentAgentBody(); parent.Width > 0 && parent.Height > 0 {
			hasGeometry = true
			add(parent, m.renderAgentChatInRect(chat, parent.Width, parent.Height))
		}
		if panes := m.subagentPeek().Panes; len(panes) != 0 {
			child := m.peekBodyRect(panes[0].PeekRect)
			add(child, m.renderSubagentPeek(panes[0], child.Width, child.Height))
		}
	}
	for _, id := range m.windowOrder {
		if id == protocol.AgentPromptWindowID {
			continue // The composer draws these rows inside its own aperture.
		}
		window := m.windows[id]
		if review, exists := m.taskReviews[id]; exists {
			if frame, ok := m.reviewFrameRect(window); ok {
				hasGeometry = true
				m.addTaskReviewBody(window, review, frame, add)
				m.addReviewFrame(window, frame, add)
			}
			continue // Never paint the old text representation under Review.
		}
		placement, ok := m.semanticWindowPlacement(window)
		if !ok {
			fallback = append(fallback, m.renderWindowRows(window)...)
			continue
		}
		hasGeometry = true
		if frame, ok := m.reviewFrameRect(window); ok {
			m.addReviewFrame(window, frame, add)
		} else if label := m.windowLabelRect(window); label.Width > 0 {
			// Align the ink to the committed text column. The whole reserved row
			// (including this gutter-width inset) remains a focus target.
			col := max(label.X, m.layout.grid.X+int(window.Geometry.TextRect.Col))
			width := label.Width - (col - label.X)
			if width > 0 {
				row := label.Y - m.layout.body.Y
				line := m.paneLabel(window, width)
				segmentsByRow[row] = append(segmentsByRow[row], semanticLineSegment{col: col - m.layout.body.X, text: line})
				maxRow = max(maxRow, row+1)
			}
		}
		rendered := m.renderWindowRowsWithHits(window, m.layout.body.X+placement.col, m.layout.body.Y+placement.row, gutterHits)
		add(uiRect{X: placement.col, Y: placement.row}, rendered)
	}
	if !hasGeometry {
		return fallback, false
	}
	headHeight := max(maxRow, m.bodyHeight())
	lines := make([]string, headHeight)
	for row, segments := range segmentsByRow {
		sort.SliceStable(segments, func(i, j int) bool { return segments[i].col < segments[j].col })
		lines[row] = composeSemanticLine(segments)
	}
	if len(fallback) > 0 {
		lines = append(lines, fallback...)
	}
	return lines, true
}

type semanticLineSegment struct {
	col  int
	text string
}

type semanticWindowPlacement struct {
	row    int
	col    int
	width  int
	height int
}

func composeSemanticLine(segments []semanticLineSegment) string {
	var builder strings.Builder
	visibleCol := 0
	for _, segment := range segments {
		if segment.col > visibleCol {
			builder.WriteString(strings.Repeat(" ", segment.col-visibleCol))
			visibleCol = segment.col
		}
		builder.WriteString(segment.text)
		visibleCol += displayWidth(xansi.Strip(segment.text))
	}
	return builder.String()
}

func (m Model) semanticWindowPlacement(window protocol.WindowContent) (semanticWindowPlacement, bool) {
	if !window.GeometrySet {
		return semanticWindowPlacement{}, false
	}
	rect := window.Geometry.ContentRect
	if rect == (protocol.Rect{}) {
		rect = window.Geometry.TotalRect
	}
	if rect == (protocol.Rect{}) {
		return semanticWindowPlacement{}, false
	}
	screen := m.layout.body.screenRect(rect)
	row, col := int(rect.Row), int(rect.Col)
	return semanticWindowPlacement{row: row, col: col, width: screen.Width, height: screen.Height}, true
}

func (m Model) leftChromeWidth(sidebar *protocol.Sidebar, hasMetadata bool) int {
	if !hasMetadata || (sidebar != nil && sidebar.SemanticKind == "file_tree") {
		if tree, _ := m.fileTree(); tree.Visible && tree.Width > 0 && m.width >= 50 {
			return fileTreeWidth(m.width, tree) // The separator occupies the last tree column.
		}
		return 0
	}
	if sidebar == nil || sidebar.SemanticKind == "observatory" || m.width < 60 {
		return 0
	}
	if sidebar.SemanticKind == "git_status" {
		if _, ok := m.gitStatus(); !ok {
			return 0
		}
	}
	width := min(max(int(sidebar.PreferredWidth), 18), max(m.width/4, 18))
	return width + 1 // Git and extension panels draw a separate border column.
}

func fileTreeWidth(totalWidth int, tree protocol.FileTree) int {
	desired := 24
	if tree.Width > 0 {
		desired = int(tree.Width)
	}
	maxWidth := max(totalWidth-1, 1)
	return min(max(desired, 1), maxWidth)
}

// windowVisibleRowCount is the number of rows that show: every presentation bound, clamp and extent counts these.
// Only an unwrapped resident store hides rows, so for every other store it is the row count.
func (m Model) windowVisibleRowCount(window protocol.WindowContent) int {
	if store, ok := m.paintedStore(window.ID); ok {
		return store.visibleCount()
	}
	return len(window.Rows)
}

// windowRow returns the row at a store index.
func (m Model) windowRow(window protocol.WindowContent, index int) (protocol.WindowRow, bool) {
	if store, ok := m.residentRows[window.ID]; ok {
		return store.get(index)
	}
	if index < 0 || index >= len(window.Rows) {
		return protocol.WindowRow{}, false
	}
	return window.Rows[index], true
}

// presentedRows holds rows that show, from a visible top: rows[i] is at visible rank top+i, and indices[i] is its store index.
type presentedRows struct {
	top     int
	rows    []protocol.WindowRow
	indices []int
	hidden  hiddenRows
}

// row returns the row that shows offset rows below the top.
func (p presentedRows) row(offset int) (protocol.WindowRow, bool) {
	if offset < 0 || offset >= len(p.rows) {
		return protocol.WindowRow{}, false
	}
	return p.rows[offset], true
}

// index returns the store index of the row offset rows below the top.
// Past the last row it continues the store's indices, which name no row.
func (p presentedRows) index(offset int) int {
	if offset >= 0 && offset < len(p.indices) {
		return p.indices[offset]
	}
	return p.hidden.indexOf(p.top + offset)
}

// windowVisibleRows returns up to count rows that show from a visible rank.
// A resident store fetches each run of consecutive visible rows with one descent, so painting never descends the store per row or visits a hidden row.
func (m Model) windowVisibleRows(window protocol.WindowContent, top, count int) presentedRows {
	if store, ok := m.paintedStore(window.ID); ok {
		rows, indices := store.visibleRows(top, count)
		return presentedRows{top: top, rows: rows, indices: indices, hidden: store.hidden}
	}
	start := max(top, 0)
	end := min(start+max(count, 0), len(window.Rows))
	if start >= end {
		return presentedRows{top: top}
	}
	indices := make([]int, 0, end-start)
	for index := start; index < end; index++ {
		indices = append(indices, index)
	}
	return presentedRows{top: start, rows: window.Rows[start:end], indices: indices}
}

// windowVisibleRow returns the row at a visible rank with its store index.
func (m Model) windowVisibleRow(window protocol.WindowContent, rank int) (protocol.WindowRow, int, bool) {
	painted := m.windowVisibleRows(window, rank, 1)
	row, ok := painted.row(0)
	return row, painted.index(0), ok
}

// windowResident reports whether the window's rows form a complete resident store.
func (m Model) windowResident(window protocol.WindowContent) bool {
	store, ok := m.residentRows[window.ID]
	return ok && store.complete()
}

func (m Model) renderWindowRows(window protocol.WindowContent) []string {
	return m.renderWindowRowsWithHits(window, 0, 0, nil)
}

func (m Model) renderWindowRowsWithHits(window protocol.WindowContent, x, y int, gutterHits *[]gutterActHit) []string {
	gutter, hasGutter := m.windowGutter(window.ID)
	cursor := wireGutterCursor(gutter)
	if store, ok := m.paintedStore(window.ID); ok {
		// The gutter names the cursor's source line; a line whose row is hidden shows on the row that presents it.
		cursor.row = uint32(store.shownLine(int(cursor.line)))
	}
	width, height := m.windowRenderDimensions(window, hasGutter, gutter)
	if width == 0 || height == 0 {
		return nil
	}
	sourceStart := m.presentationSourceStart(window, height)
	width, margin, sb := m.windowRowComposition(window, width, height, sourceStart)
	blankMargin, marginPrefix := "", ""
	if margin > 0 && !sb.active {
		blankMargin = lipgloss.NewStyle().Background(m.editorBackground()).Render(strings.Repeat(" ", margin))
	}
	if margin > scrollbarCells && sb.active {
		marginPrefix = lipgloss.NewStyle().Background(m.editorBackground()).Render(strings.Repeat(" ", margin-scrollbarCells))
	}
	// Composed-line cache (#2288): a row that arrived as a ref (unchanged
	// content_hash) under an unchanged window render context reuses its
	// previously composed line instead of re-running the lipgloss tree. The
	// context fingerprint folds in every non-row input (scroll, overlays,
	// gutter, indent guides, theme, width), so a cached line is only ever
	// returned when it is byte-identical to a fresh compose (AC 4). The cache is
	// a pointer field, so this value-receiver method still mutates its counters.
	context := m.windowContextFingerprint(window, width, gutter, hasGutter)
	// The cache map is rebuilt fresh each frame: the builder reads hits from the
	// prior map and writes every row it touches (hit or miss) into a new map,
	// committed at the end. This keeps the window's map at the rendered row count
	// instead of accumulating an entry per (row_id, hash, index) ever seen, which
	// would grow without bound under vertical scroll.
	builder := m.lineCache.beginWindowRender(window.ID, context, gutter.Resident)
	overscanBefore := m.presentationPayloadStart(window)
	lines := make([]string, 0, height)
	if semantics := m.residentSemanticsFor(window); semantics == nil {
		m.renderWork.decorationVisits += len(window.SearchMatches) + len(window.Diagnostics) + len(window.Highlights) + len(window.Annotations)
		if window.SelectionSet {
			m.renderWork.decorationVisits++
		}
	}
	contentWidth := windowTextWidth(width, gutter)
	gutterWidth := gutterRenderWidth(gutter)
	trackFolds := gutterHits != nil && window.AccessibilityGeneration != 0
	resident := m.windowResident(window)
	// sourceStart and overscanBefore are visible ranks; each painted row also carries its store index.
	// One extra row covers the cursor diagnostic's look at the next row that shows.
	painted := m.windowVisibleRows(window, sourceStart, height+1)
	for rowIndex := 0; rowIndex < height; rowIndex++ {
		m.renderWork.editorRowVisits++
		trailing := blankMargin
		if sb.active {
			trailing = marginPrefix + m.renderScrollbarCell(rowIndex, sb)
		}
		// Store-indexed semantics, gutter and cache keys use sourceRowIndex.
		// Rows the BEAM numbers from the visible top (legacy overlays, hover) use contentRowIndex.
		sourceRowIndex := painted.index(rowIndex)
		contentRowIndex := m.committedContentRow(window.ID, sourceRowIndex, sourceStart+rowIndex-overscanBefore, overscanBefore)
		row, hasRow := painted.row(rowIndex)
		var twist gutterTwist
		var reviewMark protocol.GutterReviewMarkKind
		var entry protocol.GutterEntry
		var hasEntry bool
		if hasGutter && gutterWidth > 0 {
			if trackFolds {
				entry, hasEntry = presentedGutterEntry(resident, gutter, sourceRowIndex, row, hasRow)
			}
			if hasRow {
				reviewMark = gutter.ReviewMarks[row.ID]
				twist = gutterTwistAt(gutter.Authorship, row, rowIndex, painted.rows[:min(height, len(painted.rows))])
			}
			// During a fold reveal each target names the row painted here, so a press acts on the row the user saw.
			if gutterHits != nil {
				if twist.ink != 0 {
					*gutterHits = append(*gutterHits, gutterActHit{
						x: x + gutterWidth - 1, y: y + rowIndex, glyph: gutterTwistVariant(twist.ink).Token().Glyph,
						window: window.ID, revision: gutter.Authorship.Revision, head: twist.head, authored: true,
					})
				}
				if hasEntry && gutter.SignColWidth > gutterSignCells && gutterFoldGlyph(entry) != "" {
					// An open fold off the cursor row keeps its click target on the blank cell its mark leaves.
					glyph := gutterFoldMark(entry, cursor)
					if glyph == "" {
						glyph = " "
					}
					*gutterHits = append(*gutterHits, gutterActHit{
						x: x + gutterFoldCell(gutter), y: y + rowIndex, glyph: glyph,
						window: window.ID, revision: window.AccessibilityGeneration, foldLine: entry.BufferLine,
					})
				}
			}
		}
		key, cacheable := m.lineCacheKeyFor(window, row, sourceRowIndex)
		key.twist = twist.ink
		key.review = reviewMark
		if semantics := m.residentSemanticsFor(window); semantics != nil {
			key.semantic = residentRowDigest(semantics, uint32(sourceRowIndex))
		}
		if m.foldMotion.animates(window.ID) && sourceRowIndex == m.foldMotion.header() {
			// A fading header keeps its row's identity while its colours change every frame.
			cacheable = false
		}
		hover := hoverHighlightAt(window.Highlights, contentRowIndex)
		if len(hover) == 1 {
			key.hover = [2]uint16{hover[0].StartCol, hover[0].EndCol}
		} else if len(hover) > 1 {
			// Inlays can split one source range. Retain the other rows' cache entries.
			cacheable = false
		}
		diagnostic := ""
		if hasRow && gutter.Active && gutter.CursorDiagnostic != "" && row.BufferLine == cursor.row &&
			(row.Kind == protocol.WindowRowNormal || row.Kind == protocol.WindowRowFoldStart || row.Kind == protocol.WindowRowWrapContinuation) {
			next, ok := painted.row(rowIndex + 1)
			if !ok || next.Kind != protocol.WindowRowWrapContinuation || next.BufferLine != row.BufferLine {
				diagnostic = gutter.CursorDiagnostic
				// A cursor diagnostic can change while this row's text is unchanged.
				cacheable = false
			}
		}
		if cacheable {
			if cached, ok := builder.lookup(key); ok {
				m.lineCache.hits++
				lines = append(lines, cached+trailing)
				continue
			}
		}

		cursorline, cursorlineBG := m.cursorlineForRow(window, sourceRowIndex, contentRowIndex)
		if hasRow {
			row, _ = m.foldHeaderRow(window.ID, sourceRowIndex, row, cursorline, cursorlineBG)
		}
		gutterText := ""
		if hasGutter && gutterWidth > 0 {
			if !trackFolds {
				entry, hasEntry = presentedGutterEntry(resident, gutter, sourceRowIndex, row, hasRow)
			}
			gutterText = m.renderGutterEntry(gutter, cursor, entry, hasEntry, twist.ink, reviewMark, cursorline, cursorlineBG)
		}

		var content string
		if hasRow {
			content = m.renderRowAt(window, row, sourceRowIndex, contentRowIndex, contentWidth, cursorline, cursorlineBG, hover, diagnostic)
		} else {
			content = m.renderTildeRow(contentWidth, cursorline, cursorlineBG)
		}
		line := lipgloss.JoinHorizontal(lipgloss.Top, gutterText, content)
		if cacheable {
			m.lineCache.misses++
			m.renderWork.rowsComposed++
			builder.store(key, line)
		}
		lines = append(lines, line+trailing)
	}
	builder.commit()
	return lines
}

// lineCacheKeyFor returns the cache key for a window row and whether the row is
// cacheable. Only body rows with a stable wire identity (row_id and
// content_hash both set) are cached; tilde fill rows past the content and rows
// without an identity (e.g. synthesized in tests) always recompose so the cache
// never keys on a degenerate identity.
func (m Model) presentationSourceStart(window protocol.WindowContent, height int) int {
	if !window.ScrollSet {
		return 0
	}
	if window.Scroll.Wrapped {
		start := m.presentationPayloadStart(window)
		if window.WrappedResidentRows {
			if scroll, ok := m.localPresentation.scrolls[window.ID]; ok && scroll.keysMatch(window.Scroll) {
				start += scroll.rowOffset
			}
			return clampInt(start, 0, m.wrappedResidentMaxTop(window))
		}
		return start
	}
	if bounds, ok := m.unwrappedResidentScroll(window); ok {
		offset := 0
		if scroll, ok := m.localPresentation.scrolls[window.ID]; ok && scroll.keysMatch(window.Scroll) {
			offset = scroll.rowOffset
		}
		return bounds.top(offset)
	}
	before, _ := m.presentationPayloadOverscanBounds(window, height)
	// Scroll-past-end: the last line of text can reach the top of the
	// viewport (documentLastTop). Rows past the document end render as
	// tilde fills.
	maxStart := max(m.documentLastTop(window), before)
	if !m.windowCoversDocument(window) {
		maxStart = max(m.windowVisibleRowCount(window)-height, 0)
	}
	start := min(before, maxStart)
	if scroll, ok := m.localPresentation.scrolls[window.ID]; ok && scroll.keysMatch(window.Scroll) {
		start += scroll.rowOffset
	}
	return min(max(start, 0), maxStart)
}

// wrappedResidentMaxTop is the last visual rank local motion may bring to the top of a wrapped resident store: the first
// screen row of the last line of text (documentLastTop). A committed anchor further down, which following the cursor
// can leave in a short pane, stays where the BEAM put it.
func (m Model) wrappedResidentMaxTop(window protocol.WindowContent) int {
	return max(m.documentLastTop(window), m.presentationPayloadStart(window))
}

// documentLastTop is the last visible rank local motion may bring to the top of a pane whose rows hold the whole
// document. Like Neovim, Zed and VS Code, a scroll may go past the end until the row that carries the last line of text
// is the top row, with wrap on or off (lastTextLineRank); when the rows from there to the end do not fit the pane, it
// goes on until the last row is on the bottom row. The BEAM stops a scroll at the same row (Viewport.last_scroll_top/3),
// so its echo never moves the view.
func (m Model) documentLastTop(window protocol.WindowContent) int {
	count := m.windowVisibleRowCount(window)
	return max(m.lastTextLineRank(window), max(count-int(window.Geometry.ViewportRows), 0))
}

// lastTextLineRank is the visible rank of the row that carries the document's last line of text, in a pane whose rows
// hold the whole document. A newline at the end of a document ends its last line instead of starting another, as in
// Neovim, though the pane still shows the empty line after it. So when the last line's own row is empty and a line comes
// before it, that line is the last line of text, as RenderSnapshot.last_text_line/1 decides on the BEAM.
func (m Model) lastTextLineRank(window protocol.WindowContent) int {
	count := m.windowVisibleRowCount(window)
	if store, ok := m.paintedStore(window.ID); ok && store.complete() {
		return store.lastTextLineRank()
	}
	// A windowed payload carries ordered buffer lines, so the last line's row and the row that shows the line before it
	// are at its end. That row is the line's own, or the header of a closed fold that ends on it: the payload covers
	// the end of the document, so a header followed directly by the last line's row folds every line between them.
	last := int(window.Geometry.TotalLines) - 1
	lastIndex, previousIndex := -1, -1
scan:
	for index := count - 1; index >= 0; index-- {
		row, ok := m.windowRow(window, index)
		if !ok || int(row.BufferLine) > last {
			break
		}
		if row.Kind != protocol.WindowRowNormal && row.Kind != protocol.WindowRowFoldStart {
			continue
		}
		switch {
		case int(row.BufferLine) == last:
			lastIndex = index
		case lastIndex >= 0 && (int(row.BufferLine) == last-1 || row.Kind == protocol.WindowRowFoldStart):
			previousIndex = index
			break scan
		default:
			break scan
		}
	}
	if lastIndex < 0 {
		return max(count-1, 0)
	}
	if row, _ := m.windowRow(window, lastIndex); last > 0 && row.Text == "" && previousIndex >= 0 {
		return previousIndex
	}
	return lastIndex
}

// residentScroll holds the local scroll bounds of an unwrapped resident store, in visible ranks.
type residentScroll struct {
	// anchor is the visible rank of the committed anchor in the current store.
	anchor int
	// maxTop is the last top local motion may reach: scroll-past-end lets the last line of text come to the top.
	maxTop int
}

// top applies a pending local row offset to the committed anchor.
// The offset is relative to the anchor's rank, so a commit that moves rows above the anchor re-bases it.
// A committed anchor past maxTop still paints where the BEAM put it.
func (r residentScroll) top(offset int) int {
	return clampInt(r.anchor+offset, 0, max(r.maxTop, r.anchor))
}

// unwrappedResidentScroll returns the local scroll bounds of an unwrapped resident store.
// It reports false for every other store, which keeps its own bounds.
func (m Model) unwrappedResidentScroll(window protocol.WindowContent) (residentScroll, bool) {
	store, ok := m.paintedStore(window.ID)
	if !ok || store.mode != residentMode || !window.ScrollSet {
		return residentScroll{}, false
	}
	return residentScroll{anchor: m.presentationPayloadStart(window), maxTop: m.documentLastTop(window)}, true
}

func scrollOverscanBefore(scroll protocol.ScrollPresentation) int {
	if scroll.VisibleStartLine <= scroll.OverscanStartLine {
		return 0
	}
	return int(scroll.VisibleStartLine - scroll.OverscanStartLine)
}

func scrollOverscanAfter(scroll protocol.ScrollPresentation) int {
	if scroll.OverscanEndLine <= scroll.VisibleEndLine {
		return 0
	}
	return int(scroll.OverscanEndLine - scroll.VisibleEndLine)
}

// presentationScrollRowBounds returns the inclusive min/max local row offset for
// a wheel scroll. A resident window (its row payload spans the whole document,
// #2653) clamps to document bounds, so a fast fling scrolls continuously to
// either end and never starves at an overscan edge (#2671, AC1). A windowed
// window (residence-off or over-threshold) keeps the overscan-payload clamp
// unchanged, so those configs stay byte-identical (AC4). When the payload
// already covers the document the two are equal; the split clamps resident
// scrolling against the authoritative document extent rather than a windowing
// concept that no longer applies.
func (m Model) presentationScrollRowBounds(window protocol.WindowContent, visibleRows int) (before int, after int) {
	if m.windowCoversDocument(window) {
		return m.presentationDocumentRowBounds(window, visibleRows)
	}
	return m.presentationPayloadOverscanBounds(window, visibleRows)
}

// windowCoversDocument reports whether the row payload spans the whole
// document, i.e. the store holds every laid-out row (full-document residence).
// A complete resident store holds every row by construction.
// A windowed payload reports this by anchoring the overscan range at line 0 and
// extending it to (or past) the document's total line count. The row-count check
// verifies the payload actually delivers those lines: a truncated or stale frame
// that still advertises full coverage degrades to the windowed overscan clamp
// instead of promising document rows it does not hold.
func (m Model) windowCoversDocument(window protocol.WindowContent) bool {
	if !window.ScrollSet || !window.GeometrySet {
		return false
	}
	if store, ok := m.residentRows[window.ID]; ok && store.complete() {
		return true
	}
	if window.Geometry.TotalLines == 0 {
		return false
	}
	return window.Scroll.OverscanStartLine == 0 &&
		window.Scroll.OverscanEndLine >= window.Geometry.TotalLines &&
		m.windowVisibleRowCount(window) >= int(window.Geometry.TotalLines)
}

// presentationDocumentRowBounds clamps the local offset to a windowed payload that covers the document.
// Scroll-past-end: the last line of text can reach the top of the viewport
// (documentLastTop), so the max forward offset runs to it rather than to the
// last full page. Rows past the document end render as tilde fills.
func (m Model) presentationDocumentRowBounds(window protocol.WindowContent, visibleRows int) (before int, after int) {
	before = m.presentationPayloadStart(window)
	return before, max(m.documentLastTop(window)-before, 0)
}

func (m Model) presentationPayloadOverscanBounds(window protocol.WindowContent, visibleRows int) (before int, after int) {
	before = m.presentationPayloadStart(window)
	if visibleRows > 0 {
		return before, max(m.windowVisibleRowCount(window)-visibleRows-before, 0)
	}
	return before, scrollOverscanAfter(window.Scroll)
}

func (m Model) presentationPayloadStart(window protocol.WindowContent) int {
	if !window.ScrollSet {
		return 0
	}
	if store, ok := m.paintedStore(window.ID); ok {
		if store.mode == residentWrappedMode {
			anchor, _ := store.anchorRank(window.Scroll)
			return anchor
		}
		// The anchor is a store index; presentation counts visible ranks.
		anchor := store.lowerBoundBufferLine(window.Scroll.AnchorTop) + int(window.Scroll.AnchorVisualRowOffset)
		if anchor < store.count() {
			return store.hidden.rankAtOrAfter(anchor)
		}
		visible := store.lowerBoundBufferLine(window.Scroll.VisibleStartLine)
		if visible < store.count() {
			return store.hidden.rankAtOrAfter(visible)
		}
	}
	return scrollOverscanBefore(window.Scroll)
}

func (m Model) windowRenderDimensions(window protocol.WindowContent, hasGutter bool, gutter protocol.Gutter) (width int, height int) {
	height = m.windowVisibleRowCount(window)
	availableRows := m.bodyHeight()
	width = m.layout.body.Width
	if placement, ok := m.semanticWindowPlacement(window); ok {
		return placement.width, placement.height
	} else if window.GeometrySet && window.Geometry.ViewportRows > 0 {
		height = int(window.Geometry.ViewportRows)
	} else if hasGutter && gutter.ContentHeight > 0 {
		height = int(gutter.ContentHeight)
	} else if len(m.windowOrder) <= 1 {
		height = max(height, availableRows)
	}
	return width, min(height, availableRows)
}

// scrollbarCells is the width of the window scrollbar, in editor cells.
const scrollbarCells = 1

// windowRowComposition honors an authored trailing margin without reserving a second scrollbar cell.
func (m Model) windowRowComposition(window protocol.WindowContent, paneWidth, viewportHeight, sourceStart int) (width, margin int, sb scrollbarState) {
	sb = m.computeScrollbar(window, viewportHeight, sourceStart)
	if paneWidth <= 1 {
		sb.active = false
		return max(paneWidth, 1), 0, sb
	}
	if window.GeometrySet && window.Geometry.ContentRect.Width > 0 && window.Geometry.TextRect.Width > 0 {
		contentRight := int(window.Geometry.ContentRect.Col) + int(window.Geometry.ContentRect.Width)
		textRight := int(window.Geometry.TextRect.Col) + int(window.Geometry.TextRect.Width)
		margin = min(max(contentRight-textRight, 0), paneWidth-1)
	}
	if margin == 0 && sb.active {
		margin = scrollbarCells
	}
	return paneWidth - margin, margin, sb
}

func windowTextWidth(rowWidth int, gutter protocol.Gutter) int {
	return max(rowWidth-gutterRenderWidth(gutter), 1)
}

func presentationVisibleRows(window protocol.WindowContent) int {
	if window.GeometrySet {
		if window.Geometry.ViewportRows > 0 {
			return int(window.Geometry.ViewportRows)
		}
		if window.Geometry.TextRect.Height > 0 {
			return int(window.Geometry.TextRect.Height)
		}
		if window.Geometry.ContentRect.Height > 0 {
			return int(window.Geometry.ContentRect.Height)
		}
	}
	return 0
}

// scrollbarState describes the position and size of the proportional scrollbar
// indicator in the viewport margin. When active is false no scrollbar is drawn.
type scrollbarState struct {
	active   bool
	thumbTop int
	thumbBot int // exclusive
}

// computeScrollbar derives scrollbar geometry from the window's pane geometry
// and scroll presentation. The scrollbar is active only when total content
// exceeds the rendered viewport height.
func (m Model) computeScrollbar(window protocol.WindowContent, viewportHeight, sourceStart int) scrollbarState {
	if !window.GeometrySet || viewportHeight <= 0 {
		return scrollbarState{}
	}
	if window.Scroll.Wrapped {
		if !window.WrappedResidentRows {
			// The payload-relative anchor is not a document position.
			return scrollbarState{}
		}
		total := int(window.Geometry.TotalVisualRows)
		if total <= viewportHeight {
			return scrollbarState{}
		}
		// The view may scroll past the end of the file, so the thumb travels with the top over every row and stops at
		// the bottom of the track.
		thumbSize := max(viewportHeight*viewportHeight/total, 1)
		thumbTop := min(sourceStart*viewportHeight/total, viewportHeight-thumbSize)
		return scrollbarState{active: true, thumbTop: thumbTop, thumbBot: thumbTop + thumbSize}
	}
	totalRows := int(window.Geometry.TotalLines)
	scrollTop := int(window.Geometry.ViewportTop)
	if store, ok := m.paintedStore(window.ID); ok && store.mode == residentMode {
		// A closed fold hides rows of a resident store, so its extent and position are visible ranks.
		totalRows, scrollTop = store.visibleCount(), store.hidden.rankAtOrAfter(store.lowerBoundBufferLine(window.Geometry.ViewportTop))
		if window.ScrollSet {
			scrollTop = m.presentationPayloadStart(window)
		}
	} else if window.ScrollSet {
		scrollTop = int(window.Scroll.VisibleStartLine)
	}
	if totalRows <= viewportHeight {
		return scrollbarState{}
	}
	thumbSize := max(viewportHeight*viewportHeight/totalRows, 1)
	thumbPos := scrollTop * viewportHeight / totalRows
	thumbPos = min(thumbPos, viewportHeight-thumbSize)
	return scrollbarState{
		active:   true,
		thumbTop: thumbPos,
		thumbBot: thumbPos + thumbSize,
	}
}

func (m Model) renderScrollbarCell(rowIndex int, sb scrollbarState) string {
	bg := m.editorBackground()
	if rowIndex >= sb.thumbTop && rowIndex < sb.thumbBot {
		return lipgloss.NewStyle().Foreground(m.palette().Muted()).Background(bg).Render("▐")
	}
	return lipgloss.NewStyle().Foreground(m.palette().GutterText()).Background(bg).Render(" ")
}

func (m Model) presentationScrollEffectiveLeft(window protocol.WindowContent) int {
	scrollLeft := int(window.ScrollLeft)
	scroll, ok := m.localPresentation.scrolls[window.ID]
	if !ok || !scroll.keysMatch(window.Scroll) {
		return scrollLeft
	}
	return max(scrollLeft+m.presentationColumnOffset(scroll.colOffset), 0)
}

func (m Model) presentationColumnOffset(offset int) int {
	// While selection owns the pointer, paint and hit-testing use the same
	// committed column. Pending wheel intents still reconcile behind it.
	if m.textDrag != nil {
		return 0
	}
	return offset
}

func (m Model) lineCacheKeyFor(window protocol.WindowContent, row protocol.WindowRow, rowIndex int) (lineCacheKey, bool) {
	if row.ID == 0 || row.ContentHash == 0 {
		return lineCacheKey{}, false
	}
	position := 0
	_, hasGutter := m.gutters[window.ID]
	_, hasIndentGuides := m.indentGuides[window.ID]
	if m.residentSemanticsFor(window) != nil || hasGutter || hasIndentGuides || window.Cursorline.Visible || window.SelectionSet || window.SearchSet || window.DiagnosticsSet || window.HighlightsSet || window.AnnotationsSet {
		position = rowIndex
	}
	key := lineCacheKey{rowID: row.ID, hash: row.ContentHash, rowIndex: position}
	if hasGutter {
		key.line = row.BufferLine
	}
	return key, true
}

func (m Model) renderTildeRow(width int, cursorline bool, cursorlineBG uint32) string {
	style := m.editorStyle().Width(width).Foreground(m.palette().GutterText())
	if cursorline && cursorlineBG != 0 {
		style = style.Background(lipgloss.Color(fmt.Sprintf("#%06X", cursorlineBG)))
	}
	return style.Render(fit("~", width))
}

func (m Model) renderRow(window protocol.WindowContent, row protocol.WindowRow, rowIndex int, width int, cursorline bool, cursorlineBG uint32) string {
	return m.renderRowAt(window, row, rowIndex, rowIndex, width, cursorline, cursorlineBG, hoverHighlightAt(window.Highlights, rowIndex), "")
}

func (m Model) renderRowAt(window protocol.WindowContent, row protocol.WindowRow, sourceRowIndex int, contentRowIndex int, width int, cursorline bool, cursorlineBG uint32, hover []protocol.DocumentHighlight, diagnostic string) string {
	base := m.editorStyle().Width(width)
	if cursorline && cursorlineBG != 0 {
		base = base.Background(lipgloss.Color(fmt.Sprintf("#%06X", cursorlineBG)))
	}

	var builder strings.Builder
	scrollLeft := m.presentationScrollEffectiveLeft(window)
	scrollRight := scrollLeft + width
	col := 0
	for graphemes := uniseg.NewGraphemes(row.Text); col < scrollRight && graphemes.Next(); {
		text := graphemes.Str()
		spanWidth := displayWidth(text)
		end := col + spanWidth
		if end <= scrollLeft {
			col = end
			continue
		}
		span := spanAt(row.Spans, uint16(col))
		style := m.styleForEditorSpan(span)
		if cursorline && span.BG == 0 && cursorlineBG != 0 {
			style = style.Background(lipgloss.Color(fmt.Sprintf("#%06X", cursorlineBG)))
		}
		for len(hover) > 0 && int(hover[0].EndCol) <= col {
			hover = hover[1:]
		}
		if len(hover) > 0 && spanWidth > 0 && int(hover[0].StartCol) <= col {
			// Invert the existing ink and surface instead of combining syntax ink with a new background.
			style = style.Reverse(true)
		}
		style = m.applyWindowOverlaysAt(style, window, sourceRowIndex, contentRowIndex, col)
		style, text = m.applyIndentGuide(window, style, sourceRowIndex, contentRowIndex, col, text)
		if col < scrollLeft || end > scrollRight {
			// The terminal cannot draw part of a wide grapheme. Keep its
			// visible cells blank, rather than shifting the following text.
			text = strings.Repeat(" ", min(end, scrollRight)-max(col, scrollLeft))
		}
		builder.WriteString(renderCell(style, text))
		col = end
	}
	textEndVisible := col >= scrollLeft
	// A span's background covers its whole column range, including columns past the row
	// text (for example a Diff Review line tint), so paint those cells as blanks.
	for ; col < scrollRight; col++ {
		span := spanAt(row.Spans, uint16(col))
		if span.BG == 0 {
			break
		}
		if col >= scrollLeft {
			builder.WriteString(m.styleForEditorSpan(span).Render(" "))
		}
	}
	if col < scrollRight {
		if diagnostic != "" && textEndVisible {
			ink := base.Width(0).Italic(true)
			builder.WriteString(ink.Render(gap(spaceXL) + diagnostic))
		}
		if annotation := m.renderRowAnnotationsAt(window, sourceRowIndex, contentRowIndex); annotation != "" {
			builder.WriteString(annotation)
		}
	}
	return base.Render(fitStyled(builder.String(), width))
}

func (m Model) applyWindowOverlays(style lipgloss.Style, window protocol.WindowContent, rowIndex int, col int) lipgloss.Style {
	return m.applyWindowOverlaysAt(style, window, rowIndex, rowIndex, col)
}

const documentHighlightHover = 4

// Hover segments are single rows in increasing display order after ordinary LSP reference highlights.
func hoverHighlightAt(highlights []protocol.DocumentHighlight, row int) []protocol.DocumentHighlight {
	if len(highlights) == 0 || highlights[len(highlights)-1].Kind != documentHighlightHover {
		return nil
	}
	index := sort.Search(len(highlights), func(i int) bool {
		h := highlights[i]
		return h.Kind == documentHighlightHover && int(h.StartRow) >= row
	})
	end := index
	for end < len(highlights) && highlights[end].Kind == documentHighlightHover && int(highlights[end].StartRow) == row {
		end++
	}
	return highlights[index:end]
}

// diagnosticStyle marks text that carries a diagnostic (docs/design/marks.md, "Diagnostics").
//
// In a terminal that draws styled underlines, an error gets a curly underline, a warning a dotted one, and an info or
// hint a dotted one in the secondary text colour. Where the terminal also colours underlines, the text keeps its own
// colour and only the underline takes the severity's colour. In a terminal without styled underlines the mark is a
// plain underline with the text in the severity's colour, as it always was.
func (m Model) diagnosticStyle(style lipgloss.Style, severity byte) lipgloss.Style {
	tone := m.palette().Diagnostic(severity)
	if !m.capabilities.Supports(generated.TerminalFeatureStyledUnderlines) {
		return style.Underline(true).Foreground(tone)
	}
	if severity >= diagnosticSeverityInfo {
		tone = m.palette().Muted()
	}
	style = style.UnderlineStyle(diagnosticUnderline(severity))
	if m.capabilities.Supports(generated.TerminalFeatureUnderlineColor) {
		return style.UnderlineColor(tone)
	}
	return style.Foreground(tone)
}

// renderCell draws the text of one cell with its style.
//
// Lip Gloss draws a space inside underlined text with its own plain underline, which would cut a curly or dotted
// underline at every space of a diagnostic. Such a space is drawn with the sequence the text gets, so the underline
// runs through.
func renderCell(style lipgloss.Style, text string) string {
	underline := style.GetUnderlineStyle()
	if underline == lipgloss.UnderlineNone || underline == lipgloss.UnderlineSingle || strings.Trim(text, " ") != "" || text == "" {
		return style.Render(text)
	}
	// The placeholder cannot occur in the escape sequences around it: they hold digits, punctuation and a final letter m.
	const placeholder = "x"
	return strings.ReplaceAll(style.Render(strings.Repeat(placeholder, len(text))), placeholder, " ")
}

// The wire's diagnostic severities: 0 error, 1 warning, 2 info, 3 hint.
const (
	diagnosticSeverityError = 0
	diagnosticSeverityInfo  = 2
)

func diagnosticUnderline(severity byte) lipgloss.Underline {
	if severity == diagnosticSeverityError {
		return lipgloss.UnderlineCurly
	}
	return lipgloss.UnderlineDotted
}

func (m Model) applyWindowOverlaysAt(style lipgloss.Style, window protocol.WindowContent, sourceRowIndex int, contentRowIndex int, col int) lipgloss.Style {
	if semantics := m.residentSemanticsFor(window); semantics != nil {
		row := uint32(sourceRowIndex)
		column := uint16(col)
		selection := semantics.selection
		if selection.Present && residentSelectionContains(selection, row, column) {
			style = style.Background(m.palette().Selection())
		}
		for _, diagnostic := range semantics.rowDiagnostics(row) {
			if residentRangeContains(diagnostic.StartRow, diagnostic.StartCol, diagnostic.EndRow, diagnostic.EndCol, row, column) {
				style = m.diagnosticStyle(style, diagnostic.Severity)
				break
			}
		}
		return style
	}
	row := uint16(contentRowIndex)
	column := uint16(col)
	if window.Selection.Type != 0 && rangeContains(window.Selection.StartRow, window.Selection.StartCol, window.Selection.EndRow, window.Selection.EndCol, row, column) {
		style = style.Background(m.palette().Selection())
	}
	for _, highlight := range window.Highlights {
		if highlight.Kind == documentHighlightHover {
			break
		}
		if rangeContains(highlight.StartRow, highlight.StartCol, highlight.EndRow, highlight.EndCol, row, column) {
			style = style.Background(m.palette().DocumentHighlight(highlight.Kind))
			break
		}
	}
	for _, match := range window.SearchMatches {
		if match.Row == row && column >= match.StartCol && column < match.EndCol {
			style = style.Background(m.palette().SearchMatch(match.Current))
			break
		}
	}
	for _, diagnostic := range window.Diagnostics {
		if rangeContains(diagnostic.StartRow, diagnostic.StartCol, diagnostic.EndRow, diagnostic.EndCol, row, column) {
			style = m.diagnosticStyle(style, diagnostic.Severity)
			break
		}
	}
	return style
}

func (m Model) renderRowAnnotations(window protocol.WindowContent, rowIndex int) string {
	return m.renderRowAnnotationsAt(window, rowIndex, rowIndex)
}

func (m Model) renderRowAnnotationsAt(window protocol.WindowContent, sourceRowIndex int, contentRowIndex int) string {
	parts := make([]string, 0, 1)
	annotations := window.Annotations
	if semantics := m.residentSemanticsFor(window); semantics != nil {
		annotations = make([]protocol.LineAnnotation, 0)
		for _, annotation := range semantics.rowAnnotations(uint32(sourceRowIndex)) {
			annotations = append(annotations, protocol.LineAnnotation{Kind: annotation.Kind, FG: annotation.FG, BG: annotation.BG, Text: annotation.Text})
		}
	}
	for _, annotation := range annotations {
		if (m.residentSemanticsFor(window) == nil && annotation.Row != uint16(contentRowIndex)) || annotation.Text == "" || annotation.Kind == 2 {
			continue
		}
		style := lipgloss.NewStyle().Foreground(m.palette().Accent()).Background(m.editorBackground())
		if annotation.FG != 0 {
			style = style.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", annotation.FG)))
		}
		if annotation.BG != 0 {
			style = style.Background(lipgloss.Color(fmt.Sprintf("#%06X", annotation.BG)))
		}
		parts = append(parts, style.Render(" "+annotation.Text))
	}
	return strings.Join(parts, "")
}

func (m Model) residentSemanticsFor(window protocol.WindowContent) *residentSemanticStore {
	store, ok := m.residentRows[window.ID]
	if !ok || !store.complete() {
		return nil
	}
	return m.residentSemantics[window.ID]
}

func (m Model) cursorlineForRow(window protocol.WindowContent, sourceRowIndex int, contentRowIndex int) (bool, uint32) {
	if semantics := m.residentSemanticsFor(window); semantics != nil {
		return semantics.cursorline.Present && uint32(sourceRowIndex) == semantics.cursorline.Row, semantics.cursorline.BG
	}
	return window.Cursorline.Visible && contentRowIndex == int(window.Cursorline.Row), window.Cursorline.BG
}

func residentSelectionContains(selection protocol.ResidentSelection, row uint32, col uint16) bool {
	if selection.Type == 2 {
		return row >= selection.StartRow && row <= selection.EndRow
	}
	return residentRangeContains(selection.StartRow, selection.StartCol, selection.EndRow, selection.EndCol, row, col)
}

func residentRangeContains(startRow uint32, startCol uint16, endRow uint32, endCol uint16, row uint32, col uint16) bool {
	if row < startRow || row > endRow {
		return false
	}
	if row == startRow && col < startCol {
		return false
	}
	if row == endRow && col >= endCol {
		return false
	}
	return true
}

func rangeContains(startRow uint16, startCol uint16, endRow uint16, endCol uint16, row uint16, col uint16) bool {
	if row < startRow || row > endRow {
		return false
	}
	if row == startRow && col < startCol {
		return false
	}
	if row == endRow && col >= endCol {
		return false
	}
	return true
}

func (m Model) fillBody(lines []string) []string {
	height := m.bodyHeight()
	filled := make([]string, 0, height)
	style := m.editorStyle()
	// Fitting and painting a line runs lipgloss over its whole text, so unchanged lines reuse last frame's result.
	m.lineCache.beginFill(m.width, fmt.Sprint(m.palette().Text(), m.editorBackground()))
	paint := func(line string) string { return style.Render(fitStyled(line, m.width)) }
	for _, line := range lines[:min(len(lines), height)] {
		filled = append(filled, m.lineCache.filledLine(line, paint))
	}
	if len(filled) < height {
		blank := style.Render(strings.Repeat(" ", max(m.width, 1)))
		for len(filled) < height {
			filled = append(filled, blank)
		}
	}
	return filled
}

func fitStyled(value string, width int) string {
	if width <= 0 {
		return ""
	}
	value = lipgloss.NewStyle().Inline(true).MaxWidth(width).Render(value)
	visible := lipgloss.Width(value)
	if visible >= width {
		return value
	}
	return value + strings.Repeat(" ", width-visible)
}

func (m Model) withLegacyCursorline(lines []string) []string {
	if !m.cursorlineChrome.Visible || int(m.cursorlineChrome.Row) >= len(lines) {
		return lines
	}
	out := append([]string(nil), lines...)
	style := m.editorStyle()
	if m.cursorlineChrome.BG != 0 {
		style = style.Background(lipgloss.Color(fmt.Sprintf("#%06X", m.cursorlineChrome.BG)))
	}
	row := int(m.cursorlineChrome.Row)
	out[row] = style.Render(fitStyled(out[row], m.width))
	return out
}

func (m Model) withSplitSeparators(lines []string) []string {
	splits, ok := m.splitSeparators()
	if !ok || len(lines) == 0 {
		return lines
	}
	out := append([]string(nil), lines...)
	style := lipgloss.NewStyle().Foreground(m.palette().PopupBorder()).Background(m.editorBackground())
	if splits.Color != 0 {
		style = style.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", splits.Color)))
	}
	// Review and its mounted source are the only framed panes.
	frameStorage := [2]uiRect{}
	frames := frameStorage[:0]
	for _, id := range m.windowOrder {
		if box, ok := m.reviewFrameRect(m.windows[id]); ok {
			frames = append(frames, box)
		}
	}
	verticalCell, horizontalCell := style.Render("│"), style.Render("─")
	for _, vertical := range splits.Verticals {
		startRow, endRow := int(vertical.StartRow), int(vertical.EndRow)
		col := int(vertical.Col)
		if col >= m.layout.body.Width {
			continue
		}
		for row := max(startRow, 0); row <= endRow && row < len(out); row++ {
			if framedReviewCell(frames, col-1, row) && framedReviewCell(frames, col+1, row) {
				continue
			}
			out[row] = extendVisibleWidth(out[row], col+1)
			out[row] = replaceVisibleCell(out[row], col, verticalCell)
		}
	}
	for _, horizontal := range splits.Horizontals {
		row, col := int(horizontal.Row), int(horizontal.Col)
		if row >= len(out) || col >= m.layout.body.Width {
			continue
		}
		end := min(col+int(horizontal.Width), m.layout.body.Width)
		out[row] = extendVisibleWidth(out[row], end)
		for cell := col; cell < end; cell++ {
			if framedReviewCell(frames, cell, row+1) {
				continue
			}
			out[row] = replaceVisibleCell(out[row], cell, horizontalCell)
		}
	}
	return out
}

func extendVisibleWidth(line string, width int) string {
	if width <= 0 {
		return line
	}
	if displayWidth(xansi.Strip(line)) >= width {
		return line
	}
	return fitStyled(line, width)
}

func replaceVisibleCell(line string, col int, replacement string) string {
	if col < 0 || col >= displayWidth(xansi.Strip(line)) {
		return line
	}
	var builder strings.Builder
	activeSGR := ""
	visibleCol := 0
	for index := 0; index < len(line); {
		if line[index] == '\x1b' {
			next := ansiSequenceEnd(line, index)
			sequence := line[index:next]
			activeSGR = updateActiveSGR(activeSGR, sequence)
			builder.WriteString(sequence)
			index = next
			continue
		}
		graphemes := uniseg.NewGraphemes(line[index:])
		if !graphemes.Next() {
			break
		}
		text := graphemes.Str()
		width := max(displayWidth(text), 1)
		if visibleCol == col {
			builder.WriteString(replacement)
			builder.WriteString(activeSGR)
		} else {
			builder.WriteString(text)
		}
		visibleCol += width
		index += len(text)
	}
	return builder.String()
}

func updateActiveSGR(active string, sequence string) string {
	if !strings.HasSuffix(sequence, "m") {
		return active
	}
	if strings.Contains(sequence, "[0m") || strings.Contains(sequence, "[m") {
		return ""
	}
	return sequence
}

func ansiSequenceEnd(value string, start int) int {
	if start+1 >= len(value) {
		return len(value)
	}
	if value[start+1] == '[' {
		for index := start + 2; index < len(value); index++ {
			if value[index] >= 0x40 && value[index] <= 0x7E {
				return index + 1
			}
		}
		return len(value)
	}
	if value[start+1] == ']' {
		for index := start + 2; index < len(value); index++ {
			if value[index] == '\a' {
				return index + 1
			}
			if value[index] == '\x1b' && index+1 < len(value) && value[index+1] == '\\' {
				return index + 2
			}
		}
		return len(value)
	}
	return min(start+2, len(value))
}

func splitGraphemes(value string) []string {
	parts := []string{}
	graphemes := uniseg.NewGraphemes(value)
	for graphemes.Next() {
		parts = append(parts, graphemes.Str())
	}
	return parts
}

func (m Model) withSelectedSidebar(mainLines []string) ([]string, *gitStatusHits) {
	totalWidth, height := m.layout.leftPane.Width, m.bodyHeight()
	if totalWidth == 0 || height == 0 {
		return mainLines, nil
	}
	height = max(height, len(mainLines))
	theme := m.palette()
	if tree, ok := m.presentedFileTree(); ok {
		panel := m.renderFileTree(tree, totalWidth, height, true)
		sepColor := theme.TreeSeparator()
		if tree.Focused {
			sepColor = theme.FocusBorder(sepColor)
		}
		sep := lipgloss.NewStyle().Foreground(sepColor).Background(theme.TreeSurface()).Render("│")
		for i := range panel {
			panel[i] = replaceVisibleCell(panel[i], totalWidth-1, sep) + lineAt(mainLines, i)
		}
		return panel, nil
	}

	width := totalWidth - 1
	style := lipgloss.NewStyle().Foreground(theme.Muted()).Background(theme.Surface()).Width(width)
	sep := lipgloss.NewStyle().Foreground(theme.TreeSeparator()).Background(m.editorBackground()).Render("│")
	item := m.layout.sidebar
	if item.SemanticKind == "git_status" {
		git, _ := m.gitStatus()
		hits := &gitStatusHits{box: m.layout.leftPane, panelID: git.PanelID}
		selected := style.Bold(true).Foreground(theme.Text()).Background(theme.Selection())
		panel := m.renderGitStatusPanel(git, style, selected, width, height, hits)
		for i := range panel {
			panel[i] += sep + lineAt(mainLines, i)
		}
		return panel, hits
	}

	// Registration supplies a name and badge, but no terminal adapter or actions.
	label := item.DisplayName
	if item.BadgeCount != 0xFFFF && item.BadgeCount > 0 {
		label += fmt.Sprintf(" %d", item.BadgeCount)
	}
	title := style.Bold(true).Render(fit(label, width)) + sep
	status := style.Render(fit("No terminal view", width)) + sep
	blank := style.Render(strings.Repeat(" ", width)) + sep
	lines := make([]string, height)
	for i := range lines {
		panel := blank
		switch i {
		case 0:
			panel = title
		case 1:
			panel = status
		}
		lines[i] = panel + lineAt(mainLines, i)
	}
	return lines, nil
}

// presentedGutterEntry draws a resident store's entry on the count-bearing row of a group, so a fold_start row gets its line's entry and virtual, block and continuation rows get none.
func presentedGutterEntry(resident bool, gutter protocol.Gutter, rank int, row protocol.WindowRow, hasRow bool) (protocol.GutterEntry, bool) {
	if resident {
		if !hasRow || row.SourceLines == 0 {
			return protocol.GutterEntry{}, false
		}
		if gutter.Resident != nil {
			return gutter.EntryAt(int(row.BufferLine))
		}
	}
	return gutter.EntryAt(rank)
}

const humanTwistInk uint8 = 0x80

func gutterTwistVariant(ink uint8) generated.TwistVariant {
	return generated.TwistVariant((ink &^ humanTwistInk) - 1)
}

// One selection provides both the painted ink and, only for a review head,
// its exact activation identity. A shared shade does not change the owner.
type gutterTwist struct {
	ink  uint8
	head protocol.AuthoredGutterRegion
}

// painted holds the rows of the visible slice, beginning at its top row.
func gutterTwistAt(authorship *protocol.GutterAuthorship, row protocol.WindowRow, rowIndex int, painted []protocol.WindowRow) gutterTwist {
	if authorship == nil {
		return gutterTwist{}
	}
	if gutterSourceRow(row) {
		continuation := row.Kind == protocol.WindowRowWrapContinuation
		region, head, shared, ok := authorship.RegionAt(row.BufferLine, rowIndex == 0, continuation)
		if ok {
			return resolveGutterTwist(region, row.BufferLine, head, shared)
		}
	} else if rowIndex == 0 {
		return pinGutterAfterVirtualRows(authorship, painted[min(1, len(painted)):])
	}
	return gutterTwist{}
}

func resolveGutterTwist(region protocol.AuthoredGutterRegion, line uint32, head, shared bool) gutterTwist {
	twist := gutterTwist{ink: gutterTwistInk(region, line, head, shared)}
	if head && (region.Role == protocol.AuthoredGutterPending || region.Role == protocol.AuthoredGutterDeletion) {
		twist.head = region
	}
	return twist
}

// gutterSourceRow reports a row that shows source text: a fold header shows its own line.
func gutterSourceRow(row protocol.WindowRow) bool {
	return row.Kind == protocol.WindowRowNormal || row.Kind == protocol.WindowRowFoldStart || row.Kind == protocol.WindowRowWrapContinuation
}

// Leading virtual rows do not own any source lines. A continuing region on
// the first visible source row still pins its head in the top visual cell.
func pinGutterAfterVirtualRows(authorship *protocol.GutterAuthorship, rows []protocol.WindowRow) gutterTwist {
	for _, row := range rows {
		if !gutterSourceRow(row) {
			continue
		}
		continuation := row.Kind == protocol.WindowRowWrapContinuation
		region, head, shared, ok := authorship.RegionAt(row.BufferLine, true, continuation)
		if ok && head && (continuation || region.FirstLine < row.BufferLine) {
			return resolveGutterTwist(region, row.BufferLine, true, shared)
		}
		break
	}
	return gutterTwist{}
}

func gutterTwistInk(region protocol.AuthoredGutterRegion, line uint32, head, shared bool) uint8 {
	var variant generated.TwistVariant
	switch {
	case region.Role == protocol.AuthoredGutterYou:
		return (uint8(generated.TwistKept) + 1) | humanTwistInk
	case region.Role == protocol.AuthoredGutterKept:
		variant = generated.TwistKept
	case head:
		variant = generated.TwistHead
	case line == region.LastLine:
		variant = generated.TwistLast
	default:
		variant = generated.TwistBody
	}
	ink := uint8(variant) + 1
	if shared {
		ink |= humanTwistInk
	}
	return ink
}

func gutterRenderWidth(gutter protocol.Gutter) int {
	width := int(gutter.SignColWidth) + max(int(gutter.LineNumberWidth)-1, 0) + 1
	if width <= 1 {
		return 0
	}
	return width
}

// gutterCursor is the cursor as the gutter draws it.
type gutterCursor struct {
	// line is the cursor line from the wire. Relative numbers count from it.
	line uint32
	// row is the first line of the cursor line's group: the line whose row is styled as the current line.
	// It differs from line only when the cursor line is hidden in a closed fold.
	row uint32
}

func wireGutterCursor(gutter protocol.Gutter) gutterCursor {
	return gutterCursor{line: gutter.CursorLine, row: gutter.CursorLine}
}

func (m Model) renderGutterEntry(gutter protocol.Gutter, cursor gutterCursor, entry protocol.GutterEntry, hasEntry bool, twist uint8, reviewMark protocol.GutterReviewMarkKind, cursorline bool, cursorlineBG uint32) string {
	width := gutterRenderWidth(gutter)
	if width == 0 {
		return ""
	}
	surface := m.editorBackground()
	bg := surface
	style := lipgloss.NewStyle().Foreground(m.palette().GutterText()).Background(bg).Width(width)
	if cursorline && cursorlineBG != 0 {
		clBG := lipgloss.Color(fmt.Sprintf("#%06X", cursorlineBG))
		style = style.Background(clBG)
		bg = clBG
	}
	mark := ""
	if twist != 0 {
		variant := gutterTwistVariant(twist)
		token := variant.Token()
		markBg := bg
		if variant == generated.TwistKept && twist&humanTwistInk == 0 {
			markBg = surface
		}
		if twist&humanTwistInk != 0 {
			if token.HasShade {
				token.Shade = generated.TwistShared.Token().Shade
			} else {
				token.Strand = generated.ColorRoleYou
			}
		}
		palette := m.palette()
		markStyle := lipgloss.NewStyle().Foreground(palette.Role(token.Strand)).Background(markBg)
		if token.HasShade {
			markStyle = markStyle.Background(palette.Role(token.Shade))
		}
		mark = markStyle.Render(token.Glyph)
		width--
		style = style.Width(width)
	}
	if reviewMark == protocol.GutterReviewRemoved {
		// A removed virtual row owns no source number. Its sign is number
		// column ink only; the existing authorship cell remains independent.
		numberWidth := gutterNumberCells(gutter)
		if numberWidth > 0 && gutter.LineNumberStyle != 3 {
			ink := style.Width(0).Foreground(m.palette().GitDeleted())
			number := ink.Render(strings.Repeat(" ", numberWidth-1) + "−")
			return style.Render(fitStyled(number, width)) + mark
		}
		return style.Render(strings.Repeat(" ", width)) + mark
	}
	if !hasEntry {
		return style.Render(strings.Repeat(" ", width)) + mark
	}
	if entry.BufferLine == cursor.row && gutter.LineNumberStyle != 2 {
		style = style.Foreground(m.palette().GutterCurrentText()).Bold(true)
	}
	cellStyle := style.Width(0)
	numberStyle := cellStyle
	if reviewMark == protocol.GutterReviewAdded {
		numberStyle = numberStyle.Foreground(m.palette().GitAdded())
	}
	content := numberStyle.Render(m.gutterLineNumber(gutter, cursor, entry))
	// The columns read number, sign, fold mark on every frontend: the mark sits in the cell beside the text's padding.
	signWidth := int(gutter.SignColWidth)
	hasFoldCell := signWidth > gutterSignCells
	if hasFoldCell {
		signWidth--
	}
	if signWidth > 0 {
		signStyle := cellStyle
		if signColor, ok := m.gutterSignColor(entry); ok {
			signStyle = lipgloss.NewStyle().Foreground(signColor).Background(bg)
		}
		sign := fit(m.gutterSign(entry), signWidth)
		if hasFoldCell {
			// Beside a fold cell the sign's glyph takes the last of its cells, so a blank cell keeps it clear of the
			// digits, in the same cell as on macOS.
			sign = strings.TrimRight(sign, " ")
			sign = strings.Repeat(" ", signWidth-displayWidth(sign)) + sign
		}
		content += signStyle.Render(sign)
	}
	if hasFoldCell {
		fold := gutterFoldMark(entry, cursor)
		if fold == "" {
			content += cellStyle.Render(" ")
		} else {
			content += cellStyle.Foreground(m.palette().GutterFold()).Render(fold)
		}
	}
	return style.Render(fitStyled(content, width)) + mark
}

// gutterSignColor returns the sign's Git or annotation color. Diagnostics never take the sign column.
func (m Model) gutterSignColor(entry protocol.GutterEntry) (color.Color, bool) {
	switch entry.SignType {
	case 1: // git_added
		return m.palette().GitAdded(), true
	case 2: // git_modified
		return m.palette().GitModified(), true
	case 3: // git_deleted
		return m.palette().GitDeleted(), true
	case 8: // annotation with custom fg
		if entry.SignFG != 0 {
			return lipgloss.Color(fmt.Sprintf("#%06X", entry.SignFG)), true
		}
		return nil, false
	case 9: // git_removed
		return m.palette().GitDeleted(), true
	default:
		return nil, false
	}
}

func gutterNumberCells(gutter protocol.Gutter) int {
	return max(int(gutter.LineNumberWidth)-1, 0)
}

// gutterFoldCell is the gutter cell, counted from the gutter's left edge, that holds the fold mark and its click
// target: the last of the sign-and-fold cells, after the line number and the sign. The cell after it is the padding
// before the text, where the authorship twist draws.
func gutterFoldCell(gutter protocol.Gutter) int {
	return gutterNumberCells(gutter) + max(int(gutter.SignColWidth)-1, 0)
}

// gutterLineNumber shows a hybrid gutter's current row absolute and every relative distance from the real cursor line.
// A fold header that stands for the cursor's hidden line is the current row.
func (m Model) gutterLineNumber(gutter protocol.Gutter, cursor gutterCursor, entry protocol.GutterEntry) string {
	width := gutterNumberCells(gutter)
	if width == 0 || gutter.LineNumberStyle == 3 || entry.DisplayType == 3 || entry.DisplayType == 5 {
		return strings.Repeat(" ", width)
	}
	value := int(entry.BufferLine) + 1
	if gutter.LineNumberStyle == 2 || (gutter.LineNumberStyle == 0 && entry.BufferLine != cursor.row) {
		value = abs(int(entry.BufferLine) - int(cursor.line))
	}
	text := fmt.Sprintf("%d", value)
	if len(text) > width {
		return text[len(text)-width:]
	}
	return strings.Repeat(" ", width-len(text)) + text
}

// gutterSignCells is the width of the gutter sign column, in editor cells.
const gutterSignCells = 2

func (m Model) gutterSign(entry protocol.GutterEntry) string {
	if entry.SignType == 8 && entry.SignText != "" {
		return fit(entry.SignText, gutterSignCells)
	}
	if entry.SignType == 9 {
		return "- "
	}
	if entry.SignType != 0 {
		return "│ "
	}
	return strings.Repeat(" ", gutterSignCells)
}

// gutterFoldMark is the fold mark the gutter draws: ▸ on every closed fold, and ▾ only on the cursor's row when that row starts an open fold.
func gutterFoldMark(entry protocol.GutterEntry, cursor gutterCursor) string {
	if entry.DisplayType == 4 && entry.BufferLine != cursor.row {
		return ""
	}
	return gutterFoldGlyph(entry)
}

// gutterFoldGlyph is the mark of the fold a gutter entry starts, closed or open, whether or not it is drawn.
func gutterFoldGlyph(entry protocol.GutterEntry) string {
	switch entry.DisplayType {
	case 1:
		return "▸"
	case 4:
		return "▾"
	default:
		return ""
	}
}

// fileTreeRowGuides holds precomputed guide characters for a single file tree row.
type fileTreeRowGuides struct {
	chars []rune // one entry per depth level; values: ' ', '│', '├', '└'
}

// fileTreeGuidePrefix builds the indentation prefix from precomputed guide characters. Each guide character is followed by a space, producing two columns per depth level (matching the previous pure-whitespace indentation width).
func fileTreeGuidePrefix(guides fileTreeRowGuides) string {
	if len(guides.chars) == 0 {
		return ""
	}
	var b strings.Builder
	for _, ch := range guides.chars {
		b.WriteRune(ch)
		b.WriteRune(' ')
	}
	return b.String()
}

// computeFileTreeGuides precomputes guide characters for every row in the file tree. For each row at depth D, it produces D guide characters: ancestor levels get '│' or ' ', and the connector level (d == D-1) gets '├' or '└'.
func computeFileTreeGuides(rows []protocol.FileTreeRow) []fileTreeRowGuides {
	guides := make([]fileTreeRowGuides, len(rows))
	for i, row := range rows {
		depth := int(row.Depth)
		if depth == 0 {
			continue
		}
		chars := make([]rune, depth)
		for d := 0; d < depth; d++ {
			more := fileTreeHasMoreAtLevel(rows, i, d+1)
			if d == depth-1 {
				if more {
					chars[d] = '├'
				} else {
					chars[d] = '└'
				}
			} else {
				if more {
					chars[d] = '│'
				} else {
					chars[d] = ' '
				}
			}
		}
		guides[i] = fileTreeRowGuides{chars: chars}
	}
	return guides
}

// fileTreeHasMoreAtLevel returns true if any row after fromIndex has depth exactly equal to level before a row with depth less than level appears. This determines whether the vertical guide line at a given ancestor column is still active.
func fileTreeHasMoreAtLevel(rows []protocol.FileTreeRow, fromIndex int, level int) bool {
	for j := fromIndex + 1; j < len(rows); j++ {
		d := int(rows[j].Depth)
		if d < level {
			return false
		}
		if d == level {
			return true
		}
	}
	return false
}

func (m Model) renderFileTree(tree protocol.FileTree, width int, height int, skipHeader bool) []string {
	theme := m.palette()
	totalRows := len(tree.Rows)
	visibleRows := height
	if !skipHeader {
		visibleRows = height - 1
	}
	needsScrollbar := totalRows > visibleRows && visibleRows > 0

	contentWidth := width
	if needsScrollbar {
		contentWidth = max(width-1, 1)
	}

	lines := []string{}
	if !skipHeader {
		headerStyle := lipgloss.NewStyle().Foreground(theme.TreeHeaderText()).Background(theme.TreeHeader()).Width(width)
		header := headerStyle.Bold(true).Render(fit(" 󰙅 Files"+gap(spaceXL)+tree.Root, width))
		lines = append(lines, header)
	}

	contentStyle := lipgloss.NewStyle().Foreground(theme.TreeText()).Background(theme.TreeSurface()).Width(contentWidth)
	if totalRows == 0 && tree.Empty != nil {
		return m.renderEmptyFolder(lines, *tree.Empty, width, height)
	}
	if totalRows == 0 {
		if status := fileTreeStatusText(tree); status != "" && len(lines) < height {
			lines = append(lines, contentStyle.Foreground(theme.TreeMutedText()).Render(fit(" "+status, contentWidth)))
		}
	}
	guides := computeFileTreeGuides(tree.Rows)
	effectiveSelectedIndex := m.effectiveFileTreeIndex(tree)

	scrollOffset := 0
	if needsScrollbar {
		scrollOffset = fileTreeScrollOffset(tree, visibleRows)
	}

	var thumbStart, thumbEnd int
	if needsScrollbar {
		thumbStart, thumbEnd = fileTreeScrollbarThumb(totalRows, visibleRows, scrollOffset)
	}

	trackStyle := lipgloss.NewStyle().Foreground(theme.ScrollbarTrack()).Background(theme.TreeSurface())
	thumbStyle := lipgloss.NewStyle().Foreground(theme.ScrollbarThumb()).Background(theme.TreeSurface())

	for i := 0; i < visibleRows && scrollOffset+i < totalRows; i++ {
		rowIndex := scrollOffset + i
		row := tree.Rows[rowIndex]
		if effectiveSelectedIndex >= 0 {
			row.Selected = rowIndex == effectiveSelectedIndex
			row.Focused = rowIndex == effectiveSelectedIndex && tree.Focused
		}
		rendered := m.renderFileTreeRow(row, contentWidth, guides[rowIndex])
		line := m.zones.Mark(zoneIDFileTreeRow(rowIndex), rendered)
		if needsScrollbar {
			if i >= thumbStart && i < thumbEnd {
				line += thumbStyle.Render("█")
			} else {
				line += trackStyle.Render("│")
			}
		}
		lines = append(lines, line)
		if len(lines) >= height {
			return lines
		}
	}

	fillStyle := lipgloss.NewStyle().Foreground(theme.TreeText()).Background(theme.TreeSurface()).Width(width)
	for len(lines) < height {
		lines = append(lines, fillStyle.Render(strings.Repeat(" ", width)))
	}
	return lines
}

func fileTreeScrollOffset(tree protocol.FileTree, visibleRows int) int {
	selectedIndex := -1
	for i, row := range tree.Rows {
		if row.Editing {
			selectedIndex = i
			break
		}
		if row.Selected {
			selectedIndex = i
		}
	}
	if selectedIndex < 0 || selectedIndex < visibleRows {
		return 0
	}
	offset := selectedIndex - visibleRows/3
	maxOffset := len(tree.Rows) - visibleRows
	return min(max(offset, 0), maxOffset)
}

func fileTreeScrollbarThumb(totalRows int, visibleRows int, scrollOffset int) (thumbStart int, thumbEnd int) {
	if totalRows <= 0 || visibleRows <= 0 {
		return 0, 0
	}
	thumbSize := max(visibleRows*visibleRows/totalRows, 1)
	thumbStart = scrollOffset * visibleRows / totalRows
	thumbEnd = min(thumbStart+thumbSize, visibleRows)
	return thumbStart, thumbEnd
}

func (m Model) renderFileTreeRow(row protocol.FileTreeRow, width int, guides fileTreeRowGuides) string {
	theme := m.palette()
	rowBackground := theme.TreeSurface()
	textColor := theme.TreeText()
	markerColor := theme.TreeMutedText()
	if row.Directory {
		textColor = theme.TreeDirectoryText()
	}
	if fileTreeRowMuted(row) {
		textColor = theme.TreeMutedText()
	}
	if row.Selected {
		rowBackground = theme.TreeSelection()
		textColor = theme.TreeSelectionText()
	} else if row.Focused {
		rowBackground = theme.TreeFocus()
	}
	selectionMarker := " "
	if row.Selected {
		selectionMarker = "▌"
	} else if row.Active {
		selectionMarker = "▎"
	} else if row.Focused {
		selectionMarker = "▏"
	}
	guidePrefix := fileTreeGuidePrefix(guides)
	expander := " "
	if row.Directory && row.Expanded {
		expander = "▾"
	} else if row.Directory {
		expander = "▸"
	}
	rowStyle := lipgloss.NewStyle().Foreground(textColor).Background(rowBackground)
	markerStyle := lipgloss.NewStyle().Foreground(markerColor).Background(rowBackground)
	guideStyle := lipgloss.NewStyle().Foreground(theme.TreeGuide()).Background(rowBackground)
	if row.Selected {
		markerStyle = markerStyle.Foreground(theme.Accent()).Bold(true)
	} else if row.Active {
		markerStyle = markerStyle.Foreground(theme.Accent())
	} else if row.Focused {
		markerStyle = markerStyle.Foreground(theme.Accent())
	}
	icon := fileTreeIcon(row, row.Selected)
	iconStyle := rowStyle
	if icon.color != "" && !row.Selected && !fileTreeRowMuted(row) {
		iconStyle = iconStyle.Foreground(lipgloss.Color(icon.color))
	}
	nameStyle := rowStyle
	if row.Dirty && !row.Selected {
		nameStyle = nameStyle.Foreground(theme.TreeGitModified())
	}
	if row.Selected || row.Directory {
		nameStyle = nameStyle.Bold(true)
	}
	name := row.Name
	if row.Editing {
		name = row.EditingText
		if name == "" {
			name = "Name…"
		}
	}
	nameRendered := renderFileTreeName(name, row.MatchPositions, nameStyle, theme.Accent())
	content := markerStyle.Render(selectionMarker) + guideStyle.Render(guidePrefix) + markerStyle.Render(expander) + rowStyle.Render(" ") + iconStyle.Render(icon.glyph) + rowStyle.Render(" ") + nameRendered
	if row.Dirty {
		dirtyColor := theme.TreeGitModified()
		dirty := lipgloss.NewStyle().Foreground(dirtyColor).Background(rowBackground).Render("●")
		space := strings.Repeat(" ", max(width-lipgloss.Width(content)-lipgloss.Width(dirty), 1))
		content += rowStyle.Render(space) + dirty
	} else if remaining := width - lipgloss.Width(content); remaining > 0 {
		content += rowStyle.Render(strings.Repeat(" ", remaining))
	}
	return rowStyle.Width(width).Render(fitStyled(content, width))
}

// renderFileTreeName renders a filename with optional accent highlighting on
// matched character positions. When matchPositions is empty the name is rendered
// with the base style only (no highlighting). Match positions are uint16 rune
// indices into the name string, matching the fuzzy-match pattern used by the
// picker overlay.
func renderFileTreeName(name string, matchPositions []uint16, baseStyle lipgloss.Style, accent color.Color) string {
	if len(matchPositions) == 0 {
		return baseStyle.Render(name)
	}
	matchSet := make(map[uint16]bool, len(matchPositions))
	for _, pos := range matchPositions {
		matchSet[pos] = true
	}
	accentStyle := baseStyle.Foreground(accent)
	var result strings.Builder
	runeIdx := 0
	for _, r := range name {
		if matchSet[uint16(runeIdx)] {
			result.WriteString(accentStyle.Render(string(r)))
		} else {
			result.WriteString(baseStyle.Render(string(r)))
		}
		runeIdx++
	}
	return result.String()
}

func fileTreeRowMuted(row protocol.FileTreeRow) bool {
	name := strings.TrimSpace(row.Name)
	return strings.HasPrefix(name, ".") || strings.Contains(row.Path, "/.")
}

// renderEmptyFolder draws the empty-folder anatomy below the tree header and marks each next step as a click zone.
func (m Model) renderEmptyFolder(lines []string, empty generated.EmptyList, width int, height int) []string {
	theme := m.palette()
	colors := m.treeEmptyListColors()
	lines = append(lines, emptyListHeader(empty, width, colors, theme)...)
	for index, row := range emptyListActions(empty, width, colors) {
		lines = append(lines, m.zones.Mark(zoneIDEmptyListAction(index), row))
	}
	blank := lipgloss.NewStyle().Background(theme.TreeSurface()).Width(width).Render("")
	for len(lines) < height {
		lines = append(lines, blank)
	}
	return takeLines(lines, height)
}

func fileTreeStatusText(tree protocol.FileTree) string {
	switch tree.Status {
	case 1:
		return "Loading files..."
	case 2:
		return "No files"
	case 4:
		if strings.TrimSpace(tree.Error) != "" {
			return tree.Error
		}
		return "File tree error"
	default:
		return ""
	}
}

func spanAt(spans []protocol.Span, col uint16) protocol.Span {
	for _, span := range spans {
		if col >= span.StartCol && col < span.EndCol {
			return span
		}
	}
	return protocol.Span{}
}

func (m Model) styleForEditorSpan(span protocol.Span) lipgloss.Style {
	style := lipgloss.NewStyle().Foreground(m.palette().Text()).Background(m.editorBackground())
	if span.FG != 0 {
		style = style.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", span.FG)))
	}
	if span.BG != 0 {
		style = style.Background(lipgloss.Color(fmt.Sprintf("#%06X", span.BG)))
	}
	if span.Attrs&0x01 != 0 {
		style = style.Bold(true)
	}
	if span.Attrs&0x02 != 0 {
		style = style.Italic(true)
	}
	if span.Attrs&0x04 != 0 {
		style = style.Underline(true)
	}
	if span.Attrs&0x08 != 0 {
		style = style.Strikethrough(true)
	}
	return style
}

func styleFor(span protocol.Span) lipgloss.Style {
	style := lipgloss.NewStyle()
	if span.FG != 0 {
		style = style.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", span.FG)))
	}
	if span.BG != 0 {
		style = style.Background(lipgloss.Color(fmt.Sprintf("#%06X", span.BG)))
	}
	if span.Attrs&0x01 != 0 {
		style = style.Bold(true)
	}
	if span.Attrs&0x02 != 0 {
		style = style.Underline(true)
	}
	if span.Attrs&0x04 != 0 {
		style = style.Italic(true)
	}
	if span.Attrs&0x08 != 0 {
		style = style.Reverse(true)
	}
	if span.Attrs&0x10 != 0 {
		style = style.Strikethrough(true)
	}
	return style
}
