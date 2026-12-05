package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const reviewTestGeneration = 99

func reviewField(role generated.TaskReviewFieldRole, text string, action byte) generated.TaskReviewField {
	return generated.TaskReviewField{Role: role, Text: text, Action: action}
}

func reviewNode(id, parent string, line uint32, kind generated.TaskReviewNodeKind, flags byte, fields ...generated.TaskReviewField) generated.TaskReviewNode {
	var start uint32
	for i := range fields {
		fields[i].FirstByte = start
		start += uint32(len(fields[i].Text))
		fields[i].LastByte = start
	}
	return generated.TaskReviewNode{ID: id, ParentID: parent, Line: line, Kind: kind, Flags: flags, Fields: fields}
}

func reviewTestChrome(window uint16, offer uint64, selected uint32, replace bool, nodes ...generated.TaskReviewNode) protocol.Command {
	wire := generated.GuiTaskReviewFields{WindowID: window, Generation: reviewTestGeneration, Offer: offer, SelectedLine: selected, Nodes: nodes}
	if replace {
		wire.ReplaceNodes = 1
	}
	return protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiTaskReview, TaskReview: wire}}
}

func reviewTestToolbar() []generated.TaskReviewNode {
	return []generated.TaskReviewNode{
		reviewNode("header", "", 0xfffffff0, generated.TaskReviewNodeKindHeader, 0,
			reviewField(generated.TaskReviewFieldRoleTitle, "*minga-review* Review", 0)),
		reviewNode("actions", "", 0xfffffff1, generated.TaskReviewNodeKindActions, 0,
			reviewField(generated.TaskReviewFieldRoleKeepKey, "y", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Keep", protocol.TaskReviewSelectedCommand),
			reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
			reviewField(generated.TaskReviewFieldRoleKey, "q", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Close", protocol.TaskReviewCommand)),
	}
}

func reviewTreeFixture(t *testing.T, out chan []byte) (Model, protocol.Command) {
	t.Helper()
	nodes := []generated.TaskReviewNode{
		reviewNode("task", "", 0, generated.TaskReviewNodeKindTask, 0, reviewField(generated.TaskReviewFieldRoleTitle, "Fix plan limits", 0)),
		reviewNode("pending", "", 1, generated.TaskReviewNodeKindSection, 0, reviewField(generated.TaskReviewFieldRoleSection, "Unreviewed · 2", 0)),
		reviewNode("file-a", "pending", 2, generated.TaskReviewNodeKindFile, 1,
			reviewField(generated.TaskReviewFieldRoleConnector, "├─ ", protocol.TaskReviewDisclose), reviewField(generated.TaskReviewFieldRoleFile, "some/very/long/folder/feature/limits.ex", protocol.TaskReviewSelect), reviewField(generated.TaskReviewFieldRolePlain, " ", 0), reviewField(generated.TaskReviewFieldRoleMeta, "1", 0)),
		reviewNode("change-a", "file-a", 3, generated.TaskReviewNodeKindChange, 0,
			reviewField(generated.TaskReviewFieldRoleConnector, "│ └─ ", protocol.TaskReviewSelect), reviewField(generated.TaskReviewFieldRoleCurrent, "@@ 4 replace", protocol.TaskReviewSelect)),
		reviewNode("diff-a", "change-a", 4, generated.TaskReviewNodeKindDiff, 0,
			reviewField(generated.TaskReviewFieldRoleRemoved, "- ", 0), reviewField(generated.TaskReviewFieldRoleDiffCode, "old limit", 0)),
		reviewNode("file-b", "pending", 5, generated.TaskReviewNodeKindFile, 3,
			reviewField(generated.TaskReviewFieldRoleConnector, "└─ ", protocol.TaskReviewDisclose), reviewField(generated.TaskReviewFieldRoleFile, "lib/new.ex", protocol.TaskReviewSelect), reviewField(generated.TaskReviewFieldRoleAddition, "new · 1", 0)),
		reviewNode("change-b", "file-b", 6, generated.TaskReviewNodeKindChange, 0, reviewField(generated.TaskReviewFieldRoleHunk, "hidden change", protocol.TaskReviewSelect)),
	}
	rows := make([]protocol.WindowRow, 0, len(nodes))
	for _, node := range nodes {
		var text strings.Builder
		for _, field := range node.Fields {
			text.WriteString(field.Text)
		}
		rows = append(rows, protocol.WindowRow{ID: uint64(node.Line + 1), BufferLine: node.Line, ContentHash: node.Line + 10, SourceLines: 1, Kind: protocol.WindowRowNormal, Text: text.String()})
		if node.ID == "file-b" {
			row := &rows[len(rows)-1]
			row.Kind = protocol.WindowRowFoldStart
			row.Spans = foldTail(uint16(displayWidth(row.Text)), "")
			row.Text += " ⋯ "
		}
	}
	window := rankWindow(rows, 0, 0)
	window.CursorVisible, window.CursorRow, window.CursorCol = true, 3, uint16(displayWidth("│ └─ "))
	window.Rows[3].Spans = []protocol.Span{{StartCol: window.CursorCol, EndCol: window.CursorCol + 2, FG: 0xffffff, BG: 0x223344}}
	window.Geometry.TotalRect = protocol.Rect{Width: 39, Height: 8}
	window.Geometry.ContentRect = protocol.Rect{Row: 1, Col: 1, Width: 37, Height: 6}
	window.Geometry.TextRect = window.Geometry.ContentRect
	window.Geometry.ViewportCols, window.Geometry.ViewportRows = 37, 6
	window.ReviewFrame = generated.PaneReviewFrame{Flags: 3}
	window.AccessibilityGeneration = 57
	window.HiddenRowsSet = true
	window.HiddenRows = []protocol.HiddenRowRange{{StartRow: 6, RowCount: 1}}
	nodes = append(nodes, reviewTestToolbar()...)
	chrome := reviewTestChrome(window.ID, 100, 3, true, nodes...)
	chrome.Chrome.TaskReview.ClosedGroups = []generated.TaskReviewFold{{Line: 5}}
	owner := focusOwnerCommand(0, 0)
	owner.Chrome.FocusOwner.WindowID = uint32(window.ID)
	source := splitLabelWindow(2, 40, 40, 0, "other", "source original", 2001, 11, 0)
	for line := 1; line <= 4; line++ {
		source.Window.Rows = append(source.Window.Rows, protocol.WindowRow{ID: uint64(2001 + line), BufferLine: uint32(line), SourceLines: 1, Text: "source untouched lower row"})
	}
	lease := protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 42}}
	model := applyTo(t, New(80, 24, out), beginFrame(1, 0), testThemeCommand(), protocol.Command{Kind: protocol.CommandWindowContent, Window: window}, source, lease, owner, chrome, commitFrame(1))
	if model.lastFrameOutcome != frameOutcomeApplied {
		t.Fatalf("Review fixture rejected: %+v", model.lastTerminalRejection)
	}
	return model, chrome
}

func findTaskReviewHit(t *testing.T, model Model, line uint32, field uint16) taskReviewHit {
	t.Helper()
	for _, hit := range model.taskReviewPaint.hits {
		if hit.line == line && hit.field == field {
			return hit
		}
	}
	t.Fatalf("missing presented Review field %d/%d", line, field)
	return taskReviewHit{}
}

func TestTaskReviewRendersOneTreeAndPinsLabeledActions(t *testing.T) {
	out := make(chan []byte, 64)
	model, _ := reviewTreeFixture(t, out)
	lines := strings.Split(renderedBody(model), "\n")
	if !strings.Contains(lines[0], "*minga-review* Review") || !strings.Contains(lines[7], "y Keep q Close") {
		t.Fatalf("stationary border missing:\n%s", strings.Join(lines[:8], "\n"))
	}
	body := strings.Join(lines[1:7], "\n")
	for _, want := range []string{"Fix plan limits", "Unreviewed · 2", "▾", "limits.ex", "›", "current", "- old limit", "▸", "new · 1", "source original"} {
		if !strings.Contains(body, want) {
			t.Fatalf("missing %q:\n%s", want, body)
		}
	}
	for _, unwanted := range []string{"hidden change", "y Keep", "some/very/long/folder/feature/limits.ex"} {
		if strings.Contains(body, unwanted) {
			t.Fatalf("duplicate, unfolded or unelided %q:\n%s", unwanted, body)
		}
	}
	if !strings.Contains(lines[3], "limits.ex") || !strings.Contains(lines[6], "new · 1") {
		t.Fatalf("path/count split across rows: %q / %q", lines[3], lines[6])
	}
	// The original source span covers the first hunk glyph, not the
	// additional current-change marker in front of it.
	hunk := findTaskReviewHit(t, model, 3, 1)
	canvas := lipgloss.NewCanvas(80, 24).Compose(lipgloss.NewLayer(model.View().Content))
	cell := canvas.CellAt(hunk.box.X, hunk.box.Y)
	if cell == nil || cell.Style.Bg == nil {
		t.Fatal("search span disappeared from the mapped hunk field")
	}
	r, g, b, _ := cell.Style.Bg.RGBA()
	if r>>8 != 0x22 || g>>8 != 0x33 || b>>8 != 0x44 {
		t.Fatalf("search highlight displaced by tree marker: %x/%x/%x", r, g, b)
	}
	want := protocol.EncodeTaskReviewFit(rankWindowID, reviewTestGeneration, 37, 6)
	found := false
	for _, packet := range drainOutboundPackets(out) {
		if bytes.Equal(want, packet) {
			found = true
		}
	}
	if !found {
		t.Fatalf("missing measured fit %x", want)
	}
}

func TestTaskReviewPublishedOfferAndScrolledPointerAreExact(t *testing.T) {
	out := make(chan []byte, 64)
	model, chrome := reviewTreeFixture(t, out)
	oldView := model.View()
	oldKeys := model.taskReviewKeys.current
	if oldKeys == nil {
		t.Fatal("focused Review has no presented key binding")
	}
	oldHit := findTaskReviewHit(t, model, 3, 1)
	if oldView.Cursor == nil || oldView.Cursor.X != oldHit.box.X || oldView.Cursor.Y != oldHit.box.Y {
		t.Fatalf("cursor lost its mapped field after the tree marker: %+v / %+v", oldView.Cursor, oldHit)
	}
	sourceBefore, sourceOK := model.editorTextTargetAt(43, 1, 0)
	if !sourceOK || sourceBefore.windowID != 2 || sourceBefore.presentationID != 42 {
		t.Fatalf("source pointer lost exact identity: %+v", sourceBefore)
	}
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	chrome.Chrome.TaskReview.Nodes = nil
	chrome.Chrome.TaskReview.Offer = 101
	lease := protocol.Command{Kind: protocol.CommandTextPresentation, TextPresentation: protocol.TextPresentation{WindowID: 2, PresentationID: 42}}
	model = applyTo(t, model, beginFrame(2, 1), chrome, lease, commitFrame(2))
	freshView := model.View()
	freshKeys := model.taskReviewKeys.current
	if oldView.Content == freshView.Content {
		t.Fatal("offer-only update did not publish a new snapshot")
	}
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: oldHit.box.X, Y: oldHit.box.Y})
	for _, shown := range []struct {
		view  tea.View
		offer uint64
	}{{oldView, 100}, {freshView, 101}} {
		shown.view.OnMouse(click)
		hit := model.presentedClick.take()
		if !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, shown.offer, 3, 1)) {
			t.Fatalf("stale pointer was retargeted: %+v", hit)
		}
	}
	drainOutboundPackets(out)
	for _, key := range []struct {
		binding *taskReviewKeyBinding
		offer   uint64
	}{{oldKeys, 100}, {freshKeys, 101}} {
		model.Update(key.binding.capture(tea.KeyPressMsg(tea.Key{Code: 'y', Text: "y"})))
		packets := drainOutboundPackets(out)
		if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeTaskReviewDecision(rankWindowID, reviewTestGeneration, key.offer, protocol.TaskReviewKeep)) {
			t.Fatalf("decision was retargeted: %x", packets)
		}
	}
	updated, _ := model.Update(tea.MouseWheelMsg(tea.Mouse{Button: tea.MouseWheelDown, X: 2, Y: 3}))
	model = updated.(Model)
	sourceAfter, sourceOK := model.editorTextTargetAt(43, 1, 0)
	if !sourceOK || sourceAfter != sourceBefore || !strings.Contains(renderedBody(model), "source original") || !strings.Contains(strings.Split(renderedBody(model), "\n")[5], "source untouched lower row") {
		t.Fatalf("local Review scroll shifted or covered the source: %+v / %+v", sourceBefore, sourceAfter)
	}
	movedCursor := model.View().Cursor
	if moved := findTaskReviewHit(t, model, 3, 1); movedCursor == nil || movedCursor.X != moved.box.X || movedCursor.Y != moved.box.Y {
		t.Fatalf("local scroll moved the cursor off its semantic field: %+v / %+v", movedCursor, moved)
	}
	// The ordinary row-store rank moves the next visible file into the pane.
	// Pointer geometry must follow the local scroll before the BEAM echo.
	file := findTaskReviewHit(t, model, 5, 0)
	if file.box.Y >= 6 {
		t.Fatalf("local scroll did not move the folded file: %+v", file)
	}
	model.View().OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: file.box.X, Y: file.box.Y}))
	hit := model.presentedClick.take()
	if !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 101, 5, 0)) {
		t.Fatalf("local scroll mapped wrong disclosure: %+v", hit)
	}
}

func TestTaskReviewRejectedFrameCannotReplacePresentedNodes(t *testing.T) {
	model, chrome := reviewTreeFixture(t, nil)
	patch := reviewNode("task", "", 0, generated.TaskReviewNodeKindTask, 0, reviewField(generated.TaskReviewFieldRoleTitle, "new title", 0))
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	chrome.Chrome.TaskReview.Nodes = []generated.TaskReviewNode{patch}
	chrome.Chrome.TaskReview.Offer = 111
	staged := applyTo(t, model, beginFrame(2, 1), chrome)
	if strings.Contains(renderedBody(staged), "new title") {
		t.Fatal("staged Review painted before commit")
	}
	rejected := applyTo(t, staged, commitFrame(3))
	if strings.Contains(renderedBody(rejected), "new title") || rejected.taskReviews[rankWindowID].target.offer != 100 {
		t.Fatal("rejected Review replaced a committed document")
	}
	// A valid update changes only one node, retaining unrelated file fields.
	model = applyTo(t, rejected, beginFrame(2, 1), chrome, commitFrame(2))
	if !strings.Contains(renderedBody(model), "new title") || !strings.Contains(renderedBody(model), "limits.ex") {
		t.Fatal("resident patch lost unchanged nodes")
	}
}

func TestTaskReviewBulkOfferDoesNotRequireSelectedChange(t *testing.T) {
	out := make(chan []byte, 64)
	model, chrome := reviewTreeFixture(t, out)
	actions := reviewNode("actions", "", 0xfffffff1, generated.TaskReviewNodeKindActions, 0,
		reviewField(generated.TaskReviewFieldRoleKeepKey, "y", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Keep", protocol.TaskReviewSelectedCommand),
		reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
		reviewField(generated.TaskReviewFieldRoleRejectKey, "n", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Reject", protocol.TaskReviewSelectedCommand),
		reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
		reviewField(generated.TaskReviewFieldRoleKey, "Y", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Keep all", protocol.TaskReviewCommand),
		reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
		reviewField(generated.TaskReviewFieldRoleKey, "q", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Close", protocol.TaskReviewCommand))
	chrome.Chrome.TaskReview.ReplaceNodes = 0
	chrome.Chrome.TaskReview.Nodes = []generated.TaskReviewNode{actions}
	chrome.Chrome.TaskReview.SelectedLine = protocol.TaskReviewNoSelection
	chrome.Chrome.TaskReview.Offer = 108
	model = applyTo(t, model, beginFrame(2, 1), chrome, commitFrame(2))
	view := model.View()
	bind := model.taskReviewKeys.current
	if bind == nil || !bind.bulk || bind.single {
		t.Fatal("bulk selection and single-change decision offers were conflated")
	}
	drainOutboundPackets(out)
	model.Update(bind.capture(tea.KeyPressMsg(tea.Key{Code: 'y', Text: "y"})))
	if got := drainOutboundPackets(out); len(got) != 0 {
		t.Fatalf("disabled single-change key acted: %x", got)
	}
	model.Update(bind.capture(tea.KeyPressMsg(tea.Key{Code: 'Y', Text: "Y"})))
	if got := drainOutboundPackets(out); len(got) != 1 || !bytes.Equal(got[0], protocol.EncodeTaskReviewDecision(rankWindowID, reviewTestGeneration, 108, protocol.TaskReviewKeepAll)) {
		t.Fatalf("bulk key did not echo the presented set: %x", got)
	}
	keep := findTaskReviewHit(t, model, actions.Line, 0)
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: keep.box.X, Y: keep.box.Y}))
	if hit := model.presentedClick.take(); !hit.claimed || hit.packet != nil {
		t.Fatalf("disabled single-change field performed an action: %+v", hit)
	}
	bulk := findTaskReviewHit(t, model, actions.Line, 6)
	view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: bulk.box.X, Y: bulk.box.Y}))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 108, actions.Line, 6)) {
		t.Fatalf("bulk click lost the set offer: %+v", hit)
	}
	owner := focusOwnerCommand(0, 0)
	owner.Chrome.FocusOwner.WindowID = 2
	model = applyTo(t, model, beginFrame(3, 2), owner, commitFrame(3))
	if model.View().InputBinding != nil {
		t.Fatal("Review intercepted ordinary source Vim input")
	}
}

func TestTaskReviewCompactFooterKeepsDecisionAndDiffLabels(t *testing.T) {
	for _, diff := range []string{"Diff", "Hide diff"} {
		t.Run(diff, func(t *testing.T) {
			model, chrome := reviewTreeFixture(t, nil) // 80×24, Review beside source
			actions := reviewNode("actions", "", 0xfffffff1, generated.TaskReviewNodeKindActions, 0,
				reviewField(generated.TaskReviewFieldRoleKeepKey, "y", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Keep", protocol.TaskReviewSelectedCommand),
				reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
				reviewField(generated.TaskReviewFieldRoleRejectKey, "n", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRolePrimaryAction, " Reject", protocol.TaskReviewSelectedCommand),
				reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
				reviewField(generated.TaskReviewFieldRoleKey, "=", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRoleAction, " "+diff, protocol.TaskReviewSelectedCommand),
				reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
				reviewField(generated.TaskReviewFieldRoleKey, "Y", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Keep all", protocol.TaskReviewCommand),
				reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
				reviewField(generated.TaskReviewFieldRoleKey, "]h", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Next", protocol.TaskReviewCommand),
				reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
				reviewField(generated.TaskReviewFieldRoleKey, "↩", protocol.TaskReviewSelectedCommand), reviewField(generated.TaskReviewFieldRoleAction, " Go to", protocol.TaskReviewSelectedCommand),
				reviewField(generated.TaskReviewFieldRolePlain, " ", 0),
				reviewField(generated.TaskReviewFieldRoleKey, "q", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Close", protocol.TaskReviewCommand))
			chrome.Chrome.TaskReview.ReplaceNodes = 0
			chrome.Chrome.TaskReview.Nodes = []generated.TaskReviewNode{actions}
			model = applyTo(t, model, beginFrame(2, 1), chrome, commitFrame(2))
			view := model.View()
			footer := strings.Split(renderedBody(model), "\n")[7]
			if !strings.Contains(footer, "y Keep n Reject = "+diff+" Y all") {
				t.Fatalf("compact Review lost labeled actions: %q", footer)
			}
			for _, index := range []uint16{0, 1, 3, 4, 6, 7, 9, 10} {
				hit := findTaskReviewHit(t, model, actions.Line, index)
				view.OnMouse(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: hit.box.X + hit.box.Width - 1, Y: hit.box.Y}))
				click := model.presentedClick.take()
				want := protocol.EncodeTaskReviewField(rankWindowID, reviewTestGeneration, 100, actions.Line, index)
				if !click.claimed || !bytes.Equal(click.packet, want) {
					t.Fatalf("visible field %d sent %x, want %x", index, click.packet, want)
				}
			}
		})
	}
}

func TestTaskReviewEmptyAndCompletedDrawersStayBesideSource(t *testing.T) {
	for _, test := range []struct {
		message, key, label string
		kind                generated.TaskReviewNodeKind
		role                generated.TaskReviewFieldRole
	}{
		{"No agent edits to review", "q", "Close", generated.TaskReviewNodeKindEmptyAction, generated.TaskReviewFieldRoleTitle},
		{"Passt.", "↩", "Reply to Minga", generated.TaskReviewNodeKindOutcome, generated.TaskReviewFieldRoleDone},
	} {
		t.Run(test.message, func(t *testing.T) {
			source := splitLabelWindow(2, 0, 80, 0, "web/config", "source stays mounted", 2001, 11, 0)
			source.Window.Geometry.TotalRect.Height = 14
			source.Window.Geometry.ContentRect.Height = 13
			source.Window.Geometry.TextRect = source.Window.Geometry.ContentRect
			source.Window.Geometry.ViewportRows = 13
			review := splitLabelWindow(1, 0, 80, 0, "", test.message, 1001, 10, 0)
			review.Window.Geometry.TotalRect = protocol.Rect{Row: 14, Width: 80, Height: 8}
			review.Window.Geometry.ContentRect = protocol.Rect{Row: 15, Col: 1, Width: 78, Height: 6}
			review.Window.Geometry.TextRect = review.Window.Geometry.ContentRect
			review.Window.Geometry.ViewportRows, review.Window.Geometry.ViewportCols = 6, 78
			review.Window.ReviewFrame = generated.PaneReviewFrame{Flags: 3}
			actions := []generated.TaskReviewField{reviewField(generated.TaskReviewFieldRoleKey, test.key, protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " "+test.label, protocol.TaskReviewCommand)}
			if test.key != "q" {
				actions = append(actions, reviewField(generated.TaskReviewFieldRolePlain, " ", 0), reviewField(generated.TaskReviewFieldRoleKey, "q", protocol.TaskReviewCommand), reviewField(generated.TaskReviewFieldRoleAction, " Close", protocol.TaskReviewCommand))
			}
			nodes := []generated.TaskReviewNode{
				reviewTestToolbar()[0],
				reviewNode("body", "", 0, test.kind, 0, reviewField(test.role, test.message, 0)),
				reviewNode("actions", "", 0xfffffff1, generated.TaskReviewNodeKindActions, 0, actions...),
			}
			model := applyTo(t, New(80, 24, nil), beginFrame(1, 0), testThemeCommand(), source, review, reviewTestChrome(1, 0, protocol.TaskReviewNoSelection, true, nodes...), commitFrame(1))
			lines := strings.Split(renderedBody(model), "\n")
			if !strings.Contains(lines[1], "source stays mounted") || !strings.Contains(lines[14], "*minga-review* Review") || !strings.Contains(lines[21], test.label) {
				t.Fatalf("drawer replaced source or lost chrome:\n%s", strings.Join(lines, "\n"))
			}
			body := strings.Join(lines[15:21], "\n")
			if strings.Count(body, test.message) != 1 || strings.Contains(body, "~") || strings.Contains(body, test.label) {
				t.Fatalf("drawer repeated the raw buffer or its action legend:\n%s", body)
			}
			if test.kind == generated.TaskReviewNodeKindOutcome {
				canvas := lipgloss.NewCanvas(80, 24).Compose(lipgloss.NewLayer(model.View().Content))
				cell := canvas.CellAt(1, model.layout.body.Y+15)
				if cell == nil || cell.Content != "P" || cell.Style.Attrs&uv.AttrBold == 0 {
					t.Fatalf("completion word is not drawn bold: %+v", cell)
				}
			}
		})
	}
}
