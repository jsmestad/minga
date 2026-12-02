import Testing

@Suite("Application quit coordinator")
struct ApplicationQuitCoordinatorTests {
    @Test("clean quit waits for matching core exit before approving AppKit")
    @MainActor func cleanQuitWaitsForCoreExit() {
        var requests: [UInt32] = []
        var replies: [Bool] = []
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { requests.append($0); return true },
            replyToAppKit: { replies.append($0) },
            presentFailure: { _ in },
            restoreFocus: {}
        )

        #expect(coordinator.begin() == .pending)
        #expect(requests == [1])

        coordinator.receive(response(requestID: 1, outcome: .proceeding))
        #expect(replies.isEmpty)

        #expect(coordinator.coreDidExit() == .approvedTermination)
        #expect(replies == [true])
    }

    @Test("Needs decision releases AppKit at once, and the core's cancel ends the attempt and permits another")
    @MainActor func needsDecisionReleasesAppKitThenCancel() {
        var requests: [UInt32] = []
        var replies: [Bool] = []
        var quits = 0
        var focusRestores = 0
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { requests.append($0); return true },
            replyToAppKit: { replies.append($0) },
            quitApplication: { quits += 1 },
            presentFailure: { _ in Issue.record("A cancelled quit prompt is not a failure") },
            restoreFocus: { focusRestores += 1 }
        )

        #expect(coordinator.begin() == .pending)
        #expect(coordinator.begin() == .pending)
        #expect(requests == [1])
        coordinator.receive(response(requestID: 1, outcome: .needsDecision, dirtyCount: 2))
        #expect(replies == [false])
        #expect(coordinator.state == .awaitingDecision(requestID: 1, connectionID: 1))

        coordinator.receive(response(requestID: 1, outcome: .cancelled))
        coordinator.receive(response(requestID: 1, outcome: .cancelled))
        #expect(replies == [false])
        #expect(quits == 0)
        #expect(focusRestores == 1)
        #expect(coordinator.state == .idle)

        #expect(coordinator.begin() == .pending)
        #expect(requests == [1, 2])
    }

    @Test("after Needs decision, the core's approval and exit quit the application itself")
    @MainActor func needsDecisionThenApprovalQuitsTheApp() {
        var replies: [Bool] = []
        var quits = 0
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { _ in true },
            replyToAppKit: { replies.append($0) },
            quitApplication: { quits += 1 },
            presentFailure: { Issue.record("Unexpected quit failure: \($0)") },
            restoreFocus: {}
        )

        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .needsDecision, dirtyCount: 1))
        coordinator.receive(response(requestID: 1, outcome: .proceeding))
        #expect(quits == 0)

        #expect(coordinator.coreDidExit() == .approvedTermination)
        #expect(replies == [false])
        #expect(quits == 1)
        #expect(coordinator.coreDidExit() == .noPendingQuit)
        #expect(quits == 1)
    }

    @Test("a repeated Quit while the quit prompt shows is cancelled at once, and the attempt still ends once")
    @MainActor func repeatedQuitWhilePromptShows() {
        var requests: [UInt32] = []
        var replies: [Bool] = []
        var quits = 0
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { requests.append($0); return true },
            replyToAppKit: { replies.append($0) },
            quitApplication: { quits += 1 },
            presentFailure: { Issue.record("Unexpected quit failure: \($0)") },
            restoreFocus: {}
        )

        #expect(ApplicationTerminationPolicy.reply(coreIsLive: true, coordinator: coordinator) == .terminateLater)
        coordinator.receive(response(requestID: 1, outcome: .needsDecision, dirtyCount: 1))
        #expect(replies == [false])

        #expect(ApplicationTerminationPolicy.reply(coreIsLive: true, coordinator: coordinator) == .terminateCancel)
        coordinator.receive(response(requestID: 1, outcome: .proceeding))
        #expect(ApplicationTerminationPolicy.reply(coreIsLive: true, coordinator: coordinator) == .terminateCancel)
        #expect(requests == [1])

        #expect(coordinator.coreDidExit() == .approvedTermination)
        #expect(replies == [false])
        #expect(quits == 1)
    }

    @Test("stale responses cannot resolve another attempt after the connection changes")
    @MainActor func rejectsStaleWork() {
        var requests: [UInt32] = []
        var replies: [Bool] = []
        var quits = 0
        var failures: [String] = []
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { requests.append($0); return true },
            replyToAppKit: { replies.append($0) },
            quitApplication: { quits += 1 },
            presentFailure: { failures.append($0) },
            restoreFocus: {}
        )

        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .needsDecision, dirtyCount: 1))
        coordinator.replaceConnection()
        #expect(replies == [false])
        #expect(failures.count == 1)

        coordinator.receive(response(requestID: 1, outcome: .proceeding))
        #expect(coordinator.state == .idle)

        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .cancelled))
        #expect(requests == [1, 2])
        #expect(replies == [false])
        #expect(quits == 0)
    }

    @Test("core exit while the quit prompt shows quits the app, since nothing is left to protect")
    @MainActor func earlyCoreExitWhilePromptShows() {
        var replies: [Bool] = []
        var quits = 0
        var failures: [String] = []
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { _ in true },
            replyToAppKit: { replies.append($0) },
            quitApplication: { quits += 1 },
            presentFailure: { failures.append($0) },
            restoreFocus: {}
        )

        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .needsDecision, dirtyCount: 1))

        #expect(coordinator.coreDidExit() == .approvedTermination)
        #expect(replies == [false])
        #expect(quits == 1)
        #expect(failures.isEmpty)

        // The app is quitting; a later Quit starts nothing new that could hold it.
        #expect(coordinator.coreDidExit() == .noPendingQuit)
        #expect(quits == 1)
    }

    @Test("Needs decision that arrives after the core exited quits instead of asking")
    @MainActor func needsDecisionAfterCoreExit() {
        var replies: [Bool] = []
        var failures: [String] = []
        let coordinator = makeCoordinator(replies: { replies.append($0) }, failures: { failures.append($0) })

        #expect(coordinator.begin() == .pending)
        #expect(coordinator.coreDidExit() == .awaitingConfirmation)
        #expect(coordinator.receive(response(requestID: 1, outcome: .needsDecision, dirtyCount: 1)) == .approvedTermination)
        #expect(replies == [true])
        #expect(failures.isEmpty)
        #expect(coordinator.state == .idle)
    }

    @Test("save failure is visible, cancels once, and preserves failure detail")
    @MainActor func saveFailureCancelsVisibly() {
        var replies: [Bool] = []
        var failures: [String] = []
        var focusRestores = 0
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { _ in true },
            replyToAppKit: { replies.append($0) },
            presentFailure: { failures.append($0) },
            restoreFocus: { focusRestores += 1 }
        )

        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(
            requestID: 1,
            outcome: .saveFailed,
            dirtyCount: 1,
            bufferName: "notes.txt",
            detail: "file changed outside Minga"
        ))

        #expect(replies == [false])
        #expect(failures == ["Quit was cancelled. notes.txt: file changed outside Minga"])
        #expect(focusRestores == 1)
    }

    @Test("live communication failure cancels instead of approving")
    @MainActor func communicationFailureCancels() {
        var replies: [Bool] = []
        var failures: [String] = []
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { _ in false },
            replyToAppKit: { replies.append($0) },
            presentFailure: { failures.append($0) },
            restoreFocus: {}
        )

        #expect(coordinator.begin() == .rejected)

        #expect(replies.isEmpty)
        #expect(failures.count == 1)
        #expect(coordinator.state == .idle)
    }

    @Test("connection replacement while proceeding cancels exactly once")
    @MainActor func proceedingConnectionReplacementCancelsOnce() {
        var replies: [Bool] = []
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { _ in true },
            replyToAppKit: { replies.append($0) },
            presentFailure: { _ in },
            restoreFocus: {}
        )

        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .proceeding))
        coordinator.replaceConnection()
        coordinator.replaceConnection()

        #expect(replies == [false])
        #expect(coordinator.state == .idle)
    }

    @Test("approval followed by EOF and actual process exit approves once")
    @MainActor func approvedEOFThenExit() {
        var replies: [Bool] = []
        var failures: [String] = []
        let coordinator = makeCoordinator(replies: { replies.append($0) }, failures: { failures.append($0) })
        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .proceeding))

        #expect(coordinator.transportDidDisconnect() == nil)
        #expect(replies.isEmpty)
        #expect(coordinator.coreDidExit() == .approvedTermination)
        #expect(coordinator.coreDidExit() == .noPendingQuit)
        #expect(replies == [true])
        #expect(failures.isEmpty)
    }

    @Test("actual process exit before the queued approval waits for the response")
    @MainActor func exitThenApproval() {
        var replies: [Bool] = []
        let coordinator = makeCoordinator(replies: { replies.append($0) })
        #expect(coordinator.begin() == .pending)
        #expect(coordinator.coreDidExit() == .awaitingConfirmation)
        #expect(replies.isEmpty)

        #expect(coordinator.receive(response(requestID: 1, outcome: .proceeding)) == .approvedTermination)
        #expect(replies == [true])
        #expect(coordinator.transportDidDisconnect() == .noPendingQuit)
        #expect(replies == [true])
    }

    @Test("process exit without approval quits once ordered EOF proves no response remains")
    @MainActor func exitWithoutApproval() {
        var replies: [Bool] = []
        var failures: [String] = []
        let coordinator = makeCoordinator(replies: { replies.append($0) }, failures: { failures.append($0) })
        #expect(coordinator.begin() == .pending)
        #expect(coordinator.coreDidExit() == .awaitingConfirmation)
        #expect(coordinator.transportDidDisconnect() == .approvedTermination)
        #expect(replies == [true])
        #expect(failures.isEmpty)
    }

    @Test("live process transport failure cancels only at the recovery deadline")
    @MainActor func liveTransportDeadline() {
        var replies: [Bool] = []
        let coordinator = makeCoordinator(replies: { replies.append($0) })
        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .proceeding))
        coordinator.transportDidDisconnect()
        #expect(replies.isEmpty)
        coordinator.transportRecoveryDidExpire()
        coordinator.transportRecoveryDidExpire()
        #expect(replies == [false])
    }

    @Test("dev EOF acts as process death for an approved quit or a core-initiated quit")
    @MainActor func devEOF() {
        var replies: [Bool] = []
        let coordinator = makeCoordinator(replies: { replies.append($0) })
        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .proceeding))
        coordinator.transportDidDisconnect()
        #expect(coordinator.coreDidExit() == .approvedTermination)
        #expect(replies == [true])

        coordinator.replaceConnection()
        coordinator.transportDidDisconnect()
        #expect(coordinator.coreDidExit() == .noPendingQuit)
        #expect(replies == [true])
    }

    @Test("connection replacement clears prior process and EOF facts")
    @MainActor func replacementResetsLifecycle() {
        var replies: [Bool] = []
        let coordinator = makeCoordinator(replies: { replies.append($0) })
        coordinator.transportDidDisconnect()
        #expect(coordinator.coreDidExit() == .noPendingQuit)
        coordinator.replaceConnection()
        #expect(coordinator.begin() == .pending)
        coordinator.receive(response(requestID: 1, outcome: .proceeding))
        #expect(replies.isEmpty)
        #expect(coordinator.coreDidExit() == .approvedTermination)
        #expect(replies == [true])
    }

    @MainActor private func makeCoordinator(
        replies: @escaping (Bool) -> Void,
        failures: @escaping (String) -> Void = { _ in }
    ) -> ApplicationQuitCoordinator {
        ApplicationQuitCoordinator(
            sendRequest: { _ in true },
            replyToAppKit: replies,
            presentFailure: failures,
            restoreFocus: {}
        )
    }

    @Test("delegate maps immediate send rejection directly to terminateCancel")
    @MainActor func delegateImmediateRejectionOrdering() {
        var events: [String] = []
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { _ in events.append("send"); return false },
            replyToAppKit: { _ in events.append("appkit-reply") },
            presentFailure: { _ in events.append("failure") },
            restoreFocus: { events.append("focus") }
        )

        let reply = ApplicationTerminationPolicy.reply(coreIsLive: true, coordinator: coordinator)
        events.append("returned")

        #expect(reply == .terminateCancel)
        #expect(events == ["send", "failure", "focus", "returned"])
    }

    @Test("delegate returns terminateNow for an already exited core")
    @MainActor func delegateAlreadyExitedCore() {
        var requests = 0
        let coordinator = ApplicationQuitCoordinator(
            sendRequest: { _ in requests += 1; return true },
            replyToAppKit: { _ in },
            presentFailure: { _ in },
            restoreFocus: {}
        )

        let reply = ApplicationTerminationPolicy.reply(coreIsLive: false, coordinator: coordinator)

        #expect(reply == .terminateNow)
        #expect(requests == 0)
    }

    private func response(
        requestID: UInt32,
        outcome: ApplicationQuitResponse.Outcome,
        dirtyCount: UInt16 = 0,
        bufferName: String = "",
        detail: String = ""
    ) -> ApplicationQuitResponse {
        ApplicationQuitResponse(
            requestID: requestID,
            outcome: outcome,
            dirtyCount: dirtyCount,
            bufferName: bufferName,
            detail: detail
        )
    }
}
