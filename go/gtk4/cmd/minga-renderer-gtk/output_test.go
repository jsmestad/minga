package main

import (
	"testing"

	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestOutputViewportRemainsOnSecondHoldThroughEarlierReplies(t *testing.T) {
	const fit = 2
	p := generated.GuiOutputDrawerFields{Offer: 71, StreamInstance: 4, Follow: 1, ReplaceRows: 1, ResumeGeneration: 10, ScrollSequence: 7, Rows: []generated.OutputDrawerRow{{ID: 1}, {ID: 2}, {ID: 3}, {ID: 4}, {ID: 5}}}
	drawer, err := (outputState{}).prepare(p, fit)
	if err != nil {
		t.Fatal(err)
	}
	_, drawer.follow = drawer.follow.NextHold()
	_, drawer.follow = drawer.follow.NextHold()
	drawer.anchor = 2
	for _, update := range []struct {
		seq    uint32
		follow uint8
	}{{7, 1}, {8, 0}, {9, 0}, {9, 1}} {
		p.ScrollSequence, p.Follow = update.seq, update.follow
		p.ResumeGeneration = 11
		p.ReplaceRows, p.Rows, p.FirstRetainedID = 0, nil, 2
		drawer, err = drawer.prepare(p, fit)
		if err != nil {
			t.Fatal(err)
		}
		want := uint32(2)
		if update.seq == 9 && update.follow != 0 {
			want = 4
		}
		if got := drawer.Rows[drawer.start(fit)].ID; got != want {
			t.Fatalf("sequence %d, following = %d: first row %d, want %d", update.seq, update.follow, got, want)
		}
	}
}

func TestOutputHoldDoesNotAdvanceOnFailedSendOrChangedOffer(t *testing.T) {
	current := generated.GuiOutputDrawerFields{Offer: 71, StreamInstance: 4, Follow: 1, ReplaceRows: 1, AnchorID: 0, ScrollSequence: 7, Rows: []generated.OutputDrawerRow{{ID: 1}, {ID: 2}, {ID: 3}}}
	drawer, err := (outputState{}).prepare(current, 2)
	if err != nil {
		t.Fatal(err)
	}
	sends := 0
	f := &frontend{scene: scene{output: drawer}, send: func([]byte) bool { sends++; return false }}
	f.outputAction(drawer.target(), protocol.OutputScrolledAway, 1)
	if f.scene.output.anchor != 0 || sends != 1 {
		t.Fatal("failed send moved the viewport")
	}
	if seq, _ := f.scene.output.follow.NextHold(); seq != 8 {
		t.Fatalf("failed send advanced the sequence to %d", seq)
	}
	current.Offer++
	f.scene.output, err = f.scene.output.prepare(current, 2)
	if err != nil {
		t.Fatal(err)
	}
	f.outputAction(drawer.target(), protocol.OutputScrolledAway, 1)
	if f.scene.output.anchor != 0 || sends != 1 {
		t.Fatal("old offer acted on its replacement")
	}
}
