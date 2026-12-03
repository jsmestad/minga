// Package drawerfollow reconciles local output drawer holds with committed updates.
package drawerfollow

import "github.com/getminga/minga/go/tui/internal/generated"

// State tracks one drawer offer and stream. Replace it when either identity changes.
type State struct {
	sequence uint32
	resume   uint32
}

// New seeds the counters from the first committed update for a target.
func New(sequence, resume uint32) State {
	return State{sequence: sequence, resume: resume}
}

// NextHold proposes the next nonzero hold sequence. Install the returned state
// only after sending the hold successfully.
func (s State) NextHold() (uint32, State) {
	s.sequence++
	if s.sequence == 0 {
		s.sequence = 1
	}
	return s.sequence, s
}

// Decision tells the frontend whether the update acknowledges the latest hold
// and whether it releases the held viewport.
type Decision struct {
	Settled bool
	Release bool
}

// Commit reconciles an update for the current target. A resume generation is
// consumed only when it releases the viewport.
func (s *State) Commit(update generated.GuiOutputDrawerFields) Decision {
	if update.ScrollSequence != s.sequence {
		return Decision{}
	}
	if update.Follow == 0 || update.ResumeGeneration == s.resume {
		return Decision{Settled: true}
	}
	s.resume = update.ResumeGeneration
	return Decision{Settled: true, Release: true}
}
