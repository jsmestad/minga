package ui

import (
	"fmt"
	"strings"
	"testing"

	xansi "github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const (
	kN = protocol.WindowRowNormal
	kF = protocol.WindowRowFoldStart
	kV = protocol.WindowRowVirtualLine
	kB = protocol.WindowRowBlockDecoration
	kW = protocol.WindowRowWrapContinuation
)

// shapeRow is one row of a test store: a kind, for a fold its count, and whether the BEAM lists the row as hidden.
type shapeRow struct {
	kind   byte
	lines  uint32
	hidden bool
}

func n() shapeRow             { return shapeRow{kind: kN, lines: 1} }
func v() shapeRow             { return shapeRow{kind: kV} }
func b() shapeRow             { return shapeRow{kind: kB} }
func w() shapeRow             { return shapeRow{kind: kW} }
func f(lines uint32) shapeRow { return shapeRow{kind: kF, lines: lines} }

// h is a line hidden by a closed fold, and hv a virtual row anchored on such a line.
func h() shapeRow  { return shapeRow{kind: kN, lines: 1, hidden: true} }
func hv() shapeRow { return shapeRow{kind: kV, hidden: true} }

// hiddenRanges is the 0x0D list the BEAM sends for a shape: one range per run of hidden rows.
func hiddenRanges(shape []shapeRow) []protocol.HiddenRowRange {
	var ranges []protocol.HiddenRowRange
	for index, row := range shape {
		if !row.hidden {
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

// referenceVisible walks a shape and returns, for each visible rank, its store index and source line.
// It is the oracle the projection and the presentation must agree with.
func referenceVisible(shape []shapeRow) (storeOf []int, lineOf []int) {
	storeLines, _, _ := referenceLines(shapeRows(1, shape...))
	for index, row := range shape {
		if !row.hidden {
			storeOf = append(storeOf, index)
			lineOf = append(lineOf, storeLines[index])
		}
	}
	return storeOf, lineOf
}

// plainShape is count visible lines.
func plainShape(count int) []shapeRow {
	shape := make([]shapeRow, count)
	for i := range shape {
		shape[i] = n()
	}
	return shape
}

// foldShape closes a fold over lines first to last of a plain shape: the first line becomes the header and the rest hide.
func foldShape(shape []shapeRow, first, last int) []shapeRow {
	out := append([]shapeRow(nil), shape...)
	out[first] = f(1)
	for line := first + 1; line <= last; line++ {
		out[line] = h()
	}
	return out
}

// shapeRows builds rows with unique ids from firstID.
// BufferLine is set to a stale value on purpose: a complete store must never read it.
func shapeRows(firstID uint64, shape ...shapeRow) []protocol.WindowRow {
	rows := make([]protocol.WindowRow, len(shape))
	for i, s := range shape {
		id := firstID + uint64(i)
		rows[i] = protocol.WindowRow{ID: id, ContentHash: uint32(id), Kind: s.kind, SourceLines: s.lines, BufferLine: 9_999, Text: fmt.Sprintf("row %d", id)}
	}
	return rows
}

// referenceLines applies the source-line rule by a linear walk.
// It is the oracle the rope lookups must agree with.
func referenceLines(rows []protocol.WindowRow) (lineOf []int, groupFirst []int, countRow []int) {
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

func assertSourceLines(t *testing.T, store residentRows, rows []protocol.WindowRow) {
	t.Helper()
	lineOf, groupFirst, countRow := referenceLines(rows)
	if store.count() != len(rows) || store.lineCount() != len(countRow) {
		t.Fatalf("store has %d rows and %d lines, want %d and %d", store.count(), store.lineCount(), len(rows), len(countRow))
	}
	for rank, want := range lineOf {
		row, ok := store.get(rank)
		if !ok || row.ID != rows[rank].ID || int(row.BufferLine) != want {
			t.Fatalf("rank %d: get = {id:%d line:%d ok:%v}, want {id:%d line:%d}", rank, row.ID, row.BufferLine, ok, rows[rank].ID, want)
		}
	}
	for start := 0; start < len(rows); start += 97 {
		for i, row := range store.rangeRows(start, 300) {
			if int(row.BufferLine) != lineOf[start+i] {
				t.Fatalf("rangeRows(%d) row %d: line %d, want %d", start, start+i, row.BufferLine, lineOf[start+i])
			}
		}
	}
	for line := range countRow {
		if got := store.lineGroupStart(line); got != groupFirst[line] {
			t.Fatalf("line %d: group first rank %d, want %d", line, got, groupFirst[line])
		}
		if got := store.lineCountRank(line); got != countRow[line] {
			t.Fatalf("line %d: count row rank %d, want %d", line, got, countRow[line])
		}
	}
	if got := store.lineGroupStart(len(countRow)); got != len(rows) {
		t.Fatalf("end sentinel = %d, want %d", got, len(rows))
	}
}

func TestResidentSourceLinesFollowCounts(t *testing.T) {
	cases := []struct {
		name       string
		mode       rowStoreMode
		shape      []shapeRow
		lines      []int
		groupFirst []int
		countRow   []int
	}{
		{"fold at start", residentWrappedMode, []shapeRow{f(3), n(), n()}, []int{0, 3, 4}, []int{0, 0, 0, 1, 2}, []int{0, 0, 0, 1, 2}},
		{"fold at end", residentWrappedMode, []shapeRow{n(), n(), f(4)}, []int{0, 1, 2}, []int{0, 1, 2, 2, 2, 2}, []int{0, 1, 2, 2, 2, 2}},
		{"adjacent folds", residentWrappedMode, []shapeRow{n(), f(2), f(3), n()}, []int{0, 1, 3, 6}, []int{0, 1, 1, 2, 2, 2, 3}, []int{0, 1, 1, 2, 2, 2, 3}},
		{"fold of one line", residentMode, []shapeRow{n(), f(1), n()}, []int{0, 1, 2}, []int{0, 1, 2}, []int{0, 1, 2}},
		{"unwrapped fold keeps a row per hidden line", residentMode, []shapeRow{n(), f(1), h(), hv(), h(), n()}, []int{0, 1, 2, 2, 3, 4}, []int{0, 1, 2, 4, 5}, []int{0, 1, 2, 4, 5}},
		{"leading virtual rows", residentMode, []shapeRow{v(), b(), n(), n()}, []int{0, 0, 0, 1}, []int{0, 3}, []int{2, 3}},
		{"virtual row after a line", residentMode, []shapeRow{n(), v(), n()}, []int{0, 0, 1}, []int{0, 2}, []int{0, 2}},
		{"virtual row after a fold", residentWrappedMode, []shapeRow{n(), f(3), v(), n()}, []int{0, 1, 1, 4}, []int{0, 1, 1, 1, 3}, []int{0, 1, 1, 1, 3}},
		{"wrapped fold with continuations", residentWrappedMode, []shapeRow{n(), w(), f(3), w(), w(), n(), w()}, []int{0, 0, 1, 1, 1, 4, 4}, []int{0, 2, 2, 2, 5}, []int{0, 2, 2, 2, 5}},
		{"wrapped leading virtual", residentWrappedMode, []shapeRow{v(), n(), w(), b(), n()}, []int{0, 0, 0, 0, 1}, []int{0, 4}, []int{1, 4}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rows := shapeRows(1, tc.shape...)
			store, err := newResidentRows(rows, tc.mode)
			if err != nil {
				t.Fatal(err)
			}
			lineOf, groupFirst, countRow := referenceLines(rows)
			if fmt.Sprint(lineOf, groupFirst, countRow) != fmt.Sprint(tc.lines, tc.groupFirst, tc.countRow) {
				t.Fatalf("reference = %v %v %v, want %v %v %v", lineOf, groupFirst, countRow, tc.lines, tc.groupFirst, tc.countRow)
			}
			assertSourceLines(t, store, rows)
		})
	}
}

// bigFoldShape is a store over three leaves with a fold whose group crosses the first leaf boundary: its header is the last row of leaf 0.
func bigFoldShape() []shapeRow {
	shape := make([]shapeRow, 0, 700)
	for len(shape) < residentLeafRows-1 {
		shape = append(shape, n())
	}
	shape = append(shape, f(40), w(), w(), v(), b())
	for len(shape) < 700 {
		shape = append(shape, n())
	}
	return shape
}

func TestResidentSourceLinesAcrossLeaves(t *testing.T) {
	rows := shapeRows(1, bigFoldShape()...)
	store, err := newResidentRows(rows, residentWrappedMode)
	if err != nil {
		t.Fatal(err)
	}
	assertSourceLines(t, store, rows)
	header := residentLeafRows - 1
	for _, line := range []int{header, header + 20, header + 39} {
		if got := store.lineCountRank(line); got != header {
			t.Fatalf("hidden line %d resolves to rank %d, want fold header %d", line, got, header)
		}
	}
	// Ranks 256 to 259 open leaf 1 but belong to the fold header's group.
	for rank := residentLeafRows; rank < residentLeafRows+4; rank++ {
		if row, _ := store.get(rank); int(row.BufferLine) != header {
			t.Fatalf("rank %d projects line %d, want %d", rank, row.BufferLine, header)
		}
	}
	anchor, ok := store.anchorRank(protocol.ScrollPresentation{AnchorTop: uint32(header + 7), AnchorVisualRowOffset: 4})
	if !ok || anchor != header+4 {
		t.Fatalf("anchor inside the fold = %d ok=%v, want %d", anchor, ok, header+4)
	}
	if _, ok := store.anchorRank(protocol.ScrollPresentation{AnchorTop: uint32(header), AnchorVisualRowOffset: 5}); ok {
		t.Fatal("an anchor offset past the fold's group was accepted")
	}
}

func TestResidentSplicesChangeFoldCounts(t *testing.T) {
	base := shapeRows(1, bigFoldShape()...)
	header := residentLeafRows - 1
	foldRow := func(lines uint32) protocol.WindowRow {
		row := base[header]
		row.SourceLines, row.ContentHash = lines, row.ContentHash+lines
		return row
	}
	opened := shapeRows(10_000, n(), n(), n())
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
			store, err := newResidentRows(base, residentWrappedMode)
			if err != nil {
				t.Fatal(err)
			}
			delta := protocol.WindowContent{
				BaseRowCount: uint32(len(base)), ResultRowCount: uint32(len(base) - 1 + len(tc.splice.InsertRows)),
				RowSplices: []protocol.WindowRowSplice{tc.splice},
			}
			next, miss, err := store.splice(delta, nil)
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
	rows := shapeRows(1, n(), f(4), n(), n())
	store, err := newResidentRows(rows, residentWrappedMode)
	if err != nil {
		t.Fatal(err)
	}
	if row, _ := store.get(2); row.BufferLine != 5 {
		t.Fatalf("row after the fold starts on line %d, want 5", row.BufferLine)
	}
	// Same text and spans, one more hidden line: the header arrives as a full row because its hash changes, and the rows after it are retained references.
	header := rows[1]
	header.SourceLines, header.ContentHash = 5, 999
	delta := protocol.WindowContent{BaseRowCount: 4, ResultRowCount: 3, RowSplices: []protocol.WindowRowSplice{
		{StartIndex: 1, DeleteCount: 2, InsertRows: []protocol.WindowRow{header}},
		{StartIndex: 3, DeleteCount: 1, InsertRows: []protocol.WindowRow{{Ref: true, ID: rows[3].ID, ContentHash: rows[3].ContentHash}}},
	}}
	next, miss, err := store.splice(delta, nil)
	if err != nil || miss {
		t.Fatalf("splice failed: miss=%v err=%v", miss, err)
	}
	if got := fmt.Sprint(next.materialize()[2].BufferLine, next.lineCount(), next.lineCountRank(5)); got != "6 7 1" {
		t.Fatalf("after the count change: line, total, rank of line 5 = %s, want 6 7 1", got)
	}
}

func residentValidationWindow(rows, lines int) protocol.WindowContent {
	return protocol.WindowContent{GeometrySet: true, Geometry: protocol.PaneGeometry{TotalLines: uint32(lines), TotalVisualRows: uint32(rows)}}
}

func TestResidentFinalStoreValidation(t *testing.T) {
	valid := []struct {
		name  string
		mode  rowStoreMode
		shape []shapeRow
		lines int
	}{
		{"fold", residentMode, []shapeRow{n(), f(1), h(), h(), n()}, 5},
		{"leading virtual and block", residentMode, []shapeRow{v(), b(), n()}, 1},
		{"wrapped fold continuation", residentWrappedMode, []shapeRow{v(), n(), w(), f(2), w(), b()}, 3},
		{"empty", residentMode, nil, 0},
	}
	for _, tc := range valid {
		store, err := newResidentRows(shapeRows(1, tc.shape...), tc.mode)
		if err != nil {
			t.Fatalf("%s: %v", tc.name, err)
		}
		if err := store.validateComplete(residentValidationWindow(len(tc.shape), tc.lines)); err != nil {
			t.Fatalf("%s: valid store rejected: %v", tc.name, err)
		}
	}

	invalid := []struct {
		name   string
		mode   rowStoreMode
		shape  []shapeRow
		window func(protocol.WindowContent) protocol.WindowContent
	}{
		{"sum of counts differs from total lines", residentMode, []shapeRow{n(), f(1)}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Geometry.TotalLines = 4
			return w
		}},
		{"row count differs from total visual rows", residentMode, []shapeRow{n(), n()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Geometry.TotalVisualRows++
			return w
		}},
		{"missing geometry", residentMode, []shapeRow{n()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.GeometrySet = false
			return w
		}},
		{"continuation after a virtual row", residentWrappedMode, []shapeRow{n(), v(), w()}, nil},
		{"continuation after a block row", residentWrappedMode, []shapeRow{n(), b(), w()}, nil},
		{"continuation opens the store", residentWrappedMode, []shapeRow{w(), n()}, nil},
		{"continuation inside the leading run", residentWrappedMode, []shapeRow{v(), w(), n()}, nil},
		{"lines without a count-bearing row", residentMode, []shapeRow{v(), b()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Geometry.TotalLines = 1
			return w
		}},
		{"unwrapped anchor past the last line", residentMode, []shapeRow{n(), f(1), h()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Scroll.AnchorTop = 3
			return w
		}},
		{"unwrapped anchor offset past its group", residentMode, []shapeRow{n(), v(), n()}, func(w protocol.WindowContent) protocol.WindowContent {
			w.Scroll.AnchorTop, w.Scroll.AnchorVisualRowOffset = 1, 1
			return w
		}},
	}
	for _, tc := range invalid {
		t.Run(tc.name, func(t *testing.T) {
			rows := shapeRows(1, tc.shape...)
			store, err := newResidentRows(rows, tc.mode)
			if err != nil {
				t.Fatalf("construction rejected a store only the final check should judge: %v", err)
			}
			_, _, countRow := referenceLines(rows)
			window := residentValidationWindow(len(rows), len(countRow))
			if tc.window != nil {
				window = tc.window(window)
			}
			if err := store.validateComplete(window); err == nil {
				t.Fatal("invalid final store accepted")
			}
		})
	}
}

func TestResidentRowsRejectRowsTheModeCannotHold(t *testing.T) {
	for name, tc := range map[string]struct {
		mode  rowStoreMode
		shape []shapeRow
	}{
		"continuation under the unwrapped mode":  {residentMode, []shapeRow{n(), w()}},
		"fold without a count":                   {residentMode, []shapeRow{f(0)}},
		"unwrapped fold over more than its line": {residentMode, []shapeRow{f(2)}},
		"fold count too large":                   {residentWrappedMode, []shapeRow{f(protocol.MaxFoldSourceLines + 1)}},
		"unknown kind":                           {residentMode, []shapeRow{{kind: 5}}},
	} {
		t.Run(name, func(t *testing.T) {
			if _, err := newResidentRows(shapeRows(1, tc.shape...), tc.mode); err == nil {
				t.Fatal("store constructed")
			}
			store, err := newResidentRows(shapeRows(100, n()), tc.mode)
			if err != nil {
				t.Fatal(err)
			}
			delta := protocol.WindowContent{BaseRowCount: 1, ResultRowCount: uint32(1 + len(tc.shape)), RowSplices: []protocol.WindowRowSplice{
				{StartIndex: 1, InsertRows: shapeRows(1, tc.shape...)},
			}}
			if _, _, err := store.splice(delta, nil); err == nil {
				t.Fatal("splice inserted the row")
			}
		})
	}
}

// A splice that is not aligned to a group is fine when the final store is valid.
func TestResidentSplicesNeedNotAlignToGroups(t *testing.T) {
	rows := shapeRows(1, n(), w(), w(), n())
	store, err := newResidentRows(rows, residentWrappedMode)
	if err != nil {
		t.Fatal(err)
	}
	delta := protocol.WindowContent{BaseRowCount: 4, ResultRowCount: 4, RowSplices: []protocol.WindowRowSplice{
		{StartIndex: 2, DeleteCount: 1, InsertRows: shapeRows(50, v())},
		{StartIndex: 3, DeleteCount: 1, InsertRows: shapeRows(60, n())},
	}}
	next, _, err := store.splice(delta, nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := next.validateComplete(residentValidationWindow(4, 2)); err != nil {
		t.Fatalf("valid final store rejected: %v", err)
	}
}

func TestResidentFrameRejectsCountMismatch(t *testing.T) {
	content := residentWindowCommand(7, 1, 3, protocol.CommandWindowContent)
	content.Window.Rows[1].Kind = protocol.WindowRowFoldStart
	content.Window.Geometry.TotalLines = 5
	model := applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeRejected {
		t.Fatal("a store whose counts sum short of total_lines was published")
	}
	content.Window.Geometry.TotalLines = 3
	model = applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeApplied {
		t.Fatal("a store whose counts sum to total_lines was rejected")
	}
	// An unwrapped fold header that stands for its hidden lines is the version 65 shape, and version 66 rejects it.
	content.Window.Rows[1].SourceLines, content.Window.Geometry.TotalLines = 3, 5
	model = applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeRejected {
		t.Fatal("an unwrapped fold header standing for more than its own line was published")
	}
}

// The gutter entry and the line number sit on a group's count-bearing row: a fold header gets its own line, and virtual rows get none.
func TestResidentGutterUsesCountBearingRows(t *testing.T) {
	const windowID, epoch = 7, 1
	// A fold over lines 1 to 3 keeps the row below its header and hides lines 2 and 3.
	shape := []shapeRow{v(), n(), f(1), v(), h(), h(), n()}
	rows := shapeRows(1, shape...)
	content := protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
		ID: windowID, ContentEpoch: epoch, Rows: rows, ResidentRows: true, GeometrySet: true,
		HiddenRows: hiddenRanges(shape), HiddenRowsSet: true,
		Geometry: protocol.PaneGeometry{ContentRect: protocol.Rect{Width: 24, Height: 5}, ViewportRows: 5, TotalLines: 5, TotalVisualRows: 7},
	}}
	gutter := residentGutterCommand(windowID, epoch, 5, false, nil)
	gutter.Chrome.WindowGutter.ContentHeight = 5
	// Absolute numbers, so each row shows its own source line plus one.
	gutter.Chrome.WindowGutter.LineNumberStyle = 1
	model := applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, gutter, commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeApplied {
		t.Fatal("frame rejected")
	}
	lines := model.renderWindowRows(model.windows[windowID])
	want := []string{"", "1", "2", "", "5"}
	for i, number := range want {
		fields := strings.Fields(xansi.Strip(lines[i]))
		got := ""
		if len(fields) > 0 && fields[0] != "row" {
			got = fields[0]
		}
		if got != number {
			t.Fatalf("row %d gutter = %q, want %q (line %q)", i, got, number, xansi.Strip(lines[i]))
		}
	}
}

// Two folds trade a line, so the total and the retained gutter stay the same.
// Every line keeps its row; the second fold's header moves down one row and the hidden list changes, and the painted numbers must follow the list.
func TestResidentRowBetweenFoldsRepaintsItsMovedLine(t *testing.T) {
	const windowID, epoch = 7, 1
	before := foldShape(foldShape(plainShape(10), 1, 4), 6, 8)
	after := foldShape(foldShape(plainShape(10), 1, 5), 7, 8)
	rows := shapeRows(1, before...)
	geometry := protocol.PaneGeometry{ContentRect: protocol.Rect{Width: 24, Height: 5}, ViewportRows: 5, TotalLines: 10, TotalVisualRows: 10}
	content := protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
		ID: windowID, ContentEpoch: epoch, Rows: rows, ResidentRows: true, GeometrySet: true, Geometry: geometry,
		HiddenRows: hiddenRanges(before), HiddenRowsSet: true,
	}}
	gutter := residentGutterCommand(windowID, epoch, 10, false, nil)
	gutter.Chrome.WindowGutter.ContentHeight = 5
	gutter.Chrome.WindowGutter.LineNumberStyle = 1
	model := applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content, gutter, commitFrame(1))
	numbers := func() []string {
		var out []string
		for _, line := range model.renderWindowRows(model.windows[windowID]) {
			out = append(out, strings.Fields(xansi.Strip(line))[0])
		}
		return out
	}
	if got := fmt.Sprint(numbers()); got != "[1 2 6 7 10]" {
		t.Fatalf("first frame numbers = %s", got)
	}
	// The first header keeps its text and gets a new hash; line 6 opens and line 7 becomes the second header.
	grown, opened, header := rows[1], rows[6], rows[7]
	grown.ContentHash = 500
	opened.Kind, opened.ContentHash, opened.ID = kN, 600, 600
	header.Kind, header.ContentHash, header.ID = kF, 700, 700
	delta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: windowID, ContentEpoch: epoch, GeometrySet: true, Geometry: geometry,
		HiddenRows: hiddenRanges(after), HiddenRowsSet: true,
		RowSplicesSet: true, BaseRowCount: 10, ResultRowCount: 10, RowSplices: []protocol.WindowRowSplice{
			{StartIndex: 1, DeleteCount: 1, InsertRows: []protocol.WindowRow{grown}},
			{StartIndex: 6, DeleteCount: 2, InsertRows: []protocol.WindowRow{opened, header}},
		},
	}}
	retained := residentGutterCommand(windowID, epoch, 10, true, nil)
	retained.Chrome.WindowGutter.ContentHeight = 5
	retained.Chrome.WindowGutter.LineNumberStyle = 1
	model = applyTo(t, model, beginFrame(2, 1), delta, retained, commitFrame(2))
	if model.lastFrameOutcome != frameOutcomeApplied {
		t.Fatal("frame rejected")
	}
	if got := fmt.Sprint(numbers()); got != "[1 2 7 8 10]" {
		t.Fatalf("second frame numbers = %s, want [1 2 7 8 10]", got)
	}
}

// A wrapped store that begins with a virtual row and holds a fold with continuations passes the whole frame transaction.
func TestWrappedResidentFrameAcceptsFoldsAndLeadingVirtualRows(t *testing.T) {
	window := wrappedTestWindow(3, 1, 2, 1)
	// Line 1's group becomes a fold over lines 1 to 3 that keeps its continuation.
	window.Rows[1].Kind, window.Rows[1].SourceLines = protocol.WindowRowFoldStart, 3
	window.Rows = append(shapeRows(100, v()), window.Rows...)
	window.Geometry.TotalLines, window.Geometry.TotalVisualRows = 5, uint32(len(window.Rows))
	window.Scroll.VisibleEndLine, window.Scroll.OverscanEndLine = 5, 5
	gutter := residentGutterCommand(7, 9, 5, false, nil)
	gutter.Chrome.WindowGutter.LineNumberStyle = 1
	model := applyTo(t, New(20, 8, nil), beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, wrappedTestSemantics(window), gutter, commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeApplied {
		t.Fatal("a valid wrapped store with a fold and a leading virtual row was rejected")
	}
	store := model.residentRows[7]
	if got := fmt.Sprint(store.lineGroupStart(0), store.lineCountRank(0), store.lineCountRank(3), store.lineGroupStart(4)); got != "0 1 2 4" {
		t.Fatalf("line ranks = %s, want 0 1 2 4", got)
	}

	window.Geometry.TotalLines = 3
	model = applyTo(t, New(20, 8, nil), beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, wrappedTestSemantics(window), commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeRejected {
		t.Fatal("a wrapped store that counts rows instead of source lines was published")
	}
}
