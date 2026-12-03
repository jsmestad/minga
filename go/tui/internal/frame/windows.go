package frame

import (
	"fmt"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

type windowReferenceFailure struct {
	windowID uint16
	reason   byte
	targeted bool
}

type windowReferenceSnapshot struct {
	windows   map[uint16]protocol.WindowContent
	stores    map[uint16]Rows
	semantics map[uint16]*ResidentSemantics
	updates   map[uint16]WindowUpdate
}

type wrappedSemanticBasis struct {
	hydration bool
	splices   []protocol.WindowRowSplice
}

type gutterReferenceFailure struct {
	windowID    uint16
	reason      byte
	targeted    bool
	description string
}

// validateWindowReferences resolves deltas against a temporary window snapshot.
// It performs no observable writes, so any failure is reported before publication.
func (c *Candidate) validateWindowReferences(previous Snapshot, work *RowWork) (*windowReferenceSnapshot, *windowReferenceFailure) {
	retained := 0
	if !c.Keyframe {
		retained = len(previous.Windows)
	}
	working := make(map[uint16]protocol.WindowContent, retained)
	stores := make(map[uint16]Rows, retained)
	semantics := make(map[uint16]*ResidentSemantics, retained)
	initializedSemantics := make(map[uint16]bool, retained)
	pendingSemantics := make(map[uint16]bool)
	updates := make(map[uint16]WindowUpdate)
	wrappedUpdates := make(map[uint16]wrappedSemanticBasis)
	if !c.Keyframe {
		for id, window := range previous.Windows {
			working[id] = window
		}
		for id, store := range previous.Rows {
			stores[id] = store
		}
		for id, semantic := range previous.Semantics {
			semantics[id] = semantic
			initializedSemantics[id] = true
		}
	}
	for _, command := range c.Commands {
		switch command.Kind {
		case protocol.CommandWindowContent:
			store, err := BuildWindowRowStore(command.Window)
			if err != nil {
				return nil, &windowReferenceFailure{windowID: command.Window.ID, reason: protocol.RejectInvalidRowSplice}
			}
			id := command.Window.ID
			window := command.Window
			window.Rows = CompatibilityRows(store)
			working[id], stores[id], updates[id] = window, store, WindowUpdate{Replaced: true}
			if store.mode == Wrapped {
				wrappedUpdates[id] = wrappedSemanticBasis{hydration: true}
			} else {
				delete(wrappedUpdates, id)
			}
			if !store.Complete() {
				delete(semantics, id)
				delete(pendingSemantics, id)
			} else if store.mode == Wrapped || initializedSemantics[id] || semantics[id] != nil {
				pendingSemantics[id] = true
			}
		case protocol.CommandWindowDelta:
			previous, ok := working[command.Window.ID]
			if !ok {
				return nil, &windowReferenceFailure{windowID: command.Window.ID, targeted: true}
			}
			if previous.ContentEpoch != command.Window.ContentEpoch {
				return nil, &windowReferenceFailure{windowID: command.Window.ID, reason: protocol.RejectWindowEpoch}
			}
			update := updates[command.Window.ID]
			if command.Window.RowSplicesSet {
				store, exists := stores[command.Window.ID]
				if !exists {
					return nil, &windowReferenceFailure{windowID: command.Window.ID, targeted: true}
				}
				if store.mode == Wrapped && len(command.Window.RowSplices) > 0 {
					if _, pending := wrappedUpdates[command.Window.ID]; pending {
						return nil, &windowReferenceFailure{windowID: command.Window.ID, reason: protocol.RejectInvalidRetainedRows}
					}
					wrappedUpdates[command.Window.ID] = wrappedSemanticBasis{splices: command.Window.RowSplices}
				}
				next, refMiss, err := store.Splice(command.Window, work)
				if err != nil {
					if refMiss {
						return nil, &windowReferenceFailure{windowID: command.Window.ID, targeted: true}
					}
					return nil, &windowReferenceFailure{windowID: command.Window.ID, reason: protocol.RejectInvalidRowSplice}
				}
				if next, err = next.WithWireHiddenRows(command.Window); err != nil {
					return nil, &windowReferenceFailure{windowID: command.Window.ID, reason: protocol.RejectInvalidRetainedRows}
				}
				stores[command.Window.ID] = next
				if len(command.Window.RowSplices) > 0 {
					previous.Rows = CompatibilityRows(next)
				}
				if next.Complete() && (next.mode == Resident || len(command.Window.RowSplices) > 0) &&
					(initializedSemantics[command.Window.ID] || semantics[command.Window.ID] != nil) {
					pendingSemantics[command.Window.ID] = true
				}
			} else if command.Window.Rows != nil {
				store, exists := stores[command.Window.ID]
				if !exists {
					return nil, &windowReferenceFailure{windowID: command.Window.ID, targeted: true}
				}
				if store.mode == Wrapped {
					return nil, &windowReferenceFailure{windowID: command.Window.ID, reason: protocol.RejectInvalidRowSplice}
				}
				next, refMiss, err := store.ResolveRows(command.Window.Rows)
				if err != nil {
					return nil, &windowReferenceFailure{windowID: command.Window.ID, targeted: refMiss}
				}
				update.Replaced = true
				if next, err = next.WithWireHiddenRows(command.Window); err != nil {
					return nil, &windowReferenceFailure{windowID: command.Window.ID, reason: protocol.RejectInvalidRetainedRows}
				}
				stores[command.Window.ID] = next
				previous.Rows = CompatibilityRows(next)
				if next.Complete() && (initializedSemantics[command.Window.ID] || semantics[command.Window.ID] != nil) {
					pendingSemantics[command.Window.ID] = true
				}
			}
			working[command.Window.ID] = MergeWindowDelta(previous, command.Window)
			updates[command.Window.ID] = update
		case protocol.CommandResidentSemantics:
			wire := command.ResidentSemantics
			window, windowOK := working[wire.WindowID]
			store, storeOK := stores[wire.WindowID]
			if !windowOK || !storeOK {
				return nil, &windowReferenceFailure{windowID: wire.WindowID, reason: protocol.RejectInvalidRetainedRows}
			}
			if store.mode == Wrapped {
				basis := wrappedUpdates[wire.WindowID]
				if (basis.hydration && wire.Mode != 0) || !residentSplicesMatch(basis.splices, wire.RowSplices) {
					return nil, &windowReferenceFailure{windowID: wire.WindowID, reason: protocol.RejectInvalidRetainedRows}
				}
				delete(wrappedUpdates, wire.WindowID)
			}
			next, err := ApplyResidentSemantics(semantics[wire.WindowID], wire, window, store)
			if err != nil {
				return nil, &windowReferenceFailure{windowID: wire.WindowID, reason: protocol.RejectInvalidRetainedRows}
			}
			semantics[wire.WindowID] = next
			initializedSemantics[wire.WindowID] = true
			delete(pendingSemantics, wire.WindowID)
		}
	}
	for id, window := range working {
		store := stores[id]
		if err := store.ValidateComplete(window); err != nil {
			return nil, &windowReferenceFailure{windowID: id, reason: protocol.RejectInvalidRetainedRows}
		}
		if store.mode == Wrapped {
			anchorRank, anchorOK := store.AnchorRank(window.Scroll)
			// A scroll stops earlier (documentLastTop), but following the cursor in a short pane may leave the anchor on any row.
			maxAnchorRank := max(store.Count()-1, 0)
			if !window.ScrollSet || !window.Scroll.Wrapped || !anchorOK || store.Count() > maxResidentSemanticRows ||
				window.Scroll.AnchorTop != window.Geometry.ViewportTop ||
				uint32(window.Scroll.AnchorVisualRowOffset) != window.Geometry.VisualRowOffset ||
				anchorRank > maxAnchorRank {
				return nil, &windowReferenceFailure{windowID: id, reason: protocol.RejectInvalidRetainedRows}
			}
		}
		if semantic, ok := semantics[id]; ok {
			firstID, lastID := uint64(0), uint64(0)
			if store.Count() > 0 {
				first, firstOK := store.Get(0)
				last, lastOK := store.Get(store.Count() - 1)
				if !firstOK || !lastOK {
					return nil, &windowReferenceFailure{windowID: id, reason: protocol.RejectInvalidRetainedRows}
				}
				firstID, lastID = first.ID, last.ID
			}
			if semantic.rowCount != uint32(store.Count()) || semantic.firstRowID != firstID || semantic.lastRowID != lastID {
				return nil, &windowReferenceFailure{windowID: id, reason: protocol.RejectInvalidRetainedRows}
			}
		}
	}
	var pendingWindowID uint16
	hasPendingWindow := false
	for id := range pendingSemantics {
		if !hasPendingWindow || id < pendingWindowID {
			pendingWindowID = id
			hasPendingWindow = true
		}
	}
	if hasPendingWindow {
		return nil, &windowReferenceFailure{windowID: pendingWindowID, reason: protocol.RejectInvalidRetainedRows}
	}
	return &windowReferenceSnapshot{windows: working, stores: stores, semantics: semantics, updates: updates}, nil
}

func residentSplicesMatch(text []protocol.WindowRowSplice, semantics []protocol.ResidentRowSplice) bool {
	if len(text) != len(semantics) {
		return false
	}
	for i, splice := range semantics {
		if splice.Start != text[i].StartIndex || splice.DeleteCount != text[i].DeleteCount || int(splice.InsertCount) != len(text[i].InsertRows) {
			return false
		}
	}
	return true
}

// prepareGutterCandidate resolves resident gutter updates against the frame's
// already-validated window snapshot. A keyframe starts from an empty gutter
// set; a delta starts from the last committed set. Nothing here mutates live
// state, so a failed retain key or document extent cannot partially publish.
func (c *Candidate) prepareGutterCandidate(base Snapshot, snapshot *windowReferenceSnapshot) (map[uint16]protocol.Gutter, *gutterReferenceFailure) {
	candidate := make(map[uint16]protocol.Gutter, len(base.Gutters))
	if !c.Keyframe {
		for id, gutter := range base.Gutters {
			candidate[id] = gutter
		}
	}

	for _, command := range c.Commands {
		if command.Kind != protocol.CommandChrome || command.Chrome.Opcode != generated.OPGuiGutter {
			continue
		}
		next := command.Chrome.WindowGutter
		if next.DecodeError != "" {
			return nil, &gutterReferenceFailure{windowID: next.WindowID, reason: protocol.RejectDecodeFailure, description: next.DecodeError}
		}
		var previous protocol.Gutter
		if !c.Keyframe {
			previous = base.Gutters[next.WindowID]
		}
		// The previous frame remains usable until every command has validated.
		authorship, validAuthorship := next.ResolveAuthorship(previous)
		if !validAuthorship {
			return nil, &gutterReferenceFailure{windowID: next.WindowID, targeted: true}
		}
		next.Authorship = authorship
		next.AuthorshipUpdate = nil
		if next.Resident == nil {
			candidate[next.WindowID] = next
			continue
		}

		window, windowOK := snapshot.windows[next.WindowID]
		store, storeOK := snapshot.stores[next.WindowID]
		if !windowOK || !storeOK {
			return nil, &gutterReferenceFailure{windowID: next.WindowID, targeted: true}
		}
		if window.ContentEpoch != next.Resident.ContentEpoch {
			return nil, &gutterReferenceFailure{windowID: next.WindowID, reason: protocol.RejectWindowEpoch, description: "gutter content epoch mismatch"}
		}
		if !store.Complete() {
			return nil, &gutterReferenceFailure{windowID: next.WindowID, reason: protocol.RejectInvalidRetainedRows, description: "resident gutter requires a complete row store"}
		}
		if store.LineCount() != int(next.Resident.LineCount) {
			return nil, &gutterReferenceFailure{windowID: next.WindowID, reason: protocol.RejectInvalidRetainedRows, description: "gutter line count mismatch"}
		}

		if next.Resident.RetainOverrides {
			previous, ok := base.Gutters[next.WindowID]
			if c.Keyframe || !ok || previous.Resident == nil || previous.Resident.ContentEpoch != next.Resident.ContentEpoch || previous.Resident.LineCount != next.Resident.LineCount {
				return nil, &gutterReferenceFailure{windowID: next.WindowID, targeted: true}
			}
			// The cache uses the immutable overrides snapshot as its identity.
			next.Resident = previous.Resident
		}
		candidate[next.WindowID] = next
	}
	return candidate, nil
}

func BuildWindowRowStore(window protocol.WindowContent) (Rows, error) {
	mode := Windowed
	if window.WrappedResidentRows {
		if window.ResidentRows {
			return Rows{}, fmt.Errorf("conflicting resident row modes")
		}
		mode = Wrapped
	} else if window.ResidentRows {
		mode = Resident
	}
	store, err := newResidentRows(window.Rows, mode)
	if err != nil {
		return Rows{}, err
	}
	return store.WithWireHiddenRows(window)
}

func MergeWindowDelta(window, delta protocol.WindowContent) protocol.WindowContent {
	window.CursorRow = delta.CursorRow
	window.CursorCol = delta.CursorCol
	window.CursorShape = delta.CursorShape
	window.CursorVisible = delta.CursorVisible
	window.ContentEpoch = delta.ContentEpoch
	if delta.ScrollLeftSet {
		window.ScrollLeft = delta.ScrollLeft
	}
	window.Cursorline = delta.Cursorline
	if delta.SelectionSet {
		window.Selection = delta.Selection
		window.SelectionSet = true
	}
	if delta.SearchSet {
		window.SearchMatches = delta.SearchMatches
		window.SearchSet = true
	}
	if delta.DiagnosticsSet {
		window.Diagnostics = delta.Diagnostics
		window.DiagnosticsSet = true
	}
	// On resident windows the highlight section is a snapshot of the transient source.
	if delta.HighlightsSet || window.ResidentRows || window.WrappedResidentRows {
		window.Highlights = delta.Highlights
		window.HighlightsSet = delta.HighlightsSet
	}
	if delta.AnnotationsSet {
		window.Annotations = delta.Annotations
		window.AnnotationsSet = true
	}
	if delta.GeometrySet {
		window.Geometry = delta.Geometry
		window.GeometrySet = true
	}
	if delta.AccessibilitySet {
		window.AccessibilityGeneration = delta.AccessibilityGeneration
		window.AccessibilityLabel = delta.AccessibilityLabel
		window.AccessibilityRanges = delta.AccessibilityRanges
		window.AccessibilitySet = true
	}
	if delta.AccessibilityCursorSet {
		window.AccessibilityCursorRow = delta.AccessibilityCursorRow
		window.AccessibilityCursorUTF16 = delta.AccessibilityCursorUTF16
		window.AccessibilityCursorSet = true
	}
	if delta.FileIdentitySet {
		window.FileIdentity = delta.FileIdentity
		window.FileIdentitySet = true
	}
	rowsChanged := delta.Rows != nil || delta.RowSplicesSet
	if !rowsChanged {
		if delta.ScrollSet && delta.Scroll.WindowID == window.ID && delta.Scroll.ContentEpoch == window.ContentEpoch {
			window.Scroll = delta.Scroll
			window.ScrollSet = true
		}
	} else if delta.ScrollSet && delta.Scroll.WindowID == window.ID && delta.Scroll.ContentEpoch == window.ContentEpoch {
		window.Scroll = delta.Scroll
		window.ScrollSet = true
	} else {
		window.Scroll = protocol.ScrollPresentation{}
		window.ScrollSet = false
	}
	return window
}
