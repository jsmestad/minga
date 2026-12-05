import Foundation
import MingaProtocol

nonisolated public enum SemanticItemSurface: UInt8, Equatable, Sendable {
    case completion = 1
    case picker = 2
    case fileTree = 3
    case commandCompletion = 4
    case timeline = 5
    case review = 6
}

/// Exact presented chrome targets that can request a BEAM-owned menu.
nonisolated public enum ActMenuTarget: Equatable, Sendable {
    case picker(generation: UInt32, activationID: UInt32)
    case fold(windowID: UInt16, generation: UInt64, sourceLine: UInt32)
    case fileTree(generation: UInt64, itemID: String)
    case approval(sessionID: String, requestID: String, toolCallID: String)
    case tasksDrawer(rowID: String, offer: UInt64)
}

nonisolated public enum ReviewRibbonKind: UInt8, Equatable, Sendable {
    case pending, deletion
}

/// A row offered by a particular installation of the Git status panel.
nonisolated public struct GitStatusEntryTarget: Equatable, Sendable {
    public let panelID: UInt64
    public let path: String
    public let section: UInt8

    public init(panelID: UInt64, path: String, section: UInt8) {
        self.panelID = panelID
        self.path = path
        self.section = section
    }
}

/// A position in the immutable composed row that the frontend displayed.
nonisolated public struct EditorTextTarget: Equatable, Sendable {
    public let windowID: UInt16
    public let presentationID: UInt64
    public let rowIndex: UInt32
    public let rowID: UInt64
    public let utf16Offset: UInt32

    public init(windowID: UInt16, presentationID: UInt64, rowIndex: UInt32, rowID: UInt64, utf16Offset: UInt32) {
        self.windowID = windowID
        self.presentationID = presentationID
        self.rowIndex = rowIndex
        self.rowID = rowID
        self.utf16Offset = utf16Offset
    }
}

nonisolated public enum TextPresentationState: UInt8, Equatable, Sendable {
    case discarded = 0
    case active = 1
}
/// Semantic tool-approval decisions; wire values belong to the generated protocol.
nonisolated public enum AgentApprovalDecision: Equatable, Sendable {
    case approve
    case approveSession
    case approveTurn
    case reject
}


/// Every event the native frontend can send to the BEAM.
///
/// This is the only production outbound action hierarchy. `ProtocolEncoder`
/// exhaustively chooses the wire encoding for every case.
nonisolated public enum OutboundAction: Equatable, Sendable {
    case ready(cols: UInt16, rows: UInt16)
    case keyPress(codepoint: UInt32, modifiers: UInt8, sequence: UInt32, composerOffer: UInt64 = 0)
    case resize(cols: UInt16, rows: UInt16)
    /// Whether the app is in the foreground (active) or in the background. Sent once after `ready` and on every change.
    case frontendForeground(Bool)
    case requestKeyframe(lastGoodFrameSequence: UInt32, generation: UInt32)
    case frameApplied(generation: UInt32, frameSequence: UInt32)
    case frameRejected(generation: UInt32, frameSequence: UInt32, lastAppliedFrameSequence: UInt32, reason: UInt8, disposition: UInt8)
    case windowReferenceMiss(generation: UInt32, frameSequence: UInt32, lastAppliedFrameSequence: UInt32, windowID: UInt16)
    case operationNativeResult(NativeOperationResult)
    case nativePresentationObservation(NativePresentationEvidence)
    case applicationQuitRequest(requestID: UInt32)
    case applicationQuitDecision(requestID: UInt32, decision: UInt8)
    case fileDialogResult(requestID: UInt32, outcome: UInt8, paths: [String])
    case mouse(row: Int16, column: Int16, button: UInt8, modifiers: UInt8, eventType: UInt8, clickCount: UInt8)
    case editorText(target: EditorTextTarget, button: UInt8, modifiers: UInt8, eventType: UInt8, clickCount: UInt8, scrollX: Int8, scrollY: Int8, anchorRow: UInt16 = 0, anchorCol: UInt16 = 0)
    case textPresentationState(windowID: UInt16, presentationID: UInt64, state: TextPresentationState)
    /// Physical fit observed for the exact retained prompt TextPresentation.
    case agentPromptFit(windowID: UInt16, generation: UInt64, columns: UInt16, maxRows: UInt16)
    /// Wrapped viewport movement; positive rows scroll down.
    case agentPromptScroll(windowID: UInt16, generation: UInt64, deltaRows: Int32)
    case scrollBatch(windowID: UInt16, deltaLines: Int16, direction: UInt8)
    /// Signed viewport movement; the BEAM echoes the positive input sequence for this pane.
    case horizontalPan(windowID: UInt16, deltaColumns: Int16, inputSeq: UInt32)
    /// Asks for a frame whose commit echoes `sequence` once the BEAM has handled every event sent before it (#4656).
    case inputBarrier(sequence: UInt32)
    case paste(String)
    case log(level: UInt8, message: String)
    case emptyStateActivate(id: String)
    /// A pointer interaction with the committed row and its approval offer, if any.
    case tasksDrawerAction(rowID: String, action: String, offer: UInt64, targetVisible: Bool = false)
    /// A raw key in the committed Tasks drawer. The BEAM resolves the binding.
    case tasksDrawerKey(codepoint: UInt32, modifiers: UInt8, offer: UInt64, targetVisible: Bool = false)
    case taskReviewAction(windowID: UInt16, generation: UInt64, offer: UInt64, intent: Wire.TaskReviewIntent)
    /// A visit, dismissal or recovery from the exact Diagnostics offer.
    case diagnosticsDrawerAction(offer: UInt64, kind: UInt8, row: UInt64)
    /// A jump to a row of, or the dismissal of, the exact quickfix list on screen. Row is the row id (its index plus one).
    case quickfixDrawerAction(offer: UInt64, kind: UInt8, row: UInt32)
    case outputDrawerAction(offer: UInt64, streamInstance: UInt32, intent: Wire.OutputDrawerIntent)
    /// A click on a "needs you" notification: the BEAM opens the tasks drawer on the alert's task.
    case agentNotificationOpen(alert: UUID)
    case hoverOpen(offer: UInt64, action: UInt16)
    /// Focus the exact code hover the user clicked.
    case hoverFocus(offer: UInt64)
    case pickerQueryChanged(generation: UInt32, editSequence: UInt32, text: String)
    case pickerItemActivate(generation: UInt32, activationID: UInt32)
    case actMenuAction(offerID: UInt64, actionID: UInt16, targetVisible: Bool? = nil)
    case actMenuKey(offerID: UInt64, codepoint: UInt32, modifiers: UInt8, targetVisible: Bool)
    case actMenuFilterText(offerID: UInt64, text: String)
    case actMenuTarget(ActMenuTarget)
    case reviewRibbonAct(windowID: UInt16, gutterRevision: UInt64, kind: ReviewRibbonKind, unit: UInt64, sourceLine: UInt32, byteColumn: UInt32, screenRow: UInt16, screenColumn: UInt16)
    /// The result rows the picker list of one picker generation shows. The BEAM pages the picker by `rows`.
    case pickerFit(generation: UInt32, rows: UInt16)
    case fileTreeEditConfirm(token: UInt32, text: String)
    case fileTreeEditCancel
    case fileTreeDrop(sourcePaths: [String], targetIndex: UInt16, targetID: String, targetPathHash: UInt32, targetPath: String, targetIsDirectory: Bool, modifiers: UInt8, generation: UInt32)
    case fileTreeCollapseAll
    case fileTreeRefresh
    case semanticItemActivate(surface: SemanticItemSurface, intent: UInt8, generation: UInt32, itemID: Data)
    case togglePanel(panel: UInt8)
    case extensionAction(extensionID: String, action: String, payload: Data)
    case systemWillSleep
    case systemDidWake
    case systemWillUnmount(volumePath: String)
    case powerThermalState(lowPowerMode: Bool, thermalState: UInt8)
    case commandCopy
    case commandCut
    /// Resolves only the immutable approval displayed by the originating control.
    case agentToolApproval(sessionId: String, requestId: String, toolCallId: String, decision: AgentApprovalDecision)
    case agentToolToggle(messageID: UInt32)
    case agentReadRetainedOutput(messageID: UInt32, offer: Wire.RetainedOutputOffer)
    /// Opens only the source offered by the displayed completed tool step.
    case agentOpenTranscriptSource(messageID: UInt32, offer: Wire.TranscriptSourceOffer)
    /// Opens the folder chooser for the exact recovery offer the user selected.
    case agentFolderRecovery(messageID: UInt32, offer: Wire.FolderRecoveryOffer)
    case agentComposerSubmit(generation: UInt64, offer: UInt64)
    case agentComposerQueue(generation: UInt64, offer: UInt64, followUp: Bool, target: AgentQueueTarget)
    case agentQueueAction(Wire.AgentQueue.Action, origin: Wire.AgentQueue.Origin, row: Wire.AgentQueue.RowIdentity?, removed: Wire.AgentQueue.RowIdentity?)
    case subagentPeek(Wire.SubagentPeek.Action, windowID: UInt16, displayed: String, target: String, row: UInt32, column: UInt32)
    case agentOpenQuestion(offer: UInt64)
    case agentStopTurn(AgentStopTarget)
    case agentContinueTurn(AgentStopTarget)
    /// Runs the remedy the displayed failed Agent start offers; the BEAM ignores it once the tab no longer offers it.
    case agentStartRemedy(AgentStartRemedy.Kind)
    case executeCommand(name: String)
    case openFile(path: String)
    case gitStageFile(GitStatusEntryTarget)
    case gitUnstageFile(GitStatusEntryTarget)
    case gitDiscardFile(GitStatusEntryTarget)
    case gitStageAll(panelID: UInt64)
    case gitUnstageAll(panelID: UInt64)
    case gitCommit(panelID: UInt64, message: String)
    case gitOpenFile(GitStatusEntryTarget)
    case gitOpenDiff(GitStatusEntryTarget)
    case gitPush(panelID: UInt64)
    case gitPull(panelID: UInt64)
    case gitFetch(panelID: UInt64)
    case gitCommitAmend(panelID: UInt64, message: String)
    case gitPullAndRetry(toastID: UInt64)
    case spaceLeaderChord(codepoint: UInt32, modifiers: UInt8)
    /// Presses a which-key row's key while the panel on `path` is still open.
    case whichKeyPress(path: String, codepoint: UInt32, modifiers: UInt8)
    /// Goes back up the which-key breadcrumb to the crumb on `path`.
    case whichKeyBack(path: String)
    case spaceLeaderRetract(codepoint: UInt32, modifiers: UInt8)
    case findPasteboardSearch(text: String, direction: UInt8)
    case chatScrolledAwayFromBottom
    case chatReturnedToBottom
    case scrollToLine(windowID: UInt16, generation: UInt64, line: UInt32)
    case scrollToVisualRank(windowID: UInt16, presentationID: UInt64, rank: UInt32)
    case foldToggleAtLine(windowID: UInt16, generation: UInt64, bufferLine: UInt32)
    case focusWindow(windowID: UInt16, generation: UInt64)
    case configQuery
    case configUpdate(key: String, value: SettingValue)
    case notificationDismiss(id: String)
    case notificationAction(id: String, actionID: String)
    case observatoryInspect(pid: String)
    case fontSizeAdjust(direction: UInt8)
    case searchFocus(replaceMode: Bool)
    case searchQuery(sessionID: UInt32, editSequence: UInt32, query: String, flags: UInt8)
    case searchNext
    case searchPrevious
    case searchReplace(replacement: String)
    case searchReplaceAll(replacement: String)
    case searchDismiss

    /// Ask the editor to paste from its ordered system clipboard owner.
    /// Payload-bearing paste remains for text already acquired by IME or terminal input.
    public static let pasteSystemClipboard = Self.executeCommand(name: "paste_system_clipboard")
}

/// A reason an outbound action was not admitted to the ordered transport.
nonisolated public enum OutboundActionRejection: Equatable, Sendable {
    case disconnected
    case payloadTooLarge(limitBytes: Int, attemptedBytes: Int)
    case collectionTooLarge(limitCount: Int, attemptedCount: Int)
    case capacityExhausted(limitBytes: Int, attemptedBytes: Int)
    case invalidPayload(String)
}

/// The synchronous admission outcome for one outbound action.
nonisolated public enum OutboundActionResult: Equatable, Sendable {
    case accepted
    case rejected(OutboundActionRejection)

    public var wasAccepted: Bool {
        self == .accepted
    }
}

/// The raw-input and app-composition boundary for outbound actions.
nonisolated public protocol OutboundActionEncoding: AnyObject, Sendable {
    @discardableResult
    func send(_ action: OutboundAction) -> OutboundActionResult
}

/// An explicit closure-backed boundary for previews, tests, and disconnected state.
nonisolated public final class ClosureOutboundActionEncoder: OutboundActionEncoding, Sendable {
    private let handler: @Sendable (OutboundAction) -> OutboundActionResult

    public init(handler: @escaping @Sendable (OutboundAction) -> OutboundActionResult) {
        self.handler = handler
    }

    @discardableResult
    public func send(_ action: OutboundAction) -> OutboundActionResult {
        handler(action)
    }
}
