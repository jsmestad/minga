// Package frame owns frame admission and the committed semantic window state.
package frame

import (
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

// Snapshot is a committed or prepared window scene. Its maps, rows and nested
// payloads are read-only and can be retained while later frames are prepared.
type Snapshot struct {
	Windows   map[uint16]protocol.WindowContent
	Rows      map[uint16]Rows
	Semantics map[uint16]*ResidentSemantics
	Gutters   map[uint16]protocol.Gutter
}

// State is the serial consumer of a renderer's decoded command stream. Its
// zero value is ready for use; only the owning UI thread uses it.
type State struct {
	Snapshot
	sequence, generation uint32
	open                 *Candidate
	terminalRejection    terminalRejection
}

func New() State {
	return State{Snapshot: Snapshot{
		Windows: make(map[uint16]protocol.WindowContent), Rows: make(map[uint16]Rows),
		Semantics: make(map[uint16]*ResidentSemantics), Gutters: make(map[uint16]protocol.Gutter),
	}}
}

func (s State) Current() Snapshot  { return s.Snapshot }
func (s State) Sequence() uint32   { return s.sequence }
func (s State) Generation() uint32 { return s.generation }

// Candidate is one transaction awaiting the frontend's own surface validation
// and publication. Snapshot and Updates are available after successful Prepare.
// Like Snapshot, the commands and update metadata are read-only to consumers.
type Candidate struct {
	Sequence, Generation, InputSeq uint32
	Keyframe                       bool
	Commands                       []protocol.Command
	Snapshot                       Snapshot
	Updates                        map[uint16]WindowUpdate

	base            uint32
	stale, prepared bool
}

// WindowUpdate records what changed in a window, separately from its durable
// content. A scroll reset applies at publication, not again on a later delta.
type WindowUpdate struct {
	// Replaced means a full row payload (0x80 or A1), rather than only splices (A2).
	Replaced    bool
	ScrollReset bool
}

type Outcome byte

const (
	NoOutcome Outcome = iota
	Applied
	RecoveryRequired
	Stale
	Rejected
)

// Result carries either the next command/candidate to handle or the status
// and discarded commands of an ended transaction. Status is nil when no wire
// reply is needed (including duplicate terminal rejections).
type Result struct {
	Immediate bool
	Candidate *Candidate
	Status    []byte
	Rejection *Rejection
	Discarded []protocol.Command
	Outcome   Outcome
	Work      RowWork
}

// Rejection is a typed failure that leaves the last good scene installed.
// A zero Disposition selects the protocol default for Reason. ProtocolError
// is set for the blocking theme diagnostics; Description is the resync log.
type Rejection struct {
	Reason        byte
	Disposition   protocol.RejectionDisposition
	Description   string
	ProtocolError string
}

type terminalRejection struct {
	valid                 bool
	generation, seq, base uint32
	reason                byte
}

// Push stages one command, handles out-of-band routing, or reports a complete
// frame envelope. Handle the returned result before pushing the next command.
func (s *State) Push(command protocol.Command) Result {
	switch command.Kind {
	case protocol.CommandBeginFrame:
		var result Result
		if s.open != nil {
			result = s.reject(Rejection{Reason: protocol.RejectTruncation, Description: "truncated frame transaction (begin while open)"})
		}
		s.open = &Candidate{
			Sequence: command.FrameSeq, Generation: command.Generation, base: command.BaseFrameSeq,
			Keyframe: command.BaseFrameSeq == 0, stale: s.generation != 0 && command.Generation < s.generation,
			Commands: make([]protocol.Command, 0, 16),
		}
		return result
	case protocol.CommandCommitFrame:
		return s.closeEnvelope(command)
	case protocol.CommandStreamError:
		if s.open != nil {
			return s.reject(Rejection{Reason: protocol.RejectDecodeFailure, Description: "stream error inside open frame transaction"})
		}
		return Result{} // The reader already logged the out-of-band decode failure.
	case protocol.CommandProtocolError, protocol.CommandAgentAlert:
		return Result{Immediate: true}
	case protocol.CommandRendererShutdown:
		s.open = nil
		return Result{Immediate: true}
	case protocol.CommandNoop:
		return Result{}
	case protocol.CommandSetTitle, protocol.CommandSetWindowBg, protocol.CommandClipboardWrite:
		if s.open == nil {
			return Result{Immediate: true}
		}
	default:
		if s.open == nil {
			return s.reject(Rejection{Reason: protocol.RejectOutOfTransaction, Description: "semantic command outside frame transaction"})
		}
	}
	s.open.Commands = append(s.open.Commands, command)
	return Result{}
}

func (s *State) closeEnvelope(command protocol.Command) Result {
	c := s.open
	switch {
	case c == nil:
		return s.reject(Rejection{Reason: protocol.RejectCommitSequence, Description: "commit_frame with no open transaction"})
	case c.stale:
		s.open = nil
		return Result{Outcome: Stale, Discarded: c.Commands}
	case command.FrameSeq != c.Sequence:
		return s.reject(Rejection{Reason: protocol.RejectCommitSequence, Description: "commit_frame seq mismatch"})
	case !c.Keyframe && c.base != s.sequence:
		return s.reject(Rejection{Reason: protocol.RejectBaseSequence, Description: "frame base mismatch"})
	}

	found, missing := ValidateTheme(c.Commands)
	if len(missing) > 0 {
		description := "missing gui_theme slots"
		if c.Keyframe {
			description += " in keyframe"
		}
		return s.reject(Rejection{Reason: protocol.RejectIncompleteTheme, Description: description, ProtocolError: description + ": " + formatMissingThemeSlots(missing)})
	}
	if c.Keyframe && !found {
		const description = "missing gui_theme in keyframe"
		return s.reject(Rejection{Reason: protocol.RejectMissingTheme, Description: description, ProtocolError: description})
	}
	c.InputSeq = command.InputSeq
	return Result{Candidate: c}
}

// Prepare resolves windows, resident semantics and gutter against the same last
// good snapshot. It does not alter that snapshot or acknowledge success.
func (s *State) Prepare(c *Candidate) Result {
	s.requireOpen(c)
	var work RowWork
	windows, failure := c.validateWindowReferences(s.Snapshot, &work)
	if failure != nil {
		var result Result
		if failure.targeted {
			result = s.miss(c, failure.windowID)
		} else {
			description := "window epoch mismatch"
			switch failure.reason {
			case protocol.RejectInvalidRetainedRows:
				description = "invalid retained rows or resident semantics"
			case protocol.RejectInvalidRowSplice:
				description = "invalid row splice"
			}
			result = s.reject(Rejection{Reason: failure.reason, Description: description})
		}
		result.Work = work
		return result
	}
	gutters, gutterFailure := c.prepareGutterCandidate(s.Snapshot, windows)
	if gutterFailure != nil {
		var result Result
		if gutterFailure.targeted {
			result = s.miss(c, gutterFailure.windowID)
		} else {
			result = s.reject(Rejection{Reason: gutterFailure.reason, Description: gutterFailure.description})
		}
		result.Work = work
		return result
	}
	c.Snapshot = Snapshot{Windows: windows.windows, Rows: windows.stores, Semantics: windows.semantics, Gutters: gutters}
	c.Updates = windows.updates
	for id, update := range c.Updates {
		window := windows.windows[id]
		update.ScrollReset = window.Scroll.ResetRequired
		c.Updates[id] = update
		window.Scroll.ResetRequired = false
		// The store is the authority for the applied hidden ranges.
		window.HiddenRows, window.HiddenRowsSet = nil, false
		windows.windows[id] = window
	}
	c.prepared = true
	return Result{Candidate: c, Work: work}
}

// Commit installs a prepared snapshot and returns its acknowledgement. Send
// the acknowledgement only after all frontend-owned surfaces are published.
func (s *State) Commit(c *Candidate) []byte {
	s.requireOpen(c)
	if !c.prepared {
		panic("frame: commit without preparation")
	}
	s.Snapshot = c.Snapshot
	s.sequence, s.generation = c.Sequence, c.Generation
	s.open = nil
	s.terminalRejection = terminalRejection{}
	return protocol.EncodeFrameApplied(c.Generation, c.Sequence)
}

// Reject discards a candidate that failed a frontend's own surface validation.
func (s *State) Reject(c *Candidate, failure Rejection) Result {
	s.requireOpen(c)
	return s.reject(failure)
}

func (s *State) requireOpen(c *Candidate) {
	if c == nil || s.open != c {
		panic("frame: candidate does not belong to the current transaction")
	}
}

func (s *State) miss(c *Candidate, windowID uint16) Result {
	s.open = nil
	return Result{Outcome: RecoveryRequired, Discarded: c.Commands, Status: protocol.EncodeWindowRefMiss(c.Generation, c.Sequence, s.sequence, windowID)}
}

func (s *State) reject(failure Rejection) Result {
	result := Result{Outcome: Rejected, Rejection: &failure}
	generation, seq := uint32(0), uint32(0)
	if c := s.open; c != nil {
		generation, seq, result.Discarded = c.Generation, c.Sequence, c.Commands
	}
	s.open = nil
	if failure.Disposition == 0 {
		failure.Disposition = protocol.DefaultRejectionDisposition(failure.Reason)
	}
	if failure.Disposition == protocol.DispositionTerminal {
		terminal := terminalRejection{valid: true, generation: generation, seq: seq, base: s.sequence, reason: failure.Reason}
		if s.terminalRejection == terminal {
			return result
		}
		s.terminalRejection = terminal
	}
	result.Status = protocol.EncodeFrameRejected(generation, seq, s.sequence, failure.Reason, failure.Disposition)
	return result
}

// ValidateTheme checks every theme command in order; a frame containing a
// valid theme cannot conceal a second incomplete theme update.
func ValidateTheme(commands []protocol.Command) (found bool, missing []byte) {
	for _, command := range commands {
		if command.Kind == protocol.CommandChrome && command.Chrome.Opcode == generated.OPGuiTheme {
			found = true
			if missing = MissingThemeSlots(command.Chrome.Theme); len(missing) != 0 {
				return true, missing
			}
		}
	}
	return found, nil
}

// RowWork counts the candidate's actual splice work, including work before
// rejection. Whole-window resets and terminal composition are counted by TUI.
type RowWork struct {
	RowsFetched, RowChunksTouched int
}
