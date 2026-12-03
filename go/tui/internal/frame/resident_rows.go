package frame

import (
	"fmt"

	"github.com/getminga/minga/go/tui/internal/protocol"
)

// Rows is the value-semantic authority for a window's decoded rows.
// Its rope leaves share immutable backing arrays and its radix locator is
// path-copied, so a splice copies metadata proportional to tree depth rather
// than copying or scanning the resident document.
type Rows struct {
	root    *rowRope
	locator *rowLocator
	mode    RowMode
	// hidden is the BEAM's list of hidden store rows; only an unwrapped resident store has one.
	// Every 0x80, A1 and A2 frame replaces it, and A0 leaves the store and its list alone.
	hidden HiddenRows
}

type RowMode byte

const (
	// Windowed rows carry explicit, ordered buffer lines.
	Windowed RowMode = iota
	// Resident is a complete store with an unwrapped presentation.
	Resident
	// Wrapped is a complete store with a wrapped presentation.
	// It uses the same source-line rule as Resident.
	Wrapped
)

func (s Rows) Complete() bool { return s.mode != Windowed }

// Mode describes the committed row coordinate space.
func (s Rows) Mode() RowMode { return s.mode }

// SameRows reports whether two snapshots share the exact same row tree.
// Hidden ranges are independent of the tree.
func (s Rows) SameRows(other Rows) bool { return s.root == other.root }

func (s Rows) Hidden() HiddenRows { return s.hidden }

// WithHidden is a temporary projection over the same rows, for painting a fold
// transition without changing the committed snapshot.
func (s Rows) WithHidden(hidden HiddenRows) Rows {
	s.hidden = hidden
	return s
}

// rowRope aggregates let every source-line lookup descend once and scan at most one leaf.
// A row's current source line is the sum of the source-line counts before its group's count-bearing row.
type rowRope struct {
	left, right *rowRope
	rows        []protocol.WindowRow
	count       int
	// lines is the sum of the rows' source-line counts.
	lines int
	// tailLines is the count of the last count-bearing row, or 0 if none.
	tailLines int
	// firstKind and lastKind let a parent see the rows at its seam.
	firstKind, lastKind byte
	// orphans counts wrap continuations that follow a virtual or block row.
	orphans int
	height  int
}

const residentLeafRows = 256

func newResidentRows(rows []protocol.WindowRow, mode RowMode) (Rows, error) {
	store := Rows{mode: mode}
	leaves := make([]*rowRope, 0, (len(rows)+residentLeafRows-1)/residentLeafRows)
	var previousBufferLine uint32
	hasPreviousBufferLine := false
	for start := 0; start < len(rows); start += residentLeafRows {
		end := min(start+residentLeafRows, len(rows))
		owned := append([]protocol.WindowRow(nil), rows[start:end]...)
		leaves = append(leaves, ropeLeaf(owned))
		for _, row := range owned {
			if err := checkStoreRow(row, mode); err != nil {
				return Rows{}, err
			}
			if mode == Windowed && hasPreviousBufferLine && row.BufferLine < previousBufferLine {
				return Rows{}, fmt.Errorf("resident rows out of buffer-line order")
			}
			previousBufferLine = row.BufferLine
			hasPreviousBufferLine = true
			// ID zero is the protocol's uncached/synthetic row sentinel. It is
			// resident by index but intentionally absent from the ref locator.
			if row.ID == 0 {
				continue
			}
			if store.locator.get(row.ID) != nil {
				return Rows{}, fmt.Errorf("duplicate row id")
			}
			store.locator = store.locator.put(row.ID, row)
		}
	}
	store.root = buildRope(leaves)
	return store, nil
}

// checkStoreRow holds the rules a complete store can judge from one row.
// Rules that need a row's neighbours hold on the final store instead.
func checkStoreRow(row protocol.WindowRow, mode RowMode) error {
	if mode == Windowed {
		return nil
	}
	if !row.ValidSourceLines() {
		return fmt.Errorf("resident row source-line count does not fit its kind")
	}
	if mode == Resident && row.Kind == protocol.WindowRowWrapContinuation {
		return fmt.Errorf("wrap continuation in an unwrapped resident store")
	}
	// An unwrapped resident store keeps a row for every line, so a fold header stands for its own line only.
	if mode == Resident && row.Kind == protocol.WindowRowFoldStart && row.SourceLines != 1 {
		return fmt.Errorf("resident fold header standing for more than its own line")
	}
	return nil
}

// WithWireHiddenRows installs the hidden list of a 0x80, A1 or A2 frame; an absent section installs an empty list.
// The section is legal only on an unwrapped resident store, which a delta header cannot say, so the retained mode decides.
func (s Rows) WithWireHiddenRows(window protocol.WindowContent) (Rows, error) {
	if window.HiddenRowsSet && s.mode != Resident {
		return s, fmt.Errorf("hidden rows outside an unwrapped resident store")
	}
	s.hidden = newHiddenRows(window.HiddenRows)
	return s, nil
}

// VisibleCount is the number of rows that show: the store rows less the hidden ones.
func (s Rows) VisibleCount() int { return s.Count() - s.hidden.hiddenCount() }

// VisibleRows returns up to count rows that show from a visible rank, with the store index of each.
// It fetches each run of consecutive visible rows with one descent, so a hidden range costs nothing however long it is.
func (s Rows) VisibleRows(rank, count int) ([]protocol.WindowRow, []int) {
	rank = max(rank, 0)
	count = min(count, s.VisibleCount()-rank)
	if count <= 0 {
		return nil, nil
	}
	rows := make([]protocol.WindowRow, 0, count)
	indices := make([]int, 0, count)
	for _, run := range s.hidden.runs(rank, count) {
		rows = append(rows, s.RangeRows(run.start, run.count)...)
		for index := run.start; index < run.start+run.count; index++ {
			indices = append(indices, index)
		}
	}
	return rows, indices
}

func buildRope(nodes []*rowRope) *rowRope {
	if len(nodes) == 0 {
		return nil
	}
	for len(nodes) > 1 {
		next := make([]*rowRope, 0, (len(nodes)+1)/2)
		for i := 0; i < len(nodes); i += 2 {
			if i+1 == len(nodes) {
				next = append(next, nodes[i])
				continue
			}
			next = append(next, ropeBranch(nodes[i], nodes[i+1]))
		}
		nodes = next
	}
	return nodes[0]
}

func ropeLeaf(rows []protocol.WindowRow) *rowRope {
	if len(rows) == 0 {
		return nil
	}
	leaf := &rowRope{rows: rows, count: len(rows), height: 1, firstKind: rows[0].Kind, lastKind: rows[len(rows)-1].Kind}
	for i := range rows {
		if count := int(rows[i].SourceLines); count > 0 {
			leaf.lines += count
			leaf.tailLines = count
		}
		if i > 0 && orphanSeam(rows[i-1].Kind, rows[i].Kind) {
			leaf.orphans++
		}
	}
	return leaf
}

// orphanSeam reports a wrap continuation whose previous row has no text to continue.
func orphanSeam(previous, current byte) bool {
	return current == protocol.WindowRowWrapContinuation &&
		(previous == protocol.WindowRowVirtualLine || previous == protocol.WindowRowBlockDecoration)
}

func ropeCount(n *rowRope) int {
	if n == nil {
		return 0
	}
	return n.count
}
func ropeHeight(n *rowRope) int {
	if n == nil {
		return 0
	}
	return n.height
}
func ropeBranch(left, right *rowRope) *rowRope {
	if left == nil {
		return right
	}
	if right == nil {
		return left
	}
	tailLines := left.tailLines
	if right.lines > 0 {
		tailLines = right.tailLines
	}
	orphans := left.orphans + right.orphans
	if orphanSeam(left.lastKind, right.firstKind) {
		orphans++
	}
	return &rowRope{
		left: left, right: right, count: left.count + right.count,
		lines: left.lines + right.lines, tailLines: tailLines,
		firstKind: left.firstKind, lastKind: right.lastKind, orphans: orphans,
		height: max(left.height, right.height) + 1,
	}
}
func ropeBalance(n *rowRope) int {
	if n == nil || n.rows != nil {
		return 0
	}
	return ropeHeight(n.left) - ropeHeight(n.right)
}
func ropeJoin(left, right *rowRope) *rowRope {
	if left == nil {
		return right
	}
	if right == nil {
		return left
	}
	if ropeHeight(left) > ropeHeight(right)+1 {
		return rebalance(ropeBranch(left.left, ropeJoin(left.right, right)))
	}
	if ropeHeight(right) > ropeHeight(left)+1 {
		return rebalance(ropeBranch(ropeJoin(left, right.left), right.right))
	}
	return ropeBranch(left, right)
}
func rebalance(n *rowRope) *rowRope {
	if ropeBalance(n) > 1 {
		if ropeBalance(n.left) < 0 {
			return ropeBranch(ropeBranch(n.left.left, n.left.right.left), ropeBranch(n.left.right.right, n.right))
		}
		return ropeBranch(n.left.left, ropeBranch(n.left.right, n.right))
	}
	if ropeBalance(n) < -1 {
		if ropeBalance(n.right) > 0 {
			return ropeBranch(ropeBranch(n.left, n.right.left.left), ropeBranch(n.right.left.right, n.right.right))
		}
		return ropeBranch(ropeBranch(n.left, n.right.left), n.right.right)
	}
	return n
}
func ropeSplit(n *rowRope, index int) (*rowRope, *rowRope) {
	if n == nil {
		return nil, nil
	}
	if index <= 0 {
		return nil, n
	}
	if index >= n.count {
		return n, nil
	}
	if n.rows != nil {
		return ropeLeaf(n.rows[:index]), ropeLeaf(n.rows[index:])
	}
	leftCount := ropeCount(n.left)
	if index < leftCount {
		a, b := ropeSplit(n.left, index)
		return a, ropeJoin(b, n.right)
	}
	if index == leftCount {
		return n.left, n.right
	}
	a, b := ropeSplit(n.right, index-leftCount)
	return ropeJoin(n.left, a), b
}
func ropeGet(n *rowRope, index int) (protocol.WindowRow, bool) {
	if n == nil || index < 0 || index >= n.count {
		return protocol.WindowRow{}, false
	}
	if n.rows != nil {
		return n.rows[index], true
	}
	if index < ropeCount(n.left) {
		return ropeGet(n.left, index)
	}
	return ropeGet(n.right, index-ropeCount(n.left))
}
func ropeRange(n *rowRope, start, end int, out *[]protocol.WindowRow) {
	if n == nil || start >= end || end <= 0 || start >= n.count {
		return
	}
	if n.rows != nil {
		lo, hi := max(start, 0), min(end, len(n.rows))
		*out = append(*out, n.rows[lo:hi]...)
		return
	}
	lc := ropeCount(n.left)
	ropeRange(n.left, start, end, out)
	ropeRange(n.right, start-lc, end-lc, out)
}

func (s Rows) Count() int { return ropeCount(s.root) }

// LineCount is the number of source lines a complete store stands for: the sum of its rows' counts.
// A windowed store reports its row count.
func (s Rows) LineCount() int {
	if !s.Complete() {
		return s.Count()
	}
	if s.root == nil {
		return 0
	}
	return s.root.lines
}

// locate returns the row at a store index of a complete store with its current source line, and the line the next group starts at.
func (s Rows) locate(index int) (protocol.WindowRow, int, int) {
	node, lines, tail := s.root, 0, 0
	for node.rows == nil {
		if index < node.left.count {
			node = node.left
			continue
		}
		index -= node.left.count
		lines += node.left.lines
		if node.left.lines > 0 {
			tail = node.left.tailLines
		}
		node = node.right
	}
	for i := 0; i <= index; i++ {
		if count := int(node.rows[i].SourceLines); count > 0 {
			lines += count
			tail = count
		}
	}
	// lines now includes the group's own count, so the group began tail lines earlier.
	return node.rows[index], lines - tail, lines
}

// lineRow finds the count-bearing row of the group that holds a source line below LineCount.
// It returns the row's store index, the group's first source line and the group's count.
func (s Rows) lineRow(line int) (rank, first, count int) {
	node := s.root
	for node.rows == nil {
		if line < first+node.left.lines {
			node = node.left
			continue
		}
		first += node.left.lines
		rank += node.left.count
		node = node.right
	}
	for i := range node.rows {
		if count := int(node.rows[i].SourceLines); count > 0 {
			if line < first+count {
				return rank + i, first, count
			}
			first += count
		}
	}
	panic("inconsistent resident source-line count")
}

// LineCountRank returns the store index of the count-bearing row of a source line's group.
// A line at or past LineCount returns the end sentinel Count().
func (s Rows) LineCountRank(line int) int {
	if line < 0 || line >= s.LineCount() {
		return s.Count()
	}
	rank, _, _ := s.lineRow(line)
	return rank
}

// LineGroupStart returns the first store index of a source line's group.
// Line 0's group also owns a leading run of rows that stand for no line.
// A line at or past LineCount returns the end sentinel Count().
func (s Rows) LineGroupStart(line int) int {
	if line < 0 || line >= s.LineCount() {
		return s.Count()
	}
	rank, first, _ := s.lineRow(line)
	if first == 0 {
		return 0
	}
	return rank
}

// ShownLine returns the source line whose row presents a line.
// A line shows on its group's count-bearing row, so a line inside a wrapped store's fold shows on the fold header.
// A line whose row is in the hidden list shows on the last row that shows before its range, the way an unwrapped closed fold shows on its header.
// A windowed store, or a line outside the store, returns the line unchanged.
func (s Rows) ShownLine(line int) int {
	if !s.Complete() || line < 0 || line >= s.LineCount() {
		return line
	}
	index, first, _ := s.lineRow(line)
	start, hidden := s.hidden.rangeStart(index)
	if !hidden {
		return first
	}
	row, _ := s.Get(start - 1)
	return int(row.BufferLine)
}

// LastTextLineRank returns the visible rank of the row that carries the document's last line of text.
// A newline at the end of a document ends its last line instead of starting another, as in Neovim, though the store
// still holds the empty line after it. So when the last line's own row is empty and a line comes before it, that line
// is the last line of text. A line a closed fold hides answers with the row that shows it, normally the fold's header.
func (s Rows) LastTextLineRank() int {
	lines := s.LineCount()
	if !s.Complete() || lines == 0 {
		return max(s.VisibleCount()-1, 0)
	}
	line := lines - 1
	if row, ok := s.Get(s.LineCountRank(line)); ok && line > 0 && row.Text == "" {
		line--
	}
	rank, _ := s.hidden.RankOf(s.LineCountRank(s.ShownLine(line)))
	return rank
}

// AnchorRank translates the committed logical top and its visual-row offset to a store index without borrowing rows from the next group.
// Only a wrapped store, which hides no rows, uses it as a presentation rank.
func (s Rows) AnchorRank(scroll protocol.ScrollPresentation) (int, bool) {
	line, offset := int(scroll.AnchorTop), int(scroll.AnchorVisualRowOffset)
	if s.Count() == 0 {
		return 0, line == 0 && offset == 0
	}
	if line >= s.LineCount() {
		return 0, false
	}
	rank, first, count := s.lineRow(line)
	if first == 0 {
		rank = 0
	}
	end := s.LineGroupStart(first + count)
	return rank + offset, offset < end-rank
}

// ValidateComplete checks the invariants a final resident store must hold against its window.
// A windowed store is not checked here.
func (s Rows) ValidateComplete(window protocol.WindowContent) error {
	if !s.Complete() {
		return nil
	}
	if !window.GeometrySet {
		return fmt.Errorf("resident store without geometry")
	}
	if s.Count() != int(window.Geometry.TotalVisualRows) {
		return fmt.Errorf("resident row count mismatch")
	}
	// A count is below 2^26 and a store holds fewer than 2^32 rows, so the sum fits in the 64-bit int of every supported target.
	if uint64(s.LineCount()) != uint64(window.Geometry.TotalLines) {
		return fmt.Errorf("resident source-line count mismatch")
	}
	// A continuation must follow a normal, fold_start or continuation row.
	// With that rule, a leading run of rows without a line holds only virtual and block rows.
	if s.root != nil && (s.root.firstKind == protocol.WindowRowWrapContinuation || s.root.orphans > 0) {
		return fmt.Errorf("wrap continuation without a source row")
	}
	if err := s.hidden.validate(s.Count()); err != nil {
		return err
	}
	if s.mode == Resident {
		anchor, ok := s.AnchorRank(window.Scroll)
		if !ok {
			return fmt.Errorf("resident anchor outside the store")
		}
		if s.hidden.hidden(anchor) {
			return fmt.Errorf("resident anchor on a hidden row")
		}
	}
	return nil
}

func (s Rows) LowerBoundBufferLine(line uint32) int {
	if s.Complete() {
		return s.LineGroupStart(int(line))
	}
	low, high := 0, s.Count()
	for low < high {
		middle := low + (high-low)/2
		row, _ := s.Get(middle)
		if row.BufferLine < line {
			low = middle + 1
		} else {
			high = middle
		}
	}
	return low
}

// get returns the row at a store index.
// A complete store projects its current source line; its retained BufferLine may predate a structural splice.
func (s Rows) Get(index int) (protocol.WindowRow, bool) {
	if !s.Complete() {
		return ropeGet(s.root, index)
	}
	if index < 0 || index >= s.Count() {
		return protocol.WindowRow{}, false
	}
	row, line, _ := s.locate(index)
	row.BufferLine = uint32(line)
	return row, true
}

// RangeRows locates the first row once and walks forward, so a contiguous range costs one descent regardless of its length.
func (s Rows) RangeRows(start, count int) []protocol.WindowRow {
	out := make([]protocol.WindowRow, 0, max(count, 0))
	ropeRange(s.root, start, start+count, &out)
	if !s.Complete() || len(out) == 0 {
		return out
	}
	_, line, next := s.locate(max(start, 0))
	out[0].BufferLine = uint32(line)
	for index := 1; index < len(out); index++ {
		if lines := int(out[index].SourceLines); lines > 0 {
			line = next
			next += lines
		}
		out[index].BufferLine = uint32(line)
	}
	return out
}
func (s Rows) Materialize() []protocol.WindowRow { return s.RangeRows(0, s.Count()) }

func CompatibilityRows(store Rows) []protocol.WindowRow {
	// Legacy tests and non-hot helpers may inspect small windows directly. Large
	// production windows stay exclusively indexed so no frame materializes O(n).
	if store.Count() <= residentLeafRows {
		return store.Materialize()
	}
	return nil
}

func (s Rows) ResolveRows(rows []protocol.WindowRow) (Rows, bool, error) {
	resolved := make([]protocol.WindowRow, len(rows))
	for i, row := range rows {
		if row.Ref {
			found := s.locator.get(row.ID)
			if found == nil || found.ContentHash != row.ContentHash {
				return s, true, fmt.Errorf("missing retained row ref")
			}
			row = *found
		}
		resolved[i] = row
	}
	next, err := newResidentRows(resolved, s.mode)
	return next, false, err
}

// splice returns a staged store. Ref rows resolve through the durable radix
// locator before any deletion, so a miss or malformed splice cannot publish a
// partially changed store.
func (s Rows) Splice(delta protocol.WindowContent, work *RowWork) (Rows, bool, error) {
	if s.Count() != int(delta.BaseRowCount) {
		return s, false, fmt.Errorf("row splice base count mismatch")
	}
	result := s
	offset := 0
	previousStart := -1
	previousEnd := 0
	for _, splice := range delta.RowSplices {
		start, deleteCount := int(splice.StartIndex), int(splice.DeleteCount)
		if start <= previousStart || start < previousEnd || start > s.Count() || deleteCount < 0 || start+deleteCount > s.Count() || (deleteCount == 0 && len(splice.InsertRows) == 0) {
			return s, false, fmt.Errorf("invalid row splice range")
		}
		resolved := make([]protocol.WindowRow, len(splice.InsertRows))
		seen := make(map[uint64]struct{}, len(resolved))
		for i, row := range splice.InsertRows {
			if row.Ref {
				found := s.locator.get(row.ID)
				if found == nil || found.ContentHash != row.ContentHash {
					return s, true, fmt.Errorf("missing retained row splice ref")
				}
				row = *found
			}
			if err := checkStoreRow(row, s.mode); err != nil {
				return s, false, err
			}
			if row.ID != 0 {
				if _, exists := seen[row.ID]; exists {
					return s, false, fmt.Errorf("duplicate inserted row id")
				}
				seen[row.ID] = struct{}{}
			}
			resolved[i] = row
		}
		actual := start + offset
		left, tail := ropeSplit(result.root, actual)
		removed, right := ropeSplit(tail, deleteCount)
		removedRows := make([]protocol.WindowRow, 0, deleteCount)
		ropeRange(removed, 0, deleteCount, &removedRows)
		locator := result.locator
		for _, row := range removedRows {
			if row.ID != 0 {
				locator = locator.delete(row.ID)
			}
		}
		for _, row := range resolved {
			if row.ID == 0 {
				continue
			}
			if existing := locator.get(row.ID); existing != nil {
				return s, false, fmt.Errorf("duplicate row id")
			}
			locator = locator.put(row.ID, row)
		}
		inserted := newRopeOnly(resolved)
		result = Rows{root: ropeJoin(ropeJoin(left, inserted), right), locator: locator, mode: s.mode}
		checkStart := max(actual-1, 0)
		checkEnd := min(actual+len(resolved)+1, result.Count())
		if s.mode == Windowed {
			for index := checkStart + 1; index < checkEnd; index++ {
				previous, _ := result.Get(index - 1)
				current, _ := result.Get(index)
				if current.BufferLine < previous.BufferLine {
					return s, false, fmt.Errorf("retained rows out of buffer-line order")
				}
			}
		}
		offset += len(resolved) - deleteCount
		previousStart = start
		previousEnd = start + deleteCount
		if work != nil {
			work.RowsFetched += deleteCount + len(resolved)
			work.RowChunksTouched += 1
		}
	}
	if result.Count() != int(delta.ResultRowCount) {
		return s, false, fmt.Errorf("row splice result count mismatch")
	}
	return result, false, nil
}

// rows is the owned, ref-resolved splice payload.
func newRopeOnly(rows []protocol.WindowRow) *rowRope {
	if len(rows) == 0 {
		return nil
	}
	leaves := make([]*rowRope, 0, (len(rows)+residentLeafRows-1)/residentLeafRows)
	for i := 0; i < len(rows); i += residentLeafRows {
		leaves = append(leaves, ropeLeaf(rows[i:min(i+residentLeafRows, len(rows))]))
	}
	return buildRope(leaves)
}

// rowLocator is a persistent 16-way radix trie over uint64 IDs. Updating one
// ID path-copies 16 tiny metadata nodes and never clones the resident ID set.
type rowLocator struct {
	value *protocol.WindowRow
	child [16]*rowLocator
}

func (n *rowLocator) get(id uint64) *protocol.WindowRow {
	for depth := 0; depth < 16; depth++ {
		if n == nil {
			return nil
		}
		n = n.child[(id>>uint(60-depth*4))&15]
	}
	if n == nil {
		return nil
	}
	return n.value
}
func (n *rowLocator) put(id uint64, row protocol.WindowRow) *rowLocator {
	return locatorPut(n, id, 0, &row)
}
func locatorPut(n *rowLocator, id uint64, depth int, row *protocol.WindowRow) *rowLocator {
	copyNode := &rowLocator{}
	if n != nil {
		*copyNode = *n
	}
	if depth == 16 {
		copyNode.value = row
		return copyNode
	}
	slot := (id >> uint(60-depth*4)) & 15
	copyNode.child[slot] = locatorPut(copyNode.child[slot], id, depth+1, row)
	return copyNode
}
func (n *rowLocator) delete(id uint64) *rowLocator { return locatorPut(n, id, 0, nil) }
