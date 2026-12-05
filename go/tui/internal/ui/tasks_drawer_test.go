package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func tasksDrawerModel(t *testing.T, focused uint8) Model {
	t.Helper()
	model := New(100, 24, nil)
	model.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiTasksDrawer: {TasksDrawer: generated.GuiTasksDrawerFields{
			Visible: 1, Focused: focused, Name: "*minga-tasks*", Title: "Minga Tasks",
			KeyOffer: 51,
			Counts:   []generated.TasksDrawerCount{{State: 2, Count: 1}, {State: 1, Count: 2}},
			Hints:    []generated.TasksDrawerHint{{Key: "j/k", Label: "move"}, {Key: "q", Label: "close"}},
			Rows: []generated.TasksDrawerRow{
				{
					ID: "t1", Flags: tasksDrawerRowFlagSelected, State: 2, Title: "Add tests for the classifier",
					Words: "Needs you · wants to change a file", Age: "2m",
					Detail:        []generated.TasksDrawerLine{{Text: "Create test/usage_limit_test.exs +86"}},
					Actions:       []generated.TasksDrawerHint{{Key: "y", Label: "Approve once"}, {Key: "n", Label: "Deny"}},
					ApprovalOffer: 51,
				},
				{ID: "t2", State: 1, Title: "Show the plan limit", Words: "Running edit_file", Age: "4m"},
				{ID: "t2.s1", Depth: 1, Flags: tasksDrawerRowFlagLast, State: 1, Title: "Fact-check", Words: "Working", Age: "now"},
			},
		}},
	}
	model.surfacePlacements = []generated.SurfacePlacement{{
		SurfaceID: surfaceIDTasksDrawer, Rect: generated.Rect{Row: 12, Col: 0, Width: 100, Height: 9}, Z: 175, HitKind: 8,
	}}
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	_ = model.View()
	return model
}

func TestTasksDrawerIsARealSplitWithItsHeaderRowsAndHints(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	if model.layout.drawer.Height != 9 || model.layout.body.Y+model.layout.body.Height > model.layout.drawer.Y {
		t.Fatalf("the editor body must end above the drawer: body=%+v drawer=%+v", model.layout.body, model.layout.drawer)
	}
	lines := model.renderTasksDrawer(model.chrome[generated.OPGuiTasksDrawer].TasksDrawer, 100, 9)
	text := ansi.Strip(strings.Join(lines, "\n"))
	for _, want := range []string{"*minga-tasks*", "Minga Tasks", "◉ 1", "◐ 2", "◉", "Add tests for the classifier",
		"Needs you · wants to change a file", "Create test/usage_limit_test.exs +86", "y Approve once", "n Deny",
		"└─", "Fact-check", "j/k move", "q close", "╭", "╰"} {
		if !strings.Contains(text, want) {
			t.Fatalf("drawer is missing %q:\n%s", want, text)
		}
	}
	for _, line := range lines {
		if width := ansi.StringWidth(line); width != 100 {
			t.Fatalf("every drawer line fills the split, got width %d: %q", width, ansi.Strip(line))
		}
	}
}

func TestTasksDrawerClicksUseTheFlushedRowOffer(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	shown := model.View()
	approve := clickAt(waitForZone(t, model, zoneIDTasksDrawerAction("t1", "y")))
	row := clickAt(waitForZone(t, model, zoneIDTasksDrawerRow("t2.s1")))
	close := clickAt(waitForZone(t, model, tasksDrawerCloseZone))
	drawer := model.layout.drawer
	empty := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: drawer.X + 2, Y: drawer.Y + drawer.Height - 2})

	replaced := model.chrome[generated.OPGuiTasksDrawer]
	replaced.TasksDrawer.Rows[0].ApprovalOffer = 52
	replaced.TasksDrawer.KeyOffer = 52
	model.chrome[generated.OPGuiTasksDrawer] = replaced
	next := model.View()

	for _, test := range []struct {
		view  tea.View
		click tea.MouseClickMsg
		want  []byte
	}{
		{shown, approve, protocol.EncodeGUITasksDrawerAction("t1", "y", 51, true)},
		{next, approve, protocol.EncodeGUITasksDrawerAction("t1", "y", 52, true)},
		{shown, row, protocol.EncodeGUITasksDrawerAction("t2.s1", "select", 0, false)},
		{shown, close, protocol.EncodeGUITasksDrawerAction("", "q", 0, false)},
		{shown, empty, protocol.EncodeGUITasksDrawerAction("", "focus", 0, false)},
	} {
		test.view.OnMouse(test.click)
		if got := model.presentedClick.take(); !got.claimed || !bytes.Equal(got.packet, test.want) {
			t.Fatalf("published click at %v sent %x, want %x", test.click.Mouse(), got.packet, test.want)
		}
	}
}

func TestTasksDrawerKeyKeepsItsPaintedOfferAcrossNewCommits(t *testing.T) {
	packets := make(chan []byte, 16)
	model := tasksDrawerModel(t, 1)
	model.out = packets
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
	key := tea.KeyPressMsg(tea.Key{Code: 'n', Mod: tea.ModAlt})
	model.View()
	painted := model.tasksKeyboard.current
	if model.View().InputBinding != painted.binding {
		t.Fatal("unchanged paints did not retain the same key binding")
	}
	replaced := model.chrome[generated.OPGuiTasksDrawer]
	replaced.TasksDrawer.KeyOffer = 52
	model.chrome[generated.OPGuiTasksDrawer] = replaced
	model.View()
	fresh := model.tasksKeyboard.current
	repeated := tea.KeyPressMsg(tea.Key{Code: 'n', Mod: tea.ModAlt, IsRepeat: true})
	replaced.TasksDrawer.KeyOffer = 0
	model.chrome[generated.OPGuiTasksDrawer] = replaced
	model.View()
	answerless := model.tasksKeyboard.current

	for _, tt := range []struct {
		key       tea.Msg
		committed uint64
		want      uint64
	}{
		{painted.capture(key), 52, 51},
		{fresh.capture(key), 52, 52},
		{fresh.capture(repeated), 52, 0},
		{answerless.capture(key), 52, 0},
	} {
		replaced.TasksDrawer.KeyOffer = tt.committed
		model.chrome[generated.OPGuiTasksDrawer] = replaced
		result, _ := model.Update(tt.key)
		model = result.(Model)
		select {
		case got := <-packets:
			if want := protocol.EncodeGUITasksDrawerKey('n', protocol.ModAlt, tt.want, tt.want != 0); !bytes.Equal(got, want) {
				t.Fatalf("captured key sent %x, want %x", got, want)
			}
		default:
			t.Fatal("captured Tasks key lost its origin")
		}
	}

	// A still-visible drawer does not capture keys while the source owns them.
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 0}}
	if model.View().InputBinding != nil {
		t.Fatal("a visible, unfocused drawer must not bind source keys")
	}
	model.Update(key)
	select {
	case got := <-packets:
		if cp, mods, ok := protocol.KeyPressIdentity(got); !ok || cp != 'n' || mods != protocol.ModAlt {
			t.Fatalf("source key was not preserved as editor input: %x", got)
		}
	default:
		t.Fatal("source key was not sent")
	}
}

func TestClippedTasksRequestCannotPublishApprovalAuthority(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
	visible := model.View()
	if model.tasksKeyboard.current == nil || model.tasksKeyboard.current.offer != 51 {
		t.Fatal("a fully shown approval did not carry its offer")
	}
	// Three rows fit the frame and selected row heading, not its target.
	model.layout.drawer.Height = 3
	clipped := model.View()
	if !strings.Contains(clipped.Content, "Add tests for the classifier") || strings.Contains(clipped.Content, "usage_limit_test.exs") {
		t.Fatalf("wanted a visible heading and clipped target:\n%s", ansi.Strip(clipped.Content))
	}
	if clipped.InputBinding == nil || clipped.InputBinding == visible.InputBinding ||
		model.tasksKeyboard.current.offer != 51 || model.tasksKeyboard.current.targetVisible {
		t.Fatal("a clipped request must retain its exact reveal offer without approval authority")
	}
	packets := make(chan []byte, 1)
	model.out = packets
	model.Update(model.tasksKeyboard.current.capture(tea.KeyPressMsg(tea.Key{Code: '=', Text: "="})))
	select {
	case got := <-packets:
		if !bytes.Equal(got, protocol.EncodeGUITasksDrawerKey('=', 0, 51, false)) {
			t.Fatalf("clipped reveal sent %x", got)
		}
	default:
		t.Fatal("clipping swallowed the reveal key")
	}
	click := clickAt(waitForZone(t, model, zoneIDTasksDrawerRow("t1")))
	click.Button = tea.MouseRight
	clipped.OnMouse(click)
	if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUIActMenuTasksTarget("t1", 51)) {
		t.Fatalf("clipped right-click lost the presented request offer: %x", got.packet)
	}
}

func TestTasksApprovalLabelsDistinguishLongTargetsAt80By24(t *testing.T) {
	packets := make(chan []byte, 1)
	model := tasksDrawerModel(t, 1)
	model.out = packets
	model.width, model.layout.drawer.Width = 80, 80
	drawer := model.chrome[generated.OPGuiTasksDrawer]
	menu := generated.GuiActMenuFields{
		Visible: 1, BoundKeys: 1, AnchorRow: actMenuCenter, AnchorColumn: actMenuCenter,
		Lead: []generated.ActMenuRow{{ID: 1, Key: "y", Label: "Approve once"}},
	}
	prefix := "Edit apps/" + strings.Repeat("the-common-path/", 7)
	key := tea.KeyPressMsg(tea.Key{Code: 'y', Text: "y"})
	checkKey := func(want []byte) {
		t.Helper()
		model.Update(model.tasksKeyboard.current.capture(key))
		select {
		case got := <-packets:
			if !bytes.Equal(got, want) {
				t.Fatalf("painted key sent %x, want %x", got, want)
			}
		default:
			t.Fatal("painted key was not sent")
		}
	}
	for index, filename := range []string{"api.txt", "web.txt"} {
		title := prefix + filename
		offer := uint64(51 + index)
		drawer.TasksDrawer.Rows[0].Detail[0].Text = title
		drawer.TasksDrawer.Rows[0].ApprovalOffer = offer
		drawer.TasksDrawer.KeyOffer = offer
		drawer.TasksDrawer.View = tasksDrawerViewList
		model.chrome[generated.OPGuiTasksDrawer] = drawer
		delete(model.chrome, generated.OPGuiActMenu)
		model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
		shown := model.View()
		if !strings.Contains(ansi.Strip(shown.Content), filename) {
			t.Fatalf("selected request lost its filename in the 80×24 drawer:\n%s", ansi.Strip(shown.Content))
		}
		checkKey(protocol.EncodeGUITasksDrawerKey('y', 0, offer, true))
		shown.OnMouse(clickAt(waitForZone(t, model, zoneIDTasksDrawerAction("t1", "y"))))
		if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUITasksDrawerAction("t1", "y", offer, true)) {
			t.Fatalf("drawer click = %x for %s", got.packet, filename)
		}

		drawer.TasksDrawer.View, drawer.TasksDrawer.ViewTitle = tasksDrawerViewDiff, title
		model.chrome[generated.OPGuiTasksDrawer] = drawer
		if shown := model.View(); !strings.Contains(ansi.Strip(shown.Content), filename) {
			t.Fatalf("Diff clipped the request filename on 80×24:\n%s", ansi.Strip(shown.Content))
		}
		checkKey(protocol.EncodeGUITasksDrawerKey('y', 0, offer, true))

		menu.OfferID, menu.Title = uint64(61+index), title
		model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: menu}
		model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 16}}
		menuView := model.View()
		if !strings.Contains(ansi.Strip(menuView.Content), filename) {
			t.Fatalf("Act menu clipped the request filename on 80×24:\n%s", ansi.Strip(menuView.Content))
		}
		checkKey(protocol.EncodeGUIActMenuKey(menu.OfferID, 'y', 0, true))
		_, painted := model.floatingActMenu()
		if len(painted.rows) != 1 {
			t.Fatal("wrapped title displaced the decision button")
		}
		box := painted.rows[0].box
		click := tea.MouseClickMsg(tea.Mouse{X: box.X, Y: box.Y, Button: tea.MouseLeft})
		menuView.OnMouse(click)
		if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUIBoundActMenuAction(menu.OfferID, 1, true)) {
			t.Fatalf("Act menu click = %x for %s", got.packet, filename)
		}
	}

	// A label that cannot fit still emits menu-specific keys without decision authority.
	menu.Title = strings.Repeat("too long to fit/", 160)
	model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: menu}
	clippedMenu := model.View()
	checkKey(protocol.EncodeGUIActMenuKey(menu.OfferID, 'y', 0, false))
	_, painted := model.floatingActMenu()
	if len(painted.rows) != 1 {
		t.Fatal("clipped menu request hid the existing pointer control")
	}
	box := painted.rows[0].box
	clippedMenu.OnMouse(tea.MouseClickMsg(tea.Mouse{X: box.X, Y: box.Y, Button: tea.MouseLeft}))
	if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUIBoundActMenuAction(menu.OfferID, 1, false)) {
		t.Fatalf("clipped menu pointer sent authority: %x", got.packet)
	}
}

func TestTasksComposedTextFiltersOnlyTheCapturedActMenu(t *testing.T) {
	packets := make(chan []byte, 4)
	model := tasksDrawerModel(t, 1)
	model.out = packets
	const text = "y\u0301"
	key := tea.KeyPressMsg(tea.Key{Code: 'y', Text: text})
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 14}}
	model.View()
	drawerKey := model.tasksKeyboard.current.capture(key)
	model.Update(drawerKey)
	if len(packets) != 0 {
		t.Fatal("a composed key must not invoke the drawer's approval shortcut")
	}

	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 16}}
	model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: generated.GuiActMenuFields{Visible: 1, OfferID: 61, BoundKeys: 1}}
	model.View()
	menu := model.tasksKeyboard.current
	menuKey := menu.capture(key)
	menuPaste := menu.capturePaste(tea.PasteMsg{Content: text})
	model.chrome[generated.OPGuiActMenu] = protocol.ChromePayload{ActMenu: generated.GuiActMenuFields{Visible: 1, OfferID: 62, BoundKeys: 1}}
	for _, input := range []tea.Msg{menuKey, menuPaste} {
		model.Update(input)
		select {
		case got := <-packets:
			if want := protocol.EncodeGUIActMenuFilterText(61, text); !bytes.Equal(got, want) {
				t.Fatalf("composed text sent %x, want the original menu's entire text %x", got, want)
			}
		default:
			t.Fatal("composed text was dropped instead of going to the menu filter")
		}
	}
}

func TestHiddenTasksDrawerReservesNothing(t *testing.T) {
	model := New(100, 24, nil)
	model.chrome = map[byte]protocol.ChromePayload{generated.OPGuiTasksDrawer: {}}
	model.layout = model.computeLayout()
	if model.layout.drawer.Height != 0 || model.tasksDrawerLayer() != nil {
		t.Fatal("a hidden drawer takes no rows and paints nothing")
	}
}

func TestTasksDrawerShowsADiffFromItsOffsetAndAsksItsQuestion(t *testing.T) {
	model := New(100, 24, nil)
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, Name: "*minga-tasks*", Title: "Minga Tasks",
		View: tasksDrawerViewDiff, ViewTitle: "Add tests · Create a_test.exs +2", ViewOffset: 1,
		ViewLines: []generated.TasksDrawerLine{{Text: "@@ -0,0 +1,2 @@"}, {Text: "+ defmodule ATest do"}, {Text: "+ end"}},
		Prompt:    "Stop “Plan limit”? y stop · n keep it running",
	}
	text := ansi.Strip(strings.Join(model.renderTasksDrawer(drawer, 100, 8), "\n"))
	for _, want := range []string{"Add tests · Create a_test.exs +2", "+ defmodule ATest do", "+ end", "Stop “Plan limit”?"} {
		if !strings.Contains(text, want) {
			t.Fatalf("diff view is missing %q:\n%s", want, text)
		}
	}
	if strings.Contains(text, "@@ -0,0") {
		t.Fatalf("the view starts at the BEAM's offset:\n%s", text)
	}
}

func TestTasksDrawerKeepsTheSelectedRowOnScreen(t *testing.T) {
	model := New(100, 24, nil)
	rows := []generated.TasksDrawerRow{}
	for _, title := range []string{"one", "two", "three", "four", "five", "six", "seven"} {
		rows = append(rows, generated.TasksDrawerRow{ID: title, State: 1, Title: title, Words: "Working"})
	}
	rows[6].Flags = tasksDrawerRowFlagSelected
	drawer := generated.GuiTasksDrawerFields{Visible: 1, Focused: 1, Name: "*minga-tasks*", Title: "Minga Tasks", Rows: rows}
	text := ansi.Strip(strings.Join(model.renderTasksDrawer(drawer, 100, 6), "\n"))
	if !strings.Contains(text, "seven") || strings.Contains(text, " one ") {
		t.Fatalf("the selected last row must be visible in a short drawer:\n%s", text)
	}
}

func TestTasksDrawerLongWordsNeverRunIntoTheActions(t *testing.T) {
	model := New(100, 24, nil)
	row := generated.TasksDrawerRow{
		ID: "t1", State: 5, Title: "Edit lib/another.ex: add the line at the end of the file", Age: "now",
		Words:   "Failed · did not start: no model is set up (SPC a S m picks one) and more words here",
		Actions: []generated.TasksDrawerHint{{Key: "o", Label: "Output"}},
	}
	line := ansi.Strip(model.tasksDrawerRowLines(row, 100, true, tasksDrawerColumnsForRows([]generated.TasksDrawerRow{row}, 100))[0])
	if ansi.StringWidth(line) != 100 || !strings.Contains(line, " o Output") {
		t.Fatalf("the action keeps its gap and the row its width: %q", line)
	}
}

func TestEmptyTasksDrawerSaysWhatHappenedAndItsStepsRunTheirCommands(t *testing.T) {
	model := New(100, 24, nil)
	model.chrome = map[byte]protocol.ChromePayload{
		generated.OPGuiTasksDrawer: {TasksDrawer: generated.GuiTasksDrawerFields{
			Visible: 1, Focused: 1, Name: "*minga-tasks*", Title: "Minga Tasks",
			Hints:    []generated.TasksDrawerHint{{Key: "↩", Label: "run"}, {Key: "q", Label: "close"}},
			HasEmpty: 1,
			Empty: generated.EmptyList{
				Title: "No one's at the table yet.",
				Why:   "Give Minga a task. Each one gets its own conversation, review and place in the modeline.",
				Actions: []generated.EmptyListAction{
					{ID: "agent_new_task", Key: "c", Label: "New task"},
					{ID: "agent_session_history", Key: "SPC a S h", Label: "Resume an earlier session"},
				},
			},
		}},
	}
	model.surfacePlacements = []generated.SurfacePlacement{{
		SurfaceID: surfaceIDTasksDrawer, Rect: generated.Rect{Row: 12, Col: 0, Width: 100, Height: 9}, Z: 175, HitKind: 8,
	}}
	model.layout = model.computeLayout()
	shown := model.View()

	text := ansi.Strip(strings.Join(model.renderTasksDrawer(model.chrome[generated.OPGuiTasksDrawer].TasksDrawer, 100, 9), "\n"))
	for _, want := range []string{"No one's at the table yet.", "Give Minga a task.", "c", "New task", "SPC a S h", "Resume an earlier session"} {
		if !strings.Contains(text, want) {
			t.Fatalf("empty drawer is missing %q:\n%s", want, text)
		}
	}

	step := waitForZone(t, model, zoneIDTasksDrawerEmptyAction(1))
	shown.OnMouse(clickAt(step))
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIExecuteCommand("agent_session_history")) {
		t.Fatalf("a next step runs its command, claimed=%v packet=%v", hit.claimed, hit.packet)
	}
}

func TestNarrowTasksDrawerRowsCutWithEllipsisAndKeepTheirGaps(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	row := generated.TasksDrawerRow{
		ID: "t9", State: 3, Title: "Refactor the picker sources so every source owns its own fetch",
		Words: "Waiting · rate limited, retry in 40 s", Age: "now",
		Actions: []generated.TasksDrawerHint{{Key: "r", Label: "Retry now"}},
	}
	line := ansi.Strip(model.tasksDrawerRowLines(row, 60, true, tasksDrawerColumnsForRows([]generated.TasksDrawerRow{row}, 60))[0])
	if !strings.Contains(line, "…") {
		t.Fatalf("a cut title or state reason ends in an ellipsis: %q", line)
	}
	if strings.Contains(line, "sr Retry") || strings.Contains(line, "0r Retry") {
		t.Fatalf("the state words must not run into the action: %q", line)
	}
	if !strings.Contains(line, "  r Retry now") {
		t.Fatalf("a gap separates the state words from the action: %q", line)
	}

	asking := generated.TasksDrawerRow{
		ID: "t1", Flags: tasksDrawerRowFlagSelected, State: 2, Title: "Add tests",
		Words: "Needs you · wants to change a file", Age: "2m",
		Detail: []generated.TasksDrawerLine{{Text: "Create test/usage_limit_test.exs +86"}},
		Actions: []generated.TasksDrawerHint{
			{Key: "y", Label: "Approve once"}, {Key: "a", Label: "Always for this session"},
			{Key: "t", Label: "This turn"}, {Key: "n", Label: "Deny"}, {Key: "=", Label: "Show diff"},
		},
	}
	lines := model.tasksDrawerRowLines(asking, 50, true, tasksDrawerColumnsForRows([]generated.TasksDrawerRow{asking}, 50))
	answers := make([]string, 0, len(lines))
	for _, line := range lines[2:] {
		answers = append(answers, ansi.Strip(line))
	}
	if len(answers) < 2 {
		t.Fatalf("answers that do not fit wrap onto another line: %q", answers)
	}
	for _, line := range answers {
		if ansi.StringWidth(line) != 50 || !strings.HasSuffix(line, " ") {
			t.Fatalf("every answer line fills the row and keeps its trailing inset: %q", line)
		}
	}
	joined := strings.Join(answers, "\n")
	for _, want := range []string{"y Approve once", "a Always for this session", "t This turn", "n Deny", "= Show diff"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("every answer stays visible and whole, %q is missing: %q", want, answers)
		}
	}
}

func TestNarrowTasksDrawerViewHeadingKeepsItsTrailingInset(t *testing.T) {
	model := New(100, 24, nil)
	drawer := generated.GuiTasksDrawerFields{
		Visible: 1, Focused: 1, Name: "*minga-tasks*", Title: "Minga Tasks", View: tasksDrawerViewDiff,
		ViewTitle: "Add tests for the usage-limit classifier · Create test/minga_agent/usage_limit_test.exs +86",
		ViewLines: []generated.TasksDrawerLine{{Text: "+ defmodule ATest do"}},
	}
	lines := model.tasksDrawerViewLines(drawer, 60, 4)
	heading, continuation := ansi.Strip(lines[0]), ansi.Strip(lines[1])
	if ansi.StringWidth(heading) != 60 || !strings.HasSuffix(heading, " ") ||
		!strings.Contains(continuation, "usage_limit_test.exs +86") {
		t.Fatalf("wrapped target lost its trailing inset or filename: %q / %q", heading, continuation)
	}
}

func TestTasksDrawerColumnsAndPresentedActionsAtWideAndCompactWidths(t *testing.T) {
	for _, width := range []int{120, 80} {
		model := tasksDrawerModel(t, 1)
		model.width, model.layout.drawer.Width = width, width
		drawer := model.chrome[generated.OPGuiTasksDrawer]
		rows := drawer.TasksDrawer.Rows
		rows[0].Title = strings.Repeat("Long goal ", 12)
		rows[0].Actions = []generated.TasksDrawerHint{
			{Key: "y", Label: "Approve once"},
			{Key: "a", Label: "Always for this session"},
			{Key: "t", Label: "This turn"},
			{Key: "n", Label: "Deny"},
			{Key: "=", Label: "Show diff"},
			{Key: "↩", Label: "Open conversation"},
		}
		rows[1].Actions = []generated.TasksDrawerHint{{Key: "i", Label: "Inspect"}}
		rows[2].Actions = []generated.TasksDrawerHint{{Key: "r", Label: "Retry now"}}
		model.chrome[generated.OPGuiTasksDrawer] = drawer
		view := model.View()
		text := ansi.Strip(view.Content)
		stateColumn := -1
		actionColumn := -1
		for _, line := range strings.Split(text, "\n") {
			for _, label := range []string{"Needs you · wants to change a file", "Running edit_file", "Working"} {
				if i := strings.Index(line, label); i >= 0 {
					col := ansi.StringWidth(line[:i])
					if stateColumn != -1 && stateColumn != col {
						t.Fatalf("%d columns: %q at %d, wanted %d", width, label, col, stateColumn)
					}
					stateColumn = col
				}
			}
			for _, label := range []string{"i Inspect", "r Retry now"} {
				if i := strings.Index(line, label); i >= 0 {
					col := ansi.StringWidth(line[:i])
					if actionColumn != -1 && actionColumn != col {
						t.Fatalf("%d columns: %q at %d, wanted %d", width, label, col, actionColumn)
					}
					actionColumn = col
				}
			}
		}
		for _, label := range []string{"…", "Needs you · wants to change a file", "Running edit_file", "Working", "i Inspect", "r Retry now"} {
			if !strings.Contains(text, label) {
				t.Fatalf("%d columns: %q missing:\n%s", width, label, text)
			}
		}
		for _, action := range rows[0].Actions {
			if !strings.Contains(text, action.Key+" "+action.Label) {
				t.Fatalf("%d columns: action %q missing:\n%s", width, action.Label, text)
			}
			view.OnMouse(clickAt(waitForZone(t, model, zoneIDTasksDrawerAction(rows[0].ID, action.Key))))
			if got := model.presentedClick.take(); !bytes.Equal(got.packet, protocol.EncodeGUITasksDrawerAction(rows[0].ID, action.Key, 51, true)) {
				t.Fatalf("%d columns: action %q sent %x", width, action.Label, got.packet)
			}
		}
	}
}

func TestFocusedTasksDrawerDimsSourceButKeepsCursorAndSelectedInk(t *testing.T) {
	model := tasksDrawerModel(t, 0)
	model.putWindow(protocol.WindowContent{
		ID: 7, Rows: []protocol.WindowRow{{Text: "editor stays visible"}}, CursorVisible: true, CursorCol: 4,
		GeometrySet: true, Geometry: protocol.PaneGeometry{
			ContentRect: protocol.Rect{Width: 100, Height: 1}, TextRect: protocol.Rect{Width: 100, Height: 1},
		},
	})
	model.viewport.SetContent(model.content())
	source := model.View()
	drawer := model.chrome[generated.OPGuiTasksDrawer]
	drawer.TasksDrawer.Focused = 1
	model.chrome[generated.OPGuiTasksDrawer] = drawer
	focused := model.View()
	drawer.TasksDrawer.Focused = 0
	model.chrome[generated.OPGuiTasksDrawer] = drawer
	restored := model.View()
	before := lipgloss.NewCanvas(100, 24).Compose(lipgloss.NewLayer(source.Content))
	after := lipgloss.NewCanvas(100, 24).Compose(lipgloss.NewLayer(focused.Content))
	back := lipgloss.NewCanvas(100, 24).Compose(lipgloss.NewLayer(restored.Content))
	a, b, c := before.CellAt(0, 0), after.CellAt(0, 0), back.CellAt(0, 0)
	if a.Content != "e" || b.Content != a.Content || c.Content != a.Content || b.Style.Equal(&a.Style) || !c.Style.Equal(&a.Style) {
		t.Fatalf("source cells did not dim and restore: %+v / %+v / %+v", a, b, c)
	}
	if source.Cursor == nil || focused.Cursor == nil || *source.Cursor != *focused.Cursor {
		t.Fatalf("focused Tasks changed the source cursor: %+v / %+v", source.Cursor, focused.Cursor)
	}
	x, y := actMenuCell(t, focused, "Needs you · wants to change a file")
	titleX, _ := actMenuCell(t, focused, "Add tests for the classifier")
	if after.CellAt(x, y).Style.Fg != after.CellAt(titleX, y).Style.Fg ||
		before.CellAt(x, y).Style.Fg != before.CellAt(titleX, y).Style.Fg {
		t.Fatal("selected state words must have the same readable ink as the goal, even when unfocused")
	}
	if after.CellAt(x, y).Style.Bg == before.CellAt(x, y).Style.Bg {
		t.Fatal("the selected fill must distinguish focused and unfocused Tasks")
	}
}
