package frame

import (
	"fmt"
	"github.com/getminga/minga/go/tui/internal/frame/frametest"
	"github.com/getminga/minga/go/tui/internal/protocol"
	"testing"
)

func assertSourceLines(t *testing.T, store Rows, rows []protocol.WindowRow) {
	t.Helper()
	lineOf, groupFirst, countRow := frametest.ReferenceLines(rows)
	if store.Count() != len(rows) || store.LineCount() != len(countRow) {
		t.Fatalf("store has %d rows and %d lines, want %d and %d", store.Count(), store.LineCount(), len(rows), len(countRow))
	}
	for rank, want := range lineOf {
		row, ok := store.Get(rank)
		if !ok || row.ID != rows[rank].ID || int(row.BufferLine) != want {
			t.Fatalf("rank %d: get = {id:%d line:%d ok:%v}, want {id:%d line:%d}", rank, row.ID, row.BufferLine, ok, rows[rank].ID, want)
		}
	}
	for start := 0; start < len(rows); start += 97 {
		for i, row := range store.RangeRows(start, 300) {
			if int(row.BufferLine) != lineOf[start+i] {
				t.Fatalf("RangeRows(%d) row %d: line %d, want %d", start, start+i, row.BufferLine, lineOf[start+i])
			}
		}
	}
	for line := range countRow {
		if got := store.LineGroupStart(line); got != groupFirst[line] {
			t.Fatalf("line %d: group first rank %d, want %d", line, got, groupFirst[line])
		}
		if got := store.LineCountRank(line); got != countRow[line] {
			t.Fatalf("line %d: count row rank %d, want %d", line, got, countRow[line])
		}
	}
	if got := store.LineGroupStart(len(countRow)); got != len(rows) {
		t.Fatalf("end sentinel = %d, want %d", got, len(rows))
	}
}

func TestResidentSourceLinesFollowCounts(t *testing.T) {
	cases := []struct {
		name       string
		mode       RowMode
		shape      []frametest.ShapeRow
		lines      []int
		groupFirst []int
		countRow   []int
	}{
		{"fold at start", Wrapped, []frametest.ShapeRow{frametest.F(3), frametest.N(), frametest.N()}, []int{0, 3, 4}, []int{0, 0, 0, 1, 2}, []int{0, 0, 0, 1, 2}},
		{"fold at end", Wrapped, []frametest.ShapeRow{frametest.N(), frametest.N(), frametest.F(4)}, []int{0, 1, 2}, []int{0, 1, 2, 2, 2, 2}, []int{0, 1, 2, 2, 2, 2}},
		{"adjacent folds", Wrapped, []frametest.ShapeRow{frametest.N(), frametest.F(2), frametest.F(3), frametest.N()}, []int{0, 1, 3, 6}, []int{0, 1, 1, 2, 2, 2, 3}, []int{0, 1, 1, 2, 2, 2, 3}},
		{"fold of one line", Resident, []frametest.ShapeRow{frametest.N(), frametest.F(1), frametest.N()}, []int{0, 1, 2}, []int{0, 1, 2}, []int{0, 1, 2}},
		{"unwrapped fold keeps a row per hidden line", Resident, []frametest.ShapeRow{frametest.N(), frametest.F(1), frametest.H(), frametest.HV(), frametest.H(), frametest.N()}, []int{0, 1, 2, 2, 3, 4}, []int{0, 1, 2, 4, 5}, []int{0, 1, 2, 4, 5}},
		{"leading virtual rows", Resident, []frametest.ShapeRow{frametest.V(), frametest.B(), frametest.N(), frametest.N()}, []int{0, 0, 0, 1}, []int{0, 3}, []int{2, 3}},
		{"virtual row after a line", Resident, []frametest.ShapeRow{frametest.N(), frametest.V(), frametest.N()}, []int{0, 0, 1}, []int{0, 2}, []int{0, 2}},
		{"virtual row after a fold", Wrapped, []frametest.ShapeRow{frametest.N(), frametest.F(3), frametest.V(), frametest.N()}, []int{0, 1, 1, 4}, []int{0, 1, 1, 1, 3}, []int{0, 1, 1, 1, 3}},
		{"wrapped fold with continuations", Wrapped, []frametest.ShapeRow{frametest.N(), frametest.W(), frametest.F(3), frametest.W(), frametest.W(), frametest.N(), frametest.W()}, []int{0, 0, 1, 1, 1, 4, 4}, []int{0, 2, 2, 2, 5}, []int{0, 2, 2, 2, 5}},
		{"wrapped leading virtual", Wrapped, []frametest.ShapeRow{frametest.V(), frametest.N(), frametest.W(), frametest.B(), frametest.N()}, []int{0, 0, 0, 0, 1}, []int{0, 4}, []int{1, 4}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rows := frametest.ShapeRows(1, tc.shape...)
			store, err := newResidentRows(rows, tc.mode)
			if err != nil {
				t.Fatal(err)
			}
			lineOf, groupFirst, countRow := frametest.ReferenceLines(rows)
			if fmt.Sprint(lineOf, groupFirst, countRow) != fmt.Sprint(tc.lines, tc.groupFirst, tc.countRow) {
				t.Fatalf("reference = %v %v %v, want %v %v %v", lineOf, groupFirst, countRow, tc.lines, tc.groupFirst, tc.countRow)
			}
			assertSourceLines(t, store, rows)
		})
	}
}

// bigFoldShape is a store over three leaves with a fold whose group crosses the first leaf boundary: its header is the last row of leaf 0.
func bigFoldShape() []frametest.ShapeRow {
	shape := make([]frametest.ShapeRow, 0, 700)
	for len(shape) < residentLeafRows-1 {
		shape = append(shape, frametest.N())
	}
	shape = append(shape, frametest.F(40), frametest.W(), frametest.W(), frametest.V(), frametest.B())
	for len(shape) < 700 {
		shape = append(shape, frametest.N())
	}
	return shape
}

func TestResidentSourceLinesAcrossLeaves(t *testing.T) {
	rows := frametest.ShapeRows(1, bigFoldShape()...)
	store, err := newResidentRows(rows, Wrapped)
	if err != nil {
		t.Fatal(err)
	}
	assertSourceLines(t, store, rows)
	header := residentLeafRows - 1
	for _, line := range []int{header, header + 20, header + 39} {
		if got := store.LineCountRank(line); got != header {
			t.Fatalf("hidden line %d resolves to rank %d, want fold header %d", line, got, header)
		}
	}
	// Ranks 256 to 259 open leaf 1 but belong to the fold header's group.
	for rank := residentLeafRows; rank < residentLeafRows+4; rank++ {
		if row, _ := store.Get(rank); int(row.BufferLine) != header {
			t.Fatalf("rank %d projects line %d, want %d", rank, row.BufferLine, header)
		}
	}
	anchor, ok := store.AnchorRank(protocol.ScrollPresentation{AnchorTop: uint32(header + 7), AnchorVisualRowOffset: 4})
	if !ok || anchor != header+4 {
		t.Fatalf("anchor inside the fold = %d ok=%v, want %d", anchor, ok, header+4)
	}
	if _, ok := store.AnchorRank(protocol.ScrollPresentation{AnchorTop: uint32(header), AnchorVisualRowOffset: 5}); ok {
		t.Fatal("an anchor offset past the fold's group was accepted")
	}
}

func TestResidentSplicesChangeFoldCounts(t *testing.T) {
	base := frametest.ShapeRows(1, bigFoldShape()...)
	header := residentLeafRows - 1
	foldRow := func(lines uint32) protocol.WindowRow {
		row := base[header]
		row.SourceLines, row.ContentHash = lines, row.ContentHash+lines
		return row
	}
	opened := frametest.ShapeRows(10_000, frametest.N(), frametest.N(), frametest.N())
	cases := []struct {
		name   string
		splice protocol.WindowRowSplice
		result []protocol.WindowRow
	}{
		{"grow", protocol.WindowRowSplice{StartIndex: uint32(header), DeleteCount: 1, InsertRows: []protocol.WindowRow{foldRow(55)}}, nil},
		{"shrink", protocol.WindowRowSplice{StartIndex: uint32(header), DeleteCount: 1, InsertRows: []protocol.WindowRow{foldRow(2)}}, nil},
		{"open", protocol.WindowRowSplice{StartIndex: uint32(header), DeleteCount: 1, InsertRows: opened}, nil},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			store, err := newResidentRows(base, Wrapped)
			if err != nil {
				t.Fatal(err)
			}
			delta := protocol.WindowContent{
				BaseRowCount: uint32(len(base)), ResultRowCount: uint32(len(base) - 1 + len(tc.splice.InsertRows)),
				RowSplices: []protocol.WindowRowSplice{tc.splice},
			}
			next, miss, err := store.Splice(delta, nil)
			if err != nil || miss {
				t.Fatalf("splice failed: miss=%v err=%v", miss, err)
			}
			want := append(append(append([]protocol.WindowRow(nil), base[:header]...), tc.splice.InsertRows...), base[header+1:]...)
			assertSourceLines(t, next, want)
			// The store before the splice is unchanged.
			assertSourceLines(t, store, base)
		})
	}
}

func TestResidentCountChangeThroughFullRowMovesLaterLines(t *testing.T) {
	rows := frametest.ShapeRows(1, frametest.N(), frametest.F(4), frametest.N(), frametest.N())
	store, err := newResidentRows(rows, Wrapped)
	if err != nil {
		t.Fatal(err)
	}
	if row, _ := store.Get(2); row.BufferLine != 5 {
		t.Fatalf("row after the fold starts on line %d, want 5", row.BufferLine)
	}
	// Same text and spans, one more hidden line: the header arrives as a full row because its hash changes, and the rows after it are retained references.
	header := rows[1]
	header.SourceLines, header.ContentHash = 5, 999
	delta := protocol.WindowContent{BaseRowCount: 4, ResultRowCount: 3, RowSplices: []protocol.WindowRowSplice{
		{StartIndex: 1, DeleteCount: 2, InsertRows: []protocol.WindowRow{header}},
		{StartIndex: 3, DeleteCount: 1, InsertRows: []protocol.WindowRow{{Ref: true, ID: rows[3].ID, ContentHash: rows[3].ContentHash}}},
	}}
	next, miss, err := store.Splice(delta, nil)
	if err != nil || miss {
		t.Fatalf("splice failed: miss=%v err=%v", miss, err)
	}
	if got := fmt.Sprint(next.Materialize()[2].BufferLine, next.LineCount(), next.LineCountRank(5)); got != "6 7 1" {
		t.Fatalf("after the count change: line, total, rank of line 5 = %s, want 6 7 1", got)
	}
}

func residentValidationWindow(rows, lines int) protocol.WindowContent {
	return protocol.WindowContent{GeometrySet: true, Geometry: protocol.PaneGeometry{TotalLines: uint32(lines), TotalVisualRows: uint32(rows)}}
}

func TestResidentFinalStoreValidation(t *testing.T) {
	valid := []struct {
		name  string
		mode  RowMode
		shape []frametest.ShapeRow
		lines int
	}{
		{"fold", Resident, []frametest.ShapeRow{frametest.N(), frametest.F(1), frametest.H(), frametest.H(), frametest.N()}, 5},
		{"leading virtual and block", Resident, []frametest.ShapeRow{frametest.V(), frametest.B(), frametest.N()}, 1},
		{"wrapped fold continuation", Wrapped, []frametest.ShapeRow{frametest.V(), frametest.N(), frametest.W(), frametest.F(2), frametest.W(), frametest.B()}, 3},
		{"empty", Resident, nil, 0},
	}
	for _, tc := range valid {
		store, err := newResidentRows(frametest.ShapeRows(1, tc.shape...), tc.mode)
		if err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if err := store.ValidateComplete(residentValidationWindow(len(tc.shape), tc.lines)); err != nil {
			t.Fatalf("%s: valid store rejected: %v", tc.name, err)
		}
	}

	invalid := []struct {
		name   string
		mode   RowMode
		shape  []frametest.ShapeRow
		window func(protocol.WindowContent) protocol.WindowContent
	}{
		{"sum of counts differs from total lines", Resident, []frametest.ShapeRow{frametest.N(), frametest.F(1)}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Geometry.TotalLines = 4
			return w
		}},
		{"row count differs from total visual rows", Resident, []frametest.ShapeRow{frametest.N(), frametest.N()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Geometry.TotalVisualRows++
			return w
		}},
		{"missing geometry", Resident, []frametest.ShapeRow{frametest.N()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.GeometrySet = false
			return w
		}},
		{"continuation after a virtual row", Wrapped, []frametest.ShapeRow{frametest.N(), frametest.V(), frametest.W()}, nil},
		{"continuation after a block row", Wrapped, []frametest.ShapeRow{frametest.N(), frametest.B(), frametest.W()}, nil},
		{"continuation opens the store", Wrapped, []frametest.ShapeRow{frametest.W(), frametest.N()}, nil},
		{"continuation inside the leading run", Wrapped, []frametest.ShapeRow{frametest.V(), frametest.W(), frametest.N()}, nil},
		{"lines without a count-bearing row", Resident, []frametest.ShapeRow{frametest.V(), frametest.B()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Geometry.TotalLines = 1
			return w
		}},
		{"unwrapped anchor past the last line", Resident, []frametest.ShapeRow{frametest.N(), frametest.F(1), frametest.H()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Scroll.AnchorTop = 3
			return w
		}},
		{"unwrapped anchor offset past its group", Resident, []frametest.ShapeRow{frametest.N(), frametest.V(), frametest.N()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Scroll.AnchorTop, w.Scroll.AnchorVisualRowOffset = 1, 1
			return w
		}},
	}
	for _, tc := range invalid {
		t.Run(tc.name, func(t *testing.T) {
			rows := frametest.ShapeRows(1, tc.shape...)
			store, err := newResidentRows(rows, tc.mode)
			if err != nil {
				t.Fatalf("construction rejected a store only the final check should judge: %v", err)
			}
			_, _, countRow := frametest.ReferenceLines(rows)
			window := residentValidationWindow(len(rows), len(countRow))
			if tc.window != nil {
				window = tc.window(window)
			}
			if err := store.ValidateComplete(window); err == nil {
				t.Fatal("invalid final store accepted")
			}
		})
	}
}

func TestResidentRowsRejectRowsTheModeCannotHold(t *testing.T) {
	for name, tc := range map[string]struct {
		mode  RowMode
		shape []frametest.ShapeRow
	}{
		"continuation under the unwrapped mode":  {Resident, []frametest.ShapeRow{frametest.N(), frametest.W()}},
		"fold without a count":                   {Resident, []frametest.ShapeRow{frametest.F(0)}},
		"unwrapped fold over more than its line": {Resident, []frametest.ShapeRow{frametest.F(2)}},
		"fold count too large":                   {Wrapped, []frametest.ShapeRow{frametest.F(protocol.MaxFoldSourceLines + 1)}},
		"unknown kind":                           {Resident, []frametest.ShapeRow{{Kind: 5}}},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := newResidentRows(frametest.ShapeRows(1, tc.shape...), tc.mode); err == nil {
				t.Fatal("store constructed")
			}
			store, err := newResidentRows(frametest.ShapeRows(100, frametest.N()), tc.mode)
			if err != nil {
				t.Fatal(err)
			}
			delta := protocol.WindowContent{BaseRowCount: 1, ResultRowCount: uint32(1 + len(tc.shape)), RowSplices: []protocol.WindowRowSplice{
				{StartIndex: 1, InsertRows: frametest.ShapeRows(1, tc.shape...)},
			}}
			if _, _, err := store.Splice(delta, nil); err == nil {
				t.Fatal("splice inserted the row")
			}
		})
	}
}

// A splice that is not aligned to a group is fine when the final store is valid.
func TestResidentSplicesNeedNotAlignToGroups(t *testing.T) {
	rows := frametest.ShapeRows(1, frametest.N(), frametest.W(), frametest.W(), frametest.N())
	store, err := newResidentRows(rows, Wrapped)
	if err != nil {
		t.Fatal(err)
	}
	delta := protocol.WindowContent{BaseRowCount: 4, ResultRowCount: 4, RowSplices: []protocol.WindowRowSplice{
		{StartIndex: 2, DeleteCount: 1, InsertRows: frametest.ShapeRows(50, frametest.V())},
		{StartIndex: 3, DeleteCount: 1, InsertRows: frametest.ShapeRows(60, frametest.N())},
	}}
	next, _, err := store.Splice(delta, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := next.ValidateComplete(residentValidationWindow(4, 2)); err != nil {
		t.Fatalf("valid final store rejected: %v", err)
	}
}
