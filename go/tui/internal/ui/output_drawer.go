package ui

import (
	"slices"
	"sort"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

type outputDrawerIntent struct {
	action protocol.OutputDrawerAction
	value  uint32
}

type outputDrawerTarget struct {
	offer  uint64
	stream uint32
}

// The BEAM supplies the ordered matching rows and the selected identity. The
// terminal owns only what fits on screen and the first readable row.
// A pointer snapshot captures hit identities, never this row slice.
type outputDrawerState struct {
	generated.GuiOutputDrawerFields
	anchor         uint32
	reveal         bool
	height         int
	scrollSequence uint32
	appliedResume  uint32
	reportedAnchor uint32
	reportedResume uint32
}

func (d outputDrawerState) target() outputDrawerTarget {
	return outputDrawerTarget{d.Offer, d.StreamInstance}
}

func (d *outputDrawerState) apply(next generated.GuiOutputDrawerFields) {
	if next.Offer == 0 {
		*d = outputDrawerState{}
		return
	}
	sameTarget := d.target() == (outputDrawerTarget{next.Offer, next.StreamInstance})
	if next.ReplaceRows == 0 && !sameTarget {
		return // A delta is not a base for another offer or stream.
	}
	previous := d.GuiOutputDrawerFields
	top := next.AnchorID
	if sameTarget && previous.Follow != 0 && next.Follow == 0 && d.anchor == 0 && d.height > 0 && len(d.Rows) > 0 {
		top = d.Rows[d.start(d.height)].ID
	}
	if !sameTarget {
		*d = outputDrawerState{}
		d.anchor = next.AnchorID
		d.scrollSequence = next.ScrollSequence
		d.appliedResume = next.ResumeGeneration
	}
	changedFilter := previous.LevelMask != next.LevelMask || previous.SubsystemMask != next.SubsystemMask || previous.Query != next.Query
	if next.ReplaceRows == 0 {
		rows := d.Rows
		first := outputRowIndex(rows, next.FirstRetainedID)
		rows = rows[first:]
		if len(rows) > 0 && len(next.Rows) > 0 && next.Rows[0].ID <= rows[len(rows)-1].ID {
			return // A retained prefix must not overlap an append.
		}
		clear(d.Rows[:first])
		next.Rows = append(rows, next.Rows...)
		sanitizeOutputRows(next.Rows[len(rows):])
	} else {
		// A committed store owns its rows; never sanitize or later prune the
		// slice still held by the decoded command.
		next.Rows = slices.Clone(next.Rows)
		sanitizeOutputRows(next.Rows)
	}
	d.GuiOutputDrawerFields = next
	settled := next.ScrollSequence == d.scrollSequence
	if sameTarget && next.Follow != 0 && next.ResumeGeneration != d.appliedResume && settled {
		d.anchor, d.reveal, d.appliedResume = 0, false, next.ResumeGeneration
	} else if next.Follow == 0 {
		if d.anchor == 0 {
			d.anchor = top
		}
		// A keyboard move can reveal an offscreen selection, but neither a
		// filter, an eviction, an older wheel reply nor a resume selects a viewport.
		d.reveal = d.reveal || sameTarget && settled && !changedFilter &&
			previous.ResumeGeneration == next.ResumeGeneration &&
			previous.SelectedID != next.SelectedID && d.hasRow(previous.SelectedID)
	}
}

func sanitizeOutputRows(rows []generated.OutputDrawerRow) {
	for i := range rows {
		rows[i].Text = sanitizeTerminalText(rows[i].Text)
	}
}

func outputRowIndex(rows []generated.OutputDrawerRow, id uint32) int {
	return sort.Search(len(rows), func(i int) bool { return rows[i].ID >= id })
}

func (d outputDrawerState) row(id uint32) (generated.OutputDrawerRow, bool) {
	index := outputRowIndex(d.Rows, id)
	if index == len(d.Rows) || d.Rows[index].ID != id {
		return generated.OutputDrawerRow{}, false
	}
	return d.Rows[index], true
}

func (d outputDrawerState) hasRow(id uint32) bool {
	_, ok := d.row(id)
	return ok
}

func (d outputDrawerState) start(height int) int {
	if d.anchor != 0 {
		// Leave space below an anchored row if necessary, rather than moving
		// the reader just because rows were removed or the viewport got taller.
		return min(outputRowIndex(d.Rows, d.anchor), max(len(d.Rows)-1, 0))
	}
	return max(len(d.Rows)-height, 0)
}

func (d *outputDrawerState) fit(height int) {
	if len(d.Rows) == 0 {
		d.anchor, d.reveal, d.height = 0, false, 0
		return
	}
	if height == 0 {
		return
	}
	oldHeight := d.height
	d.height = height
	if d.anchor == 0 && !d.reveal && d.Follow != 0 {
		return
	}
	first := d.start(height)
	if row := outputRowIndex(d.Rows, d.SelectedID); row < len(d.Rows) && d.Rows[row].ID == d.SelectedID {
		wasVisible := first <= row && row < first+oldHeight
		if d.reveal || height < oldHeight && wasVisible {
			first = min(max(first, row-height+1), row)
		}
	}
	d.reveal = false
	d.anchor = d.Rows[first].ID
}

func (m *Model) fitOutputDrawer() {
	d := &m.output
	height := m.outputDrawerRowHeight()
	d.fit(height)
	if height == 0 || len(d.Rows) == 0 {
		return
	}
	anchor := d.Rows[d.start(height)].ID
	if d.reportedAnchor == anchor && d.reportedResume == d.ResumeGeneration {
		return
	}
	packet := protocol.EncodeOutputViewport(d.Offer, d.StreamInstance, protocol.OutputObserveViewport, anchor, d.ResumeGeneration)
	if packet != nil && m.send(packet) {
		d.reportedAnchor, d.reportedResume = anchor, d.ResumeGeneration
	}
}

func (m *Model) outputDrawerFocused() bool {
	component, valid := m.focusedComponent()
	return m.output.Offer != 0 && m.output.Focused != 0 && valid && component == "output_drawer"
}

func (m *Model) outputDrawerIntent(target outputDrawerTarget, intent outputDrawerIntent) {
	d := &m.output
	if target != d.target() || target.offer == 0 {
		return
	}
	switch intent.action {
	case protocol.OutputVisit, protocol.OutputSelect, protocol.OutputScrolledAway:
		row, ok := d.row(intent.value)
		if !ok || intent.action == protocol.OutputVisit && row.HasSource == 0 {
			return
		}
	}
	if intent.action == protocol.OutputScrolledAway {
		sequence := d.scrollSequence + 1
		if sequence == 0 {
			sequence = 1
		}
		packet := protocol.EncodeOutputViewport(target.offer, target.stream, intent.action, intent.value, sequence)
		if packet != nil && m.send(packet) {
			d.anchor, d.reveal, d.scrollSequence = intent.value, false, sequence
			d.reportedAnchor, d.reportedResume = intent.value, d.ResumeGeneration
		}
		return
	}
	if packet := protocol.EncodeGUIOutputDrawerAction(target.offer, target.stream, intent.action, intent.value, ""); packet != nil {
		m.send(packet)
	}
}

func (m *Model) outputDrawerWheel(mouse tea.Mouse, delta int) bool {
	d := &m.output
	if d.Offer == 0 || !m.layout.drawer.Contains(mouse.X, mouse.Y) || m.floatingOverlayContains(mouse.X, mouse.Y) {
		return false
	}
	height := m.outputDrawerRowHeight()
	if height == 0 || len(d.Rows) == 0 {
		return true
	}
	first := d.start(height)
	last := max(len(d.Rows)-height, 0)
	next := clampInt(first+delta*wheelListRows, 0, last)
	if delta > 0 && next == last && (d.anchor != 0 || d.Follow == 0) {
		m.outputDrawerIntent(d.target(), outputDrawerIntent{action: protocol.OutputLatest})
	} else if next != first {
		m.outputDrawerIntent(d.target(), outputDrawerIntent{action: protocol.OutputScrolledAway, value: d.Rows[next].ID})
	}
	return true
}
