package frame

import (
	"fmt"
	"sort"

	"github.com/getminga/minga/go/tui/internal/protocol"
)

// HiddenRows maps between the two coordinate spaces of an unwrapped resident store.
// A store index is a row's position in the retained store; a visible rank is its position among the rows that show.
// The BEAM decides which rows are hidden. This type only applies the list it sends, so it holds no fold logic.
// Every lookup is a binary search over the ranges, and building it touches each range once and no row.
type HiddenRows struct {
	// starts and ends hold each range's first store index and the index after its last row, ascending.
	starts, ends []int
	// before[i] is the number of hidden rows in the ranges before range i.
	before []int
	total  int
	// digest identifies the list, so a cache can tell two lists apart without comparing them.
	digest uint64
}

// newHiddenRows builds the projection from a decoded 0x0D list.
// The decoder has already checked the list's shape: non-empty ranges that start after row 0 and ascend with a visible row between two ranges.
func newHiddenRows(ranges []protocol.HiddenRowRange) HiddenRows {
	if len(ranges) == 0 {
		return HiddenRows{}
	}
	h := HiddenRows{
		starts: make([]int, len(ranges)),
		ends:   make([]int, len(ranges)),
		before: make([]int, len(ranges)),
		digest: fnvOffset,
	}
	for i, r := range ranges {
		start, count := int(r.StartRow), int(r.RowCount)
		h.starts[i], h.ends[i], h.before[i] = start, start+count, h.total
		h.total += count
		h.digest = fnvMix(fnvMix(h.digest, uint64(start)), uint64(count))
	}
	return h
}

const (
	fnvOffset = 14695981039346656037
	fnvPrime  = 1099511628211
)

func fnvMix(hash, value uint64) uint64 {
	for i := 0; i < 8; i++ {
		hash ^= (value >> (8 * i)) & 0xFF
		hash *= fnvPrime
	}
	return hash
}

func (h HiddenRows) Empty() bool { return len(h.starts) == 0 }

// Digest is the identity of this hidden range list for presentation caches.
func (h HiddenRows) Digest() uint64 { return h.digest }

// Ranges visits pairs of store indices delimiting each hidden range.
func (h HiddenRows) Ranges(yield func(start, end int) bool) {
	for i, start := range h.starts {
		if !yield(start, h.ends[i]) {
			return
		}
	}
}

// hiddenCount is the number of hidden rows.
func (h HiddenRows) hiddenCount() int { return h.total }

// lastEnd is the store index after the last hidden row, or 0 without hidden rows.
func (h HiddenRows) lastEnd() int {
	if h.Empty() {
		return 0
	}
	return h.ends[len(h.ends)-1]
}

// rangesBefore returns the number of ranges that start at or before a store index.
func (h HiddenRows) rangesBefore(index int) int {
	return sort.Search(len(h.starts), func(i int) bool { return h.starts[i] > index })
}

// hidden reports whether a store index is a hidden row.
func (h HiddenRows) hidden(index int) bool {
	i := h.rangesBefore(index)
	return i > 0 && index < h.ends[i-1]
}

// rangeStart returns the first store index of the range that hides a store index, and false when the row shows.
func (h HiddenRows) rangeStart(index int) (int, bool) {
	i := h.rangesBefore(index)
	if i == 0 || index >= h.ends[i-1] {
		return 0, false
	}
	return h.starts[i-1], true
}

// RankOf returns the visible rank of a store index, and false when the row is hidden.
func (h HiddenRows) RankOf(index int) (int, bool) {
	if h.hidden(index) {
		return h.RankAtOrAfter(index), false
	}
	return h.RankAtOrAfter(index), true
}

// RankAtOrAfter returns the visible rank of the first visible row at or after a store index.
// For a visible row that is its own rank; for a hidden row it is the rank of the row after its range.
func (h HiddenRows) RankAtOrAfter(index int) int {
	i := h.rangesBefore(index)
	if i == 0 {
		return index
	}
	if index < h.ends[i-1] {
		return h.starts[i-1] - h.before[i-1]
	}
	return index - h.before[i-1] - (h.ends[i-1] - h.starts[i-1])
}

// IndexOf returns the store index of a visible rank.
// A rank past the last visible row maps past the store's end by the same distance.
func (h HiddenRows) IndexOf(rank int) int {
	// Range i begins after starts[i]-before[i] visible rows, which ascends strictly because a visible row separates two ranges.
	i := sort.Search(len(h.starts), func(i int) bool { return h.starts[i]-h.before[i] > rank })
	if i == 0 {
		return rank
	}
	return rank + h.before[i-1] + h.ends[i-1] - h.starts[i-1]
}

// visibleRun is a run of consecutive visible rows: count rows from store index start.
type visibleRun struct{ start, count int }

// runs splits count visible rows from a visible rank into runs of consecutive store rows.
// It visits only the ranges that fall inside the span, never the hidden rows.
func (h HiddenRows) runs(rank, count int) []visibleRun {
	if count <= 0 {
		return nil
	}
	index := h.IndexOf(rank)
	runs := make([]visibleRun, 0, 1)
	for i := h.rangesBefore(index); count > 0; i++ {
		length := count
		if i < len(h.starts) {
			length = min(count, h.starts[i]-index)
		}
		runs = append(runs, visibleRun{start: index, count: length})
		count -= length
		if i < len(h.starts) {
			index = h.ends[i]
		}
	}
	return runs
}

// WithRange returns the list with the range that starts at start hiding only the rows from from to end.
// A list without a range at start gains one, and from == end leaves no range there.
// The caller keeps the list's rules: a visible row between two ranges and none past the store.
func (h HiddenRows) WithRange(start, from, end int) HiddenRows {
	ranges := make([]protocol.HiddenRowRange, 0, len(h.starts)+1)
	pending := from < end
	for i, first := range h.starts {
		if first == start {
			continue
		}
		if pending && first > start {
			ranges = append(ranges, protocol.HiddenRowRange{StartRow: uint32(from), RowCount: uint32(end - from)})
			pending = false
		}
		ranges = append(ranges, protocol.HiddenRowRange{StartRow: uint32(first), RowCount: uint32(h.ends[i] - first)})
	}
	if pending {
		ranges = append(ranges, protocol.HiddenRowRange{StartRow: uint32(from), RowCount: uint32(end - from)})
	}
	return newHiddenRows(ranges)
}

// OneRangeAdded returns the one range that more holds and fewer lacks, when every other range is the same in both.
func OneRangeAdded(more, fewer HiddenRows) (start, end int, ok bool) {
	if len(more.starts) != len(fewer.starts)+1 {
		return 0, 0, false
	}
	i := 0
	for i < len(fewer.starts) && more.starts[i] == fewer.starts[i] && more.ends[i] == fewer.ends[i] {
		i++
	}
	for j := i; j < len(fewer.starts); j++ {
		if more.starts[j+1] != fewer.starts[j] || more.ends[j+1] != fewer.ends[j] {
			return 0, 0, false
		}
	}
	return more.starts[i], more.ends[i], true
}

// validate checks the list against the store that holds it: every range ends inside the store.
func (h HiddenRows) validate(storeCount int) error {
	if h.lastEnd() > storeCount {
		return fmt.Errorf("hidden rows past the end of the store")
	}
	return nil
}
