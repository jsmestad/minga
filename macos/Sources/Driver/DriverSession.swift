#if DEBUG
import AppKit
import MingaProtocol
import MingaUI

/// Performs `minga-drive` script actions on this instance's own editor window (#4656).
///
/// Input reaches the window through `NSWindow.sendEvent`, so the window's responders, hit tests and scroll handling run as they do for real input, while the shared pointer and keyboard focus stay with the user. Clicks are the one exception: AppKit drops a first click into a window of an inactive app, so a click goes to the view the window hit tests, through that view's own mouse handlers.
@MainActor
final class DriverSession {
    enum Failure: Error, CustomStringConvertible {
        case noWindow
        case noEditorPane
        case eventUnavailable(String)
        case timeout(String)
        case capture(String)

        var description: String {
            switch self {
            case .noWindow: "the editor window is not open"
            case .noEditorPane: "no editor pane is on screen to aim at"
            case .eventUnavailable(let kind): "AppKit could not build the \(kind) event"
            case .timeout(let detail): detail
            case .capture(let detail): detail
            }
        }
    }

    private let editor: EditorNSView
    private let quit: @MainActor () -> Void
    private let clock = ContinuousClock()

    init(editor: EditorNSView, quit: @escaping @MainActor () -> Void) {
        self.editor = editor
        self.quit = quit
    }

    private var dispatcher: CommandDispatcher { editor.dispatcher }

    /// Performs one action and returns the reply's fields.
    func perform(_ command: DriverCommand) async throws -> [String: Any] {
        switch command {
        case .key(let keys):
            let window = try requireWindow()
            for key in keys {
                for event in DriverEvents.keyEvents(key, windowNumber: window.windowNumber, timestamp: uptime) {
                    window.sendEvent(event)
                }
            }
            return ["keys": keys.count]
        case .text(let text):
            let window = try requireWindow()
            for character in text {
                let key = DriverKey(base: .character(character), modifiers: [])
                for event in DriverEvents.keyEvents(key, windowNumber: window.windowNumber, timestamp: uptime) {
                    window.sendEvent(event)
                }
            }
            return ["characters": text.count]
        case .wheel(let wheel):
            try sendWheel(wheel)
            return [:]
        case .scroll(let gesture):
            let wheels = DriverEvents.gesture(gesture, rowHeight: editor.scrollRowHeightForDriver)
            for (index, wheel) in wheels.enumerated() {
                if index > 0, gesture.intervalMilliseconds > 0 {
                    try await Task.sleep(for: .milliseconds(gesture.intervalMilliseconds))
                }
                try sendWheel(wheel)
            }
            return ["events": wheels.count]
        case .click(let click):
            try sendClick(click)
            return [:]
        case .resize(let width, let height):
            let window = try requireWindow()
            window.setContentSize(NSSize(width: width, height: height))
            window.contentView?.layoutSubtreeIfNeeded()
            let content = window.contentView?.bounds.size ?? .zero
            return ["width": content.width, "height": content.height]
        case .waitFrame(let timeout, let quiet):
            return try await waitFrame(timeout: .milliseconds(timeout), quiet: .milliseconds(quiet))
        case .capture(let path):
            return try await DriverCapture.write(editor: editor, window: try requireWindow(), to: path)
        case .quit:
            // Reply first; the app quits on a later turn of the main queue.
            DispatchQueue.main.async { [quit] in quit() }
            return [:]
        }
    }

    // MARK: - Input

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func requireWindow() throws -> NSWindow {
        guard let window = editor.window else { throw Failure.noWindow }
        return window
    }

    private func sendWheel(_ wheel: DriverWheel) throws {
        let window = try requireWindow()
        let location = try windowLocation(wheel.at, in: window)
        guard let event = DriverEvents.wheelEvent(wheel, location: location, windowNumber: window.windowNumber, timestamp: uptime) else {
            throw Failure.eventUnavailable("scroll-wheel")
        }
        window.sendEvent(event)
    }

    private func sendClick(_ click: DriverClick) throws {
        let window = try requireWindow()
        let location = try windowLocation(click.at, in: window)
        guard let content = window.contentView,
              let target = content.hitTest(content.convert(location, from: nil)) else { throw Failure.noEditorPane }
        for number in 1...click.count {
            guard let events = DriverEvents.clickEvents(click, clickNumber: number, location: location,
                                                        windowNumber: window.windowNumber, timestamp: uptime) else {
                throw Failure.eventUnavailable("click")
            }
            switch click.button {
            case .left:
                target.mouseDown(with: events.down)
                target.mouseUp(with: events.up)
            case .right:
                target.rightMouseDown(with: events.down)
                target.rightMouseUp(with: events.up)
            case .middle:
                target.otherMouseDown(with: events.down)
                target.otherMouseUp(with: events.up)
            }
        }
    }

    /// A pointer location in window coordinates (bottom-left origin). With no point, the middle of the active pane.
    private func windowLocation(_ point: DriverPoint?, in window: NSWindow) throws -> NSPoint {
        switch point {
        case .window(let x, let y):
            return NSPoint(x: x, y: window.frame.height - y)
        case .cell(let row, let col):
            let rect = try activeTextRect()
            let local = NSPoint(
                x: rect.minX + (CGFloat(col) + 0.5) * editor.cellWidth,
                y: rect.minY + (CGFloat(row) + 0.5) * editor.scrollRowHeightForDriver
            )
            return editor.convert(local, to: nil)
        case nil:
            let rect = try activeTextRect()
            return editor.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        }
    }

    /// The active pane's text area in the editor view's points (flipped: y grows downward).
    private func activeTextRect() throws -> CGRect {
        guard let surface = (dispatcher.visibleEditorPresentation?.snapshot ?? dispatcher.committedEditorSnapshot)?.activeSurface else {
            throw Failure.noEditorPane
        }
        let text = surface.paneGeometry.textRect
        let rowHeight = editor.scrollRowHeightForDriver
        return CGRect(
            x: CGFloat(text.col) * editor.cellWidth, y: CGFloat(text.row) * rowHeight,
            width: CGFloat(text.width) * editor.cellWidth, height: CGFloat(text.height) * rowHeight
        )
    }

    // MARK: - waitFrame

    /// Waits until the BEAM has handled all of this instance's input and the last frame it committed is on screen.
    ///
    /// The BEAM is drained when a committed frame echoes the `input_barrier` sent here, which the BEAM handles after every earlier event, and then no further frame (an echo, a deferred highlight) commits for `quiet`. The frame is on screen when Metal has presented the last committed frame and no local animation (a trackpad settle, an edge spring-back, a fold in motion) still moves the rows it draws.
    private func waitFrame(timeout: Duration, quiet: Duration) async throws -> [String: Any] {
        let start = clock.now
        let deadline = start.advanced(by: timeout)
        // At launch the editor core may not have connected yet; the barrier goes out as soon as it can.
        var barrier = editor.sendInputBarrierForDriver()
        var drainedAt: ContinuousClock.Instant?
        var observedSeq = dispatcher.lastCommittedFrameSeq
        var lastChange = clock.now
        var settledPolls = 0
        while true {
            let now = clock.now
            let seq = dispatcher.lastCommittedFrameSeq
            if seq != observedSeq {
                observedSeq = seq
                lastChange = now
            }
            if barrier == nil { barrier = editor.sendInputBarrierForDriver() }
            if drainedAt == nil, let barrier, Self.echoes(dispatcher.lastCommittedInputSeq, barrier: barrier) {
                drainedAt = now
            }
            let visible = dispatcher.visibleEditorPresentation
            let presented = visible != nil && visible?.snapshot.frameSeq == seq
            let settled = presented && !editor.presentationIsAnimatingForDriver
                && (visible?.localTransform?.offset ?? .zero) == editor.interactionSnapshot.scrollOffset
            settledPolls = settled ? settledPolls + 1 : 0
            if let drainedAt, now - max(drainedAt, lastChange) >= quiet, settledPolls >= 2 {
                return [
                    "frameSeq": Int(seq),
                    "inputSeq": Int(barrier ?? 0),
                    "waitedMs": Int((now - start) / .milliseconds(1)),
                ]
            }
            if now >= deadline {
                let shown = visible.map { String($0.snapshot.frameSeq) } ?? "none"
                let state = if let barrier, drainedAt == nil {
                    "the BEAM has not echoed input barrier \(barrier) (last echo \(dispatcher.lastCommittedInputSeq))"
                } else if barrier == nil {
                    "the editor core never connected"
                } else {
                    "committed frame \(seq), presented frame \(shown), animating \(editor.presentationIsAnimatingForDriver)"
                }
                throw Failure.timeout("waitFrame timed out: \(state)")
            }
            if !settled { editor.renderFrame() }
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    /// Whether a committed frame's input sequence is the barrier's or a later one, across the u32 wrap.
    nonisolated static func echoes(_ committed: UInt32, barrier: UInt32) -> Bool {
        committed != 0 && Int32(bitPattern: committed &- barrier) >= 0
    }
}
#endif
