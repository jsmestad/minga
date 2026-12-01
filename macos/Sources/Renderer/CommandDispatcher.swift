/// Routes decoded protocol commands to FrameState and GUIState, triggering rendering.
///
/// Rendering is semantic-first: content flows through gui_window_content (0x80)
/// and the dedicated gui_* opcodes. The cell-paradigm commands (draw_text,
/// set_cursor, clear, region tracking) were retired in protocol_version 2.
///
/// ## Frame transactions (#2747)
///
/// Every BEAM frame is bracketed by `begin_frame` and `commit_frame`. Between
/// the two, commands compile into typed domain updates in a value-semantic
/// `PreparedFrameTransactionBuilder`; presented state remains untouched.
/// Window deltas and resource references resolve while staging. Commit validates
/// ordering and freezes the builder before entering one focused GUI publication
/// boundary, so an invalid frame cannot partially publish.
///
/// Rejection (truncation via double-begin, seq mismatch, base mismatch, or a
/// decode failure surfaced while a transaction is open) discards the builder
/// and requests a fresh keyframe via `onRequestKeyframe`. A subtle
/// resync-pending hint (`GUIState.resyncState`) is raised until the next clean
/// commit lands.

import MingaProtocol
import MingaUI
import Foundation
import AppKit
import os

private enum FileTreeNavigationCodepoints {
    static let downKey: UInt32 = 106
    static let upKey: UInt32 = 107
    static let downArrow: UInt32 = 57353
    static let upArrow: UInt32 = 57352
}

private struct TerminalRejectionSignature: Equatable {
    let generation: UInt32
    let frameSeq: UInt32
    let lastGoodFrameSeq: UInt32
    let reason: UInt8
}

private struct CorrelatedFailureIdentity: Equatable {
    let generation: UInt32
    let frameSeq: UInt32
}

private enum CompletionNavigationCodepoints {
    static let ctrlN: UInt32 = 110
    static let ctrlP: UInt32 = 112
    static let downArrow: UInt32 = 57353
    static let upArrow: UInt32 = 57352
    static let ctrlModifier: UInt8 = 0x02
}

/// Application-owned work emitted by the dispatcher after state publication.
///
/// The dispatcher preserves these values until the app boundary so adding a case
/// requires one explicit handling decision in `AppDelegate`.
enum ApplicationCommitEffect: Equatable {
    case fontChanged(family: String, size: UInt16, ligatures: Bool, weight: UInt8)
    case scrollPresentationReset(windowID: UInt16)
    case titleChanged(String)
    case windowBackgroundChanged(red: UInt8, green: UInt8, blue: UInt8)
    /// The active tab's unsaved state changed; the app projects it onto the window's close button.
    case documentEditedChanged(Bool)
    case linkCursorChanged(Bool)
    case lineSpacingChanged(Float)
    case cursorAnimationChanged(Bool)
    case focusOwnerChanged(Wire.FocusOwner)
    case accessibilityModeChanged(String)
    case agentChatVisibilityChanged(Bool)
    case agentDesktopNotification(AgentDesktopNotification)
    case nativeFileLocationAction(NativeFileLocationAction)
    /// How many tasks need you changed; the app shows it on the Dock badge while it is in the background.
    case needsYouCountChanged(Int)
}

private enum CommitEffect {
    case application(ApplicationCommitEffect)
    case clipboardWrite(target: UInt8, text: String)
    case extensionRuntime(FrontendExtensionRuntimeMessage)
    case applicationQuitResponse(ApplicationQuitResponse)
    case infoLog(String)
    case warningLog(String)
    case errorLog(String)
}

/// Dispatches render commands to FrameState (metadata) and GUIState (chrome).
@MainActor
final class CommandDispatcher {
    typealias ApplicationEffectSink = @MainActor (ApplicationCommitEffect) -> Void

    /// Per-frame metadata for the Metal render pass.
    var frameState: FrameState

    /// Font manager for per-span font family support.
    var fontManager: FontManager?

    /// Called after each `commit_frame` command promotes its staged transaction.
    /// The renderer hooks into this to trigger a GPU frame.
    var onFrameReady: (() -> Void)?

    /// Called after each `commit_frame` command so recovery logic knows the
    /// BEAM is still responding to input (formerly `onBatchEnd`, renamed for the
    /// frame-transaction model in #2219 child D).
    var onFramePresented: (() -> Void)?

    /// Called on any frame-transaction invalidation (#2219 child D). The
    /// parameter is `last_good_frame_seq`: the most recent frame_seq this
    /// dispatcher committed cleanly, or 0 if it has none. The app wires this to
    /// `ProtocolEncoder.send(.requestKeyframe(...))` so the BEAM re-sends the next
    /// frame as a full keyframe.
    var onRequestKeyframe: ((UInt32) -> Void)?

    /// Delivers the BEAM-owned result for one correlated AppKit quit request.
    var onApplicationQuitResponse: ((ApplicationQuitResponse) -> Void)?

    /// Presents one correlated BEAM-owned native file-dialog request.
    var onFileDialogRequest: ((NativeFileDialogRequest) -> Void)?

    /// Called once after the first `commit_frame` is received from the BEAM.
    /// Used in bundle mode to flush pending file URLs after the BEAM is ready.
    var onFirstRender: (() -> Void)?

    /// Tracks the last mode to detect changes.
    private var lastMode: EditorMode = .normal
    private var lastNeedsYouCount = 0

    /// Tracks the last emitted line spacing so the `lineSpacingChanged` effect is
    /// detected against prior committed state. Publication installs the snapshot's
    /// `frameState` (which already carries the staged line spacing) before the
    /// prepared `gui_line_spacing` command replays, so a `frameState`-local delta
    /// check would always miss the change (#2999 AC6 staging).
    private var lastLineSpacing: Float = 1.0

    /// The last emitted `documentEditedChanged` value. Only deduplicates the
    /// effect; the value itself is always derived from committed tab bar state.
    private var lastDocumentEdited = false

    /// All GUI chrome sub-states. Injected at init from AppDelegate.
    /// Non-optional: forgetting to wire this is a compile-time error.
    let guiState: GUIState
    private let resourcePolicy: FrameResourcePolicy
    private let applicationEffectSink: ApplicationEffectSink

    /// Local identity of the BEAM connection whose decoded work may mutate this dispatcher.
    private(set) var connectionID: UInt64 = 0

    /// Records input-to-apply and input-to-presentation as separate milestones.
    /// A committed transaction marks apply only; Metal owns submission/completion.
    let latency = LatencyRecorder()

    /// Correlates exact presentation postconditions without depending on telemetry.
    let operationReadiness = OperationReadinessTracker()

    /// Input sequence attached to the newest applied frame awaiting a draw.
    private var pendingPresentationInputSeq: UInt32 = 0

    /// The newest complete committed editor snapshot available for Metal submission.
    private(set) var committedEditorSnapshot: CommittedEditorSnapshot?

    /// Whether the last committed editor reserves gutter padding, an input to the
    /// frontend-owned grid fit (ADR-0001). Like `frameState.lineSpacing`, it survives
    /// a BEAM reconnect, so `ready` reports the grid an unchanged normal resize reports
    /// (#2816). The replacement BEAM's first committed frame replaces it.
    private(set) var gridFitReservesGutter = false

    /// The exact editor presentation associated with the last successful Metal presentation.
    private(set) var visibleEditorPresentation: VisibleEditorPresentation?
    let textPresentationLeases = TextPresentationLeases()

    /// Backward-compatible view of the visible semantic snapshot.
    var visibleEditorSnapshot: CommittedEditorSnapshot? { visibleEditorPresentation?.snapshot }

    /// The committed editor frame identity awaiting Metal presentation, owned by the editor lifecycle rather than telemetry.
    private var pendingEditorPresentationFrame: GUICommittedFrame?
    private var openPresentationTarget: PresentationTarget?

    var onOperationNativeResult: ((NativeOperationResult) -> Void)? {
        get { operationReadiness.onResult }
        set { operationReadiness.onResult = newValue }
    }
    var onNativePresentationObservation: ((NativePresentationEvidence) -> Void)?
    var requestPresentationFocus: (() -> Bool)?

    /// Captures the newest applied input sequence without consuming it.
    func capturePresentationInputSeq() -> UInt32 { pendingPresentationInputSeq }

    /// Consumes only the correlation captured by an actual Metal submission.
    /// A newer committed input sequence remains pending for its own submission.
    func acknowledgePresentationSubmission(inputSeq: UInt32) {
        guard inputSeq != 0, pendingPresentationInputSeq == inputSeq else { return }
        pendingPresentationInputSeq = 0
    }

    /// Returns the committed editor frame waiting for native Metal presentation.
    func pendingPresentationFrame() -> GUICommittedFrame? {
        pendingEditorPresentationFrame
    }

    /// Promotes the exact captured presentation after its drawable presents successfully.
    func promoteVisibleEditorPresentation(snapshot: CommittedEditorSnapshot, localTransform: EditorLocalPresentationTransform?) {
        promoteVisibleEditorPresentation(
            snapshot: snapshot,
            localTransform: localTransform,
            connectionID: connectionID
        )
    }

    /// Promotes a presentation only when its asynchronous submission belongs to the live connection.
    func promoteVisibleEditorPresentation(
        snapshot: CommittedEditorSnapshot,
        localTransform: EditorLocalPresentationTransform?,
        geometry: PresentedEditorGeometry? = nil,
        textLayout: PresentedTextLayout? = nil,
        connectionID: UInt64
    ) {
        guard self.connectionID == connectionID else { return }
        let presentedFrame = editorFrame(for: snapshot, connectionID: connectionID)
        if let visibleFrame = visibleEditorSnapshot.map(editorFrame(for:)),
           Self.isPresentedFrame(presentedFrame, olderThan: visibleFrame) {
            return
        }

        visibleEditorPresentation = VisibleEditorPresentation(snapshot: snapshot, localTransform: localTransform, textLayout: textLayout, geometry: geometry)
        guiState.actMenuState.updatePresentedCaret(geometry?.caret)
        textPresentationLeases.present(snapshot)
        if pendingEditorPresentationFrame == presentedFrame {
            pendingEditorPresentationFrame = nil
        }
    }

    /// Test and compatibility seam for callers that have no frontend-local transform.
    func promoteVisibleEditorSnapshot(_ snapshot: CommittedEditorSnapshot) {
        promoteVisibleEditorPresentation(snapshot: snapshot, localTransform: nil)
    }

    private func editorFrame(for snapshot: CommittedEditorSnapshot) -> GUICommittedFrame {
        editorFrame(for: snapshot, connectionID: connectionID)
    }

    private func editorFrame(for snapshot: CommittedEditorSnapshot, connectionID: UInt64) -> GUICommittedFrame {
        GUICommittedFrame(connectionID: connectionID, generation: snapshot.generation, frameSeq: snapshot.frameSeq)
    }

    private static func isPresentedFrame(_ lhs: GUICommittedFrame, olderThan rhs: GUICommittedFrame) -> Bool {
        if lhs.generation != rhs.generation { return lhs.generation < rhs.generation }
        return lhs.frameSeq < rhs.frameSeq
    }

    /// Discards an applied frame that cannot acquire a drawable/presentation path.
    func discardPendingPresentation(reason: LatencyRecorder.DiscardReason) {
        discardPendingPresentationSample(reason: reason)
        let outcome: GUIFramePresentationMetrics.Outcome = reason == .hidden ? .hidden : .unavailable
        guiState.presentationMetrics.discard(domain: .editor, outcome: outcome, frame: pendingEditorPresentationFrame)
        operationReadiness.discard(
            frame: pendingEditorPresentationFrame,
            outcome: reason == .hidden ? .hidden : .unavailable
        )
        pendingEditorPresentationFrame = nil
    }

    /// Drops latency telemetry while retaining the exact committed frame for an event-driven occlusion retry.
    func deferOccludedPresentation() {
        discardPendingPresentationSample(reason: .occluded)
    }

    private func discardPendingPresentationSample(reason: LatencyRecorder.DiscardReason) {
        if pendingPresentationInputSeq != 0 {
            latency.discard(seq: pendingPresentationInputSeq, reason: reason)
            pendingPresentationInputSeq = 0
        }
    }

    /// Resolves readiness only after the exact committed snapshot reaches the Metal completion boundary.
    func resolvePresentedOperation(
        snapshot: CommittedEditorSnapshot,
        focusReady: Bool,
        connectionID: UInt64
    ) {
        guard self.connectionID == connectionID,
              visibleEditorSnapshot?.generation == snapshot.generation,
              visibleEditorSnapshot?.frameSeq == snapshot.frameSeq
        else { return }
        if let target = snapshot.metadata.presentationTarget {
            onNativePresentationObservation?(NativePresentationEvidence(
                targetToken: target.token,
                applicationRevision: target.applicationRevision,
                generation: snapshot.generation,
                frameSeq: snapshot.frameSeq,
                windowID: target.windowID,
                focusReady: focusReady,
                boundary: .metalDrawableCompleted
            ))
        }
        operationReadiness.observePresented(snapshot, focusReady: focusReady)
    }

    func nativePresentationFailed(frame: GUICommittedFrame, outcome: NativeOperationResult.Outcome) {
        operationReadiness.discard(frame: frame, outcome: outcome)
    }

    // MARK: - Frame transaction staging (#2219 child D)

    /// frame_seq of the currently open `begin_frame`, or nil when no transaction
    /// is open. Set on `begin_frame`, cleared on `commit_frame` or invalidation.
    private(set) var openFrameSeq: UInt32?

    /// base_frame_seq and BEAM-owned generation of the open transaction.
    private var openBaseFrameSeq: UInt32 = 0
    private var openGeneration: UInt32 = 0
    private var openGenerationIsStale = false

    /// Value-semantic builder for the open frame. Commands are classified and
    /// window deltas are resolved during staging; commit only freezes and publishes.
    private var transactionBuilder: PreparedFrameTransactionBuilder?

    /// The open `FrameStage` signpost interval. One interval covers the builder seed and every staged command of a frame within one packet; it closes at commit, rejection, or the end of the packet, so it never includes time spent waiting for the next packet.
    private var openStageInterval: OSSignpostIntervalState?

    /// Font resources known to the publisher. Font id 0 is the primary font.
    private var registeredFontIds: Set<UInt8> = [0]

    /// Typed result boundary consumed by the frame acknowledgement work in #2739.
    var onTransactionResult: ((FrameTransactionResult) -> Void)?

    /// Number of focused publication-boundary entries, exposed for instrumentation.
    private(set) var publicationCount = 0

    /// Cost of the most recently published frame in changed-domain operations.
    private(set) var lastPublicationOperationCounts: PreparedFrameOperationCounts?

    /// Transcript accounting work performed by the most recently published frame.
    private(set) var lastTranscriptAccountingCounters: AgentTranscriptAccountingCounters?

    /// frame_seq of the last transaction this dispatcher committed cleanly.
    /// Doubles as the delta base validator and the `last_good_frame_seq` carried
    /// by `request_keyframe` on invalidation. 0 until the first clean commit.
    private(set) var lastCommittedFrameSeq: UInt32 = 0
    private(set) var lastCommittedGeneration: UInt32 = 0
    /// The input correlation sequence the last cleanly committed frame echoed (0 for none). A frame that echoes an
    /// `input_barrier` sequence reflects every event sent before that barrier.
    private(set) var lastCommittedInputSeq: UInt32 = 0
    private var lastTerminalRejection: TerminalRejectionSignature?
    private var lastCorrelatedFailure: CorrelatedFailureIdentity?

    /// True once at least one frame has committed, so `lastCommittedFrameSeq == 0`
    /// can still be told apart from "never committed" when validating a base.
    private var hasCommitted = false

    /// Resync is complete only when a requested base-0 keyframe commits cleanly.
    /// A keyframe that fails while staged must trigger one fresh request, while stale
    /// delta frames arriving before that keyframe remain debounced.
    private enum ResyncRecoveryState: Equatable {
        case clean
        case awaitingKeyframe
        case keyframeInFlight
    }
    private var resyncRecoveryState: ResyncRecoveryState = .clean

    /// gui_theme must carry the full slot set the frontends rely on. Missing slots are a protocol bug, not a theme fallback case.
    static let requiredThemeSlots: [UInt8] = [
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A,
        0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17,
        0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2A,
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3A,
        0x40,
        0x50, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, 0x5B,
        0x5C, 0x5D, 0x5E, 0x5F, 0x60, 0x61,
        0x62,
        0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8, 0xA9, 0xAA, 0xAB, 0xAC, 0xAD, 0xAE,
    ]

    init(
        cols: UInt16, rows: UInt16, guiState: GUIState,
        resourcePolicy: FrameResourcePolicy = .default,
        applicationEffectSink: @escaping ApplicationEffectSink
    ) {
        self.frameState = FrameState(cols: cols, rows: rows)
        self.guiState = guiState
        self.resourcePolicy = resourcePolicy
        self.applicationEffectSink = applicationEffectSink
    }

    /// Installs a replacement BEAM connection and clears every identity-bound protocol authority.
    func replaceConnection(with connectionID: UInt64) {
        guard self.connectionID != connectionID else { return }

        latency.replaceConnection()
        guiState.presentationMetrics.replaceConnection()
        self.connectionID = connectionID

        // The grid and its configured line spacing are presentation inputs to the row
        // fit, not connection authority. Keeping them makes reconnect report the rows a
        // normal resize reports; a replacement BEAM that sends another spacing still
        // emits `lineSpacingChanged` and an ordinary resize (#2816).
        var replacementFrameState = FrameState(cols: frameState.cols, rows: frameState.rows)
        replacementFrameState.lineSpacing = frameState.lineSpacing
        frameState = replacementFrameState
        lastMode = .normal
        if lastNeedsYouCount != 0 {
            lastNeedsYouCount = 0
            applicationEffectSink(.needsYouCountChanged(0))
        }
        lastDocumentEdited = false
        pendingPresentationInputSeq = 0
        textPresentationLeases.replaceConnection()
        committedEditorSnapshot = nil
        visibleEditorPresentation = nil
        guiState.actMenuState.updatePresentedCaret(nil)
        pendingEditorPresentationFrame = nil
        openPresentationTarget = nil
        operationReadiness.replaceConnection()

        openFrameSeq = nil
        openBaseFrameSeq = 0
        openGeneration = 0
        openGenerationIsStale = false
        endStageInterval()
        transactionBuilder = nil
        registeredFontIds = [0]
        lastPublicationOperationCounts = nil
        lastTranscriptAccountingCounters = nil
        lastCommittedFrameSeq = 0
        lastCommittedGeneration = 0
        lastTerminalRejection = nil
        lastCorrelatedFailure = nil
        hasCommitted = false
        resyncRecoveryState = .clean

        fontManager?.resetProtocolRegistrations()
        guiState.resetProtocolConnection()
        applicationEffectSink(.linkCursorChanged(false))
        applicationEffectSink(.agentChatVisibilityChanged(false))
        applicationEffectSink(.documentEditedChanged(false))
    }

    /// Returns true when a queued delivery or asynchronous callback belongs to the live connection.
    func isCurrentConnection(_ connectionID: UInt64) -> Bool {
        self.connectionID == connectionID
    }

    /// Entry point from the protocol reader. Routes a decoded command through the
    /// frame-transaction state machine: frame markers open/close transactions,
    /// transaction-scoped commands compile into the prepared builder, and explicitly
    /// sanctioned out-of-band commands apply immediately (or stage if inside a
    /// transaction). Everything else outside a transaction triggers active
    /// recovery: invalidation and a keyframe request.
    ///
    /// This is the negative-guard pattern from Go's model.go (applyCommands,
    /// lines 444-459): give known out-of-band commands explicit match arms so
    /// any new BEAM out-of-band command without a match arm defaults to
    /// active recovery rather than silent drop. Contrast the old positive-allowlist
    /// design where a missing entry caused an unnecessary keyframe request with no
    /// application of the command.
    /// Stages every immutable command from one decoded packet through the same
    /// prepared-transaction builder. Packet decoding itself remains off-main.
    func dispatch(_ frame: DecodedFrame) {
        for decoded in frame.commands {
            dispatch(
                decoded.command, opcode: decoded.opcode,
                resourceWeight: decoded.resourceWeight
            )
        }
        endStageInterval()
    }

    /// Dispatches one queued packet only when its handoff belongs to the live connection.
    func dispatch(_ frame: DecodedFrame, connectionID: UInt64) {
        guard isCurrentConnection(connectionID) else { return }
        dispatch(frame)
    }

    func dispatch(_ command: RenderCommand, opcode: UInt8? = nil) {
        let measured = (try? FrameResourceWeight.measuringOwnedPayload(command))
            ?? FrameResourceWeight()
        let resourceWeight = (try? measured.adding(FrameResourceWeight(commands: 1)))
            ?? FrameResourceWeight(commands: 1)
        dispatch(command, opcode: opcode, resourceWeight: resourceWeight)
    }

    private func dispatch(
        _ command: RenderCommand, opcode: UInt8?,
        resourceWeight: FrameResourceWeight
    ) {
        switch command {
        case .beginFrame(let frameSeq, let baseFrameSeq, let generation):
            beginTransaction(frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: generation)

        case .commitFrame(let frameSeq, let seq):
            commitTransaction(frameSeq: frameSeq, inputSeq: seq)

        // Sanctioned out-of-band commands: the BEAM legitimately emits these
        // outside a begin/commit bracket. If one arrives inside an open
        // transaction it compiles for atomic publication; outside one it applies
        // immediately. Mirrors Go's explicit match arms at model.go:444-450.
        //
        // setTitle / setWindowBg / setLinkCursor / clipboardWrite: post-commit
        //   side-channels.
        // protocolError: handshake rejection, always pre-transaction.
        // setFont / setFontFallback / registerFont: startup
        //   config emitted before the first frame (equivalent to Go's CommandNoop
        //   for font commands, but Swift actually applies them).
        case .setTitle, .setWindowBg, .setLinkCursor, .protocolError,
             .setFont, .setFontFallback, .registerFont, .clipboardWrite:
            if openFrameSeq != nil {
                stageInOpenTransaction(command, resourceWeight: resourceWeight)
            } else {
                applyLocal(command)
            }

        case .applicationQuitResponse, .agentDesktopNotification, .guiFileLocationAction:
            applyLocal(command)

        case .guiRequest(let request):
            onFileDialogRequest?(request)

        case .presentationOperation(let operation):
            let focusReady = requestPresentationFocus?() ?? false
            operationReadiness.register(operation, currentFocusReady: focusReady)

        case .presentationTarget(let target):
            if openFrameSeq != nil {
                openPresentationTarget = target
                stageInOpenTransaction(command, resourceWeight: resourceWeight)
            } else {
                reject(
                    .outOfTransactionCommand(opcode: opcode),
                    frameSeq: nil,
                    logReason: "presentation_target outside a transaction",
                    sourceOpcode: opcode
                )
            }

        default:
            if openFrameSeq != nil {
                // Inside a transaction: compile into typed domain updates.
                stageInOpenTransaction(command, resourceWeight: resourceWeight)
            } else {
                // A command arrived with no open transaction and no sanctioned
                // out-of-band match above. Either a new BEAM out-of-band command
                // was added to the protocol without a corresponding explicit arm
                // here, or the byte stream is desynced. Active recovery: discard
                // staged state and request a keyframe. Mirrors Go model.go:454-456.
                reject(
                    .outOfTransactionCommand(opcode: opcode),
                    frameSeq: nil,
                    logReason: "out-of-transaction command",
                    sourceOpcode: opcode
                )
            }
        }
    }

    /// Compiles one command into the open transaction inside the frame's `FrameStage` interval.
    private func stageInOpenTransaction(_ command: RenderCommand, resourceWeight: FrameResourceWeight) {
        beginStageInterval(frameSeq: openFrameSeq ?? 0)
        transactionBuilder?.stage(command, resourceWeight: resourceWeight)
    }

    /// Opens the `FrameStage` interval unless this frame's staging interval is already open.
    private func beginStageInterval(frameSeq: UInt32) {
        guard openStageInterval == nil else { return }
        openStageInterval = frameTransactionSignposter.beginInterval(
            "FrameStage", id: .exclusive, "frame=\(frameSeq, privacy: .public)"
        )
    }

    /// Closes the open `FrameStage` interval, if any.
    private func endStageInterval() {
        guard let interval = openStageInterval else { return }
        frameTransactionSignposter.endInterval("FrameStage", interval)
        openStageInterval = nil
    }

    /// Opens a frame transaction. A second `begin_frame` before its matching
    /// `commit_frame` is truncation: the prior frame never closed, so its staged
    /// commands are discarded and we resync before opening the new transaction.
    private func beginTransaction(frameSeq: UInt32, baseFrameSeq: UInt32, generation: UInt32) {
        if let openFrameSeq {
            // Double-begin = truncation of the previous frame.
            reject(
                .beginWhileOpen(openFrameSeq: openFrameSeq, incomingFrameSeq: frameSeq),
                frameSeq: openFrameSeq,
                logReason: "begin_frame while a transaction was open"
            )
        }
        openFrameSeq = frameSeq
        openBaseFrameSeq = baseFrameSeq
        openGeneration = generation
        openGenerationIsStale = hasCommitted && generation < lastCommittedGeneration
        openPresentationTarget = nil
        // Seed the builder from the prior committed editor snapshot — the single
        // semantic authority — never from the resident-window backing or mutable
        // FrameState mirrors (#2999 AC6). Base-0 keyframes start empty regardless.
        beginStageInterval(frameSeq: frameSeq)
        let priorSnapshot = committedEditorSnapshot
        transactionBuilder = PreparedFrameTransactionBuilder(
            frameSeq: frameSeq,
            baseFrameSeq: baseFrameSeq,
            generation: generation,
            committedWindows: priorSnapshot?.windowContents ?? [:],
            committedResidentSemantics: priorSnapshot?.windowResidentSemantics ?? [:],
            committedGutters: priorSnapshot?.windowGutters ?? [:],
            committedIndentGuides: priorSnapshot?.windowIndentGuides ?? [:],
            committedMetadata: priorSnapshot?.metadata ?? .empty,
            registeredFontIds: registeredFontIds,
            committedTranscript: guiState.agentChatState.transcriptSnapshot,
            committedPeek: guiState.subagentPeekState.metadata,
            committedPeekTranscript: guiState.subagentPeekState.transcript.transcriptSnapshot,
            stagingLimit: resourcePolicy.staging.weight,
            residentLimit: resourcePolicy.resident.weightPerWindow
        )
        if baseFrameSeq == 0 && resyncRecoveryState == .awaitingKeyframe {
            resyncRecoveryState = .keyframeInFlight
        }
    }

    /// Closes, freezes, and publishes the open transaction. Validation completes
    /// before `publish(_:)` is entered, so a rejected frame has no observable writes.
    private func commitTransaction(frameSeq: UInt32, inputSeq: UInt32) {
        endStageInterval()
        if openGenerationIsStale {
            openFrameSeq = nil
            transactionBuilder = nil
            openGenerationIsStale = false
            return
        }
        guard let open = openFrameSeq else {
            reject(
                .commitWithoutBegin(frameSeq: frameSeq),
                frameSeq: frameSeq,
                logReason: "commit_frame with no open transaction"
            )
            return
        }
        guard frameSeq == open else {
            reject(
                .commitSequenceMismatch(openFrameSeq: open, commitFrameSeq: frameSeq),
                frameSeq: open,
                logReason: "commit_frame seq \(frameSeq) != open begin seq \(open)"
            )
            return
        }
        guard !hasCommitted || frameSeq > lastCommittedFrameSeq else {
            reject(
                .frameSequenceNotIncreasing(lastFrameSeq: lastCommittedFrameSeq, incomingFrameSeq: frameSeq),
                frameSeq: frameSeq,
                logReason: "frame_seq \(frameSeq) is not newer than \(lastCommittedFrameSeq)"
            )
            return
        }

        let baseValid = openBaseFrameSeq == 0 ||
            (hasCommitted && openBaseFrameSeq == lastCommittedFrameSeq)
        guard baseValid else {
            reject(
                .baseSequenceMismatch(expectedFrameSeq: lastCommittedFrameSeq, actualBaseFrameSeq: openBaseFrameSeq),
                frameSeq: frameSeq,
                logReason: "base_frame_seq \(openBaseFrameSeq) != last committed \(lastCommittedFrameSeq)"
            )
            return
        }
        guard let transactionBuilder else {
            reject(.decodeFailure(frameSeq: frameSeq), frameSeq: frameSeq, logReason: "missing frame builder")
            return
        }

        let freezeInterval = frameTransactionSignposter.beginInterval("FrameFreeze", id: .exclusive, "frame=\(frameSeq, privacy: .public)")
        let frozen = transactionBuilder.freeze(requiredThemeSlots: Self.requiredThemeSlots, frameState: frameState, themeColors: guiState.themeColors)
        frameTransactionSignposter.endInterval("FrameFreeze", freezeInterval)
        switch frozen {
        case .failure(let rejection):
            reject(rejection, frameSeq: frameSeq, logReason: rejection.logDescription)
            return
        case .success(let transaction):
            let clearsResync = openBaseFrameSeq == 0 && resyncRecoveryState == .keyframeInFlight
            if clearsResync { resyncRecoveryState = .clean }

            // Install committed identity before semantic state. Any later callback
            // must observe this same transaction.
            lastCommittedFrameSeq = frameSeq
            lastCommittedGeneration = openGeneration
            lastCommittedInputSeq = inputSeq
            hasCommitted = true
            lastTerminalRejection = nil
            openFrameSeq = nil
            self.transactionBuilder = nil
            let publishInterval = frameTransactionSignposter.beginInterval("FramePublish", id: .exclusive, "frame=\(frameSeq, privacy: .public)")
            publish(transaction, clearsResync: clearsResync)
            guiState.pickerState.acknowledgeNavigation(inputSequence: inputSeq)
            frameTransactionSignposter.endInterval("FramePublish", publishInterval)
            openPresentationTarget = nil
        }

        os_signpost(.event, log: renderLog, name: "SemanticApply", "frame=%{public}u input=%{public}u", frameSeq, inputSeq)
        if pendingPresentationInputSeq != 0, pendingPresentationInputSeq != inputSeq {
            latency.discard(seq: pendingPresentationInputSeq, reason: .superseded)
        }
        latency.markApplied(seq: inputSeq)
        pendingPresentationInputSeq = inputSeq
        onTransactionResult?(.applied(generation: openGeneration, frameSeq: frameSeq))
        if let firstRender = onFirstRender {
            firstRender()
            onFirstRender = nil
        }
        onFramePresented?()
        onFrameReady?()
    }

    /// The sole committed-GUI publication boundary.
    private func publish(_ transaction: PreparedFrameTransaction, clearsResync: Bool) {
        var finalImpact = transaction.impact
        if clearsResync { finalImpact.formUnion(.windowOverlay) }
        let committed = GUICommittedFrame(
            connectionID: connectionID,
            generation: transaction.generation,
            frameSeq: transaction.frameSeq
        )
        let priorSnapshot = committedEditorSnapshot
        var effects: [CommitEffect] = []
        if let theme = transaction.theme {
            apply(.guiTheme(slots: theme.slots), effects: &effects)
        }
        if let resources = transaction.resources {
            for command in resources.commands { apply(command, effects: &effects) }
        }
        // Install the committed editor snapshot — the sole editor authority — before
        // any derived projection. Editor window content/gutter/geometry/cursor/
        // split/active-window state is never mirrored back into FrameState; the
        // snapshot's own frameState carries only chrome/theme render metadata.
        if let snapshot = transaction.editorSnapshot {
            frameState = snapshot.frameState
            committedEditorSnapshot = snapshot
            gridFitReservesGutter = snapshot.gutterCol > 0
            textPresentationLeases.commit(snapshot)
            operationReadiness.observeCommitted(snapshot)
            if finalImpact.contains(.editor) {
                pendingEditorPresentationFrame = committed
            }
            // The resident-window backing is a read-only projection of the snapshot consumed by extension overlays (chrome-only GUI state); it is never the seed for the next transaction. Metadata-only snapshots do not rewrite an identical observable projection.
            if let changedWindowIds = transaction.residentProjectionWindowIds {
                projectResidentWindows(
                    from: snapshot,
                    priorSnapshot: priorSnapshot,
                    changedWindowIds: changedWindowIds,
                    effects: &effects
                )
            }
        }
        if let snapshot = committedEditorSnapshot, let fontManager {
            guiState.agentChatState.updatePromptRowPitch(
                CGFloat(fontManager.cellHeight) * CGFloat(snapshot.frameState.lineSpacing)
            )
        }
        if let metadata = transaction.metadata {
            for command in metadata.commands { apply(command, effects: &effects) }
        }
        if let chrome = transaction.chrome {
            if let transcript = chrome.transcript {
                guiState.agentChatState.publishTranscript(transcript)
            }
            if let peek = chrome.peek {
                guiState.subagentPeekState.publish(metadata: peek.metadata, transcript: peek.transcript)
            }
            for command in chrome.commands { apply(command, effects: &effects) }
        }
        if let overlays = transaction.overlays {
            for command in overlays.commands { apply(command, effects: &effects) }
            if let hoverPopup = overlays.hoverPopup { apply(hoverPopup) }
        }
        if let focus = transaction.focus {
            for command in focus.commands { apply(command, effects: &effects) }
        }
        if clearsResync { guiState.resyncState.clear() }
        appendDocumentEditedEffect(effects: &effects)
        replay(effects)
        guiState.presentationMetrics.beginCommitted(frame: committed, impact: finalImpact)
        publicationCount += 1
        lastPublicationOperationCounts = transaction.operationCounts
        lastTranscriptAccountingCounters = transaction.transcriptAccountingCounters
    }

    private func applyLocal(_ command: RenderCommand) {
        applyImmediately(command)
    }

    private func applyImmediately(_ command: RenderCommand) {
        var effects: [CommitEffect] = []
        apply(command, effects: &effects)
        appendDocumentEditedEffect(effects: &effects)
        replay(effects)
    }

    /// Emits the window's unsaved indicator once every tab command in the
    /// publication has been installed, so a frame that carries both
    /// `gui_tab_bar` and `gui_workspaces` emits at most one settled value.
    private func appendDocumentEditedEffect(effects: inout [CommitEffect]) {
        let edited = guiState.tabBarState.activeTabHasUnsavedChanges
        guard edited != lastDocumentEdited else { return }
        lastDocumentEdited = edited
        effects.append(.application(.documentEditedChanged(edited)))
    }

    /// Applies the one hover update prepared from all hover commands in a frame.
    private func apply(_ update: PreparedHoverPopupUpdate) {
        if let payload = update.payload {
            guiState.hoverPopupState.update(
                visible: payload.visible,
                anchorRow: payload.anchorRow,
                anchorCol: payload.anchorCol,
                focused: payload.focused,
                scrollOffset: payload.scrollOffset,
                rawLines: payload.lines,
                openAction: update.action
            )
        } else if let action = update.action {
            guiState.hoverPopupState.updateOpenAction(action)
        }
    }

    /// Projects the committed snapshot's window content into the resident-window
    /// backing so extension overlays (chrome-only GUI state) observe it. This is
    /// a one-way projection from the authority; the next transaction seeds from
    /// the snapshot, never from this backing (#2999 AC6). Stale windows absent
    /// from the snapshot are pruned, preserving keyframe prune behavior. Scroll
    /// presentation resets are detected against the prior committed snapshot so
    /// frontend-local scroll ownership is preserved.
    private func projectResidentWindows(
        from snapshot: CommittedEditorSnapshot,
        priorSnapshot: CommittedEditorSnapshot?,
        changedWindowIds: Set<UInt16>,
        effects: inout [CommitEffect]
    ) {
        for surface in snapshot.surfaces where changedWindowIds.contains(surface.windowId) {
            let previous = priorSnapshot?.content(for: surface.windowId)
            if shouldResetScrollPresentation(previous: previous, next: surface.content) {
                effects.append(.application(.scrollPresentationReset(windowID: surface.windowId)))
            }
        }
        let contents = snapshot.windowContents
        if let priorSnapshot {
            for surface in priorSnapshot.surfaces where surface.content.scrollPresentation?.canPanHorizontally == true
                && contents[surface.windowId] == nil {
                effects.append(.application(.scrollPresentationReset(windowID: surface.windowId)))
            }
        }
        guiState.windowContents = contents
    }

    /// Rejects one frame, leaves the last-good publication untouched, and emits
    /// exactly one typed result for the acknowledgement layer in #2739.
    private func reject(
        _ rejection: PreparedFrameRejection,
        frameSeq: UInt32?,
        logReason: String,
        generation: UInt32? = nil,
        sourceOpcode: UInt8? = nil
    ) {
        let opcodeContext = sourceOpcode.map { String(format: ", opcode=0x%02X", $0) } ?? ""
        let rejectedGeneration = generation ?? openGeneration
        let rejectedFrameSeq = frameSeq ?? 0
        let rejectedPresentationTarget = openPresentationTarget
        endStageInterval()
        openFrameSeq = nil
        openBaseFrameSeq = 0
        transactionBuilder = nil
        openGenerationIsStale = false
        openPresentationTarget = nil
        operationReadiness.reject(target: rejectedPresentationTarget)

        if case .missingWindowReference(let windowId) = rejection {
            // A row/window reference miss has a targeted BEAM recovery path. Keep
            // unrelated committed surfaces live and do not enter global base-zero
            // resync; the replacement window arrives on the acknowledged base.
            PortLogger.warn("Frame transaction missed window \(windowId) (\(logReason)\(opcodeContext)); awaiting targeted replacement")
            onTransactionResult?(.windowRefMiss(
                generation: openGeneration,
                frameSeq: rejectedFrameSeq,
                lastAppliedFrameSeq: lastCommittedFrameSeq,
                windowId: windowId
            ))
            return
        }

        let terminal = rejection.disposition == .terminalFrontendFailure
        let terminalSignature = TerminalRejectionSignature(
            generation: rejectedGeneration,
            frameSeq: rejectedFrameSeq,
            lastGoodFrameSeq: lastCommittedFrameSeq,
            reason: rejection.wireCode
        )
        guard !terminal || lastTerminalRejection != terminalSignature else { return }
        if terminal { lastTerminalRejection = terminalSignature }

        if terminal {
            resyncRecoveryState = .clean
            if guiState.resyncState.pending {
                guiState.resyncState.clear()
            }
            PortLogger.error("Frame transaction terminally rejected (\(logReason)\(opcodeContext)); preserving last-good frame \(lastCommittedFrameSeq)")
        } else {
            let shouldRequestKeyframe = resyncRecoveryState != .awaitingKeyframe
            resyncRecoveryState = .awaitingKeyframe
            PortLogger.warn("Frame transaction rejected (\(logReason)\(opcodeContext)); awaiting BEAM recovery from \(lastCommittedFrameSeq)")
            guiState.resyncState.markPending(
                lastGoodFrameSeq: lastCommittedFrameSeq,
                generation: rejectedGeneration,
                rejection: rejection.logDescription
            )
            if shouldRequestKeyframe {
                // Compatibility/test seam only. Production recovery is driven by the
                // typed onTransactionResult status wired in MingaApp.
                onRequestKeyframe?(lastCommittedFrameSeq)
            }
        }
        onTransactionResult?(.rejected(
            generation: rejectedGeneration,
            frameSeq: rejectedFrameSeq,
            lastAppliedFrameSeq: lastCommittedFrameSeq,
            reason: rejection
        ))
    }

    /// Classifies one packet failure. A trustworthy leading frame envelope is
    /// sufficient to reject the decoded packet without partially dispatching its
    /// begin-frame command or requiring a main-actor transaction to be open.
    func decodedFrameFailed(_ failure: DecodedFrameFailure) {
        if failure.error.isResourceFailure {
            if let envelope = failure.envelope {
                resourcePolicyRejected(envelope: envelope)
            } else if !resourcePolicyRejected() {
                PortLogger.error("Protocol resource error outside a frame: \(failure.error)")
            }
            return
        }
        PortLogger.error("Protocol decode error: \(failure.error)")
        if let envelope = failure.envelope {
            decodeFailed(envelope: envelope)
        } else {
            decodeFailed()
        }
    }

    /// Applies one queued decode failure only when it belongs to the live connection.
    func decodedFrameFailed(_ failure: DecodedFrameFailure, connectionID: UInt64) {
        guard isCurrentConnection(connectionID) else { return }
        decodedFrameFailed(failure)
    }

    /// Surfaced by the protocol reader when `decodeCommands` throws mid-stream.
    /// Per the AC-1 consult, a sizing failure or unknown opcode INSIDE an open
    /// transaction tightens the reader's usual warn-and-continue policy: the byte
    /// boundaries are no longer trustworthy, so we invalidate and resync. Outside
    /// a transaction there is nothing staged to discard, so the reader keeps its
    /// existing log-and-continue behavior.
    func decodeFailed() {
        guard let openFrameSeq else { return }
        reject(
            .decodeFailure(frameSeq: openFrameSeq),
            frameSeq: openFrameSeq,
            logReason: "decode failure inside an open transaction"
        )
    }

    /// Publishes a correlated retryable result when whole-packet decoding fails
    /// after a valid leading begin-frame command. The packet never mutates staged,
    /// committed, or visible state.
    private func decodeFailed(envelope: FrameEnvelope) {
        guard admitCorrelatedFailure(envelope) else { return }
        reject(
            .decodeFailure(frameSeq: envelope.frameSeq),
            frameSeq: envelope.frameSeq,
            logReason: "correlated packet decode failure",
            generation: envelope.generation
        )
    }

    /// Rejects the open frame under the deterministic hard resource policy.
    /// The last-good semantic publication remains active and no keyframe is requested.
    @discardableResult
    func resourcePolicyRejected() -> Bool {
        guard let openFrameSeq else { return false }
        reject(
            .resourcePolicy,
            frameSeq: openFrameSeq,
            logReason: "frontend resource policy exceeded"
        )
        return true
    }

    /// Publishes a correlated terminal result when decode failed before the
    /// transaction crossed actor isolation. Last-good semantic state is untouched.
    func resourcePolicyRejected(envelope: FrameEnvelope) {
        guard admitCorrelatedFailure(envelope) else { return }
        reject(
            .resourcePolicy,
            frameSeq: envelope.frameSeq,
            logReason: "frontend decode resource policy exceeded",
            generation: envelope.generation
        )
    }

    private func admitCorrelatedFailure(_ envelope: FrameEnvelope) -> Bool {
        if hasCommitted {
            if envelope.generation < lastCommittedGeneration { return false }
            if envelope.generation == lastCommittedGeneration,
               envelope.frameSeq <= lastCommittedFrameSeq { return false }
        }
        if let lastCorrelatedFailure {
            if envelope.generation < lastCorrelatedFailure.generation { return false }
            if envelope.generation == lastCorrelatedFailure.generation,
               envelope.frameSeq <= lastCorrelatedFailure.frameSeq { return false }
        }
        lastCorrelatedFailure = CorrelatedFailureIdentity(
            generation: envelope.generation,
            frameSeq: envelope.frameSeq
        )
        return true
    }

    /// Test seam: apply a single command directly to the presented state,
    /// bypassing the frame-transaction machinery. Production code never calls
    /// this; it routes through `dispatch`. Routing/setup tests use it to assert a
    /// command's mutation without bracketing every call in begin/commit.
    func applyForTesting(_ command: RenderCommand) {
        if case .guiAgentTranscript(let mode, let epoch, let truncated, let trimFront, let baseCount, let messages) = command {
            _ = guiState.agentChatState.applyTranscript(
                mode: mode,
                epoch: epoch,
                truncated: truncated,
                trimFront: Int(trimFront),
                baseCount: Int(baseCount),
                messages: messages
            )
            return
        }
        applyImmediately(command)
    }

    // MARK: - View-driven FrameState mutations

    /// Applies a view-derived viewport resize. The cell-grid dimensions depend on
    /// the NSView's pixel size and font metrics, which the BEAM cannot know, so
    /// the trigger is an AppKit event (font change, window resize, line-spacing
    /// change) rather than a protocol opcode. Routing it here keeps
    /// `CommandDispatcher` the single writer to `FrameState`: every mutation has
    /// one place to add logging, ordering checks, or BEAM coordination. The view
    /// still sends the `sendResize`/`sendReady` event itself, since that is a
    /// view-to-BEAM event, not state.
    func applyViewportResize(newCols: UInt16, newRows: UInt16) {
        frameState.resize(newCols: newCols, newRows: newRows)
    }

    /// Previews Help only when no higher-priority picker or completion covers it.
    func previewAgentHelpNavigation(_ event: NSEvent, in window: NSWindow?) {
        guard !guiState.pickerState.visible, guiState.completionState.content == nil else { return }
        guiState.agentHelpState.previewNavigation(event, in: window)
    }

    /// Applies a zero-latency local file-tree navigation preview when the BEAM marks the current tree model as eligible.
    /// The key still goes to the BEAM; this only moves the transient selection highlight until the next authoritative file-tree payload reconciles it.
    @discardableResult
    func previewFileTreeNavigation(codepoint: UInt32, modifiers: UInt8) -> Bool {
        guard modifiers == 0, !guiState.agentHelpState.visible else { return false }

        let delta: Int
        switch codepoint {
        case FileTreeNavigationCodepoints.downKey, FileTreeNavigationCodepoints.downArrow:
            delta = 1
        case FileTreeNavigationCodepoints.upKey, FileTreeNavigationCodepoints.upArrow:
            delta = -1
        default:
            return false
        }
        return guiState.fileTreeState.previewNavigation(delta: delta)
    }

    @discardableResult
    func previewCompletionNavigation(codepoint: UInt32, modifiers: UInt8) -> Bool {
        let delta: Int
        if modifiers == CompletionNavigationCodepoints.ctrlModifier {
            switch codepoint {
            case CompletionNavigationCodepoints.ctrlN:
                delta = 1
            case CompletionNavigationCodepoints.ctrlP:
                delta = -1
            default:
                return false
            }
        } else if modifiers == 0 {
            switch codepoint {
            case CompletionNavigationCodepoints.downArrow:
                delta = 1
            case CompletionNavigationCodepoints.upArrow:
                delta = -1
            default:
                return false
            }
        } else {
            return false
        }
        return guiState.completionState.previewNavigation(delta: delta)
    }

    /// Moves the local picker highlight for a key press that is also sent to the BEAM.
    /// It moves only for a key the BEAM listed as picker movement, so the preview cannot disagree with the picker keymap scope: every other key edits the query or runs another command there.
    @discardableResult
    func previewPickerNavigation(codepoint: UInt32, modifiers: UInt8, sequence: UInt32) -> Bool {
        guiState.pickerState.previewNavigation(codepoint: codepoint, modifiers: modifiers, sequence: sequence)
    }

    /// Install one domain command into the presented FrameState/GUIState and
    /// append any externally observable work to `effects`. It must NOT handle
    /// frame markers (begin/commit) — those drive the transaction state machine
    /// in `dispatch`/`commitTransaction`, not the presented state.
    private func apply(_ command: RenderCommand, effects: inout [CommitEffect]) {
        switch command {
        case .setCursorShape:
            // The editor-global cursor shape is frozen into the committed
            // snapshot's metadata during freeze; publication does not mirror it
            // back into FrameState (#2999 AC6).
            break

        case .presentationTarget, .presentationOperation:
            // Correlation commands are consumed by staging or the readiness owner.
            break

        case .beginFrame, .commitFrame:
            // Frame markers drive the transaction state machine in `dispatch`,
            // not the presented state. They are intercepted before `apply` is
            // called and are never staged into a prepared transaction, so reaching
            // here means a routing bug.
            PortLogger.warn("Frame marker reached apply(_:); transaction routing bug")

        case .setTitle(let title):
            effects.append(.application(.titleChanged(title)))

        case .setWindowBg(let r, let g, let b):
            let rgb: UInt32 = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            frameState.defaultBg = rgb
            effects.append(.application(.windowBackgroundChanged(red: r, green: g, blue: b)))
            effects.append(.infoLog("Window bg received: r=\(r) g=\(g) b=\(b)"))

        case .setLinkCursor(let active):
            effects.append(.application(.linkCursorChanged(active)))

        case .protocolError(let message):
            // The BEAM rejected this frontend's handshake protocol_version, so
            // we will never reach ready. Latch the blocking overlay during state
            // installation and defer the port log until the frame is complete.
            guiState.protocolErrorState.present(message: message)
            effects.append(.errorLog("Protocol error from BEAM: \(message)"))

        case .applicationQuitResponse(let response):
            effects.append(.applicationQuitResponse(response))

        case .agentDesktopNotification(let notification):
            effects.append(.application(.agentDesktopNotification(notification)))

        case .guiFileLocationAction(let action):
            effects.append(.application(.nativeFileLocationAction(action)))

        case .guiRequest:
            break

        case .setFont(let family, let size, let ligatures, let weight):
            effects.append(.application(.fontChanged(
                family: family, size: size, ligatures: ligatures, weight: weight
            )))

        case .setFontFallback(let families):
            fontManager?.setFallbackFonts(families)

        case .registerFont(let id, let family):
            fontManager?.registerFont(id: id, name: family)
            registeredFontIds.insert(id)

        case .guiConfigState(let configState):
            guiState.settingsState.apply(configState: configState)

        case .guiMenuBar(let items):
            guiState.menuBarState.update(items)

        case .guiNotifications(let notifications):
            guiState.notificationCenterState.update(rawNotifications: notifications)

        case .guiEditTimeline(let visible, let viewingIndex, let entries, let files, let generation):
            guiState.editTimelineState.update(visible: visible, viewingIndex: viewingIndex, wireEntries: entries, wireFiles: files, generation: generation)

        case .guiTasksDrawer(let drawer):
            guiState.tasksDrawerState.update(drawer)

        case .guiDiagnosticsDrawer(let drawer):
            guiState.diagnosticsDrawerState.update(drawer)

        case .guiTheme(let slots):
            guiState.replaceTheme(slots: slots)
            let tc = guiState.themeColors
            frameState.gutterColors = GutterThemeColors(
                fg: tc.gutterFgRGB,
                currentFg: tc.gutterCurrentFgRGB,
                errorFg: tc.gutterErrorFgRGB,
                warningFg: tc.gutterWarningFgRGB,
                infoFg: tc.gutterInfoFgRGB,
                hintFg: tc.gutterHintFgRGB,
                foldFg: tc.gutterFoldFgRGB,
                gitAddedFg: tc.gitAddedFgRGB,
                gitModifiedFg: tc.gitModifiedFgRGB,
                gitDeletedFg: tc.gitDeletedFgRGB
            )

        case .guiTabBar(let activeIndex, let tabs):
            guiState.tabBarState.update(activeIndex: activeIndex, entries: tabs)

        case .guiEmptyState(let visible, let header, let focusedId, let sections):
            if visible {
                guiState.emptyStateState.update(header: header, focusedId: focusedId, sections: sections)
            } else {
                guiState.emptyStateState.hide()
            }

        case .guiWorkspaces(let version, let activeWorkspaceId, let mode, let flags, let workspaces, let visibleTabs):
            let snapshot = WorkspacePresentationSnapshot(version: version, activeWorkspaceId: activeWorkspaceId, mode: mode, flags: flags, workspaces: workspaces, visibleTabs: visibleTabs)
            guiState.workspaceState.install(snapshot)
            guiState.tabBarState.install(snapshot)


        case .guiAgentContext(let visible, let task, let dispatchTimestamp, let status, let canApprove, let progress, let todos):
            guiState.agentContextBarState.update(visible: visible, task: task, dispatchTimestamp: dispatchTimestamp,
                                                  status: status, canApprove: canApprove, progress: progress, todos: todos)

        case .guiIndentGuides:
            // Indent guides are owned by the committed snapshot's surfaces; the
            // freeze builds them from staged state and publication never mirrors
            // them into FrameState (#2999 AC6).
            break

        case .guiLineSpacing(let spacing):
            let newSpacing = max(spacing, 1.0)
            frameState.lineSpacing = newSpacing
            if lastLineSpacing != newSpacing {
                lastLineSpacing = newSpacing
                effects.append(.application(.lineSpacingChanged(newSpacing)))
            }

        case .guiCursorAnimation(let enabled):
            effects.append(.application(.cursorAnimationChanged(enabled)))

        case .guiFocusOwner(let owner):
            // The policy owns the observable mirror as well as the native effect.
            // Delivery occurs only after this frame has passed atomic validation.
            effects.append(.application(.focusOwnerChanged(owner)))

        case .clipboardWrite(let target, let text):
            effects.append(.clipboardWrite(target: target, text: text))

        case .guiObservatory(let visible, _, let nodes):
            if visible {
                guiState.observatoryState.update(visible: true, rawNodes: nodes)
            } else {
                guiState.observatoryState.hide()
            }

        case .guiFileTree(let version, let treeFlags, let treeState, let generation, let selectedId, let treeWidth, let rootPath, let errorReason, let entries, let empty):
            let visible = treeState != FileTreeVisibilityState.hidden.rawValue
            let focused = treeFlags & 0x02 != 0
            if visible {
                guiState.fileTreeState.update(version: version, generation: generation, treeFlags: treeFlags, selectedId: selectedId, focused: focused, treeWidth: treeWidth, rootPath: rootPath, rawEntries: entries, treeState: treeState, errorReason: errorReason, empty: empty)
            } else {
                guiState.fileTreeState.hide(rootPath: rootPath)
            }

        case .guiFileTreeSelection(let generation, let selectedId, let focused):
            guiState.fileTreeState.updateSelection(generation: generation, selectedId: selectedId, focused: focused)

        case .guiCompletion(let visible, let anchorRow, let anchorCol, let selectedIndex, let selectedItemID, let items, let documentation, let totalCount, let matchedCount, let incomplete, let generation):
            guiState.completionState.update(visible: visible, anchorRow: anchorRow, anchorCol: anchorCol, selectedIndex: selectedIndex, selectedItemID: selectedItemID, rawItems: items, documentation: documentation, totalCount: totalCount, matchedCount: matchedCount, incomplete: incomplete, generation: generation)

        case .guiCompletionSelection(let generation, let selectedItemID, let documentation):
            guiState.completionState.updateSelection(generation: generation, selectedItemID: selectedItemID, documentation: documentation)

        case .guiWhichKey(let model):
            if model.visible {
                guiState.whichKeyState.update(model)
            } else {
                guiState.whichKeyState.hide()
            }

        case .guiBreadcrumb(let segments):
            guiState.breadcrumbState.update(segments: segments)

        case .guiStatusBar(let update):
            guiState.statusBarState.update(from: update)
            guiState.feedbackState.update(message: update.message)
            frameState.totalLineCount = update.lineCount
            if update.mode != lastMode {
                lastMode = update.mode
                effects.append(.application(.accessibilityModeChanged(guiState.statusBarState.modeName)))
            }
            if update.needsYouCount != lastNeedsYouCount {
                lastNeedsYouCount = update.needsYouCount
                effects.append(.application(.needsYouCountChanged(update.needsYouCount)))
            }

        case .guiPicker(let visible, let selectedIndex, let filteredCount, let totalCount, let title, let query, let hasPreview, let items, let modePrefix, let loadStatus, let queryGeneration, let acknowledgedQueryEditSeq, let activationGeneration, let listRevision, let empty, let listKeys, let keys, let enterSelects, let hints):
            if visible {
                guiState.pickerState.update(visible: true, selectedIndex: selectedIndex, filteredCount: filteredCount, totalCount: totalCount, title: title, query: query, hasPreview: hasPreview, rawItems: items, modePrefix: modePrefix, loadStatus: loadStatus, queryGeneration: queryGeneration, acknowledgedQueryEditSeq: acknowledgedQueryEditSeq, activationGeneration: activationGeneration, listRevision: listRevision, empty: empty, listKeys: listKeys, keys: keys, enterSelects: enterSelects, hints: hints)
            } else {
                guiState.pickerState.hide()
            }

        case .guiPickerSelection(let generation, let selectedItemID):
            guiState.pickerState.updateSelection(generation: generation, selectedItemID: selectedItemID)

        case .guiActMenu(let menu):
            if menu != nil { guiState.pickerState.discardNavigationPreview() }
            guiState.actMenuState.update(menu)

        case .guiPickerPreview(let visible, let lines):
            if visible {
                guiState.pickerState.updatePreview(lines: lines)
            } else {
                guiState.pickerState.clearPreview()
            }

        case .guiAgentChat(let visible, let status, let model, let thinkingLevel, let prompt, let promptLineCount, let promptCursorLine, let promptCursorCol, let promptMode, let promptVisibleRows, let promptCompletion, _, _, let draftAttachmentCount, let draftAttachmentOffer, let question, let stopTarget, let promptPresentation, let queueTarget, let lifecycle, let composerHints, let continueTarget, let promptFocused):
            let wasVisible = guiState.agentChatState.visible
            if visible {
                guiState.agentChatState.update(visible: true, status: status, model: model, thinkingLevel: thinkingLevel, prompt: prompt, promptLineCount: promptLineCount, promptCursorLine: promptCursorLine, promptCursorCol: promptCursorCol, promptMode: promptMode, promptVisibleRows: promptVisibleRows, promptCompletion: promptCompletion, draftAttachmentCount: draftAttachmentCount, draftAttachmentOffer: draftAttachmentOffer, question: question, stopTarget: stopTarget, promptPresentation: promptPresentation, queueTarget: queueTarget, lifecycle: lifecycle, composerHints: composerHints, continueTarget: continueTarget, promptFocused: promptFocused)
            } else {
                guiState.agentChatState.hide()
            }
            if guiState.agentChatState.visible != wasVisible {
                effects.append(.application(.agentChatVisibilityChanged(guiState.agentChatState.visible)))
            }

        case .guiAgentQueue(let snapshot):
            guiState.agentQueueState.update(snapshot)

        case .guiAgentHelp(let visible, let groups):
            guiState.agentHelpState.update(visible: visible, groups: groups)

        case .guiAgentTranscript, .guiSubagentPeek, .guiSubagentPeekTranscript:
            // Prepared transactions publish the validated value snapshot directly.
            // Reaching this path would bypass all-or-nothing transcript validation.
            assertionFailure("resident Agent updates must be prepared before publication")

        case .guiGutterSeparator(_, let r, let g, let b):
            let rgb: UInt32 = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            // Use the gutter fg color for the scroll indicator. The active gutter
            // column now lives on the committed snapshot's metadata (#2999 AC6).
            frameState.scrollIndicatorColor = rgb
            frameState.gutterSeparatorColor = rgb

        case .guiCursorline(let row, let r, let g, let b):
            let rgb: UInt32 = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            frameState.cursorlineRow = row
            frameState.cursorlineBg = rgb

        case .guiGutter, .guiTextPresentation, .guiResidentSemantics:
            // Gutter geometry and the active window are owned by the committed
            // snapshot's surfaces and metadata; publication never mirrors them
            // back into FrameState (#2999 AC6).
            break

        case .guiWindowContent(let data):
            let previous = guiState.windowContents[data.windowId]
            guiState.windowContents[data.windowId] = data
            if shouldResetScrollPresentation(previous: previous, next: data) {
                effects.append(.application(.scrollPresentationReset(windowID: data.windowId)))
            }

        case .guiWindowOverlayDelta(let delta):
            guard let current = guiState.windowContents[delta.windowId] else { break }
            guard let updated = current.applyingOverlayDelta(delta) else { break }
            guiState.windowContents[delta.windowId] = updated

        case .guiWindowViewportDelta(let delta), .guiWindowRowsDelta(let delta):
            guard let current = guiState.windowContents[delta.windowId] else { break }
            guard current.contentEpoch == delta.contentEpoch else { break }
            guard let updated = current.applyingRowsDelta(delta) else {
                guiState.windowContents.removeValue(forKey: delta.windowId)
                break
            }
            guiState.windowContents[delta.windowId] = updated
            if shouldResetScrollPresentation(previous: current, next: updated) {
                effects.append(.application(.scrollPresentationReset(windowID: delta.windowId)))
            }

        case .guiBottomPanel(let visible, let activeTabIndex, let heightPercent, let filterPreset, let tabs, let entries):
            if visible {
                let panelTabs = tabs.enumerated().map { (i, t) in
                    BottomPanelTab(id: i, tabType: t.tabType, name: t.name)
                }
                guiState.bottomPanelState.update(
                    visible: true,
                    activeTabIndex: Int(activeTabIndex),
                    heightPercent: Int(heightPercent),
                    filterPreset: filterPreset,
                    tabs: panelTabs
                )
                if !entries.isEmpty {
                    guiState.bottomPanelState.messagesState.appendEntries(entries)
                }
            } else {
                guiState.bottomPanelState.hide()
            }


        case .guiMinibuffer(let visible, let mode, let cursorPos, let prompt,
                             let input, let context, let selectedIndex,
                             let totalCandidates, let candidates, let generation):
            if visible {
                guiState.minibufferState.update(
                    visible: true, mode: mode, cursorPos: cursorPos,
                    prompt: prompt, input: input, context: context,
                    selectedIndex: selectedIndex, totalCandidates: totalCandidates, generation: generation,
                    rawCandidates: candidates
                )
            } else {
                guiState.minibufferState.hide()
            }

        case .guiHoverPopup(let visible, let anchorRow, let anchorCol,
                             let focused, let scrollOffset, let lines):
            guiState.hoverPopupState.update(
                visible: visible, anchorRow: anchorRow, anchorCol: anchorCol,
                focused: focused, scrollOffset: scrollOffset, rawLines: lines
            )

        case .guiHoverAction(let offer):
            guiState.hoverPopupState.updateOpenAction(offer)

        case .guiSignatureHelp(let visible, let anchorRow, let anchorCol,
                                let activeSignature, let activeParameter, let signatures):
            guiState.signatureHelpState.update(
                visible: visible, anchorRow: anchorRow, anchorCol: anchorCol,
                activeSignature: activeSignature, activeParameter: activeParameter,
                rawSignatures: signatures
            )

        case .guiSplitSeparators:
            // Split separator geometry is frozen into the committed snapshot's
            // metadata during freeze; publication does not mirror it back into
            // FrameState (#2999 AC6).
            break

        case .guiFloatPopup(let visible, let width, let height, let title, let lines):
            guiState.floatPopupState.update(
                visible: visible, width: width, height: height,
                title: title, lines: lines
            )

        case .guiGitStatus(let repoState, let syncing, let ahead, let behind, let branchName, let rawEntries, let rawToast, let entryBasePath, let lastCommitMessage, let stashCount, let toastID, let panelID, let commitTargetID, let empty):
            let parsedRepoState = GitRepoState(rawValue: repoState) ?? .notARepo
            let toast: (String, ToastLevel, ToastAction)? = rawToast.map { t in
                let parsedLevel = ToastLevel(rawValue: t.level)
                let parsedAction = ToastAction(rawValue: t.action)
                if parsedLevel == nil || parsedAction == nil {
                    effects.append(.warningLog(
                        "Invalid git toast metadata: level=\(t.level) action=\(t.action)"
                    ))
                }
                return (t.message, parsedLevel ?? .error, parsedAction ?? .none)
            }

            if panelID == 0 {
                guiState.gitStatusState.hide(syncing: syncing, toast: toast, toastID: toastID)
            } else {
                let entries = rawEntries.compactMap { raw -> GitStatusEntry? in
                    guard let section = GitStatusSection(rawValue: raw.section) else {
                        effects.append(.warningLog("Invalid git status section: \(raw.section)"))
                        return nil
                    }
                    let status = GitFileStatus(rawValue: raw.status) ?? .unknown
                    if status == .unknown && raw.status != GitFileStatus.unknown.rawValue {
                        effects.append(.warningLog("Invalid git file status: \(raw.status)"))
                    }
                    return GitStatusEntry(
                        pathHash: raw.pathHash,
                        section: section,
                        status: status,
                        path: raw.path
                    )
                }
                guiState.gitStatusState.update(
                    repoState: parsedRepoState,
                    branchName: branchName,
                    ahead: ahead,
                    behind: behind,
                    syncing: syncing,
                    entries: entries,
                    toast: toast,
                    entryBasePath: entryBasePath,
                    lastCommitMessage: lastCommitMessage,
                    stashCount: stashCount,
                    toastID: toastID,
                    panelID: panelID,
                    commitTargetID: commitTargetID,
                    cleanTree: empty
                )
            }

        case .guiExtensionOverlay(let entries):
            guiState.extensionOverlayState.update(entries)

        case .guiExtensionPanel(let panels):
            guiState.extensionPanelState.update(panels)

        case .guiExtensionRuntime(let message):
            effects.append(.extensionRuntime(message))

        case .guiSearchState(let active, let matchCount, let currentIndex, let flags, let query, let sessionID, let acknowledgedEditSeq, let status):
            guiState.searchState.update(active: active, matchCount: matchCount, currentIndex: currentIndex, flags: flags, query: query, sessionID: sessionID, acknowledgedEditSeq: acknowledgedEditSeq, status: status)

        case .guiSidebars(_, let activeId, let sidebars):
            guiState.sidebarHostState.update(activeId: activeId, sidebars: sidebars)
        }
    }

    // MARK: - Local presentation

    enum TransformKind {
        case offset
        case identity
    }

    private func shouldResetScrollPresentation(previous: GUIWindowContent?, next: GUIWindowContent) -> Bool {
        if next.scrollPresentation?.resetRequired == true { return true }
        guard let previous, previous !== next else { return false }
        if previous.rowStore.mode != next.rowStore.mode,
           previous.rowStore.mode == .residentWrapped || next.rowStore.mode == .residentWrapped {
            return true
        }
        // An edit or hydration may change the absolute visual coordinate basis without
        // changing the epoch. Do not reconcile that change as a wheel acknowledgment.
        if next.rowStore.mode == .residentWrapped,
           next.rowStoreOperationCounters.fullResets > 0 || next.rowStoreOperationCounters.splices > 0 {
            return true
        }
        guard let prev = previous.scrollPresentation else { return false }
        guard let next = next.scrollPresentation else { return true }
        if next.isWrapped != prev.isWrapped { return true }
        if prev.canPanHorizontally, !next.canPanHorizontally { return true }
        // #2661: a strictly newer scroll-authority sequence means the BEAM
        // committed a fresh authoritative anchor (a jump racing a local
        // scroll report), even in the rare case where the jump coincidentally
        // lands on the same anchor key as the frontend's own in-flight offset.
        if next.scrollSeq > prev.scrollSeq { return true }
        // Overlapping frame lineages can regress the sequence; retain anchor-key invalidation for those frames.
        if next.scrollSeq < prev.scrollSeq { return !next.isSameAnchorKey(as: prev) }
        // Anchor movement with unchanged authority is an acknowledgment of local scrolling.
        return next.contentEpoch != prev.contentEpoch || next.layoutGeneration != prev.layoutGeneration
    }

    func discardLocalPresentation(_ kind: TransformKind, windowId: UInt16 = 0) {
        switch kind {
        case .offset:
            replay([.application(.scrollPresentationReset(windowID: windowId))])
        case .identity:
            break
        }
    }

    private func replay(_ effects: [CommitEffect]) {
        for effect in effects {
            switch effect {
            case .application(let applicationEffect):
                applicationEffectSink(applicationEffect)
            case .clipboardWrite(let target, let text):
                handleClipboardWrite(target: target, text: text)
            case .extensionRuntime(let message):
                guiState.frontendExtensions.dispatch(message)
            case .applicationQuitResponse(let response):
                onApplicationQuitResponse?(response)
            case .infoLog(let message):
                PortLogger.info(message)
            case .warningLog(let message):
                PortLogger.warn(message)
            case .errorLog(let message):
                PortLogger.error(message)
            }
        }
    }

    // MARK: - Clipboard

    private func handleClipboardWrite(target: UInt8, text: String) {
        let pasteboard: NSPasteboard
        if target == 1 {
            pasteboard = NSPasteboard(name: .find)
        } else {
            pasteboard = NSPasteboard.general
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

}
