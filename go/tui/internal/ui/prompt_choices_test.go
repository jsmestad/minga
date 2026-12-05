package ui

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/tui/internal/generated"
	"github.com/getminga/minga/go/tui/internal/protocol"
)

func promptChoiceFixture(generation uint32) protocol.Minibuffer {
	return protocol.Minibuffer{
		Visible: true, Mode: 10, Generation: generation,
		Prompt: "Private input: ", Input: "••••••", CursorPos: 6,
		Items: []protocol.MinibufferCandidate{
			{ID: "Submit", Label: "Submit", Annotation: "Enter"},
			{ID: "Cancel", Label: "Cancel", Annotation: "Escape"},
		},
	}
}

func renderPromptChoiceFixture(model *Model, mini protocol.Minibuffer) string {
	model.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: mini}
	model.layout = model.computeLayout()
	model.viewport.SetHeight(model.layout.body.Height)
	model.viewport.SetContent(model.content())
	return ansi.Strip(model.View().Content)
}

func TestPromptChoicesUseAuthoredMinibufferRowAtNarrowWidths(t *testing.T) {
	for _, width := range []int{2, 3, 8, 16, 17, 18, 24, 60, 80} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			model := New(uint16(width), 12, nil)
			mini := promptChoiceFixture(71)
			if width == 60 {
				mini.Prompt = "Rename workspace: "
				mini.Input = strings.Repeat("❤️", 20)
				mini.CursorPos = 40
			}
			rendered := renderPromptChoiceFixture(&model, mini)
			if model.layout.footer.Height != 2 {
				t.Fatal("prompt choices changed the BEAM-authored footer allocation")
			}
			if width >= 17 && width < 80 && (!strings.Contains(rendered, "[Submit]") || !strings.Contains(rendered, "[Cancel]")) {
				t.Fatal("prompt actions are not explicitly labeled")
			}
			if width == 80 && (!strings.Contains(rendered, "••••••") || !strings.Contains(rendered, "[Submit Enter] [Cancel Escape]")) {
				t.Fatal("wider prompt did not retain its masked input and both action shortcuts")
			}
			for _, item := range mini.Items {
				zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
				if zone.StartY != model.layout.footer.Y+1 || zone.EndY != zone.StartY || zone.StartX < 0 || zone.EndX >= width || zone.EndX < zone.StartX {
					t.Fatalf("choice hit region escaped the single minibuffer row: %+v", zone)
				}
				for _, x := range []int{zone.StartX, zone.EndX} {
					click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: x, Y: zone.StartY})
					packet, ok := model.semanticMousePacket(click)
					want := protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID))
					if !ok || !bytes.Equal(packet, want) {
						t.Fatalf("choice failed to echo its exact offered identity: %x, want %x", packet, want)
					}
				}
			}
			if packet, ok := model.promptChoiceMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: width, Y: model.layout.footer.Y + 1})); ok || packet != nil {
				t.Fatal("offscreen click activated a prompt choice")
			}
			if packet, ok := model.promptChoiceMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: 0, Y: model.layout.footer.Y})); ok || packet != nil {
				t.Fatal("status row activated a prompt choice")
			}
		})
	}
}

func TestReviewPromptFrameFitsTheScopeAndExactChoices(t *testing.T) {
	model := New(80, 24, nil)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
	mini := protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 71, CursorPos: 0xFFFF,
		Prompt: "Reject all 3 changes in 2 files from “Update project…”? Your edits stay.",
		Items: []protocol.MinibufferCandidate{
			{ID: "Yes", Label: "Yes", Annotation: "y"},
			{ID: "No", Label: "No", Annotation: "n / Esc"},
		},
	}
	shown := renderPromptChoiceFixture(&model, mini)
	if model.layout.footer.Height != 4 || !strings.Contains(shown, mini.Prompt) ||
		!strings.Contains(shown, "╭") || !strings.Contains(shown, "y Yes n / Esc No") {
		t.Fatalf("framed Review prompt lost the question or its keys: %q", shown)
	}
	for _, item := range mini.Items {
		zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
		if zone.StartY != model.layout.footer.Y+2 || zone.EndY != zone.StartY {
			t.Fatalf("Review choice escaped the bottom border: %+v", zone)
		}
		click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})
		presented, _ := model.presentedPromptReviewHandler()
		packet, ok := presented(click)
		want := protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID))
		if !ok || !bytes.Equal(packet, want) {
			t.Fatalf("Review choice sent %x, want %x", packet, want)
		}
	}
}

func TestReviewConfirmationShowsWholeKeepAllConsequenceAt80x24(t *testing.T) {
	model := New(80, 24, nil)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
	mini := protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 73, CursorPos: 0xFFFF,
		Prompt: "Keep all 3 changes in 2 files? Kept changes stay marked until your next commit.",
		Items: []protocol.MinibufferCandidate{
			{ID: "Yes", Label: "Yes", Annotation: "y"},
			{ID: "No", Label: "No", Annotation: "n / Esc"},
		},
	}
	shown := renderPromptChoiceFixture(&model, mini)
	lines := strings.Split(shown, "\n")
	if len(lines) != 24 || model.layout.footer.Height != 4 ||
		!strings.Contains(lines[20], "Keep all 3 changes in 2 files?") ||
		!strings.Contains(lines[21], "Kept changes stay marked until your next commit.") ||
		!strings.Contains(lines[22], "y Yes n / Esc No") {
		t.Fatalf("80×24 confirmation lost scope, consequence or choices:\n%s", shown)
	}
	presented, _ := model.presentedPromptReviewHandler()
	for _, item := range mini.Items {
		zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
		click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.EndX, Y: zone.StartY})
		packet, ok := presented(click)
		want := protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID))
		if !ok || !bytes.Equal(packet, want) {
			t.Fatalf("visible %s choice sent %x, want %x", item.ID, packet, want)
		}
	}
	if model.reviewConfirmationInput() == nil ||
		model.reviewConfirm.keys.capture(tea.KeyPressMsg{Code: 'y', Text: "y"}) != (presentedReviewChoice{73, "Yes"}) ||
		model.reviewConfirm.keys.capture(tea.KeyPressMsg{Code: 'n', Text: "n"}) != (presentedReviewChoice{73, "No"}) {
		t.Fatal("fully displayed question cannot be answered with its keys")
	}
}

func TestReviewConfirmationCarriesOnlyTheQuestionAcquiredBeforeInput(t *testing.T) {
	model := New(80, 24, nil)
	model.chrome[generated.OPGuiFocusOwner] = protocol.ChromePayload{FocusOwner: generated.GuiFocusOwnerFields{Surface: 7}}
	mini := protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 71, CursorPos: 0xFFFF,
		Prompt: "Reject 3 changes from one task?",
		Items:  []protocol.MinibufferCandidate{{ID: "Yes", Label: "Yes", Annotation: "y"}, {ID: "No", Label: "No", Annotation: "n"}},
	}
	renderPromptChoiceFixture(&model, mini)
	zone := waitForZone(t, model, zoneIDPromptChoice(71, "Yes"))
	oldMouse, _ := model.presentedPromptReviewHandler()
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})
	if model.reviewConfirmationInput() == nil {
		t.Fatal("the fully displayed question has no input binding")
	}
	oldKeys := model.reviewConfirm.keys
	yes := tea.KeyPressMsg{Code: 'y', Text: "y"}
	repeat := yes
	repeat.IsRepeat = true

	mini.Generation++
	mini.Prompt = strings.Repeat("Unseen", 40)
	if shown := renderPromptChoiceFixture(&model, mini); strings.Contains(shown, "y Yes") {
		t.Fatalf("clipped question still shows Yes: %q", shown)
	}
	model.reviewConfirmationInput()
	if got := model.reviewConfirm.keys.capture(yes); got != nil {
		t.Fatalf("clipped question authorized a write: %#v", got)
	}
	if got := oldKeys.capture(yes); got != (presentedReviewChoice{71, "Yes"}) {
		t.Fatalf("previously acquired key was rebound: %#v", got)
	}
	if got := oldKeys.capture(repeat); got != nil {
		t.Fatalf("held key became an answer: %#v", got)
	}
	want := protocol.EncodeGUISemanticItemActivate(4, 1, 71, []byte("Yes"))
	if got, ok := oldMouse(click); !ok || !bytes.Equal(got, want) {
		t.Fatalf("previously acquired pointer action was rebound: %x", got)
	}
}

func TestPromptChoicesFitUnequalLabels(t *testing.T) {
	for _, width := range []int{10, 80} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			model := New(uint16(width), 12, nil)
			mini := protocol.Minibuffer{
				Visible: true, Mode: 10, Generation: 71, CursorPos: 0xFFFF,
				Prompt: "Reject 3 changes from task plan-limit? Your edits stay.",
				Items: []protocol.MinibufferCandidate{
					{ID: "confirm", Label: "Yes", Annotation: "y"},
					{ID: "cancel", Label: "No", Annotation: "n / Esc"},
				},
			}
			rendered := renderPromptChoiceFixture(&model, mini)
			if width == 10 && !strings.Contains(rendered, "[Yes] [No]") {
				t.Fatalf("confirmation hid a choice despite having room: %q", rendered)
			}
			if width == 80 && (!strings.Contains(rendered, mini.Prompt) || !strings.Contains(rendered, "[Yes y] [No n / Esc]")) {
				t.Fatalf("confirmation omitted the full question or the choice shortcuts: %q", rendered)
			}
			for _, item := range mini.Items {
				zone := waitForZone(t, model, zoneIDPromptChoice(mini.Generation, item.ID))
				click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.EndX, Y: zone.StartY})
				packet, ok := model.semanticMousePacket(click)
				want := protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID))
				if !ok || !bytes.Equal(packet, want) {
					t.Fatalf("last visible cell did not activate %q: %x", item.Label, packet)
				}
			}
		})
	}
}

func TestFolderReviewShowsPathEndsAndAcceptsOnlyTheFlushedChoice(t *testing.T) {
	for _, width := range []int{20, 35, 40, 76} {
		t.Run(fmt.Sprint(width), func(t *testing.T) {
			out := make(chan []byte, 16)
			model := New(uint16(width), 12, out)
			filter := NewInputFilter()
			unreviewed := model.View()
			mini := promptChoiceFixture(102)
			mini.Prompt = "Confirm working folder: "
			mini.Input = `"/leading/` + strings.Repeat("long-directory-name/", 18) + `folder"`
			mini.CursorPos = uint16(len(mini.Input))
			mini.Items[0].ID, mini.Items[0].Label = "Confirm", "Confirm"
			enter := tea.KeyPressMsg{Code: tea.KeyEnter}
			if got := renderPromptChoiceFixture(&model, mini); !strings.Contains(got, `folder"`) {
				t.Fatalf("the path suffix is hidden: %q", got)
			}
			reviewed := model.View()
			updateFromPublishedView(model, unreviewed, filter.Filter(model, enter))
			if packets := drainOutboundPackets(out); len(packets) != 0 {
				t.Fatalf("unflushed Confirm accepted Return: %x", packets)
			}
			repeated := enter
			repeated.IsRepeat = true
			if filtered := filter.Filter(model, repeated); filtered != nil {
				t.Fatal("a held Enter was allowed to accept folder review")
			}
			previous := mini.Generation
			mini.Generation++
			mini.CursorPos = 0
			if got := renderPromptChoiceFixture(&model, mini); !strings.Contains(got, `"/leading/`) {
				t.Fatalf("moving to the start did not expose the prefix: %q", got)
			}
			updateFromPublishedView(model, reviewed, filter.Filter(model, enter))
			packets := drainOutboundPackets(out)
			if width == 20 {
				if len(packets) != 0 || strings.Contains(ansi.Strip(reviewed.Content), "[Confirm]") {
					t.Fatalf("a review without room for its path accepted Return: %x", packets)
				}
				return
			}
			want := protocol.EncodeGUISemanticItemActivate(4, 1, previous, []byte("Confirm"))
			if len(packets) != 1 || !bytes.Equal(packets[0], want) {
				t.Fatalf("Return sent %x, want the exact flushed offer %x", packets, want)
			}
		})
	}
}

func TestPromptChoiceZonesCannotRetargetIdenticalReplacementBeforeRedraw(t *testing.T) {
	model := New(80, 12, nil)
	original := promptChoiceFixture(71)
	renderPromptChoiceFixture(&model, original)
	zone := waitForZone(t, model, zoneIDPromptChoice(original.Generation, "Submit"))
	click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})

	replacement := promptChoiceFixture(72)
	model.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: replacement}
	if packet, ok := model.semanticMousePacket(click); ok || packet != nil {
		t.Fatal("retained old geometry activated an identical replacement before redraw")
	}
	renderPromptChoiceFixture(&model, replacement)
	packet, ok := model.semanticMousePacket(click)
	want := protocol.EncodeGUISemanticItemActivate(4, 1, 72, []byte("Submit"))
	if !ok || !bytes.Equal(packet, want) {
		t.Fatal("newly displayed prompt did not activate its own exact generation")
	}
}

func TestPromptChoiceRetainedZonesRejectClosedUnofferedAndNonPromptTargets(t *testing.T) {
	for _, kind := range []string{"closed", "unoffered", "command", "zero generation"} {
		t.Run(kind, func(t *testing.T) {
			model := New(80, 12, nil)
			mini := promptChoiceFixture(71)
			renderPromptChoiceFixture(&model, mini)
			zone := waitForZone(t, model, zoneIDPromptChoice(71, "Cancel"))
			click := tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX, Y: zone.StartY})
			switch kind {
			case "closed":
				mini.Visible = false
			case "unoffered":
				mini.Items = mini.Items[:1]
			case "command":
				mini.Mode = 0
			case "zero generation":
				mini.Generation = 0
			}
			model.chrome[generated.OPGuiMinibuffer] = protocol.ChromePayload{Mini: mini}
			if packet, ok := model.semanticMousePacket(click); ok || packet != nil {
				t.Fatalf("retained choice activated %s target", kind)
			}
		})
	}
}
