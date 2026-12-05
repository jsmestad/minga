/// Value-semantic frame preparation and validation.
///
/// Commands are classified while a frame is staged. Window deltas are resolved
/// against the last-good snapshot immediately, so publication never has to scan
/// the command stream or look up a live reference that was not validated first.

import Foundation
import MingaProtocol
import MingaUI

extension GUIFrameImpact {
    /// Exhaustive semantic dependency graph from protocol commands to consumer regions.
    static func impact(for command: RenderCommand) -> GUIFrameImpact {
        switch command {
        case .guiTheme:
            return .all

        case .guiWindowContent, .guiWindowOverlayDelta, .guiWindowViewportDelta,
             .guiWindowRowsDelta, .guiResidentSemantics, .guiLineSpacing, .setFont, .setFontFallback,
             .registerFont:
            return [.editor, .editorOverlay]

        case .setCursorShape, .setLinkCursor, .presentationTarget, .guiTextPresentation,
             .guiGutterSeparator, .guiCursorline,
             .guiGutter, .guiIndentGuides, .guiCursorAnimation,
             .guiSplitSeparators, .guiAgentTranscript:
            return .editor

        case .guiTaskReview:
            return .editor

        case .guiAgentHelp, .guiAgentQueue, .guiSubagentPeek, .guiSubagentPeekTranscript, .guiConversationRect:
            return .editor

        case .guiCompletion, .guiCompletionSelection, .guiHoverPopup, .guiHoverAction,
             .guiSignatureHelp, .guiExtensionOverlay:
            return .editorOverlay

        case .guiWhichKey, .guiPicker, .guiPickerSelection, .guiPickerPreview,
             .guiActMenu, .guiFloatPopup, .guiNotifications, .guiExtensionRuntime, .protocolError:
            return .windowOverlay

        case .guiFileTree, .guiFileTreeSelection, .guiObservatory,
             .guiGitStatus,
             .guiEditTimeline, .guiTasksDrawer, .guiDiagnosticsDrawer, .guiQuickfixDrawer,
             .guiMinibuffer, .guiSearchState, .guiSidebars:
            return .shell

        case .guiStatusBar, .guiAgentChat, .guiEmptyState:
            return [.shell, .editor]

        case .guiOutputDrawer, .guiExtensionPanel:
            return [.shell, .windowOverlay]

        case .beginFrame, .commitFrame, .presentationOperation, .setTitle, .setWindowBg,
             .clipboardWrite, .guiConfigState, .guiMenuBar, .guiFocusOwner:
            return []

        case .applicationQuitResponse, .agentDesktopNotification, .guiRequest, .guiFileLocationAction:
            return []
        }
    }
}

/// The single typed result consumed by the frame-status protocol in #2739.
enum FrameTransactionResult: Sendable, Equatable {
    case applied(generation: UInt32, frameSeq: UInt32)
    case rejected(generation: UInt32, frameSeq: UInt32, lastAppliedFrameSeq: UInt32, reason: PreparedFrameRejection)
    case windowRefMiss(generation: UInt32, frameSeq: UInt32, lastAppliedFrameSeq: UInt32, windowId: UInt16)

    /// The production return edge, shared by the app and transcript replay.
    var outboundAction: OutboundAction {
        switch self {
        case .applied(let generation, let seq):
            return .frameApplied(generation: generation, frameSequence: seq)
        case .rejected(let generation, let seq, let last, let reason):
            return .frameRejected(generation: generation, frameSequence: seq,
                                  lastAppliedFrameSequence: last, reason: reason.wireCode,
                                  disposition: reason.disposition.rawValue)
        case .windowRefMiss(let generation, let seq, let last, let window):
            return .windowReferenceMiss(generation: generation, frameSequence: seq,
                                        lastAppliedFrameSequence: last, windowID: window)
        }
    }
}

/// A rejection is complete and stable before any observable state is changed.
enum PreparedFrameRejection: Error, Sendable, Equatable {
    case beginWhileOpen(openFrameSeq: UInt32, incomingFrameSeq: UInt32)
    case commitWithoutBegin(frameSeq: UInt32)
    case commitSequenceMismatch(openFrameSeq: UInt32, commitFrameSeq: UInt32)
    case frameSequenceNotIncreasing(lastFrameSeq: UInt32, incomingFrameSeq: UInt32)
    case baseSequenceMismatch(expectedFrameSeq: UInt32, actualBaseFrameSeq: UInt32)
    case missingTheme
    case incompleteTheme(missingSlots: [UInt8])
    case missingWindowReference(windowId: UInt16)
    case missingWindowGeometry(windowId: UInt16)
    case missingWindowGutter(windowId: UInt16)
    case incompatibleWindowGeometry(windowId: UInt16)
    case invalidActiveWindow(windowId: UInt16)
    case windowEpochMismatch(windowId: UInt16, expected: UInt32, actual: UInt32)
    case invalidResidentGutter(windowId: UInt16, contentEpoch: UInt32)
    case invalidRetainedRows(windowId: UInt16, contentEpoch: UInt32)
    case invalidRowSplice(windowId: UInt16, contentEpoch: UInt32)
    case missingFontResource(fontId: UInt8)
    case transcriptBeforeSeed
    case transcriptEpochMismatch
    case transcriptDesynced
    case decodeFailure(frameSeq: UInt32)
    case outOfTransactionCommand(opcode: UInt8?)
    case resourcePolicy

    /// Stable wire value generated from docs/protocol_schema.toml.
    var wireCode: UInt8 {
        switch self {
        case .beginWhileOpen: return GeneratedProtocol.FrameRejectionReason.truncation.rawValue
        case .commitWithoutBegin, .commitSequenceMismatch: return GeneratedProtocol.FrameRejectionReason.commitSequenceMismatch.rawValue
        case .frameSequenceNotIncreasing: return GeneratedProtocol.FrameRejectionReason.frameSequenceNotIncreasing.rawValue
        case .baseSequenceMismatch: return GeneratedProtocol.FrameRejectionReason.baseSequenceMismatch.rawValue
        case .missingTheme: return GeneratedProtocol.FrameRejectionReason.missingTheme.rawValue
        case .incompleteTheme: return GeneratedProtocol.FrameRejectionReason.incompleteTheme.rawValue
        case .missingWindowReference, .missingWindowGeometry, .missingWindowGutter,
             .incompatibleWindowGeometry, .invalidActiveWindow:
            return GeneratedProtocol.FrameRejectionReason.missingWindowReference.rawValue
        case .windowEpochMismatch: return GeneratedProtocol.FrameRejectionReason.windowEpochMismatch.rawValue
        case .invalidResidentGutter, .invalidRetainedRows:
            return GeneratedProtocol.FrameRejectionReason.invalidRetainedRows.rawValue
        case .missingFontResource: return GeneratedProtocol.FrameRejectionReason.missingFontResource.rawValue
        case .transcriptBeforeSeed, .transcriptEpochMismatch, .transcriptDesynced: return GeneratedProtocol.FrameRejectionReason.transcriptDesync.rawValue
        case .decodeFailure: return GeneratedProtocol.FrameRejectionReason.decodeFailure.rawValue
        case .outOfTransactionCommand: return GeneratedProtocol.FrameRejectionReason.outOfTransactionCommand.rawValue
        case .invalidRowSplice: return GeneratedProtocol.FrameRejectionReason.invalidRowSplice.rawValue
        case .resourcePolicy: return GeneratedProtocol.FrameRejectionReason.resourcePolicy.rawValue
        }
    }

    /// Resource-policy rejection is terminal by default; lineage failures recover.
    var disposition: GeneratedProtocol.FrameRejectionDisposition {
        switch self {
        case .resourcePolicy: return .terminalFrontendFailure
        default: return .retryableRecovery
        }
    }

    var logDescription: String {
        switch self {
        case .beginWhileOpen(let open, let incoming):
            return "begin_frame \(incoming) while frame \(open) was open"
        case .commitWithoutBegin(let frameSeq):
            return "commit_frame \(frameSeq) with no open transaction"
        case .commitSequenceMismatch(let open, let commit):
            return "commit_frame seq \(commit) != open begin seq \(open)"
        case .frameSequenceNotIncreasing(let last, let incoming):
            return "frame_seq \(incoming) is not newer than \(last)"
        case .baseSequenceMismatch(let expected, let actual):
            return "base_frame_seq \(actual) != last committed \(expected)"
        case .missingTheme:
            return "missing gui_theme in keyframe"
        case .incompleteTheme(let slots):
            let formatted = slots.map { String(format: "0x%02X", $0) }.joined(separator: ", ")
            return "missing gui_theme slots: \(formatted)"
        case .missingWindowReference(let windowId):
            return "missing live window reference \(windowId)"
        case .missingWindowGeometry(let windowId):
            return "window \(windowId) is missing pane geometry"
        case .missingWindowGutter(let windowId):
            return "window \(windowId) is missing required gutter"
        case .incompatibleWindowGeometry(let windowId):
            return "window \(windowId) has incompatible gutter and pane geometry"
        case .invalidActiveWindow(let windowId):
            return "active window \(windowId) is not present in the committed editor snapshot"
        case .windowEpochMismatch(let windowId, let expected, let actual):
            return "window \(windowId) epoch \(actual) != \(expected)"
        case .invalidResidentGutter(let windowId, let epoch):
            return "window \(windowId) has invalid resident gutter state for epoch \(epoch)"
        case .invalidRetainedRows(let windowId, let epoch):
            return "window \(windowId) has invalid retained rows for epoch \(epoch)"
        case .invalidRowSplice(let windowId, let epoch):
            return "window \(windowId) has an invalid row splice for epoch \(epoch)"
        case .missingFontResource(let fontId):
            return "missing font resource \(fontId)"
        case .transcriptBeforeSeed:
            return "agent transcript append before seed"
        case .transcriptEpochMismatch:
            return "agent transcript epoch mismatch"
        case .transcriptDesynced:
            return "agent transcript append desynced"
        case .decodeFailure(let frameSeq):
            return "decode failure in frame \(frameSeq)"
        case .outOfTransactionCommand:
            return "out-of-transaction command"
        case .resourcePolicy:
            return "frontend resource policy exceeded"
        }
    }
}

/// Instrumentation describes publication cost in domain operations, not commands.
struct PreparedFrameOperationCounts: Sendable, Equatable {
    let theme: Int
    let windows: Int
    let chrome: Int
    let overlays: Int
    let resources: Int
    let focus: Int
    let metadata: Int

    var total: Int { theme + windows + chrome + overlays + resources + focus + metadata }
}

struct PreparedThemeUpdate: Sendable {
    let slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)]
}

struct PreparedChromeUpdates {
    let commands: [RenderCommand]
    let transcript: AgentTranscriptSnapshot?
    let peek: PreparedSubagentPeekUpdate?
}

struct PreparedSubagentPeekUpdate {
    let metadata: Wire.SubagentPeek?
    let transcript: AgentTranscriptSnapshot?
}

struct PreparedHoverPopupPayload: Sendable {
    let visible: Bool
    let anchorRow: UInt16
    let anchorCol: UInt16
    let focused: Bool
    let scrollOffset: UInt16
    let lines: [Wire.HoverLine]
}

/// One transaction-local hover presentation update. Popup and action commands
/// are paired here so protocol arrival order cannot create owner state.
struct PreparedHoverPopupUpdate: Sendable {
    let payload: PreparedHoverPopupPayload?
    let action: Wire.HoverOffer?
}

struct PreparedOverlayUpdates: Sendable {
    let commands: [RenderCommand]
    let hoverPopup: PreparedHoverPopupUpdate?

    init(commands: [RenderCommand]) {
        var ordinaryCommands: [RenderCommand] = []
        var hoverPayload: PreparedHoverPopupPayload?
        var hoverAction: Wire.HoverOffer?

        for command in commands {
            switch command {
            case .guiHoverPopup(let visible, let anchorRow, let anchorCol, let focused, let scrollOffset, let lines):
                hoverPayload = PreparedHoverPopupPayload(
                    visible: visible,
                    anchorRow: anchorRow,
                    anchorCol: anchorCol,
                    focused: focused,
                    scrollOffset: scrollOffset,
                    lines: lines
                )
            case .guiHoverAction(let offer):
                hoverAction = offer
            default:
                ordinaryCommands.append(command)
            }
        }

        self.commands = ordinaryCommands
        self.hoverPopup = hoverPayload == nil && hoverAction == nil
            ? nil
            : PreparedHoverPopupUpdate(payload: hoverPayload, action: hoverAction)
    }
}
struct PreparedResourceUpdates: Sendable { let commands: [RenderCommand] }
struct PreparedFocusUpdates: Sendable { let commands: [RenderCommand] }
struct PreparedMetadataUpdates: Sendable { let commands: [RenderCommand] }

/// Frozen transaction. All references, epochs, resources, and keyframe
/// requirements have been validated before this value can be created.
struct PreparedFrameTransaction {
    let frameSeq: UInt32
    let baseFrameSeq: UInt32
    let generation: UInt32
    /// Final consumer impact, including effects introduced while freezing the transaction.
    let impact: GUIFrameImpact
    let theme: PreparedThemeUpdate?
    let chrome: PreparedChromeUpdates?
    let overlays: PreparedOverlayUpdates?
    let resources: PreparedResourceUpdates?
    let focus: PreparedFocusUpdates?
    let metadata: PreparedMetadataUpdates?
    let editorSnapshot: CommittedEditorSnapshot?
    /// Non-nil only when resident window content changed or a keyframe authoritatively pruned it. The IDs scope scroll-reset reconciliation to content that actually changed.
    let residentProjectionWindowIds: Set<UInt16>?
    let operationCounts: PreparedFrameOperationCounts
    /// Transcript preparation work performed by this frame. Unrelated frames stay zeroed.
    let transcriptAccountingCounters: AgentTranscriptAccountingCounters
}

/// Coalesces repeated updates to the same semantic state during staging. This is
/// what makes commit independent of decoded command count: each affected state
/// appears at most once in its prepared domain (per window/resource where keyed).
private enum PreparedWindowCommandKind: Hashable {
    case gutter
    case indentGuides
    case textPresentation
}

private enum PreparedCoalescingKey: Hashable {
    case command(Int)
    case window(kind: PreparedWindowCommandKind, id: UInt16)
    case font(UInt8)
    case appended(Int)
}

private enum PreparedDomain {
    case window
    case chrome
    case overlay
    case resource
    case focus
    case metadata
}

private struct PreparedDomainBuffer {
    private var order: [PreparedCoalescingKey] = []
    private var commandsByKey: [PreparedCoalescingKey: RenderCommand] = [:]
    private var weightsByKey: [PreparedCoalescingKey: FrameResourceWeight] = [:]
    private var nextAppendKey = 0

    var isEmpty: Bool { order.isEmpty }
    var commands: [RenderCommand] { order.compactMap { commandsByKey[$0] } }

    func weight(for key: PreparedCoalescingKey) -> FrameResourceWeight {
        weightsByKey[key] ?? FrameResourceWeight()
    }

    mutating func replace(
        _ command: RenderCommand, key: PreparedCoalescingKey,
        weight: FrameResourceWeight
    ) {
        if commandsByKey[key] == nil { order.append(key) }
        commandsByKey[key] = command
        weightsByKey[key] = weight
    }

    mutating func append(_ command: RenderCommand, weight: FrameResourceWeight) {
        let key = PreparedCoalescingKey.appended(nextAppendKey)
        order.append(key)
        commandsByKey[key] = command
        weightsByKey[key] = weight
        nextAppendKey += 1
    }
}

/// Mutable value builder owned only by CommandDispatcher while a frame is open.
@MainActor
struct PreparedFrameTransactionBuilder {
    let frameSeq: UInt32
    let baseFrameSeq: UInt32
    let generation: UInt32

    private var theme: PreparedThemeUpdate?
    private var semanticImpact: GUIFrameImpact = []
    private var workingWindows: [UInt16: GUIWindowContent]
    private var workingReviews: [UInt16: Wire.TaskReviewDocument]
    private var workingResidentSemantics: [UInt16: ResidentSemanticStore]
    private let initializedResidentSemanticWindowIds: Set<UInt16>
    private var pendingResidentSemanticWindowIds: Set<UInt16> = []
    private enum WrappedSemanticExpectation {
        case hydration
        case splices([GUIWindowRowSplice])
    }
    private var pendingWrappedSemantics: [UInt16: WrappedSemanticExpectation] = [:]
    private let committedGutters: [UInt16: Wire.WindowGutter]
    private var workingGutters: [UInt16: Wire.WindowGutter]
    private var workingIndentGuides: [UInt16: IndentGuideData]
    private var changedWindows: [UInt16: GUIWindowContent] = [:]
    private var referencedWindowIds: Set<UInt16> = []
    private var touchedWindowIds: Set<UInt16> = []
    private var windowCommands = PreparedDomainBuffer()
    private var chromeCommands = PreparedDomainBuffer()
    private var overlayCommands = PreparedDomainBuffer()
    private var resourceCommands = PreparedDomainBuffer()
    private var focusCommands = PreparedDomainBuffer()
    private var metadataCommands = PreparedDomainBuffer()
    private var registeredFontIds: Set<UInt8>
    private var requiredFontIds: Set<UInt8> = []
    /// Editor render metadata carried by the prior committed snapshot. Delta
    /// frames build on this; base-0 keyframes reset the geometry parts.
    private let committedMetadata: EditorSnapshotMetadata
    private var workingTranscript: AgentTranscriptSnapshot
    private var changedTranscript: AgentTranscriptSnapshot?
    private var workingPeek: Wire.SubagentPeek
    private var workingPeekTranscript: AgentTranscriptSnapshot
    private var changedPeek: Wire.SubagentPeek?
    private var changedPeekTranscript: AgentTranscriptSnapshot?
    private var peekMetadataWeight = FrameResourceWeight()
    private var themeWeight = FrameResourceWeight()
    private var transcriptWeight = FrameResourceWeight()
    private var transcriptAccountingCounters = AgentTranscriptAccountingCounters()
    private var stagingWeight = FrameResourceWeight()
    private var rejection: PreparedFrameRejection?
    private let stagingLimit: FrameResourceWeight
    private let residentLimit: FrameResourceWeight

    init(
        frameSeq: UInt32,
        baseFrameSeq: UInt32,
        generation: UInt32,
        committedWindows: [UInt16: GUIWindowContent],
        committedReviews: [UInt16: Wire.TaskReviewDocument] = [:],
        committedResidentSemantics: [UInt16: ResidentSemanticStore] = [:],
        committedGutters: [UInt16: Wire.WindowGutter],
        committedIndentGuides: [UInt16: IndentGuideData],
        committedMetadata: EditorSnapshotMetadata = .empty,
        registeredFontIds: Set<UInt8>,
        committedTranscript: AgentTranscriptSnapshot,
        committedPeek: Wire.SubagentPeek = .empty,
        committedPeekTranscript: AgentTranscriptSnapshot = .empty,
        stagingLimit: FrameResourceWeight = FrameResourcePolicy.default.staging.weight,
        residentLimit: FrameResourceWeight = FrameResourcePolicy.default.resident.weightPerWindow
    ) {
        self.frameSeq = frameSeq
        self.baseFrameSeq = baseFrameSeq
        self.generation = generation
        self.workingWindows = baseFrameSeq == 0 ? [:] : committedWindows
        workingReviews = baseFrameSeq == 0 ? [:] : committedReviews
        self.workingResidentSemantics = baseFrameSeq == 0 ? [:] : committedResidentSemantics
        // A keyframe replaces every window, so semantics committed for content it
        // replaces impose no obligation on it. Carrying them over made every
        // recovery keyframe invalid once a window id changed to content without
        // semantics, such as a review (#3886). The Go TUI resets the same way.
        self.initializedResidentSemanticWindowIds =
            baseFrameSeq == 0 ? [] : Set(committedResidentSemantics.keys)
        self.committedGutters = committedGutters
        self.workingGutters = baseFrameSeq == 0 ? [:] : committedGutters
        self.workingIndentGuides = baseFrameSeq == 0 ? [:] : committedIndentGuides
        self.committedMetadata = committedMetadata
        self.registeredFontIds = registeredFontIds
        self.registeredFontIds.insert(0)
        self.workingTranscript = committedTranscript
        self.workingPeek = baseFrameSeq == 0 ? .empty : committedPeek
        self.workingPeekTranscript = baseFrameSeq == 0 ? .empty : committedPeekTranscript
        if baseFrameSeq == 0, committedPeek != .empty {
            self.changedPeek = .empty
            self.changedPeekTranscript = .empty
        }
        self.stagingLimit = stagingLimit
        self.residentLimit = residentLimit

        do {
            transcriptWeight = committedTranscript.resourceWeight
            stagingWeight = try transcriptWeight.adding(workingPeekTranscript.resourceWeight)
            for content in workingWindows.values {
                stagingWeight = try stagingWeight.adding(content.exactResourceWeight())
            }
            for review in workingReviews.values {
                stagingWeight = try stagingWeight.adding(review.resourceWeight)
            }
            for gutter in workingGutters.values {
                stagingWeight = try stagingWeight.adding(FrameResourceWeight(arrayEntries: gutter.reviewMarks.count))
            }
            if stagingWeight.firstExceeded(limit: stagingLimit) != nil {
                rejection = .resourcePolicy
            }
        } catch {
            rejection = .resourcePolicy
        }
    }

    mutating func stage(
        _ command: RenderCommand,
        resourceWeight: FrameResourceWeight = FrameResourceWeight(commands: 1)
    ) {
        guard rejection == nil else { return }
        semanticImpact.formUnion(GUIFrameImpact.impact(for: command))
        switch command {
        case .guiTheme(let slots):
            guard replaceStagingWeight(removing: themeWeight, adding: resourceWeight) else { return }
            themeWeight = resourceWeight
            theme = PreparedThemeUpdate(slots: slots)

        case .guiWindowContent(let content):
            guard content.rowStore.validateInvariants() else {
                rejection = .invalidRetainedRows(
                    windowId: content.windowId,
                    contentEpoch: content.contentEpoch
                )
                return
            }
            let aggregated = aggregatingOperationCounters(for: content)
            guard stageWindow(aggregated) else { return }
            if content.rowStore.mode == .residentWrapped {
                pendingWrappedSemantics[content.windowId] = .hydration
            } else {
                pendingWrappedSemantics.removeValue(forKey: content.windowId)
                if content.rowStore.mode == .resident,
                   initializedResidentSemanticWindowIds.contains(content.windowId) || workingResidentSemantics[content.windowId] != nil {
                    pendingResidentSemanticWindowIds.insert(content.windowId)
                } else if !content.rowStore.mode.isResident {
                    pendingResidentSemanticWindowIds.remove(content.windowId)
                }
            }
            touchedWindowIds.insert(content.windowId)
            recordFontResources(in: content)

        case .guiWindowOverlayDelta(let delta):
            resolveOverlayDelta(delta)

        case .guiWindowViewportDelta(let delta), .guiWindowRowsDelta(let delta):
            resolveRowsDelta(delta)

        case .guiResidentSemantics(let update):
            touchedWindowIds.insert(update.windowId)
            guard let content = workingWindows[update.windowId] else { rejection = .invalidRetainedRows(windowId: update.windowId, contentEpoch: update.contentEpoch); return }
            if content.rowStore.mode == .residentWrapped {
                let matches: Bool
                switch pendingWrappedSemantics[update.windowId] {
                case .some(.hydration):
                    matches = update.mode == 0
                case .some(.splices(let expected)):
                    matches = update.mode == 1 && expected.count == update.rowSplices.count
                        && zip(expected, update.rowSplices).allSatisfy { wire, semantic in
                            wire.startIndex == semantic.start && wire.deleteCount == semantic.deleteCount
                                && wire.insertEntries.count == Int(semantic.insertCount)
                        }
                case nil:
                    matches = update.rowSplices.isEmpty
                }
                guard matches else {
                    rejection = .invalidRetainedRows(windowId: update.windowId, contentEpoch: update.contentEpoch)
                    return
                }
            }
            do {
                workingResidentSemantics[update.windowId] = try (workingResidentSemantics[update.windowId] ?? ResidentSemanticStore()).applying(update, content: content)
                pendingResidentSemanticWindowIds.remove(update.windowId)
                pendingWrappedSemantics.removeValue(forKey: update.windowId)
            } catch { rejection = .invalidRetainedRows(windowId: update.windowId, contentEpoch: update.contentEpoch) }

        case .guiGutter(let data):
            referencedWindowIds.insert(data.windowId)
            touchedWindowIds.insert(data.windowId)
            let committedBase = baseFrameSeq == 0 ? nil : committedGutters[data.windowId]
            guard let resolved = data.resolved(reusing: committedBase) else {
                let epoch: UInt32
                if case .retainResident(let identity) = data.entryUpdate {
                    epoch = identity.contentEpoch
                } else {
                    epoch = 0
                }
                rejection = .invalidResidentGutter(
                    windowId: data.windowId, contentEpoch: epoch
                )
                return
            }
            let key = PreparedCoalescingKey.window(kind: .gutter, id: data.windowId)
            // An inherited mark map is already charged; its replacement is
            // included in the coalesced command's decoded weight.
            if domainWeight(.window, key: key) == .init(),
               let previous = workingGutters[data.windowId] {
                guard replaceStagingWeight(
                    removing: FrameResourceWeight(arrayEntries: previous.reviewMarks.count), adding: .init()
                ) else { return }
            }
            workingGutters[data.windowId] = resolved
            stageReplacing(
                command, key: key,
                weight: resourceWeight, domain: .window
            )

        case .guiTextPresentation(let windowID, _):
            referencedWindowIds.insert(windowID)
            stageReplacing(command, key: .window(kind: .textPresentation, id: windowID), weight: resourceWeight, domain: .metadata)

        case .guiIndentGuides(let data):
            referencedWindowIds.insert(data.windowId)
            touchedWindowIds.insert(data.windowId)
            workingIndentGuides[data.windowId] = data
            stageReplacing(
                command, key: .window(kind: .indentGuides, id: data.windowId),
                weight: resourceWeight, domain: .window
            )

        case .setFont, .setFontFallback, .guiConfigState, .guiMenuBar:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .resource
            )

        case .registerFont(let id, _):
            registeredFontIds.insert(id)
            stageReplacing(command, key: .font(id), weight: resourceWeight, domain: .resource)

        case .setCursorShape, .setLinkCursor, .guiFileTreeSelection, .guiFocusOwner:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .focus
            )

        case .guiCompletion, .guiCompletionSelection, .guiWhichKey, .guiPicker,
             .guiPickerSelection, .guiPickerPreview, .guiActMenu,
             .guiAgentChat, .guiAgentQueue, .guiAgentHelp, .guiMinibuffer, .guiHoverPopup, .guiHoverAction,
             .guiSignatureHelp, .guiFloatPopup, .guiExtensionOverlay,
             .guiSearchState, .guiEmptyState, .protocolError:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .overlay
            )

        case .setTitle, .setWindowBg, .presentationTarget, .guiGutterSeparator, .guiCursorline,
             .guiLineSpacing, .guiCursorAnimation, .guiSplitSeparators,
             .guiStatusBar, .clipboardWrite, .guiConversationRect:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .metadata
            )

        case .guiAgentTranscript(let mode, let epoch, let truncated, let trimFront, let baseCount, let messages):
            stageTranscript(
                mode: mode, epoch: epoch, truncated: truncated,
                trimFront: Int(trimFront), baseCount: Int(baseCount), messages: messages
            )

        case .guiSubagentPeek(let peek):
            guard replaceStagingWeight(removing: peekMetadataWeight, adding: resourceWeight) else { return }
            peekMetadataWeight = resourceWeight
            if workingPeek.pane?.token != peek.pane?.token {
                guard replaceStagingWeight(removing: workingPeekTranscript.resourceWeight, adding: .init()) else { return }
                workingPeekTranscript = .empty
                changedPeekTranscript = .empty
            }
            workingPeek = peek
            changedPeek = peek

        case .guiSubagentPeekTranscript(let mode, let epoch, let truncated, let trimFront, let baseCount, let messages):
            guard workingPeek.pane != nil else {
                rejection = .transcriptDesynced
                return
            }
            stageTranscript(
                mode: mode, epoch: epoch, truncated: truncated,
                trimFront: Int(trimFront), baseCount: Int(baseCount), messages: messages, child: true
            )

        case .guiOutputDrawer, .guiExtensionRuntime, .guiDiagnosticsDrawer, .guiQuickfixDrawer:
            // Appends, upserts and same-offer retains depend on earlier payloads in the frame.
            stageAppending(command, weight: resourceWeight, domain: .chrome)

        case .guiTaskReview(let update):
            if update.generation == 0 {
                for previous in workingReviews.values {
                    guard replaceStagingWeight(removing: previous.resourceWeight, adding: .init()) else { return }
                }
                workingReviews.removeAll()
            } else if let review = Wire.TaskReviewDocument(update: update, previous: workingReviews[update.windowID]) {
                let oldWeight = workingReviews[update.windowID]?.resourceWeight ?? .init()
                guard replaceStagingWeight(removing: oldWeight, adding: review.resourceWeight) else { return }
                workingReviews[update.windowID] = review
            } else {
                rejection = .missingWindowReference(windowId: update.windowID)
            }

        case .guiFileTree, .guiObservatory,
             .guiGitStatus, .guiNotifications,
             .guiEditTimeline, .guiTasksDrawer, .guiExtensionPanel, .guiSidebars:
            stageReplacing(
                command, key: .command(command.preparedUpdateKey),
                weight: resourceWeight, domain: .chrome
            )

        case .beginFrame, .commitFrame, .presentationOperation, .applicationQuitResponse,
             .agentDesktopNotification, .guiRequest, .guiFileLocationAction:
            break
        }
    }

    func freeze(requiredThemeSlots: [UInt8], frameState: FrameState, themeColors: ThemeColors?) -> Result<PreparedFrameTransaction, PreparedFrameRejection> {
        if let rejection { return .failure(rejection) }

        if baseFrameSeq == 0, theme == nil { return .failure(.missingTheme) }
        if let theme {
            let present = Set(theme.slots.map(\.slotId))
            let missing = requiredThemeSlots.filter { !present.contains($0) }
            if !missing.isEmpty { return .failure(.incompleteTheme(missingSlots: missing)) }
        }

        let liveWindowIds = Set(workingWindows.keys)
        if let missingReference = referencedWindowIds.subtracting(liveWindowIds).min() {
            return .failure(.missingWindowReference(windowId: missingReference))
        }
        for (id, review) in workingReviews {
            guard let content = workingWindows[id] else { return .failure(.missingWindowReference(windowId: id)) }
            guard let combined = try? content.exactResourceWeight().adding(review.resourceWeight),
                  combined.firstExceeded(limit: residentLimit) == nil else { return .failure(.resourcePolicy) }
        }
        for content in workingWindows.values where content.rowStore.mode.isResident {
            guard validResidentGeometry(content) else {
                return .failure(.invalidRetainedRows(windowId: content.windowId, contentEpoch: content.contentEpoch))
            }
        }
        for (windowId, semantics) in workingResidentSemantics {
            guard let content = workingWindows[windowId], content.rowStore.mode.isResident,
                  semantics.contentEpoch == content.contentEpoch,
                  Int(semantics.rowCount) == content.rowStore.count,
                  (semantics.rowCount == 0 ? semantics.firstRowId == 0 && semantics.lastRowId == 0 : content.rowStore.row(at: 0)?.rowId == semantics.firstRowId && content.rowStore.row(at: content.rowStore.count - 1)?.rowId == semantics.lastRowId) else { return .failure(.invalidRetainedRows(windowId: windowId, contentEpoch: semantics.contentEpoch)) }
        }
        if let windowId = pendingResidentSemanticWindowIds.union(pendingWrappedSemantics.keys).min(),
           let content = workingWindows[windowId] {
            return .failure(.invalidRetainedRows(windowId: windowId, contentEpoch: content.contentEpoch))
        }
        if let residentGutterFailure = residentGutterFailure() {
            return .failure(residentGutterFailure)
        }
        if let missingFont = requiredFontIds.subtracting(registeredFontIds).min() {
            return .failure(.missingFontResource(fontId: missingFont))
        }

        let windowsChanged = !changedWindows.isEmpty || !windowCommands.isEmpty || baseFrameSeq == 0
        var finalImpact = semanticImpact
        if windowsChanged {
            // Includes authoritative pruning, pane geometry, scroll reset, and
            // local AppKit scroll-presentation discard performed during promotion.
            finalImpact.formUnion([.editor, .editorOverlay])
        }
        let preparedThemeColors = preparedThemeColors(from: themeColors)
        let editorSnapshot: CommittedEditorSnapshot?
        if finalImpact.contains(.editor) || baseFrameSeq == 0 {
            let snapshotFrameState = preparedFrameState(
                from: frameState,
                themeColors: preparedThemeColors
            )
            switch CommittedEditorSnapshot.make(
                generation: generation,
                frameSeq: frameSeq,
                frameState: snapshotFrameState,
                themeColors: preparedThemeColors,
                windowContents: workingWindows,
                windowReviews: workingReviews,
                windowResidentSemantics: workingResidentSemantics,
                windowGutters: workingGutters,
                windowIndentGuides: workingIndentGuides,
                metadata: preparedMetadata()
            ) {
            case .success(let snapshot):
                editorSnapshot = snapshot
            case .failure(let rejection):
                return .failure(rejection)
            }
        } else {
            editorSnapshot = nil
        }

        let peek = changedPeek == nil && changedPeekTranscript == nil ? nil : PreparedSubagentPeekUpdate(
            metadata: changedPeek, transcript: changedPeekTranscript
        )
        let hasChrome = !chromeCommands.isEmpty || changedTranscript != nil || peek != nil
        let transaction = PreparedFrameTransaction(
            frameSeq: frameSeq,
            baseFrameSeq: baseFrameSeq,
            generation: generation,
            impact: finalImpact,
            theme: theme,
            chrome: hasChrome ? PreparedChromeUpdates(
                commands: chromeCommands.commands,
                transcript: changedTranscript,
                peek: peek
            ) : nil,
            overlays: overlayCommands.isEmpty ? nil : PreparedOverlayUpdates(commands: overlayCommands.commands),
            resources: resourceCommands.isEmpty ? nil : PreparedResourceUpdates(commands: resourceCommands.commands),
            focus: focusCommands.isEmpty ? nil : PreparedFocusUpdates(commands: focusCommands.commands),
            metadata: metadataCommands.isEmpty ? nil : PreparedMetadataUpdates(commands: metadataCommands.commands),
            editorSnapshot: editorSnapshot,
            residentProjectionWindowIds: baseFrameSeq == 0
                ? liveWindowIds
                : (changedWindows.isEmpty ? nil : Set(changedWindows.keys)),
            operationCounts: PreparedFrameOperationCounts(
                theme: theme == nil ? 0 : 1,
                windows: windowsChanged ? 1 : 0,
                chrome: hasChrome ? 1 : 0,
                overlays: overlayCommands.isEmpty ? 0 : 1,
                resources: resourceCommands.isEmpty ? 0 : 1,
                focus: focusCommands.isEmpty ? 0 : 1,
                metadata: metadataCommands.isEmpty ? 0 : 1
            ),
            transcriptAccountingCounters: transcriptAccountingCounters
        )
        return .success(transaction)
    }

    private func preparedThemeColors(from themeColors: ThemeColors?) -> ThemeColors? {
        guard let theme else { return themeColors }
        let replacement = ThemeColors()
        replacement.applySlots(theme.slots)
        return replacement
    }

    /// Freezes the chrome/theme render metadata that persists inside the
    /// snapshot's `frameState`. Editor semantic authority (cursor, gutter
    /// geometry, active window, split separators) is no longer written here; it
    /// lives on the snapshot's surfaces, `activeWindowId`, and metadata.
    private func preparedFrameState(
        from frameState: FrameState,
        themeColors: ThemeColors?
    ) -> FrameState {
        var prepared = frameState
        if let themeColors {
            prepared.gutterColors = GutterThemeColors(
                fg: themeColors.gutterFgRGB,
                currentFg: themeColors.gutterCurrentFgRGB,
                errorFg: themeColors.gutterErrorFgRGB,
                warningFg: themeColors.gutterWarningFgRGB,
                infoFg: themeColors.gutterInfoFgRGB,
                hintFg: themeColors.gutterHintFgRGB,
                foldFg: themeColors.gutterFoldFgRGB,
                gitAddedFg: themeColors.gitAddedFgRGB,
                gitModifiedFg: themeColors.gitModifiedFgRGB,
                gitDeletedFg: themeColors.gitDeletedFgRGB
            )
        }
        for command in metadataCommands.commands + windowCommands.commands + focusCommands.commands {
            switch command {
            case .guiLineSpacing(let spacing):
                prepared.lineSpacing = max(spacing, 1.0)
            case .setWindowBg(let r, let g, let b):
                prepared.defaultBg = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            case .guiGutterSeparator(_, let r, let g, let b):
                let rgb: UInt32 = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
                prepared.scrollIndicatorColor = rgb
                prepared.gutterSeparatorColor = rgb
            case .guiCursorline(let row, let r, let g, let b):
                prepared.cursorlineRow = row
                prepared.cursorlineBg = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            case .guiStatusBar(let update):
                prepared.totalLineCount = update.lineCount
            default:
                break
            }
        }
        return prepared
    }

    /// Freezes the editor render metadata (cursor shape, active gutter column,
    /// split separators) that no window surface owns. Delta frames build on the
    /// prior committed metadata; a base-0 keyframe resets the geometry parts
    /// while the cursor shape persists, matching the removed `FrameState` seeding.
    private func preparedMetadata() -> EditorSnapshotMetadata {
        var metadata = committedMetadata
        // The BEAM emits a target only when this frame has one. Never inherit a
        // file identity into an untitled or non-buffer delta frame.
        metadata.presentationTarget = nil
        metadata.textPresentations = [:]
        if baseFrameSeq == 0 {
            metadata.gutterCol = 0
            metadata.splitBorderColor = 0
            metadata.verticalSeparators = []
            metadata.horizontalSeparators = []
        }
        for command in metadataCommands.commands + windowCommands.commands + focusCommands.commands {
            switch command {
            case .setCursorShape(let shape):
                metadata.cursorShape = shape
            case .guiGutterSeparator(let col, _, _, _):
                metadata.gutterCol = col
            case .guiGutter(let data):
                if data.isActive {
                    metadata.gutterCol = UInt16(data.lineNumberWidth) + UInt16(data.signColWidth)
                }
            case .guiSplitSeparators(let borderColor, let verticals, let horizontals):
                metadata.splitBorderColor = borderColor
                metadata.verticalSeparators = verticals
                metadata.horizontalSeparators = horizontals
            case .guiTextPresentation(let windowID, let presentationID):
                metadata.textPresentations[windowID] = presentationID
            case .presentationTarget(let target):
                metadata.presentationTarget = target
            default:
                break
            }
        }
        return metadata
    }

    /// Checks a final resident store against its viewport; `GUIWindowContent.residentGeometryIsValid` owns the rules.
    private func validResidentGeometry(_ content: GUIWindowContent) -> Bool {
        content.residentGeometryIsValid
    }

    private func residentGutterFailure() -> PreparedFrameRejection? {
        for gutter in workingGutters.values {
            guard let content = workingWindows[gutter.windowId] else { continue }
            for (rowID, mark) in gutter.reviewMarks {
                switch (content.rowStore.kind(forRowID: rowID), mark) {
                case (.virtualLine?, .removed), (.normal?, .added), (.foldStart?, .added):
                    break
                default:
                    return .invalidRetainedRows(windowId: gutter.windowId, contentEpoch: content.contentEpoch)
                }
            }
            guard let identity = gutter.entries.residentIdentity else { continue }
            guard content.contentEpoch == identity.contentEpoch else {
                return .windowEpochMismatch(
                    windowId: gutter.windowId,
                    expected: content.contentEpoch,
                    actual: identity.contentEpoch
                )
            }
            // Resident geometry was validated before checking its gutter.
            guard content.rowStore.mode.isResident,
                  content.paneGeometry?.viewport.totalLines == identity.lineCount else {
                return .invalidResidentGutter(
                    windowId: gutter.windowId,
                    contentEpoch: identity.contentEpoch
                )
            }
        }
        return nil
    }

    private mutating func resolveOverlayDelta(_ delta: GUIWindowOverlayDelta) {
        touchedWindowIds.insert(delta.windowId)
        guard rejection == nil else { return }
        guard let current = workingWindows[delta.windowId] else {
            rejection = .missingWindowReference(windowId: delta.windowId)
            return
        }
        guard current.contentEpoch == delta.contentEpoch else {
            rejection = .windowEpochMismatch(
                windowId: delta.windowId,
                expected: current.contentEpoch,
                actual: delta.contentEpoch
            )
            return
        }
        guard let updated = current.applyingOverlayDelta(delta) else {
            rejection = .windowEpochMismatch(
                windowId: delta.windowId,
                expected: current.contentEpoch,
                actual: delta.contentEpoch
            )
            return
        }
        let aggregated = aggregatingOperationCounters(for: updated)
        _ = stageWindow(aggregated)
    }

    private mutating func resolveRowsDelta(_ delta: GUIWindowRowsDelta) {
        touchedWindowIds.insert(delta.windowId)
        guard rejection == nil else { return }
        guard let current = workingWindows[delta.windowId] else {
            rejection = .missingWindowReference(windowId: delta.windowId)
            return
        }
        guard current.contentEpoch == delta.contentEpoch else {
            rejection = .windowEpochMismatch(
                windowId: delta.windowId,
                expected: current.contentEpoch,
                actual: delta.contentEpoch
            )
            return
        }
        let updated: GUIWindowContent
        switch current.applyingRowsDeltaChecked(
            delta, residentLimit: residentLimit, stagingLimit: stagingLimit
        ) {
        case .success(let content):
            updated = content
        case .failure(.missingRowID), .failure(.contentHashMismatch):
            rejection = .missingWindowReference(windowId: delta.windowId)
            return
        case .failure(.resourcePolicy):
            rejection = .resourcePolicy
            return
        case .failure:
            rejection = delta.rowSplices == nil
                ? .invalidRetainedRows(windowId: delta.windowId, contentEpoch: delta.contentEpoch)
                : .invalidRowSplice(windowId: delta.windowId, contentEpoch: delta.contentEpoch)
            return
        }
        let aggregated = aggregatingOperationCounters(for: updated)
        guard stageWindow(aggregated) else { return }
        if updated.rowStore.mode == .residentWrapped, let splices = delta.rowSplices, !splices.isEmpty {
            guard pendingWrappedSemantics[delta.windowId] == nil else {
                rejection = .invalidRetainedRows(windowId: delta.windowId, contentEpoch: delta.contentEpoch)
                return
            }
            pendingWrappedSemantics[delta.windowId] = .splices(splices)
        } else if updated.rowStore.mode == .resident,
                  initializedResidentSemanticWindowIds.contains(delta.windowId) || workingResidentSemantics[delta.windowId] != nil {
            pendingResidentSemanticWindowIds.insert(delta.windowId)
        }
        recordFontResources(in: delta)
    }

    private mutating func stageTranscript(
        mode: UInt8, epoch: UInt32, truncated: Bool,
        trimFront: Int, baseCount: Int, messages: [Wire.ChatMessage], child: Bool = false
    ) {
        switch AgentChatState.prepareTranscript(
            from: child ? workingPeekTranscript : workingTranscript, mode: mode, epoch: epoch,
            truncated: truncated, trimFront: trimFront,
            baseCount: baseCount, messages: messages
        ) {
        case .success(let prepared):
            guard replaceStagingWeight(
                removing: child ? workingPeekTranscript.resourceWeight : transcriptWeight,
                adding: prepared.resourceWeight
            ) else { return }
            transcriptAccountingCounters.add(prepared.accountingCounters)
            if child {
                workingPeekTranscript = prepared
                changedPeekTranscript = prepared
            } else {
                transcriptWeight = prepared.resourceWeight
                workingTranscript = prepared
                changedTranscript = prepared
            }
        case .failure(.beforeSeed): rejection = .transcriptBeforeSeed
        case .failure(.epochMismatch): rejection = .transcriptEpochMismatch
        case .failure(.desynced): rejection = .transcriptDesynced
        case .failure(.resourcePolicy): rejection = .resourcePolicy
        }
    }

    private mutating func stageReplacing(
        _ command: RenderCommand, key: PreparedCoalescingKey,
        weight: FrameResourceWeight, domain: PreparedDomain
    ) {
        let previousWeight = domainWeight(domain, key: key)
        guard replaceStagingWeight(removing: previousWeight, adding: weight) else { return }
        replaceDomainCommand(command, key: key, weight: weight, domain: domain)
    }

    private mutating func stageAppending(
        _ command: RenderCommand, weight: FrameResourceWeight, domain: PreparedDomain
    ) {
        guard replaceStagingWeight(removing: FrameResourceWeight(), adding: weight) else { return }
        switch domain {
        case .chrome: chromeCommands.append(command, weight: weight)
        case .window, .overlay, .resource, .focus, .metadata:
            rejection = .resourcePolicy
        }
    }

    private func domainWeight(
        _ domain: PreparedDomain, key: PreparedCoalescingKey
    ) -> FrameResourceWeight {
        switch domain {
        case .window: windowCommands.weight(for: key)
        case .chrome: chromeCommands.weight(for: key)
        case .overlay: overlayCommands.weight(for: key)
        case .resource: resourceCommands.weight(for: key)
        case .focus: focusCommands.weight(for: key)
        case .metadata: metadataCommands.weight(for: key)
        }
    }

    private mutating func replaceDomainCommand(
        _ command: RenderCommand, key: PreparedCoalescingKey,
        weight: FrameResourceWeight, domain: PreparedDomain
    ) {
        switch domain {
        case .window: windowCommands.replace(command, key: key, weight: weight)
        case .chrome: chromeCommands.replace(command, key: key, weight: weight)
        case .overlay: overlayCommands.replace(command, key: key, weight: weight)
        case .resource: resourceCommands.replace(command, key: key, weight: weight)
        case .focus: focusCommands.replace(command, key: key, weight: weight)
        case .metadata: metadataCommands.replace(command, key: key, weight: weight)
        }
    }

    private func prospectiveStagingWeight(
        removing previousWeight: FrameResourceWeight,
        adding nextWeight: FrameResourceWeight
    ) throws -> FrameResourceWeight {
        try stagingWeight.subtracting(previousWeight).adding(nextWeight)
    }

    private mutating func replaceStagingWeight(
        removing previousWeight: FrameResourceWeight,
        adding nextWeight: FrameResourceWeight
    ) -> Bool {
        do {
            let prospective = try prospectiveStagingWeight(
                removing: previousWeight, adding: nextWeight
            )
            guard prospective.firstExceeded(limit: stagingLimit) == nil else {
                rejection = .resourcePolicy
                return false
            }
            stagingWeight = prospective
            return true
        } catch {
            rejection = .resourcePolicy
            return false
        }
    }

    private mutating func stageWindow(_ content: GUIWindowContent) -> Bool {
        let residentWeight = content.exactResourceWeight()
        if residentWeight.firstExceeded(limit: residentLimit) != nil {
            rejection = .resourcePolicy
            return false
        }
        let previousWeight = workingWindows[content.windowId]?.exactResourceWeight()
            ?? FrameResourceWeight()
        guard replaceStagingWeight(
            removing: previousWeight, adding: residentWeight
        ) else { return false }
        workingWindows[content.windowId] = content
        if !content.rowStore.mode.isResident { workingResidentSemantics.removeValue(forKey: content.windowId) }
        changedWindows[content.windowId] = content
        return true
    }

    private func aggregatingOperationCounters(for content: GUIWindowContent) -> GUIWindowContent {
        let prior = changedWindows[content.windowId]?.rowStoreOperationCounters ?? .init()
        return content.reportingOperationCounters(prior + content.rowStoreOperationCounters)
    }

    private mutating func recordFontResources(in content: GUIWindowContent) {
        let allRows = content.rowStore.rows(in: 0..<content.rowStore.count).rows
        for row in allRows {
            recordFontResources(in: row)
        }
    }

    private mutating func recordFontResources(in delta: GUIWindowRowsDelta) {
        for entry in delta.rows {
            if case .full(let row) = entry { recordFontResources(in: row) }
        }
        for splice in delta.rowSplices ?? [] {
            for entry in splice.insertEntries {
                if case .full(let row) = entry { recordFontResources(in: row) }
            }
        }
    }

    private mutating func recordFontResources(in row: GUIVisualRow) {
        for span in row.spans where span.fontId != 0 {
            requiredFontIds.insert(span.fontId)
        }
    }
}

private extension RenderCommand {
    /// Stable semantic key used only within a prepared domain. Repeated payloads
    /// for the same state replace earlier payloads while staging.
    var preparedUpdateKey: Int {
        switch self {
        case .beginFrame: 1
        case .commitFrame: 2
        case .setCursorShape: 3
        case .setTitle: 4
        case .setWindowBg: 5
        case .setLinkCursor: 6
        case .protocolError: 7
        case .setFont: 8
        case .setFontFallback: 9
        case .registerFont: 10
        case .guiTheme: 11
        case .guiFileTree: 13
        case .guiFileTreeSelection: 14
        case .guiObservatory: 15
        case .guiCompletion: 16
        case .guiWhichKey: 17
        case .guiStatusBar: 19
        case .guiPicker: 20
        case .guiPickerPreview: 21
        case .guiAgentChat: 22
        case .guiAgentTranscript: 23
        case .guiGutterSeparator: 24
        case .guiCursorline: 25
        case .guiGutter: 26
        case .guiOutputDrawer: 27
        case .guiWindowContent: 28
        case .guiWindowOverlayDelta: 29
        case .guiWindowViewportDelta: 30
        case .guiWindowRowsDelta: 31
        case .guiResidentSemantics: 63
        case .guiMinibuffer: 33
        case .guiHoverPopup: 34
        case .guiHoverAction: 35
        case .guiSignatureHelp: 36
        case .guiFloatPopup: 37
        case .clipboardWrite: 38
        case .guiIndentGuides: 39
        case .guiLineSpacing: 40
        case .guiCursorAnimation: 41
        case .guiSplitSeparators: 42
        case .guiGitStatus: 43
        case .guiConfigState: 47
        case .guiNotifications: 48
        case .guiEditTimeline: 49
        case .guiExtensionOverlay: 50
        case .guiExtensionPanel: 51
        case .guiExtensionRuntime: 52
        case .guiSearchState: 53
        case .guiSidebars: 54
        case .guiEmptyState: 55
        case .applicationQuitResponse: 56
        case .presentationTarget: 57
        case .presentationOperation: 58
        case .guiRequest: 59
        case .guiCompletionSelection: 60
        case .guiPickerSelection: 61
        case .guiTextPresentation: 62
        case .guiFocusOwner: 64
        case .guiAgentHelp: 65
        case .agentDesktopNotification: 66
        case .guiTasksDrawer: 67
        case .guiMenuBar: 68
        case .guiAgentQueue: 69
        case .guiSubagentPeek: 70
        case .guiSubagentPeekTranscript: 71
        case .guiActMenu: 72
        case .guiFileLocationAction: 73
        case .guiDiagnosticsDrawer: 74
        case .guiQuickfixDrawer: 75
        case .guiConversationRect: 76
        case .guiTaskReview: 77
        }
    }
}
