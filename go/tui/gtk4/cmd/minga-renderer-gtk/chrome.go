package main

import (
	"fmt"
	"reflect"
	"strings"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const (
	chromeInset      = 8
	chromeGap        = 6
	modelineHeight   = 28
	minibufferHeight = 34
	listingRowHeight = 28
	pickerTopHeight  = 52
)

type focusable interface {
	gtk.Widgetter
	GrabFocus() bool
}

type chromeView struct {
	widgets                            []gtk.Widgetter
	pickerQuery                        *gtk.Label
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
	return height
}
func (f *frontend) publishChrome() {
	ui := &f.chromeView
	if ui.lastWidth == f.width && ui.lastHeight == f.height && reflect.DeepEqual(ui.previous, f.scene.chrome) {
		return
	}
	ui.lastWidth, ui.lastHeight = f.width, f.height
	ui.previous = f.scene.chrome
	for _, widget := range ui.widgets {
		f.overlays.Remove(widget)
	}
	ui.widgets = ui.widgets[:0]
	ui.preedit = nil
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
	if which := f.scene.chrome[generated.OPGuiWhichKey].Which; which.Visible {
		f.showWhichKey(which)
	}
	if picker := f.scene.chrome[generated.OPGuiPicker].Picker; picker.Visible {
		f.showPicker(picker)
	} else {
		ui.fit = protocol.PickerFit{}
		ui.pickerQuery = nil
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
.minga-popover .muted { opacity: 0.72; }`, bg, fg, popBG, popFG))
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
	if f.chromeView.preedit == nil {
		f.chromeView.preedit = label(f.input.preedit)
		bar.Append(f.chromeView.preedit)
	}
	if mini.Context != "" {
		bar.Append(label(mini.Context))
	}
	y := max(0, f.height-f.nativeFooterHeight())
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

func (f *frontend) showPicker(picker protocol.Picker) {
	ui := &f.chromeView
	width := min(680, f.width)
	rows := max(1, min(14, (f.height-f.nativeFooterHeight()-pickerTopHeight)/(2*listingRowHeight)))
	fit := protocol.PickerFit{Generation: picker.Generation, Rows: uint16(rows)}
	if fit != ui.fit && f.send(protocol.EncodeGUIPickerFit(fit)) {
		ui.fit = fit
	}
	panel := gtk.NewBox(gtk.OrientationVertical, 0)
	panel.AddCSSClass("minga-popover")
	heading := label(picker.Title)
	heading.AddCSSClass("heading")
	heading.SetMarginStart(chromeInset)
	panel.Append(heading)
	// Query and IM preedit are presentation only; the key controller routes edits to the BEAM.
	query := label(picker.ModePrefix + picker.Query)
	query.SetFocusable(true)
	query.SetMarginStart(chromeInset)
	panel.Append(query)
	ui.pickerQuery = query
	if ui.preedit == nil {
		ui.preedit = label(f.input.preedit)
		panel.Append(ui.preedit)
	}
	selectedID := picker.SelectedID
	if side := f.scene.chrome[generated.OPGuiPickerSelection].PickerSelection; side.Generation == picker.Generation && side.SelectedID != 0 {
		selectedID = side.SelectedID
	}
	lastGroup, lastSubgroup := "", ""
	shown := 0
	for _, item := range picker.Items {
		if shown >= rows {
			break
		}
		if item.Group != "" && item.Group != lastGroup {
			group := label(item.Group)
			group.AddCSSClass("heading")
			panel.Append(group)
		}
		if item.Subgroup != "" && item.Subgroup != lastSubgroup {
			group := label(item.Subgroup)
			group.AddCSSClass("muted")
			panel.Append(group)
		}
		lastGroup, lastSubgroup = item.Group, item.Subgroup
		button := actionButton(controlText(item.Label, item.Description, item.Status), item.Annotation, func() {
			now := f.scene.chrome[generated.OPGuiPicker].Picker
			if now.Visible && picker.Generation == now.Generation && picker.ListRevision == now.ListRevision {
				f.send(protocol.EncodeGUISemanticItemActivate(2, 1, picker.Generation, pickerID(item.ActivationID)))
			}
		})
		button.SetSizeRequest(-1, listingRowHeight)
		if item.ActivationID == selectedID {
			button.AddCSSClass("selected")
		}
		panel.Append(button)
		shown++
	}
	if shown == 0 && picker.LoadError != "" {
		panel.Append(label(picker.LoadError))
	}
	if picker.Empty != nil {
		panel.Append(label(controlText(picker.Empty.Title, picker.Empty.Why)))
	}
	height := pickerTopHeight + shown*listingRowHeight
	y := max(0, f.height-f.nativeFooterHeight()-height)
	if placed, ok := f.placement(14); ok {
		y = int(placed.Row) * f.rowHeight
	}
	f.place(panel, (f.width-width)/2, y, width, height)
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
