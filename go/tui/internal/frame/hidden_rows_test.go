package frame

import (
	"fmt"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"math/rand"
	"testing"
)

// randomHiddenList draws a store size and a valid 0x0D list for it: ranges start after row 0, ascend, and leave a visible row between two ranges.
func randomHiddenList(random *rand.Rand) (int, []protocol.HiddenRowRange) {
	storeCount := random.Intn(200)
	var ranges []protocol.HiddenRowRange
	for index := 1; index < storeCount; {
		index += random.Intn(6)
		if index >= storeCount || random.Intn(3) == 0 {
			index++
			continue
		}
		count := 1 + random.Intn(min(storeCount-index, 12))
		ranges = append(ranges, protocol.HiddenRowRange{StartRow: uint32(index), RowCount: uint32(count)})
		index += count + 1
	}
	return storeCount, ranges
}

// bruteForceHidden marks every hidden row and lists the visible ones in order.
func bruteForceHidden(storeCount int, ranges []protocol.HiddenRowRange) (hidden []bool, visible []int) {
	hidden = make([]bool, storeCount)
	for _, r := range ranges {
		for index := int(r.StartRow); index < int(r.StartRow+r.RowCount); index++ {
			hidden[index] = true
		}
	}
	for index, isHidden := range hidden {
		if !isHidden {
			visible = append(visible, index)
		}
	}
	return hidden, visible
}

func TestHiddenRowsProjectionMatchesABruteForceWalk(t *testing.T) {
	random := rand.New(rand.NewSource(4388))
	for trial := 0; trial < 500; trial++ {
		storeCount, ranges := randomHiddenList(random)
		projection := newHiddenRows(ranges)
		hidden, visible := bruteForceHidden(storeCount, ranges)
		name := fmt.Sprintf("trial %d store %d ranges %v", trial, storeCount, ranges)
		if err := projection.validate(storeCount); err != nil {
			t.Fatalf("%s: a list inside the store was rejected: %v", name, err)
		}
		if got := storeCount - projection.hiddenCount(); got != len(visible) {
			t.Fatalf("%s: visible count %d, want %d", name, got, len(visible))
		}
		for rank, index := range visible {
			if got := projection.IndexOf(rank); got != index {
				t.Fatalf("%s: rank %d maps to store index %d, want %d", name, rank, got, index)
			}
			if got, ok := projection.RankOf(index); !ok || got != rank {
				t.Fatalf("%s: store index %d has rank %d ok=%v, want %d", name, index, got, ok, rank)
			}
		}
		// Past the last visible row the ranks continue past the store's end.
		if got := projection.IndexOf(len(visible) + 2); got != storeCount+2 {
			t.Fatalf("%s: rank past the end maps to %d, want %d", name, got, storeCount+2)
		}
		next := 0
		for index := 0; index < storeCount; index++ {
			if projection.hidden(index) != hidden[index] {
				t.Fatalf("%s: store index %d hidden = %v, want %v", name, index, projection.hidden(index), hidden[index])
			}
			if _, ok := projection.RankOf(index); ok == hidden[index] {
				t.Fatalf("%s: store index %d has a rank while hidden, or none while visible", name, index)
			}
			// rankAtOrAfter is the rank of the first visible row at or after the index.
			for next < len(visible) && visible[next] < index {
				next++
			}
			if got := projection.RankAtOrAfter(index); got != next {
				t.Fatalf("%s: rank at or after %d = %d, want %d", name, index, got, next)
			}
			if start, ok := projection.rangeStart(index); ok != hidden[index] || (ok && (start == 0 || hidden[start-1] || !hidden[start])) {
				t.Fatalf("%s: range start of %d = %d ok=%v", name, index, start, ok)
			}
		}
		for probe := 0; probe < 10 && len(visible) > 0; probe++ {
			rank, count := random.Intn(len(visible)), 1+random.Intn(len(visible))
			var got []int
			for _, run := range projection.runs(rank, count) {
				if run.count <= 0 {
					t.Fatalf("%s: empty run %+v", name, run)
				}
				for index := run.start; index < run.start+run.count; index++ {
					got = append(got, index)
				}
			}
			want := append([]int(nil), visible[rank:min(rank+count, len(visible))]...)
			for extra := len(want); extra < count; extra++ {
				want = append(want, storeCount+extra-(len(visible)-rank))
			}
			if fmt.Sprint(got) != fmt.Sprint(want) {
				t.Fatalf("%s: runs(%d, %d) cover %v, want %v", name, rank, count, got, want)
			}
		}
	}
}

func TestHiddenRowsListMustEndInsideTheStore(t *testing.T) {
	projection := newHiddenRows([]protocol.HiddenRowRange{{StartRow: 2, RowCount: 3}})
	if projection.validate(5) != nil || projection.validate(4) == nil {
		t.Fatal("a list ending at the store's end must pass and one past it must fail")
	}
	if newHiddenRows(nil).digest == projection.digest || newHiddenRows([]protocol.HiddenRowRange{{StartRow: 2, RowCount: 4}}).digest == projection.digest {
		t.Fatal("two different lists share a digest")
	}
}
