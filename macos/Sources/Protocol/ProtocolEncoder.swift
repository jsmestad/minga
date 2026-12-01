/// Encodes input events from the GUI to the BEAM via stdout.
///
/// All events are length-prefixed with a 4-byte big-endian header
/// (`{:packet, 4}` framing). The encoder enqueues frames on a serial
/// write queue and drains stdout asynchronously so UI threads never block
/// behind pipe backpressure.

import Darwin
import Foundation
import os
import MingaProtocol
import MingaUI

/// Thread-safe encoder that writes `{:packet, 4}` framed events to stdout.
///
/// Uses POSIX `write()` instead of `FileHandle.write()` to avoid
/// `NSFileHandleOperationException` (ObjC exception) on broken pipes.
/// ObjC exceptions cannot be caught from Swift, so `FileHandle.write()`
/// to a dead pipe zombifies the app (beachball). POSIX `write()` returns
/// -1 with `errno = EPIPE`, which becomes one terminal transport failure.
enum OutboundTransportFailure: Equatable, Sendable {
    case capacityExhausted(limit: Int, attemptedFrameBytes: Int)
    case frameTooLarge(limit: Int, payloadBytes: Int)
    case peerDisconnected
    case writeFailed(errorCode: Int32)

    var userFacingMessage: String {
        switch self {
        case .capacityExhausted(let limit, let attemptedFrameBytes):
            let cause = "The \(attemptedFrameBytes)-byte frame did not fit in the configured \(limit)-byte queue."
            return "Minga stopped accepting input. " + cause + " Restart the editor core before continuing."
        case .frameTooLarge(let limit, let payloadBytes):
            let cause = "The \(payloadBytes)-byte outbound payload exceeded the \(limit)-byte protocol limit."
            return "Minga stopped accepting input. " + cause + " Restart the editor core before continuing."
        case .peerDisconnected:
            return "The editor connection closed unexpectedly."
        case .writeFailed(let errorCode):
            let detail = "Minga lost its connection to the editor core while sending an outbound frame "
                + "(write error \(errorCode))."
            return detail + " Restart the editor core before continuing."
        }
    }
}

struct OutboundTransportFailureReport: Equatable, Sendable {
    let failure: OutboundTransportFailure
    let undeliveredDurableFrameCount: Int
    let undeliveredDurableByteCount: Int

    var userFacingMessage: String {
        guard undeliveredDurableFrameCount > 0 else { return failure.userFacingMessage }
        let summary = "Undelivered accepted input: \(undeliveredDurableFrameCount) durable frames, "
            + "\(undeliveredDurableByteCount) bytes."
        return failure.userFacingMessage + " " + summary
    }
}

/// An input action rejected before transport admission; the connection remains usable.
enum OutboundInputRejection: Equatable, Sendable {
    case pasteTooLarge(limitBytes: Int, attemptedBytes: Int)

    var userFacingMessage: String {
        switch self {
        case .pasteTooLarge(let limitBytes, let attemptedBytes):
            return "Minga did not insert the clipboard text. Its UTF-8 encoding is \(attemptedBytes) bytes; the current limit is \(limitBytes) bytes."
        }
    }
}

enum OutboundTransportInitializationError: Error, Equatable {
    case nonBlockingSetupFailed(errorCode: Int32)

    var userFacingMessage: String {
        switch self {
        case .nonBlockingSetupFailed(let errorCode):
            return "Minga could not configure nonblocking input transport (error \(errorCode))."
        }
    }
}

final class ProtocolEncoder: OutboundActionEncoding, @unchecked Sendable {
    // @unchecked: mutable transport state is confined to the serial `writeQueue`, which the compiler cannot see.
    enum DisconnectReason: Sendable {
        case expectedTeardown
        case unexpectedPeerClosure
    }

    private enum CoalescingClass: Equatable, Sendable {
        case viewportResize
        case nativePresentationObservation
    }

    private enum DeliveryPolicy: Equatable, Sendable {
        case durable
        case diagnostic
        case coalescing(CoalescingClass)
    }

    private struct QueuedFrame: Sendable {
        let bytes: Data
        let deliveryPolicy: DeliveryPolicy
        var writeOffset: Int = 0

        var remainingByteCount: Int { bytes.count - writeOffset }
    }

    typealias WriteOperation = @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    typealias NonBlockingSetupOperation = @Sendable (Int32) -> Int32?

    private let fd: Int32
    private let writeQueue = DispatchQueue(label: "minga.encoder.write", qos: .userInteractive)
    private let writeQueueKey = DispatchSpecificKey<Void>()
    private let maxBufferSize: Int
    private let maximumPayloadSize: Int
    private let retryDelay: DispatchTimeInterval?
    private let writeOperation: WriteOperation
    private let onTransportFailure: @MainActor @Sendable (OutboundTransportFailureReport) -> Void
    private let onInputRejection: @MainActor @Sendable (OutboundInputRejection) -> Void
    private let maximumWriteCallsPerDrainPass = 32

    /// All mutable transport state is confined to `writeQueue`.
    private var connected: Bool = true
    private var queuedFrames: [QueuedFrame] = []
    private var firstQueuedFrameIndex: Int = 0
    private var bufferSize: Int = 0
    private var drainPassScheduled: Bool = false
    private var drainRetryScheduled: Bool = false
    private var terminalFailureReported: Bool = false
    private var lastAdmissionRejection: OutboundActionRejection?

    /// Creates an encoder. Defaults to stdout for production use.
    /// Pass a pipe's write handle for testing binary layout.
    init(
        output: FileHandle = .standardOutput,
        maxBufferSize: Int = Int(RESOURCE_MAX_FRAME_BYTES) + 4,
        maximumPayloadSize: Int = Int(RESOURCE_MAX_FRAME_BYTES),
        retryDelay: DispatchTimeInterval? = .milliseconds(10),
        nonBlockingSetupOperation: @escaping NonBlockingSetupOperation = ProtocolEncoder.configureNonBlocking,
        writeOperation: @escaping WriteOperation = { fileDescriptor, pointer, count in
            Darwin.write(fileDescriptor, pointer, count)
        },
        onTransportFailure: @escaping @MainActor @Sendable (OutboundTransportFailureReport) -> Void = { _ in },
        onInputRejection: @escaping @MainActor @Sendable (OutboundInputRejection) -> Void = { _ in }
    ) throws {
        if let errorCode = nonBlockingSetupOperation(output.fileDescriptor) {
            throw OutboundTransportInitializationError.nonBlockingSetupFailed(errorCode: errorCode)
        }
        self.fd = output.fileDescriptor
        self.maxBufferSize = maxBufferSize
        self.maximumPayloadSize = maximumPayloadSize
        self.retryDelay = retryDelay
        self.writeOperation = writeOperation
        self.onTransportFailure = onTransportFailure
        self.onInputRejection = onInputRejection
        writeQueue.setSpecific(key: writeQueueKey, value: ())
    }

    /// Encode and admit one typed outbound action.
    @discardableResult
    func send(_ action: OutboundAction) -> OutboundActionResult {
        if let rejection = preflight(action) {
            if case .paste = action,
               case .payloadTooLarge(let limitBytes, let attemptedBytes) = rejection {
                let callback = onInputRejection
                MainRunLoopAction {
                    callback(.pasteTooLarge(limitBytes: limitBytes, attemptedBytes: attemptedBytes))
                }.enqueue()
            }
            if case .invalidPayload(let message) = rejection {
                protocolLogger.warning("\(message, privacy: .public)")
                encodeLog(level: LOG_LEVEL_WARN, message: message)
            }
            return .rejected(rejection)
        }

        return withWriteQueue {
            guard connected else { return .rejected(.disconnected) }
            lastAdmissionRejection = nil
            encode(action)
            return lastAdmissionRejection.map(OutboundActionResult.rejected) ?? .accepted
        }
    }

    private func preflight(_ action: OutboundAction) -> OutboundActionRejection? {
        switch action {
        case .fileDialogResult(_, _, let paths):
            if paths.count > Int(UInt16.max) {
                return .collectionTooLarge(limitCount: Int(UInt16.max), attemptedCount: paths.count)
            }
            return firstOversizedString(in: paths, limit: Int(UInt16.max))
        case .paste(let text):
            return oversizedString(text, limit: Int(UInt16.max))
        case .log(_, let message):
            return oversizedString(message, limit: Int(UInt16.max))
        case .emptyStateActivate(let id):
            return oversizedString(id, limit: Int(UInt8.max))
        case .tasksDrawerAction(let rowID, let action):
            return oversizedString(rowID, limit: Int(UInt8.max)) ?? oversizedString(action, limit: Int(UInt8.max))
        case .diagnosticsDrawerAction(let offer, let kind, let row):
            guard offer != 0, kind <= 4, (kind == 1) == (row != 0) else {
                return .invalidPayload("Diagnostics actions need a displayed offer and visits need a row")
            }
            return nil
        case .outputDrawerAction(let offer, let stream, let intent):
            guard offer != 0, stream != 0 else {
                return .invalidPayload("Output actions need a displayed offer and stream")
            }
            switch intent {
            case .visit(let id), .select(let id), .viewport(let id, _):
                return id > 0 ? nil : .invalidPayload("Output actions require a row")
            case .scrolledAway(let id, let sequence):
                return id > 0 && sequence > 0 ? nil : .invalidPayload("Output scroll requires a row and sequence")
            case .toggleLevel(let index):
                return index < 4 ? nil : .invalidPayload("Unknown output level")
            case .toggleSubsystem(let index):
                return index < 8 ? nil : .invalidPayload("Unknown output subsystem")
            case .query(let text):
                return oversizedString(text, limit: Int(UInt16.max))
            case .resize(let percent):
                return (10...60).contains(percent) ? nil : .invalidPayload("Invalid output height")
            case .close, .resetFilters, .latest, .openQuery, .openLevels, .openSubsystems:
                return nil
            }
        case .pickerQueryChanged(_, _, let text):
            return oversizedString(text, limit: Int(UInt16.max))
        case .fileTreeEditConfirm(_, let text):
            return oversizedString(text, limit: Int(UInt16.max))
        case .fileTreeDrop(let sourcePaths, _, let targetID, _, let targetPath, _, _, _):
            return fileTreeDropPayloadError(sourcePaths: sourcePaths, targetId: targetID, targetPath: targetPath)
                .map(OutboundActionRejection.invalidPayload)
        case .sidebarAction(let sidebarID, let kind, let action):
            return firstOversizedString(in: [sidebarID, kind, action], limit: Int(UInt16.max))
        case .extensionAction(let extensionID, let action, _):
            return firstOversizedString(in: [extensionID, action], limit: Int(UInt16.max))
        case .systemWillUnmount(let volumePath):
            return oversizedString(volumePath, limit: Int(UInt16.max))
        case .executeCommand(let name):
            return oversizedString(name, limit: Int(UInt16.max))
        case .whichKeyPress(let path, _, _), .whichKeyBack(let path):
            return oversizedString(path, limit: Int(UInt16.max))
        case .agentReadRetainedOutput(let messageID, let offer):
            return messageID == 0 || (offer.high == 0 && offer.low == 0) ? .invalidPayload("Retained output requires a tool message identity and displayed offer") : nil
        case .agentComposerSubmit(let generation, _):
            return generation == 0 ? .invalidPayload("Agent submit requires a displayed prompt presentation") : nil
        case .agentComposerQueue(let generation, _, _, let target):
            guard generation != 0, target.sequence != 0, !target.turn.sessionID.isEmpty, !target.turn.requestID.isEmpty else {
                return .invalidPayload("Agent queue submission requires a displayed draft and active turn")
            }
            return oversizedString(target.turn.sessionID, limit: Int(UInt16.max))
                ?? oversizedString(target.turn.requestID, limit: Int(UInt16.max))
        case .agentQueueAction(let action, let origin, let row, let removed):
            let validTargets: Bool = switch action {
            case .select, .remove, .edit: row?.isValid == true && removed == nil
            case .pasteAfter, .pasteBefore: row?.isValid == true && removed?.isValid == true
            case .close, .composer: row == nil && removed == nil
            }
            guard validTargets, !origin.recordID.isEmpty else {
                return .invalidPayload("Agent queue action requires the displayed queue and action targets")
            }
            return oversizedString(origin.recordID, limit: Int(UInt16.max))
        case .subagentPeek(let action, let windowID, let displayed, let target, _, _):
            let valid = switch action {
            case .started: displayed.isEmpty && !target.isEmpty
            case .startedKey: !target.isEmpty
            case .sibling, .insertText: !displayed.isEmpty && !target.isEmpty
            default: !displayed.isEmpty && target.isEmpty
            }
            guard valid, windowID != 0 else { return .invalidPayload("Subagent peek requires a displayed target") }
            return firstOversizedString(in: [displayed, target], limit: Int(UInt16.max))
        case .agentOpenQuestion(let offer):
            return offer == 0 ? .invalidPayload("Agent question requires a displayed offer") : nil
        case .agentStopTurn(let target), .agentContinueTurn(let target):
            guard !target.sessionID.isEmpty, !target.requestID.isEmpty else {
                return .invalidPayload("Agent turn control requires session and request identity")
            }
            return oversizedString(target.sessionID, limit: Int(UInt16.max))
                ?? oversizedString(target.requestID, limit: Int(UInt16.max))
        case .agentToolApproval(let sessionId, let requestId, let toolCallId, _):
            guard !sessionId.isEmpty, !requestId.isEmpty, !toolCallId.isEmpty else {
                return .invalidPayload("Tool approval requires session, request, and tool call identity")
            }
            return oversizedString(sessionId, limit: Int(UInt16.max))
                ?? oversizedString(requestId, limit: Int(UInt16.max))
                ?? oversizedString(toolCallId, limit: Int(UInt16.max))
        case .openFile(let path):
            return oversizedString(path, limit: Int(UInt16.max))
        case .gitCommit(let panelID, let message), .gitCommitAmend(let panelID, let message):
            guard panelID != 0 else { return .invalidPayload("Git action requires a displayed panel") }
            return oversizedString(message, limit: Int(UInt16.max))
        case .gitStageAll(let panelID), .gitUnstageAll(let panelID),
             .gitPush(let panelID), .gitPull(let panelID), .gitFetch(let panelID):
            return panelID == 0 ? .invalidPayload("Git action requires a displayed panel") : nil
        case .gitStageFile(let target), .gitUnstageFile(let target), .gitDiscardFile(let target),
             .gitOpenFile(let target), .gitOpenDiff(let target):
            guard target.panelID != 0, target.section <= 3 else {
                return .invalidPayload("Git action requires a displayed panel and row")
            }
            return oversizedString(target.path, limit: Int(UInt16.max))
        case .workspaceRename(_, let name):
            return oversizedString(name, limit: Int(UInt16.max))
        case .workspaceSetIcon(_, let icon):
            return oversizedString(icon, limit: Int(UInt8.max))
        case .findPasteboardSearch(let text, _):
            return oversizedString(text, limit: Int(UInt16.max))
        case .configUpdate(let key, let value):
            return oversizedString(key, limit: Int(UInt8.max)) ?? oversizedSettingValue(value)
        case .notificationDismiss(let id):
            return oversizedString(id, limit: Int(UInt16.max))
        case .notificationAction(let id, let actionID):
            return firstOversizedString(in: [id, actionID], limit: Int(UInt16.max))
        case .semanticItemActivate(_, _, _, let itemID):
            return itemID.count > Int(UInt16.max) ? .payloadTooLarge(limitBytes: Int(UInt16.max), attemptedBytes: itemID.count) : nil
        case .observatoryInspect(let pid):
            return oversizedString(pid, limit: Int(UInt16.max))
        case .searchQuery(_, _, let query, _):
            return oversizedString(query, limit: Int(UInt16.max))
        case .searchReplace(let replacement), .searchReplaceAll(let replacement):
            return oversizedString(replacement, limit: Int(UInt16.max))
        case .agentPromptFit(let windowID, _, let columns, let maxRows):
            guard windowID == 65534, columns > 0, maxRows > 0 else {
                return .invalidPayload("Invalid agent prompt fit")
            }
            return nil
        case .agentPromptScroll(let windowID, _, _):
            return windowID == 65534 ? nil : .invalidPayload("Invalid agent prompt scroll target")
        case .pickerFit(let generation, let rows):
            return generation > 0 && rows > 0 ? nil : .invalidPayload("Invalid picker fit")
        case .horizontalPan(_, _, let inputSeq):
            return inputSeq > 0 ? nil : .invalidPayload("Horizontal pan requires a positive input sequence")
        case .inputBarrier(let sequence):
            return sequence > 0 ? nil : .invalidPayload("Input barrier requires a positive input sequence")
        case .gitPullAndRetry(let toastID):
            return toastID > 0 ? nil : .invalidPayload("Git retry requires a positive toast identity")
        case .actMenuTarget(.fileTree(_, let itemID)), .actMenuTarget(.tasksDrawer(let itemID)):
            return oversizedString(itemID, limit: Int(UInt16.max))
        case .actMenuTarget(.approval(let sessionID, let requestID, let toolCallID)):
            return firstOversizedString(in: [sessionID, requestID, toolCallID], limit: Int(UInt16.max))
        case .ready, .keyPress, .resize, .frontendForeground, .requestKeyframe, .frameApplied, .frameRejected,
             .windowReferenceMiss, .operationNativeResult, .nativePresentationObservation,
             .applicationQuitRequest, .applicationQuitDecision, .mouse, .editorText, .textPresentationState, .scrollBatch,
             .selectTab, .closeTab, .tabCopyPath, .tabReorder, .tabPin, .tabUnpin,
             .tabMoveLeft, .tabMoveRight, .hoverOpen, .pickerItemActivate,
             .actMenuAction, .reviewRibbonAct, .actMenuTarget(.picker), .actMenuTarget(.fold),
             .fileTreeEditCancel, .fileTreeCollapseAll,
             .fileTreeRefresh, .togglePanel, .newTab, .systemWillSleep,
             .systemDidWake, .powerThermalState, .commandCopy, .commandCut,
             .agentToolToggle,
             .workspaceClose, .spaceLeaderChord, .spaceLeaderRetract, .chatScrolledAwayFromBottom,
             .chatReturnedToBottom, .scrollToLine, .scrollToVisualRank, .foldToggleAtLine, .focusWindow,
             .configQuery, .fontSizeAdjust, .searchFocus, .searchNext, .agentStartRemedy,
             .searchPrevious, .searchDismiss, .agentNotificationOpen:
            return nil
        }
    }

    private func oversizedString(_ text: String, limit: Int) -> OutboundActionRejection? {
        let attemptedBytes = text.utf8.count
        guard attemptedBytes > limit else { return nil }
        return .payloadTooLarge(limitBytes: limit, attemptedBytes: attemptedBytes)
    }

    private func firstOversizedString(in values: [String], limit: Int) -> OutboundActionRejection? {
        values.lazy.compactMap { self.oversizedString($0, limit: limit) }.first
    }

    private func oversizedSettingValue(_ value: SettingValue) -> OutboundActionRejection? {
        switch value {
        case .string(let text), .atom(let text):
            return oversizedString(text, limit: Int(UInt16.max))
        case .bool, .int, .float:
            return nil
        }
    }

    private func encode(_ action: OutboundAction) {
        switch action {
        case .ready(let cols, let rows): encodeReady(cols: cols, rows: rows)
        case .keyPress(let codepoint, let modifiers, let sequence, let composerOffer): encodeKeyPress(codepoint: codepoint, modifiers: modifiers, seq: sequence, composerOffer: composerOffer)
        case .resize(let cols, let rows): encodeResize(cols: cols, rows: rows)
        case .frontendForeground(let foreground): encodeFrontendForeground(foreground)
        case .requestKeyframe(let lastGoodFrameSequence, let generation): encodeRequestKeyframe(lastGoodFrameSeq: lastGoodFrameSequence, generation: generation)
        case .frameApplied(let generation, let frameSequence): encodeFrameApplied(generation: generation, frameSeq: frameSequence)
        case .frameRejected(let generation, let frameSequence, let lastAppliedFrameSequence, let reason, let disposition): encodeFrameRejected(generation: generation, frameSeq: frameSequence, lastAppliedFrameSeq: lastAppliedFrameSequence, reason: reason, disposition: GeneratedProtocol.FrameRejectionDisposition.decode(disposition))
        case .windowReferenceMiss(let generation, let frameSequence, let lastAppliedFrameSequence, let windowID): encodeWindowRefMiss(generation: generation, frameSeq: frameSequence, lastAppliedFrameSeq: lastAppliedFrameSequence, windowId: windowID)
        case .operationNativeResult(let result): encodeOperationNativeResult(result)
        case .nativePresentationObservation(let evidence): encodeNativePresentationObservation(evidence)
        case .applicationQuitRequest(let requestID): _ = encodeApplicationQuitRequest(requestID: requestID)
        case .applicationQuitDecision(let requestID, let decision): _ = encodeApplicationQuitDecision(requestID: requestID, decision: decision)
        case .fileDialogResult(let requestID, let outcome, let paths): _ = encodeFileDialogResult(requestID: requestID, outcome: outcome, paths: paths)
        case .mouse(let row, let column, let button, let modifiers, let eventType, let clickCount): encodeMouseEvent(row: row, col: column, button: button, modifiers: modifiers, eventType: eventType, clickCount: clickCount)
        case .editorText(let target, let button, let modifiers, let eventType, let clickCount, let scrollX, let scrollY, let anchorRow, let anchorCol):
            encodeEditorText(target, button: button, modifiers: modifiers, eventType: eventType, clickCount: clickCount, scrollX: scrollX, scrollY: scrollY, anchorRow: anchorRow, anchorCol: anchorCol)
        case .textPresentationState(let windowID, let presentationID, let state):
            var buf = Data(count: 12)
            buf[0] = OP_TEXT_PRESENTATION_STATE
            writeU16(&buf, 1, windowID)
            writeU64(&buf, 3, presentationID)
            buf[11] = state.rawValue
            writeFrame(buf)
        case .scrollBatch(let windowID, let deltaLines, let direction): encodeScrollBatch(windowId: windowID, deltaLines: deltaLines, direction: direction)
        case .horizontalPan(let windowID, let deltaColumns, let inputSeq):
            var buf = Data(count: 9)
            buf[0] = OP_HORIZONTAL_PAN
            writeU16(&buf, 1, windowID)
            writeI16(&buf, 3, deltaColumns)
            writeU32(&buf, 5, inputSeq)
            writeFrame(buf)
        case .inputBarrier(let sequence):
            var buf = Data(count: 5)
            buf[0] = OP_INPUT_BARRIER
            writeU32(&buf, 1, sequence)
            writeFrame(buf)
        case .paste(let text): encodePasteEvent(text: text)
        case .log(let level, let message): encodeLog(level: level, message: message)
        case .selectTab(let id): encodeSelectTab(id: id)
        case .closeTab(let id): encodeCloseTab(id: id)
        case .emptyStateActivate(let id): encodeEmptyStateActivate(id: id)
        case .tasksDrawerAction(let rowID, let action): encodeTasksDrawerAction(rowID: rowID, action: action)
        case .diagnosticsDrawerAction(let offer, let kind, let row):
            encodeDiagnosticsDrawerAction(offer: offer, kind: kind, row: row)
        case .outputDrawerAction(let offer, let stream, let intent):
            encodeOutputDrawerAction(offer: offer, streamInstance: stream, intent: intent)
        case .agentNotificationOpen(let alert): encodeAgentNotificationOpen(alert: alert)
        case .tabCopyPath(let id): encodeTabCopyPath(id: id)
        case .tabReorder(let id, let newIndex): encodeTabReorder(id: id, newIndex: newIndex)
        case .tabPin(let id): encodeTabPin(id: id)
        case .tabUnpin(let id): encodeTabUnpin(id: id)
        case .tabMoveLeft(let id): encodeTabMoveLeft(id: id)
        case .tabMoveRight(let id): encodeTabMoveRight(id: id)
        case .hoverOpen(let offer, let action): encodeHoverOpenAction(offer: offer, action: action)
        case .pickerQueryChanged(let generation, let editSequence, let text): encodePickerQueryChanged(generation: generation, editSeq: editSequence, text: text)
        case .pickerItemActivate(let generation, let activationID): encodePickerItemActivate(generation: generation, activationID: activationID)
        case .actMenuAction(let offerID, let actionID):
            var buf = Data(count: 12)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_ACT_MENU_ACTION
            writeU64(&buf, 2, offerID)
            writeU16(&buf, 10, actionID)
            writeFrame(buf)
        case .actMenuTarget(let target):
            encodeActMenuTarget(target)
        case .reviewRibbonAct(let windowID, let gutterRevision, let kind, let unit, let sourceLine, let byteColumn, let screenRow, let screenColumn):
            var buf = Data(count: 33)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_REVIEW_RIBBON_ACT
            writeU16(&buf, 2, windowID)
            writeU64(&buf, 4, gutterRevision)
            buf[12] = kind.rawValue
            writeU64(&buf, 13, unit)
            writeU32(&buf, 21, sourceLine)
            writeU32(&buf, 25, byteColumn)
            writeU16(&buf, 29, screenRow)
            writeU16(&buf, 31, screenColumn)
            writeFrame(buf)
        case .pickerFit(let generation, let rows): encodePickerFit(generation: generation, rows: rows)
        case .fileTreeEditConfirm(let token, let text): encodeFileTreeEditConfirm(token: token, text: text)
        case .fileTreeEditCancel: encodeFileTreeEditCancel()
        case .fileTreeDrop(let sourcePaths, let targetIndex, let targetID, let targetPathHash, let targetPath, let targetIsDirectory, let modifiers, let generation): encodeFileTreeDrop(sourcePaths: sourcePaths, targetIndex: targetIndex, targetId: targetID, targetPathHash: targetPathHash, targetPath: targetPath, targetIsDir: targetIsDirectory, modifiers: modifiers, generation: generation)
        case .fileTreeCollapseAll: encodeFileTreeCollapseAll()
        case .fileTreeRefresh: encodeFileTreeRefresh()
        case .semanticItemActivate(let surface, let intent, let generation, let itemID): encodeSemanticItemActivate(surface: surface, intent: intent, generation: generation, itemID: itemID)
        case .togglePanel(let panel): encodeTogglePanel(panel: panel)
        case .sidebarAction(let sidebarID, let kind, let action): encodeSidebarAction(sidebarId: sidebarID, kind: kind, action: action)
        case .extensionAction(let extensionID, let action, let payload): encodeExtensionAction(extensionID: extensionID, action: action, payload: payload)
        case .newTab: encodeNewTab()
        case .systemWillSleep: encodeSystemWillSleep()
        case .systemDidWake: encodeSystemDidWake()
        case .systemWillUnmount(let volumePath): encodeSystemWillUnmount(volumePath: volumePath)
        case .powerThermalState(let lowPowerMode, let thermalState): encodePowerThermalState(lowPowerMode: lowPowerMode, thermalState: thermalState)
        case .commandCopy: encodeCmdCopy()
        case .commandCut: encodeCmdCut()
        case .agentToolApproval(let sessionId, let requestId, let toolCallId, let decision):
            let wireDecision: GeneratedProtocol.AgentApprovalDecision = switch decision {
            case .approve: .approve
            case .approveSession: .approveSession
            case .approveTurn: .approveTurn
            case .reject: .reject
            }
            var buf = Data([OP_GUI_ACTION, GUI_ACTION_AGENT_TOOL_APPROVAL])
            appendString16(&buf, sessionId)
            appendString16(&buf, requestId)
            appendString16(&buf, toolCallId)
            buf.append(wireDecision.rawValue)
            writeFrame(buf)
        case .agentToolToggle(let messageID): encodeAgentToolToggle(messageID: messageID)
        case .agentReadRetainedOutput(let messageID, let offer):
            var buf = Data(count: 22)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_AGENT_READ_RETAINED_OUTPUT
            writeU32(&buf, 2, messageID)
            writeU64(&buf, 6, offer.high)
            writeU64(&buf, 14, offer.low)
            writeFrame(buf)
        case .agentComposerSubmit(let generation, let offer):
            var buf = Data(count: 18)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_AGENT_COMPOSER_SUBMIT
            writeU64(&buf, 2, generation)
            writeU64(&buf, 10, offer)
            writeFrame(buf)
        case .agentComposerQueue(let generation, let offer, let followUp, let target):
            var buf = Data(count: 19)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_AGENT_COMPOSER_QUEUE
            writeU64(&buf, 2, generation)
            writeU64(&buf, 10, offer)
            buf[18] = followUp ? 1 : 0
            appendString16(&buf, target.turn.sessionID)
            appendString16(&buf, target.turn.requestID)
            let offset = buf.count
            buf.append(Data(count: 8))
            writeU64(&buf, offset, target.sequence)
            writeFrame(buf)
        case .agentQueueAction(let action, let origin, let row, let removed):
            var buf = Data([OP_GUI_ACTION, GUI_ACTION_AGENT_QUEUE_ACTION, action.rawValue, 0, 0, 0, 0])
            buf.reserveCapacity(41 + origin.recordID.utf8.count)
            writeU32(&buf, 3, origin.workspaceID)
            appendString16(&buf, origin.recordID)
            let offset = buf.count
            buf.count += 32
            writeU64(&buf, offset, row?.id ?? 0)
            writeU64(&buf, offset + 8, row?.revision ?? 0)
            writeU64(&buf, offset + 16, removed?.id ?? 0)
            writeU64(&buf, offset + 24, removed?.revision ?? 0)
            writeFrame(buf)
        case .subagentPeek(let action, let windowID, let displayed, let target, let row, let column):
            var buf = Data([OP_GUI_ACTION, GUI_ACTION_SUBAGENT_PEEK_ACTION, action.rawValue, 0, 0])
            buf.reserveCapacity(17 + displayed.utf8.count + target.utf8.count)
            writeU16(&buf, 3, windowID)
            appendString16(&buf, displayed)
            appendString16(&buf, target)
            let offset = buf.count
            buf.count += 8
            writeU32(&buf, offset, row)
            writeU32(&buf, offset + 4, column)
            writeFrame(buf)
        case .agentOpenQuestion(let offer):
            var buf = Data(count: 10)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_AGENT_OPEN_QUESTION
            writeU64(&buf, 2, offer)
            writeFrame(buf)
        case .agentStartRemedy(let kind):
            writeFrame(Data([OP_GUI_ACTION, GUI_ACTION_AGENT_START_REMEDY, kind.rawValue]))
        case .agentStopTurn(let target):
            var buf = Data([OP_GUI_ACTION, GUI_ACTION_AGENT_STOP_TURN])
            appendString16(&buf, target.sessionID)
            appendString16(&buf, target.requestID)
            writeFrame(buf)
        case .agentContinueTurn(let target):
            var buf = Data([OP_GUI_ACTION, GUI_ACTION_AGENT_CONTINUE_TURN])
            appendString16(&buf, target.sessionID)
            appendString16(&buf, target.requestID)
            writeFrame(buf)
        case .executeCommand(let name): encodeExecuteCommand(name: name)
        case .openFile(let path): encodeOpenFile(path: path)
        case .gitStageFile(let target): encodeGitEntryAction(GUI_ACTION_GIT_STAGE_FILE, target)
        case .gitUnstageFile(let target): encodeGitEntryAction(GUI_ACTION_GIT_UNSTAGE_FILE, target)
        case .gitDiscardFile(let target): encodeGitEntryAction(GUI_ACTION_GIT_DISCARD_FILE, target)
        case .gitStageAll(let panelID): encodeGitPanelAction(GUI_ACTION_GIT_STAGE_ALL, panelID: panelID)
        case .gitUnstageAll(let panelID): encodeGitPanelAction(GUI_ACTION_GIT_UNSTAGE_ALL, panelID: panelID)
        case .gitCommit(let panelID, let message): encodeGitCommit(panelID: panelID, message: message, amend: false)
        case .gitOpenFile(let target): encodeGitEntryAction(GUI_ACTION_GIT_OPEN_FILE, target)
        case .gitOpenDiff(let target): encodeGitEntryAction(GUI_ACTION_GIT_OPEN_DIFF, target)
        case .gitPush(let panelID): encodeGitPanelAction(GUI_ACTION_GIT_PUSH, panelID: panelID)
        case .gitPull(let panelID): encodeGitPanelAction(GUI_ACTION_GIT_PULL, panelID: panelID)
        case .gitFetch(let panelID): encodeGitPanelAction(GUI_ACTION_GIT_FETCH, panelID: panelID)
        case .gitCommitAmend(let panelID, let message): encodeGitCommit(panelID: panelID, message: message, amend: true)
        case .gitPullAndRetry(let toastID): encodeGitPullAndRetry(toastID: toastID)
        case .workspaceRename(let id, let name): encodeWorkspaceRename(id: id, name: name)
        case .workspaceSetIcon(let id, let icon): encodeWorkspaceSetIcon(id: id, icon: icon)
        case .workspaceClose(let id): encodeWorkspaceClose(id: id)
        case .spaceLeaderChord(let codepoint, let modifiers): encodeSpaceLeaderChord(codepoint: codepoint, modifiers: modifiers)
        case .whichKeyPress(let path, let codepoint, let modifiers): encodeWhichKeyPress(path: path, codepoint: codepoint, modifiers: modifiers)
        case .whichKeyBack(let path): encodeWhichKeyBack(path: path)
        case .spaceLeaderRetract(let codepoint, let modifiers): encodeSpaceLeaderRetract(codepoint: codepoint, modifiers: modifiers)
        case .findPasteboardSearch(let text, let direction): encodeFindPasteboardSearch(text: text, direction: direction)
        case .chatScrolledAwayFromBottom: encodeChatScrolledAwayFromBottom()
        case .chatReturnedToBottom: encodeChatReturnedToBottom()
        case .agentPromptFit(let windowID, let generation, let columns, let maxRows):
            var buf = Data(count: 16)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_AGENT_PROMPT_FIT
            writeU16(&buf, 2, windowID)
            writeU64(&buf, 4, generation)
            writeU16(&buf, 12, columns)
            writeU16(&buf, 14, maxRows)
            writeFrame(buf)
        case .agentPromptScroll(let windowID, let generation, let deltaRows):
            var buf = Data(count: 16)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_AGENT_PROMPT_SCROLL
            writeU16(&buf, 2, windowID)
            writeU64(&buf, 4, generation)
            writeU32(&buf, 12, UInt32(bitPattern: deltaRows))
            writeFrame(buf)
        case .scrollToLine(let windowID, let generation, let line): encodeScrollToLine(windowID: windowID, generation: generation, line: line)
        case .scrollToVisualRank(let windowID, let presentationID, let rank):
            var buf = Data(count: 16)
            buf[0] = OP_GUI_ACTION
            buf[1] = GUI_ACTION_SCROLL_TO_VISUAL_RANK
            writeU16(&buf, 2, windowID)
            writeU64(&buf, 4, presentationID)
            writeU32(&buf, 12, rank)
            writeFrame(buf)
        case .foldToggleAtLine(let windowID, let generation, let bufferLine): encodeFoldToggleAtLine(windowId: windowID, generation: generation, bufferLine: bufferLine)
        case .focusWindow(let windowID, let generation): encodeFocusWindow(windowId: windowID, generation: generation)
        case .configQuery: encodeConfigQuery()
        case .configUpdate(let key, let value): encodeConfigUpdate(key: key, value: value)
        case .notificationDismiss(let id): encodeNotificationDismiss(id: id)
        case .notificationAction(let id, let actionID): encodeNotificationAction(id: id, actionId: actionID)
        case .observatoryInspect(let pid): encodeObservatoryInspect(pid: pid)
        case .fontSizeAdjust(let direction): encodeFontSizeAdjust(direction: direction)
        case .searchFocus(let replaceMode): encodeSearchFocus(replaceMode: replaceMode)
        case .searchQuery(let sessionID, let editSequence, let query, let flags): encodeSearchQuery(sessionID: sessionID, editSeq: editSequence, query: query, flags: flags)
        case .searchNext: encodeSearchNext()
        case .searchPrevious: encodeSearchPrev()
        case .searchReplace(let replacement): encodeSearchReplace(replacement: replacement)
        case .searchReplaceAll(let replacement): encodeSearchReplaceAll(replacement: replacement)
        case .searchDismiss: encodeSearchDismiss()
        }
    }

    /// Mark the encoder as disconnected. Called by the reader's
    /// `onDisconnect` callback so writes stop immediately without
    /// waiting for the next EPIPE.
    func disconnect(
        reason: DisconnectReason,
        afterRetirement: @escaping @Sendable () -> Void = {}
    ) {
        writeQueue.async { [self] in
            defer { afterRetirement() }
            guard self.connected else { return }
            switch reason {
            case .expectedTeardown:
                self.connected = false
                self.clearQueue()
            case .unexpectedPeerClosure:
                self.failTransport(.peerDisconnected)
            }
        }
    }

    /// Snapshot of buffered bytes for diagnostics and tests.
    var bufferedByteCount: Int {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return bufferSize
        }
        return writeQueue.sync { bufferSize }
    }

    /// Snapshot of currently buffered framed bytes for unit tests.
    func bufferedDataForTesting() -> Data {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return bufferedData()
        }
        return writeQueue.sync { bufferedData() }
    }

    /// Snapshot of the partially written head offset for unit tests.
    var headWriteOffsetForTesting: Int? {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return headWriteOffset()
        }
        return writeQueue.sync { headWriteOffset() }
    }

    /// Admits an arbitrary legal payload through the production framing path for boundary tests.
    func writePayloadForTesting(_ payload: Data) {
        writeFrame(payload)
    }

    /// Blocks until previously enqueued writes have had a chance to drain.
    /// This is for unit tests only; production callers must not use it.
    @discardableResult
    func waitForPendingWritesForTesting(timeout: TimeInterval = 1.0) -> Bool {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return true
        }

        let semaphore = DispatchSemaphore(value: 0)
        writeQueue.async { [weak self] in
            self?.drainBuffer(writeCallBudget: .max)
            semaphore.signal()
        }
        return semaphore.wait(timeout: .now() + timeout) == .success
    }

    /// Send the ready event with initial dimensions and capabilities.
    ///
    /// The macOS GUI renders every surface through the semantic protocol
    /// (`gui_window_content` and the `gui_*` chrome opcodes via
    /// `WindowContentRenderer`/`CommandDispatcher`), so it advertises
    /// `semantic_ui = true`. The BEAM uses this capability, not `frontend_type`,
    /// to select the semantic render/chrome path shared with the Go TUI.
    private func encodeReady(cols: UInt16, rows: UInt16) {
        var buf = Data(count: 29)
        buf[0] = OP_READY
        writeU16(&buf, 1, cols)
        writeU16(&buf, 3, rows)
        buf[5] = CAPS_VERSION
        buf[6] = 20 // original 7 fields plus capability-format-2 policy tail
        buf[7] = FRONTEND_NATIVE_GUI
        buf[8] = COLOR_RGB
        buf[9] = UNICODE_15
        buf[10] = IMAGE_NATIVE
        buf[11] = FLOAT_NATIVE
        buf[12] = TEXT_PROPORTIONAL
        buf[13] = SEMANTIC_UI_ENABLED
        buf[14] = RESOURCE_POLICY_VERSION
        writeU32(&buf, 15, RESOURCE_MAX_FRAME_BYTES)
        writeU32(&buf, 19, RESOURCE_MAX_FRAME_COMMANDS)
        writeU32(&buf, 23, RESOURCE_MAX_WINDOW_ROWS)
        // protocol_version (u16): the wire contract this frontend was generated
        // against. The BEAM rejects a mismatch with an explicit protocol_error.
        writeU16(&buf, 27, PROTOCOL_VERSION)
        writeFrame(buf)
    }

    /// Send a key press event carrying a u32 latency correlation sequence
    /// (ticket #2215) appended after the modifiers byte.
    private func encodeKeyPress(codepoint: UInt32, modifiers: UInt8, seq: UInt32, composerOffer: UInt64) {
        var buf = Data(count: composerOffer == 0 ? 10 : 18)
        buf[0] = OP_KEY_PRESS
        writeU32(&buf, 1, codepoint)
        buf[5] = modifiers
        writeU32(&buf, 6, seq)
        if composerOffer != 0 { writeU64(&buf, 10, composerOffer) }
        os_signpost(.event, log: inputLog, name: "InputSent", "seq=%{public}u codepoint=%{public}u modifiers=%{public}u", seq, codepoint, modifiers)
        writeFrame(buf)
    }

    /// Send a resize event (dimensions in cells).
    private func encodeResize(cols: UInt16, rows: UInt16) {
        var buf = Data(count: 5)
        buf[0] = OP_RESIZE
        writeU16(&buf, 1, cols)
        writeU16(&buf, 3, rows)
        writeFrame(buf, deliveryPolicy: .coalescing(.viewportResize))
    }

    /// Tell the BEAM whether the app is in the foreground: one byte, 1 in the foreground, 0 in the background.
    private func encodeFrontendForeground(_ foreground: Bool) {
        var buf = Data(count: 2)
        buf[0] = OP_FRONTEND_FOREGROUND
        buf[1] = foreground ? 1 : 0
        writeFrame(buf)
    }

    /// Request a fresh BEAM recovery generation.
    private func encodeRequestKeyframe(lastGoodFrameSeq: UInt32, generation: UInt32) {
        var buf = Data(count: 9)
        buf[0] = OP_REQUEST_KEYFRAME
        writeU32(&buf, 1, lastGoodFrameSeq)
        writeU32(&buf, 5, generation)
        writeFrame(buf)
    }

    /// Report semantic publication, deliberately independent of Metal presentation.
    private func encodeFrameApplied(generation: UInt32, frameSeq: UInt32) {
        var buf = Data(count: 9)
        buf[0] = OP_FRAME_APPLIED
        writeU32(&buf, 1, generation)
        writeU32(&buf, 5, frameSeq)
        writeFrame(buf)
    }

    private func encodeOperationNativeResult(_ result: MingaProtocol.NativeOperationResult) {
        var buf = Data(count: 57)
        buf[0] = OP_OPERATION_NATIVE_RESULT
        writeU64(&buf, 1, result.operationID)
        writeU64(&buf, 9, result.targetToken)
        writeU32(&buf, 17, result.evidence.generation)
        writeU32(&buf, 21, result.evidence.frameSeq)
        writeU16(&buf, 25, result.evidence.windowID)
        buf[27] = result.outcome.rawValue
        buf[28] = result.evidence.focusReady ? 1 : 0
        buf[29] = result.evidence.boundary.rawValue
        writeU32(&buf, 30, result.evidence.applicationRevision)
        if let lastVisible = result.lastVisible {
            writeU64(&buf, 34, lastVisible.targetToken)
            writeU32(&buf, 42, lastVisible.generation)
            writeU32(&buf, 46, lastVisible.frameSeq)
            writeU16(&buf, 50, lastVisible.windowID)
            buf[52] = lastVisible.focusReady ? 1 : 0
            writeU32(&buf, 53, lastVisible.applicationRevision)
        }
        writeFrame(buf)
    }

    private func encodeNativePresentationObservation(_ evidence: MingaProtocol.NativePresentationEvidence) {
        var buf = Data(count: 24)
        buf[0] = OP_NATIVE_PRESENTATION_OBSERVATION
        writeU64(&buf, 1, evidence.targetToken)
        writeU32(&buf, 9, evidence.applicationRevision)
        writeU32(&buf, 13, evidence.generation)
        writeU32(&buf, 17, evidence.frameSeq)
        writeU16(&buf, 21, evidence.windowID)
        buf[23] = evidence.focusReady ? 1 : 0
        writeFrame(buf, deliveryPolicy: .coalescing(.nativePresentationObservation))
    }

    private func encodeFrameRejected(
        generation: UInt32,
        frameSeq: UInt32,
        lastAppliedFrameSeq: UInt32,
        reason: UInt8,
        disposition: GeneratedProtocol.FrameRejectionDisposition
    ) {
        var buf = Data(count: 15)
        buf[0] = OP_FRAME_REJECTED
        writeU32(&buf, 1, generation)
        writeU32(&buf, 5, frameSeq)
        writeU32(&buf, 9, lastAppliedFrameSeq)
        buf[13] = reason
        buf[14] = disposition.rawValue
        writeFrame(buf)
    }

    private func encodeWindowRefMiss(generation: UInt32, frameSeq: UInt32, lastAppliedFrameSeq: UInt32, windowId: UInt16) {
        var buf = Data(count: 15)
        buf[0] = OP_WINDOW_REF_MISS
        writeU32(&buf, 1, generation)
        writeU32(&buf, 5, frameSeq)
        writeU32(&buf, 9, lastAppliedFrameSeq)
        writeU16(&buf, 13, windowId)
        writeFrame(buf)
    }

    /// Begin one correlated native application-quit attempt on the ordered input channel.
    @discardableResult
    private func encodeApplicationQuitRequest(requestID: UInt32) -> Bool {
        var buf = Data(count: 5)
        buf[0] = OP_APPLICATION_QUIT_REQUEST
        writeU32(&buf, 1, requestID)
        return writeCriticalFrame(buf)
    }

    /// Send Save, Discard, or Cancel for the matching native application-quit attempt.
    @discardableResult
    private func encodeApplicationQuitDecision(requestID: UInt32, decision: UInt8) -> Bool {
        var buf = Data(count: 6)
        buf[0] = OP_APPLICATION_QUIT_DECISION
        writeU32(&buf, 1, requestID)
        buf[5] = decision
        return writeCriticalFrame(buf)
    }

    /// Return one correlated native file-dialog result on the durable input channel.
    @discardableResult
    private func encodeFileDialogResult(requestID: UInt32, outcome: UInt8, paths: [String]) -> Bool {
        let encodedPaths = paths.map { Array($0.utf8) }
        let pathCount = encodedPaths.count
        let payloadSize = encodedPaths.reduce(7) { $0 + 2 + $1.count }
        var buf = Data(count: 2 + payloadSize)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FILE_DIALOG_RESULT
        writeU32(&buf, 2, requestID)
        buf[6] = outcome
        writeU16(&buf, 7, UInt16(pathCount))
        var offset = 9
        for path in encodedPaths {
            writeU16(&buf, offset, UInt16(path.count))
            offset += 2
            buf.replaceSubrange(offset..<offset + path.count, with: path)
            offset += path.count
        }
        return writeCriticalFrame(buf)
    }

    /// Send a mouse event with click count.
    /// GUI frontends send the native `NSEvent.clickCount`; the BEAM uses it
    /// directly for double/triple-click detection (no timing needed).
    private func encodeMouseEvent(row: Int16, col: Int16, button: UInt8, modifiers: UInt8, eventType: UInt8, clickCount: UInt8) {
        var buf = Data(count: 9)
        buf[0] = OP_MOUSE_EVENT
        writeI16(&buf, 1, row)
        writeI16(&buf, 3, col)
        buf[5] = button
        buf[6] = modifiers
        buf[7] = eventType
        buf[8] = clickCount
        writeFrame(buf)
    }

    private func encodeEditorText(_ target: EditorTextTarget, button: UInt8, modifiers: UInt8, eventType: UInt8, clickCount: UInt8, scrollX: Int8, scrollY: Int8, anchorRow: UInt16, anchorCol: UInt16) {
        var buf = Data(count: 39)
        buf[0] = OP_EDITOR_TEXT_EVENT
        writeU16(&buf, 1, target.windowID)
        writeU64(&buf, 3, target.presentationID)
        writeU32(&buf, 11, target.rowIndex)
        writeU64(&buf, 15, target.rowID)
        writeU32(&buf, 23, target.utf16Offset)
        buf[27] = button
        buf[28] = modifiers
        buf[29] = eventType
        buf[30] = clickCount
        buf[31] = UInt8(bitPattern: scrollX)
        buf[32] = UInt8(bitPattern: scrollY)
        writeU16(&buf, 33, anchorRow)
        writeU16(&buf, 35, anchorCol)
        writeU16(&buf, 37, UInt16.max) // Native hover protects the displayed caret in points.
        writeFrame(buf)
    }

    private func encodeScrollBatch(windowId: UInt16, deltaLines: Int16, direction: UInt8) {
        var buf = Data(count: 6)
        buf[0] = OP_SCROLL_BATCH
        writeU16(&buf, 1, windowId)
        writeI16(&buf, 3, deltaLines)
        buf[5] = direction
        writeFrame(buf)
    }

    /// Send a paste event to the BEAM containing the full pasted text.
    /// Layout: opcode(1) + text_len(2, big-endian) + text(text_len).
    /// Text is UTF-8 encoded. Maximum length is 65535 bytes (UInt16.max).
    /// Oversized input is rejected in full without changing transport state.
    private func encodePasteEvent(text: String) {
        let textLen = text.utf8.count
        var buf = Data(count: 3 + textLen)
        buf[0] = OP_PASTE_EVENT
        writeU16(&buf, 1, UInt16(textLen))
        if textLen > 0 {
            buf.replaceSubrange(3..<(3 + textLen), with: text.utf8)
        }
        writeFrame(buf)
    }

    /// Send a log message to the BEAM for display in *Messages*.
    /// Layout: opcode(1) + level(1) + msg_len(2, big-endian) + msg(msg_len).
    private func encodeLog(level: UInt8, message: String) {
        let utf8 = message.utf8
        let msgLen = utf8.count
        var buf = Data(count: 4 + msgLen)
        buf[0] = OP_LOG_MESSAGE
        buf[1] = level
        writeU16(&buf, 2, UInt16(msgLen))
        if msgLen > 0 {
            buf.replaceSubrange(4..<(4 + msgLen), with: utf8)
        }
        writeFrame(buf, deliveryPolicy: .diagnostic)
    }

    // MARK: - GUI Actions

    /// Send a gui_action: select_tab. Layout: opcode(1) + action_type(1) + tab_id(4).
    private func encodeSelectTab(id: UInt32) {
        var buf = Data(count: 6)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SELECT_TAB
        writeU32(&buf, 2, id)
        writeFrame(buf)
    }

    /// Send a gui_action: close_tab. Layout: opcode(1) + action_type(1) + tab_id(4).
    private func encodeCloseTab(id: UInt32) {
        var buf = Data(count: 6)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_CLOSE_TAB
        writeU32(&buf, 2, id)
        writeFrame(buf)
    }

    /// Send a gui_action: empty_state_activate. Layout: opcode(1) + action_type(1) + id_len(1) + id(id_len).
    ///
    /// Activates a launchpad row (resume card, recent file, or action) by its
    /// semantic id. Activation is authoritative on the BEAM; the frontend only
    /// forwards the click.
    private func encodeTasksDrawerAction(rowID: String, action: String) {
        let row = Array(rowID.utf8)
        let verb = Array(action.utf8)
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_TASKS_DRAWER_ACTION, UInt8(row.count)])
        buf.append(contentsOf: row)
        buf.append(UInt8(verb.count))
        buf.append(contentsOf: verb)
        writeFrame(buf)
    }

    private func encodeDiagnosticsDrawerAction(offer: UInt64, kind: UInt8, row: UInt64) {
        var buf = Data(count: 19)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_DIAGNOSTICS_DRAWER_ACTION
        writeU64(&buf, 2, offer)
        buf[10] = kind
        writeU64(&buf, 11, row)
        writeFrame(buf)
    }

    private func encodeOutputDrawerAction(offer: UInt64, streamInstance: UInt32, intent: Wire.OutputDrawerIntent) {
        var buf = Data(count: 14)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_OUTPUT_DRAWER_ACTION
        writeU64(&buf, 2, offer)
        writeU32(&buf, 10, streamInstance)
        switch intent {
        case .close: buf.append(0)
        case .visit(let id): buf.append(1); appendU32(&buf, id)
        case .toggleLevel(let index): buf.append(2); buf.append(index)
        case .toggleSubsystem(let index): buf.append(3); buf.append(index)
        case .query(let query): buf.append(4); appendString16(&buf, query)
        case .resetFilters: buf.append(5)
        case .scrolledAway(let id, let sequence):
            buf.append(6); appendU32(&buf, id); appendU32(&buf, sequence)
        case .latest: buf.append(7)
        case .resize(let percent): buf.append(8); buf.append(percent)
        case .select(let id): buf.append(9); appendU32(&buf, id)
        case .openQuery: buf.append(10)
        case .openLevels: buf.append(11)
        case .openSubsystems: buf.append(12)
        case .viewport(let id, let generation):
            buf.append(13); appendU32(&buf, id); appendU32(&buf, generation)
        }
        writeFrame(buf)
    }

    private func encodeAgentNotificationOpen(alert: UUID) {
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_AGENT_NOTIFICATION_OPEN])
        withUnsafeBytes(of: alert.uuid) { buf.append(contentsOf: $0) }
        writeFrame(buf)
    }

    private func encodeEmptyStateActivate(id: String) {
        let utf8 = Array(id.utf8)
        let idLen = utf8.count
        var buf = Data(count: 3 + idLen)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_EMPTY_STATE_ACTIVATE
        buf[2] = UInt8(idLen)
        if idLen > 0 {
            buf.replaceSubrange(3..<(3 + idLen), with: utf8[0..<idLen])
        }
        writeFrame(buf)
    }

    /// Send a gui_action: tab_copy_path. Layout: opcode(1) + action_type(1) + tab_id(4).
    private func encodeTabCopyPath(id: UInt32) {
        var buf = Data(count: 6)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_TAB_COPY_PATH
        writeU32(&buf, 2, id)
        writeFrame(buf)
    }

    /// Send a gui_action: tab_reorder. Layout: opcode(1) + action_type(1) + tab_id(4) + new_index(2).
    private func encodeTabReorder(id: UInt32, newIndex: UInt16) {
        var buf = Data(count: 8)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_TAB_REORDER
        writeU32(&buf, 2, id)
        writeU16(&buf, 6, newIndex)
        writeFrame(buf)
    }

    /// Send a gui_action: tab_pin. Layout: opcode(1) + action_type(1) + tab_id(4).
    private func encodeTabPin(id: UInt32) {
        encodeTabIdAction(actionType: GUI_ACTION_TAB_PIN, id: id)
    }

    /// Send a gui_action: tab_unpin. Layout: opcode(1) + action_type(1) + tab_id(4).
    private func encodeTabUnpin(id: UInt32) {
        encodeTabIdAction(actionType: GUI_ACTION_TAB_UNPIN, id: id)
    }

    /// Send a gui_action: tab_move_left. Layout: opcode(1) + action_type(1) + tab_id(4).
    private func encodeTabMoveLeft(id: UInt32) {
        encodeTabIdAction(actionType: GUI_ACTION_TAB_MOVE_LEFT, id: id)
    }

    /// Send a gui_action: tab_move_right. Layout: opcode(1) + action_type(1) + tab_id(4).
    private func encodeTabMoveRight(id: UInt32) {
        encodeTabIdAction(actionType: GUI_ACTION_TAB_MOVE_RIGHT, id: id)
    }

    private func encodeTabIdAction(actionType: UInt8, id: UInt32) {
        var buf = Data(count: 6)
        buf[0] = OP_GUI_ACTION
        buf[1] = actionType
        writeU32(&buf, 2, id)
        writeFrame(buf)
    }

    /// Activate the exact action from the hover offer the frontend drew.
    private func encodeHoverOpenAction(offer: UInt64, action: UInt16) {
        var buf = Data(count: 12)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_HOVER_OPEN_ACTION
        writeU64(&buf, 2, offer)
        writeU16(&buf, 10, action)
        writeFrame(buf)
    }

    /// Send a gui_action: picker_query_changed with native edit correlation and complete UTF-8 text.
    private func encodePickerQueryChanged(generation: UInt32, editSeq: UInt32, text: String) {
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_PICKER_QUERY_CHANGED])
        appendU32(&buf, generation)
        appendU32(&buf, editSeq)
        appendString16(&buf, text)
        writeFrame(buf)
    }

    private func encodePickerItemActivate(generation: UInt32, activationID: UInt32) {
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_PICKER_ITEM_ACTIVATE])
        appendU32(&buf, generation)
        appendU32(&buf, activationID)
        writeFrame(buf)
    }

    private func encodePickerFit(generation: UInt32, rows: UInt16) {
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_PICKER_FIT])
        appendU32(&buf, generation)
        appendU16(&buf, rows)
        writeFrame(buf)
    }

    private func encodeActMenuTarget(_ target: ActMenuTarget) {
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_ACT_MENU_TARGET])
        switch target {
        case .picker(let generation, let activationID):
            buf.append(0)
            appendU32(&buf, generation)
            appendU32(&buf, activationID)
        case .fold(let windowID, let generation, let sourceLine):
            buf.count = 17
            buf[2] = 1
            writeU16(&buf, 3, windowID)
            writeU64(&buf, 5, generation)
            writeU32(&buf, 13, sourceLine)
        case .fileTree(let generation, let itemID):
            buf.count = 11
            buf[2] = 2
            writeU64(&buf, 3, generation)
            appendString16(&buf, itemID)
        case .approval(let sessionID, let requestID, let toolCallID):
            buf.append(3)
            appendString16(&buf, sessionID)
            appendString16(&buf, requestID)
            appendString16(&buf, toolCallID)
        case .tasksDrawer(let rowID):
            buf.append(4)
            appendString16(&buf, rowID)
        }
        writeFrame(buf)
    }

    /// Send a gui_action: file_tree_edit_confirm. Layout: opcode(1) + action_type(1) + edit_token(4) + text_len(2) + text(N).
    private func encodeFileTreeEditConfirm(token: UInt32, text: String) {
        let textData = text.data(using: .utf8) ?? Data()
        var buf = Data(count: 8 + textData.count)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FILE_TREE_EDIT_CONFIRM
        writeU32(&buf, 2, token)
        buf[6] = UInt8(textData.count >> 8)
        buf[7] = UInt8(textData.count & 0xFF)
        buf.replaceSubrange(8..<(8 + textData.count), with: textData)
        writeFrame(buf)
    }

    /// Send a gui_action: file_tree_edit_cancel. Layout: opcode(1) + action_type(1).
    private func encodeFileTreeEditCancel() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FILE_TREE_EDIT_CANCEL
        writeFrame(buf)
    }

    /// Sends the observed target identity and source paths, followed by the tree generation.
    private func encodeFileTreeDrop(sourcePaths: [String], targetIndex: UInt16, targetId: String, targetPathHash: UInt32, targetPath: String, targetIsDir: Bool, modifiers: UInt8, generation: UInt32) {
        var buf = Data()
        buf.append(OP_GUI_ACTION)
        buf.append(GUI_ACTION_FILE_TREE_DROP)
        appendU16(&buf, targetIndex)
        appendU32(&buf, targetPathHash)
        buf.append(targetIsDir ? 1 : 0)
        buf.append(modifiers)
        appendString16(&buf, targetId)
        appendString16(&buf, targetPath)
        appendU16(&buf, UInt16(sourcePaths.count))

        for path in sourcePaths {
            appendString16(&buf, path)
        }
        appendU32(&buf, generation)

        writeFrame(buf)
    }

    /// Send a gui_action: file_tree_collapse_all. Layout: opcode(1) + action_type(1).
    private func encodeFileTreeCollapseAll() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FILE_TREE_COLLAPSE_ALL
        writeFrame(buf)
    }

    /// Send a gui_action: file_tree_refresh. Layout: opcode(1) + action_type(1).
    private func encodeFileTreeRefresh() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FILE_TREE_REFRESH
        writeFrame(buf)
    }

    private func encodeSemanticItemActivate(surface: SemanticItemSurface, intent: UInt8, generation: UInt32, itemID: Data) {
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_SEMANTIC_ITEM_ACTIVATE, surface.rawValue, intent])
        appendU32(&buf, generation)
        appendU16(&buf, UInt16(itemID.count))
        buf.append(itemID)
        writeFrame(buf)
    }


    /// Send a gui_action: toggle_panel. Layout: opcode(1) + action_type(1) + panel(1).
    private func encodeTogglePanel(panel: UInt8) {
        var buf = Data(count: 3)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_TOGGLE_PANEL
        buf[2] = panel
        writeFrame(buf)
    }

    /// Send a gui_action: sidebar_action. Layout: opcode(1) + action_type(1) + id + kind + action.
    private func encodeSidebarAction(sidebarId: String, kind: String, action: String) {
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_SIDEBAR_ACTION])
        appendString16(&buf, sidebarId)
        appendString16(&buf, kind)
        appendString16(&buf, action)
        writeFrame(buf)
    }

    /// Send a gui_action: extension_action. Layout: opcode(1) + action_type(1) + extension_id + action + opaque payload.
    private func encodeExtensionAction(extensionID: String, action: String, payload: Data) {
        var buf = Data([OP_GUI_ACTION, GUI_ACTION_EXTENSION_ACTION])
        appendString16(&buf, extensionID)
        appendString16(&buf, action)
        buf.append(payload)
        writeFrame(buf)
    }

    /// Send a gui_action: new_tab. Layout: opcode(1) + action_type(1).
    private func encodeNewTab() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_NEW_TAB
        writeFrame(buf)
    }

    /// Send a gui_action: system_will_sleep. Layout: opcode(1) + action_type(1).
    private func encodeSystemWillSleep() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SYSTEM_WILL_SLEEP
        writeFrame(buf)
    }

    /// Send a gui_action: system_did_wake. Layout: opcode(1) + action_type(1).
    private func encodeSystemDidWake() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SYSTEM_DID_WAKE
        writeFrame(buf)
    }

    /// Send a gui_action: system_will_unmount.
    /// Layout: opcode(1) + action_type(1) + path_len(2) + path(path_len).
    private func encodeSystemWillUnmount(volumePath: String) {
        var buf = Data()
        buf.append(OP_GUI_ACTION)
        buf.append(GUI_ACTION_SYSTEM_WILL_UNMOUNT)
        appendString16(&buf, volumePath)
        writeFrame(buf)
    }

    /// Send a gui_action: power_thermal_state. Layout: opcode(1) + action_type(1) + low_power(1) + thermal_state(1).
    private func encodePowerThermalState(lowPowerMode: Bool, thermalState: UInt8) {
        var buf = Data(count: 4)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_POWER_THERMAL_STATE
        buf[2] = lowPowerMode ? 1 : 0
        buf[3] = thermalState
        writeFrame(buf)
    }

    /// Send a gui_action: cmd_copy (mode-aware copy from menu bar).
    private func encodeCmdCopy() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_CMD_COPY
        writeFrame(buf)
    }

    /// Send a gui_action: cmd_cut (mode-aware cut from menu bar).
    private func encodeCmdCut() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_CMD_CUT
        writeFrame(buf)
    }

    /// Send a gui_action: agent_tool_toggle. Layout: opcode(1) + action_type(1) + message_id(4).
    private func encodeAgentToolToggle(messageID: UInt32) {
        var buf = Data(count: 6)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_AGENT_TOOL_TOGGLE
        writeU32(&buf, 2, messageID)
        writeFrame(buf)
    }

    /// Send a gui_action: execute_command. Layout: opcode(1) + action_type(1) + name_len(2) + name(name_len).
    ///
    /// Dispatches a named command through the BEAM's command registry.
    /// The command name must match a registered atom (e.g., "buffer_prev", "find_file").
    private func encodeExecuteCommand(name: String) {
        let utf8 = Array(name.utf8)
        let nameLen = utf8.count
        var buf = Data(count: 4 + nameLen)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_EXECUTE_COMMAND
        writeU16(&buf, 2, UInt16(nameLen))
        if nameLen > 0 {
            buf.replaceSubrange(4..<4 + nameLen, with: utf8.prefix(nameLen))
        }
        writeFrame(buf)
    }

    /// Send a gui_action: open_file. Layout: opcode(1) + action_type(1) + path_len(2) + path(path_len).
    private func encodeOpenFile(path: String) {
        let utf8 = Array(path.utf8)
        let pathLen = utf8.count
        var buf = Data(count: 4 + pathLen)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_OPEN_FILE
        writeU16(&buf, 2, UInt16(pathLen))
        if pathLen > 0 {
            buf.replaceSubrange(4..<(4 + pathLen), with: utf8[0..<pathLen])
        }
        writeFrame(buf)
    }

    // MARK: - Git Status Actions

    private func encodeGitPanelAction(_ subtype: UInt8, panelID: UInt64) {
        var buf = Data(count: 10)
        buf[0] = OP_GUI_ACTION
        buf[1] = subtype
        writeU64(&buf, 2, panelID)
        writeFrame(buf)
    }

    private func encodeGitCommit(panelID: UInt64, message: String, amend: Bool) {
        let utf8 = message.utf8
        let length = utf8.count
        var buf = Data(count: 13 + length)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_GIT_COMMIT
        writeU64(&buf, 2, panelID)
        buf[10] = amend ? 1 : 0
        writeU16(&buf, 11, UInt16(length))
        buf.replaceSubrange(13..<(13 + length), with: utf8)
        writeFrame(buf)
    }

    /// Sends the exact Git toast identity offered for Pull & Retry.
    private func encodeGitPullAndRetry(toastID: UInt64) {
        var buf = Data(count: 10)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_GIT_PULL_AND_RETRY
        writeU64(&buf, 2, toastID)
        writeFrame(buf)
    }

    private func encodeWorkspaceRename(id: UInt16, name: String) {
        let utf8 = Array(name.utf8)
        let nameLen = utf8.count
        var buf = Data(count: 6 + nameLen)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_WORKSPACE_RENAME
        writeU16(&buf, 2, id)
        writeU16(&buf, 4, UInt16(nameLen))
        if nameLen > 0 {
            buf.replaceSubrange(6..<(6 + nameLen), with: utf8[0..<nameLen])
        }
        writeFrame(buf)
    }

    private func encodeWorkspaceSetIcon(id: UInt16, icon: String) {
        let utf8 = Array(icon.utf8)
        let iconLen = utf8.count
        var buf = Data(count: 5 + iconLen)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_WORKSPACE_SET_ICON
        writeU16(&buf, 2, id)
        buf[4] = UInt8(iconLen)
        if iconLen > 0 {
            buf.replaceSubrange(5..<(5 + iconLen), with: utf8[0..<iconLen])
        }
        writeFrame(buf)
    }

    private func encodeWorkspaceClose(id: UInt16) {
        var buf = Data(count: 4)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_WORKSPACE_CLOSE
        writeU16(&buf, 2, id)
        writeFrame(buf)
    }

    /// gui_action which_key_press: path(string16) + codepoint(u32) + modifiers(u8).
    private func encodeWhichKeyPress(path: String, codepoint: UInt32, modifiers: UInt8) {
        let utf8 = Array(path.utf8)
        var buf = Data(count: 4 + utf8.count + 5)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_WHICH_KEY_PRESS
        writeU16(&buf, 2, UInt16(utf8.count))
        if !utf8.isEmpty { buf.replaceSubrange(4..<4 + utf8.count, with: utf8) }
        writeU32(&buf, 4 + utf8.count, codepoint)
        buf[8 + utf8.count] = modifiers
        writeFrame(buf)
    }

    /// gui_action which_key_back: path(string16).
    private func encodeWhichKeyBack(path: String) {
        let utf8 = Array(path.utf8)
        var buf = Data(count: 4 + utf8.count)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_WHICH_KEY_BACK
        writeU16(&buf, 2, UInt16(utf8.count))
        if !utf8.isEmpty { buf.replaceSubrange(4..<4 + utf8.count, with: utf8) }
        writeFrame(buf)
    }

    /// Send a gui_action: space_leader_chord.
    /// Clean chord: SPC was never sent. The BEAM enters leader mode directly.
    /// Layout: opcode(1) + action_type(1) + codepoint(4) + modifiers(1).
    private func encodeSpaceLeaderChord(codepoint: UInt32, modifiers: UInt8) {
        var buf = Data(count: 7)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SPACE_LEADER_CHORD
        writeU32(&buf, 2, codepoint)
        buf[6] = modifiers
        writeFrame(buf)
    }

    /// Send a gui_action: space_leader_retract.
    /// Fallback chord: SPC was already sent (grace timer fired). The BEAM
    /// deletes the space and enters leader mode.
    /// Same wire format as chord (the BEAM needs the key that triggered it).
    private func encodeSpaceLeaderRetract(codepoint: UInt32, modifiers: UInt8) {
        var buf = Data(count: 7)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SPACE_LEADER_RETRACT
        writeU32(&buf, 2, codepoint)
        buf[6] = modifiers
        writeFrame(buf)
    }

    /// Send a gui_action: find_pasteboard_search.
    /// Layout: opcode(1) + action_type(1) + direction(1) + text_len(2) + text.
    /// Direction: 0 = forward (Cmd+G), 1 = backward (Cmd+Shift+G).
    private func encodeFindPasteboardSearch(text: String, direction: UInt8) {
        let utf8 = Array(text.utf8)
        let textLen = utf8.count
        var buf = Data(count: 5 + textLen)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FIND_PASTEBOARD_SEARCH
        buf[2] = direction
        writeU16(&buf, 3, UInt16(textLen))
        if textLen > 0 {
            buf.replaceSubrange(5..<(5 + textLen), with: utf8[0..<textLen])
        }
        writeFrame(buf)
    }

    private func encodeGitEntryAction(_ actionType: UInt8, _ target: GitStatusEntryTarget) {
        var buf = Data(count: 10)
        buf[0] = OP_GUI_ACTION
        buf[1] = actionType
        writeU64(&buf, 2, target.panelID)
        appendString16(&buf, target.path)
        buf.append(target.section)
        writeFrame(buf)
    }

    /// Send a gui_action: chat_scrolled_away_from_bottom. Layout: opcode(1) + action_type(1).
    /// Reports that the reader scrolled away from the transcript bottom (#2654),
    /// pausing BEAM-side auto-follow.
    private func encodeChatScrolledAwayFromBottom() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_CHAT_SCROLLED_AWAY_FROM_BOTTOM
        writeFrame(buf)
    }

    /// Send a gui_action: chat_returned_to_bottom. Layout: opcode(1) + action_type(1).
    /// Reports that the reader returned to the transcript bottom (#2654),
    /// re-pinning BEAM-side auto-follow.
    private func encodeChatReturnedToBottom() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_CHAT_RETURNED_TO_BOTTOM
        writeFrame(buf)
    }


    /// Send scroll_to_line with the observed pane identity and target line.
    private func encodeScrollToLine(windowID: UInt16, generation: UInt64, line: UInt32) {
        var buf = Data(count: 16)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SCROLL_TO_LINE
        writeU16(&buf, 2, windowID)
        writeU64(&buf, 4, generation)
        writeU32(&buf, 12, line)
        writeFrame(buf)
    }

    /// Send fold_toggle_at_line with the observed pane identity and buffer line.
    private func encodeFoldToggleAtLine(windowId: UInt16, generation: UInt64, bufferLine: UInt32) {
        var buf = Data(count: 16)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FOLD_TOGGLE_AT_LINE
        writeU16(&buf, 2, windowId)
        writeU64(&buf, 4, generation)
        writeU32(&buf, 12, bufferLine)
        writeFrame(buf)
    }

    /// Send a gui_action: focus_window. Layout: opcode(1) + action_type(1) + window_id(2) + pane_generation(8).
    private func encodeFocusWindow(windowId: UInt16, generation: UInt64) {
        var buf = Data(count: 12)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FOCUS_WINDOW
        writeU16(&buf, 2, windowId)
        writeU64(&buf, 4, generation)
        writeFrame(buf)
    }

    /// Send a gui_action: config_query. Layout: opcode(1) + action_type(1).
    private func encodeConfigQuery() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_CONFIG_QUERY
        writeFrame(buf)
    }

    /// Send a gui_action: config_update. Layout: opcode(1) + action_type(1) + key_len(1) + key + value.
    private func encodeConfigUpdate(key: String, value: SettingValue) {
        let keyBytes = Array(key.utf8)
        var buf = Data()
        buf.append(OP_GUI_ACTION)
        buf.append(GUI_ACTION_CONFIG_UPDATE)
        buf.append(UInt8(keyBytes.count))
        buf.append(contentsOf: keyBytes)
        appendSettingValue(value, to: &buf)
        writeFrame(buf)
    }

    /// Send a gui_action: notification_dismiss. Layout: opcode(1) + action_type(1) + id_len(2) + id.
    private func encodeNotificationDismiss(id: String) {
        var buf = Data()
        buf.append(OP_GUI_ACTION)
        buf.append(GUI_ACTION_NOTIFICATION_DISMISS)
        appendString16(&buf, id)
        writeFrame(buf)
    }

    /// Send a gui_action: notification_action. Layout: opcode(1) + action_type(1) + id_len(2) + id + action_len(2) + action_id.
    private func encodeNotificationAction(id: String, actionId: String) {
        var buf = Data()
        buf.append(OP_GUI_ACTION)
        buf.append(GUI_ACTION_NOTIFICATION_ACTION)
        appendString16(&buf, id)
        appendString16(&buf, actionId)
        writeFrame(buf)
    }

    /// Send a gui_action: observatory_inspect. Layout: opcode(1) + action_type(1) + pid_len(2) + pid.
    private func encodeObservatoryInspect(pid: String) {
        var buf = Data()
        buf.append(OP_GUI_ACTION)
        buf.append(GUI_ACTION_OBSERVATORY_INSPECT)
        appendString16(&buf, pid)
        writeFrame(buf)
    }

    /// Send a gui_action: font_size_adjust. Layout: opcode(1) + action_type(1) + direction(1).
    /// Direction: 0x00 = decrease, 0x01 = increase, 0x02 = reset.
    private func encodeFontSizeAdjust(direction: UInt8) {
        var buf = Data(count: 3)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_FONT_SIZE_ADJUST
        buf[2] = direction
        writeFrame(buf)
    }

    // MARK: - Search Toolbar Actions

    /// Send a gui_action: search_focus. Layout: opcode(1) + action_type(1) + replace_mode(1).
    private func encodeSearchFocus(replaceMode: Bool) {
        var buf = Data(count: 3)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SEARCH_FOCUS
        buf[2] = replaceMode ? 1 : 0
        writeFrame(buf)
    }

    /// Send a correlated gui_action: search_query.
    /// Layout: opcode(1) + action_type(1) + session_id(4) + edit_seq(4) + query_len(2) + query + flags(1).
    private func encodeSearchQuery(sessionID: UInt32, editSeq: UInt32, query: String, flags: UInt8) {
        let utf8 = Array(query.utf8)
        let queryLen = utf8.count
        var buf = Data(count: 12 + queryLen + 1)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SEARCH_QUERY
        writeU32(&buf, 2, sessionID)
        writeU32(&buf, 6, editSeq)
        writeU16(&buf, 10, UInt16(queryLen))
        if queryLen > 0 {
            buf.replaceSubrange(12..<(12 + queryLen), with: utf8)
        }
        buf[12 + queryLen] = flags
        writeFrame(buf)
    }

    /// Send a gui_action: search_next. Layout: opcode(1) + action_type(1).
    private func encodeSearchNext() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SEARCH_NEXT
        writeFrame(buf)
    }

    /// Send a gui_action: search_prev. Layout: opcode(1) + action_type(1).
    private func encodeSearchPrev() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SEARCH_PREV
        writeFrame(buf)
    }

    /// Send a gui_action: search_replace. Layout: opcode(1) + action_type(1) + replacement_len(2) + replacement.
    private func encodeSearchReplace(replacement: String) {
        let utf8 = Array(replacement.utf8)
        let repLen = utf8.count
        var buf = Data(count: 4 + repLen)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SEARCH_REPLACE
        writeU16(&buf, 2, UInt16(repLen))
        if repLen > 0 {
            buf.replaceSubrange(4..<(4 + repLen), with: utf8[0..<repLen])
        }
        writeFrame(buf)
    }

    /// Send a gui_action: search_replace_all. Layout: opcode(1) + action_type(1) + replacement_len(2) + replacement.
    private func encodeSearchReplaceAll(replacement: String) {
        let utf8 = Array(replacement.utf8)
        let repLen = utf8.count
        var buf = Data(count: 4 + repLen)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SEARCH_REPLACE_ALL
        writeU16(&buf, 2, UInt16(repLen))
        if repLen > 0 {
            buf.replaceSubrange(4..<(4 + repLen), with: utf8[0..<repLen])
        }
        writeFrame(buf)
    }

    /// Send a gui_action: search_dismiss. Layout: opcode(1) + action_type(1).
    private func encodeSearchDismiss() {
        var buf = Data(count: 2)
        buf[0] = OP_GUI_ACTION
        buf[1] = GUI_ACTION_SEARCH_DISMISS
        writeFrame(buf)
    }

    private func appendSettingValue(_ value: SettingValue, to buf: inout Data) {
        switch value {
        case .bool(let enabled):
            buf.append(SETTING_VALUE_BOOL)
            buf.append(enabled ? 1 : 0)
        case .int(let number):
            buf.append(SETTING_VALUE_INT)
            appendI32(Int32(clamping: number), to: &buf)
        case .string(let text):
            buf.append(SETTING_VALUE_STRING)
            appendString16(&buf, text)
        case .atom(let text):
            buf.append(SETTING_VALUE_ATOM)
            appendString16(&buf, text)
        case .float(let number):
            buf.append(SETTING_VALUE_FLOAT)
            appendFloat64(number, to: &buf)
        }
    }

    private func appendI32(_ value: Int32, to buf: inout Data) {
        let unsigned = UInt32(bitPattern: value)
        buf.append(UInt8((unsigned >> 24) & 0xFF))
        buf.append(UInt8((unsigned >> 16) & 0xFF))
        buf.append(UInt8((unsigned >> 8) & 0xFF))
        buf.append(UInt8(unsigned & 0xFF))
    }

    private func appendFloat64(_ value: Double, to buf: inout Data) {
        let bits = value.bitPattern.bigEndian
        withUnsafeBytes(of: bits) { rawBuffer in
            buf.append(contentsOf: rawBuffer)
        }
    }

    // MARK: - Private

    /// Admit a length-prefixed frame before scheduling asynchronous POSIX `write()` work.
    ///
    /// `FileHandle.write()` raises an ObjC `NSFileHandleOperationException`
    /// on EPIPE that Swift cannot catch, zombifying the app. POSIX `write()`
    /// returns -1 and sets `errno = EPIPE`, which we handle by flipping
    /// `connected` to false. The file descriptor is non-blocking, so pipe
    /// backpressure returns EAGAIN instead of freezing the caller.
    private func writeFrame(_ payload: Data, deliveryPolicy: DeliveryPolicy = .durable) {
        withWriteQueue {
            if let rejection = admit(payload: payload, deliveryPolicy: deliveryPolicy) {
                lastAdmissionRejection = rejection
                return
            }
            lastAdmissionRejection = nil
            scheduleDrainPass()
        }
    }

    /// Admits a lifecycle frame only when this exact transport can retain it durably.
    ///
    /// The file descriptor is nonblocking, so this ordered queue hop cannot wait on pipe backpressure.
    /// A false result lets AppKit cancel termination instead of approving a quit that the BEAM never received.
    private func writeCriticalFrame(_ payload: Data) -> Bool {
        withWriteQueue {
            if let rejection = admit(payload: payload, deliveryPolicy: .durable) {
                lastAdmissionRejection = rejection
                return false
            }
            lastAdmissionRejection = nil
            scheduleDrainPass()
            return true
        }
    }

    private func withWriteQueue<T>(_ operation: () -> T) -> T {
        if DispatchQueue.getSpecific(key: writeQueueKey) != nil {
            return operation()
        }
        return writeQueue.sync(execute: operation)
    }

    private func admit(payload: Data, deliveryPolicy: DeliveryPolicy) -> OutboundActionRejection? {
        guard connected else { return .disconnected }
        guard payload.count <= maximumPayloadSize else {
            if deliveryPolicy != .diagnostic {
                failTransport(.frameTooLarge(limit: maximumPayloadSize, payloadBytes: payload.count))
            }
            return .payloadTooLarge(limitBytes: maximumPayloadSize, attemptedBytes: payload.count)
        }

        let frame = QueuedFrame(bytes: makeFrame(payload), deliveryPolicy: deliveryPolicy)
        if replaceCoalescibleTail(with: frame) {
            return nil
        }

        guard frame.bytes.count <= maxBufferSize,
              bufferSize <= maxBufferSize - frame.bytes.count else {
            if deliveryPolicy != .diagnostic {
                failTransport(.capacityExhausted(limit: maxBufferSize, attemptedFrameBytes: frame.bytes.count))
            }
            return .capacityExhausted(limitBytes: maxBufferSize, attemptedBytes: frame.bytes.count)
        }

        queuedFrames.append(frame)
        bufferSize += frame.bytes.count
        return nil
    }

    private func replaceCoalescibleTail(with frame: QueuedFrame) -> Bool {
        guard case .coalescing = frame.deliveryPolicy,
              firstQueuedFrameIndex < queuedFrames.count,
              let tail = queuedFrames.last,
              tail.writeOffset == 0,
              tail.deliveryPolicy == frame.deliveryPolicy else { return false }

        let replacementSize = bufferSize - tail.bytes.count + frame.bytes.count
        guard replacementSize <= maxBufferSize else { return false }

        queuedFrames[queuedFrames.count - 1] = frame
        bufferSize = replacementSize
        return true
    }

    private func makeFrame(_ payload: Data) -> Data {
        var frame = Data(count: 4 + payload.count)
        let len = UInt32(payload.count)
        frame[0] = UInt8((len >> 24) & 0xFF)
        frame[1] = UInt8((len >> 16) & 0xFF)
        frame[2] = UInt8((len >> 8) & 0xFF)
        frame[3] = UInt8(len & 0xFF)
        frame.replaceSubrange(4..<(4 + payload.count), with: payload)
        return frame
    }

    private func drainBuffer(writeCallBudget: Int) {
        guard connected else { return }

        var writeCalls = 0
        while firstQueuedFrameIndex < queuedFrames.count, writeCalls < writeCallBudget {
            let head = queuedFrames[firstQueuedFrameIndex]
            writeCalls += 1
            let written = head.bytes.withUnsafeBytes { buffer -> Int in
                guard let ptr = buffer.baseAddress else { return 0 }
                return writeOperation(fd, ptr.advanced(by: head.writeOffset), head.remainingByteCount)
            }

            if written > 0 {
                guard written <= head.remainingByteCount else {
                    failTransport(.writeFailed(errorCode: EIO))
                    return
                }

                let nextOffset = head.writeOffset + written
                if nextOffset == head.bytes.count {
                    firstQueuedFrameIndex += 1
                    bufferSize -= head.bytes.count
                    compactCompletedFramesIfNeeded()
                } else {
                    queuedFrames[firstQueuedFrameIndex].writeOffset = nextOffset
                }
                continue
            }

            if written == 0 {
                scheduleDrainRetry()
                return
            }

            let error = errno
            if error == EINTR {
                continue
            }
            if error == EAGAIN || error == EWOULDBLOCK {
                scheduleDrainRetry()
                return
            }

            failTransport(.writeFailed(errorCode: Int32(error)))
            return
        }

        if firstQueuedFrameIndex < queuedFrames.count {
            scheduleDrainPass()
        }
    }

    private func scheduleDrainPass() {
        guard !drainPassScheduled, connected else { return }
        drainPassScheduled = true
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.drainPassScheduled = false
            self.drainBuffer(writeCallBudget: self.maximumWriteCallsPerDrainPass)
        }
    }

    private func scheduleDrainRetry() {
        guard let retryDelay, !drainRetryScheduled, connected else { return }
        drainRetryScheduled = true
        writeQueue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self else { return }
            self.drainRetryScheduled = false
            self.drainBuffer(writeCallBudget: self.maximumWriteCallsPerDrainPass)
        }
    }

    private func failTransport(_ failure: OutboundTransportFailure) {
        guard !terminalFailureReported else { return }
        let undeliveredFrames = queuedFrames[firstQueuedFrameIndex...]
            .filter { $0.deliveryPolicy == .durable }
        let report = OutboundTransportFailureReport(
            failure: failure,
            undeliveredDurableFrameCount: undeliveredFrames.count,
            undeliveredDurableByteCount: undeliveredFrames.reduce(0) { $0 + $1.remainingByteCount }
        )
        terminalFailureReported = true
        connected = false
        clearQueue()

        let callback = onTransportFailure
        MainRunLoopAction {
            callback(report)
        }.enqueue()
    }

    private func bufferedData() -> Data {
        queuedFrames[firstQueuedFrameIndex...].reduce(into: Data()) { data, frame in
            data.append(frame.bytes.subdata(in: frame.writeOffset..<frame.bytes.count))
        }
    }

    private func headWriteOffset() -> Int? {
        guard firstQueuedFrameIndex < queuedFrames.count else { return nil }
        return queuedFrames[firstQueuedFrameIndex].writeOffset
    }

    private func compactCompletedFramesIfNeeded() {
        if firstQueuedFrameIndex == queuedFrames.count {
            queuedFrames.removeAll(keepingCapacity: true)
            firstQueuedFrameIndex = 0
            return
        }

        guard firstQueuedFrameIndex >= 64,
              firstQueuedFrameIndex * 2 >= queuedFrames.count else { return }
        queuedFrames.removeFirst(firstQueuedFrameIndex)
        firstQueuedFrameIndex = 0
    }

    private func clearQueue() {
        queuedFrames.removeAll(keepingCapacity: false)
        firstQueuedFrameIndex = 0
        bufferSize = 0
    }

    private static func configureNonBlocking(fileDescriptor: Int32) -> Int32? {
        let flags = fcntl(fileDescriptor, F_GETFL, 0)
        guard flags >= 0 else { return errno }
        guard fcntl(fileDescriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else { return errno }
        return nil
    }

    private func fileTreeDropPayloadError(sourcePaths: [String], targetId: String, targetPath: String) -> String? {
        if sourcePaths.count > Int(UInt16.max) {
            return "File tree drop rejected: too many source paths for GUI protocol"
        }

        if !fitsString16(targetId) {
            return "File tree drop rejected: target identity exceeds GUI protocol limit"
        }

        if !fitsString16(targetPath) {
            return "File tree drop rejected: target path exceeds GUI protocol limit"
        }

        if sourcePaths.contains(where: { !fitsString16($0) }) {
            return "File tree drop rejected: source path exceeds GUI protocol limit"
        }

        return nil
    }

    private func fitsString16(_ text: String) -> Bool {
        text.utf8.count <= Int(UInt16.max)
    }

    private func appendU16(_ buf: inout Data, _ value: UInt16) {
        buf.append(UInt8((value >> 8) & 0xFF))
        buf.append(UInt8(value & 0xFF))
    }

    private func appendU32(_ buf: inout Data, _ value: UInt32) {
        buf.append(UInt8((value >> 24) & 0xFF))
        buf.append(UInt8((value >> 16) & 0xFF))
        buf.append(UInt8((value >> 8) & 0xFF))
        buf.append(UInt8(value & 0xFF))
    }

    private func appendString16(_ buf: inout Data, _ text: String) {
        let utf8 = Array(text.utf8)
        let length = utf8.count
        appendU16(&buf, UInt16(length))
        if length > 0 {
            buf.append(contentsOf: utf8[0..<length])
        }
    }

    private func writeU16(_ buf: inout Data, _ offset: Int, _ value: UInt16) {
        buf[offset] = UInt8((value >> 8) & 0xFF)
        buf[offset + 1] = UInt8(value & 0xFF)
    }

    private func writeU32(_ buf: inout Data, _ offset: Int, _ value: UInt32) {
        buf[offset] = UInt8((value >> 24) & 0xFF)
        buf[offset + 1] = UInt8((value >> 16) & 0xFF)
        buf[offset + 2] = UInt8((value >> 8) & 0xFF)
        buf[offset + 3] = UInt8(value & 0xFF)
    }

    private func writeU64(_ buf: inout Data, _ offset: Int, _ value: UInt64) {
        buf[offset] = UInt8((value >> 56) & 0xFF)
        buf[offset + 1] = UInt8((value >> 48) & 0xFF)
        buf[offset + 2] = UInt8((value >> 40) & 0xFF)
        buf[offset + 3] = UInt8((value >> 32) & 0xFF)
        buf[offset + 4] = UInt8((value >> 24) & 0xFF)
        buf[offset + 5] = UInt8((value >> 16) & 0xFF)
        buf[offset + 6] = UInt8((value >> 8) & 0xFF)
        buf[offset + 7] = UInt8(value & 0xFF)
    }

    private func writeI16(_ buf: inout Data, _ offset: Int, _ value: Int16) {
        writeU16(&buf, offset, UInt16(bitPattern: value))
    }
}
