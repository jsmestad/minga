#if DEBUG
import AppKit
import MingaProtocol
import ObjectiveC
import os
import MingaUI

/// Performs `minga-drive` script actions on this instance's own editor window and the windows over it (#4656, #4742).
///
/// A pointer action goes to the window under its point: an alert or sheet attached to the editor window, a popover's window, or the editor window itself (`DriverWindows`). Keys go to the window that would be key: an open sheet, else a popover that takes the keyboard, else the editor window. Input reaches the window through `NSWindow.sendEvent`, so the window's responders, hit tests and scroll handling run as they do for real input, while the shared pointer and keyboard focus stay with the user. AppKit drops a first click into a window of an inactive app, so the view a click lands on accepts the first mouse. Hover is the one exception: AppKit tracks the real pointer only, so the session delivers tracking-area events itself (`sendHover`).
@MainActor
final class DriverSession {
    enum Failure: Error, CustomStringConvertible {
        case noWindow
        case noEditorPane
        case eventUnavailable(String)
        case timeout(String)
        case capture(String)
        case target(DriverTargetError)
        case pointerBehindModal(DriverWindowKind)

        var description: String {
            switch self {
            case .noWindow: "the editor window is not open"
            case .noEditorPane: "no editor pane is on screen to aim at"
            case .eventUnavailable(let kind): "AppKit could not build the \(kind) event"
            case .timeout(let detail): detail
            case .capture(let detail): detail
            case .target(let error): error.description
            case .pointerBehindModal(let kind): "the open \(kind.rawValue) blocks pointer input to this position"
            }
        }
    }

    private let editor: EditorNSView
    private let quit: @MainActor () -> Void
    private let observedPanelDirectory: (NSSavePanel) -> URL?
    private let clock = ContinuousClock()
    /// Tracking areas the last `hover` entered, so the next one can send their owners `mouseExited`.
    private var hoveredAreas: [NSTrackingArea] = []
    private weak var listedNativePanel: NSSavePanel?
    private weak var listedNativeWindow: NSWindow?
    private weak var nativeNewFolderPanel: NSSavePanel?
    private var nativeNewFolderTitle: String?
    private var listedNativeDirectory: URL?
    private var listedNativeControls: [String: DriverNativePanel.Control] = [:]
    private var targetReferences: [String: ListedTarget] = [:]
    private static let targetReferencePrefix = "target-ref:"

    private final class ListedTarget {
        weak var element: AnyObject?
        let name: String
        let node: DriverNode
        let frameSeq: UInt32

        init(element: AnyObject, name: String, node: DriverNode, frameSeq: UInt32) {
            self.element = element
            self.name = name
            self.node = node
            self.frameSeq = frameSeq
        }
    }

    init(editor: EditorNSView, quit: @escaping @MainActor () -> Void, observedPanelDirectory: @escaping (NSSavePanel) -> URL?) {
        self.editor = editor
        self.quit = quit
        self.observedPanelDirectory = observedPanelDirectory
    }

    private var dispatcher: CommandDispatcher { editor.dispatcher }

    /// Performs one action and returns the reply's fields.
    func perform(_ command: DriverCommand) async throws -> [String: Any] {
        switch command {
        case .key(let keys):
            // A Command key can run a menu item that holds the main thread in a modal loop until it is answered: Quit asks the editor core, then shows the save prompt. So from the first Command key on, the keys go after this reply (`sendInTurns`).
            let split = keys.firstIndex { $0.modifiers.contains(.command) } ?? keys.endIndex
            for key in keys[..<split] { try sendKey(key) }
            let later = Array(keys[split...])
            Self.sendInTurns(later) { [weak self] key in
                do {
                    try self?.sendKey(key)
                } catch {
                    Self.logger.error("driver could not send the deferred key \(String(describing: key), privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
            return later.isEmpty ? ["keys": keys.count] : ["keys": keys.count, "deferred": later.count]
        case .keyChord(let held, let tapped):
            let window = DriverWindows.keyLayer(try layers()).window
            let timestamp = uptime
            let outer = DriverEvents.keyEvents(held, windowNumber: window.windowNumber, timestamp: timestamp)
            let inner = DriverEvents.keyEvents(tapped, windowNumber: window.windowNumber, timestamp: timestamp)
            guard outer.count == 2, inner.count == 2 else { throw Failure.eventUnavailable("held-key") }
            window.sendEvent(outer[0])
            for event in inner { window.sendEvent(event) }
            window.sendEvent(outer[1])
            return ["keys": 2]
        case .text(let text):
            for character in text { try sendKey(DriverKey(base: .character(character), modifiers: [])) }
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
        case .hover(let at, let modifiers):
            let aim = try aim(at, in: try requireWindow())
            let (window, location, _) = try route(aim.point)
            try sendHover(at: location, in: window, modifiers: modifiers)
            return aim.reply
        case .drag(let drag):
            return try await sendDrag(drag)
        case .activate(let target):
            let control = try listedControl(target)
            let panel = listedNativePanel
            let top = listedNativeWindow
            if control.requiresReference { listedNativeControls.removeAll() }
            if control.navigatesPanel {
                // A failed action may have moved the native panel. Require a fresh listing either way.
                listedNativeControls.removeAll()
                guard let panel, let directory = listedNativeDirectory,
                      observedPanelDirectory(panel)?.standardizedFileURL == directory.standardizedFileURL else {
                    throw DriverNativePanel.Failure.missing(target)
                }
            }
            let activation = try await Task.detached { try await DriverNativePanel.activate(control) }.value
            switch activation {
            case .pressed:
                break
            case .changedContents:
                listedNativeControls.removeAll()
            case .openedFolder(let directory):
                listedNativeControls.removeAll()
                try await confirmNativeDirectory(directory, window: try requireWindow())
            case .openedNewFolder:
                guard let panel else { throw DriverNativePanel.Failure.missing(target) }
                listedNativeControls.removeAll()
                nativeNewFolderPanel = panel
                nativeNewFolderTitle = control.title
                try await confirmNewFolderSheet(over: panel, opened: true)
            case .dismissedNewFolder:
                guard let panel else { throw DriverNativePanel.Failure.missing(target) }
                listedNativeControls.removeAll()
                try await confirmNewFolderSheet(over: panel, opened: false)
                nativeNewFolderPanel = nil
                nativeNewFolderTitle = nil
            case .dismissedSaveConfirmation:
                guard let top else { throw DriverNativePanel.Failure.missing(target) }
                listedNativeControls.removeAll()
                try await confirmSaveConfirmationDismissed(top)
            case .submittedSave:
                guard let panel else { throw DriverNativePanel.Failure.missing(target) }
                listedNativeControls.removeAll()
                try await confirmSaveAdvanced(panel)
            }
            return ["target": target]
        case .selectNativeFiles(let targets):
            let controls = try targets.map(listedControl)
            try await Task.detached { try DriverNativePanel.select(controls) }.value
            if targets.count == 1 { return ["target": targets[0]] }
            return ["targets": targets]
        case .setNativeFilename(let target, let filename):
            let control = try listedControl(target)
            try await Task.detached { try DriverNativePanel.setFilename(control, filename: filename) }.value
            return ["target": target]
        case .targets(let all):
            let window = try requireWindow()
            let scan = DriverTargets.scan(editor, in: window)
            targetReferences.removeAll(keepingCapacity: true)
            var reply: [String: Any]
            if all {
                reply = ["targets": scan.targets.map { target in
                    var entry = target.json
                    if let problem = DriverTargets.problem(target, scan: scan, in: window) {
                        entry["unreachable"] = problem
                    } else if let reference = issueReference(for: target, scan: scan) {
                        entry["targetRef"] = reference
                    }
                    return entry
                }]
            } else {
                reply = ["targets": DriverTargets.listed(scan, in: window).map { target in
                    var entry = target.json
                    if let reference = issueReference(for: target, scan: scan) { entry["targetRef"] = reference }
                    return entry
                }]
            }
            if let problem = scan.tree.swiftUIProblem { reply["warning"] = problem }
            let overlays = DriverCapture.windows(scan.tree.layers, editor: window)
            if !overlays.isEmpty { reply["windows"] = overlays }
            listedNativePanel = nil
            listedNativeControls.removeAll()
            if let (panel, top) = nativePanelSurface(in: window), let screenTop = NSScreen.screens.first?.frame.maxY {
                let editorFrame = axFrame(window.frame, screenTop: screenTop)
                let panelFrame = axFrame(panel.frame, screenTop: screenTop)
                let nestedFrame = top === panel ? nil : axFrame(top.frame, screenTop: screenTop)
                let newFolderTitle = nativeNewFolderTitle
                let isOpen = panel is NSOpenPanel
                let directory = observedPanelDirectory(panel)
                do {
                    let native = try await Task.detached {
                        try DriverNativePanel.controls(editorFrame: editorFrame, panelFrame: panelFrame, isOpen: isOpen,
                                                       directory: directory, nestedFrame: nestedFrame, newFolderTitle: newFolderTitle)
                    }.value
                    if nativePanelSurface(in: window)?.top === top {
                        listedNativePanel = panel
                        listedNativeWindow = top
                        listedNativeDirectory = directory
                        reply["nativeWarning"] = native.fileWarning
                        reply["nativePrompt"] = native.prompt
                        reply["nativeTargets"] = native.controls.map { control in
                            let rect = control.screenFrame
                            let frame = [rect.minX - window.frame.minX, rect.minY + window.frame.maxY - screenTop, rect.width, rect.height]
                            let key = control.requiresReference ? Self.targetReferencePrefix + UUID().uuidString : control.name
                            listedNativeControls[key] = control
                            var entry: [String: Any] = ["name": control.name, "label": control.title, "role": control.role,
                                                        "surface": control.surface, "frame": frame, "action": control.action]
                            if control.requiresReference { entry["targetRef"] = key }
                            return entry
                        }
                    }
                } catch {
                    reply["nativeWarning"] = String(describing: error)
                }
            }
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
        case .captureSummary:
            return DriverCapture.summary(editor: editor, window: try requireWindow())
        case .placement:
            return DriverBackground.report()
        case .quit:
            // Reply first; the app quits on a later run loop turn. Not from a main queue block: a quit that waits in
            // terminateLater for Minga's quit prompt would then block the main queue, and later actions could not answer it.
            MainRunLoopAction { [quit] in quit() }.enqueue()
            return [:]
        }
    }

    private static let logger = Logger(subsystem: "com.minga.editor", category: "driver")

    /// Sends each item on its own later turn of the main run loop, in order.
    ///
    /// Each turn queues the next before it sends its own item, so when an item opens a modal loop (Quit's save prompt), the next item is sent inside that loop, in order, to whatever is key on its turn, rather than held until the loop ends. The turns are run loop blocks rather than main-queue blocks, because the main queue cannot drain inside one of its own blocks, and run in the common modes, which a modal loop also runs. Blocks queued together would not do: the run loop takes every queued block at once, so the ones after a modal item would wait until it closes.
    static func sendInTurns<Item: Sendable>(_ items: [Item], send: @escaping @MainActor (Item) -> Void) {
        guard let first = items.first else { return }
        let rest = Array(items.dropFirst())
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                sendInTurns(rest, send: send)
                send(first)
            }
        }
    }

    // MARK: - Input

    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func requireWindow() throws -> NSWindow {
        guard let window = editor.window else { throw Failure.noWindow }
        return window
    }

    private func layers() throws -> [DriverLayer] {
        DriverWindows.layers(of: try requireWindow())
    }

    /// Resolves the press or motion before sending an event. A native modal blocks the windows beneath it, and an editor cell never means a point in a sheet.
    private func route(_ at: DriverPoint?) throws -> (window: NSWindow, location: NSPoint, point: CGPoint) {
        let editorWindow = try requireWindow()
        let layers = DriverWindows.layers(of: editorWindow)
        let modal = layers.firstIndex(where: \.kind.isModal)
        if let modal {
            guard case .window = at else { throw Failure.pointerBehindModal(layers[modal].kind) }
        }
        let point = try editorPoint(at)
        let window = DriverWindows.layer(at: point, in: layers, editor: editorWindow).window
        if let modal, !layers[...modal].contains(where: { $0.window === window }) {
            throw Failure.pointerBehindModal(layers[modal].kind)
        }
        return (window, DriverWindows.location(point, in: window, editor: editorWindow), point)
    }

    /// Sends one key's down and up to the window that would be key.
    ///
    /// AppKit offers a key with Command held to the key window's views and then to the main menu as a key equivalent before it types it (`NSApplication.sendEvent`), so `<D-q>` reaches Quit and `<D-s>` reaches Save as a real keyboard's would. `NSWindow.sendEvent` alone skips that pass, so the session makes it here.
    private func sendKey(_ key: DriverKey) throws {
        let window = DriverWindows.keyLayer(try layers()).window
        let events = DriverEvents.keyEvents(key, windowNumber: window.windowNumber, timestamp: uptime)
        if key.modifiers.contains(.command) { Self.updateMainMenu() }
        for event in events {
            if event.type == .keyDown, event.modifierFlags.contains(.command),
               window.performKeyEquivalent(with: event) || NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
                continue
            }
            window.sendEvent(event)
        }
    }

    /// Brings the main menu's items up to date, as AppKit does before it opens a menu.
    ///
    /// SwiftUI refreshes the menu bar's items (whether Open… is enabled, say) only while the app is active, and a driven instance never is (#4795), so without this a key equivalent would meet the items as they were at launch, before the editor core connected.
    private static func updateMainMenu() {
        for item in NSApp.mainMenu?.items ?? [] {
            guard let menu = item.submenu else { continue }
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
        }
    }

    private func sendWheel(_ wheel: DriverWheel) throws {
        let (window, location, _) = try route(wheel.at)
        guard let event = DriverEvents.wheelEvent(wheel, location: location, windowNumber: window.windowNumber, timestamp: uptime) else {
            throw Failure.eventUnavailable("scroll-wheel")
        }
        window.sendEvent(event)
    }

    /// Moves the pointer to `location` (window points, bottom-left origin) as AppKit would: every tracking area the pointer leaves gets `mouseExited`, every one it enters `mouseEntered`, and the areas under it that follow motion `mouseMoved`.
    ///
    /// AppKit tracks a real pointer for the key window only, and a driven window is never key, so the session tracks the areas itself.
    private func sendHover(at location: NSPoint, in window: NSWindow, modifiers: DriverModifiers) throws {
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
        let flags = DriverEvents.modifierFlags(modifiers)
        func enterExit(_ type: NSEvent.EventType, _ area: NSTrackingArea) -> NSEvent? {
            NSEvent.enterExitEvent(with: type, location: location, modifierFlags: flags, timestamp: timestamp,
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
            with: .mouseMoved, location: location, modifierFlags: flags, timestamp: timestamp,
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
        let (window, location, _) = try route(click.at)
        let tracks = try prepareHit(at: location, in: window)
        for number in 1...click.count {
            guard let events = DriverEvents.clickEvents(click, clickNumber: number, location: location,
                                                        windowNumber: window.windowNumber, timestamp: uptime) else {
                throw Failure.eventUnavailable("click")
            }
            if tracks {
                NSApp.postEvent(events.up, atStart: false)
                window.sendEvent(events.down)
            } else {
                window.sendEvent(events.down)
                window.sendEvent(events.up)
            }
        }
    }

    /// Makes the view a press at `location` lands on accept the first mouse, and says whether it tracks the press in a loop of its own (`tracksOwnPress`), in which case the events after the press go on the queue before the press is sent.
    private func prepareHit(at location: NSPoint, in window: NSWindow) throws -> Bool {
        guard let content = window.contentView,
              let target = content.hitTest(content.superview?.convert(location, from: nil) ?? location) else {
            throw Failure.noEditorPane
        }
        Self.acceptFirstMouse(target)
        return Self.tracksOwnPress(target)
    }

    /// Whether `view` reads the rest of a press from the event queue inside its `mouseDown`, as an AppKit control does until the button comes up, and as a text view (a sheet's field editor) does while it extends a selection. Sending such a view its release after the press would leave it waiting for one forever, holding the main thread.
    static func tracksOwnPress(_ view: NSView) -> Bool {
        view is NSControl || view is NSText
    }

    /// Presses at the drag's start, sends mouse-dragged events along the line to its end, and releases there, all to the window the press lands in, as AppKit sends a drag to the window it began in.
    private func sendDrag(_ drag: DriverDrag) async throws -> [String: Any] {
        let editorWindow = try requireWindow()
        // Both ends resolve before the first event, so a drag never starts against one frame and ends against another.
        let start = try aim(drag.from, in: editorWindow)
        let (window, _, from) = try route(start.point)
        var reply: [String: Any] = [:]
        if let target = start.reply["target"] { reply["from"] = target }
        let to: CGPoint
        switch drag.end {
        case .to(let point):
            let end = try aim(point, in: editorWindow)
            if let target = end.reply["target"] { reply["to"] = target }
            to = try editorPoint(end.point)
        case .by(let dx, let dy):
            to = CGPoint(x: from.x + dx, y: from.y + dy)
        }
        let locations = DriverEvents.dragPath(from: from, to: to, steps: drag.steps).map {
            DriverWindows.location($0, in: window, editor: editorWindow)
        }
        guard let events = DriverEvents.dragEvents(drag, locations: locations, windowNumber: window.windowNumber,
                                                   timestamp: uptime) else {
            throw Failure.eventUnavailable("drag")
        }
        if try prepareHit(at: locations[0], in: window) {
            for event in events.dropFirst() { NSApp.postEvent(event, atStart: false) }
            window.sendEvent(events[0])
        } else {
            for (index, event) in events.enumerated() {
                if index > 0, drag.intervalMilliseconds > 0 {
                    try await Task.sleep(for: .milliseconds(drag.intervalMilliseconds))
                }
                window.sendEvent(event)
            }
        }
        reply["start"] = [Double(from.x), Double(from.y)]
        reply["end"] = [Double(to.x), Double(to.y)]
        reply["events"] = events.count
        return reply
    }

    private static var firstMouseClasses: Set<ObjectIdentifier> = []

    /// Makes every view of `view`'s class accept the first click into an inactive window, as views do in the active window. Only a driven instance runs this.
    private static func acceptFirstMouse(_ view: NSView) {
        guard let viewClass = object_getClass(view), firstMouseClasses.insert(ObjectIdentifier(viewClass)).inserted else { return }
        // Patch the class the click landed on, never a base class every view or control inherits from. An AppKit control such as an alert's button is patched too, so a click on it is not dropped as a first click into an inactive window.
        guard viewClass != NSView.self, viewClass != NSControl.self else { return }
        let selector = #selector(NSView.acceptsFirstMouse(for:))
        guard let method = class_getInstanceMethod(viewClass, selector) else { return }
        let accepts: @convention(block) (NSView, NSEvent?) -> Bool = { _, _ in true }
        class_replaceMethod(viewClass, selector, imp_implementationWithBlock(accepts), method_getTypeEncoding(method))
    }

    // MARK: - Targets

    private func nativePanel(in window: NSWindow) -> NSSavePanel? {
        DriverWindows.layers(of: window).first?.window as? NSSavePanel
    }

    private func nativePanelSurface(in window: NSWindow) -> (panel: NSSavePanel, top: NSWindow)? {
        let layers = DriverWindows.layers(of: window)
        guard let top = layers.first?.window else { return nil }
        if let panel = top as? NSSavePanel { return (panel, top) }
        guard layers.count > 1, let panel = layers[1].window as? NSSavePanel,
              panel === nativeNewFolderPanel || !(panel is NSOpenPanel) else { return nil }
        return (panel, top)
    }

    private func confirmNewFolderSheet(over panel: NSSavePanel, opened: Bool) async throws {
        let window = try requireWindow()
        let deadline = clock.now + .seconds(2)
        repeat {
            let layers = DriverWindows.layers(of: window)
            if let top = layers.first?.window {
                if opened, layers.count > 1, layers[1].window === panel, let screenTop = NSScreen.screens.first?.frame.maxY {
                    let editorFrame = axFrame(window.frame, screenTop: screenTop)
                    let panelFrame = axFrame(panel.frame, screenTop: screenTop)
                    let nestedFrame = axFrame(top.frame, screenTop: screenTop)
                    let title = nativeNewFolderTitle
                    let scan = try await Task.detached {
                        try DriverNativePanel.controls(editorFrame: editorFrame, panelFrame: panelFrame, isOpen: false,
                                                       directory: nil, nestedFrame: nestedFrame, newFolderTitle: title)
                    }.value
                    if scan.controls.contains(where: { $0.action == "set_filename" }),
                       nativePanelSurface(in: window)?.top === top { return }
                }
                if !opened, top === panel { return }
            }
            try await clock.sleep(for: .milliseconds(30))
        } while clock.now < deadline
        throw Failure.timeout("The native New Folder sheet did not \(opened ? "open" : "close"). Refresh list_targets.")
    }

    private func confirmSaveConfirmationDismissed(_ prompt: NSWindow) async throws {
        let window = try requireWindow()
        let deadline = clock.now + .seconds(2)
        while DriverWindows.layers(of: window).contains(where: { $0.window === prompt }) {
            guard clock.now < deadline else { throw Failure.timeout("The native Save As warning did not close. Refresh list_targets.") }
            try await clock.sleep(for: .milliseconds(30))
        }
    }

    private func confirmSaveAdvanced(_ panel: NSSavePanel) async throws {
        let window = try requireWindow()
        let deadline = clock.now + .seconds(2)
        while nativePanel(in: window) === panel {
            guard clock.now < deadline else { throw Failure.timeout("The native Save As panel did not close or show a warning. Refresh list_targets.") }
            try await clock.sleep(for: .milliseconds(30))
        }
    }

    private func listedControl(_ target: String) throws -> DriverNativePanel.Control {
        let window = try requireWindow()
        guard let panel = listedNativePanel, let top = listedNativeWindow, let surface = nativePanelSurface(in: window),
              surface.panel === panel, surface.top === top,
              let control = listedNativeControls[target] else {
            throw DriverNativePanel.Failure.missing(target)
        }
        return control
    }

    private func confirmNativeDirectory(_ target: URL, window: NSWindow) async throws {
        let expectedPath = target.resolvingSymlinksInPath().path
        let deadline = clock.now + .seconds(2)
        while let panel = listedNativePanel, nativePanel(in: window) === panel {
            if observedPanelDirectory(panel)?.resolvingSymlinksInPath().path == expectedPath { return }
            guard clock.now < deadline else { break }
            try await clock.sleep(for: .milliseconds(30))
        }
        throw Failure.timeout("The native panel did not confirm opening \(target.lastPathComponent). Refresh list_targets before continuing.")
    }

    private func axFrame(_ frame: CGRect, screenTop: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: screenTop - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Only a numbered, individually identifiable target needs a reference. Retain no accessibility control beyond its normal lifetime.
    private func issueReference(for target: DriverTarget, scan: DriverTargets.Scan) -> String? {
        guard target.isAmbiguous, let index = target.node else { return nil }
        let reference = Self.targetReferencePrefix + UUID().uuidString
        targetReferences[reference] = ListedTarget(element: scan.tree.objects[index], name: target.name,
                                                   node: scan.tree.nodes[index], frameSeq: dispatcher.lastCommittedFrameSeq)
        return reference
    }

    /// Resolves a named target to the window point at its centre, after checking that a pointer there lands on it. Other points pass through unchanged.
    private func aim(_ point: DriverPoint?, in window: NSWindow) throws -> (point: DriverPoint?, reply: [String: Any]) {
        guard case .target(let name) = point else { return (point, [:]) }
        do {
            let scan = DriverTargets.scan(editor, in: window)
            let target: DriverTarget
            if name.hasPrefix(Self.targetReferencePrefix) {
                guard let listed = targetReferences[name], let element = listed.element,
                      listed.frameSeq == dispatcher.lastCommittedFrameSeq,
                      let current = scan.targets.first(where: { candidate in
                          guard candidate.name == listed.name, let index = candidate.node else { return false }
                          return scan.tree.objects[index] === element && scan.tree.nodes[index] == listed.node
                      }) else {
                    throw DriverTargetError.staleReference
                }
                try DriverTargets.checkReachable(current, scan: scan, in: window)
                target = current
            } else {
                target = try DriverTargets.aim(name, scan: scan, in: window)
            }
            let center = target.center
            return (.window(x: center.x, y: center.y), ["target": target.json])
        } catch let error as DriverTargetError {
            throw Failure.target(error)
        }
    }

    /// A pointer location in the editor window's points with a top-left origin, the space every position and target frame uses. With no point, the middle of the active pane.
    private func editorPoint(_ point: DriverPoint?) throws -> CGPoint {
        let window = try requireWindow()
        let base: NSPoint
        switch point {
        case .window(let x, let y):
            return CGPoint(x: x, y: y)
        case .target(let name):
            // `aim` resolves every target before an event is built; reaching here is a session bug, so fail loudly.
            throw Failure.target(.unknown(name: name, near: []))
        case .cell(let row, let col):
            let rect = try activeTextRect()
            let local = NSPoint(
                x: rect.minX + (CGFloat(col) + 0.5) * editor.cellWidth,
                y: rect.minY + (CGFloat(row) + 0.5) * editor.scrollRowHeightForDriver
            )
            base = editor.convert(local, to: nil)
        case nil:
            let rect = try activeTextRect()
            base = editor.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        }
        return CGPoint(x: base.x, y: window.frame.height - base.y)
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
