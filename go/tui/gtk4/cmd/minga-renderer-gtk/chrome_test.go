package main

import (
	"testing"

	"github.com/getminga/minga/go/tui/internal/frame"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestPickerFullPayloadSupersedesNarrowSelection(t *testing.T) {
	var f frontend
	full := func(selected uint16, revision uint32) protocol.ChromePayload {
		return protocol.ChromePayload{Opcode: generated.OPGuiPicker, Picker: protocol.Picker{
			Visible: true, Generation: 7, ListRevision: revision, Selected: selected,
			Items: []protocol.PickerItem{{ActivationID: 51}, {ActivationID: 97}, {ActivationID: 14}},
		}}
	}
	narrow := func(generation, id uint32) protocol.ChromePayload {
		return protocol.ChromePayload{
			Opcode:          generated.OPGuiPickerSelection,
			PickerSelection: protocol.PickerSelection{Generation: generation, SelectedID: id},
		}
	}
	commit := func(keyframe bool, wantID uint32, chrome ...protocol.ChromePayload) {
		t.Helper()
		candidate := frame.Candidate{Keyframe: keyframe}
		for _, payload := range chrome {
			candidate.Commands = append(candidate.Commands, protocol.Command{Kind: protocol.CommandChrome, Chrome: payload})
		}
		next, err := f.prepareScene(&candidate)
		if err != nil {
			t.Fatal(err)
		}
		f.scene = next
		picker := next.chrome[generated.OPGuiPicker].Picker
		if got := picker.Items[picker.Selected].ActivationID; got != wantID {
			t.Fatalf("visible selection is ID %d, want %d", got, wantID)
		}
	}
	commit(true, 97, full(1, 1))
	commit(false, 14, narrow(7, 14))
	commit(false, 51, full(0, 2))
	commit(false, 51, narrow(6, 14), narrow(7, 99))
	commit(false, 97, narrow(7, 14), full(1, 3))
	commit(false, 14, full(0, 4), narrow(7, 14))
}

func TestPickerWindowKeepsLateSelectionVisibleWithGroupedHeaders(t *testing.T) {
	items := []protocol.PickerItem{
		{Group: "Other"},
		{Group: "Changed", Subgroup: "Task A"},
		{Group: "Changed", Subgroup: "Task A"},
		{Group: "Changed", Subgroup: "Task B"},
		{Group: "Changed", Subgroup: "Task B"},
		{Group: "Recent", Subgroup: "Task B"},
	}
	for _, tc := range []struct {
		name                     string
		selected, budget         int
		wantStart, wantEnd, rows int
		wantHeaders              bool
	}{
		{"selection scrolls past the first group", 4, 4, 3, 5, 4, true},
		{"shorter window repeats both headings", 4, 3, 4, 5, 3, true},
		{"single row keeps the selection instead of headings", 4, 1, 4, 5, 1, false},
		{"subgroup repeats under a different group", 5, 7, 3, 6, 7, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			start, end, rows, headers := pickerWindow(items, tc.selected, tc.budget)
			if start != tc.wantStart || end != tc.wantEnd || rows != tc.rows || headers != tc.wantHeaders {
				t.Fatalf("viewport [%d,%d) is %d slots with headers=%v; want [%d,%d), %d slots with headers=%v",
					start, end, rows, headers, tc.wantStart, tc.wantEnd, tc.rows, tc.wantHeaders)
			}
		})
	}
}

func TestPickerTopKeepsNativeRowsAboveFooter(t *testing.T) {
	const bottom, height = 140, 112
	if got := pickerTop(98, bottom, height); got != 28 {
		t.Fatalf("picker at %d clips behind its footer; want 28", got)
	}
	if got := pickerTop(16, bottom, height); got != 16 {
		t.Fatalf("picker moved from an anchor that already fits: %d", got)
	}
}
