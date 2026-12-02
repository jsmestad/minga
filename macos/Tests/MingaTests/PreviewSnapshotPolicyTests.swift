import Foundation
import AppKit
@testable import MingaUI
import Testing

@Suite("PreviewSnapshotPolicy")
struct PreviewSnapshotPolicyTests {
    @Test("size table matches the snapshot fixtures")
    func sizeTable() {
        #expect(PreviewSnapshotPolicy.size(named: "EditorChromeView") == CGSize(width: 1200, height: 704))
        #expect(PreviewSnapshotPolicy.size(named: "AgentChromeView") == CGSize(width: 1200, height: 704))
        #expect(PreviewSnapshotPolicy.size(named: "AgentWorkspaceChromeView") == CGSize(width: 1200, height: 704))
        #expect(PreviewSnapshotPolicy.size(named: "FileTreeView") == CGSize(width: 280, height: 600))
        #expect(PreviewSnapshotPolicy.size(named: "GitStatusView") == CGSize(width: 280, height: 600))
        #expect(PreviewSnapshotPolicy.expectedPixelSize(named: "StatusBarView", scale: 2.0) == CGSize(width: 1600, height: 56))
    }

    @Test("every Metal-backed production fixture requires rendered window capture")
    func renderedCapturePolicy() {
        #expect(PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("EditorChromeView"))
        #expect(PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("AgentChromeView"))
        #expect(PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("AgentWorkspaceChromeView"))
        #expect(PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("DiagnosticsEditorView"))
        #expect(PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("InsertModeEditorView"))
        #expect(PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("HoverEditorView"))
        #expect(PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("SignatureHelpEditorView"))
        #expect(!PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("FileTreeView"))
        #expect(!PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("FileTreeEmpty"))
        #expect(!PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("GitStatusView"))
        #expect(!PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("GitStatusClean"))
        #expect(!PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("GitStatusConflict"))
        #expect(!PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("GitStatusDense"))
        #expect(!PreviewSnapshotPolicy.shouldUseRenderedWindowCapture("StatusBarView"))
        #expect(PreviewSnapshotPolicy.requiresRenderedWindowCapture("EditorChromeView"))
        #expect(PreviewSnapshotPolicy.requiresRenderedWindowCapture("AgentChromeView"))
        #expect(!PreviewSnapshotPolicy.requiresRenderedWindowCapture("FileTreeView"))
        #expect(!PreviewSnapshotPolicy.requiresRenderedWindowCapture("GitStatusView"))
        for name in ["AgentChatView", "AgentChatStreaming", "AgentChatApproval", "AgentChatError", "AgentChatCompletion", "AgentChatSummary"] {
            #expect(PreviewSnapshotPolicy.shouldUseRenderedWindowCapture(name))
            #expect(PreviewSnapshotPolicy.requiresRenderedWindowCapture(name))
        }
    }

    @Test("eager layout only turns on for isolated component snapshots")
    func eagerLayoutPolicy() {
        let enabledEnv = ["PREVIEW_EAGER_LAYOUT": "1"]
        #expect(PreviewSnapshotPolicy.shouldUseEagerLayout(for: "FileTreeView", environment: enabledEnv))
        #expect(PreviewSnapshotPolicy.shouldUseEagerLayout(for: "FileTreeRename", environment: enabledEnv))
        #expect(PreviewSnapshotPolicy.shouldUseEagerLayout(for: "GitStatusView", environment: enabledEnv))
        #expect(PreviewSnapshotPolicy.shouldUseEagerLayout(for: "GitStatusClean", environment: enabledEnv))
        #expect(!PreviewSnapshotPolicy.shouldUseEagerLayout(for: "EditorChromeView", environment: enabledEnv))
        #expect(!PreviewSnapshotPolicy.shouldUseEagerLayout(for: "AgentChromeView", environment: enabledEnv))
        #expect(!PreviewSnapshotPolicy.shouldUseEagerLayout(for: "FileTreeView", environment: [:]))
    }

    @Test("agent widths reject unbounded and malformed requests")
    func boundedAgentWidths() throws {
        #expect(try PreviewSnapshotPolicy.agentWidth(nil) == 1200)
        #expect(try PreviewSnapshotPolicy.agentWidth("420") == 420)
        #expect(try PreviewSnapshotPolicy.agentWidth("600") == 600)
        #expect(try PreviewSnapshotPolicy.agentWidth("800") == 800)
        #expect(try PreviewSnapshotPolicy.agentWidth("900") == 900)
        #expect(try PreviewSnapshotPolicy.agentWidth("1200") == 1200)
        for value in ["0", "-1", "419", "601", "801", "100000", "NaN", ""] {
            #expect(throws: PreviewSnapshotPolicy.CaptureError.self) {
                try PreviewSnapshotPolicy.agentWidth(value)
            }
        }
    }

    @Test("partial and oversized rendered frames cannot become successful crops")
    func rejectsIncorrectRenderedDimensions() throws {
        let expected = CGSize(width: 1600, height: 1408)
        try PreviewSnapshotPolicy.validateRenderedSize(actual: expected, expected: expected)
        for actual in [CGSize(width: 1599, height: 1408), CGSize(width: 1600, height: 1436), .zero] {
            #expect(throws: PreviewSnapshotPolicy.CaptureError.self) {
                try PreviewSnapshotPolicy.validateRenderedSize(actual: actual, expected: expected)
            }
        }
    }

    @Test("a presentation that needs a later draw is requested until it is published")
    @MainActor
    func presentationWaitRequestsFramesUntilPresented() async {
        var requestedFrames = 0
        let presented = await PreviewSnapshotPolicy.waitForPresentation(
            timeout: .seconds(5),
            pollInterval: .milliseconds(1),
            requestFrame: { requestedFrames += 1 },
            isPresented: { requestedFrames == 3 }
        )
        #expect(presented)
        #expect(requestedFrames == 3)
    }

    @Test("an already presented fixture is not asked to draw again")
    @MainActor
    func presentationWaitLeavesPresentedFixtureAlone() async {
        var requestedFrames = 0
        let presented = await PreviewSnapshotPolicy.waitForPresentation(
            timeout: .seconds(5),
            requestFrame: { requestedFrames += 1 },
            isPresented: { true }
        )
        #expect(presented)
        #expect(requestedFrames == 0)
    }

    @Test("a fixture that never presents fails at the timeout")
    @MainActor
    func presentationWaitFailsAtTimeout() async {
        var requestedFrames = 0
        let presented = await PreviewSnapshotPolicy.waitForPresentation(
            timeout: .milliseconds(20),
            pollInterval: .milliseconds(1),
            requestFrame: { requestedFrames += 1 },
            isPresented: { false }
        )
        #expect(!presented)
        #expect(requestedFrames > 0)
    }
}
