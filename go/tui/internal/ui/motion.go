package ui

import (
	"math"
	"strings"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/harmonica"
)

// Motion is the one place the terminal decides how things move. Every animation in this package goes through it:
// a run drives a progress value from 0 to 1 on a critically damped spring, ticks at a fixed frame rate only while it
// moves, ends when the spring has settled or after a fixed number of frames, and does not move at all when the user
// asked for reduced motion. What the progress means (rows shown, a colour blend) belongs to the surface that owns
// the run; nothing here knows about folds or any other surface.
//
// The animation is a presentation transform: it is local, discardable, and never changes what the BEAM committed.
// A surface ends its run the moment an authoritative update or user input reaches it, and paints the final state.

const (
	// motionFPS is the frame rate of every run.
	motionFPS = 60
	// motionFrame is the time between two frames of a run.
	motionFrame = time.Second / motionFPS
	// motionAngularFrequency (radians per second) sets the speed of the spring. With a damping ratio of 1 the spring
	// covers 99% of the distance in 7.2 / 48 s, so a run settles on its 9th frame, 133 ms after its first.
	motionAngularFrequency = 48.0
	// motionDampingRatio 1 is a critically damped spring: the fastest approach that never overshoots or bounces.
	motionDampingRatio = 1.0
	// A run has settled when it is within motionSettleDistance of the end and moves slower than motionSettleSpeed
	// (progress per second). Both are below what a cell or an 8-bit colour channel can show.
	motionSettleDistance = 0.01
	motionSettleSpeed    = 0.5
	// motionMaxFrames ends a run that has not settled, so no run can tick for longer than half a second.
	motionMaxFrames = 30
	// reduceMotionEnv turns every animation off when it holds a truthy value ("1", "true", "yes" or "on").
	reduceMotionEnv = "MINGA_REDUCE_MOTION"
)

// motionSpring is the spring every run shares; harmonica computes its coefficients once for the frame time.
var motionSpring = harmonica.NewSpring(harmonica.FPS(motionFPS), motionAngularFrequency, motionDampingRatio)

// motionProgress is one run's position on the spring, from 0 at its start to exactly 1 once it has settled.
type motionProgress struct {
	position, velocity float64
	frames             int
	done               bool
}

// advance moves the progress one frame along the spring. A settled progress stays where it is.
func (p motionProgress) advance() motionProgress {
	if p.done {
		return p
	}
	p.position, p.velocity = motionSpring.Update(p.position, p.velocity, 1)
	p.frames++
	settled := 1-p.position < motionSettleDistance && math.Abs(p.velocity) < motionSettleSpeed
	if settled || p.frames >= motionMaxFrames {
		p.position, p.velocity, p.done = 1, 0, true
	}
	return p
}

// value is the progress from 0 to 1.
func (p motionProgress) value() float64 { return p.position }

// motionRun is one animation: its progress and the bookkeeping of its frame ticks.
// The zero run is not animating.
type motionRun struct {
	generation uint64
	progress   motionProgress
	ticking    bool
}

// animating reports whether the run still moves.
func (r motionRun) animating() bool { return r.generation != 0 && !r.progress.done }

// receive takes a frame tick. It advances the run and returns true only when the tick belongs to this run, so a
// tick left over from an interrupted run cannot drive the next one.
func (r *motionRun) receive(msg motionTickMsg) bool {
	if r.generation == 0 || msg.generation != r.generation {
		return false
	}
	r.ticking = false
	r.progress = r.progress.advance()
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

// start begins a run and takes its first step at once, so the frame that starts a run already differs from the
// state before it. Under reduced motion the run has already settled.
func (c *motionClock) start() motionRun {
	c.runs++
	run := motionRun{generation: c.runs}
	if c.reduced {
		run.progress = motionProgress{position: 1, done: true}
		return run
	}
	run.progress = run.progress.advance()
	return run
}

// schedule returns the next frame tick for a run that still moves and has none pending, and nil otherwise, so a
// clock never ticks while nothing animates.
func (c motionClock) schedule(run *motionRun) tea.Cmd {
	if !run.animating() || run.ticking {
		return nil
	}
	run.ticking = true
	generation := run.generation
	return tea.Tick(motionFrame, func(time.Time) tea.Msg { return motionTickMsg{generation: generation} })
}
