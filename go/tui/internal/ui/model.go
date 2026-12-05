package ui

import (
	"fmt"
	"os"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"charm.land/bubbles/v2/viewport"
	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/colorprofile"
	"github.com/charmbracelet/x/ansi"
	renderframe "github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/tui/internal/latency"
	"github.com/getminga/minga/go/tui/internal/terminal"
)

const (
	arrowLeft   rune = 57350
	arrowRight  rune = 57351
	arrowUp     rune = 57352
	arrowDown   rune = 57353
	homeKeyCode rune = 57360
	endKeyCode  rune = 57361
	pageUp      rune = 57362
	pageDown    rune = 57363
)

type Model struct {
	width  int
	height int
	out    chan<- []byte
	done   <-chan struct{}
	// farewell records that the BEAM ended the session in order (renderer_shutdown), so the process says
	// goodbye after the terminal is restored. Every copy of the model shares it.
	farewell *atomic.Bool
	// capabilities is what this frontend knows about its host terminal. It drives the frontend's fallbacks and is what the BEAM is told.
	capabilities terminal.Capabilities
	colorProfile colorprofile.Profile
	// reportedCapabilities is the value the BEAM was last told, so an unchanged value is not sent again.
	reportedCapabilities terminal.Capabilities
	// termcapQueries are the terminfo capabilities Init asks the terminal for. They are set from the environment,
	// because one terminal must not be asked at all.
	termcapQueries []string
	// terminalInBackground is true while the terminal reported that its window lost the focus. Borders dim then.
	// A terminal that reports nothing is treated as focused.
	terminalInBackground bool
	viewport             viewport.Model
	// fittedBody holds the body lines the last compose produced already fitted to the terminal width, or nil when the
	// body came from a surface that does not fit its lines (agent chat, launchpad). View shows them directly.
	fittedBody         []string
	zones              *zoneManager
	presentedClick     *presentedMouseClick
	tasksKeyboard      *tasksKeyboardPresentation
	gitStatusHits      *gitStatusHits
	gitHitRevision     uint64
	reviewHitRevision  uint64
	actMenuHitRevision uint64
	gutterHitRevision  uint64
	gutterHits         []gutterActHit
	frames             renderframe.State
	windowOrder        []uint16
	chrome             map[byte]protocol.ChromePayload
	activePalette      palette
	themeApplied       bool
	indentGuides       map[uint16]protocol.IndentGuides
	cursorRow          uint16
	cursorCol          uint16
	cursorShape        byte
	title              string
	bg                 uint32
	cursorlineChrome   protocol.CursorlineChrome
	pendingClipboard   string
	// protocolError holds the reason from a protocol_error (0x18) command. The
	// BEAM emits it when this frontend's handshake protocol_version does not
	// match the BEAM's, so the frontend never reaches ready. While set, the UI
	// renders a blocking full-screen error surface that takes precedence over
	// normal content instead of showing a blank screen (ticket #2237).
	protocolError string
	// extensionRuntimes holds the most recent gui_extension_runtime (0xA3)
	// envelope per extension id, mirroring the macOS registry that routes
	// payloads by extension id (FrontendExtensionRuntime.swift:26). No
	// in-tree extension registers a terminal renderer yet, so the payload is
	// opaque: we store it keyed by extension id and surface a diagnostic line
	// (footerLines) so the envelope is consumed rather than silently dropped.
	// Once an extension ships a terminal runtime decoder, it reads from here.
	extensionRuntimes map[string]protocol.ExtensionRuntimePayload
	output            outputDrawerState
	// timelineFirstPath is a discardable reading anchor in the BEAM-ordered file list.
	// New offers and review-status changes never select or reveal a file.
	timelineFirstPath string
	agentHelpScroll   int
	agent             agentPanel
	feedback          feedbackState
	now               func() time.Time
	// latency records end-to-end keystroke-to-write samples (ticket #2215).
	// It is a pointer so the recorder persists across value-copied Model
	// updates. hudVisible toggles the on-screen p50/p99 overlay at runtime.
	latency    *latency.Recorder
	hudVisible bool
	// lineCache memoizes composed window body lines so a window-content delta
	// whose rows are mostly refs reuses cached lines instead of recomposing the
	// whole body every frame (#2288). It is a pointer so it persists across the
	// value-copied Model the Update loop produces (same lifetime trick as
	// latency). Structural commands, resize, and keyframe resync clear it; see
	// invalidateLineCache and the keyframe reset in commitStaging.
	lineCache *lineCache
	// renderWork records production mutation and compose operations for the
	// deterministic complexity gate. Pointer lifetime follows lineCache.
	renderWork *renderWorkCollector
	// mouseDrag tracks an in-progress press-drag over a draggable chrome zone
	// (a tab or a file-tree row), so a release over a different target can emit
	// a tab_reorder or file_tree_drop gui_action (ticket #2229, AC3). It is nil
	// when no draggable press is active.
	mouseDrag *chromeDrag
	// textDrag preserves the pane that owned a body-text press. Drag and release
	// stay attached to that pane even when the pointer crosses another split.
	textDrag *editorTextDrag
	// textPresentations are the immutable presentation identities backing the
	// exact committed model used for input during this Update cycle.
	textPresentations              map[uint16]uint64
	pendingTextPresentations       map[uint16]uint64
	pendingTextPresentationCommit  bool
	pendingTextPresentationDiscard map[textPresentationRef]struct{}
	// layout caches the spatial arrangement of every top-level region (header,
	// body, footer, left pane) for the current frame. It is the single source
	// of truth for region positions, replacing the old renderedHeaderHeight
	// cache. Recomputed whenever inputs change: applied commands (chrome) and
	// resize (width/height).
	layout       uiLayout
	reportedGrid gridSize
	// resyncPending is set when the model rejected a transaction. It drives a
	// subtle footer indicator while the BEAM performs typed-status recovery, and
	// clears when a valid commit applies.
	resyncPending bool
	// modelineHoverSegment is the 1-based index of the modeline segment under the pointer, 0 for none: a local hover preview whose text is read from the current segments.
	modelineHoverSegment int
	// lastFrameOutcome is set by the production transaction gate itself. Corpus
	// tests observe it after submission; they never infer or pre-populate status.
	lastFrameOutcome renderframe.Outcome
	// surfacePlacements is the BEAM's per-frame rect+z list from gui_surface_layout.
	// The BEAM hit-tests these rects in primary-grid coordinates. The frontend
	// translates them to screen coordinates for compositing and pointer input.
	surfacePlacements []generated.SurfacePlacement
	localPresentation localPresentation
	// motion starts animations and schedules their frames; it holds the reduced-motion choice.
	motion motionClock
	// foldMotion is the running fold reveal, if any: a discardable presentation over the committed store.
	foldMotion                 foldMotion
	completionPendingInputSeq  uint32
	completionAwaitingSequence bool
	pickerPendingInputSeq      uint32
	pickerAwaitingPaste        bool // Paste has no sequence; fence the next accepted key instead.
	// lastPickerFit is the picker row fit last sent to the BEAM, so each picker reports once and again only when its rows change.
	lastPickerFit protocol.PickerFit
	// transcript is the resident agent-chat transcript store (#2654). It folds
	// gui_agent_transcript (0x86) frames and owns the local message anchor + pin
	// flag so j/k/wheel repaint the transcript same-frame from local data. It is
	// a pointer so it persists across the value-copied Update loop (same lifetime
	// trick as lineCache/latency).
	transcript *residentTranscript
	// transcriptRenderer owns the bounded, disposable styled-row cache for the
	// resident transcript. It never owns semantic messages or scroll state.
	transcriptRenderer *agentTranscriptRenderer
	peekTranscript     *residentTranscript
	peekRenderer       *agentTranscriptRenderer
	peekToken          string
	peekSteps          map[uint32]generated.SubagentPeekStep
	peekSelected       string
	peekBriefOffset    int
	peekResultOffset   int

	peekHitRevision uint64
	queueScroll     agentQueueScroll
	queueViewport   agentQueueViewport
}

func New(width, height uint16, out chan<- []byte) Model {
	return NewWithTransport(width, height, out, nil)
}

func NewWithTransport(width, height uint16, out chan<- []byte, done <-chan struct{}) Model {
	return newModel(width, height, out, done, os.Getenv)
}

// newModel builds a model that reads its environment-backed choices, such as reduced motion, through getenv.
func newModel(width, height uint16, out chan<- []byte, done <-chan struct{}, getenv func(string) string) Model {
	vp := viewport.New(viewport.WithWidth(int(width)), viewport.WithHeight(1))
	m := Model{
		width:                          int(width),
		height:                         int(height),
		out:                            out,
		done:                           done,
		capabilities:                   terminal.NewCapabilities(),
		reportedCapabilities:           terminal.NewCapabilities(),
		viewport:                       vp,
		zones:                          newZoneManager(),
		presentedClick:                 &presentedMouseClick{},
		tasksKeyboard:                  &tasksKeyboardPresentation{},
		frames:                         renderframe.New(),
		chrome:                         map[byte]protocol.ChromePayload{},
		activePalette:                  bootstrapPalette(),
		indentGuides:                   map[uint16]protocol.IndentGuides{},
		extensionRuntimes:              map[string]protocol.ExtensionRuntimePayload{},
		latency:                        latency.New(),
		hudVisible:                     latencyHUDEnvEnabled(),
		lineCache:                      newLineCache(),
		renderWork:                     &renderWorkCollector{},
		localPresentation:              newLocalPresentation(),
		motion:                         newMotionClock(getenv),
		textPresentations:              map[uint16]uint64{},
		pendingTextPresentationDiscard: map[textPresentationRef]struct{}{},
		transcript:                     newResidentTranscript(),
		transcriptRenderer:             newAgentTranscriptRenderer(),
		now:                            time.Now,
		farewell:                       &atomic.Bool{},
	}
	// Seed the layout so the first mouse event lands in the correct
	// region before the first BEAM frame arrives.
	m.layout = m.computeLayout()
	m.reportedGrid = m.layout.gridSize()
	m.viewport.SetHeight(m.layout.body.Height)
	return m
}

// FarewellRequested reports whether the BEAM ended the session in order, so the farewell is printed
// after Bubble Tea restores the terminal and stays in the scrollback.
func (m Model) FarewellRequested() bool {
	return m.farewell != nil && m.farewell.Load()
}

// ReadyPacket reports the initial primary grid, before any BEAM chrome arrives.
func (m Model) ReadyPacket() []byte {
	size := m.layout.gridSize()
	return protocol.EncodeReady(size.cols, size.rows)
}

// WithTerminalEnvironment settles the features the terminal is known to have from the variables it sets.
// The renderer calls it once with the process environment; tests leave it out so they do not depend on the shell they run in.
func (m Model) WithTerminalEnvironment(getenv func(string) string) Model {
	m.capabilities = m.capabilities.WithEnvironment(getenv)
	m.termcapQueries = terminal.TermcapQueries(getenv)
	return m
}

// WithTerminalOverrides applies the features the user forced on or off (terminal.OverridesVariable) and returns one
// message for every entry it could not use. The renderer calls it before WithTerminalEnvironment, so nothing the
// frontend works out by itself replaces the user's choice.
func (m Model) WithTerminalOverrides(value string) (Model, []string) {
	capabilities, problems := m.capabilities.WithOverrides(value)
	m.capabilities = capabilities
	return m, problems
}

// ForcedColorProfile returns the colour profile the program must use because the user forced true colour on or off,
// given the profile detection would choose. Forced on is true colour. Forced off caps the detected profile at 256
// colours: a terminal with 16 colours or none keeps what it has.
// Without an override Bubble Tea detects the profile itself, and the report follows what it finds.
func (m Model) ForcedColorProfile(detected colorprofile.Profile) (colorprofile.Profile, bool) {
	forced, on := m.capabilities.Forced(generated.TerminalFeatureTrueColor)
	if !forced {
		return colorprofile.Unknown, false
	}
	if on {
		return colorprofile.TrueColor, true
	}
	if detected < colorprofile.ANSI256 {
		return detected, true
	}
	return colorprofile.ANSI256, true
}

// TerminalReportPacket reports what is known about the host terminal before it has answered anything: a feature is
// pending unless the terminal is a known one that is taken to have it. It follows the ready packet, so the BEAM knows
// from the start that this frontend has a host terminal.
func (m Model) TerminalReportPacket() []byte {
	return terminal.EncodeTerminalReport(m.capabilities)
}

func (m *Model) reportGridResize() {
	size := m.layout.gridSize()
	if size != m.reportedGrid && m.send(protocol.EncodeResize(size.cols, size.rows)) {
		m.reportedGrid = size
	}
}

func (m Model) currentTime() time.Time {
	if m.now != nil {
		return m.now()
	}
	return time.Now()
}

// latencyHUDEnvEnabled reports whether MINGA_LATENCY_HUD requests the overlay on
// at startup. Any non-empty value other than "0"/"false" enables it.
func latencyHUDEnvEnabled() bool {
	switch os.Getenv("MINGA_LATENCY_HUD") {
	case "", "0", "false", "no":
		return false
	default:
		return true
	}
}

type agentAnimationTickMsg struct{}

// Init starts capability detection. Bubble Tea asks the terminal for its colour profile, its keyboard enhancements
// and synchronized output on its own. Asked for here are focus reporting and, where the terminal can be asked safely,
// the terminfo capabilities for styled and coloured underlines. The timeout settles whatever the terminal never answers.
func (m Model) Init() tea.Cmd {
	cmds := []tea.Cmd{tea.Raw(ansi.RequestModeFocusEvent)}
	for _, capability := range m.termcapQueries {
		cmds = append(cmds, tea.RequestCapability(capability))
	}
	return tea.Batch(append(cmds,
		tea.Tick(terminal.DetectionTimeout, func(time.Time) tea.Msg { return capabilityTimeoutMsg{} }),
	)...)
}

// capabilityTimeoutMsg ends the wait for the terminal's answers to capability queries.
type capabilityTimeoutMsg struct{}

// observeTerminal records what a terminal message says about the terminal's features and where the terminal is,
// and tells the BEAM. It never consumes the message.
//
// The terminal's answers arrive one by one right after the start. They are collected, and the report goes out once:
// when the last answer is in, or when the timeout settles the rest. A later change (a first focus event from a
// terminal that answered no query) is reported when it happens.
func (m *Model) observeTerminal(msg tea.Msg) {
	before, wasInBackground := m.capabilities, m.terminalInBackground
	switch msg := msg.(type) {
	case tea.FocusMsg:
		m.send(protocol.EncodeFrontendForeground(true))
		m.capabilities.Resolve(generated.TerminalFeatureFocusReporting, true)
		m.terminalInBackground = false
	case tea.BlurMsg:
		m.send(protocol.EncodeFrontendForeground(false))
		m.capabilities.Resolve(generated.TerminalFeatureFocusReporting, true)
		m.terminalInBackground = true
	case tea.KeyboardEnhancementsMsg:
		m.capabilities.Resolve(generated.TerminalFeatureKittyKeyboard, msg.SupportsKeyDisambiguation())
	case tea.ColorProfileMsg:
		m.colorProfile = msg.Profile
		m.capabilities.Resolve(generated.TerminalFeatureTrueColor, msg.Profile == colorprofile.TrueColor)
	case tea.ModeReportMsg:
		// A mode the terminal knows but has permanently off cannot be used, so it counts as absent.
		usable := !msg.Value.IsNotRecognized() && !msg.Value.IsPermanentlyReset()
		switch msg.Mode {
		case ansi.ModeFocusEvent:
			m.capabilities.Resolve(generated.TerminalFeatureFocusReporting, usable)
		case ansi.ModeSynchronizedOutput:
			m.capabilities.Resolve(generated.TerminalFeatureSynchronizedOutput, usable)
		}
	case tea.CapabilityMsg:
		m.capabilities.ObserveTermcap(msg.Content)
	case capabilityTimeoutMsg:
		m.capabilities.Expire()
	default:
		return
	}
	// What is drawn depends on the terminal's features and on where the terminal is, so lines composed before the
	// change are stale.
	if m.capabilities != before || m.terminalInBackground != wasInBackground {
		m.lineCache.reset()
	}
	if m.capabilities != m.reportedCapabilities && !m.capabilities.Pending() && m.send(terminal.EncodeTerminalReport(m.capabilities)) {
		m.reportedCapabilities = m.capabilities
	}
}

func agentAnimationTick() tea.Cmd {
	return tea.Tick(180*time.Millisecond, func(time.Time) tea.Msg {
		return agentAnimationTickMsg{}
	})
}

func (m Model) Update(msg tea.Msg) (tea.Model, tea.Cmd) {
	msg = normalizeTerminalInput(msg)
	m.pendingClipboard = ""
	previousProfile := m.colorProfile
	m.observeTerminal(msg)
	m.endFoldMotionForInput(msg)
	var cmd tea.Cmd
	transitionNow := time.Time{}
	switch msg := msg.(type) {
	case tea.ColorProfileMsg:
		if previousProfile != colorprofile.Unknown && previousProfile != m.colorProfile {
			// Bubble Tea compares cells before mapping their colors, so an unchanged cell still needs repainting.
			cmd = tea.ClearScreen
		}
	case tea.WindowSizeMsg:
		m.width = msg.Width
		m.height = msg.Height
		// Resize is a structural change: every cached line was composed at the
		// old width, so drop the cache and take the full composition path
		// (#2288 AC 2). The context fingerprint would catch the width change on
		// its own, but resetting here keeps the cache from holding stale lines
		// for the old geometry.
		m.lineCache.reset()
		m.layout = m.computeLayout()
		m.fitOutputDrawer()
		m.reportGridResize()
	case presentedTasksKey:
		m.endFoldMotionForInput(msg.key)
		key := msg.key.Key()
		cp, mods, ordinary := keyIdentity(key)
		switch {
		case msg.menu && msg.offer != 0 && ordinary:
			m.sendSemanticInput(protocol.EncodeGUIActMenuKey(msg.offer, uint32(cp), mods, msg.targetVisible))
		case msg.menu && msg.offer != 0 && key.Text != "":
			m.sendSemanticInput(protocol.EncodeGUIActMenuFilterText(msg.offer, key.Text))
		case !msg.menu && ordinary:
			m.sendSemanticInput(protocol.EncodeGUITasksDrawerKey(uint32(cp), mods, msg.offer, msg.targetVisible))
		}
	case presentedTasksPaste:
		if msg.offer != 0 && msg.text != "" {
			m.sendSemanticInput(protocol.EncodeGUIActMenuFilterText(msg.offer, msg.text))
		}
	case tea.KeyPressMsg:
		component, _ := m.focusedComponent()
		if component == "agent_queue" || component == "act_menu" {
			if packet, ok := keyPacket(msg, m.latency.Stamp()); ok {
				m.send(packet)
			}
			break
		}
		if m.toggleHUD(msg) {
			break
		}
		if m.presentAgentHelpKey(msg, component) {
			// Presentation scrolling does not change input ownership; the canonical encoder still forwards supported keys to the BEAM's Help handler.
			seq := m.latency.Stamp()
			if packet, ok := keyPacket(msg, seq); ok {
				m.send(packet)
			}
			break
		}
		if packet, handled := m.localPreviewActivationPacket(msg, component); handled {
			m.sendSemanticInput(packet)
			break
		}
		if chat, ok := m.agentChat(); ok && component == "agent" {
			if pane, focused := m.focusedSubagentPeek(); focused {
				if pane.Flags&peekEditing == 0 && m.peekTranscript != nil {
					if rows, scroll := agentTranscriptScrollRows(msg, int(pane.PeekRect.Height)); scroll {
						m.peekTranscript.scrollBy(rows)
					}
				}
				if packet, sent := keyPacket(msg, m.latency.Stamp()); sent {
					m.send(packet)
				}
				break
			}
			if packet, handled := m.peekParentKey(chat, msg); handled {
				if packet != nil {
					m.send(packet)
				}
				break
			}
			if packet, handled := m.agent.handleKey(chat, m.transcript, msg); handled {
				m.send(packet)
				break
			}
		}
		// Local transcript scroll (#2654): when the agent chat owns the view and
		// its composer is not capturing keys, a nav key adjusts the resident scroll
		// offset and repaints same-frame. The key is still forwarded so the BEAM's
		// authoritative scroll/pin state stays in sync (it just no longer gates the
		// paint).
		if component == "agent" {
			m.queueAgentTranscriptScroll(msg)
		}
		// Stamp the latency correlation sequence (ticket #2215) before
		// encoding so the resulting frame's commit_frame resolves the sample.
		seq := m.latency.Stamp()
		chat, _ := m.agentChat()
		packet, encoded := keyPacket(msg, seq, chat.DraftAttachmentOffer)
		sent := encoded && m.send(packet)
		if sent && (component == "completion" || m.completionInputPending()) {
			m.previewCompletionKey(msg, packet, seq, component == "completion")
		}
		switch component {
		case "picker":
			if sent {
				m.previewPickerNavigation(packet, seq)
			}
		case "file_tree":
			m.previewFileTreeNavigation(msg)
		case "empty_state":
			m.previewEmptyStateNavigation(msg)
		}
	case tea.PasteMsg:
		if m.send(pastePacket(msg)) {
			component, _ := m.focusedComponent()
			if component == "completion" || m.completionInputPending() {
				m.fenceCompletionPaste()
			}
			if component == "picker" {
				m.pickerAwaitingPaste = true
				m.localPresentation.discardIdentity(presentationPicker)
			}
		}
	case tea.MouseMsg:
		if isPromptReviewReturn(msg) {
			claim := m.presentedClick.take()
			if claim.claimed && claim.epoch != nil && !claim.publicationChanged() {
				m.sendSemanticInput(claim.packet)
			}
			break
		}
		if _, motion := msg.(tea.MouseMotionMsg); motion && msg.Mouse().Button == tea.MouseNone {
			m.modelineHoverSegment = m.modelineSegmentUnder(msg)
		}
		if m.textDrag != nil && isEditorTextDragContinuation(msg) {
			updated, packet, handled := m.handleEditorTextMouse(msg)
			m = updated
			if packet != nil {
				m.send(packet)
			}
			if handled {
				m.presentedClick.take()
				break
			}
		}
		if m.presentedClick.openSidebarHit && (m.actMenu().Visible == 1 || m.pickerVisible() || m.whichKeyVisible()) {
			// Do not open or drop a file behind a newly committed modal that has not been painted yet.
			m.presentedClick.take()
			m.mouseDrag = nil
			break
		}
		if m.mouseDrag != nil && isChromeDragContinuation(msg) {
			updated, packet, _ := m.handleChromeDrag(msg)
			m = updated
			m.presentedClick.take()
			if packet != nil {
				m.send(packet)
			}
			break
		}
		hit := m.presentedClick.take()
		click, press := msg.(tea.MouseClickMsg)
		if (hit.claimed || (press && (click.Button == tea.MouseLeft || click.Button == tea.MouseRight))) && hit.publicationChanged() {
			break // The press could belong to either side of the terminal write.
		}
		if hit.claimed && !hit.maskedGit && !hit.sidebarModal {
			if hit.output.target.offer != 0 {
				m.outputDrawerIntent(hit.output.target, hit.output.intent)
			}
			if hit.fileTreeRow != nil {
				m.mouseDrag = hit.fileTreeRow.dragOrigin()
			}
			if hit.packet != nil {
				m.send(hit.packet)
			}
			break
		}
		if m.actMenu().Visible == 1 {
			break // Only the published modal can claim a pointer action.
		}
		if press && click.Button == tea.MouseLeft {
			// Which-key paints above the picker (the mode pill opens a picker's keys over it), so it answers first.
			if packet, handled := m.whichKeyMousePacket(msg); handled {
				if packet != nil {
					m.send(packet)
				}
				break
			}
			if packet, handled := m.modePillMousePacket(msg); handled {
				m.send(packet)
				break
			}
			if packet, handled := m.pickerPointerPacket(click); handled {
				if packet != nil {
					m.send(packet)
				}
				break
			}
			if hit.maskedGit {
				if packet, _ := m.overlayMousePacket(msg); packet != nil {
					m.sendSemanticInput(packet)
				}
				break // Covered Git cells do not fall through to the editor.
			}
		}
		if hit.sidebarModal {
			break
		}
		mouse := msg.Mouse()
		if delta, horizontal := wheelScroll(mouse); delta != 0 {
			if horizontal {
				// There is no raw mouse fallback for a horizontal wheel: only
				// an unobscured editor pane can accept a column displacement.
				if m.layout.body.Contains(mouse.X, mouse.Y) && !m.editorTextOccluded(mouse.X, mouse.Y) {
					m.scrollWindowByWheel(mouse, delta, true)
				}
				break
			}
			if m.outputDrawerWheel(mouse, delta) {
				break
			}
			if m.scrollAgentQueue(mouse, delta) {
				break
			}
			if m.scrollSubagentPeek(msg, delta) {
				break
			}
			if updated, ok := m.localMouse(msg); ok {
				m = updated
				break
			}
			if m.sendAgentPromptScroll(msg, delta) {
				break
			}
			m.queueAgentWheelScroll(msg, delta)
			if !m.scrollWindowByWheel(mouse, delta, false) {
				if packet, ok := m.mousePacket(msg); ok {
					m.send(packet)
				}
			}
		} else {
			updated, dragPacket, handled := m.handleChromeDrag(msg)
			m = updated
			switch {
			case dragPacket != nil:
				m.send(dragPacket)
			case handled:
			default:
				if packet, ok := m.semanticMousePacket(msg); ok {
					if packet != nil {
						m.sendSemanticInput(packet)
					}
				} else if updated, packet, handled := m.handleEditorTextMouse(msg); handled {
					m = updated
					if packet != nil {
						m.send(packet)
					}
				} else if packet, ok := m.mousePacket(msg); ok {
					m.send(packet)
				}
			}
		}
	case agentAnimationTickMsg:
		m.agent.tick()
		if chat, ok := m.agentChat(); ok && m.agentAnimating(chat) {
			cmd = agentAnimationTick()
		} else {
			m.agent.animationRunning = false
		}
	case motionTickMsg:
		m.advanceFoldMotion(msg)
	case feedbackTickMsg:
		// The command that produced this message owns the frame timestamp. Using
		// it here keeps every threshold deterministic and lets a final late tick
		// drain without consulting the wall clock.
		transitionNow = msg.at
		m.feedback.ticking = false
		m.feedback.tick(msg.at)
	case port.PacketMsg:
		cmd = m.applyCommands(msg.Commands)
		m.layout = m.computeLayout()
		m.fitOutputDrawer()
		m.publishTextPresentationInputModel()
		m.reportGridResize()
	case port.LogMsg:
		m.send(protocol.EncodeLogMessage(msg.Level, msg.Text))
	}
	m.endFoldMotionAfterPress(msg)

	if chat, ok := m.agentChat(); ok && m.agentAnimating(chat) && !m.agent.animationRunning {
		m.agent.animationRunning = true
		cmd = tea.Batch(cmd, agentAnimationTick())
	}

	if transitionNow.IsZero() {
		transitionNow = m.currentTime()
	}
	if status, ok := m.statusBar(); ok {
		m.feedback.transition(status.Operation, transitionNow)
	} else {
		m.feedback.transition(nil, transitionNow)
	}
	pickerLoading := false
	if picker, ok := m.chrome[generated.OPGuiPicker]; ok && picker.Picker.LoadStatus == 1 {
		pickerLoading = true
	}
	if delay, needsTick := m.feedback.nextTick(transitionNow, pickerLoading); needsTick && !m.feedback.ticking {
		m.feedback.ticking = true
		cmd = tea.Batch(cmd, feedbackTick(delay))
	}

	if tick := m.motion.schedule(&m.foldMotion.run); tick != nil {
		cmd = tea.Batch(cmd, tick)
	}

	m.refreshAgentQueueViewport()
	m.reportAgentPromptFit()
	m.reportPickerFit()
	m.viewport.SetWidth(max(m.width, 1))
	m.viewport.SetHeight(m.layout.body.Height)
	m.viewport.SetContent(m.composeBody())
	// The transcript render resolves any queued local scroll and records a pin
	// edge (#2654). Report it to the BEAM so its authoritative follow-bottom state
	// tracks the frontend; rendering already happened without waiting for it.
	m.reportTranscriptPinTransition()
	return m, cmd
}

// reportTranscriptPinTransition sends the pin gui_action for a pin edge produced
// by this frame's transcript render, if any (#2654). The frontend owns the local
// scroll offset; this only keeps the BEAM's authoritative pin state in sync.
func (m *Model) reportTranscriptPinTransition() {
	if m.transcript == nil {
		return
	}
	switch m.transcript.takePinTransition() {
	case pinScrolledAway:
		m.send(protocol.EncodeGUIChatScrolledAwayFromBottom())
	case pinReturned:
		m.send(protocol.EncodeGUIChatReturnedToBottom())
	}
}

// agentTranscriptScrollTarget reports whether local transcript scroll should
// intercept input this frame: the agent chat owns the view and its composer is
// not capturing keys (so a nav key is a scroll, not composer cursor motion).
func (m Model) agentTranscriptScrollTarget() bool {
	if m.transcript == nil {
		return false
	}
	chat, ok := m.agentChat()
	return ok && chat.Visible && !chat.InputFocused
}

// queueAgentTranscriptScroll queues a local transcript scroll for a nav key when
// the agent transcript is the scroll target (#2654). The key is still forwarded
// to the BEAM by the caller.
func (m *Model) queueAgentTranscriptScroll(msg tea.KeyPressMsg) {
	if !m.agentTranscriptScrollTarget() {
		return
	}
	page := 1
	if agentTranscriptUsesPageSize(msg) {
		page = m.agentTranscriptPageSize()
	}
	if rows, ok := agentTranscriptScrollRows(msg, page); ok {
		m.transcript.scrollBy(rows)
	}
}

func agentTranscriptUsesPageSize(msg tea.KeyPressMsg) bool {
	key := msg.Key()
	return (key.Mod == tea.ModCtrl && (key.Code == 'd' || key.Code == 'u')) ||
		(key.Mod == 0 && (key.Code == tea.KeyPgDown || key.Code == tea.KeyPgUp))
}

// queueAgentWheelScroll queues a local transcript scroll for a wheel event over
// the agent chat body (#2654). Unlike keys this does not need the composer-focus
// gate: a wheel over the transcript always scrolls it.
func (m *Model) queueAgentWheelScroll(msg tea.MouseMsg, delta int) {
	if m.transcript == nil || delta == 0 {
		return
	}
	chat, ok := m.agentChat()
	if !ok || !chat.Visible {
		return
	}
	mouse := msg.Mouse()
	x, y := m.layout.body.Translate(mouse.X, mouse.Y)
	if !m.parentAgentBody().Contains(x, y) {
		return
	}
	m.transcript.scrollBy(delta)
}

// agentTranscriptScrollRows maps a nav key to a signed scroll amount in rendered
// lines (+down toward newest / -up toward oldest). page is the visible height,
// used for half/full-page and jump-to-bottom keys.
func agentTranscriptScrollRows(msg tea.KeyPressMsg, page int) (int, bool) {
	page = max(page, 1)
	half := max(page/2, 1)
	key := msg.Key()
	switch key.Code {
	case 'j':
		if key.Mod == 0 {
			return 1, true
		}
	case 'k':
		if key.Mod == 0 {
			return -1, true
		}
	case 'd':
		if key.Mod == tea.ModCtrl {
			return half, true
		}
	case 'u':
		if key.Mod == tea.ModCtrl {
			return -half, true
		}
	case 'G':
		// Synthetic form: a key built with the uppercase rune and no modifier.
		if key.Mod == 0 || key.Mod == tea.ModShift {
			// Jump to bottom: a large downward amount the render clamps and re-pins.
			return 1 << 20, true
		}
	case 'g':
		// A PTY delivers uppercase letters as the lowercase code plus ModShift
		// (ultraviolet EventDecoder.parseUtf8), so shift+g is the real G key.
		if key.Mod == tea.ModShift {
			return 1 << 20, true
		}
	case tea.KeyPgDown:
		if key.Mod == 0 {
			return page, true
		}
	case tea.KeyPgUp:
		if key.Mod == 0 {
			return -page, true
		}
	}
	return 0, false
}

// composeBody renders the editor body (the expensive lipgloss path) and records
// how long it took plus how many body lines came from the line cache vs were
// recomposed (#2288). The line cache mutates its per-compose hit/miss counters
// through its pointer while content() runs, so reset them first and fold the
// elapsed time and counts into the latency HUD afterward. This is the single
// compose-time observation per frame; it is where the line-cache win shows up.
func (m *Model) composeBody() string {
	start := time.Now()
	m.lineCache.resetCounters()
	var gutterHits []gutterActHit
	content, hits, fitted := m.renderBody(&gutterHits)
	m.fittedBody = fitted
	if !slices.Equal(m.gutterHits, gutterHits) {
		m.gutterHitRevision++
	}
	m.gutterHits = gutterHits
	if !hits.sameTargets(m.gitStatusHits) {
		m.gitHitRevision++
	}
	m.gitStatusHits = hits
	if m.latency != nil {
		hits, misses := m.lineCache.takeCounters()
		m.latency.ObserveCompose(time.Since(start), hits, misses)
	}
	return content
}

func (m Model) View() tea.View {
	var content string
	coversFrame := false
	if m.protocolError != "" {
		// A protocol_error (0x18) latched: this frontend's protocol_version was
		// rejected, so it will never reach ready. Render a blocking full-screen
		// error surface that takes precedence over normal content instead of
		// leaving a blank screen (ticket #2237).
		content = m.protocolErrorView()
	} else {
		parts := make([]string, 0, m.height)
		body, bodyFitted := m.viewportFittedBody()
		if m.layout.body.Height > 0 {
			if bodyFitted {
				parts = append(parts, body...)
			} else {
				parts = append(parts, m.viewport.View())
			}
		}
		if gap := m.layout.footer.Y - m.layout.body.Y - m.layout.body.Height; gap > 0 {
			blank := strings.Repeat(" ", max(m.width, 1))
			for range gap {
				parts = append(parts, blank)
			}
		}
		footer := m.footerLines()[:m.layout.footer.Height]
		parts = append(parts, footer...)
		// Lines that all fill the terminal width join as JoinVertical would join them, and fill every cell of the frame.
		if bodyFitted && len(parts) == m.height && fillsWidth(footer, m.width) {
			content = m.zones.Scan(strings.Join(parts, "\n"))
			coversFrame = true
		} else {
			content = m.zones.Scan(lipgloss.JoinVertical(lipgloss.Left, parts...))
		}
	}
	var menu *lipgloss.Layer
	var paintedMenu actMenuPresentation
	var paintedOutput outputDrawerPresentation
	if m.protocolError == "" {
		menu, paintedMenu = m.floatingActMenu()
		paintedOutput = m.presentOutputDrawer()
	}
	frame, layers, gutterHits := m.composeFrameCovering(content, menu, coversFrame, paintedOutput.layer)
	out := m.cursorStyleSequence() + frame + m.latencyHUDSequence()
	if m.zones != nil && len(m.zones.approvalMarkers) != 0 {
		if m.transcriptRenderer != nil {
			m.transcriptRenderer.retainApprovalMarkers(m.zones)
		}
		m.zones.retireUnreferencedApprovals()
	}
	if m.pendingClipboard != "" {
		out += ansi.SetClipboard(ansi.SystemClipboard, m.pendingClipboard)
	}
	if m.protocolError == "" && m.gitStatusHits != nil {
		// Bubble Tea compares Content, but not OnMouse, when deciding whether
		// to publish a new View. This trailing SGR paints no cells and makes
		// target-only changes (such as a new panel ID) publishable.
		out += fmt.Sprintf("\x1b[0:%dm", m.gitHitRevision)
	}
	if m.protocolError == "" && m.reviewHitRevision != 0 {
		out += fmt.Sprintf("\x1b[0:%dm", m.reviewHitRevision)
	}
	if m.protocolError == "" && m.queueViewport.box.Height > 0 {
		// An identity-only change still needs to publish a new OnMouse snapshot.
		out += fmt.Sprintf("\x1b[0:%dm", m.queueScroll.hitRevision)
	}
	if m.protocolError == "" && len(m.peekSteps) != 0 {
		out += fmt.Sprintf("\x1b[0:%dm", m.peekHitRevision)
	}
	if paintedMenu.offer != 0 {
		out += fmt.Sprintf("\x1b[0:%dm", m.actMenuHitRevision)
	}
	if m.protocolError == "" && m.gutterHitRevision != 0 {
		out += fmt.Sprintf("\x1b[0:%dm", m.gutterHitRevision)
	}
	var onMouse func(tea.MouseMsg) tea.Cmd
	if m.protocolError == "" {
		var targetStamp uint64
		onMouse, targetStamp = m.presentedMouseHandler(layers, paintedMenu, paintedOutput, gutterHits)
		if targetStamp != 0 {
			out += fmt.Sprintf("\x1b[0:%d:%dm", targetStamp>>24&0xffffff, targetStamp&0xffffff)
		}
	}
	view := tea.NewView(out)
	view.AltScreen = true
	// The terminal reports when its window gets or loses the focus (mode 1004), which the BEAM hears as frontend_foreground.
	view.ReportFocus = true
	view.MouseMode = tea.MouseModeAllMotion
	view.WindowTitle = m.title
	if m.colorProfile == colorprofile.TrueColor {
		view.BackgroundColor = m.editorBackground()
		view.ForegroundColor = m.palette().Text()
	}
	view.OnMouse = onMouse
	view.KeyboardEnhancements.ReportEventTypes = true
	if binding := m.tasksKeyboardForView(paintedMenu); binding != nil {
		view.InputBinding = binding.binding
	}
	if paintedMenu.offer != 0 {
		return view // The modal presents its committed filter; no caret behind it.
	}
	if m.outputDrawerFocused() {
		return view
	}
	if _, focused := m.focusedSubagentPeek(); focused {
		return view
	}
	if m.agentChatVisible() {
		view.Cursor = m.agentPromptCursor()
	}
	if view.Cursor == nil {
		view.Cursor = m.residentCursor()
	}
	return view
}

func (m Model) residentCursor() *tea.Cursor {
	x, y, shape, ok := m.residentCursorPosition()
	if !ok {
		return nil
	}
	cursor := tea.NewCursor(x, y)
	switch shape {
	case 1:
		cursor.Shape = tea.CursorBar
	case 2:
		cursor.Shape = tea.CursorUnderline
	default:
		cursor.Shape = tea.CursorBlock
	}
	return cursor
}

func (m Model) residentCursorPosition() (int, int, byte, bool) {
	for _, id := range m.windowOrder {
		if id == protocol.AgentPromptWindowID {
			continue
		}
		window := m.frames.Windows[id]
		gutter, hasGutter := m.windowGutter(id)
		width, height := m.windowRenderDimensions(window, hasGutter, gutter)
		start := m.presentationSourceStart(window, height)
		row, col, ok := m.windowCursorRankAndColumn(window)
		if !ok || row < start || row >= start+height {
			continue
		}
		col -= m.presentationScrollEffectiveLeft(window)
		if col < 0 {
			continue
		}
		width, _, _ = m.windowRowComposition(window, width, height, start)
		textWidth := windowTextWidth(width, gutter)
		if authoredWidth := int(window.Geometry.TextRect.Width); authoredWidth > 0 {
			textWidth = min(textWidth, authoredWidth)
		}
		if col >= textWidth {
			continue
		}
		x := m.layout.body.X + int(window.Geometry.TextRect.Col) + col
		y := m.layout.body.Y + int(window.Geometry.TextRect.Row) + (row - start)
		if y < m.layout.body.Y || y >= m.layout.body.Y+m.layout.body.Height {
			continue
		}
		return x, y, window.CursorShape, true
	}
	return 0, 0, 0, false
}

// windowCursorRankAndColumn returns the cursor's presentation rank and unscrolled display column in a window.
//
// A window with resident semantics names its cursor by store index, which keeps it right under local scroll.
// A window without them (a windowed payload: the first frame of a newly eligible window, a document over the resident limit) carries the cursor in its header, as a row counted from the committed viewport top, the way the macOS renderer reads it; it shows only when the header says it is visible.
func (m Model) windowCursorRankAndColumn(window protocol.WindowContent) (int, int, bool) {
	if semantics := m.residentSemanticsFor(window); semantics != nil {
		if !semantics.Cursor.Eligible {
			return 0, 0, false
		}
		// The cursor names a store index; a hidden row has no rank and draws no cursor.
		store, _ := m.paintedStore(window.ID)
		row, shown := store.Hidden().RankOf(int(semantics.Cursor.Row))
		return row, int(semantics.Cursor.Col), shown
	}
	if !window.CursorVisible {
		return 0, 0, false
	}
	return m.presentationPayloadStart(window) + int(window.CursorRow), int(window.CursorCol), true
}

// protocolErrorView renders the blocking full-screen surface shown when a
// protocol_error (0x18) latched. It centers a short title and the BEAM-supplied
// reason on the standard editor background so a version-mismatched frontend
// shows an explicit error instead of a blank screen (ticket #2237).
func (m Model) protocolErrorView() string {
	width := max(m.width, 1)
	height := max(m.height, 1)
	bg := m.editorBackground()
	title := lipgloss.NewStyle().Bold(true).Foreground(m.palette().Error()).Background(bg).Render("Protocol error")
	message := lipgloss.NewStyle().Foreground(m.palette().Text()).Background(bg).Render(m.protocolError)
	block := lipgloss.JoinVertical(lipgloss.Center, title, "", message)
	return lipgloss.Place(
		width, height,
		lipgloss.Center, lipgloss.Center,
		block,
		lipgloss.WithWhitespaceStyle(lipgloss.NewStyle().Background(bg)),
	)
}

// latencyHUDSequence renders the latency overlay (ticket #2215) as a top-right
// badge positioned with raw ANSI so it sits above the composited frame without
// re-laying-out the lipgloss tree. It is intentionally cheap: a single
// percentile snapshot and one styled string per frame, so the HUD does not
// distort the numbers it reports.
func (m Model) latencyHUDSequence() string {
	if !m.hudVisible || m.latency == nil {
		return ""
	}

	text := " " + m.latency.Snapshot().HUD() + " "
	badge := lipgloss.NewStyle().
		Background(lipgloss.Color("#1f2335")).
		Foreground(lipgloss.Color("#7aa2f7")).
		Render(text)

	col := max(m.width-lipgloss.Width(badge)+1, 1)
	return ansi.SaveCursor + ansi.CursorPosition(col, 1) + badge + ansi.RestoreCursor
}

func (m Model) cursorStyleSequence() string {
	switch m.cursorShape {
	case 1:
		return ansi.SetCursorStyle(6)
	case 2:
		return ansi.SetCursorStyle(4)
	default:
		return ansi.SetCursorStyle(2)
	}
}

// applyMutation handles commands that have no prepared resident snapshot.
func (m *Model) applyMutation(command protocol.Command) {
	switch command.Kind {
	case protocol.CommandSetCursorShape:
		m.cursorShape = command.CursorShape
	case protocol.CommandSetTitle:
		m.title = command.Title
	case protocol.CommandSetWindowBg:
		m.bg = command.WindowBg
	case protocol.CommandTextPresentation:
		// Presentation identities publish as one complete map at commit. Keeping
		// this command mutation-free prevents a partial replay from changing input.
	case protocol.CommandClipboardWrite:
		m.pendingClipboard = command.ClipboardText
	case protocol.CommandExtensionRuntime:
		m.applyExtensionRuntime(command.ExtensionRuntime)
	case protocol.CommandChrome:
		// The resident owners consume these commands at preparation. Never replay
		// their wire payloads into terminal chrome.
		if command.Chrome.Opcode == generated.OPGuiAgentTranscript ||
			command.Chrome.Opcode == generated.OPGuiSubagentPeekTranscript ||
			command.Chrome.Opcode == generated.OPGuiGutter {
			return
		}
		if command.Chrome.Opcode == generated.OPGuiAgentHelp {
			previous, _ := m.agentHelp()
			if !command.Chrome.AgentHelp.Visible || !previous.Visible {
				m.agentHelpScroll = 0
			}
		}
		if command.Chrome.Opcode == generated.OPGuiAgentQueue {
			m.reconcileAgentQueue(command.Chrome.AgentQueue)
		}
		if command.Chrome.Opcode == generated.OPGuiSubagentPeek {
			m.reconcilePeekMetadata(command.Chrome.SubagentPeek)
		}
		if command.Chrome.Opcode == generated.OPGuiOutputDrawer {
			m.output.apply(command.Chrome.OutputDrawer)
			return
		}
		if command.Chrome.Opcode == generated.OPGuiStatusBar {
			previous, _ := reviewModelineTarget(m.chrome[generated.OPGuiStatusBar].Status)
			next, _ := reviewModelineTarget(command.Chrome.Status)
			if previous != next {
				m.reviewHitRevision++
			}
		}
		if command.Chrome.Opcode == generated.OPGuiActMenu {
			old, next := m.actMenu(), command.Chrome.ActMenu
			if old.Visible != next.Visible || old.OfferID != next.OfferID ||
				old.AnchorRow != next.AnchorRow || old.AnchorColumn != next.AnchorColumn ||
				old.Selected != next.Selected || old.Title != next.Title || old.Query != next.Query ||
				!slices.Equal(old.Lead, next.Lead) || !slices.Equal(old.Rows, next.Rows) {
				m.actMenuHitRevision++
			}
		}
		if command.Chrome.Opcode == generated.OPGuiPicker && !command.Chrome.Picker.Visible {
			m.pickerPendingInputSeq = 0
			m.pickerAwaitingPaste = false
		}
		if command.Chrome.Opcode == generated.OPGuiDiagnosticsDrawer {
			next := &command.Chrome.DiagnosticsDrawer
			if next.ReplaceRows == 0 {
				previous, _ := m.diagnosticsDrawer()
				if previous.Offer != next.Offer {
					return
				}
				next.Rows = previous.Rows
			}
		}
		if command.Chrome.Opcode == generated.OPGuiQuickfixDrawer {
			next := &command.Chrome.QuickfixDrawer
			if next.ReplaceRows == 0 {
				previous, _ := m.quickfixDrawer()
				if previous.Offer != next.Offer {
					return
				}
				next.Rows = previous.Rows
			}
		}
		m.chrome[command.Chrome.Opcode] = command.Chrome
		switch command.Chrome.Opcode {
		case generated.OPGuiTheme:
			m.activePalette = paletteFromTheme(command.Chrome.Theme)
			m.themeApplied = true
			m.queueScroll.dirty = true
		case generated.OPGuiCursorline:
			m.cursorlineChrome = command.Chrome.CursorlineChrome
		case generated.OPGuiIndentGuides:
			m.indentGuides[command.Chrome.IndentGuides.WindowID] = command.Chrome.IndentGuides
		case generated.OPGuiFileTree:
			m.reconcileFileTree(command.Chrome.Tree)
		case generated.OPGuiFileTreeSelection:
			m.applyFileTreeSelection(command.Chrome.FileTreeSelection)
		case generated.OPGuiCompletion:
			m.reconcileCompletion(command.Chrome.Complete)
		case generated.OPGuiCompletionSelection:
			m.applyCompletionSelection(command.Chrome.CompletionSelection)
		case generated.OPGuiPicker:
			m.reconcilePicker(command.Chrome.Picker)
		case generated.OPGuiPickerSelection:
			m.applyPickerSelection(command.Chrome.PickerSelection)
		case generated.OPGuiEmptyState:
			// The launchpad frame's focused_id is authoritative (#2689): a fresh
			// frame reconciles any locally-echoed focus movement.
			m.localPresentation.reconcileEmptyState()
		case generated.OPGuiSurfaceLayout:
			// The authoritative per-frame surface layout (#2268). Replace wholesale
			// each frame: it is a full snapshot, not a delta, and an absent opcode
			// (older BEAM) leaves the prior list which compositing tolerates.
			m.surfacePlacements = command.Chrome.Placements
		}
	}
}

// applyExtensionRuntime stores the latest gui_extension_runtime (0xA3) envelope
// keyed by extension id, mirroring the macOS registry dispatch by extension id
// (FrontendExtensionRuntime.swift:26). The payload is opaque: the shared
// protocol owns only the envelope (gui.ex:873), and no in-tree extension ships
// a terminal decoder yet, so we keep the most recent envelope per extension so
// a future extension renderer can read it and footerLines can surface that a
// runtime is active instead of dropping the frame.
func (m *Model) applyExtensionRuntime(payload protocol.ExtensionRuntimePayload) {
	if payload.ExtensionID == "" {
		return
	}
	if m.extensionRuntimes == nil {
		m.extensionRuntimes = map[string]protocol.ExtensionRuntimePayload{}
	}
	m.extensionRuntimes[payload.ExtensionID] = payload
}

func (m *Model) reconcilePresentationScroll(window protocol.WindowContent) {
	anchor := 0
	if window.WrappedResidentRows {
		anchor, _ = m.frames.Rows[window.ID].AnchorRank(window.Scroll)
	}
	m.localPresentation.reconcileScroll(window, anchor)
}

func (m *Model) refreshCursorFromWindows() {
	for _, id := range m.windowOrder {
		window := m.frames.Windows[id]
		if !window.CursorVisible {
			continue
		}
		m.cursorRow = window.CursorRow
		m.cursorCol = window.CursorCol
		m.cursorShape = window.CursorShape
	}
}

func (m *Model) discardWindowProjection(id uint16) {
	delete(m.indentGuides, id)
	m.localPresentation.removeWindow(id)
	if m.textDrag != nil && m.textDrag.windowID == id {
		m.textDrag = nil
	}
}

func (m *Model) retireMissingWindows(next map[uint16]protocol.WindowContent) {
	for id := range m.frames.Windows {
		if _, retained := next[id]; !retained {
			m.discardWindowProjection(id)
		}
	}
	order := m.windowOrder[:0]
	for _, id := range m.windowOrder {
		if _, retained := next[id]; retained {
			order = append(order, id)
		}
	}
	m.windowOrder = order
}

func (m Model) bodyHeight() int {
	return m.layout.body.Height
}

func (m Model) maxOverlayHeight() int {
	return min(max(m.layout.grid.Height/3, 4), maxPopupRows)
}

func (m Model) send(payload []byte) bool {
	if m.out == nil {
		return false
	}
	if m.done != nil {
		select {
		case <-m.done:
			return false
		default:
		}
	}
	select {
	case <-m.done:
		return false
	case m.out <- payload:
		return true
	}
}

func (m Model) logToMessages(level byte, format string, args ...interface{}) {
	m.send(protocol.EncodeLogMessage(level, fmt.Sprintf(format, args...)))
}

// toggleHUD flips the latency overlay when the toggle chord (ctrl+alt+l) is
// pressed and reports whether it consumed the key. Consuming it keeps the chord
// from being forwarded to the editor as a normal keystroke (ticket #2215).
func (m *Model) toggleHUD(msg tea.KeyPressMsg) bool {
	key := msg.Key()
	if key.Code == 'l' && key.Mod.Contains(tea.ModCtrl) && key.Mod.Contains(tea.ModAlt) {
		m.hudVisible = !m.hudVisible
		return true
	}
	return false
}

func latestToolMessageID(messages *residentTranscript) (uint32, bool) {
	message, found := messages.latest(transcriptSummaryTool)
	return message.ID, found
}

func latestThinkingMessageID(messages *residentTranscript) (uint32, bool) {
	message, found := messages.latest(transcriptSummaryThinking)
	return message.ID, found
}

// viewportFittedBody returns the composed body lines when the viewport would show them exactly as they are: lines
// already fitted to its width, as many as its height, with nothing scrolled.
func (m Model) viewportFittedBody() ([]string, bool) {
	if m.fittedBody == nil || len(m.fittedBody) != m.viewport.Height() || m.viewport.Width() != m.width ||
		m.viewport.YOffset() != 0 || m.layout.body.Height != len(m.fittedBody) {
		return nil, false
	}
	return m.fittedBody, true
}

// fillsWidth reports whether every line is exactly width cells wide.
func fillsWidth(lines []string, width int) bool {
	for _, line := range lines {
		if strings.Contains(line, "\n") || ansi.StringWidth(line) != width {
			return false
		}
	}
	return true
}
