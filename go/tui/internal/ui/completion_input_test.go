package ui

import (
	"bytes"
	"slices"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/port"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func TestCompletionEnterUsesPreviewOnlyWithPredictableInput(t *testing.T) {
	ctrlN := tea.KeyPressMsg(tea.Key{Code: 'n', Mod: tea.ModCtrl})
	escape := tea.KeyPressMsg(tea.Key{Code: tea.KeyEsc})
	down := tea.KeyPressMsg(tea.Key{Code: tea.KeyDown})
	up := tea.KeyPressMsg(tea.Key{Code: tea.KeyUp})
	enter := tea.KeyPressMsg(tea.Key{Code: tea.KeyEnter})
	ack := func(frameSeq, inputSeq uint32) port.PacketMsg {
		commit := commitFrame(frameSeq)
		commit.InputSeq = inputSeq
		selection := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
			Opcode:              generated.OPGuiCompletionSelection,
			CompletionSelection: protocol.CompletionSelection{Generation: 7, SelectedID: "completion-1"},
		}}
		return port.PacketMsg{Commands: []protocol.Command{beginFrame(frameSeq, frameSeq-1), selection, commit}}
	}
	activate := func(item string) []byte {
		return protocol.EncodeGUISemanticItemActivate(byte(presentationCompletion), 1, 7, []byte(item))
	}
	first := protocol.EncodeKeyPress('n', protocol.ModCtrl, 1)
	cancel := protocol.EncodeKeyPress(27, 0, 2)
	for _, test := range []struct {
		name string
		msgs []tea.Msg
		want [][]byte
	}{
		{
			name: "immediate activation without waiting for the navigation receipt",
			msgs: []tea.Msg{ctrlN, enter},
			want: [][]byte{first, activate("completion-1")},
		},
		{
			name: "Escape then Enter before the close frame",
			msgs: []tea.Msg{ctrlN, escape, enter},
			want: [][]byte{first, cancel, protocol.EncodeKeyPress(13, 0, 3)},
		},
		{
			name: "an older receipt cannot rearm navigation or Enter",
			msgs: []tea.Msg{ctrlN, escape, ack(2, 1), down, ack(3, 2), up, enter},
			want: [][]byte{
				first, cancel, protocol.EncodeFrameApplied(1, 2), protocol.EncodeKeyPress(arrowDown, 0, 3),
				protocol.EncodeFrameApplied(1, 3), protocol.EncodeKeyPress(arrowUp, 0, 4), protocol.EncodeKeyPress(13, 0, 5),
			},
		},
		{
			name: "a current receipt for typed input restores prediction",
			msgs: []tea.Msg{ctrlN, tea.KeyPressMsg(tea.Key{Code: 'c', Text: "c"}), down, ack(2, 3), down, enter},
			want: [][]byte{
				first, protocol.EncodeKeyPress('c', 0, 2), protocol.EncodeKeyPress(arrowDown, 0, 3),
				protocol.EncodeFrameApplied(1, 2), protocol.EncodeKeyPress(arrowDown, 0, 4), activate("completion-2"),
			},
		},
		{
			name: "a receipt predating bracketed paste cannot rearm navigation",
			msgs: []tea.Msg{ctrlN, tea.PasteMsg{Content: "ca"}, ack(2, 1), down, enter},
			want: [][]byte{
				first, protocol.EncodePaste("ca"), protocol.EncodeFrameApplied(1, 2),
				protocol.EncodeKeyPress(arrowDown, 0, 2), protocol.EncodeKeyPress(13, 0, 3),
			},
		},
		{
			name: "multi-rune key text also sends unsequenced paste",
			msgs: []tea.Msg{ctrlN, tea.KeyPressMsg(tea.Key{Code: tea.KeyExtended, Text: "ca"}), ack(2, 1), down, enter},
			want: [][]byte{
				first, protocol.EncodePaste("ca"), protocol.EncodeFrameApplied(1, 2),
				protocol.EncodeKeyPress(arrowDown, 0, 3), protocol.EncodeKeyPress(13, 0, 4),
			},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			out := make(chan []byte, 16)
			completion := protocol.Command{Kind: protocol.CommandChrome, Chrome: completionChrome(3, 0)}
			model := applyTo(t, New(80, 24, out), frame(completion, focusOwnerCommand(0, 9))...)
			drainOutboundPackets(out)

			for _, msg := range test.msgs {
				updated, _ := model.Update(msg)
				model = updated.(Model)
			}
			if got := drainOutboundPackets(out); !slices.EqualFunc(got, test.want, bytes.Equal) {
				t.Fatalf("outbound packets\n got %x\nwant %x", got, test.want)
			}
		})
	}
}
