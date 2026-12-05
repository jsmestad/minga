package ui

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func switcherFixture() protocol.Picker {
	return protocol.Picker{
		Visible: true, Presentation: protocol.PickerSwitcher, Generation: 41, Title: "Find file", Query: "settings", Filtered: 4, Total: 124,
		Items: []protocol.PickerItem{
			{ActivationID: 17, Group: "Pinned", Label: "settings.txt", Description: "apps/api/config", Annotation: "SPC 1", MatchPositions: []uint16{0, 1, 2}},
			{ActivationID: 21, Group: "Changed", Label: "settings.txt", Description: "apps/web/config", Annotation: "unsaved"},
			{ActivationID: 32, Group: "Changed", Subgroup: "Minga · Fix tests · Working", Label: "setting_test.exs", Description: "test/config", Annotation: "2 changes"},
			{ActivationID: 98, Group: "Recent", Label: "settings.ex", Description: "lib/config", Annotation: "2 min"},
		},
		Hints: []generated.KeyHint{{Keys: "↩", Word: "open"}, {Keys: "⌃V", Word: "split"}, {Keys: "⌃T", Word: "pin"}, {Keys: "⌃J ⌃K", Word: "move"}, {Keys: "esc", Word: "close"}},
	}
}

func TestSwitcherBottomLayoutAndPointerRows(t *testing.T) {
	for _, size := range []struct{ w, h uint16 }{{120, 40}, {80, 24}} {
		t.Run(fmt.Sprintf("%dx%d", size.w, size.h), func(t *testing.T) {
			out := make(chan []byte, 16)
			window := protocol.Command{Kind: protocol.CommandWindowContent, Window: protocol.WindowContent{ID: 7, Rows: []protocol.WindowRow{{Text: "editor stays visible"}}}}
			model := applyTo(t, New(size.w, size.h, out), frame(window)...)
			before := model.View()
			picker := switcherFixture()
			model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
			// Even a delayed preview from another picker must not consume switcher rows.
			model.chrome[generated.OPGuiPickerPreview] = protocol.ChromePayload{Preview: protocol.PickerPreview{Visible: true, Lines: []protocol.PreviewLine{{Segments: []protocol.PreviewSegment{{Text: "old code preview"}}}}}}
			model = settle(model)
			fits := pickerFitPackets(drainOutboundPackets(out))
			view := model.View()
			plain := ansi.Strip(view.Content)
			lines := strings.Split(plain, "\n")
			box := model.zones.picker.box
			if len(lines) != int(size.h) || box.Y+box.Height != model.layout.footer.Y || box.Y <= 0 {
				t.Fatalf("switcher must end above the modeline in a bounded terminal: box=%+v footer=%+v\n%s", box, model.layout.footer, plain)
			}
			for y, line := range lines {
				width := ansi.StringWidth(line)
				if width > int(size.w) || (y >= box.Y && y < box.Y+box.Height && width < box.X+box.Width) {
					t.Fatalf("frame line %d is clipped or exceeds %d cells: %q", y, size.w, line)
				}
			}
			for _, part := range []string{"Find file", "4 of 124", "› settings", "Pinned", "Changed", "Recent", "apps/api/config", "apps/web/config", "SPC 1", "unsaved", "2 changes", "2 min", "↩ open", "⌃V split", "⌃T pin", "⌃J ⌃K move", "esc close"} {
				if !strings.Contains(plain, part) {
					t.Fatalf("switcher missing %q:\n%s", part, plain)
				}
			}
			if strings.Contains(plain, "old code preview") || strings.Index(plain, "Pinned") > strings.Index(plain, "Changed") || strings.Index(plain, "Changed") > strings.Index(plain, "Recent") {
				t.Fatalf("switcher preview or section order incorrect:\n%s", plain)
			}
			if len(fits) != 1 || fits[0].Rows != 4 || fits[0].Generation != picker.Generation {
				t.Fatalf("fit must count only the four painted items, not section headers: %+v", fits)
			}
			screen := func(content string) uv.ScreenBuffer {
				buffer := uv.NewScreenBuffer(int(size.w), int(size.h))
				buffer.Method = ansi.GraphemeWidth
				uv.NewStyledString(content).Draw(buffer, buffer.Bounds())
				return buffer
			}
			old, canvas := screen(before.Content), screen(view.Content)
			previous, dimmed := old.CellAt(0, 0), canvas.CellAt(0, 0)
			if previous.Content != "e" || dimmed.Content != previous.Content || dimmed.Style.Equal(&previous.Style) {
				t.Fatalf("source backdrop must preserve text but dim its style: before=%+v after=%+v", previous, dimmed)
			}
			previous, dimmed = old.CellAt(0, model.layout.footer.Y), canvas.CellAt(0, model.layout.footer.Y)
			if dimmed.Content != previous.Content || !dimmed.Style.Equal(&previous.Style) {
				t.Fatal("switcher must not dim or cover the modeline")
			}
			parts := storyboardSwitcherParts(model, newCellGrid(canvas, int(size.w), int(size.h)))
			seen := map[string]int{}
			for _, part := range parts {
				if part.Missing {
					t.Fatalf("missing painted anatomy: %+v", part)
				}
				seen[part.Part]++
			}
			if seen["drawer.title"] != 1 || seen["drawer.hint"] != 5 || seen["listRow.title"] != 4 || seen["prompt.query"] != 1 {
				t.Fatalf("switcher anatomy not found in the displayed cells: %+v", parts)
			}
			for _, click := range []struct {
				label string
				want  []byte
			}{
				{"apps/web/config", pickerActivationPacket(41, 21)},
				{"apps/api/config", pickerActivationPacket(41, 17)},
				{"Changed", nil},
				{"Minga · Fix tests", nil},
				{"Find file", nil},
			} {
				x, y := actMenuCell(t, view, click.label)
				updated, _ := model.Update(tea.MouseClickMsg(tea.Mouse{X: x, Y: y, Button: tea.MouseLeft}))
				model = updated.(Model)
				packets := drainOutboundPackets(out)
				if click.want == nil && len(packets) == 0 {
					continue
				}
				if len(packets) != 1 || !bytes.Equal(packets[0], click.want) {
					t.Fatalf("click %q got %x, want %x", click.label, packets, click.want)
				}
			}
			x, y := actMenuCell(t, view, "apps/web/config")
			picker.Generation++
			model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
			markPickerFitReported(&model)
			model.Update(tea.MouseClickMsg(tea.Mouse{X: x, Y: y, Button: tea.MouseLeft}))
			if packets := drainOutboundPackets(out); len(packets) != 0 {
				t.Fatalf("obsolete switcher row activated a replacement: %x", packets)
			}
		})
	}
}

func TestSwitcherPagesByThePaintedItemsAtBothTerminalSizes(t *testing.T) {
	for _, size := range []struct{ w, h uint16 }{{120, 40}, {80, 24}} {
		t.Run(fmt.Sprintf("%dx%d", size.w, size.h), func(t *testing.T) {
			model, out := fitPicker(t, size.w, size.h, 65, 9)
			payload := pickerChrome(65, 45)
			payload.Picker.Presentation = protocol.PickerSwitcher
			for index := range payload.Picker.Items {
				payload.Picker.Items[index].Group = fmt.Sprintf("Section %d", index/5)
			}
			model.chrome[generated.OPGuiPicker] = payload
			model = settle(model)
			fits := pickerFitPackets(drainOutboundPackets(out))
			drawn := drawnPickerItems(model)
			if len(fits) != 1 || drawn == 0 || drawn >= len(payload.Picker.Items) || int(fits[0].Rows) != drawn {
				t.Fatalf("page fit %+v does not match %d painted results in the scrolled list", fits, drawn)
			}
			if target := payload.Picker.Items[45].Label; !strings.Contains(ansi.Strip(model.View().Content), target) {
				t.Fatalf("scrolled switcher did not reveal selected item %q", target)
			}
		})
	}
}

func TestSwitcherKeyboardNavigationAndPinUseExistingOffers(t *testing.T) {
	model, out := fitPicker(t, 80, 24, 4, 41)
	picker := switcherFixture()
	picker.SelectedID = picker.Items[0].ActivationID
	picker.EnterSelects = true
	picker.Keys = append(defaultPickerMovementKeys(),
		generated.PickerKey{Codepoint: 't', Modifiers: protocol.ModCtrl},
		generated.PickerKey{Codepoint: 'v', Modifiers: protocol.ModCtrl},
	)
	model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
	model = settle(model)
	drainOutboundPackets(out)
	updated, _ := model.Update(ctrlKey('j'))
	model = updated.(Model)
	if got := model.effectivePickerIndex(picker); got != 1 {
		t.Fatalf("the live movement key must highlight the web directory, got index %d", got)
	}
	drainOutboundPackets(out)
	model.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyEnter}))
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], pickerActivationPacket(41, 21)) {
		t.Fatalf("Return must activate the displayed web file, got %x", packets)
	}
	// Pin and split are BEAM-owned actions, not frontend selection guesses.
	for _, key := range []rune{'t', 'v'} {
		updated, _ = model.Update(ctrlKey(key))
		model = updated.(Model)
		packet := firstPacket(drainOutboundPackets(out))
		if codepoint, modifiers, ok := protocol.KeyPressIdentity(packet); !ok || codepoint != uint32(key) || modifiers != protocol.ModCtrl {
			t.Fatalf("⌃%c did not reach the BEAM as a key action: %x", key, packet)
		}
	}
}

func TestSwitcherCoversDrawerWithoutResettingItsDiff(t *testing.T) {
	model := tasksDrawerModel(t, 1)
	drawer := model.chrome[generated.OPGuiTasksDrawer]
	drawer.TasksDrawer.View = tasksDrawerViewDiff
	drawer.TasksDrawer.ViewTitle = "Task diff"
	drawer.TasksDrawer.ViewOffset = 1
	drawer.TasksDrawer.ViewLines = []generated.TasksDrawerLine{{Text: "first omitted line"}, {Text: "retained diff line"}}
	model.chrome[generated.OPGuiTasksDrawer] = drawer
	before := ansi.Strip(model.View().Content)
	if !strings.Contains(before, "retained diff line") || strings.Contains(before, "first omitted line") {
		t.Fatalf("bad drawer fixture:\n%s", before)
	}
	model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: switcherFixture()}
	// A covered drawer is absent from the committed model/placement. The BEAM,
	// not the renderer, owns its retained diff and restores its visible model.
	hidden := drawer
	hidden.TasksDrawer.Visible = 0
	model.chrome[generated.OPGuiTasksDrawer] = hidden
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	covered := ansi.Strip(model.View().Content)
	if strings.Contains(covered, "retained diff line") || strings.Contains(covered, "Task diff") || !strings.Contains(covered, "Find file") {
		t.Fatalf("covered drawer must disappear:\n%s", covered)
	}
	delete(model.chrome, generated.OPGuiPicker)
	model.chrome[generated.OPGuiTasksDrawer] = drawer
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	if restored := ansi.Strip(model.View().Content); restored != before {
		t.Fatalf("closing the switcher should restore the exact previous drawer:\n%s\n!=\n%s", restored, before)
	}
}

func TestSwitcherEmptyResultsKeepActionsAboveModeline(t *testing.T) {
	model := New(80, 24, nil)
	picker := switcherFixture()
	picker.Query = "nonexistent"
	picker.Filtered = 0
	picker.Empty = &generated.EmptyList{Title: "No matching files", Why: "Create a file or search the project"}
	picker.Items = []protocol.PickerItem{{Label: "Create the file", Annotation: "↩", ActivationID: 7}, {Label: "Search the project for it", ActivationID: 8}}
	model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
	view := ansi.Strip(model.View().Content)
	for _, want := range []string{"No matching files", "Create a file or search the project", "Create the file", "Search the project for it", "0 of 124"} {
		if !strings.Contains(view, want) {
			t.Fatalf("empty switcher missing %q:\n%s", want, view)
		}
	}
	if fit, ok := model.pickerFit(); !ok || fit.Rows != 2 {
		t.Fatalf("the two next steps must fit, got %+v", fit)
	}
}

func TestSwitcherShowsTheWholeNoProjectRemedy(t *testing.T) {
	for _, size := range []struct{ w, h uint16 }{{120, 40}, {80, 24}} {
		t.Run(fmt.Sprintf("%dx%d", size.w, size.h), func(t *testing.T) {
			model := New(size.w, size.h, nil)
			message := "No directory workspace active. Open a folder or switch project."
			picker := protocol.Picker{Visible: true, Presentation: protocol.PickerSwitcher, Generation: 8, Title: "Find file", LoadStatus: 2, LoadError: message}
			model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
			view := ansi.Strip(model.View().Content)
			if !strings.Contains(view, message) {
				t.Fatalf("no-project message was clipped:\n%s", view)
			}
			if fit, ok := model.pickerFit(); !ok || fit.Rows != 0 {
				t.Fatalf("a remedy message must not count as an activatable row: %+v", fit)
			}
		})
	}
}

func TestSwitcherReportsNoRowsWhenTheDrawerCannotDraw(t *testing.T) {
	model := New(2, 24, nil)
	picker := switcherFixture()
	model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
	model.View()
	if fit, ok := model.pickerFit(); !ok || fit.Rows != 0 || model.zones.picker.box.Width != 0 {
		t.Fatalf("an undrawable switcher must report no rows, got %+v", fit)
	}
}

func TestSwitcherPresentationDoesNotDependOnTitle(t *testing.T) {
	model := New(120, 40, nil)
	picker := switcherFixture()
	picker.Presentation = protocol.PickerPopup
	model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
	model.chrome[generated.OPGuiPickerPreview] = protocol.ChromePayload{Preview: protocol.PickerPreview{Visible: true, Lines: []protocol.PreviewLine{{Segments: []protocol.PreviewSegment{{Text: "ordinary code preview"}}}}}}
	view := model.View()
	if !strings.Contains(ansi.Strip(view.Content), "ordinary code preview") || model.zones.picker.box.Y+model.zones.picker.box.Height >= model.layout.footer.Y {
		t.Fatal("ordinary Find file picker must still be centered with its preview")
	}
}
