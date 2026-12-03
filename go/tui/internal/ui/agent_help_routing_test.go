package ui

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/port"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func agentHelpRoutingModel(t *testing.T, width, height uint16) (Model, chan []byte) {
	t.Helper()
	out := make(chan []byte, 128)
	model := New(width, height, out)
	chat := protocol.AgentChat{Visible: true, Prompt: "ordinary draft", PromptVisibleRows: 1, InputFocused: true}
	model = commitPrompt(t, model, chat, decodedPromptCommand(t, promptRows(chat.Prompt), 0, 4, 0, 0, protocol.Selection{}), 900)
	messages := make([]protocol.AgentChatMessage, 64)
	for i := range messages {
		messages[i] = msg(uint32(i+1), fmt.Sprintf("Transcript line %02d", i))
	}
	model = commitAgentHelpRoutingFrame(t, model, false, focusOwnerCommand(0, 2), transcriptCommand(replaceFrame(1, messages...)))
	drainOutboundPackets(out)
	return model, out
}

func commitAgentHelpRoutingFrame(t *testing.T, model Model, helpVisible bool, commands ...protocol.Command) Model {
	t.Helper()
	body := model.layout.body
	col := (body.Width-1)/2 + 1
	layout := conversationPlacementCommand(model, uiRect{X: body.X + col, Y: body.Y, Width: body.Width - col, Height: body.Height})
	if helpVisible {
		// Help covers the focused conversation pane, not the neighboring source area.
		placement := layout.Chrome.Placements[0]
		placement.SurfaceID, placement.Z, placement.HitKind = surfaceIDAgentHelp, 300, 8
		layout.Chrome.Placements = append(layout.Chrome.Placements, placement)
	}
	seq := model.frames.Sequence() + 1
	frame := append([]protocol.Command{beginFrame(seq, model.frames.Sequence())}, commands...)
	frame = append(frame, agentHelpCommand(t, helpVisible, 64), layout, commitFrame(seq))
	updated, _ := model.Update(port.PacketMsg{Commands: frame})
	model = updated.(Model)
	if model.frames.Sequence() != seq {
		t.Fatalf("conversation Help frame %d rejected", seq)
	}
	return model
}

func TestAgentHelpWheelOverConversationScrollsHelpNotTheHiddenTranscript(t *testing.T) {
	t.Parallel()
	model, out := agentHelpRoutingModel(t, 140, 40)
	clickControl := func(zoneID, command string) {
		t.Helper()
		view := model.View()
		zone := waitForZone(t, model, zoneID)
		updated, _ := updateFromPublishedView(model, view, clickAt(zone))
		model = updated.(Model)
		want := protocol.EncodeGUIExecuteCommand(command)
		if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], want) {
			t.Fatalf("%s click sent %x, want %x", command, packets, want)
		}
	}

	before := model.View()
	if text := ansi.Strip(before.Content); before.Cursor == nil || !strings.Contains(text, "ordinary draft") || !strings.Contains(text, "Transcript line 63") {
		t.Fatalf("conversation did not show the draft and newest transcript line before Help:\n%s", text)
	}
	clickControl(zoneIDAgentHeaderHelp, "agent_toggle_help")
	model = commitAgentHelpRoutingFrame(t, model, true)
	help, ok := model.activeAgentHelpRect()
	if !ok {
		t.Fatal("committed Help did not cover the conversation")
	}
	updated, _ := model.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyEnd}))
	model = updated.(Model)
	if text := ansi.Strip(model.View().Content); !strings.Contains(text, "Binding 63") || strings.Contains(text, "ordinary draft") {
		t.Fatalf("final Help page did not cover the conversation before the wheel gesture:\n%s", text)
	}
	drainOutboundPackets(out)
	for range 10 {
		updated, _ = model.Update(tea.MouseWheelMsg(tea.Mouse{X: help.X + help.Width - 2, Y: help.Y + 4, Button: tea.MouseWheelUp}))
		model = updated.(Model)
	}
	if text := ansi.Strip(model.View().Content); strings.Contains(text, "Binding 63") || !strings.Contains(text, "Binding 20") {
		t.Fatalf("wheel over the conversation did not reveal an earlier Help page:\n%s", text)
	}
	if packets := drainOutboundPackets(out); len(packets) != 0 {
		t.Fatalf("Help wheel escaped as hidden transcript input: %x", packets)
	}

	clickControl(zoneIDAgentHelpClose, "agent_dismiss_help")
	model = commitAgentHelpRoutingFrame(t, model, false)
	after := model.View()
	if text := ansi.Strip(after.Content); !strings.Contains(text, "ordinary draft") || !strings.Contains(text, "Transcript line 63") {
		t.Fatalf("closing Help did not reveal the original draft and transcript position:\n%s", text)
	}
	if after.Cursor == nil || after.Cursor.X != before.Cursor.X || after.Cursor.Y != before.Cursor.Y {
		t.Fatalf("closing Help moved the draft caret: %+v -> %+v", before.Cursor, after.Cursor)
	}
}

func TestCapturedDragReleaseReachesItsOwnerInsideHelp(t *testing.T) {
	t.Parallel()
	model, out := agentHelpRoutingModel(t, 80, 24)
	model = commitAgentHelpRoutingFrame(t, model, false, protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiFileTree,
		Tree: protocol.FileTree{Visible: true, Generation: 7, Width: 30, Rows: []protocol.FileTreeRow{
			{ID: "/p/src", Path: "src", PathHash: 0x11111111, Name: "src", Directory: true},
			{ID: "/p/a.ex", Path: "a.ex", PathHash: 0x22222222, Name: "a.ex"},
		}},
	}})
	model = commitAgentHelpRoutingFrame(t, model, true)
	shown := model.View()
	origin := waitForZone(t, model, zoneIDFileTreeRow(1))
	target := waitForZone(t, model, zoneIDFileTreeRow(0))
	model = updateSidebarPointer(model, shown, clickAt(origin))
	if model.mouseDrag == nil {
		t.Fatal("row press did not acquire drag ownership before entering Help")
	}
	drainOutboundPackets(out)
	help, ok := model.activeAgentHelpRect()
	if !ok {
		t.Fatal("committed Help did not cover the conversation")
	}
	x, y := help.X+2, help.Y+3
	updated, _ := model.Update(tea.MouseMotionMsg(tea.Mouse{X: x, Y: y, Button: tea.MouseLeft}))
	model = updated.(Model)
	updated, _ = model.Update(tea.MouseReleaseMsg(tea.Mouse{X: x, Y: y, Button: tea.MouseLeft}))
	model = updated.(Model)
	if model.mouseDrag != nil {
		t.Fatal("Help swallowed the captured drag's release")
	}
	updated, _ = model.Update(tea.MouseReleaseMsg(tea.Mouse{X: target.StartX + 1, Y: target.StartY, Button: tea.MouseRight}))
	model = updated.(Model)
	for _, packet := range drainOutboundPackets(out) {
		if len(packet) > 1 && packet[0] == generated.OPGuiAction && packet[1] == generated.GUIActionFileTreeDrop {
			t.Fatal("a later right release dropped the already-released row")
		}
	}
}
