package main

import (
	"fmt"
	"reflect"
	"strings"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	chromeInset          = 8
	chromeGap            = 6
	modelineHeight       = 28
	minibufferHeight     = 34
	listingRowHeight     = 28
	maxPickerRows        = 14
	pickerSurfaceID      = 14
	pickerFocusSurface   = 8
	pickerQueryResponder = 1
)

type focusable interface {
	gtk.Widgetter
	GrabFocus() bool
}

type chromeView struct {
	widgets                            []gtk.Widgetter
	pickerPanel, pickerRows            *gtk.Box
	pickerHeading, pickerQuery         *gtk.Label
	pickerDetail                       *gtk.Label
	outputFocus                        *gtk.Label
	lastOutput                         uint64
	preedit                            *gtk.Label
	fit                                protocol.PickerFit
	previous                           map[byte]protocol.ChromePayload
	lastWidth, lastHeight              int
	css                                *gtk.CSSProvider
	modelBG, modelFG, popupBG, popupFG uint32
}

func (f *frontend) nativeFooterHeight() int {
	height := modelineHeight
	if f.scene.chrome[generated.OPGuiMinibuffer].Mini.Visible {
		height += minibufferHeight
	}
	return height + f.outputHeight()
}
func (f *frontend) publishChrome() {
	ui := &f.chromeView
	if ui.lastWidth == f.width && ui.lastHeight == f.height && ui.lastOutput == f.scene.outputVersion && reflect.DeepEqual(ui.previous, f.scene.chrome) {
		return
	}
	ui.lastWidth, ui.lastHeight = f.width, f.height
	ui.lastOutput = f.scene.outputVersion
	ui.previous = f.scene.chrome
	for _, widget := range ui.widgets {
		f.overlays.Remove(widget)
	}
	ui.widgets = ui.widgets[:0]
	ui.preedit = nil
	ui.outputFocus = nil
	f.applyChromeTheme()
	if home := f.scene.chrome[generated.OPGuiEmptyState].EmptyState; home.Visible {
		f.showHome(home)
	}
	if status, ok := f.scene.chrome[generated.OPGuiStatusBar]; ok {
		f.showModeline(status.Status)
	}
	if mini := f.scene.chrome[generated.OPGuiMinibuffer].Mini; mini.Visible {
		f.showMinibuffer(mini)
	}
	f.showOutput()
	if which := f.scene.chrome[generated.OPGuiWhichKey].Which; which.Visible {
		f.showWhichKey(which)
	}
	if picker := f.scene.chrome[generated.OPGuiPicker].Picker; picker.Visible {
		f.showPicker(picker)
	} else {
		if ui.pickerPanel != nil {
			f.overlays.Remove(ui.pickerPanel)
			ui.pickerPanel, ui.pickerRows = nil, nil
			ui.pickerHeading, ui.pickerQuery, ui.pickerDetail = nil, nil, nil
		}
		ui.fit = protocol.PickerFit{}
	}
}

func (f *frontend) applyChromeTheme() {
	ui := &f.chromeView
	bg, fg := f.fixtureColor(themeModelineBG, 0x242424), f.fixtureColor(themeModelineFG, 0xe5e5e5)
	popBG, popFG := f.fixtureColor(themePopupBG, bg), f.fixtureColor(themePopupFG, fg)
	if ui.css == nil {
		ui.css = gtk.NewCSSProvider()
		gtk.StyleContextAddProviderForDisplay(f.window.Widget.Display(), ui.css, 600)
	} else if ui.modelBG == bg && ui.modelFG == fg && ui.popupBG == popBG && ui.popupFG == popFG {
		return
	}
	ui.modelBG, ui.modelFG, ui.popupBG, ui.popupFG = bg, fg, popBG, popFG
	ui.css.LoadFromData(fmt.Sprintf(`.minga-modeline { background-color: #%06x; color: #%06x; }
.minga-popover { background-color: #%06x; color: #%06x; }
.minga-modeline button, .minga-popover button { background: none; border: none; box-shadow: none; color: inherit; min-height: 0; min-width: 0; padding: 0 6px; }
.minga-popover .selected { background-color: alpha(currentColor, 0.16); }
.minga-popover .heading { font-weight: bold; }
.minga-popover .muted { opacity: 0.72; }
.minga-output button { min-height: 0; padding-top: 2px; padding-bottom: 2px; }
.minga-output-list row { padding: 0; }`, bg, fg, popBG, popFG))
}

type sizedWidget interface {
	gtk.Widgetter
	SetSizeRequest(width, height int)
	SetOverflow(gtk.Overflow)
}

func (f *frontend) place(widget sizedWidget, x, y, width, height int) {
	widget.SetSizeRequest(max(width, 1), max(height, 1))
	widget.SetOverflow(gtk.OverflowHidden)
	f.overlays.Put(widget, float64(x), float64(y))
	f.chromeView.widgets = append(f.chromeView.widgets, widget)
}

func label(text string) *gtk.Label {
	l := gtk.NewLabel(text)
	l.SetXAlign(0)
	l.SetSingleLineMode(true)
	l.SetEllipsize(pango.EllipsizeEnd)
	return l
}

func actionButton(text, hint string, action func()) *gtk.Button {
	button := gtk.NewButtonWithLabel(text)
	button.SetFocusOnClick(false)
	if hint != "" {
		button.SetTooltipText(hint)
	}
	button.ConnectClicked(action)
	return button
}

func controlText(parts ...string) string {
	var text strings.Builder
	for _, part := range parts {
		if part == "" {
			continue
		}
		if text.Len() != 0 {
			text.WriteString(" · ")
		}
		text.WriteString(part)
	}
	return text.String()
}

func inset(box *gtk.Box) {
	box.SetMarginStart(chromeInset)
	box.SetMarginEnd(chromeInset)
}

func (f *frontend) showModeline(status protocol.StatusBar) {
	bar := gtk.NewBox(gtk.OrientationHorizontal, 0)
	bar.AddCSSClass("minga-modeline")
	left := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	left.SetHExpand(true)
	inset(left)
	right := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	inset(right)
	appendSegments := func(box *gtk.Box, segments []protocol.StatusSegment) {
		for _, segment := range segments {
			if segment.Text == "" {
				continue
			}
			if segment.Command != "" {
				button := actionButton(segment.Text, controlText(segment.Label, segment.Key), func() {
					if segment.Name != "" && modelineContains(f.scene.chrome[generated.OPGuiStatusBar].Status, segment) {
						f.send(protocol.EncodeGUIExecuteCommand(segment.Command))
					}
				})
				box.Append(button)
			} else {
				text := label(segment.Text)
				text.SetMarkup(fmt.Sprintf("<span foreground=\"#%06x\">%s</span>", segment.FG, markup(segment.Text)))
				box.Append(text)
			}
		}
	}
	appendSegments(left, status.Left)
	appendSegments(right, status.Right)
	if status.Message != "" {
		left.Append(label(status.Message))
	}
	for _, next := range status.MessageActions {
		left.Append(actionButton(next.Label, next.Key, func() { f.send(protocol.EncodeGUIExecuteCommand(next.ID)) }))
	}
	bar.Append(left)
	bar.Append(right)
	f.place(bar, 0, max(0, f.height-modelineHeight), f.width, modelineHeight)
}

func modelineContains(status protocol.StatusBar, segment protocol.StatusSegment) bool {
	for _, list := range [][]protocol.StatusSegment{status.Left, status.Right} {
		for _, current := range list {
			if current == segment {
				return true
			}
		}
	}
	return false
}

func (f *frontend) showMinibuffer(mini protocol.Minibuffer) {
	bar := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	bar.AddCSSClass("minga-popover")
	text := label(mini.Prompt + mini.Input)
	if mini.CursorPos != 0xffff {
		runes := []rune(mini.Input)
		cursor := min(int(mini.CursorPos), len(runes))
		text.SetMarkup(markup(mini.Prompt+string(runes[:cursor])) + "<u>│</u>" + markup(string(runes[cursor:])))
	}
	text.SetHExpand(true)
	text.SetMarginStart(chromeInset)
	bar.Append(text)
	if f.owner().Responder != pickerQueryResponder {
		f.chromeView.preedit = label(f.input.preedit)
		bar.Append(f.chromeView.preedit)
	}
	if mini.Context != "" {
		bar.Append(label(mini.Context))
	}
	y := max(0, f.height-modelineHeight-minibufferHeight)
	f.place(bar, 0, y, f.width, minibufferHeight)
	if len(mini.Items) == 0 {
		return
	}
	if mini.Mode >= 5 && mini.CursorPos == 0xffff {
		for _, item := range mini.Items {
			bar.Append(actionButton(item.Label, item.Annotation, func() { f.activateMiniItem(mini.Generation, item.ID) }))
		}
		return
	}
	list := gtk.NewBox(gtk.OrientationVertical, 0)
	list.AddCSSClass("minga-popover")
	fit := min(len(mini.Items), max(1, y/(3*listingRowHeight)))
	for index, item := range mini.Items[:fit] {
		button := actionButton(controlText(item.Label, item.Description), item.Annotation, func() { f.activateMiniItem(mini.Generation, item.ID) })
		button.SetSizeRequest(-1, listingRowHeight)
		if index == int(mini.SelectedIndex) {
			button.AddCSSClass("selected")
		}
		list.Append(button)
	}
	f.place(list, 0, max(0, y-fit*listingRowHeight), min(520, f.width), fit*listingRowHeight)
}

func (f *frontend) activateMiniItem(generation uint32, id string) {
	current := f.scene.chrome[generated.OPGuiMinibuffer].Mini
	if current.Visible && current.Generation == generation {
		f.send(protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte(id)))
	}
}

func (f *frontend) showWhichKey(which protocol.WhichKey) {
	body := gtk.NewBox(gtk.OrientationVertical, 0)
	body.AddCSSClass("minga-popover")
	crumbs := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	crumbs.Append(label("Keys"))
	for _, crumb := range which.Breadcrumb {
		crumbs.Append(actionButton(controlText(crumb.Key, crumb.Label), "Back to "+crumb.Label, func() {
			if f.scene.chrome[generated.OPGuiWhichKey].Which.Path == which.Path {
				f.send(protocol.EncodeGUIWhichKeyBack(crumb.Path))
			}
		}))
	}
	if which.Count != "" {
		crumbs.Append(label(which.Count))
	}
	body.Append(crumbs)
	columns := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	body.Append(columns)
	maxRows := max(1, min((f.height-f.nativeFooterHeight())/(3*listingRowHeight), 8))
	columnsFitting := max(1, min(f.width/225, 4))
	var column *gtk.Box
	for index, entry := range which.Entries[:min(len(which.Entries), maxRows*columnsFitting)] {
		if index%maxRows == 0 {
			column = gtk.NewBox(gtk.OrientationVertical, 0)
			column.SetHExpand(true)
			columns.Append(column)
		}
		button := actionButton(controlText(entry.Key, entry.Label, entry.Count), entry.Section, func() {
			now := f.scene.chrome[generated.OPGuiWhichKey].Which
			if now.Visible && now.Path == which.Path {
				f.send(protocol.EncodeGUIWhichKeyPress(which.Path, entry.Codepoint, entry.Modifiers))
			}
		})
		button.SetSizeRequest(-1, listingRowHeight)
		column.Append(button)
	}
	height := min(len(which.Entries), maxRows)*listingRowHeight + listingRowHeight
	f.place(body, 0, max(0, f.height-f.nativeFooterHeight()-height), f.width, height)
}

// Fold narrow updates into the current full payload in wire order. A later full
// payload installs its own Selected index, even for the same activation generation.
func applyPickerSelection(chrome map[byte]protocol.ChromePayload, selection protocol.PickerSelection) {
	payload := chrome[generated.OPGuiPicker]
	picker := &payload.Picker
	if !picker.Visible || picker.Generation != selection.Generation || selection.SelectedID == 0 {
		return
	}
	for index, item := range picker.Items {
		if item.ActivationID == selection.SelectedID {
			picker.Selected = uint16(index)
			chrome[generated.OPGuiPicker] = payload
			return
		}
	}
}

func (f *frontend) mountPicker() {
	ui := &f.chromeView
	ui.pickerPanel = gtk.NewBox(gtk.OrientationVertical, 0)
	ui.pickerPanel.AddCSSClass("minga-popover")
	ui.pickerPanel.SetOverflow(gtk.OverflowHidden)
	ui.pickerHeading, ui.pickerQuery, ui.pickerDetail = label(""), label(""), label("")
	ui.pickerHeading.AddCSSClass("heading")
	// Query and IM preedit are presentation only. Edits go to the BEAM.
	ui.pickerQuery.SetFocusable(true)
	for _, line := range []*gtk.Label{ui.pickerHeading, ui.pickerQuery, ui.pickerDetail} {
		line.SetMarginStart(chromeInset)
		ui.pickerPanel.Append(line)
	}
	ui.pickerRows = gtk.NewBox(gtk.OrientationVertical, 0)
	ui.pickerPanel.Append(ui.pickerRows)
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollVertical | gtk.EventControllerScrollDiscrete)
	wheel.ConnectScroll(func(_, dy float64) bool {
		f.scrollPicker(int(dy))
		return true
	})
	ui.pickerPanel.AddController(wheel)
	f.overlays.Put(ui.pickerPanel, 0, 0)
}

func (f *frontend) scrollPicker(steps int) {
	owner := f.owner()
	picker := f.scene.chrome[generated.OPGuiPicker].Picker
	rect, placed := f.placement(pickerSurfaceID)
	if !placed || !picker.Visible || owner.Surface != pickerFocusSurface || owner.Generation != picker.Generation {
		return
	}
	// Both the wire picker rectangle and its backdrop route wheel presses to the picker.
	button := byte(0x41)
	if steps < 0 {
		button, steps = 0x40, -steps
	}
	for range steps {
		if !f.send(protocol.EncodeMouseEvent(int16(rect.Row), int16(rect.Col), button, 0, protocol.MousePress, 1)) {
			break
		}
	}
}

func (f *frontend) updatePickerQuery() {
	if query := f.chromeView.pickerQuery; query != nil {
		picker := f.scene.chrome[generated.OPGuiPicker].Picker
		text := picker.ModePrefix + picker.Query
		if owner := f.owner(); owner.Responder == pickerQueryResponder && f.input.owner == owner {
			text += f.input.preedit
		}
		query.SetLabel(text)
	}
}

func (f *frontend) showPicker(picker protocol.Picker) {
	ui := &f.chromeView
	if ui.pickerPanel == nil {
		f.mountPicker()
	} else {
		// Keep the focused query and its parent mounted, but put the picker above rebuilt chrome.
		ui.pickerPanel.InsertBefore(f.overlays, nil)
	}
	ui.pickerHeading.SetLabel(picker.Title)
	ui.pickerHeading.SetVisible(true)
	f.updatePickerQuery()
	detail := picker.LoadError
	if picker.Empty != nil {
		detail = controlText(picker.Empty.Title, picker.Empty.Why)
	}
	ui.pickerDetail.SetLabel(detail)
	ui.pickerDetail.SetVisible(detail != "")
	_, headingHeight, _, _ := ui.pickerHeading.Measure(gtk.OrientationVertical, -1)
	_, queryHeight, _, _ := ui.pickerQuery.Measure(gtk.OrientationVertical, -1)
	_, detailHeight, _, _ := ui.pickerDetail.Measure(gtk.OrientationVertical, -1)
	rowHeight := max(listingRowHeight, headingHeight, queryHeight, detailHeight)
	topHeight := headingHeight + queryHeight + detailHeight
	bottom := max(0, f.height-f.nativeFooterHeight())
	// On short windows make room for a result before optional header lines.
	if len(picker.Items) != 0 && bottom < topHeight+rowHeight {
		ui.pickerDetail.SetVisible(false)
		topHeight -= detailHeight
		if bottom < topHeight+rowHeight {
			ui.pickerHeading.SetVisible(false)
			topHeight -= headingHeight
		}
	}
	budget := min(maxPickerRows, max(0, bottom-topHeight)/rowHeight)
	selected := min(int(picker.Selected), len(picker.Items)-1)
	start, end, rows, headers := pickerWindow(picker.Items, selected, budget)
	generation, revision := picker.Generation, picker.ListRevision
	for child := ui.pickerRows.FirstChild(); child != nil; child = ui.pickerRows.FirstChild() {
		ui.pickerRows.Remove(child)
	}
	for index := start; index < end; index++ {
		item := picker.Items[index]
		id := item.ActivationID
		if headers {
			group, subgroup := pickerHeaders(picker.Items, index, start)
			appendPickerHeader(ui.pickerRows, group, "heading", rowHeight, chromeInset)
			appendPickerHeader(ui.pickerRows, subgroup, "muted", rowHeight, chromeInset*2)
		}
		button := gtk.NewButton()
		button.SetChild(label(controlText(item.Label, item.Description, item.Status)))
		button.SetFocusOnClick(false)
		button.SetTooltipText(item.Annotation)
		button.ConnectClicked(func() {
			now := f.scene.chrome[generated.OPGuiPicker].Picker
			if now.Visible && now.Generation == generation && now.ListRevision == revision {
				f.send(protocol.EncodeGUISemanticItemActivate(2, 1, generation, pickerID(id)))
			}
		})
		button.SetSizeRequest(-1, rowHeight)
		if index == selected {
			button.AddCSSClass("selected")
		}
		ui.pickerRows.Append(button)
	}
	width, height := min(680, f.width), topHeight+rows*rowHeight
	y := bottom - height
	if placed, ok := f.placement(pickerSurfaceID); ok {
		y = int(placed.Row) * f.rowHeight
	}
	ui.pickerPanel.SetSizeRequest(max(width, 1), max(height, 1))
	f.overlays.Move(ui.pickerPanel, float64((f.width-width)/2), float64(pickerTop(y, bottom, height)))
	fit := protocol.PickerFit{Generation: generation, Rows: uint16(end - start)}
	if fit.Rows != 0 && fit.Generation != 0 && fit != ui.fit && f.send(protocol.EncodeGUIPickerFit(fit)) {
		ui.fit = fit
	}
}

// The wire's top is a grid-cell anchor, not an allocation for native GTK rows.
func pickerTop(anchor, bottom, height int) int {
	return min(max(anchor, 0), max(0, bottom-height))
}

func appendPickerHeader(parent *gtk.Box, text, class string, height, inset int) {
	if text == "" {
		return
	}
	line := label(text)
	line.AddCSSClass(class)
	line.SetMarginStart(inset)
	line.SetSizeRequest(-1, height)
	parent.Append(line)
}

func pickerHeaders(items []protocol.PickerItem, index, start int) (group, subgroup string) {
	item := items[index]
	if index == start || item.Group != items[index-1].Group {
		return item.Group, item.Subgroup
	}
	if item.Subgroup != items[index-1].Subgroup {
		return "", item.Subgroup
	}
	return "", ""
}

// Count presentation slots, not model indexes. Headers are display-only and
// repeat when the first visible result begins partway through a group.
func pickerWindow(items []protocol.PickerItem, selected, budget int) (start, end, rows int, headers bool) {
	if len(items) == 0 || budget == 0 {
		return 0, 0, 0, false
	}
	headerRows := func(index, start int) (n int) {
		group, subgroup := pickerHeaders(items, index, start)
		if group != "" {
			n++
		}
		if subgroup != "" {
			n++
		}
		return n
	}
	start, end = selected, selected+1
	rows = 1 + headerRows(selected, selected)
	if rows > budget {
		// The selected item is more important than its headings.
		return max(0, end-budget), end, min(end, budget), false
	}
	for start > 0 {
		// Going back one result replaces the current first result's headings.
		need := 1 + headerRows(start-1, start-1) + headerRows(start, start-1) - headerRows(start, start)
		if rows+need > budget {
			break
		}
		start--
		rows += need
	}
	for end < len(items) {
		need := 1 + headerRows(end, start)
		if rows+need > budget {
			break
		}
		end++
		rows += need
	}
	return start, end, rows, true
}

func (f *frontend) showHome(home protocol.EmptyState) {
	panel := gtk.NewBox(gtk.OrientationVertical, chromeGap)
	panel.AddCSSClass("minga-popover")
	inset(panel)
	panel.Append(label(home.Title))
	panel.Append(label(controlText(home.Path, home.Status, home.Note)))
	for _, section := range home.Sections {
		panel.Append(label(section.Title))
		if len(section.Items) == 0 && section.Empty != "" {
			panel.Append(label(section.Empty))
		}
		for _, item := range section.Items {
			panel.Append(actionButton(controlText(item.Label, item.Detail, item.Meta), controlText(item.JumpKey, item.Chord), func() {
				if f.scene.chrome[generated.OPGuiEmptyState].EmptyState.Visible {
					f.send(protocol.EncodeGUIEmptyStateActivate(item.ID))
				}
			}))
		}
	}
	f.place(panel, 0, 0, f.width-2*chromeInset, f.height-f.nativeFooterHeight())
}

func (f *frontend) placement(id uint16) (protocol.Rect, bool) {
	for _, item := range f.scene.chrome[generated.OPGuiSurfaceLayout].Placements {
		if item.SurfaceID == id {
			return item.Rect, true
		}
	}
	return protocol.Rect{}, false
}
