package ui

import (
	"fmt"
	"maps"
	"slices"

	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// The node store attaches meanings to logical lines. Row ordering, hidden rows,
// and scroll position remain properties of the ordinary window row store.
type taskReviewState struct {
	target   taskReviewTarget
	selected uint32
	closed   map[uint32]bool
	byLine   map[uint32]generated.TaskReviewNode
	byID     map[string]uint32
	pinned   map[uint32]generated.TaskReviewNode
}

type taskReviewTarget struct {
	window            uint16
	generation, offer uint64
}

func (r taskReviewState) selectedFile() string {
	node := r.byLine[r.selected]
	if node.Kind == generated.TaskReviewNodeKindFile {
		return node.ID
	}
	return node.ParentID
}

func reviewPinned(node generated.TaskReviewNode) bool {
	return node.Kind == generated.TaskReviewNodeKindHeader || node.Kind == generated.TaskReviewNodeKindActions
}

type taskReviewUpdate struct {
	window uint16
	nodes  []generated.TaskReviewNode
}

type taskReviewPlan struct {
	states  map[uint16]taskReviewState
	updates []taskReviewUpdate
}

// Prepare only changed nodes. Maps belonging to the previous frame remain
// read-only until the entire frame has passed validation, including its row
// references and gutter semantics.
func (m Model) prepareTaskReviews(windows map[uint16]protocol.WindowContent) (taskReviewPlan, error) {
	plan := taskReviewPlan{states: make(map[uint16]taskReviewState)}
	if m.staging.base != 0 {
		for id, review := range m.taskReviews {
			if _, mounted := windows[id]; mounted {
				plan.states[id] = review
			}
		}
	}
	seen := make(map[uint16]bool)
	for _, command := range m.staging.commands {
		if command.Kind != protocol.CommandChrome || command.Chrome.Opcode != generated.OPGuiTaskReview {
			continue
		}
		wire := command.Chrome.TaskReview
		if seen[wire.WindowID] {
			return plan, fmt.Errorf("duplicate task review update")
		}
		seen[wire.WindowID] = true
		if wire.Generation == 0 {
			clear(plan.states)
			continue
		}
		if _, mounted := windows[wire.WindowID]; !mounted {
			return plan, fmt.Errorf("task review window not mounted")
		}
		state, exists := plan.states[wire.WindowID]
		if wire.ReplaceNodes != 0 {
			state = taskReviewState{byLine: make(map[uint32]generated.TaskReviewNode, len(wire.Nodes)), byID: make(map[string]uint32, len(wire.Nodes)), pinned: make(map[uint32]generated.TaskReviewNode)}
		} else if !exists || state.target.generation != wire.Generation {
			return plan, fmt.Errorf("task review update without matching resident generation")
		}
		state.target = taskReviewTarget{wire.WindowID, wire.Generation, wire.Offer}
		state.selected = wire.SelectedLine
		state.closed = make(map[uint32]bool, len(wire.ClosedGroups))
		for _, fold := range wire.ClosedGroups {
			state.closed[fold.Line] = true
		}
		// Every replacement has a new detached store. A patch can move nodes,
		// but not overwrite another unchanged node's logical line.
		moving := make(map[string]bool, len(wire.Nodes))
		incoming := make(map[uint32]generated.TaskReviewNode, len(wire.Nodes))
		for _, node := range wire.Nodes {
			moving[node.ID] = true
			incoming[node.Line] = node
		}
		for _, node := range wire.Nodes {
			if previous, exists := state.byLine[node.Line]; exists && !moving[previous.ID] {
				return plan, fmt.Errorf("task review logical line collision")
			}
			if node.ParentID != "" && !moving[node.ParentID] {
				if _, exists := state.byID[node.ParentID]; !exists {
					return plan, fmt.Errorf("task review parent is not resident")
				}
			}
		}
		lookup := func(line uint32) (generated.TaskReviewNode, bool) {
			if node, exists := incoming[line]; exists {
				return node, true
			}
			node, exists := state.byLine[line]
			return node, exists && !moving[node.ID]
		}
		if state.selected != protocol.TaskReviewNoSelection {
			if _, exists := lookup(state.selected); !exists {
				return plan, fmt.Errorf("task review selection is not resident")
			}
		}
		for line := range state.closed {
			if node, exists := lookup(line); !exists || node.Flags&protocol.TaskReviewExpandable == 0 {
				return plan, fmt.Errorf("task review closed group is not resident")
			}
		}
		plan.states[wire.WindowID] = state
		if len(wire.Nodes) != 0 {
			plan.updates = append(plan.updates, taskReviewUpdate{wire.WindowID, wire.Nodes})
		}
	}
	return plan, nil
}

func (p taskReviewPlan) commit() map[uint16]taskReviewState {
	for _, update := range p.updates {
		state := p.states[update.window]
		// The old frame's maps are not consulted by a published input handler:
		// these hold exact immutable targets captured by the painter instead.
		for _, node := range update.nodes {
			if oldLine, exists := state.byID[node.ID]; exists {
				delete(state.byLine, oldLine)
				delete(state.pinned, oldLine)
			}
		}
		for _, node := range update.nodes {
			state.byLine[node.Line] = node
			state.byID[node.ID] = node.Line
			if reviewPinned(node) {
				state.pinned[node.Line] = node
			}
		}
	}
	if len(p.states) == 0 {
		return nil
	}
	return p.states
}

// A frame carries a single mounted Review, so fit deduplication is by its
// presentation generation and actual fitted body dimensions.
type taskReviewFit struct {
	window     uint16
	generation uint64
	cols, rows uint16
}

func (m *Model) reportTaskReviewFit() {
	for id, review := range m.taskReviews {
		box, fitted := m.reviewFrameRect(m.windows[id])
		if !fitted {
			continue
		}
		fit := taskReviewFit{id, review.target.generation, uint16(min(box.Width-2, 65535)), uint16(min(box.Height-2, 65535))}
		if fit != m.taskReviewFit && m.send(protocol.EncodeTaskReviewFit(fit.window, fit.generation, fit.cols, fit.rows)) {
			m.taskReviewFit = fit
		}
		return
	}
	m.taskReviewFit = taskReviewFit{}
}

// Map iteration does not define the stationary action order. These nodes are
// ordered by the same logical lines that name their click ranges.
func (r taskReviewState) pinnedLines() []uint32 {
	return slices.Sorted(maps.Keys(r.pinned))
}
