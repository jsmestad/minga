package ui

import (
	"testing"
	"time"
)

// noEnvironment is a getenv for a shell that sets nothing, so a test does not depend on the developer's environment.
func noEnvironment(string) string { return "" }

// animatedModel returns a model whose motion is on, whatever the environment running the test holds.
func animatedModel(width, height uint16) Model {
	return newModel(width, height, nil, nil, noEnvironment)
}

// withoutMotion returns a model whose user asked for reduced motion, for tests about committed frames.
func withoutMotion(model Model) Model {
	model.motion.reduced = true
	return model
}

// motionEpoch is the start of every run in these tests.
var motionEpoch = time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)

// runFrames starts a run at motionEpoch and delivers its ticks every interval until it ends. It returns the progress
// each frame shows, the frame that starts the run first, and when the run ended.
func runFrames(t *testing.T, interval time.Duration) ([]float64, time.Duration) {
	t.Helper()
	clock := newMotionClock(noEnvironment)
	run := clock.start(motionEpoch)
	frames := []float64{run.progress.value()}
	elapsed := time.Duration(0)
	for run.animating() {
		if elapsed += interval; elapsed > time.Second {
			t.Fatal("the run never ended")
		}
		if !run.receive(motionTickMsg{generation: run.generation}, motionEpoch.Add(elapsed)) {
			t.Fatal("the run refused its own tick")
		}
		frames = append(frames, run.progress.value())
	}
	return frames, elapsed
}

func TestMotionRunOnTimeStepsTheSpringOnceAFrameWithoutOvershoot(t *testing.T) {
	frames, ended := runFrames(t, motionFrame)
	// The reference: the spring stepped once per frame time, as when every tick arrives on time.
	position, velocity := 0.0, 0.0
	for i, value := range frames[:len(frames)-1] {
		position, velocity = motionSpring.Update(position, velocity, 1)
		if value != position || value >= 1 || (i > 0 && value <= frames[i-1]) {
			t.Fatalf("frame %d is %.4f; want the spring's %.4f, rising and below the end (%v)", i+1, value, position, frames)
		}
	}
	if last := frames[len(frames)-1]; last != 1 {
		t.Fatalf("the run ended at %.4f; want exactly 1", last)
	}
	// Frame 1 shows when the run starts, so the 9th frame is 8 ticks, 133 ms, later.
	if len(frames) != 9 || ended != 8*motionFrame {
		t.Fatalf("the run settled on frame %d after %v; want frame 9 after %v (%v)", len(frames), ended, 8*motionFrame, frames)
	}
}

func TestMotionRunFollowsTheClockWhenTicksArriveLate(t *testing.T) {
	onTime, onTimeEnd := runFrames(t, motionFrame)
	late, lateEnd := runFrames(t, 50*time.Millisecond)
	// A tick 50 ms after the start shows what the on-time tick of the same moment showed, and the run ends at the
	// first tick after the on-time run settled.
	if len(late) >= len(onTime) {
		t.Fatalf("late ticks took %d frames; want fewer than the %d on-time frames", len(late), len(onTime))
	}
	if lateEnd < onTimeEnd || lateEnd >= onTimeEnd+50*time.Millisecond {
		t.Fatalf("late ticks ended the run after %v; want the first tick at or after %v", lateEnd, onTimeEnd)
	}
	for i, value := range late[1 : len(late)-1] {
		elapsed := time.Duration(i+1) * 50 * time.Millisecond
		if want := onTime[int(elapsed/motionFrame)]; value != want {
			t.Fatalf("the tick at %v shows %.4f; want %.4f, the on-time frame of that moment", elapsed, value, want)
		}
	}
}

func TestMotionRunThatMissesItsTicksEndsOnTheNextOnePastTheLimit(t *testing.T) {
	clock := newMotionClock(noEnvironment)
	run := clock.start(motionEpoch)
	if !run.receive(motionTickMsg{generation: run.generation}, motionEpoch.Add(motionLimit+time.Millisecond)) {
		t.Fatal("the run refused its own tick")
	}
	if run.animating() || run.progress != motionEnd {
		t.Fatalf("after a stall past the limit the run is %+v; want it ended at 1", run.progress)
	}
	// A spring that would never settle by itself still ends at the limit.
	stuck := motionProgress{position: -1e6}
	if got := stuck.after(motionLimit); got != motionEnd {
		t.Fatalf("at the limit an unsettled run is %+v; want it ended at 1", got)
	}
	if got := stuck.after(motionLimit - motionFrame); got.done {
		t.Fatal("an unsettled run ended before the limit")
	}
}

func TestMotionClockTicksOnlyWhileARunMoves(t *testing.T) {
	clock := newMotionClock(noEnvironment)
	var idle motionRun
	if clock.schedule(&idle) != nil {
		t.Fatal("a clock with no run scheduled a tick")
	}
	run := clock.start(motionEpoch)
	if clock.schedule(&run) == nil {
		t.Fatal("a moving run got no tick")
	}
	if clock.schedule(&run) != nil {
		t.Fatal("a run with a tick pending got a second one")
	}
	next := clock.start(motionEpoch)
	if run.receive(motionTickMsg{generation: next.generation}, motionEpoch.Add(motionFrame)) {
		t.Fatal("a run took a tick that belongs to another run")
	}
	run.receive(motionTickMsg{generation: run.generation}, motionEpoch.Add(motionLimit))
	if clock.schedule(&run) != nil {
		t.Fatal("an ended run scheduled a tick")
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
		run := clock.start(motionEpoch)
		if run.animating() || run.progress.value() != 1 || clock.schedule(&run) != nil {
			t.Errorf("%s=%q: a run started at %+v; want the final value with no tick", reduceMotionEnv, value, run)
		}
	}
}

func TestModelReadsReducedMotionOnlyFromTheEnvironmentItIsGiven(t *testing.T) {
	if !animatedModel(80, 24).motion.enabled() {
		t.Fatal("a model built with an empty environment has motion off")
	}
	reduced := newModel(80, 24, nil, nil, func(name string) string {
		if name == reduceMotionEnv {
			return "1"
		}
		return ""
	})
	if reduced.motion.enabled() {
		t.Fatalf("a model built with %s=1 has motion on", reduceMotionEnv)
	}
}
