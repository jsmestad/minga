package ui

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/port"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func sourceToolMessageForTest() protocol.AgentChatMessage {
	return protocol.AgentChatMessage{
		ID: 0xFE100029, Kind: agentKindTool, Name: "edit_file", Status: 1, State: 6, Collapsed: true,
		Step: "Edited", Summary: "lib/review.txt", Result: "Hidden details",
		SourceLink: &protocol.AgentTranscriptSourceLink{
			Offer: [16]byte{0xA9, 0, 0x97, 0x88, 0xF1, 0, 0x11, 0x5C, 0, 8, 0, 2, 0x7F, 0x80, 0, 0xF2},
			Label: "review.txt",
		},
		RetainedOutputOffer: [16]byte{0xFF, 3, 0, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2, 0x81, 3},
	}
}

func TestAgentSourceLinkPaintedHitAtConversationSizes(t *testing.T) {
	for _, size := range []struct{ width, height int }{{80, 24}, {120, 40}} {
		for _, collapsed := range []bool{false, true} {
			for _, kind := range []byte{agentKindTool, agentKindStyledTool} {
				t.Run(fmt.Sprintf("%dx%d/collapsed=%v/kind=%x", size.width, size.height, collapsed, kind), func(t *testing.T) {
					message := sourceToolMessageForTest()
					message.Collapsed, message.Kind = collapsed, kind
					if kind == agentKindStyledTool {
						message.StyledLines = []protocol.AgentStyledLine{{{Text: message.Result, FG: 0x98BE65}}}
					}
					out := make(chan []byte, 32)
					model := offeredToolModelForTest(t, size.width, size.height, out, message)
					view := model.View()
					screen := ansi.Strip(view.Content)
					if !strings.Contains(screen, "Edited review.txt") || strings.Count(screen, "review.txt") != 1 || !strings.Contains(screen, "[Read retained output]") || strings.Contains(screen, message.Result) == collapsed {
						t.Fatalf("source or retained output missing, duplicated or collapsed incorrectly:\n%s", screen)
					}
					if strings.Contains(view.Content, "\x1b]8;") {
						t.Fatal("a semantic file link must not publish an OSC8 hyperlink")
					}
					click := folderRecoveryClickForTest(t, screen, message.SourceLink.Label)
					cells := lipgloss.NewCanvas(size.width, size.height).Compose(lipgloss.NewLayer(view.Content))
					for col := click.X - 1; col <= click.X+displayWidth(message.SourceLink.Label); col++ {
						cell := cells.CellAt(col, click.Y)
						wantUnderline := col >= click.X && col < click.X+displayWidth(message.SourceLink.Label)
						if cell == nil || (cell.Style.Underline != uv.UnderlineStyleNone) != wantUnderline {
							t.Fatalf("incorrect underline at (%d,%d): %+v", col, click.Y, cell)
						}
					}
					wantSource := append([]byte{generated.OPGuiAction, 0x81, 0xFE, 0x10, 0, 0x29}, message.SourceLink.Offer[:]...)
					wantOutput := protocol.EncodeGUIAgentReadRetainedOutput(message.ID, message.RetainedOutputOffer)
					last := click
					last.X += displayWidth(message.SourceLink.Label) - 1
					for _, tc := range []struct {
						click tea.MouseClickMsg
						want  []byte
					}{{click, wantSource}, {last, wantSource}, {folderRecoveryClickForTest(t, screen, "[Read retained output]"), wantOutput}} {
						drainOutboundPackets(out)
						view.OnMouse(tc.click)
						updated, _ := model.Update(tc.click)
						model = updated.(Model)
						assertPacketCount(t, drainOutboundPackets(out), tc.want, 1)
					}
					for _, col := range []int{click.X - 1, click.X + displayWidth(message.SourceLink.Label)} {
						outside := click
						outside.X = col
						view.OnMouse(outside)
						if hit := model.presentedClick.take(); hit.claimed {
							t.Fatalf("non-label cell claimed a source offer: %x", hit.packet)
						}
					}
				})
			}
		}
	}
}

func TestAgentSourceLinkClipsHitToPaintedFilename(t *testing.T) {
	message := sourceToolMessageForTest()
	message.SourceLink.Label = "改revision-with-a-long-name.txt"
	message.RetainedOutputOffer = [16]byte{}
	out := make(chan []byte, 32)
	model := offeredToolModelForTest(t, 22, 24, out, message)
	view := model.View()
	screen := ansi.Strip(view.Content)
	click := folderRecoveryClickForTest(t, screen, "Edited ")
	click.X += displayWidth("Edited ")
	row := strings.Split(screen, "\n")[click.Y]
	_, tail, _ := strings.Cut(row, "Edited ")
	painted := strings.TrimSpace(tail)
	if painted == "" || painted == message.SourceLink.Label || !strings.HasPrefix(message.SourceLink.Label, painted) {
		t.Fatalf("fixture did not clip the filename: %q", row)
	}
	last := click
	last.X += displayWidth(painted) - 1
	view.OnMouse(last)
	if hit := model.presentedClick.take(); !hit.claimed || !bytes.Equal(hit.packet, protocol.EncodeGUIAgentOpenTranscriptSource(message.ID, message.SourceLink.Offer)) {
		t.Fatalf("clipped filename lost its painted hit: %x", hit.packet)
	}
	last.X++
	view.OnMouse(last)
	if hit := model.presentedClick.take(); hit.claimed {
		t.Fatalf("space beyond the clipped filename claimed an offer: %x", hit.packet)
	}
}

func TestAgentSourceLinkFlushedViewKeepsDisplayedOffers(t *testing.T) {
	message := sourceToolMessageForTest()
	out := make(chan []byte, 32)
	model := offeredToolModelForTest(t, 80, 24, out, message)
	old := model.View()
	screen := ansi.Strip(old.Content)
	sourceClick := folderRecoveryClickForTest(t, screen, message.SourceLink.Label)
	outputClick := folderRecoveryClickForTest(t, screen, "[Read retained output]")
	oldSource, oldOutput := message.SourceLink.Offer, message.RetainedOutputOffer
	newSource := *message.SourceLink
	newSource.Offer[15] ^= 0xFF
	message.SourceLink = &newSource
	message.RetainedOutputOffer[15] ^= 0xFF
	updated, _ := model.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(2, 1), transcriptCommand(appendFrame(1, 0, 2, message)), commitFrame(2),
	}})
	model = updated.(Model)
	current := model.View()
	if ansi.Strip(old.Content) != ansi.Strip(current.Content) || old.Content == current.Content {
		t.Fatal("an offer-only replacement must also change the published pointer witness")
	}
	for _, frame := range []struct {
		view           tea.View
		source, output [16]byte
	}{{old, oldSource, oldOutput}, {current, newSource.Offer, message.RetainedOutputOffer}} {
		for _, tc := range []struct {
			click tea.MouseClickMsg
			want  []byte
		}{{sourceClick, protocol.EncodeGUIAgentOpenTranscriptSource(message.ID, frame.source)}, {outputClick, protocol.EncodeGUIAgentReadRetainedOutput(message.ID, frame.output)}} {
			drainOutboundPackets(out)
			frame.view.OnMouse(tc.click)
			updated, _ := model.Update(tc.click)
			model = updated.(Model)
			assertPacketCount(t, drainOutboundPackets(out), tc.want, 1)
		}
	}
	// No current-zone fallback is allowed when the last flushed view had no link.
	message.SourceLink = nil
	updated, _ = model.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(3, 2), transcriptCommand(appendFrame(1, 0, 2, message)), commitFrame(3),
	}})
	model = updated.(Model)
	unlinked := model.View()
	message.SourceLink = &newSource
	updated, _ = model.Update(port.PacketMsg{Commands: []protocol.Command{
		beginFrame(4, 3), transcriptCommand(appendFrame(1, 0, 2, message)), commitFrame(4),
	}})
	model = updated.(Model)
	model.View()
	drainOutboundPackets(out)
	unlinked.OnMouse(sourceClick)
	model.Update(sourceClick)
	assertPacketCount(t, drainOutboundPackets(out), protocol.EncodeGUIAgentOpenTranscriptSource(message.ID, newSource.Offer), 0)
}
