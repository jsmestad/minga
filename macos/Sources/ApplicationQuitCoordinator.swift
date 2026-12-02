import AppKit

/// The decision values of `application_quit_decision` (Save, Discard, Cancel). The app no longer sends one, because Minga asks in its own quit prompt.
enum ApplicationQuitDecision: UInt8, Sendable {
    case save = 0
    case discard = 1
    case cancel = 2
}

/// Maps one synchronous AppKit delegate callback to the correlated quit handshake.
@MainActor
enum ApplicationTerminationPolicy {
    static func reply(
        coreIsLive: Bool,
        waitingForFirstFrame: Bool = false,
        coordinator: ApplicationQuitCoordinator?
    ) -> NSApplication.TerminateReply {
        guard coreIsLive else { return .terminateNow }
        guard let coordinator else { return .terminateCancel }
        return coordinator.begin(waitingForFirstFrame: waitingForFirstFrame) == .pending ? .terminateLater : .terminateCancel
    }
}

/// Owns the AppKit side of one correlated application termination handshake.
///
/// The coordinator tracks protocol closure, process exit, and request identity.
/// Dirty-buffer inventory and every save or discard decision remain authoritative on the BEAM.
///
/// AppKit waits in `terminateLater` while the core answers. If the core exits before the quit completes, the quit goes ahead: the
/// unsaved text lived in the core, so nothing is left to protect. When something is at stake the core answers Needs decision and asks in
/// its own quit prompt, in the editor window. AppKit's modal termination loop does not let SwiftUI update that window, so the
/// coordinator releases AppKit (`replyToAppKit(false)`) and keeps waiting for the outcome; if the core then quits, the coordinator
/// quits the application itself (`quitApplication`).
@MainActor
final class ApplicationQuitCoordinator {

    enum State: Equatable {
        case idle
        case awaitingStartup
        case awaitingResponse(requestID: UInt32, connectionID: UInt64)
        /// The core asks in its own quit prompt; AppKit has been released.
        case awaitingDecision(requestID: UInt32, connectionID: UInt64)
        case proceeding(requestID: UInt32, connectionID: UInt64)
    }

    enum CoreExitDisposition: Equatable {
        case noPendingQuit
        case approvedTermination
        case cancelledTermination
        case awaitingConfirmation
    }

    enum BeginDisposition: Equatable {
        case pending
        case rejected
    }

    private(set) var state: State = .idle
    private var nextRequestID: UInt32 = 1
    private var connectionID: UInt64 = 1
    private var coreExited = false
    private var transportClosed = false
    /// True from a pending `begin` until AppKit gets its reply.
    private var appKitIsWaiting = false
    private let sendRequest: (UInt32) -> Bool
    private let replyToAppKit: (Bool) -> Void
    private let quitApplication: () -> Void
    private let presentFailure: (String) -> Void
    private let restoreFocus: () -> Void

    init(
        sendRequest: @escaping (UInt32) -> Bool,
        replyToAppKit: @escaping (Bool) -> Void,
        quitApplication: @escaping () -> Void = {},
        presentFailure: @escaping (String) -> Void,
        restoreFocus: @escaping () -> Void
    ) {
        self.sendRequest = sendRequest
        self.replyToAppKit = replyToAppKit
        self.quitApplication = quitApplication
        self.presentFailure = presentFailure
        self.restoreFocus = restoreFocus
    }

    /// Begins one request or reuses the request already pending with AppKit.
    func begin(waitingForFirstFrame: Bool = false) -> BeginDisposition {
        // While AppKit waits, a repeated Quit joins the pending attempt. Once Needs decision released AppKit, Minga's quit prompt
        // already asks, so a repeated Quit is cancelled at once instead of holding AppKit in a wait nothing would answer.
        guard state == .idle else { return appKitIsWaiting ? .pending : .rejected }
        if waitingForFirstFrame {
            state = .awaitingStartup
            appKitIsWaiting = true
            return .pending
        }
        let disposition = sendQuitRequest(appKitIsWaiting: false)
        appKitIsWaiting = disposition == .pending
        return disposition
    }

    /// The BEAM must not retain a quit request that startup recovery can cancel locally.
    func startupDidFinish() {
        guard state == .awaitingStartup else { return }
        _ = sendQuitRequest(appKitIsWaiting: true)
    }

    private func sendQuitRequest(appKitIsWaiting: Bool) -> BeginDisposition {
        let requestID = allocateRequestID()
        let requestConnectionID = connectionID
        state = .awaitingResponse(requestID: requestID, connectionID: requestConnectionID)

        guard sendRequest(requestID) else {
            state = .idle
            if appKitIsWaiting { finish(approved: false) }
            presentFailure("Minga could not contact the editor core. Quit was cancelled.")
            restoreFocus()
            return .rejected
        }

        return .pending
    }

    /// Applies one response only when both the connection and request still match.
    @discardableResult
    func receive(_ response: ApplicationQuitResponse) -> CoreExitDisposition? {
        let expectedConnectionID = connectionID
        guard requestMatches(response.requestID, connectionID: expectedConnectionID) else { return nil }

        switch response.outcome {
        case .needsDecision where coreExited:
            // The core is already gone, and the unsaved text it asked about went with it, so there is nothing left to decide.
            state = .idle
            finish(approved: true)
            return .approvedTermination

        case .needsDecision:
            guard case let .awaitingResponse(activeRequestID, activeConnectionID) = state,
                  activeRequestID == response.requestID,
                  activeConnectionID == expectedConnectionID else { return nil }
            state = .awaitingDecision(requestID: response.requestID, connectionID: expectedConnectionID)
            releaseAppKit()

        case .proceeding:
            switch state {
            case let .awaitingResponse(activeRequestID, activeConnectionID),
                 let .awaitingDecision(activeRequestID, activeConnectionID):
                guard activeRequestID == response.requestID, activeConnectionID == expectedConnectionID else { return nil }
            case .idle, .awaitingStartup, .proceeding:
                return nil
            }
            state = .proceeding(requestID: response.requestID, connectionID: expectedConnectionID)
            if coreExited { return coreDidExit() }

        case .cancelled:
            cancel(requestID: response.requestID, connectionID: expectedConnectionID, message: nil)

        case .saveFailed:
            let subject = response.bufferName.isEmpty ? "A buffer" : response.bufferName
            let reason = response.detail.isEmpty ? "could not be saved" : response.detail
            cancel(
                requestID: response.requestID,
                connectionID: expectedConnectionID,
                message: "Quit was cancelled. \(subject): \(reason)"
            )
        }
        return coreExited && state == .idle ? .cancelledTermination : nil
    }

    /// Completes AppKit termination only after the matching core actually exits.
    func coreDidExit() -> CoreExitDisposition {
        coreExited = true
        switch state {
        case .awaitingStartup:
            cancelDeferredQuit()
            return .cancelledTermination

        case .proceeding(_, let expectedConnectionID) where expectedConnectionID == connectionID:
            state = .idle
            finish(approved: true)
            return .approvedTermination

        case .awaitingResponse where !transportClosed:
            // Process termination and reader delivery use independent queues. Drain the final response before deciding whether quit was approved.
            return .awaitingConfirmation

        case .awaitingResponse(_, let expectedConnectionID) where expectedConnectionID == connectionID,
             .awaitingDecision(_, let expectedConnectionID) where expectedConnectionID == connectionID:
            // The core exited before it answered, or while its quit prompt showed. Its unsaved text went with it, so nothing is
            // left to protect: the quit goes ahead rather than leaving a window that can no longer save or quit.
            state = .idle
            finish(approved: true)
            return .approvedTermination

        case .idle, .proceeding, .awaitingResponse, .awaitingDecision:
            return .noPendingQuit
        }
    }

    /// Rejects every pending response from an old transport after reconnection.
    func replaceConnection() {
        let previousState = state

        switch previousState {
        case .awaitingStartup:
            cancelDeferredQuit()

        case .awaitingResponse(let requestID, let oldConnectionID),
             .awaitingDecision(let requestID, let oldConnectionID):
            cancel(
                requestID: requestID,
                connectionID: oldConnectionID,
                message: "The editor core connection changed before quit completed. Quit was cancelled."
            )

        case .proceeding:
            state = .idle
            finish(approved: false)
            presentFailure("The editor core restarted before quit completed. Quit was cancelled.")
            restoreFocus()

        case .idle:
            break
        }

        connectionID &+= 1
        coreExited = false
        transportClosed = false
    }

    /// Records ordered reader closure without confusing it with process death in bundle mode.
    @discardableResult
    func transportDidDisconnect() -> CoreExitDisposition? {
        transportClosed = true
        return coreExited ? coreDidExit() : nil
    }

    /// Ends a bounded wait when a broken transport does not produce a confirmed quit.
    func transportRecoveryDidExpire() {
        switch state {
        case .awaitingStartup:
            cancelDeferredQuit()
        case .awaitingResponse(let requestID, let expectedConnectionID),
             .awaitingDecision(let requestID, let expectedConnectionID),
             .proceeding(let requestID, let expectedConnectionID):
            cancel(
                requestID: requestID,
                connectionID: expectedConnectionID,
                message: "The editor core connection closed before quit completed. Quit was cancelled."
            )
        case .idle:
            break
        }
    }

    /// Releases AppKit without leaving a pending request on the BEAM.
    func startupDidFail() {
        guard state == .awaitingStartup else { return }
        cancelDeferredQuit()
    }

    private func cancelDeferredQuit() {
        state = .idle
        finish(approved: false)
        restoreFocus()
    }

    /// Lets AppKit's run loop go back to normal while the core's quit prompt shows, so the window draws it.
    private func releaseAppKit() {
        guard appKitIsWaiting else { return }
        appKitIsWaiting = false
        replyToAppKit(false)
    }

    /// Ends the attempt: AppKit gets its reply while it waits; once released, an approved quit quits the application.
    private func finish(approved: Bool) {
        if appKitIsWaiting {
            appKitIsWaiting = false
            replyToAppKit(approved)
        } else if approved {
            quitApplication()
        }
    }

    private func requestMatches(_ requestID: UInt32, connectionID expectedConnectionID: UInt64) -> Bool {
        switch state {
        case let .awaitingResponse(activeRequestID, activeConnectionID),
             let .awaitingDecision(activeRequestID, activeConnectionID),
             let .proceeding(activeRequestID, activeConnectionID):
            return activeRequestID == requestID
                && activeConnectionID == expectedConnectionID
                && connectionID == expectedConnectionID
        case .idle, .awaitingStartup:
            return false
        }
    }

    private func cancel(requestID: UInt32, connectionID expectedConnectionID: UInt64, message: String?) {
        guard requestMatches(requestID, connectionID: expectedConnectionID) else { return }
        state = .idle
        finish(approved: false)
        if let message { presentFailure(message) }
        restoreFocus()
    }

    private func allocateRequestID() -> UInt32 {
        let allocated = nextRequestID
        nextRequestID = nextRequestID == UInt32.max ? 1 : nextRequestID + 1
        return allocated
    }
}
