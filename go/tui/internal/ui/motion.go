package ui

import (
	"math"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/harmonica"
)

// Motion is the one place the terminal decides how things move. New animation in this package goes through it (the agent's working mark and the feedback ticks predate it and read only its reduced-motion switch, see #4554):
// a run drives a progress value from 0 to 1 on a critically damped spring, ticks at a fixed frame rate only while it
// moves, follows the wall clock rather than the number of ticks it receives, ends when the spring has settled or a
// fixed time after it started, and does not move at all when the user asked for reduced motion. What the progress
// means (rows shown, a colour blend) belongs to the surface that owns the run; nothing here knows about folds or any
// other surface.
//
// The animation is a presentation transform: it is local, discardable, and never changes what the BEAM committed.
// A surface ends its run the moment an authoritative update or user input reaches it, and paints the final state.

const (
	// motionFPS is the frame rate of every run.
	motionFPS = 60
	// motionFrame is the time between two frames of a run, and the time one spring step covers.
	motionFrame = time.Second / motionFPS
	// motionAngularFrequency (radians per second) sets the speed of the spring. With a damping ratio of 1 the spring
	// covers 99% of the distance in 7.2 / 48 s, so a run settles on its 9th step, 133 ms after it starts.
	motionAngularFrequency = 48.0
	// motionDampingRatio 1 is a critically damped spring: the fastest approach that never overshoots or bounces.
	motionDampingRatio = 1.0
	// A run has settled when it is within motionSettleDistance of the end and moves slower than motionSettleSpeed
	// (progress per second). Both are below what a cell or an 8-bit colour channel can show.
	motionSettleDistance = 0.01
	motionSettleSpeed    = 0.5
	// motionLimit ends a run that has not settled this long after it started, whatever its spring says. A run that
	// settles takes 133 ms, so only a terminal that stalls meets the limit, and its next tick shows the end.
	motionLimit = 300 * time.Millisecond
	// reduceMotionEnv turns every animation off when it holds a truthy value ("1", "true", "yes" or "on").
	reduceMotionEnv = "MINGA_REDUCE_MOTION"
)

// motionSpring is the spring every run shares; harmonica computes its coefficients once for the frame time.
var motionSpring = harmonica.NewSpring(harmonica.FPS(motionFPS), motionAngularFrequency, motionDampingRatio)

// motionProgress is one run's position on the spring, from 0 at its start to exactly 1 once it has ended.
type motionProgress struct {
	position, velocity float64
	// steps is how many frame times of the spring the progress has taken.
	steps int
	done  bool
}

// motionEnd is the progress of a run that has ended: exactly 1, at rest.
var motionEnd = motionProgress{position: 1, done: true}

// after returns the progress a run has made elapsed after it started. The run takes one spring step when it starts
// and one more for every whole frame time since, so a late tick catches up and an early one waits. Past motionLimit
// the run has ended.
func (p motionProgress) after(elapsed time.Duration) motionProgress {
	if elapsed >= motionLimit {
		return motionEnd
	}
	for steps := 1 + int(elapsed/motionFrame); !p.done && p.steps < steps; {
		p = p.step()
	}
	return p
}

// step moves the progress one frame time along the spring, and ends it once it has settled.
func (p motionProgress) step() motionProgress {
	p.position, p.velocity = motionSpring.Update(p.position, p.velocity, 1)
	p.steps++
	if 1-p.position < motionSettleDistance && math.Abs(p.velocity) < motionSettleSpeed {
		return motionEnd
	}
	return p
}

// value is the progress from 0 to 1.
func (p motionProgress) value() float64 { return p.position }

// motionRun is one animation: when it started, its progress, and the bookkeeping of its frame ticks.
// The zero run is not animating.
type motionRun struct {
	generation uint64
	started    time.Time
	progress   motionProgress
	ticking    bool
}

// animating reports whether the run still moves.
func (r motionRun) animating() bool { return r.generation != 0 && !r.progress.done }

// receive takes a frame tick at now. It moves the run to where the time since its start puts it, and returns true
// only when the tick belongs to this run, so a tick left over from an interrupted run cannot drive the next one.
func (r *motionRun) receive(msg motionTickMsg, now time.Time) bool {
	if r.generation == 0 || msg.generation != r.generation {
		return false
	}
	r.ticking = false
	r.progress = r.progress.after(now.Sub(r.started))
	return true
}

// motionTickMsg is one frame tick of the run with the same generation.
type motionTickMsg struct{ generation uint64 }

// motionClock starts runs and schedules their ticks. It holds the user's reduced-motion choice, the only source of
// that choice in the terminal frontend.
type motionClock struct {
	reduced bool
	runs    uint64
}

// newMotionClock reads the reduced-motion choice from the environment once, at startup.
func newMotionClock(getenv func(string) string) motionClock {
	return motionClock{reduced: truthy(getenv(reduceMotionEnv))}
}

func truthy(value string) bool {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "1", "true", "yes", "on":
		return true
	}
	return false
}

// enabled reports whether anything may move. A surface that finds motion off shows its final state at once.
func (c motionClock) enabled() bool { return !c.reduced }

// start begins a run at now and takes its first step at once, so the frame that starts a run already differs from
// the state before it. Under reduced motion the run has already ended.
func (c *motionClock) start(now time.Time) motionRun {
	c.runs++
	run := motionRun{generation: c.runs, started: now}
	if c.reduced {
		run.progress = motionEnd
		return run
	}
	run.progress = run.progress.after(0)
	return run
}

// schedule returns the next frame tick for a run that still moves and has none pending, and nil otherwise, so a
// clock never ticks while nothing animates. A tick that arrives late does not slow the run: receive catches it up.
func (c motionClock) schedule(run *motionRun) tea.Cmd {
	if !run.animating() || run.ticking {
		return nil
	}
	run.ticking = true
	generation := run.generation
	return tea.Tick(motionFrame, func(time.Time) tea.Msg { return motionTickMsg{generation: generation} })
}
