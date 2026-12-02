#if DEBUG
import AppKit
import MingaProtocol
import ObjectiveC
import MingaUI

/// Performs `minga-drive` script actions on this instance's own editor window (#4656).
///
/// Input reaches the window through `NSWindow.sendEvent`, so the window's responders, hit tests and scroll handling run as they do for real input, while the shared pointer and keyboard focus stay with the user. AppKit drops a first click into a window of an inactive app, so the view a click lands on accepts the first mouse. Hover is the one exception: AppKit tracks the real pointer only, so the session delivers tracking-area events itself (`sendHover`).
@MainActor
final class DriverSession {
    enum Failure: Error, CustomStringConvertible {
        case noWindow
        case noEditorPane
        case eventUnavailable(String)
        case timeout(String)
        case capture(String)
        case target(DriverTargetError)

        var description: String {
            switch self {
            case .noWindow: "the editor window is not open"
            case .noEditorPane: "no editor pane is on screen to aim at"
            case .eventUnavailable(let kind): "AppKit could not build the \(kind) event"
            case .timeout(let detail): detail
            case .capture(let detail): detail
            case .target(let error): error.description
            }
        }
    }

    private let editor: EditorNSView
    private let quit: @MainActor () -> Void
    private let clock = ContinuousClock()
    /// Tracking areas the last `hover` entered, so the next one can send their owners `mouseExited`.
    private var hoveredAreas: [NSTrackingArea] = []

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
        case .wheel(var wheel):
            let window = try requireWindow()
            let aim = try aim(wheel.at, in: window)
            wheel.at = aim.point
            try sendWheel(wheel)
            return aim.reply
        case .scroll(var gesture):
            // A named target resolves once, before the first event, so a gesture never starts at one place and ends at another.
            let aim = try aim(gesture.at, in: try requireWindow())
            gesture.at = aim.point
            let wheels = DriverEvents.gesture(gesture, rowHeight: editor.scrollRowHeightForDriver)
            for (index, wheel) in wheels.enumerated() {
                if index > 0, gesture.intervalMilliseconds > 0 {
                    try await Task.sleep(for: .milliseconds(gesture.intervalMilliseconds))
                }
                try sendWheel(wheel)
            }
            return aim.reply.merging(["events": wheels.count]) { $1 }
        case .click(var click):
            let aim = try aim(click.at, in: try requireWindow())
            if let point = aim.point { click.at = point }
            try sendClick(click)
            return aim.reply
        case .hover(let at):
            let window = try requireWindow()
            let aim = try aim(at, in: window)
            try sendHover(at: windowLocation(aim.point, in: window), in: window)
            return aim.reply
        case .targets(let all):
            let window = try requireWindow()
            let scan = DriverTargets.scan(window)
            var reply: [String: Any]
            if all {
                reply = ["targets": scan.targets.map { target in
                    var entry = target.json
                    if let problem = DriverTargets.problem(target, scan: scan, in: window) { entry["unreachable"] = problem }
                    return entry
                }]
            } else {
                reply = ["targets": DriverTargets.listed(scan, in: window).map(\.json)]
            }
            if let problem = scan.tree.swiftUIProblem { reply["warning"] = problem }
            return reply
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
            // Reply first; the app quits on a later run loop turn. Not from a main queue block: a quit that waits in
            // terminateLater for Minga's quit prompt would then block the main queue, and later actions could not answer it.
            MainRunLoopAction { [quit] in quit() }.enqueue()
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

    /// Moves the pointer to `location` (window points, bottom-left origin) as AppKit would: every tracking area the pointer leaves gets `mouseExited`, every one it enters `mouseEntered`, and the areas under it that follow motion `mouseMoved`.
    ///
    /// AppKit tracks a real pointer for the key window only, and a driven window is never key, so the session tracks the areas itself.
    private func sendHover(at location: NSPoint, in window: NSWindow) throws {
        guard let content = window.contentView else { throw Failure.noWindow }
        var areas: [NSTrackingArea] = []
        var views: [NSView] = [content]
        while let view = views.popLast() {
            guard !view.isHidden else { continue }
            let local = view.convert(location, from: nil)
            for area in view.trackingAreas where (area.options.contains(.inVisibleRect) ? view.visibleRect : area.rect).contains(local) {
                areas.append(area)
            }
            views.append(contentsOf: view.subviews)
        }
        let timestamp = uptime
        func enterExit(_ type: NSEvent.EventType, _ area: NSTrackingArea) -> NSEvent? {
            NSEvent.enterExitEvent(with: type, location: location, modifierFlags: [], timestamp: timestamp,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0,
                                   userData: nil)
        }
        for area in hoveredAreas where !areas.contains(area) && area.options.contains(.mouseEnteredAndExited) {
            if let event = enterExit(.mouseExited, area) { (area.owner as? NSResponder)?.mouseExited(with: event) }
        }
        for area in areas where !hoveredAreas.contains(area) && area.options.contains(.mouseEnteredAndExited) {
            if let event = enterExit(.mouseEntered, area) { (area.owner as? NSResponder)?.mouseEntered(with: event) }
        }
        hoveredAreas = areas
        guard let moved = NSEvent.mouseEvent(
            with: .mouseMoved, location: location, modifierFlags: [], timestamp: timestamp,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ) else { throw Failure.eventUnavailable("mouse-moved") }
        var owners: [ObjectIdentifier] = []
        for area in areas where area.options.contains(.mouseMoved) {
            guard let owner = area.owner as? NSResponder, !owners.contains(ObjectIdentifier(owner)) else { continue }
            owners.append(ObjectIdentifier(owner))
            owner.mouseMoved(with: moved)
        }
    }

    /// Sends a click through `NSWindow.sendEvent`, so the window hit-tests it and SwiftUI's buttons and tap gestures see it as they see a real click.
    ///
    /// AppKit hands a click in an inactive window to the view only when the view accepts the first mouse, and most views (SwiftUI's hosting view among them) do not. A driven window stands in for the window the user is working in, so the view the click lands on accepts it (`acceptFirstMouse`).
    private func sendClick(_ click: DriverClick) throws {
        let window = try requireWindow()
        let location = try windowLocation(click.at, in: window)
        guard let content = window.contentView,
              let target = content.hitTest(content.superview?.convert(location, from: nil) ?? location) else {
            throw Failure.noEditorPane
        }
        Self.acceptFirstMouse(target)
        for number in 1...click.count {
            guard let events = DriverEvents.clickEvents(click, clickNumber: number, location: location,
                                                        windowNumber: window.windowNumber, timestamp: uptime) else {
                throw Failure.eventUnavailable("click")
            }
            window.sendEvent(events.down)
            window.sendEvent(events.up)
        }
    }

    private static var firstMouseClasses: Set<ObjectIdentifier> = []

    /// Makes every view of `view`'s class accept the first click into an inactive window, as views do in the active window. Only a driven instance runs this.
    private static func acceptFirstMouse(_ view: NSView) {
        guard let viewClass = object_getClass(view), firstMouseClasses.insert(ObjectIdentifier(viewClass)).inserted else { return }
        // Patch only the app's and SwiftUI's own view classes, never an AppKit base class every view inherits from.
        guard Bundle(for: viewClass) != Bundle(for: NSView.self) else { return }
        let selector = #selector(NSView.acceptsFirstMouse(for:))
        guard let method = class_getInstanceMethod(viewClass, selector) else { return }
        let accepts: @convention(block) (NSView, NSEvent?) -> Bool = { _, _ in true }
        class_replaceMethod(viewClass, selector, imp_implementationWithBlock(accepts), method_getTypeEncoding(method))
    }

    // MARK: - Targets

    /// Resolves a named target to the window point at its centre, after checking that a pointer there lands on it. Other points pass through unchanged.
    private func aim(_ point: DriverPoint?, in window: NSWindow) throws -> (point: DriverPoint?, reply: [String: Any]) {
        guard case .target(let name) = point else { return (point, [:]) }
        do {
            let target = try DriverTargets.aim(name, scan: DriverTargets.scan(window), in: window)
            let center = target.center
            return (.window(x: center.x, y: center.y), ["target": target.json])
        } catch let error as DriverTargetError {
            throw Failure.target(error)
        }
    }

    /// A pointer location in window coordinates (bottom-left origin). With no point, the middle of the active pane.
    private func windowLocation(_ point: DriverPoint?, in window: NSWindow) throws -> NSPoint {
        switch point {
        case .window(let x, let y):
            return NSPoint(x: x, y: window.frame.height - y)
        case .target(let name):
            // `aim` resolves every target before an event is built; reaching here is a session bug, so fail loudly.
            throw Failure.target(.unknown(name: name, near: []))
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
