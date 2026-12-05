package ui

import (
	"fmt"
	"slices"

	tea "charm.land/bubbletea/v2"
	renderframe "github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func (m *Model) applyCommands(commands []protocol.Command) tea.Cmd {
	var cmds []tea.Cmd
	for _, command := range commands {
		result := m.frames.Push(command)
		m.reportFrameResult(result)
		if result.Candidate != nil {
			m.commitFrame(result.Candidate)
		}
		if !result.Immediate {
			continue
		}
		switch command.Kind {
		case protocol.CommandProtocolError:
			m.protocolError = command.ProtocolError
			m.logToMessages(protocol.LogLevelErr, "Go TUI protocol error: %s", command.ProtocolError)
		case protocol.CommandAgentAlert:
			if command.AgentAlertNeedsYou {
				cmds = append(cmds, tea.Raw("\a"))
			}
		case protocol.CommandRendererShutdown:
			if m.farewell != nil {
				m.farewell.Store(true)
			}
			cmds = append(cmds, tea.Quit)
		default:
			m.applyMutation(command)
		}
	}
	return tea.Batch(cmds...)
}

func (m *Model) reportFrameResult(result renderframe.Result) {
	if result.Outcome != renderframe.NoOutcome {
		m.lastFrameOutcome = result.Outcome
	}
	if result.Status != nil {
		m.send(result.Status)
	}
	m.discardStagedTextPresentations(result.Discarded)
	if failure := result.Rejection; failure != nil {
		if failure.ProtocolError != "" {
			m.protocolError = failure.ProtocolError
		}
		// Only the typed status triggers recovery. Debounce diagnostics while
		// older frames drain from the stream.
		if !m.resyncPending {
			m.resyncPending = true
			m.logToMessages(protocol.LogLevelWarn, "Go TUI frame invalidated (%s), awaiting recovery from %d", failure.Description, m.frames.Sequence())
		}
	}
}

// commitFrame prepares terminal-specific surfaces before publishing any input
// or paint state. Only after the complete synchronous update does BEAM get an ack.
func (m *Model) commitFrame(candidate *renderframe.Candidate) {
	transcript, failure := m.prepareTranscriptPlan(candidate.Commands)
	if failure != transcriptApplied {
		m.reportFrameResult(m.frames.Reject(candidate, renderframe.Rejection{Reason: protocol.RejectTranscriptDesync, Description: fmt.Sprintf("transcript frame rejected: %s", failure)}))
		return
	}
	peek, failure := m.preparePeekTranscript(candidate.Commands, candidate.Keyframe)
	if failure != transcriptApplied {
		m.reportFrameResult(m.frames.Reject(candidate, renderframe.Rejection{Reason: protocol.RejectTranscriptDesync, Description: fmt.Sprintf("subagent transcript rejected: %s", failure)}))
		return
	}
	prepared := m.frames.Prepare(candidate)
	m.renderWork.rowsFetched += prepared.Work.RowsFetched
	m.renderWork.rowChunksTouched += prepared.Work.RowChunksTouched
	if prepared.Candidate == nil {
		m.reportFrameResult(prepared)
		return
	}

	if transcript != nil {
		transcript.commit()
	}
	m.commitPeekTranscript(peek)
	if candidate.Keyframe {
		delete(m.chrome, generated.OPGuiSubagentPeek)
		delete(m.chrome, generated.OPGuiActMenu)
		m.reconcilePeekMetadata(generated.GuiSubagentPeekFields{})
		m.retireMissingWindows(candidate.Snapshot.Windows)
		m.lineCache.reset()
		m.renderWork.fullResets++
	}

	previous := m.frames.Current()
	ack := m.frames.Commit(candidate)
	nextTextPresentations, unusedTextPresentations := stagedTextPresentations(candidate.Commands)
	for id, update := range candidate.Updates {
		before := m.foldBasis(previous, id)
		window := candidate.Snapshot.Windows[id]
		window.Scroll.ResetRequired = update.ScrollReset
		m.projectWindow(before, window, candidate.Snapshot.Rows[id])
		m.beginFoldMotion(before, window, !update.Replaced)
	}
	if len(candidate.Updates) > 0 {
		m.refreshCursorFromWindows()
	}
	resetOutput := candidate.Keyframe
	for _, staged := range candidate.Commands {
		if staged.Kind == protocol.CommandChrome && staged.Chrome.Opcode == generated.OPGuiOutputDrawer {
			if candidate.Keyframe && staged.Chrome.OutputDrawer.Offer != 0 && staged.Chrome.OutputDrawer.ReplaceRows == 0 {
				continue // A keyframe cannot extend the preceding row base.
			}
			resetOutput = false
		}
		switch staged.Kind {
		case protocol.CommandWindowDelta:
			m.renderWork.rowUpdates += len(staged.Window.RowSplices)
		case protocol.CommandWindowContent:
		default:
			m.applyMutation(staged)
		}
	}
	if resetOutput {
		m.output = outputDrawerState{}
	}
	if inputSeqCovers(candidate.InputSeq, m.completionPendingInputSeq) {
		m.completionPendingInputSeq = 0
		m.localPresentation.discardIdentity(presentationCompletion)
	}
	if inputSeqCovers(candidate.InputSeq, m.pickerPendingInputSeq) {
		m.pickerPendingInputSeq = 0
		m.localPresentation.discardIdentity(presentationPicker)
	}
	if component, _ := m.focusedComponent(); component == "act_menu" {
		m.localPresentation.discardIdentity(presentationPicker)
	}
	m.scrollAgentHelp(0)
	m.queueCommittedTextPresentations(nextTextPresentations, unusedTextPresentations)
	m.resyncPending = false
	m.lastFrameOutcome = renderframe.Applied
	m.latency.Resolve(candidate.InputSeq)
	m.send(ack)
}

func (m *Model) projectWindow(before foldBasis, window protocol.WindowContent, store renderframe.Rows) {
	previous := before.store
	if before.known && (previous.Mode() != store.Mode() || (store.Mode() == renderframe.Wrapped && !previous.SameRows(store))) {
		m.localPresentation.removeWindow(window.ID)
		m.lineCache.dropWindow(window.ID)
	}
	if m.foldMotion.animates(window.ID) && (!before.known || !previous.SameRows(store) ||
		previous.Hidden().Digest() != store.Hidden().Digest() || !sameScrollBasis(before.window, window)) {
		m.endFoldMotion()
	}
	if _, existed := slices.BinarySearch(m.windowOrder, window.ID); !existed {
		m.windowOrder = append(m.windowOrder, window.ID)
		slices.Sort(m.windowOrder)
	}
	m.reconcilePresentationScroll(window)
}

// prepareTranscriptPlan simulates every transcript command in arrival order.
// Its overlay contains only affected entries; all resident pages stay read-only.
func (m *Model) prepareTranscriptPlan(commands []protocol.Command) (*transcriptPlan, transcriptDropReason) {
	var plan *transcriptPlan
	for _, command := range commands {
		if command.Kind != protocol.CommandChrome || command.Chrome.Opcode != generated.OPGuiAgentTranscript {
			continue
		}
		if plan == nil {
			plan = m.transcript.prepare()
		}
		if reason := plan.apply(command.Chrome.AgentTranscript); reason != transcriptApplied {
			return nil, reason
		}
	}
	return plan, transcriptApplied
}
