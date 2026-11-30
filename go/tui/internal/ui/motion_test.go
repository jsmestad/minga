package ui

import (
	"testing"
)

// withoutMotion returns a model whose user asked for reduced motion, for tests about committed frames.
func withoutMotion(model Model) Model {
	model.motion.reduced = true
	return model
}

func TestMotionRunSettlesOnASpringWithoutOvershootWithinItsFrameCap(t *testing.T) {
	clock := newMotionClock(func(string) string { return "" })
	run := clock.start()
	previous := 0.0
	frames := []float64{}
	for run.animating() {
		value := run.progress.value()
		if value <= previous || value >= 1 {
			t.Fatalf("frame %d is %.4f after %.4f; want a rise that stays below the end until it settles", len(frames)+1, value, previous)
		}
		frames, previous = append(frames, value), value
		if len(frames) > motionMaxFrames {
			t.Fatal("the run outlived its frame cap")
		}
		if !run.receive(motionTickMsg{generation: run.generation}) {
			t.Fatal("the run refused its own tick")
		}
	}
	if run.progress.value() != 1 || run.progress.velocity != 0 {
		t.Fatalf("a settled run is at %.4f moving %.4f; want exactly 1 at rest", run.progress.value(), run.progress.velocity)
	}
	// Frame 1 shows when the run starts, so the 9th frame is 8 ticks, 133 ms, later.
	if settled := len(frames) + 1; settled != 9 {
		t.Fatalf("the run settled on frame %d; want 9 (%v)", settled, frames)
	}
}

func TestMotionFrameCapEndsARunThatNeverSettles(t *testing.T) {
	progress := motionProgress{position: -1e6}
	for range motionMaxFrames {
		progress = progress.advance()
	}
	if !progress.done || progress.value() != 1 {
		t.Fatalf("after %d frames the run is %+v; want it ended at 1", motionMaxFrames, progress)
	}
}

func TestMotionClockTicksOnlyWhileARunMoves(t *testing.T) {
	clock := newMotionClock(func(string) string { return "" })
	var idle motionRun
	if clock.schedule(&idle) != nil {
		t.Fatal("a clock with no run scheduled a tick")
	}
	run := clock.start()
	if clock.schedule(&run) == nil {
		t.Fatal("a moving run got no tick")
	}
	if clock.schedule(&run) != nil {
		t.Fatal("a run with a tick pending got a second one")
	}
	next := clock.start()
	if run.receive(motionTickMsg{generation: next.generation}) {
		t.Fatal("a run took a tick that belongs to another run")
	}
	for run.animating() {
		run.receive(motionTickMsg{generation: run.generation})
	}
	if clock.schedule(&run) != nil {
		t.Fatal("a settled run scheduled a tick")
	}
}

func TestReducedMotionEndsEveryRunAtOnce(t *testing.T) {
	for value, reduced := range map[string]bool{"": false, "0": false, "false": false, "off": false, "1": true, "true": true, "Yes": true, " on ": true} {
		clock := newMotionClock(func(name string) string {
			if name != reduceMotionEnv {
				t.Fatalf("the clock read %s", name)
			}
			return value
		})
		if clock.enabled() == reduced {
			t.Errorf("%s=%q: motion enabled %t, want %t", reduceMotionEnv, value, clock.enabled(), !reduced)
		}
		if !reduced {
			continue
		}
		run := clock.start()
		if run.animating() || run.progress.value() != 1 || clock.schedule(&run) != nil {
			t.Errorf("%s=%q: a run started at %+v; want the final value with no tick", reduceMotionEnv, value, run)
		}
	}
}
