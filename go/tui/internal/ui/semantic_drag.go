package ui

import (
	tea "charm.land/bubbletea/v2"
	"github.com/jsmestad/minga/go/tui/internal/protocol"
)

// chromeDragKind distinguishes the draggable chrome surfaces (ticket #2229, AC3).
type chromeDragKind int

const (
	chromeDragNone chromeDragKind = iota
	chromeDragTab
	chromeDragFileTreeRow
)

// chromeDrag is the in-progress press-drag state for a draggable chrome zone.
// It is recorded on a left press over a tab or file-tree row and consumed on
// the matching release. `moved` gates the action: a press-release without
// intervening drag motion is a plain click, not a reorder/drop.
type chromeDrag struct {
	kind       chromeDragKind
	index      int    // origin tab index (chromeDragTab only)
	id         uint32 // origin tab id (chromeDragTab only)
	moved      bool
	generation uint32
	sourceID   string
	sourcePath string
}

// handleChromeDrag tracks tab presses and continuations of tab and tree drags.
// The published File Tree press supplies its own exact drag origin.
// It returns the updated model, an optional reorder/drop packet, and whether
// the event was consumed.
//
// A tab press is recorded but not consumed, so select_tab still fires on
// press. An active drag owns motion and emits a drop on release only if the
// pointer moved onto a different valid target.
func (m Model) handleChromeDrag(msg tea.MouseMsg) (Model, []byte, bool) {
	switch msg.(type) {
	case tea.MouseClickMsg:
		if msg.Mouse().Button != tea.MouseLeft {
			return m, nil, false
		}
		m.mouseDrag = m.chromeDragOrigin(msg)
		// Not consumed: let the press also drive the normal click selection.
		return m, nil, false

	case tea.MouseMotionMsg:
		if m.mouseDrag == nil || msg.Mouse().Button != tea.MouseLeft {
			return m, nil, false
		}
		m.mouseDrag.moved = true
		// Consume drag motion over chrome so it is not forwarded as a buffer
		// selection drag.
		return m, nil, true

	case tea.MouseReleaseMsg:
		drag := m.mouseDrag
		if drag == nil {
			return m, nil, false
		}
		// A legacy buttonless release ends the sole capture; another button cannot end a left drag.
		if button := msg.Mouse().Button; button != tea.MouseLeft && button != tea.MouseNone {
			return m, nil, true
		}
		m.mouseDrag = nil
		if !drag.moved {
			return m, nil, false
		}
		packet := m.chromeDropPacket(drag, msg)
		// Consume the release whether or not it produced an action: an
		// in-progress chrome drag should not fall through to a raw buffer event.
		return m, packet, true
	}
	return m, nil, false
}

func isChromeDragContinuation(msg tea.MouseMsg) bool {
	switch msg.(type) {
	case tea.MouseMotionMsg, tea.MouseReleaseMsg:
		return true
	}
	return false
}

// chromeDragOrigin resolves a left press to a draggable tab.
func (m Model) chromeDragOrigin(msg tea.MouseMsg) *chromeDrag {
	if tabs, ok := m.tabBar(); ok {
		for index, tab := range tabs.Tabs {
			zone := m.zones.Get(zoneIDTab(tab.ID))
			if zone != nil && zone.InBounds(msg) {
				return &chromeDrag{kind: chromeDragTab, index: index, id: tab.ID}
			}
		}
	}
	return nil
}

func (hit fileTreeRowHit) dragOrigin() *chromeDrag {
	return &chromeDrag{
		kind: chromeDragFileTreeRow, generation: hit.generation,
		sourceID: hit.id, sourcePath: hit.path,
	}
}

// chromeDropPacket builds the gui_action for a completed drag landing on the
// target under the release point, or nil if there is no valid distinct target.
func (m Model) chromeDropPacket(drag *chromeDrag, msg tea.MouseMsg) []byte {
	switch drag.kind {
	case chromeDragTab:
		return m.tabReorderPacket(drag, msg)
	case chromeDragFileTreeRow:
		return m.fileTreeDropPacket(drag)
	}
	return nil
}

// tabReorderPacket emits tab_reorder(origin_id, target_index) when the release
// lands on a different tab. new_index is the zero-based slot of the tab under
// the release point.
func (m Model) tabReorderPacket(drag *chromeDrag, msg tea.MouseMsg) []byte {
	tabs, ok := m.tabBar()
	if !ok {
		return nil
	}
	for index, tab := range tabs.Tabs {
		zone := m.zones.Get(zoneIDTab(tab.ID))
		if zone == nil || !zone.InBounds(msg) {
			continue
		}
		if index == drag.index {
			return nil
		}
		return protocol.EncodeGUITabReorder(drag.id, uint16(index))
	}
	return nil
}

// fileTreeDropPacket emits file_tree_drop when a row is dragged onto a different
// row. The BEAM resolves the actual destination directory (a file target drops
// into its parent), so any distinct target row is a valid drop; the BEAM
// validates the target against its own tree via the echoed path hash.
func (m Model) fileTreeDropPacket(drag *chromeDrag) []byte {
	target := m.presentedClick.fileTreeRow
	if target == nil || target.generation != drag.generation || target.id == drag.sourceID {
		return nil
	}
	tree, ok := m.presentedFileTree()
	if !ok || !tree.Visible || tree.Generation != drag.generation {
		return nil
	}
	return protocol.EncodeGUIFileTreeDrop(
		uint16(target.index), target.pathHash, target.directory, 0, target.id, target.path,
		[]string{drag.sourcePath}, target.generation,
	)
}
