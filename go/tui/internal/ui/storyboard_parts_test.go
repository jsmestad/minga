package ui

// Storyboard anatomy parts in the TUI (#4036, the layout audit).
//
// The layout audit (design/tools/storyboard/audit.py) measures the parts docs/design/anatomy.md names. macOS tags its
// views and exports their frames; here the semantic model the frame came from says which text belongs to which part,
// and the part is found in the drawn cell grid, so the audit checks the cells the user sees, not the layout code.
// Frames are [column, row, width, height] in cells.

import (
	"fmt"
	"regexp"
	"strings"
	"testing"

	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// storyboardPart is one measured instance of an anatomy part.
type storyboardPart struct {
	Part      string `json:"part"`
	Frame     [4]int `json:"frame"`
	Text      string `json:"text,omitempty"`
	Truncated bool   `json:"truncated,omitempty"`
	Ellipsis  bool   `json:"ellipsis,omitempty"`
	// Missing marks a part the semantic model says is on screen but the locator could not find in the cells, so
	// the audit fails it instead of skipping the rules it would have measured.
	Missing bool `json:"missing,omitempty"`
	// Fold is "decoration" on a decoration fold's capsule, the only fold whose capsule the audit expects a count after.
	Fold string `json:"fold,omitempty"`
}

// cellGrid is the drawn buffer as one cell per column: wide glyphs keep their first cell and leave an empty one after.
type cellGrid [][]string

func newCellGrid(buffer uv.ScreenBuffer, cols, rows int) cellGrid {
	grid := make(cellGrid, rows)
	for y := range rows {
		grid[y] = make([]string, cols)
		for x := range cols {
			if cell := buffer.CellAt(x, y); cell != nil {
				grid[y][x] = cell.Content
			} else {
				grid[y][x] = " "
			}
		}
	}
	return grid
}

// find returns the first column at or after from in row y where text starts, cell by cell.
func (g cellGrid) find(y, from, to int, text string) int {
	runes := []string{}
	for _, r := range text {
		runes = append(runes, string(r))
	}
	if len(runes) == 0 {
		return -1
	}
	for x := max(from, 0); x+len(runes) <= min(to, len(g[y])); x++ {
		match := true
		for i, r := range runes {
			if g[y][x+i] != r {
				match = false
				break
			}
		}
		if match {
			return x
		}
	}
	return -1
}

// box finds the rounded border that starts at the first ╭ in the grid: [column, row, width, height].
func (g cellGrid) box() ([4]int, bool) {
	for y, row := range g {
		for x, cell := range row {
			if cell != "╭" {
				continue
			}
			right := x + 1
			for right < len(row) && row[right] != "╮" {
				right++
			}
			bottom := y + 1
			for bottom < len(g) && g[bottom][x] != "╰" {
				bottom++
			}
			if right < len(row) && bottom < len(g) {
				return [4]int{x, y, right - x + 1, bottom - y + 1}, true
			}
		}
	}
	return [4]int{}, false
}

// storyboardParts locates tagged chrome and queue parts in a drawn frame.
func storyboardParts(model Model, grid cellGrid) []storyboardPart {
	var parts []storyboardPart
	if which, ok := model.whichKey(); ok && which.Visible && len(which.Entries) > 0 {
		parts = append(parts, whichKeyParts(which, grid)...)
	}
	if status, ok := model.statusBar(); ok {
		parts = append(parts, modelineParts(status, grid)...)
	}
	parts = append(parts, storyboardAgentQueueParts(model, grid)...)
	parts = append(parts, storyboardSwitcherParts(model, grid)...)
	if model.actMenu().Visible == 1 {
		parts = append(parts, storyboardActMenuPart(model, grid))
	}
	parts = append(parts, storyboardFoldParts(model, grid)...)
	return parts
}

// Locate the switcher in the painted cells, with row identities from the
// same zones that pointer input uses. A covered drawer is not measured.
func storyboardSwitcherParts(model Model, grid cellGrid) []storyboardPart {
	picker, visible := model.picker()
	if !visible || picker.Presentation != protocol.PickerSwitcher || model.actMenu().Visible == 1 {
		return nil
	}
	box := model.zones.picker.box
	left, right := box.X+1, box.X+box.Width-1
	top, bottom := box.Y, box.Y+box.Height-1
	if box.Height < 3 || top < 0 || bottom >= len(grid) || right >= len(grid[top]) ||
		grid[top][box.X] != "╭" || grid[top][right] != "╮" || grid[bottom][box.X] != "╰" {
		return []storyboardPart{{Part: "drawer", Missing: true}}
	}
	parts := []storyboardPart{
		{Part: "drawer", Frame: [4]int{box.X, top, box.Width, box.Height}},
		{Part: "drawer.header", Frame: [4]int{box.X, top, box.Width, 1}},
		{Part: "drawer.divider", Frame: [4]int{box.X, top, box.Width, 1}},
	}
	add := func(name, text string, y, from int, required bool) int {
		if text == "" {
			return from
		}
		x, width, truncated := switcherPartText(grid[y], from, right, text)
		if x < 0 {
			if required {
				parts = append(parts, storyboardPart{Part: name, Text: text, Missing: true})
			}
			return from
		}
		parts = append(parts, storyboardPart{Part: name, Frame: [4]int{x, y, width, 1}, Text: text, Truncated: truncated, Ellipsis: truncated})
		return x + width
	}
	titleEnd := add("drawer.title", picker.Title, top, left, true)
	add("drawer.count", fmt.Sprintf("%d of %d", picker.Filtered, picker.Total), top, titleEnd, true)
	promptEnd := add("prompt.label", "›", top+1, left, true)
	add("prompt.query", picker.Query, top+1, promptEnd, false)
	hintStart := left
	for _, hint := range picker.Hints {
		text := hint.Keys + gap(drawerKeyToHint) + hint.Word
		if x, _, truncated := switcherPartText(grid[bottom], hintStart, right, text); x >= 0 && !truncated {
			hintStart = add("drawer.hint", text, bottom, x, true)
			keyEnd := add("drawer.hintKey", hint.Keys, bottom, x, true)
			add("drawer.hintLabel", hint.Word, bottom, keyEnd, true)
		}
	}
	startRow := top + 2
	for slot, id := range model.zones.picker.items {
		zone := model.zones.Get(pickerPointerZone(slot))
		index := pickerItemIndex(picker, id)
		if id == 0 || index < 0 || zone == nil {
			continue
		}
		item := picker.Items[index]
		y := zone.StartY
		if y <= top || y >= bottom {
			continue
		}
		for headerRow := startRow; headerRow < y; headerRow++ {
			add("listRow.section", item.Group, headerRow, left, false)
			add("listRow.section", item.Subgroup, headerRow, left, false)
		}
		startRow = y + 1
		labelStart := add("listRow.selection", "▌", y, left, false)
		labelEnd := add("listRow.title", item.Label, y, labelStart, true)
		metaEnd := add("listRow.meta", item.Description, y, labelEnd, false)
		metaEnd = add("listRow.meta", item.Annotation, y, metaEnd, false)
		add("listRow.meta", item.Status, y, metaEnd, false)
	}
	return parts
}

// Find whole or ellipsized label text by painted cell, not by rune index:
// a file icon and a Unicode filename may span several columns.
func switcherPartText(row []string, from, to int, text string) (int, int, bool) {
	for x := from; x < to; x++ {
		remaining := text
		for end := x; end < to; end++ {
			cell := row[end]
			if cell == "…" && remaining != text && remaining != "" && !strings.HasPrefix(remaining, cell) {
				return x, end - x + 1, true
			}
			if !strings.HasPrefix(remaining, cell) {
				break
			}
			remaining = strings.TrimPrefix(remaining, cell)
			if remaining == "" {
				return x, end - x + max(displayWidth(cell), 1), false
			}
		}
	}
	return -1, 0, false
}

// storyboardFoldParts finds the capsule, the closer and the count of every closed fold header a window shows. The
// semantic row says it is a fold header and carries the tail's text and spans (storyboardFoldTail); the tail is found in
// the cells by that text. A header the window shows whose tail is not in the cells (cut by the pane edge, say) is
// reported missing.
func storyboardFoldParts(model Model, grid cellGrid) []storyboardPart {
	var parts []storyboardPart
	used := map[[2]int]bool{}
	for _, id := range model.windowOrder {
		// Review paints semantic file disclosures, not the document's
		// backing fold capsules. Ordinary source panes still draw capsules.
		if _, semanticReview := model.taskReviews[id]; semanticReview {
			continue
		}
		window := model.windows[id]
		gutter, hasGutter := model.windowGutter(id)
		_, height := model.windowRenderDimensions(window, hasGutter, gutter)
		painted := model.windowVisibleRows(window, model.presentationSourceStart(window, height), height)
		for _, row := range painted.rows {
			tail, ok := storyboardFoldTail(row)
			if !ok {
				continue
			}
			x, y := findFoldTail(grid, tail.text, used)
			for _, part := range tail.parts {
				if x < 0 {
					parts = append(parts, storyboardPart{Part: part.Part, Text: part.Text, Missing: true})
					continue
				}
				part.Frame[0] += x
				part.Frame[1] = y
				parts = append(parts, part)
			}
			if x >= 0 {
				used[[2]int{x, y}] = true
			}
		}
	}
	return parts
}

// foldTailParts is a closed fold header's tail as the BEAM composed it: its text from the capsule's first cell to the
// end of the row, and its parts with columns counted from that cell.
type foldTailParts struct {
	text  string
	parts []storyboardPart
}

// foldCountText matches a fold's count, "1 line" or "6 lines".
var foldCountText = regexp.MustCompile(`^[0-9]+ lines?$`)

// storyboardFoldTail reads a closed fold header's tail by span: the capsule is the tinted span that holds the row's last
// ⋯ (foldCapsuleColumn), the count is the last span after it when its text is a count, and the closer, when the fold has
// one, is every span between them. A window fold ends with its capsule or its closer; a decoration fold's row starts
// with its capsule, which is marked so, and ends with its count.
func storyboardFoldTail(row protocol.WindowRow) (foldTailParts, bool) {
	start, ok := foldCapsuleColumn(row)
	if !ok {
		return foldTailParts{}, false
	}
	var capsule protocol.Span
	var after []protocol.Span
	for _, span := range row.Spans {
		switch {
		case span.StartCol == start && span.BG != 0:
			capsule = span
		case span.StartCol >= start && span.EndCol > span.StartCol:
			after = append(after, span)
		}
	}
	part := func(name string, first, last uint16) storyboardPart {
		return storyboardPart{Part: name, Frame: [4]int{int(first - start), 0, int(last - first), 1},
			Text: strings.TrimSpace(columnText(row.Text, int(first), int(last)))}
	}
	tail := foldTailParts{text: columnText(row.Text, int(start), displayWidth(row.Text))}
	capsulePart := part("editor.foldCapsule", capsule.StartCol, capsule.EndCol)
	if start == 0 {
		capsulePart.Fold = "decoration"
	}
	tail.parts = append(tail.parts, capsulePart)
	var count *protocol.Span
	if n := len(after); n > 0 && foldCountText.MatchString(columnText(row.Text, int(after[n-1].StartCol), int(after[n-1].EndCol))) {
		count, after = &after[n-1], after[:n-1]
	}
	if len(after) > 0 {
		tail.parts = append(tail.parts, part("editor.foldCloser", after[0].StartCol, after[len(after)-1].EndCol))
	}
	if count != nil {
		tail.parts = append(tail.parts, part("editor.foldCount", count.StartCol, count.EndCol))
	}
	return tail, capsule.EndCol > capsule.StartCol
}

// columnText is the text between two display columns.
func columnText(text string, start, end int) string {
	var out strings.Builder
	column := 0
	for _, r := range text {
		if column >= start && column < end {
			out.WriteRune(r)
		}
		column += displayWidth(string(r))
	}
	return out.String()
}

// findFoldTail is the first cell, row by row, where a fold's tail starts and no other fold's tail was found.
func findFoldTail(grid cellGrid, tail string, used map[[2]int]bool) (int, int) {
	for y := range grid {
		for from := 0; from < len(grid[y]); {
			x := grid.find(y, from, len(grid[y]), tail)
			if x < 0 {
				break
			}
			if !used[[2]int{x, y}] {
				return x, y
			}
			from = x + 1
		}
	}
	return -1, -1
}

func storyboardActMenuPart(model Model, grid cellGrid) storyboardPart {
	_, menu := model.floatingActMenu()
	part := storyboardPart{Part: "actMenu.panel", Missing: true}
	box := menu.box
	right, bottom := box.X+box.Width-1, box.Y+box.Height-1
	if box.Width < 2 || box.Height < 2 || box.X < 0 || box.Y < 0 || bottom >= len(grid) ||
		right >= len(grid[box.Y]) || right >= len(grid[bottom]) {
		return part
	}
	if grid[box.Y][box.X] == "╭" && grid[box.Y][right] == "╮" &&
		grid[bottom][box.X] == "╰" && grid[bottom][right] == "╯" {
		part.Frame = [4]int{box.X, box.Y, box.Width, box.Height}
		part.Missing = false
	}
	return part
}

func storyboardAgentQueueParts(model Model, grid cellGrid) []storyboardPart {
	v := model.queueViewport
	if v.box.Height == 0 {
		return nil
	}
	queue := model.agentQueue()
	var parts []storyboardPart
	add := func(name, text string, y, from, to int, required bool) int {
		if text == "" || y >= len(grid) {
			return from
		}
		x, width, truncated := findLabel(grid, y, from, to, sanitizeTerminalText(text), nil)
		if x < 0 {
			if required {
				parts = append(parts, storyboardPart{Part: name, Text: text, Missing: true})
			}
			return from
		}
		if truncated {
			width++ // the ellipsis is part of the displayed span
		}
		parts = append(parts, storyboardPart{Part: name, Frame: [4]int{x, y, width, 1}, Text: text, Truncated: truncated, Ellipsis: truncated})
		return x + width
	}
	right := v.box.X + v.box.Width
	end := add("queue.title", queue.Title, v.box.Y, v.box.X, right, true)
	add("queue.summary", queue.Summary, v.box.Y, end, right, true)
	for i, hint := range queue.Hints {
		if zone := model.zones.Get(agentQueueHintZone(i)); zone != nil {
			end := add("queue.hintKey", hint.Key, zone.StartY, zone.StartX, zone.EndX+1, true)
			add("queue.hintLabel", hint.Label, zone.StartY, end, zone.EndX+1, true)
		}
	}
	for offset := range v.bodyRows() {
		index, y := model.queueScroll.first+offset, v.box.Y+len(v.header)+offset
		var row generated.AgentQueueRow
		switch {
		case len(v.empty) != 0:
			if i := index - v.emptyActions; i >= 0 {
				action := queue.Empty.Actions[i]
				end := add("empty.actionKey", action.Key, y, v.box.X, right, false)
				add("empty.actionLabel", action.Label, y, end, right, false)
			} else {
				end := add("empty.glyph", queue.Empty.Glyph, y, v.box.X, right, false)
				add("empty.title", queue.Empty.Title, y, end, right, false)
				add("empty.why", queue.Empty.Why, y, v.box.X, right, false)
			}
			continue
		case index < len(queue.Pending):
			row = queue.Pending[index]
		case index < len(queue.Pending)+len(v.note):
			add("queue.removedNote", v.note[index-len(queue.Pending)], y, v.box.X, right, false)
			continue
		default:
			row = queue.Removed[index-len(queue.Pending)-len(v.note)]
		}
		end := add("queue.rowLabel", row.Label, y, v.box.X, right, false)
		add("queue.rowPreview", row.Preview, y, end, right, false)
	}
	return parts
}

func whichKeyParts(which protocol.WhichKey, grid cellGrid) []storyboardPart {
	panel, ok := grid.box()
	if !ok {
		return []storyboardPart{{Part: "whichKey.panel", Missing: true}}
	}
	parts := []storyboardPart{{Part: "whichKey.panel", Frame: panel}}
	left, right := panel[0]+1, panel[0]+panel[2]-1
	top, bottom := panel[1]+1, panel[1]+panel[3]-1
	// The breadcrumb sits in the top border: the path's crumbs, joined by ›.
	if len(which.Breadcrumb) > 0 {
		crumbs := make([]string, 0, len(which.Breadcrumb))
		for _, crumb := range which.Breadcrumb {
			crumbs = append(crumbs, strings.TrimSpace(crumb.Key+" "+crumb.Label))
		}
		text := strings.Join(crumbs, " › ")
		if x := grid.find(panel[1], panel[0], right, text); x >= 0 {
			parts = append(parts, storyboardPart{Part: "whichKey.breadcrumb", Frame: [4]int{x, panel[1], len([]rune(text)), 1}, Text: text})
		}
	}
	// Each section's name sits above its first column; scanning top-down finds the heading row before any label
	// that repeats the word.
	seen := map[string]bool{}
	for _, entry := range which.Entries {
		title := strings.TrimSpace(entry.Section)
		if title == "" || seen[title] {
			continue
		}
		seen[title] = true
		for y := top; y < bottom; y++ {
			if x := grid.find(y, left, right, title); x >= 0 {
				parts = append(parts, storyboardPart{Part: "whichKey.groupName", Frame: [4]int{x, y, len([]rune(title)), 1}, Text: title})
				break
			}
		}
	}
	// Each entry is found by its label; its key is the nearest match of the key text before it on that row, and its
	// count the text after it.
	used := map[[2]int]bool{}
	for _, entry := range which.Entries {
		label := strings.TrimSpace(entry.Label)
		key := strings.TrimSpace(entry.Key)
		found := false
		for y := top; y < bottom && !found; y++ {
			x, shown, truncated := findLabel(grid, y, left, right, label, used)
			if x < 0 {
				continue
			}
			keyX := lastBefore(grid, y, left, x, key)
			if keyX < 0 {
				continue
			}
			used[[2]int{x, y}] = true
			labelStart := firstInk(grid, y, keyX+len([]rune(key)), x)
			ellipsis := truncated && x+shown < right && grid[y][x+shown] == "…"
			parts = append(parts,
				storyboardPart{Part: "whichKey.entryKey", Frame: [4]int{keyX, y, len([]rune(key)), 1}, Text: key},
				storyboardPart{Part: "whichKey.entryLabel", Frame: [4]int{labelStart, y, x + shown - labelStart, 1}, Text: label,
					Truncated: truncated, Ellipsis: ellipsis},
			)
			if count := strings.TrimSpace(entry.Count); count != "" && !truncated {
				if cx := grid.find(y, x+shown, right, count); cx >= 0 {
					parts = append(parts, storyboardPart{Part: "whichKey.entryCount", Frame: [4]int{cx, y, len([]rune(count)), 1}, Text: count})
				}
			}
			found = true
		}
		if !found {
			parts = append(parts, storyboardPart{Part: "whichKey.entry", Text: key + " " + label, Missing: true})
		}
	}
	return parts
}

// findLabel finds the description on row y, whole or shortened with an ellipsis, and says how many cells are shown.
func findLabel(grid cellGrid, y, from, to int, text string, used map[[2]int]bool) (int, int, bool) {
	runes := []rune(text)
	for length := len(runes); length >= min(3, len(runes)); length-- {
		for start := from; start < to; {
			x := grid.find(y, start, to, string(runes[:length]))
			if x < 0 {
				break
			}
			truncated := length < len(runes)
			if !used[[2]int{x, y}] && (!truncated || (x+length < min(to, len(grid[y])) && grid[y][x+length] == "…")) {
				return x, length, truncated
			}
			start = x + 1
		}
	}
	return -1, 0, false
}

func lastBefore(grid cellGrid, y, from, before int, text string) int {
	found := -1
	for x := from; x < before; {
		at := grid.find(y, x, before, text)
		if at < 0 {
			break
		}
		found = at
		x = at + 1
	}
	return found
}

// firstInk is the first non-blank cell in [from, to), or to when the range is blank: where a label's glyph begins.
func firstInk(grid cellGrid, y, from, to int) int {
	for x := from; x < to; x++ {
		if strings.TrimSpace(grid[y][x]) != "" {
			return x
		}
	}
	return to
}

// modelineParts finds each segment's visible words on the modeline row, in the order the BEAM sent them. The row is
// the one near the bottom that shows the first left segment. A left segment that is not there is reported missing; a
// right segment may be dropped on purpose (the TUI drops the lowest-priority right segments to fit), so it is not.
func modelineParts(status protocol.StatusBar, grid cellGrid) []storyboardPart {
	var left []protocol.StatusSegment
	for _, segment := range status.Left {
		if strings.TrimSpace(segment.Text) != "" {
			left = append(left, segment)
		}
	}
	if len(left) == 0 {
		return nil
	}
	first := strings.TrimSpace(left[0].Text)
	y := -1
	for row := len(grid) - 1; row >= max(len(grid)-3, 0) && y < 0; row-- {
		if grid.find(row, 0, len(grid[row]), first) >= 0 {
			y = row
		}
	}
	if y < 0 {
		return []storyboardPart{{Part: "modeline", Text: first, Missing: true}}
	}
	parts := []storyboardPart{{Part: "modeline", Frame: [4]int{0, y, len(grid[y]), 1}}}
	x := 0
	for index, segment := range left {
		text := strings.TrimSpace(segment.Text)
		at := grid.find(y, x, len(grid[y]), text)
		mark := modelineMarkWidth(segment)
		// A segment with a compact form collapses to its mark and compact words instead of dropping; with no compact
		// words the mark alone is the segment.
		if at < 0 && segment.HasCompact {
			if compact := strings.TrimSpace(segment.Compact); compact != "" {
				text = compact
			} else if state, ok := generated.SpineStateFromWire(segment.State); ok {
				text, mark = state.Token().Glyph, 0
			}
			at = grid.find(y, x, len(grid[y]), text)
		}
		if at < 0 {
			parts = append(parts, storyboardPart{Part: "modeline.segment", Text: segment.Name + ": " + text, Missing: true})
			continue
		}
		start, end := at, at+len([]rune(text))
		// The first segment's words can follow a mode glyph the frontend draws itself; the segment starts at the row's
		// first ink, so the leading inset is measured to what the user sees first.
		if index == 0 {
			start = min(start, firstInk(grid, y, 0, at))
		}
		// The mode pill's padding is part of the pill (anatomy.md: Mode pill padding), so its frame spans it.
		if segment.Name == "mode" {
			pad := modelinePillPaddingH.cols()
			start, end = max(start-pad, 0), end+pad
		}
		// A segment's mark (a state glyph, or E and W before diagnostic counts) is part of the segment.
		if mark > 0 && start-mark >= 0 {
			start -= mark
		}
		parts = append(parts, storyboardPart{Part: "modeline.segment", Frame: [4]int{start, y, end - start, 1}, Text: segment.Name + ": " + text})
		x = end
	}
	for _, segment := range status.Right {
		text := strings.TrimSpace(segment.Text)
		if text == "" {
			continue
		}
		if at := grid.find(y, x, len(grid[y]), text); at >= 0 {
			parts = append(parts, storyboardPart{Part: "modeline.segment", Frame: [4]int{at, y, len([]rune(text)), 1}, Text: segment.Name + ": " + text})
			x = at + len([]rune(text))
		}
	}
	return parts
}

// modelineMarkWidth is the cells a segment's mark and its gap take before the segment's words.
func modelineMarkWidth(segment protocol.StatusSegment) int {
	if _, ok := generated.SpineStateFromWire(segment.State); ok || segment.Name == "errors" || segment.Name == "warnings" {
		return 1 + modelineGlyphToWords.cols()
	}
	return 0
}

// A surface the semantic model says is on screen but the locator cannot find is reported missing, so the audit fails
// the frame instead of skipping the rules it would have measured.
func TestStoryboardPartsReportWhatTheyCannotFind(t *testing.T) {
	grid := cellGrid{
		strings.Split("hello     ", ""),
		strings.Split(" NORMAL  x", ""),
	}
	which := protocol.WhichKey{Visible: true, Entries: []generated.WhichKeyEntry{{Key: "f", Label: "Find file"}}}
	if parts := whichKeyParts(which, grid); len(parts) != 1 || parts[0].Part != "whichKey.panel" || !parts[0].Missing {
		t.Fatalf("a which-key panel without its border is missing, got %+v", parts)
	}

	status := protocol.StatusBar{Left: []protocol.StatusSegment{{Name: "mode", Text: "NORMAL"}, {Name: "file", Text: "a.ex"}}}
	parts := modelineParts(status, grid)
	missing := []string{}
	for _, part := range parts {
		if part.Missing {
			missing = append(missing, part.Text)
		}
	}
	if len(missing) != 1 || missing[0] != "file: a.ex" {
		t.Fatalf("a left segment that is not drawn is missing, got %+v", parts)
	}

	if parts := modelineParts(protocol.StatusBar{Left: []protocol.StatusSegment{{Name: "mode", Text: "INSERT"}}}, grid); len(parts) != 1 || !parts[0].Missing {
		t.Fatalf("a modeline whose first segment is not drawn is missing, got %+v", parts)
	}
}

// A segment the TUI collapsed to its compact form is located by that form: its compact words, or its state mark alone.
func TestStoryboardPartsLocateACollapsedModelineSegment(t *testing.T) {
	glyph := generated.StateNeedsYou.Token().Glyph
	grid := cellGrid{strings.Split(" NORMAL  "+glyph+" 2 a.ex", "")}
	status := protocol.StatusBar{Left: []protocol.StatusSegment{
		{Name: "mode", Text: "NORMAL"},
		{Name: "minga", Text: "Minga here", State: 2, HasCompact: true},
		{Name: "tasks", Text: "2 tasks", Compact: "2", HasCompact: true},
		{Name: "file", Text: "a.ex"},
	}}
	frames := map[string][4]int{}
	for _, part := range modelineParts(status, grid) {
		if part.Missing {
			t.Fatalf("a collapsed segment was reported missing: %+v", part)
		}
		frames[part.Text] = part.Frame
	}
	if frame := frames["minga: "+glyph]; frame != [4]int{9, 0, 1, 1} {
		t.Fatalf("the mark-only segment should span its mark, got %+v", frames)
	}
	if frame := frames["tasks: 2"]; frame != [4]int{11, 0, 1, 1} {
		t.Fatalf("the compact segment should span its compact words, got %+v", frames)
	}
}

func TestStoryboardWhichKeyKeepsLabelsWithSharedPrefixesOnTheirOwnRows(t *testing.T) {
	grid := cellGrid{
		strings.Split("╭──────────────────────────────╮", ""),
		strings.Split("│ f Find file    m Filetype ›  │", ""),
		strings.Split("│ f Files ›                    │", ""),
		strings.Split("╰──────────────────────────────╯", ""),
	}
	which := protocol.WhichKey{Visible: true, Entries: []generated.WhichKeyEntry{
		{Key: "f", Label: "Files ›"},
		{Key: "m", Label: "Filetype ›"},
	}}

	rows := map[string]int{}
	for _, part := range whichKeyParts(which, grid) {
		if part.Missing || part.Truncated {
			t.Fatalf("both labels fit in distinct rows, got %+v", part)
		}
		if part.Part == "whichKey.entryLabel" {
			rows[part.Text] = part.Frame[1]
		}
	}
	if len(rows) != 2 || rows["Files ›"] != 2 || rows["Filetype ›"] != 1 {
		t.Fatalf("label rows = %v, want Files in row 2 and Filetype in row 1", rows)
	}
}

// The layout audit measures a closed fold's capsule and closer where the semantic row says they are; a header whose tail
// the window does not draw is reported missing.
func TestStoryboardFoldPartsFindTheCapsuleAndCloserOfEachClosedHeader(t *testing.T) {
	header := "def merge(a, b) do  ⋯  end"
	rows := []protocol.WindowRow{
		{ID: 1, ContentHash: 1, BufferLine: 28, SourceLines: 1, Text: "@spec merge(t(), t()) :: t()"},
		{ID: 2, ContentHash: 2, BufferLine: 29, SourceLines: 7, Kind: protocol.WindowRowFoldStart, Text: header,
			Spans: append(foldTail(19, ""), protocol.Span{StartCol: 23, EndCol: 26, FG: 0xCA9EE6})},
		{ID: 3, ContentHash: 3, BufferLine: 36, SourceLines: 1, Text: "@doc false"},
	}
	entries := []protocol.GutterEntry{{BufferLine: 28}, {BufferLine: 29, DisplayType: 1, FoldEndLine: 35}, {BufferLine: 36}}
	model := applyTo(t, New(48, uint16(len(rows)+2), nil), beginFrame(1, 0), testThemeCommand(), commitFrame(1))
	gutter := protocol.Gutter{WindowID: 7, ContentHeight: uint16(len(rows)), CursorLine: 28, LineNumberStyle: 1,
		LineNumberWidth: 3, SignColWidth: 3, Entries: entries}
	model.gutters = map[uint16]protocol.Gutter{7: gutter}
	model.putWindow(protocol.WindowContent{ID: 7, Rows: rows})
	grid := cellGrid{}
	for _, line := range model.renderWindowRows(model.windows[7]) {
		canvas := lipgloss.NewCanvas(48, 1).Compose(lipgloss.NewLayer(line))
		row := make([]string, 48)
		for x := range row {
			row[x] = " "
			if cell := canvas.CellAt(x, 0); cell != nil && cell.Content != "" {
				row[x] = cell.Content
			}
		}
		grid = append(grid, row)
	}

	parts := storyboardFoldParts(model, grid)
	text := gutterRenderWidth(gutter)
	want := []storyboardPart{
		{Part: "editor.foldCapsule", Frame: [4]int{text + 19, 1, 3, 1}, Text: "⋯"},
		{Part: "editor.foldCloser", Frame: [4]int{text + 23, 1, 3, 1}, Text: "end"},
	}
	if len(parts) != len(want) || parts[0] != want[0] || parts[1] != want[1] {
		t.Fatalf("fold parts = %+v; want %+v", parts, want)
	}

	// A narrower pane cuts the tail off, so the parts the row promises are missing.
	narrow := cellGrid{}
	for _, row := range grid {
		narrow = append(narrow, row[:text+21])
	}
	for _, part := range storyboardFoldParts(model, narrow) {
		if !part.Missing {
			t.Fatalf("a cut tail is found: %+v", part)
		}
	}
}

func TestStoryboardFoldPartsDoesNotExpectBackingCapsulesInSemanticReview(t *testing.T) {
	model, _ := reviewTreeFixture(t, make(chan []byte, 64))
	buffer := uv.NewScreenBuffer(80, 24)
	uv.NewStyledString(model.View().Content).Draw(buffer, buffer.Bounds())
	grid := newCellGrid(buffer, 80, 24)
	for _, part := range storyboardFoldParts(model, grid) {
		if part.Part == "editor.foldCapsule" {
			t.Fatalf("semantic tree was audited as a document fold: %+v", part)
		}
	}
}

// A window fold's header keeps its closing word after the capsule, in its own colours, or ends with the capsule; only a
// decoration fold's row, which starts with its capsule, draws a count. The audit finds each part where the row's spans
// put it.
func TestStoryboardFoldTailReadsTheCloserOrTheDecorationCount(t *testing.T) {
	keyword := protocol.Span{StartCol: 23, EndCol: 26, FG: 0xCA9EE6}
	for _, tc := range []struct {
		name string
		row  protocol.WindowRow
		want []storyboardPart
	}{
		{"closer", protocol.WindowRow{Kind: protocol.WindowRowFoldStart, Text: "def merge(a, b) do  ⋯  end",
			Spans: append(foldTail(19, ""), keyword)},
			[]storyboardPart{
				{Part: "editor.foldCapsule", Frame: [4]int{0, 0, 3, 1}, Text: "⋯"},
				{Part: "editor.foldCloser", Frame: [4]int{4, 0, 3, 1}, Text: "end"},
			}},
		{"capsule alone", protocol.WindowRow{Kind: protocol.WindowRowFoldStart, Text: "def merge(a, b) do  ⋯ ",
			Spans: foldTail(19, "")},
			[]storyboardPart{{Part: "editor.foldCapsule", Frame: [4]int{0, 0, 3, 1}, Text: "⋯"}}},
		{"decoration count", protocol.WindowRow{Kind: protocol.WindowRowFoldStart, Text: " ⋯  6 lines", Spans: foldTail(0, "6 lines")},
			[]storyboardPart{
				{Part: "editor.foldCapsule", Frame: [4]int{0, 0, 3, 1}, Text: "⋯", Fold: "decoration"},
				{Part: "editor.foldCount", Frame: [4]int{4, 0, 7, 1}, Text: "6 lines"},
			}},
		{"closer alone", protocol.WindowRow{Kind: protocol.WindowRowFoldStart, Text: "a = [ ⋯ ]  ⋯  ]",
			Spans: []protocol.Span{{StartCol: 10, EndCol: 13, FG: foldTestText, BG: foldTestCapsule}, {StartCol: 14, EndCol: 15}}},
			[]storyboardPart{
				{Part: "editor.foldCapsule", Frame: [4]int{0, 0, 3, 1}, Text: "⋯"},
				{Part: "editor.foldCloser", Frame: [4]int{4, 0, 1, 1}, Text: "]"},
			}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			tail, ok := storyboardFoldTail(tc.row)
			if !ok || len(tail.parts) != len(tc.want) {
				t.Fatalf("tail = %+v, %v; want %+v", tail, ok, tc.want)
			}
			for i, part := range tail.parts {
				if part != tc.want[i] {
					t.Fatalf("part %d = %+v; want %+v", i, part, tc.want[i])
				}
			}
		})
	}
}
