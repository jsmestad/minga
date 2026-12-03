package frametest

import (
	"fmt"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const (
	Normal           = protocol.WindowRowNormal
	FoldStart        = protocol.WindowRowFoldStart
	VirtualLine      = protocol.WindowRowVirtualLine
	BlockDecoration  = protocol.WindowRowBlockDecoration
	WrapContinuation = protocol.WindowRowWrapContinuation
)

// ShapeRow is one row of a test store: a kind, for a fold its count, and whether the BEAM lists the row as hidden.
type ShapeRow struct {
	Kind   byte
	lines  uint32
	Hidden bool
}

func N() ShapeRow             { return ShapeRow{Kind: Normal, lines: 1} }
func V() ShapeRow             { return ShapeRow{Kind: VirtualLine} }
func B() ShapeRow             { return ShapeRow{Kind: BlockDecoration} }
func W() ShapeRow             { return ShapeRow{Kind: WrapContinuation} }
func F(lines uint32) ShapeRow { return ShapeRow{Kind: FoldStart, lines: lines} }

// H is a line hidden by a closed fold, and HV a virtual row anchored on such a line.
func H() ShapeRow  { return ShapeRow{Kind: Normal, lines: 1, Hidden: true} }
func HV() ShapeRow { return ShapeRow{Kind: VirtualLine, Hidden: true} }

// HiddenRanges is the 0x0D list the BEAM sends for a shape: one range per run of hidden rows.
func HiddenRanges(shape []ShapeRow) []protocol.HiddenRowRange {
	var ranges []protocol.HiddenRowRange
	for index, row := range shape {
		if !row.Hidden {
			continue
		}
		if last := len(ranges) - 1; last >= 0 && int(ranges[last].StartRow+ranges[last].RowCount) == index {
			ranges[last].RowCount++
			continue
		}
		ranges = append(ranges, protocol.HiddenRowRange{StartRow: uint32(index), RowCount: 1})
	}
	return ranges
}

// ReferenceVisible walks a shape and returns, for each visible rank, its store index and source line.
// It is the oracle the projection and the presentation must agree with.
func ReferenceVisible(shape []ShapeRow) (storeOf []int, lineOf []int) {
	storeLines, _, _ := ReferenceLines(ShapeRows(1, shape...))
	for index, row := range shape {
		if !row.Hidden {
			storeOf = append(storeOf, index)
			lineOf = append(lineOf, storeLines[index])
		}
	}
	return storeOf, lineOf
}

// PlainShape is count visible lines.
func PlainShape(count int) []ShapeRow {
	shape := make([]ShapeRow, count)
	for i := range shape {
		shape[i] = N()
	}
	return shape
}

// FoldShape closes a fold over lines first to last of a plain shape: the first line becomes the header and the rest hide.
func FoldShape(shape []ShapeRow, first, last int) []ShapeRow {
	out := append([]ShapeRow(nil), shape...)
	out[first] = F(1)
	for line := first + 1; line <= last; line++ {
		out[line] = H()
	}
	return out
}

// ShapeRows builds rows with unique ids from firstID.
// BufferLine is set to a stale value on purpose: a complete store must never read it.
func ShapeRows(firstID uint64, shape ...ShapeRow) []protocol.WindowRow {
	rows := make([]protocol.WindowRow, len(shape))
	for i, s := range shape {
		id := firstID + uint64(i)
		rows[i] = protocol.WindowRow{ID: id, ContentHash: uint32(id), Kind: s.Kind, SourceLines: s.lines, BufferLine: 9_999, Text: fmt.Sprintf("row %d", id)}
	}
	return rows
}

// ReferenceLines applies the source-line rule by a linear walk.
// It is the oracle the rope lookups must agree with.
func ReferenceLines(rows []protocol.WindowRow) (lineOf []int, groupFirst []int, countRow []int) {
	lineOf = make([]int, len(rows))
	line, next := 0, 0
	for rank, row := range rows {
		if count := int(row.SourceLines); count > 0 {
			line = next
			for hidden := 0; hidden < count; hidden++ {
				countRow = append(countRow, rank)
				if line == 0 {
					groupFirst = append(groupFirst, 0)
				} else {
					groupFirst = append(groupFirst, rank)
				}
			}
			next += count
		}
		lineOf[rank] = line
	}
	return lineOf, groupFirst, countRow
}
