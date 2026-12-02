import MingaUI
import AppKit
import Foundation

/// Shared policy for preview screenshots and snapshot-fixture layout.
enum PreviewSnapshotPolicy {
    private static let fullShellViews: Set<String> = ["EditorChromeView", "AgentChromeView", "AgentWorkspaceChromeView", "WorkspaceChromeView", "WorkspaceEmptyChromeView", "WorkspaceLongNameChromeView", "DiagnosticsEditorView", "InsertModeEditorView", "HoverEditorView", "SignatureHelpEditorView"]
    private static let renderedWindowViews = fullShellViews.union([
        "AgentChatView", "AgentChatStreaming", "AgentChatApproval",
        "AgentChatError", "AgentChatCompletion", "AgentChatSummary"
    ])
    private static let eagerLayoutViews: Set<String> = ["GitStatusView", "FileTreeView", "FileTreeEmpty", "FileTreeError", "FileTreeDeep", "GitStatusClean", "GitStatusConflict", "GitStatusDense", "FileTreeRename", "MessagesContentView"]

    enum CaptureError: Error {
        case unsupportedAgentWidth
        case unexpectedImageSize(actual: CGSize, expected: CGSize)
    }

    /// Only the reviewed workspace widths are supported, not an open matrix: 420 is the narrow window geometry (#3926), and 600 and 900 bracket the sidebar's narrow presentation (#3933).
    static func agentWidth(_ value: String?) throws -> CGFloat {
        switch value {
        case nil, "1200": return 1200
        case "900": return 900
        case "800": return 800
        case "600": return 600
        case "420": return 420
        default: throw CaptureError.unsupportedAgentWidth
        }
    }

    /// Never turn a partial or shadow-padded frame into apparent success by cropping.
    static func validateRenderedSize(actual: CGSize, expected: CGSize) throws {
        guard actual == expected else {
            throw CaptureError.unexpectedImageSize(actual: actual, expected: expected)
        }
    }

    static func size(named name: String) -> CGSize {
        switch name {
        case "AgentChromeView", "AgentWorkspaceChromeView":
            CGSize(width: (try? agentWidth(ProcessInfo.processInfo.environment["PREVIEW_AGENT_WIDTH"])) ?? 1200, height: 704)
        case "EditorChromeView", "InsertModeEditorView", "HoverEditorView", "SignatureHelpEditorView": CGSize(width: 1200, height: 704)
        case "WorkspaceChromeView", "WorkspaceEmptyChromeView": CGSize(width: 1280, height: 800)
        case "WorkspaceLongNameChromeView": CGSize(width: 800, height: 600)
        case "GitStatusView", "FileTreeView",
             "FileTreeEmpty", "FileTreeError", "FileTreeDeep",
             "GitStatusClean", "GitStatusConflict", "GitStatusDense": CGSize(width: 280, height: 600)
        case "CompletionOverlay": CGSize(width: 400, height: 300)
        case "StatusBarView": CGSize(width: 800, height: 28)
        case "TabBarView": CGSize(width: 800, height: 36)
        case "EmptyStateView", "EmptyStateFirstRun": CGSize(width: 900, height: 640)
        case "NotificationCenterView", "NotificationStack": CGSize(width: 800, height: 600)
        case "BottomPanelView", "BottomPanelEmpty": CGSize(width: 800, height: 250)
        case "MessagesContentView": CGSize(width: 800, height: 360)
        case "SettingsView": CGSize(width: 600, height: 480)
        case "ObservatoryView": CGSize(width: 320, height: 640)
        case "AgentChatView", "AgentChatStreaming", "AgentChatApproval", "AgentChatError", "AgentChatCompletion", "AgentChatSummary": CGSize(width: 760, height: 600)
        case "PickerOverlay": CGSize(width: 600, height: 400)
        case "PickerModelRows": CGSize(width: 680, height: 900)
        case "PickerMixedScroll": CGSize(width: 680, height: 600)
        case "MinibufferView": CGSize(width: 600, height: 140)
        case "WhichKeyOverlay", "WhichKeyPaged": CGSize(width: 520, height: 300)
        case "LatencyHUDOverlay", "LatencyHUDEmpty": CGSize(width: 520, height: 120)
        case "SearchToolbar": CGSize(width: 800, height: 40)
        case "HoverPopupOverlay": CGSize(width: 500, height: 300)
        case "SignatureHelpOverlay": CGSize(width: 500, height: 200)
        case "DiagnosticsEditorView": CGSize(width: 1200, height: 704)
        case "TabBarOverflow": CGSize(width: 1200, height: 36)
        case "BottomPanelDiagnostics": CGSize(width: 800, height: 250)
        case "NotificationOverflow": CGSize(width: 800, height: 600)
        case "FileTreeRename": CGSize(width: 280, height: 600)
        // BEGIN chrome migration preview sizes
        case "AgentContextBar": CGSize(width: 1200, height: 64)
        case "WorkspaceIconPicker": CGSize(width: 240, height: 360)
        case "WorkspaceHeaderView": CGSize(width: 1100, height: 64)
        case "WorkspaceIndicatorView": CGSize(width: 500, height: 64)
        case "ExtensionOverlayView": CGSize(width: 520, height: 240)
        case "ExtensionPanelView": CGSize(width: 600, height: 560)
        case "FloatPopupOverlay": CGSize(width: 600, height: 360)
        case "ProtocolErrorOverlay": CGSize(width: 640, height: 400)
        case "ResyncOverlay": CGSize(width: 640, height: 160)
        case "EditTimelineFiles", "EditTimelineTrack": CGSize(width: 900, height: 80)
        case "EditorSettingsView", "KeybindingsSettingsView": CGSize(width: 600, height: 480)
        // END chrome migration preview sizes
        default: CGSize(width: 400, height: 200)
        }
    }

    static func expectedPixelSize(named name: String, scale: CGFloat) -> CGSize {
        let size = size(named: name)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    static func shouldUseRenderedWindowCapture(_ viewName: String) -> Bool {
        renderedWindowViews.contains(viewName)
    }

    static func requiresRenderedWindowCapture(_ viewName: String) -> Bool {
        renderedWindowViews.contains(viewName)
    }

    static func shouldUseEagerLayout(for viewName: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard environment["PREVIEW_EAGER_LAYOUT"] == "1" else { return false }
        return eagerLayoutViews.contains(viewName)
    }

    /// Waits until a static fixture's frame is presented, asking for another draw before each poll.
    ///
    /// A fixture commits one frame and nothing follows it. Core Animation does not always report a lone drawable as presented when its window has only just become visible, and the editor publishes a presentation only from that report. The running app is repaired by its next frame, so the fixture has to supply one. Returns false when the timeout passes or the task is cancelled.
    @MainActor
    static func waitForPresentation(
        timeout: Duration,
        pollInterval: Duration = .milliseconds(16),
        requestFrame: @MainActor () -> Void,
        isPresented: @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !Task.isCancelled {
            if isPresented() { return true }
            guard clock.now < deadline else { return false }
            requestFrame()
            do {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: pollInterval)))
            } catch {
                return false
            }
        }
        return false
    }
}
