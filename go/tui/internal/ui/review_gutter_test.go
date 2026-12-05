package ui

import (
	"slices"
	"testing"

	"charm.land/lipgloss/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func reviewGutterWindow(id, col uint16, resident, removed bool) protocol.Command {
	rows := []protocol.WindowRow{
		{ID: 101, ContentHash: 1, Kind: protocol.WindowRowVirtualLine, Text: "old"},
		{ID: 102, ContentHash: 2, SourceLines: 1, Text: "new"},
		{ID: 103, ContentHash: 3, BufferLine: 1, SourceLines: 1, Text: "next"},
	}
	if !removed {
		rows = rows[1:]
	}
	return protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{
		ID: id, ContentEpoch: 10, ResidentRows: resident, Rows: rows,
		GeometrySet: true, Geometry: protocol.PaneGeometry{
			ContentRect:  protocol.Rect{Col: col, Width: 18, Height: 3},
			TextRect:     protocol.Rect{Col: col + 5, Width: 13, Height: 3},
			ViewportRows: 3, TotalLines: 2, TotalVisualRows: uint32(len(rows)),
		},
	}}
}

func reviewGutterCommand(id uint16, resident, removed, retain bool, marks map[uint64]protocol.GutterReviewMarkKind) protocol.Command {
	gutter := protocol.Gutter{
		WindowID: id, ContentHeight: 3, LineNumberStyle: 1, LineNumberWidth: 3, SignColWidth: 2,
		ReviewMarks: marks,
		AuthorshipUpdate: &protocol.GutterAuthorshipUpdate{
			Kind: protocol.GutterAuthorshipSnapshot, Revision: 7,
			Added: []protocol.AuthoredGutterRegion{
				{Role: protocol.AuthoredGutterKept, FirstLine: 0, LastLine: 0},
				{Role: protocol.AuthoredGutterPending, Unit: 42, FirstLine: 1, LastLine: 1},
			},
		},
	}
	if resident {
		gutter.Resident = &protocol.ResidentGutterEntries{ContentEpoch: 10, LineCount: 2, RetainOverrides: retain}
		if retain {
			gutter.AuthorshipUpdate = &protocol.GutterAuthorshipUpdate{Kind: protocol.GutterAuthorshipRetain, Revision: 7, Base: 7}
		}
	} else {
		gutter.Entries = []protocol.GutterEntry{{BufferLine: 0}, {BufferLine: 1}}
		if removed {
			gutter.Entries = append([]protocol.GutterEntry{{DisplayType: 3}}, gutter.Entries...)
		}
	}
	return protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiGutter, WindowGutter: gutter}}
}

func TestReviewGutterReplacesInkWithoutTextChanges(t *testing.T) {
	for _, tc := range []struct {
		name     string
		resident bool
	}{{"resident", true}, {"windowed", false}} {
		t.Run(tc.name, func(t *testing.T) {
			const first, sibling = 7, 8
			theme := testThemeCommand()
			theme.Chrome.Theme.Colors[themeGitAddedFG] = 0x30A040
			theme.Chrome.Theme.Colors[themeGitDeletedFG] = 0xE05060
			theme.Chrome.Theme.Colors[byte(generated.ColorRoleMingaKept)] = 0xA484BE
			lease := func(id uint16) protocol.Command {
				return protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: id, PresentationID: uint64(id) + 100}}
			}
			model := applyTo(t, New(40, 8, nil), beginFrame(1, 0), theme,
				reviewGutterWindow(first, 0, tc.resident, true), reviewGutterWindow(sibling, 18, tc.resident, false),
				reviewGutterCommand(first, tc.resident, true, false, map[uint64]protocol.GutterReviewMarkKind{101: protocol.GutterReviewRemoved, 102: protocol.GutterReviewAdded}),
				reviewGutterCommand(sibling, tc.resident, false, false, nil), lease(first), lease(sibling), commitFrame(1))
			render := func(id uint16) ([]string, []gutterActHit) {
				var hits []gutterActHit
				lines := model.renderWindowRowsWithHits(model.windows[id], 0, 0, &hits)
				return lines, hits
			}
			assertCell := func(line string, col int, glyph, fg, attrs string) {
				t.Helper()
				cell := lipgloss.NewCanvas(18, 1).Compose(lipgloss.NewLayer(line)).CellAt(col, 0)
				if cell == nil || cell.Content != glyph {
					t.Fatalf("column %d: got %+v, want %q", col, cell, glyph)
				}
				style := effectiveStyle(cell.Style, "", "")
				if fg != "" && (style.fg != fg || style.attrs != attrs) {
					t.Errorf("%q ink: got %+v, want %s %s", glyph, style, fg, attrs)
				}
			}
			assertSourceHit := func() {
				t.Helper()
				assertTextTarget(t, model, model.layout.body.X+6, model.layout.body.Y+1, first, first+100, 1, 102, 1)
			}
			initial, hits := render(first)
			other, _ := render(sibling)
			assertCell(initial[0], 1, "−", "#e05060", "")
			assertCell(initial[1], 1, "1", "#30a040", "bold")
			assertCell(initial[1], 4, "│", "#a484be", "")
			assertCell(initial[1], 5, "n", "", "")
			assertCell(other[0], 1, "1", "#c7d0e8", "bold")
			assertSourceHit()
			if len(hits) != 2 || hits[0].y != 1 || hits[1].y != 2 || hits[1].head.Unit != 42 {
				t.Fatalf("review marks changed the authorship hits: %+v", hits)
			}

			// Gutter-only replacement must invalidate exactly the affected composed lines.
			model = applyTo(t, model, beginFrame(2, 1),
				reviewGutterCommand(first, tc.resident, true, true, map[uint64]protocol.GutterReviewMarkKind{103: protocol.GutterReviewAdded}),
				lease(first), lease(sibling), commitFrame(2))
			replaced, newHits := render(first)
			assertCell(replaced[0], 1, " ", "", "")
			assertCell(replaced[1], 1, "1", "#c7d0e8", "bold")
			assertCell(replaced[2], 1, "2", "#30a040", "")
			assertCell(replaced[1], 4, "│", "#a484be", "")
			assertSourceHit()
			if !slices.Equal(hits, newHits) {
				t.Fatalf("gutter-only replacement modified author targets: before %+v, after %+v", hits, newHits)
			}
			model = applyTo(t, model, beginFrame(3, 2), reviewGutterCommand(first, tc.resident, true, true, nil), lease(first), lease(sibling), commitFrame(3))
			cleared, _ := render(first)
			assertCell(cleared[2], 1, "2", "#697088", "")
			assertSourceHit()
		})
	}
}

func TestReviewGutterRejectsStaleVisualRowsAtomically(t *testing.T) {
	for _, resident := range []bool{false, true} {
		for _, tc := range []struct {
			name        string
			marks       map[uint64]protocol.GutterReviewMarkKind
			replaceText bool
		}{
			{"unknown row", map[uint64]protocol.GutterReviewMarkKind{999: protocol.GutterReviewRemoved}, false},
			{"removed mark on source", map[uint64]protocol.GutterReviewMarkKind{102: protocol.GutterReviewRemoved}, false},
			{"added mark on virtual", map[uint64]protocol.GutterReviewMarkKind{101: protocol.GutterReviewAdded}, false},
			{"row replaced without refreshing marks", nil, true},
		} {
			t.Run(tc.name, func(t *testing.T) {
				const id = 7
				content := reviewGutterWindow(id, 0, resident, true)
				model := applyTo(t, New(30, 8, nil), beginFrame(1, 0), testThemeCommand(), content,
					reviewGutterCommand(id, resident, true, false, map[uint64]protocol.GutterReviewMarkKind{101: protocol.GutterReviewRemoved}), commitFrame(1))
				before := model.renderWindowRows(model.windows[id])
				bad := reviewGutterCommand(id, resident, true, true, tc.marks)
				if tc.replaceText {
					bad = reviewGutterWindow(id, 0, resident, false)
				}
				model = applyTo(t, model, beginFrame(2, 1), bad, commitFrame(2))
				after := model.renderWindowRows(model.windows[id])
				if model.lastCommittedSeq != 1 || !slices.Equal(before, after) {
					t.Fatal("invalid review mark published a new frame")
				}
			})
		}
	}
}
