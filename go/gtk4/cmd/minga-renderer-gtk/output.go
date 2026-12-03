package main

import (
	"fmt"
	"sort"
	"time"

	"github.com/diamondburned/gotk4/pkg/glib/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/tui/internal/drawerfollow"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

const outputHeaderHeight = 2 * listingRowHeight

type outputTarget struct {
	offer  uint64
	stream uint32
}

type outputState struct {
	generated.GuiOutputDrawerFields
	follow                         drawerfollow.State
	anchor                         uint32
	reveal                         bool
	reportedAnchor, reportedResume uint32
}

func (d outputState) target() outputTarget { return outputTarget{d.Offer, d.StreamInstance} }

func (d outputState) prepare(update generated.GuiOutputDrawerFields, height int) (outputState, error) {
	if update.Offer == 0 {
		return outputState{}, nil
	}
	previous := d.GuiOutputDrawerFields
	same := d.target() == (outputTarget{update.Offer, update.StreamInstance})
	if !same {
		if update.ReplaceRows == 0 {
			return d, nil
		}
		d = outputState{follow: drawerfollow.New(update.ScrollSequence, update.ResumeGeneration), anchor: update.AnchorID}
	}
	last := uint32(0)
	for _, row := range update.Rows {
		if row.ID <= last || row.Level >= 4 || row.Subsystem >= 8 || row.HasSource > 1 {
			return outputState{}, fmt.Errorf("invalid output row %d", row.ID)
		}
		last = row.ID
	}
	if update.ReplaceRows == 0 {
		rows := d.Rows[d.index(update.FirstRetainedID):]
		if len(rows) > 0 && len(update.Rows) > 0 && rows[len(rows)-1].ID >= update.Rows[0].ID {
			return outputState{}, fmt.Errorf("output rows overlap the retained stream")
		}
		if len(update.Rows) == 0 {
			update.Rows = rows
		} else {
			// The displayed snapshot must remain intact if a later command rejects this frame.
			update.Rows = append(rows[:len(rows):len(rows)], update.Rows...)
		}
	}
	if d.anchor == 0 && update.Follow == 0 {
		if same && previous.Follow != 0 && len(previous.Rows) > 0 {
			d.anchor = previous.Rows[d.start(height)].ID
		} else {
			d.anchor = update.AnchorID
		}
	}
	d.GuiOutputDrawerFields = update
	decision := d.follow.Commit(update)
	if decision.Release {
		d.anchor, d.reveal = 0, false
	} else if update.Follow == 0 && same && decision.Settled && previous.SelectedID != update.SelectedID &&
		previous.ResumeGeneration == update.ResumeGeneration && previous.Query == update.Query &&
		previous.LevelMask == update.LevelMask && previous.SubsystemMask == update.SubsystemMask && d.hasRow(previous.SelectedID) {
		d.reveal = true
	}
	return d, nil
}

func (d outputState) index(id uint32) int {
	return sort.Search(len(d.Rows), func(i int) bool { return d.Rows[i].ID >= id })
}

func (d outputState) hasRow(id uint32) bool {
	index := d.index(id)
	return index < len(d.Rows) && d.Rows[index].ID == id
}

func (d outputState) start(fit int) int {
	if d.anchor != 0 {
		return min(d.index(d.anchor), max(0, len(d.Rows)-1))
	}
	return max(0, len(d.Rows)-fit)
}

func (f *frontend) outputHeight() int {
	if f.scene.output.Offer == 0 {
		return 0
	}
	available := f.height - modelineHeight - minibufferHeight
	return max(0, min(max(available*int(f.scene.output.HeightPercent)/100, outputHeaderHeight+listingRowHeight), available/2))
}

func (f *frontend) outputFit() int {
	return max(0, (f.outputHeight()-outputHeaderHeight)/listingRowHeight)
}

func (f *frontend) outputAction(target outputTarget, action protocol.OutputDrawerAction, value uint32) {
	d := &f.scene.output
	if d.target() != target || target.offer == 0 {
		return
	}
	switch action {
	case protocol.OutputScrolledAway, protocol.OutputSelect, protocol.OutputVisit:
		i := d.index(value)
		if i == len(d.Rows) || d.Rows[i].ID != value || action == protocol.OutputVisit && d.Rows[i].HasSource == 0 {
			return
		}
	}
	if action == protocol.OutputScrolledAway {
		stamp, proposal := d.follow.NextHold()
		if f.send(protocol.EncodeOutputViewport(target.offer, target.stream, action, value, stamp)) {
			d.follow, d.anchor, d.reveal = proposal, value, false
			d.reportedAnchor, d.reportedResume = value, d.ResumeGeneration
			f.scene.outputVersion++
			f.publishChrome()
		}
		return
	}
	f.send(protocol.EncodeGUIOutputDrawerAction(target.offer, target.stream, action, value, ""))
}

func (f *frontend) observeOutput(target outputTarget, anchor, resume uint32) {
	d := &f.scene.output
	if target != d.target() || d.ResumeGeneration != resume || !d.hasRow(anchor) || d.reportedAnchor == anchor && d.reportedResume == resume {
		return
	}
	if f.send(protocol.EncodeOutputViewport(target.offer, target.stream, protocol.OutputObserveViewport, anchor, resume)) {
		d.reportedAnchor, d.reportedResume = anchor, resume
	}
}

func (f *frontend) showOutput() {
	d := &f.scene.output
	fit := f.outputFit()
	if d.Offer == 0 || fit == 0 {
		return
	}
	version := f.scene.outputVersion
	start := d.start(fit)
	if d.reveal && d.hasRow(d.SelectedID) {
		selected := d.index(d.SelectedID)
		start = min(max(start, selected-fit+1), selected)
		d.anchor = d.Rows[start].ID
		d.reveal = false
	}
	end := min(start+fit, len(d.Rows))
	target := d.target()
	panel := gtk.NewBox(gtk.OrientationVertical, 0)
	panel.AddCSSClass("minga-popover")
	panel.AddCSSClass("minga-output")
	header := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	header.SetSizeRequest(-1, listingRowHeight)
	inset(header)
	title := label(d.Title)
	title.AddCSSClass("heading")
	title.SetHExpand(true)
	title.SetFocusable(true)
	f.chromeView.outputFocus = title
	header.Append(title)
	if d.anchor == 0 && d.Follow != 0 {
		header.Append(label("Following"))
		if start < end {
			row := d.Rows[start].ID
			header.Append(actionButton("Hold", "H", func() { f.outputAction(target, protocol.OutputScrolledAway, row) }))
		}
	} else {
		header.Append(label("Held"))
		header.Append(actionButton("Latest", "L", func() { f.outputAction(target, protocol.OutputLatest, 0) }))
	}
	header.Append(actionButton("Close", "q", func() { f.outputAction(target, protocol.OutputClose, 0) }))
	panel.Append(header)
	filters := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
	filters.SetSizeRequest(-1, listingRowHeight)
	inset(filters)
	search := "Search"
	if d.Query != "" {
		search += ": " + d.Query
	}
	filters.Append(actionButton(search, "/", func() { f.outputAction(target, protocol.OutputOpenQuery, 0) }))
	filters.Append(actionButton("Levels", "", func() { f.outputAction(target, protocol.OutputOpenLevels, 0) }))
	filters.Append(actionButton("Subsystems", "", func() { f.outputAction(target, protocol.OutputOpenSubsystems, 0) }))
	filters.Append(actionButton("Reset filters", "", func() { f.outputAction(target, protocol.OutputResetFilters, 0) }))
	panel.Append(filters)
	levels := [...]string{"Debug", "Info", "Warn", "Error"}
	subsystems := [...]string{"Editor", "LSP", "Parser", "Git", "Render", "Agent", "Zig", "GUI"}
	list := gtk.NewListBox()
	list.SetSelectionMode(gtk.SelectionSingle)
	list.AddCSSClass("minga-output-list")
	var selected *gtk.ListBoxRow
	for _, row := range d.Rows[start:end] {
		item := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
		item.SetSizeRequest(-1, listingRowHeight)
		inset(item)
		title := controlText(levels[row.Level], subsystems[row.Subsystem], row.Text)
		pick := actionButton(title, time.Unix(int64(row.TsSecs), 0).Local().Format(time.TimeOnly), func() { f.outputAction(target, protocol.OutputSelect, row.ID) })
		pick.SetHExpand(true)
		if l, ok := pick.Child().(*gtk.Label); ok {
			l.SetXAlign(0)
			l.SetSingleLineMode(true)
			l.SetEllipsize(pango.EllipsizeEnd)
		}
		item.Append(pick)
		if row.HasSource != 0 {
			item.Append(actionButton("Visit", "Enter", func() { f.outputAction(target, protocol.OutputVisit, row.ID) }))
		}
		entry := gtk.NewListBoxRow()
		entry.SetActivatable(false)
		entry.SetChild(item)
		list.Append(entry)
		if row.ID == d.SelectedID {
			selected = entry
		}
	}
	if selected != nil {
		list.SelectRow(selected)
	}
	panel.Append(list)
	if start == end {
		panel.Append(label("No matching output"))
	}
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollVertical | gtk.EventControllerScrollDiscrete)
	wheel.ConnectScroll(func(_ float64, dy float64) bool {
		if !panel.Mapped() || version != f.scene.outputVersion || start >= end || dy == 0 {
			return true
		}
		next := clamp(start+int(dy)*3, 0, max(0, len(d.Rows)-fit))
		if dy > 0 && next == max(0, len(d.Rows)-fit) && (d.anchor != 0 || d.Follow == 0) {
			f.outputAction(target, protocol.OutputLatest, 0)
		} else if next != start {
			f.outputAction(target, protocol.OutputScrolledAway, d.Rows[next].ID)
		}
		return true
	})
	panel.AddController(wheel)
	if start < end {
		resume, anchor := d.ResumeGeneration, d.Rows[start].ID
		glib.IdleAdd(func() {
			if panel.Mapped() && version == f.scene.outputVersion {
				f.observeOutput(target, anchor, resume)
			}
		})
	}
	height := f.outputHeight()
	f.place(panel, 0, max(0, f.height-f.nativeFooterHeight()), f.width, height)
}
