/// The macOS half of the storyboard renderer (#4036).
///
/// The storyboard factory records every packet the BEAM sends while it drives a scenario (test/support/storyboard/render.ex).
/// This mode replays each transcript through the production decoder and CommandDispatcher, hosts the production ContentView in a window of the transcript's size, and writes:
///   - `<output>.png`: the window as the compositor draws it, Metal editor included (ScreenCaptureKit);
///   - `<output>.json`: every anatomy part the chrome tagged (`View.anatomyPart`) and the AppKit accessibility tree
///     (the Metal editor's text area), with frames in window points.
/// The JSON is the macOS baseline that design/tools/storyboard/renders.py diffs; the PNG is for the storyboard page and visual review.
///
/// Run it through `scripts/storyboard render-macos`, which builds PreviewHost and passes `PREVIEW_VIEW=Storyboard` and `PREVIEW_STORYBOARD_JOBS`.

import AppKit
import MingaProtocol
import ScreenCaptureKit
import MingaUI
import SwiftUI
import Vision
import os

@MainActor
enum StoryboardCapture {
    /// One capture: a transcript in, a PNG and an export out (`output` has no extension).
    struct Job: Decodable {
        let transcript: String
        let output: String
    }

    private final class TooltipProbeWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
            frameRect
        }
    }

    private struct Transcript: Decodable {
        struct Window: Decodable {
            let width: Int
            let height: Int
        }

        /// The composer fit the transcript was laid out in, when the scenario shows a conversation.
        struct PromptFit: Decodable {
            let cols: Int
            let rows: Int
        }

        let version: Int
        let scenario: String
        let frontend: String
        let theme: String
        let size: String
        let cols: Int
        let rows: Int
        let window: Window?
        let prompt: PromptFit?
        let digest: String?
        let packets: [String]
    }

    enum Failure: Error, CustomStringConvertible {
        case unreadable(String, Error)
        case malformed(String)
        case rejected(String)
        case notPresented(String)
        case gridMismatch(scenario: String, size: String, expected: String, measured: String)
        case promptFitMismatch(scenario: String, size: String, expected: String, measured: String)
        case promptPaneWidthMismatch(scenario: String, size: String, expected: Int, measured: Int?)

        var description: String {
            switch self {
            case .unreadable(let path, let error): "cannot read \(path): \(error)"
            case .malformed(let message): message
            case .rejected(let message): message
            case .notPresented(let message): message
            case let .gridMismatch(scenario, size, expected, measured):
                "\(scenario) at \(size) pt: the transcript was laid out in \(expected), but this window reports \(measured). Update test/storyboard/macos_geometry.json."
            case let .promptFitMismatch(scenario, size, expected, measured):
                "\(scenario) at \(size) pt: the transcript laid the composer out in \(expected), but this window reports \(measured). Update the chrome's `prompt` in test/storyboard/macos_geometry.json."
            case let .promptPaneWidthMismatch(scenario, size, expected, measured):
                "\(scenario) at \(size) pt: the transcript requires a \(expected)-column prompt pane, but Metal presented \(measured.map { "\($0) columns" } ?? "no prompt pane"). Check the BEAM prompt fit relay."
            }
        }
    }

    /// Runs every job in `PREVIEW_STORYBOARD_JOBS` and returns the failures. Each job gets a fresh window and state.
    static func runAll() async -> [String] {
        guard let path = ProcessInfo.processInfo.environment["PREVIEW_STORYBOARD_JOBS"] else {
            return ["PREVIEW_STORYBOARD_JOBS is not set"]
        }
        let jobs: [Job]
        do {
            jobs = try JSONDecoder().decode([Job].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            return ["cannot read the job list \(path): \(error)"]
        }
        var failures: [String] = []
        for job in jobs {
            do {
                try await capture(job)
            } catch {
                failures.append("\(job.transcript): \(error)")
            }
        }
        return failures
    }

    private static func capture(_ job: Job) async throws {
        let transcript: Transcript
        do {
            transcript = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: URL(fileURLWithPath: job.transcript)))
        } catch {
            throw Failure.unreadable(job.transcript, error)
        }
        guard transcript.version == 1, transcript.frontend == "macos", let size = transcript.window else {
            throw Failure.malformed("\(job.transcript) is not a macOS storyboard transcript")
        }

        let env = ProcessInfo.processInfo.environment
        let tooltipProbe = env["MINGA_STORYBOARD_TOOLTIP_PROBE"] == "1"
        if tooltipProbe {
            guard env["CI"] == "true", env["RUNNER_ENVIRONMENT"] == "github-hosted",
                  transcript.scenario == "edit.working" else {
                throw Failure.rejected("tooltip probe requires a GitHub-hosted runner and the real edit.working fixture")
            }
        }
        let probeScreen = tooltipProbe ? NSScreen.screens.first : nil
        if tooltipProbe {
            guard let screen = probeScreen, screen.visibleFrame.width >= 700, screen.visibleFrame.height >= 500 else {
                throw Failure.notPresented("no usable screen for the hosted tooltip test")
            }
        }
        // Native help needs an on-screen anchor, not an entirely on-screen window. Keep the transcript's true geometry.
        let aperture = NSSize(width: size.width, height: size.height)

        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }

        let appState = AppState()
        appState.windowTitle = "Minga"
        let encoder = PreviewFixtures.encoder()
        appState.encoder = encoder
        appState.gui.settingsState.sendAction = FrontendActionComposition.settingsStateHandler(encoder: encoder)

        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let fontManager = FontManager(name: "Menlo", size: 13, scale: scale)
        guard let renderer = CoreTextMetalRenderer() else {
            throw Failure.rejected("the production Metal renderer is unavailable")
        }
        renderer.setupRenderers(fontManager: fontManager)

        let rect = NSRect(origin: .zero, size: aperture)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let window = tooltipProbe
            ? TooltipProbeWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
            : NSWindow(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = !tooltipProbe
        window.acceptsMouseMovedEvents = tooltipProbe

        var editor: EditorNSView?
        let dispatcher = CommandDispatcher(
            cols: UInt16(transcript.cols), rows: UInt16(transcript.rows), guiState: appState.gui,
            applicationEffectSink: { effect in
                apply(effect, appState: appState, window: window, editor: editor, renderer: renderer, fontManager: fontManager, scale: scale)
            }
        )
        dispatcher.fontManager = fontManager
        let view = EditorNSView(
            encoder: encoder, dispatcher: dispatcher, coreTextRenderer: renderer,
            fontManager: fontManager, reduceMotionEnabled: true)
        view.setCursorBlinkEnabled(false)
        view.editorInput = appState.gui.editorInput
        view.statusBarState = appState.gui.statusBarState
        editor = view
        appState.editorNSView = view
        // Tear the SwiftUI tree down and break the effect sink's cycle before releasing the editor.
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
            editor = nil
            appState.editorNSView = nil
        }

        for (index, encoded) in transcript.packets.enumerated() {
            guard let packet = Data(base64Encoded: encoded) else {
                throw Failure.malformed("\(transcript.scenario): packet \(index) is not base64")
            }
            do {
                dispatcher.dispatch(try decodeFrame(from: packet))
            } catch {
                throw Failure.rejected("\(transcript.scenario): packet \(index) failed to decode: \(error)")
            }
        }
        guard dispatcher.committedEditorSnapshot != nil else {
            throw Failure.rejected("\(transcript.scenario): no editor frame was committed")
        }
        appState.startup = nil

        let host = NSHostingView(rootView:
            PreviewRegistry.productionContentView(appState)
                .frame(width: aperture.width, height: aperture.height)
                .environment(\.motionPaused, true)
                .transaction { transaction in
                    transaction.animation = nil
                    transaction.disablesAnimations = true
                })
        window.contentView = host
        window.setContentSize(aperture)
        if let screen = probeScreen {
            window.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 20, y: screen.visibleFrame.minY + 80))
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFrontRegardless()
        }

        let presented = try await waitForPresentation(
            of: dispatcher, view: view, host: host, scenario: transcript.scenario,
            requiresPrompt: transcript.prompt != nil
        )

        let measured = view.reportedGrid
        guard Int(measured.cols) == transcript.cols, Int(measured.rows) == transcript.rows else {
            throw Failure.gridMismatch(
                scenario: transcript.scenario, size: transcript.size,
                expected: "\(transcript.cols)x\(transcript.rows)", measured: "\(measured.cols)x\(measured.rows)")
        }

        // The width must match the aperture exactly. The frontend may have room for more rows
        // than the BEAM's composer uses, but it must have room for every row in the transcript's fit.
        let measuredPrompt = view.reportedPromptFit
        switch (transcript.prompt, measuredPrompt) {
        case (nil, nil):
            break
        case let (expected?, actual?) where expected.cols == Int(actual.cols) && expected.rows <= Int(actual.rows):
            break
        default:
            throw Failure.promptFitMismatch(
                scenario: transcript.scenario, size: transcript.size,
                expected: transcript.prompt.map { "\($0.cols)x\($0.rows)" } ?? "no composer",
                measured: measuredPrompt.map { "\($0.cols)x\($0.rows)" } ?? "no composer")
        }
        if let expected = transcript.prompt {
            let columns = presented.snapshot.surface(for: 65534).map { Int($0.paneGeometry.textRect.width) }
            guard columns == expected.cols else {
                throw Failure.promptPaneWidthMismatch(
                    scenario: transcript.scenario, size: transcript.size, expected: expected.cols, measured: columns)
            }
        }

        if tooltipProbe {
            try await probeTooltip(window: window, host: host, recorder: recorder,
                                   aperture: aperture, output: URL(fileURLWithPath: job.output))
            return
        }

        let png = try await settledPNG(window: window, host: host)
        let export = exportJSON(transcript: transcript, window: window, host: host, parts: recorder.frames,
                                pixels: StoryboardPixels(png: png, scale: window.backingScaleFactor),
                                scale: window.backingScaleFactor, fontManager: fontManager,
                                snapshot: presented.snapshot)
        let base = URL(fileURLWithPath: job.output)
        try FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: base.appendingPathExtension("png"), options: .atomic)
        try export.write(to: base.appendingPathExtension("json"), options: .atomic)
        print(job.output + ".png")
    }

    private static func probeTooltip(window: NSWindow, host: NSView, recorder: AnatomyPartRecorder,
                                     aperture: NSSize, output: URL) async throws {
        guard let activationPath = ProcessInfo.processInfo.environment["MINGA_TOOLTIP_ACTIVATION_RECEIPT"] else {
            throw Failure.rejected("the hosted tooltip probe has no activation receipt path")
        }
        try Data(String(ProcessInfo.processInfo.processIdentifier).utf8)
            .write(to: URL(fileURLWithPath: activationPath), options: .atomic)
        let clock = ContinuousClock()
        let activationDeadline = clock.now.advanced(by: .seconds(8))
        while !(NSApp.isActive && window.isKeyWindow) && clock.now < activationDeadline {
            try await clock.sleep(for: .milliseconds(25))
        }
        let mayPost = CGPreflightPostEventAccess()
        print("TOOLTIP_PROBE post_event_access=\(mayPost) app_active=\(NSApp.isActive) key_window=\(window.isKeyWindow) window=\(window.frame) screen=\(String(describing: window.screen?.frame))")
        guard mayPost else { throw Failure.rejected("the hosted PreviewHost launch cannot post a session event") }
        guard NSApp.isActive && window.isKeyWindow else {
            throw Failure.notPresented("LaunchServices did not foreground the original PreviewHost process")
        }
        // The normal edit.working capture at this aperture is 1280×828 pt, including the title bar.
        // The paired artifact from CI 46149710266 records 1280×828 pixels at backing scale 1.
        let referenceFrame = NSSize(width: 1280, height: 828)
        guard aperture == NSSize(width: 1280, height: 800), window.frame.size == referenceFrame else {
            throw Failure.notPresented("native tooltip fixture no longer matches the canonical reference: aperture=\(aperture), frame=\(window.frame.size), reference=\(referenceFrame)")
        }
        print("TOOLTIP_PROBE canonical_aperture=\(aperture) reference_frame=\(referenceFrame) full_size_host=\(host.bounds.size) backing_scale=\(window.backingScaleFactor)")
        guard let screen = window.screen, screen.frame.origin == .zero,
              let target = recorder.frames.first(where: { $0.name == "modeline.segment" && $0.text == "needs_you: Needs you" }) else {
            throw Failure.notPresented("no needs-you modeline anchor on the main display")
        }

        let targetY = host.isFlipped ? target.frame.midY : host.bounds.maxY - target.frame.midY
        let targetInWindow = host.convert(NSPoint(x: target.frame.midX, y: targetY), to: nil)
        let targetPoint = window.convertPoint(toScreen: targetInWindow)
        let away = CGPoint(x: targetPoint.x, y: targetPoint.y + 64)
        let original = NSEvent.mouseLocation
        let editorID = CGWindowID(window.windowNumber)
        guard screen.visibleFrame.contains(targetPoint), screen.visibleFrame.contains(away) else {
            throw Failure.notPresented("the needs-you anchor or control point is offscreen: target=\(targetPoint) away=\(away)")
        }
        func quartz(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x, y: screen.frame.maxY - point.y)
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw Failure.rejected("the hosted tooltip probe cannot construct a HID event source")
        }
        var received: CGPoint?
        let motionMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { event in
            if event.windowNumber == window.windowNumber {
                received = window.convertPoint(toScreen: event.locationInWindow)
            }
            return event
        }
        defer {
            if let motionMonitor { NSEvent.removeMonitor(motionMonitor) }
        }
        func move(_ point: CGPoint) {
            let target = quartz(point)
            let previous = CGEvent(source: nil)?.location ?? target
            guard let event = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left) else { return }
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(target.x - previous.x))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(target.y - previous.y))
            event.post(tap: .cghidEventTap)
        }
        func requirePointer(_ point: CGPoint) throws {
            let observed = NSEvent.mouseLocation
            guard hypot(observed.x - point.x, observed.y - point.y) < 2, window.isKeyWindow else {
                throw Failure.notPresented("hosted pointer or window did not accept motion: expected=\(point) observed=\(observed) key=\(window.isKeyWindow)")
            }
        }
        func verify(_ point: CGPoint) async throws {
            received = nil
            move(point)
            try await Task.sleep(for: .milliseconds(200))
            try requirePointer(point)
            let delivered = received.map { hypot($0.x - point.x, $0.y - point.y) < 2 } ?? false
            print("TOOLTIP_PROBE pointer=\(NSEvent.mouseLocation) window_motion=\(delivered) received=\(String(describing: received))")
            guard delivered else {
                throw Failure.notPresented("the pointer moved to \(point) without delivering motion to the preview window")
            }
        }
        func onScreen() throws -> [[String: Any]] {
            guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
                  windows.compactMap(id).contains(editorID) else {
                throw Failure.notPresented("the on-screen window list could not confirm the probe's editor window \(editorID)")
            }
            return windows
        }
        func id(_ info: [String: Any]) -> CGWindowID? {
            info[kCGWindowNumber as String] as? CGWindowID
        }

        defer { move(original) }
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await verify(away)
        let before = try Set(onScreen().compactMap(id))
        try await settledPNG(window: window, host: host).write(to: output.appendingPathExtension("before.png"))
        try await verify(targetPoint)
        var seenNearby: Set<CGWindowID> = []
        let targetLocation = quartz(targetPoint)
        for _ in 0..<24 {
            let windows = try onScreen()
            let owned = try await ownWindowFrames()
            let visible = Set(windows.compactMap(id))
            for entry in windows {
                guard let number = id(entry), !before.contains(number),
                      let box = entry[kCGWindowBounds as String] as? [String: CGFloat],
                      let x = box["X"], let y = box["Y"],
                      hypot(x - targetLocation.x, y - targetLocation.y) < 150,
                      seenNearby.insert(number).inserted else { continue }
                let owner = entry[kCGWindowOwnerPID as String] as? Int ?? -1
                let layer = entry[kCGWindowLayer as String] as? Int ?? -1
                print("TOOLTIP_PROBE nearby_new_window=\(number) owner=\(owner) layer=\(layer) shareable_own=\(owned.contains { $0.windowID == number }) bounds=\(box)")
            }
            for popup in owned where popup.windowID != editorID && !before.contains(popup.windowID) && visible.contains(popup.windowID) {
                let bounds = popup.frame
                guard bounds.width > 1, bounds.height > 1, bounds.width <= 400, bounds.height <= 100,
                      bounds.insetBy(dx: -100, dy: -100).contains(quartz(targetPoint)) else { continue }
                let scale = window.backingScaleFactor
                let image = try await captureWindow(windowID: popup.windowID, width: Int(bounds.width * scale), height: Int(bounds.height * scale))
                let request = VNRecognizeTextRequest()
                try VNImageRequestHandler(cgImage: image).perform([request])
                let words = request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ") ?? ""
                print("TOOLTIP_PROBE candidate=\(popup.windowID) bounds=\(bounds) ocr=\(words)")
                guard words.contains("1 task needs you"), words.contains("SPC a a") else { continue }
                guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                    throw Failure.rejected("the verified help window could not be encoded")
                }
                guard let presented = try onScreen().first(where: { id($0) == popup.windowID }),
                      let alpha = presented[kCGWindowAlpha as String] as? Double, alpha > 0 else { continue }
                try png.write(to: output.appendingPathExtension("dwell.png"))
                guard let visibleAtExit = try onScreen().first(where: { id($0) == popup.windowID }),
                      let alphaAtExit = visibleAtExit[kCGWindowAlpha as String] as? Double,
                      alphaAtExit > 0 else { continue }
                try requirePointer(targetPoint)
                let lostFocus = OSAllocatedUnfairLock(initialState: false)
                let notifications = NotificationCenter.default
                let inactive = notifications.addObserver(forName: NSApplication.didResignActiveNotification, object: NSApp, queue: nil) { _ in
                    lostFocus.withLock { $0 = true }
                }
                let resigned = notifications.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: nil) { _ in
                    lostFocus.withLock { $0 = true }
                }
                defer {
                    notifications.removeObserver(inactive)
                    notifications.removeObserver(resigned)
                }
                func requireFocus() throws {
                    guard !lostFocus.withLock({ $0 }), NSApp.isActive, window.isKeyWindow else {
                        throw Failure.notPresented("the preview lost focus during pointer departure")
                    }
                }
                let pointedAtTarget = NSCursor.current.isEqual(NSCursor.pointingHand)
                // Cross the rendered tracking edge with a sequence of real HID moves, not one warp.
                for step in 1..<8 {
                    try requireFocus()
                    let y = targetPoint.y + (away.y - targetPoint.y) * CGFloat(step) / 8
                    move(CGPoint(x: targetPoint.x, y: y))
                    try await clock.sleep(for: .milliseconds(25))
                }
                try requireFocus()
                try await verify(away)
                print("TOOLTIP_PROBE departure_hand target=\(pointedAtTarget) away=\(NSCursor.current.isEqual(NSCursor.pointingHand))")
                let dismissDeadline = clock.now.advanced(by: .seconds(4))
                var lastAlpha: Double?
                while clock.now < dismissDeadline {
                    try requireFocus()
                    let listed = try onScreen().first { id($0) == popup.windowID }
                    lastAlpha = listed?[kCGWindowAlpha as String] as? Double
                    if listed == nil || lastAlpha == 0 {
                        try requirePointer(away)
                        try await settledPNG(window: window, host: host).write(to: output.appendingPathExtension("after.png"))
                        try requireFocus()
                        print("TOOLTIP_PROBE dismissed reason=\(listed == nil ? "not_on_screen" : "transparent_panel")")
                        print("TOOLTIP_PROBE result=verified_owned_detached_help")
                        return
                    }
                    try await Task.sleep(for: .milliseconds(150))
                }
                try requireFocus()
                print("TOOLTIP_PROBE away_window=\(popup.windowID) alpha=\(String(describing: lastAlpha))")
                try await settledPNG(window: window, host: host).write(to: output.appendingPathExtension("away-editor.png"))
                if let stillOwned = try await ownWindowFrames().first(where: { $0.windowID == popup.windowID }) {
                    let awayImage = try await captureWindow(
                        windowID: stillOwned.windowID, width: Int(stillOwned.frame.width * scale), height: Int(stillOwned.frame.height * scale))
                    try NSBitmapImageRep(cgImage: awayImage).representation(using: .png, properties: [:])?
                        .write(to: output.appendingPathExtension("away-popup.png"))
                }
                throw Failure.notPresented("the verified help remained on-screen and was not reported transparent after moving away")
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw Failure.notPresented("verified pointer dwell did not produce an OCR-positive, own-process shareable help window")
    }

    private nonisolated static func ownWindowFrames() async throws -> [(windowID: CGWindowID, frame: CGRect)] {
        try await SCShareableContent.currentProcess.windows.map { ($0.windowID, $0.frame) }
    }

    /// The application effects a real app applies from the same packets; the rest have no visible effect in a still.
    private static func apply(_ effect: ApplicationCommitEffect, appState: AppState, window: NSWindow,
                              editor: EditorNSView?, renderer: CoreTextMetalRenderer, fontManager: FontManager, scale: CGFloat) {
        switch effect {
        case .fontChanged(let family, let size, let ligatures, let weight):
            let update = fontManager.setPrimaryFont(FontManager.Configuration(
                family: family, size: CGFloat(size), scale: scale, ligatures: ligatures, weight: weight))
            guard update.configurationChanged else { return }
            renderer.setupRenderers(fontManager: fontManager)
            editor?.fontConfigurationChanged(metricsChanged: update.metricsChanged)
        case .titleChanged(let title):
            appState.windowTitle = title
        case .windowBackgroundChanged(let red, let green, let blue):
            let r = CGFloat(red) / 255
            let g = CGFloat(green) / 255
            let b = CGFloat(blue) / 255
            let isDark = (r * 0.299 + g * 0.587 + b * 0.114) < 0.5
            appState.windowBgIsDark = isDark
            window.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            // The continuously mounted editor clears to transparent outside the prompt pane.
            // Its backing window must use the theme, just as it does in the app.
            window.backgroundColor = NSColor(red: r, green: g, blue: b, alpha: 1)
        default:
            break
        }
    }

    /// Waits for the final frame and, for a conversation, for Metal to draw in the current composer aperture.
    private static func waitForPresentation(of dispatcher: CommandDispatcher, view: EditorNSView,
                                            host: NSView, scenario: String,
                                            requiresPrompt: Bool) async throws -> VisibleEditorPresentation {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while clock.now < deadline {
            host.layoutSubtreeIfNeeded()
            host.display()
            view.renderFrame()
            if let visible = dispatcher.visibleEditorPresentation,
               visible.snapshot.frameSeq == dispatcher.lastCommittedFrameSeq {
                let clip = visible.textLayout?.promptTransform?.clip
                if !requiresPrompt || (clip != nil && clip == view.agentPromptPlacement?.rect) {
                    return visible
                }
            }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(16))))
        }
        let requirement = requiresPrompt ? " in the current composer aperture" : ""
        throw Failure.notPresented("\(scenario): the editor did not present frame \(dispatcher.lastCommittedFrameSeq)\(requirement) within 10 s")
    }

    /// Requires three identical compositor frames, so a capture never catches a half-laid-out window.
    private static func settledPNG(window: NSWindow, host: NSView) async throws -> Data {
        let scale = window.backingScaleFactor
        let width = Int(window.frame.width * scale)
        let height = Int(window.frame.height * scale)
        var previous: Data?
        var identical = 0
        for _ in 0..<30 {
            host.layoutSubtreeIfNeeded()
            host.display()
            let image = try await captureWindow(
                windowID: CGWindowID(window.windowNumber), width: width, height: height)
            guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw Failure.rejected("PNG encoding failed")
            }
            identical = png == previous ? identical + 1 : 1
            if identical == 3 { return png }
            previous = png
            try await Task.sleep(for: .milliseconds(80))
        }
        throw Failure.notPresented("the window did not settle to three identical frames")
    }

    /// The window as the compositor draws it, Metal editor included. PreviewHost's own capture transport stays private
    /// to its delegate, so the chrome preview evidence can share it between revisions unchanged.
    private nonisolated static func captureWindow(windowID: CGWindowID, width: Int, height: Int) async throws -> CGImage {
        let content = try await SCShareableContent.currentProcess
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw Failure.notPresented("the storyboard window is not shareable with ScreenCaptureKit")
        }
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
    }

    /// The surface and every ink under each part that shows text. A part can hold an icon and words; each ink is
    /// judged, so a strong icon cannot pass weak words.
    private static func samples(_ parts: [AnatomyPartFrame], pixels: StoryboardPixels?, covered: [CGRect]) -> [[String: Any]] {
        guard let pixels else { return [] }
        return parts.compactMap { part in
            var inkFrame = part.frame
            if part.name == "hover.document" {
                // Native scrollbars can reserve more width than the text inset on hosted runners.
                let scrollerWidth = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
                inkFrame = inkFrame.insetBy(dx: Spacing.lg, dy: 2 * Spacing.pixel)
                inkFrame.size.width -= max(0, scrollerWidth - Spacing.lg)
            }
            guard let text = part.text, !text.trimmingCharacters(in: .whitespaces).isEmpty,
                  let sample = pixels.sample(inkFrame, excluding: part.name == "breadcrumb.segment" ? covered : [],
                                             singleInk: part.name == "actMenu.key") else { return nil }
            return ["part": part.name, "text": text, "inks": sample.inks, "bg": sample.bg]
        }
    }

    /// Every distinct ink colour in the visible Metal text, syntax colours included, with its surface.
    private static func code(_ elements: [[String: Any]], pixels: StoryboardPixels?, covered: [CGRect]) -> [String: Any] {
        guard let pixels,
              let editor = elements.first(where: { element in
                  guard element["role"] as? String == "AXTextArea",
                        let value = element["value"] as? String else { return false }
                  return value.contains(where: { !$0.isWhitespace })
              }),
              let frame = editor["frame"] as? [Double], frame.count == 4,
              let found = pixels.inks(CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3]), excluding: covered) else { return [:] }
        // The block cursor is the system accent colour, a glyph rather than text. The audit leaves out inks near it:
        // a sampled colour can move by a step through Metal, capture and colour conversion, so not by equality.
        let accent = NSColor.controlAccentColor.usingColorSpace(.sRGB).map {
            String(format: "#%02x%02x%02x", Int(($0.redComponent * 255).rounded()),
                   Int(($0.greenComponent * 255).rounded()), Int(($0.blueComponent * 255).rounded()))
        } ?? ""
        return ["bg": found.bg, "inks": found.inks, "cursor": accent]
    }

    // Record visible authored marks independently of pixel antialiasing and transient unit IDs.
    private static func authorship(_ snapshot: CommittedEditorSnapshot) -> [[String: Any]] {
        snapshot.surfaces.flatMap { surface -> [[String: Any]] in
            guard let gutter = surface.gutter.gutter, let authored = gutter.authorship, !authored.isEmpty else {
                return []
            }
            var firstSourceRow = true
            return surface.visibleRowRange.enumerated().compactMap { offset, index in
                guard let row = surface.content.rowStore.row(at: index),
                      row.rowType == .normal || row.rowType == .wrapContinuation else { return nil }
                let pin = firstSourceRow
                firstSourceRow = false
                guard let mark = authored.region(at: row.bufLine, pin: pin, continuation: row.rowType == .wrapContinuation) else {
                    return nil
                }
                return ["row": Int(gutter.contentRow) + offset, "column": gutter.contentCol,
                        "role": mark.region.role.rawValue, "head": mark.head, "shared": mark.shared]
            }
        }
    }

    /// The accessibility tree as a flat list in document order, frames in window points with a top-left origin, rounded to half a point.
    private static func exportJSON(transcript: Transcript, window: NSWindow, host: NSView, parts: [AnatomyPartFrame],
                                   pixels: StoryboardPixels?, scale: CGFloat, fontManager: FontManager,
                                   snapshot: CommittedEditorSnapshot) -> Data {
        var elements: [[String: Any]] = []
        walk(host, depth: 0, window: window, into: &elements)
        // Sample visible editor and breadcrumb ink, not the overlaid panel's fill or text.
        // Retain the Act menu's transparent corners and shadow in the editor sample.
        let covered = parts.flatMap { part -> [CGRect] in
            switch part.name {
            case "picker.panel", "hover.panel":
                [part.frame]
            case "actMenu.panel":
                [part.frame.insetBy(dx: Radius.lg, dy: 0), part.frame.insetBy(dx: 0, dy: Radius.lg)]
            default:
                []
            }
        }
        let measured: [[String: Any]] = parts.filter { $0.name != "picker.panel" }.map { part in
            var entry: [String: Any] = [
                "part": part.name,
                "frame": [half(part.frame.minX), half(part.frame.minY), half(part.frame.width), half(part.frame.height)],
            ]
            if let text = part.text { entry["text"] = text }
            if let baseline = part.baseline { entry["baseline"] = half(baseline) }
            return entry
        }
        var object: [String: Any] = [
            "version": 1,
            "scenario": transcript.scenario,
            "frontend": "macos",
            "theme": transcript.theme,
            "size": transcript.size,
            "window": ["width": window.frame.width, "height": window.frame.height],
            "backing_scale": scale,
            "grid": ["cols": transcript.cols, "rows": transcript.rows],
            "transcript_digest": transcript.digest ?? "",
            "editor_font": [
                "postscript_name": CTFontCopyPostScriptName(fontManager.primary.ctFont) as String,
                "size": CTFontGetSize(fontManager.primary.ctFont),
            ],
            "parts": measured,
            "elements": elements,
            // Colours read from the pixels, for the layout audit's contrast rule. Not part of the baseline: antialiasing
            // can move a sampled colour by a step between runners.
            "samples": samples(parts, pixels: pixels, covered: covered),
            "code": code(elements, pixels: pixels, covered: covered),
        ]
        let marks = authorship(snapshot)
        if !marks.isEmpty { object["authorship"] = marks }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }

    private static func walk(_ element: Any, depth: Int, window: NSWindow, into elements: inout [[String: Any]]) {
        guard depth < 64, let node = element as? NSAccessibilityProtocol else { return }
        if let entry = describe(node, depth: depth, window: window) {
            elements.append(entry)
        }
        let children = node.accessibilityChildren() ?? []
        for child in children {
            walk(child, depth: depth + 1, window: window, into: &elements)
        }
        // Views that expose no accessibility children still host subviews that do (the Metal editor, AppKit controls).
        if children.isEmpty, let view = node as? NSView {
            for subview in view.subviews {
                walk(subview, depth: depth + 1, window: window, into: &elements)
            }
        }
    }

    /// AppKit elements that say something: the Metal editor's text area and native controls. Identifiers carry
    /// per-run presentation ids, so the export keeps the role, label, value and frame.
    private static func describe(_ node: NSAccessibilityProtocol, depth: Int, window: NSWindow) -> [String: Any]? {
        let label = node.accessibilityLabel() ?? ""
        let value = node.accessibilityValue() as? String ?? ""
        let screen = node.accessibilityFrame()
        guard screen.width > 1, screen.height > 1, !(label.isEmpty && value.isEmpty) else { return nil }
        let origin = window.frame.origin
        let x = screen.minX - origin.x
        let y = window.frame.height - (screen.maxY - origin.y)
        var entry: [String: Any] = [
            "role": node.accessibilityRole()?.rawValue ?? "",
            "frame": [half(x), half(y), half(screen.width), half(screen.height)],
        ]
        if !label.isEmpty { entry["label"] = label }
        if !value.isEmpty { entry["value"] = value }
        return entry
    }

    private static func half(_ value: CGFloat) -> Double { (Double(value) * 2).rounded() / 2 }
}
