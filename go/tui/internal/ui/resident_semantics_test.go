package ui

import (
	"reflect"
	"strings"
	"testing"

	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	xansi "github.com/charmbracelet/x/ansi"
	renderframe "github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func residentSemanticFixture(t *testing.T) (Model, protocol.WindowContent) {
	t.Helper()
	rows := make([]protocol.WindowRow, 8)
	for i := range rows {
		rows[i] = protocol.WindowRow{ID: uint64(i + 1), BufferLine: uint32(i), ContentHash: uint32(i + 11), SourceLines: 1, Text: "  row"}
	}
	rows[4].Spans = []generated.Span{{StartCol: 0, EndCol: 1, BG: 0x112233}}
	window := protocol.WindowContent{
		ID: 7, ContentEpoch: 9, CursorShape: 1, ResidentRows: true,
		Rows: rows, GeometrySet: true,
		Geometry:  protocol.PaneGeometry{WindowID: 7, ContentRect: protocol.Rect{Width: 12, Height: 3}, TextRect: protocol.Rect{Width: 12, Height: 3}, ViewportRows: 3, TotalLines: 8, TotalVisualRows: 8},
		ScrollSet: true,
		Scroll:    protocol.ScrollPresentation{WindowID: 7, ContentEpoch: 9, LayoutGeneration: 1, VisibleStartLine: 0, VisibleEndLine: 3, OverscanStartLine: 0, OverscanEndLine: 8},
	}
	semantic := protocol.ResidentSemantics{
		ResidentSemanticsHeader: protocol.ResidentSemanticsHeader{
			Version: 1, Mode: 0, WindowID: 7, ContentEpoch: 9, Revision: 1, TargetRowRevision: 1,
			RowCount: 8, FirstRowID: 1, LastRowID: 8,
		},
		Cursor:     protocol.ResidentCursor{Eligible: true, Row: 4, Col: 3},
		Cursorline: protocol.ResidentCursorline{Present: true, Row: 4, BG: 0x223344},
		Selection:  protocol.ResidentSelection{Present: true, Type: 1, StartRow: 4, StartCol: 3, EndRow: 5, EndCol: 2},
		ResidentGuideUpdate: protocol.ResidentGuideUpdate{
			TabWidth: 2, ActiveGuideCol: 0, GuideCols: []uint16{0},
			GuideReplacements: []protocol.ResidentGuideReplacement{{Start: 0, End: 8, Runs: []protocol.ResidentGuideRun{{Start: 0, End: 4, Level: 0}, {Start: 4, End: 6, Level: 2}, {Start: 6, End: 8, Level: 0}}}},
		},
		ResidentDiagnosticUpdate: protocol.ResidentDiagnosticUpdate{
			DiagnosticMode: 1, Diagnostics: []protocol.ResidentDiagnostic{{StartRow: 4, StartCol: 4, EndRow: 5, EndCol: 1, Severity: 0}},
		},
		ResidentAnnotationUpdate: protocol.ResidentAnnotationUpdate{
			AnnotationMode: 1, Annotations: []protocol.ResidentAnnotation{{Row: 4, Kind: 0, FG: 0xABCDEF, Text: "hint"}},
		},
	}
	model := applyTo(t, New(12, 8, nil), beginFrame(1, 0), testThemeCommand(),
		protocol.Command{Kind: protocol.CommandWindowContent, Window: window},
		protocol.Command{Kind: protocol.CommandResidentSemantics, ResidentSemantics: semantic}, commitFrame(1))
	if model.frames.Sequence() != 1 {
		t.Fatal("resident fixture did not commit")
	}
	return model, window
}

func TestResidentSemanticsDriveLocallyScrolledPresentation(t *testing.T) {
	model, window := residentSemanticFixture(t)
	model.localPresentation.scrolls[7] = presentationScroll{contentEpoch: 9, layoutGeneration: 1, rowOffset: 3}
	lines := model.renderWindowRows(window)
	if len(lines) != 3 || !strings.Contains(xansi.Strip(lines[1]), "│") || !strings.Contains(xansi.Strip(lines[1]), "hint") {
		t.Fatalf("resident guide and annotation were not projected onto local row 1: %#v", lines)
	}
	selectionStyle := model.applyWindowOverlaysAt(lipgloss.NewStyle(), window, 4, 1, 3)
	if selectionStyle.GetBackground() != model.palette().Selection() {
		t.Fatal("absolute resident selection did not reach the locally visible row")
	}
	diagnosticStyle := model.applyWindowOverlaysAt(lipgloss.NewStyle(), window, 4, 1, 4)
	if !diagnosticStyle.GetUnderline() {
		t.Fatal("absolute resident diagnostic did not underline the locally visible row")
	}
	if visible, bg := model.cursorlineForRow(window, 4, 1); !visible || bg != 0x223344 {
		t.Fatalf("resident cursorline missing after local scroll: visible=%v bg=%06x", visible, bg)
	}
	cursor := model.View().Cursor
	if cursor == nil || cursor.X != 3 || cursor.Y != model.layout.grid.Y+1 {
		t.Fatalf("resident cursor was not rebased into the local slice: %+v", cursor)
	}
}

func TestResidentCursorClipsOffscreenAndReturnsWithoutBackendFrame(t *testing.T) {
	model, _ := residentSemanticFixture(t)
	if cursor := model.View().Cursor; cursor != nil {
		t.Fatalf("offscreen resident cursor must be hidden: %+v", cursor)
	}
	model.localPresentation.scrolls[7] = presentationScroll{contentEpoch: 9, layoutGeneration: 1, rowOffset: 3}
	if cursor := model.View().Cursor; cursor == nil {
		t.Fatal("resident cursor must return from the same committed semantics after local scroll")
	}
}

func TestResidentRecoveryKeyframeAcceptsPositiveRowRevisionAndPointDiagnostic(t *testing.T) {
	model, window := residentSemanticFixture(t)
	recovery := protocol.ResidentSemantics{
		ResidentSemanticsHeader: protocol.ResidentSemanticsHeader{
			Version: 1, Mode: 0, WindowID: 7, ContentEpoch: 9, Revision: 2, TargetRowRevision: 7,
			RowCount: 8, FirstRowID: 1, LastRowID: 8,
		},
		Cursor: protocol.ResidentCursor{Eligible: true, Row: 4},
		ResidentGuideUpdate: protocol.ResidentGuideUpdate{
			TabWidth: 2,
			GuideReplacements: []protocol.ResidentGuideReplacement{{
				Start: 0, End: 8, Runs: []protocol.ResidentGuideRun{{Start: 0, End: 8}},
			}},
		},
		ResidentDiagnosticUpdate: protocol.ResidentDiagnosticUpdate{
			DiagnosticMode: 1,
			Diagnostics: []protocol.ResidentDiagnostic{{
				StartRow: 4, StartCol: 3, EndRow: 4, EndCol: 3, Severity: 1,
			}},
		},
		ResidentAnnotationUpdate: protocol.ResidentAnnotationUpdate{AnnotationMode: 1},
	}

	recovered, err := renderframe.ApplyResidentSemantics(model.frames.Semantics[7], recovery, window, model.frames.Rows[7])
	if err != nil {
		t.Fatalf("recovery keyframe with point diagnostic: %v", err)
	}
	if recovered.RowRevision != 7 || len(recovered.RowDiagnostics(4)) != 1 {
		t.Fatalf("recovery keyframe did not publish canonical revision and diagnostic: %+v", recovered)
	}
}

func TestResidentTextSpansRemainSearchAndDocumentHighlightAuthority(t *testing.T) {
	model, window := residentSemanticFixture(t)
	row, _ := model.frames.Rows[7].Get(4)
	withBakedSpan := model.renderRowAt(window, row, 4, 1, 12, false, 0, nil, "")
	row.Spans = nil
	withoutBakedSpan := model.renderRowAt(window, row, 4, 1, 12, false, 0, nil, "")
	if withBakedSpan == withoutBakedSpan || xansi.Strip(withBakedSpan) != xansi.Strip(withoutBakedSpan) {
		t.Fatal("resident rendering must preserve baked search/document span styling without duplicate viewport overlays")
	}
}

func TestHoverSourceSkipsInlaysAndZeroWidthPrefix(t *testing.T) {
	model := New(12, 8, nil)
	row := protocol.WindowRow{Text: "\u200baXYb"}
	window := protocol.WindowContent{Highlights: []protocol.DocumentHighlight{
		{StartRow: 0, StartCol: 0, EndRow: 0, EndCol: 1, Kind: documentHighlightHover},
		{StartRow: 0, StartCol: 3, EndRow: 0, EndCol: 4, Kind: documentHighlightHover},
	}}
	line := model.renderRow(window, row, 0, 12, false, 0)
	canvas := lipgloss.NewCanvas(12, 1).Compose(lipgloss.NewLayer(line))
	plain := lipgloss.NewCanvas(12, 1).Compose(lipgloss.NewLayer(model.renderRow(protocol.WindowContent{}, row, 0, 12, false, 0)))
	for col, glyph := range []string{"a", "X", "Y", "b"} {
		cell := canvas.CellAt(col, 0)
		if cell == nil || cell.Content != glyph {
			t.Fatalf("cell %d = %+v, want %q", col, cell, glyph)
		}
		marked := cell.Style.Attrs&uv.AttrReverse != 0
		base := plain.CellAt(col, 0)
		if cell.Style.Fg != base.Style.Fg || cell.Style.Bg != base.Style.Bg {
			t.Fatalf("hover changed the underlying colors of %q", glyph)
		}
		if marked != (col == 0 || col == 3) {
			t.Fatalf("source highlight at %q = %v", glyph, marked)
		}
	}
}

func TestResidentHoverOverlayFollowsLocalScrollAndClearsWithRowsRetained(t *testing.T) {
	model, window := residentSemanticFixture(t)
	model.localPresentation.scrolls[7] = presentationScroll{contentEpoch: 9, layoutGeneration: 1, rowOffset: 1}
	before := model.renderWindowRows(window)

	delta := protocol.WindowContent{ID: 7, ContentEpoch: 9, CursorShape: 1, HighlightsSet: true,
		Highlights: []protocol.DocumentHighlight{{StartRow: 2, StartCol: 2, EndRow: 2, EndCol: 5, Kind: documentHighlightHover}}}
	window = renderframe.MergeWindowDelta(window, delta)
	withHover := model.renderWindowRows(window)
	if withHover[0] != before[0] || withHover[2] != before[2] ||
		withHover[1] == before[1] || xansi.Strip(withHover[1]) != xansi.Strip(before[1]) {
		t.Fatalf("hover should mark only the source on local row 1: before %q, after %q", before, withHover)
	}

	window = renderframe.MergeWindowDelta(window, protocol.WindowContent{ID: 7, ContentEpoch: 9, CursorShape: 1})
	if after := model.renderWindowRows(window); !reflect.DeepEqual(after, before) {
		t.Fatalf("empty overlay left stale source paint: before %q, after %q", before, after)
	}
}

func TestResidentSemanticOnlyUpdatePreservesRowsAndRejectedUpdatePreservesStore(t *testing.T) {
	model, window := residentSemanticFixture(t)
	beforeRows := model.frames.Rows[7].Materialize()
	base := model.frames.Semantics[7]
	delta := protocol.ResidentSemantics{
		ResidentSemanticsHeader: protocol.ResidentSemanticsHeader{
			Version: 1, Mode: 1, WindowID: 7, ContentEpoch: 9, BaseRevision: 1, Revision: 2, TargetRowRevision: 1,
			RowCount: 8, FirstRowID: 1, LastRowID: 8,
		},
		Cursor:              protocol.ResidentCursor{Row: 4},
		ResidentGuideUpdate: protocol.ResidentGuideUpdate{TabWidth: 2, GuideCols: []uint16{0}},
	}
	next, err := renderframe.ApplyResidentSemantics(base, delta, window, model.frames.Rows[7])
	if err != nil {
		t.Fatalf("semantic-only delta: %v", err)
	}
	if !reflect.DeepEqual(beforeRows, model.frames.Rows[7].Materialize()) {
		t.Fatal("semantic-only delta changed resident text identities or hashes")
	}
	for name, mutate := range map[string]func(*protocol.ResidentSemantics){
		"epoch": func(value *protocol.ResidentSemantics) { value.ContentEpoch++ },
		"base":  func(value *protocol.ResidentSemantics) { value.BaseRevision++ },
		"count": func(value *protocol.ResidentSemantics) { value.RowCount++ },
		"id":    func(value *protocol.ResidentSemantics) { value.FirstRowID++ },
	} {
		t.Run(name, func(t *testing.T) {
			invalid := delta
			invalid.BaseRevision = next.Revision
			invalid.Revision = next.Revision + 1
			mutate(&invalid)
			if _, err := renderframe.ApplyResidentSemantics(next, invalid, window, model.frames.Rows[7]); err == nil {
				t.Fatal("invalid candidate was accepted")
			}
			if next.Revision != 2 || base.Revision != 1 {
				t.Fatal("rejected candidate mutated committed semantic revisions")
			}
		})
	}
}

func TestResidentTextChangeRequiresMatchingSemanticCandidateAfterInitialization(t *testing.T) {
	model, _ := residentSemanticFixture(t)
	beforeRows := model.frames.Rows[7].Materialize()
	replacement := protocol.WindowRow{ID: 99, BufferLine: 4, ContentHash: 99, SourceLines: 1, Text: "replacement"}
	textDelta := protocol.Command{Kind: protocol.CommandWindowDelta, Window: protocol.WindowContent{
		ID: 7, ContentEpoch: 9, RowSplicesSet: true, BaseRowCount: 8, ResultRowCount: 8,
		RowSplices: []protocol.WindowRowSplice{{StartIndex: 4, DeleteCount: 1, InsertRows: []protocol.WindowRow{replacement}}},
	}}

	prepare := func(commands ...protocol.Command) renderframe.Result {
		model.frames.Push(beginFrame(2, 1))
		for _, command := range commands {
			model.frames.Push(command)
		}
		return model.frames.Prepare(model.frames.Push(commitFrame(2)).Candidate)
	}
	if result := prepare(textDelta); result.Rejection == nil || result.Rejection.Reason != protocol.RejectInvalidRetainedRows {
		t.Fatalf("resident text delta without A9 must reject: %+v", result)
	}
	if !reflect.DeepEqual(beforeRows, model.frames.Rows[7].Materialize()) || model.frames.Semantics[7].Revision != 1 {
		t.Fatal("rejected text delta changed the committed text or semantic store")
	}

	semanticDelta := protocol.Command{Kind: protocol.CommandResidentSemantics, ResidentSemantics: protocol.ResidentSemantics{
		ResidentSemanticsHeader: protocol.ResidentSemanticsHeader{
			Version: 1, Mode: 1, WindowID: 7, ContentEpoch: 9, BaseRevision: 1, Revision: 2, TargetRowRevision: 2,
			RowCount: 8, FirstRowID: 1, LastRowID: 8,
		},
		Cursor: protocol.ResidentCursor{Row: 4},
		ResidentGuideUpdate: protocol.ResidentGuideUpdate{
			TabWidth: 2, GuideCols: []uint16{0},
			RowSplices:        []protocol.ResidentRowSplice{{Start: 4, DeleteCount: 1, InsertCount: 1}},
			GuideReplacements: []protocol.ResidentGuideReplacement{{Start: 4, End: 5, Runs: []protocol.ResidentGuideRun{{Start: 4, End: 5, Level: 2}}}},
		},
	}}
	result := prepare(textDelta, semanticDelta)
	if result.Candidate == nil {
		t.Fatalf("matching text and semantic candidates must validate: %+v", result)
	}
	snapshot := result.Candidate.Snapshot
	row, ok := snapshot.Rows[7].Get(4)
	if !ok || row.ID != 99 || snapshot.Semantics[7].Revision != 2 {
		t.Fatalf("validated candidates did not pair atomically: row=%+v semantic=%+v", row, snapshot.Semantics[7])
	}
}

func TestResidentStructuralSpliceAndSparseDiagnosticReplacement(t *testing.T) {
	model, window := residentSemanticFixture(t)
	base := model.frames.Semantics[7]
	inserted := protocol.WindowRow{ID: 99, BufferLine: 2, ContentHash: 99, SourceLines: 1, Text: "new"}
	rows, _, err := model.frames.Rows[7].Splice(protocol.WindowContent{BaseRowCount: 8, ResultRowCount: 9, RowSplices: []protocol.WindowRowSplice{{StartIndex: 2, InsertRows: []protocol.WindowRow{inserted}}}}, nil)
	if err != nil {
		t.Fatalf("row splice: %v", err)
	}
	window.Geometry.TotalLines, window.Geometry.TotalVisualRows = 9, 9
	delta := protocol.ResidentSemantics{
		ResidentSemanticsHeader: protocol.ResidentSemanticsHeader{
			Version: 1, Mode: 1, WindowID: 7, ContentEpoch: 9, BaseRevision: 1, Revision: 2, TargetRowRevision: 2,
			RowCount: 9, FirstRowID: 1, LastRowID: 8,
		},
		Cursor: protocol.ResidentCursor{Row: 5},
		ResidentGuideUpdate: protocol.ResidentGuideUpdate{
			TabWidth: 2, GuideCols: []uint16{0},
			RowSplices:        []protocol.ResidentRowSplice{{Start: 2, InsertCount: 1}},
			GuideReplacements: []protocol.ResidentGuideReplacement{{Start: 2, End: 3, Runs: []protocol.ResidentGuideRun{{Start: 2, End: 3, Level: 0}}}},
		},
		ResidentDiagnosticUpdate: protocol.ResidentDiagnosticUpdate{
			DiagnosticMode:   2,
			DiagnosticRanges: []protocol.ResidentDiagnosticReplacement{{Start: 5, End: 6, Diagnostics: []protocol.ResidentDiagnostic{{StartRow: 5, StartCol: 1, EndRow: 6, EndCol: 1, Severity: 1}}}},
		},
		ResidentAnnotationUpdate: protocol.ResidentAnnotationUpdate{AnnotationMode: 2},
	}
	next, err := renderframe.ApplyResidentSemantics(base, delta, window, rows)
	if err != nil {
		t.Fatalf("semantic splice: %v", err)
	}
	if got := next.RowAnnotations(5); len(got) != 1 || got[0].Text != "hint" {
		t.Fatalf("annotation suffix did not shift: %+v", got)
	}
	if got := next.RowDiagnostics(5); len(got) != 1 || got[0].Severity != 1 {
		t.Fatalf("sparse diagnostic replacement did not publish at shifted rank: %+v", got)
	}
}

// Resident rows are cached by their own semantics. The fixture shows store rows 0 to 2, so every input here is on
// screen. A change on one row must recompose that row and any change
// must leave the body equal to a fresh compose.
func TestResidentRowCacheFollowsEverySemanticInput(t *testing.T) {
	model, window := residentSemanticFixture(t)
	keyframe := func(revision uint32, edit func(*protocol.ResidentSemantics)) {
		t.Helper()
		value := protocol.ResidentSemantics{
			ResidentSemanticsHeader: protocol.ResidentSemanticsHeader{
				Version: 1, Mode: 0, WindowID: 7, ContentEpoch: 9, Revision: revision, TargetRowRevision: 1,
				RowCount: 8, FirstRowID: 1, LastRowID: 8,
			},
			Cursor:     protocol.ResidentCursor{Eligible: true, Row: 1, Col: 3},
			Cursorline: protocol.ResidentCursorline{Present: true, Row: 1, BG: 0x223344},
			Selection:  protocol.ResidentSelection{Present: true, Type: 1, StartRow: 1, StartCol: 3, EndRow: 2, EndCol: 2},
			ResidentGuideUpdate: protocol.ResidentGuideUpdate{
				TabWidth: 2, ActiveGuideCol: 0, GuideCols: []uint16{0},
				GuideReplacements: []protocol.ResidentGuideReplacement{{Start: 0, End: 8, Runs: []protocol.ResidentGuideRun{{Start: 0, End: 1, Level: 0}, {Start: 1, End: 3, Level: 2}, {Start: 3, End: 8, Level: 0}}}},
			},
			ResidentDiagnosticUpdate: protocol.ResidentDiagnosticUpdate{
				DiagnosticMode: 1, Diagnostics: []protocol.ResidentDiagnostic{{StartRow: 1, StartCol: 4, EndRow: 2, EndCol: 1, Severity: 0}},
			},
			ResidentAnnotationUpdate: protocol.ResidentAnnotationUpdate{
				AnnotationMode: 1, Annotations: []protocol.ResidentAnnotation{{Row: 1, Kind: 0, FG: 0xABCDEF, Text: "hint"}},
			},
		}
		edit(&value)
		semantic, err := renderframe.ApplyResidentSemantics(nil, value, window, model.frames.Rows[7])
		if err != nil {
			t.Fatalf("keyframe %d: %v", revision, err)
		}
		model.frames.Semantics[7] = semantic
	}
	assertFresh := func(name string) {
		t.Helper()
		fresh := model
		fresh.lineCache = newLineCache()
		if model.content() != fresh.content() {
			t.Fatalf("%s: the cached body differs from a fresh compose", name)
		}
	}

	assertFresh("initial")
	for revision, step := range []struct {
		name string
		edit func(*protocol.ResidentSemantics)
	}{
		{"cursorline moves", func(v *protocol.ResidentSemantics) { v.Cursorline.Row = 2 }},
		{"cursorline color", func(v *protocol.ResidentSemantics) { v.Cursorline.BG = 0x445566 }},
		{"selection end column", func(v *protocol.ResidentSemantics) { v.Selection.EndCol = 4 }},
		{"selection type", func(v *protocol.ResidentSemantics) { v.Selection.Type = 2 }},
		{"selection gone", func(v *protocol.ResidentSemantics) { v.Selection.Present = false }},
		{"diagnostic severity", func(v *protocol.ResidentSemantics) { v.Diagnostics[0].Severity = 1 }},
		{"diagnostic columns", func(v *protocol.ResidentSemantics) { v.Diagnostics[0].StartCol = 1 }},
		{"annotation text", func(v *protocol.ResidentSemantics) { v.Annotations[0].Text = "changed" }},
		{"annotation row", func(v *protocol.ResidentSemantics) { v.Annotations[0].Row = 0 }},
		{"guide level", func(v *protocol.ResidentSemantics) { v.GuideReplacements[0].Runs[1].Level = 0 }},
		{"active guide", func(v *protocol.ResidentSemantics) { v.ActiveGuideCol = 2 }},
		{"tab width", func(v *protocol.ResidentSemantics) { v.TabWidth = 4 }},
	} {
		model.content()
		keyframe(uint32(revision+2), step.edit)
		assertFresh(step.name)
	}
}
