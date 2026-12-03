package drawerfollow

import (
	"math"
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
)

func TestCommitWaitsForLatestHoldAndConsumesResumeOnlyOnRelease(t *testing.T) {
	state := New(9, 40)
	_, state = state.NextHold()
	_, state = state.NextHold()

	for _, step := range []struct {
		name     string
		sequence uint32
		resume   uint32
		follow   uint8
		want     Decision
	}{
		{name: "stale resume after two holds", sequence: 9, resume: 41, follow: 1},
		{name: "first hold acknowledged", sequence: 10, resume: 41},
		{name: "second hold acknowledged", sequence: 11, resume: 41, want: Decision{Settled: true}},
		{name: "committed generation cannot release", sequence: 11, resume: 40, follow: 1, want: Decision{Settled: true}},
		{name: "matching resume releases", sequence: 11, resume: 41, follow: 1, want: Decision{Settled: true, Release: true}},
		{name: "repeated resume cannot release again", sequence: 11, resume: 41, follow: 1, want: Decision{Settled: true}},
	} {
		update := generated.GuiOutputDrawerFields{ScrollSequence: step.sequence, ResumeGeneration: step.resume, Follow: step.follow}
		if got := state.Commit(update); got != step.want {
			t.Errorf("%s: decision = %+v, want %+v", step.name, got, step.want)
		}
	}
}

func TestNextHoldSkipsZeroOnWrap(t *testing.T) {
	state := New(math.MaxUint32, math.MaxUint32)
	sequence, state := state.NextHold()
	if sequence != 1 {
		t.Fatalf("wrapped hold sequence = %d, want 1", sequence)
	}
	update := generated.GuiOutputDrawerFields{ScrollSequence: sequence, Follow: 1, ResumeGeneration: 0}
	if got := state.Commit(update); got != (Decision{Settled: true, Release: true}) {
		t.Fatalf("resume with wrapped generation and sequence: decision = %+v, want release", got)
	}
}
