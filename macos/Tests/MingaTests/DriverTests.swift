import AppKit
import Foundation
import MingaProtocol
@testable import MingaUI
import Testing

/// The `minga-drive` script format and the debug control socket's handlers (#4656).
///
/// Parsing is pure. The handler tests mount a real `EditorNSView` in a window and send script lines through `DriverController`, so they prove that injected events reach the editor's own input path (`NSWindow.sendEvent` to `scrollWheel(with:)` and `keyDown(with:)`) and come out as the protocol actions real input sends.
@Suite("minga-drive script parsing")
struct DriverScriptParsingTests {
    @Test("Vim key notation names plain, named, modified and escaped keys")
    func keyNotation() throws {
        let keys = try DriverKey.sequence("gG<C-u><Esc><S-Tab><lt><Space><C-->")
        #expect(keys == [
            DriverKey(base: .character("g"), modifiers: []),
            DriverKey(base: .character("G"), modifiers: []),
            DriverKey(base: .character("u"), modifiers: .control),
            DriverKey(base: .named(.escape), modifiers: []),
            DriverKey(base: .named(.tab), modifiers: .shift),
            DriverKey(base: .character("<"), modifiers: []),
            DriverKey(base: .character(" "), modifiers: []),
            DriverKey(base: .character("-"), modifiers: .control),
        ])
        #expect(try DriverKey.sequence("a<b") == "a<b".map { DriverKey(base: .character($0), modifiers: []) })
        #expect(throws: DriverParseError.self) { try DriverKey.sequence("<C-nope>") }
        #expect(throws: DriverParseError.self) { try DriverKey.sequence("") }
    }

    @Test("each instance action parses with its defaults")
    func actions() throws {
        #expect(try DriverCommand.parse(line: #"{"action":"text","text":"hi"}"#) == .text("hi"))
        #expect(try DriverCommand.parse(line: #"{"action":"waitFrame"}"#) == .waitFrame(timeoutMilliseconds: 15_000, quietMilliseconds: 150))
        #expect(try DriverCommand.parse(line: #"{"action":"resize","width":900,"height":600}"#) == .resize(width: 900, height: 600))
        #expect(try DriverCommand.parse(line: #"{"action":"capture","path":"/tmp/x"}"#) == .capture(path: "/tmp/x"))
        #expect(try DriverCommand.parse(line: #"{"action":"quit"}"#) == .quit)
        #expect(try DriverCommand.parse(line: #"{"action":"placement"}"#) == .placement)

        let wheel = try DriverCommand.parse(line: #"{"action":"wheel","dy":-12,"phase":"changed","momentumPhase":"none","row":3}"#)
        #expect(wheel == .wheel(DriverWheel(dy: -12, precise: true, phase: .changed, at: .cell(row: 3, col: 0))))

        let scroll = try DriverCommand.parse(line: #"{"action":"scroll","lines":-40,"momentumLines":10,"x":20,"y":30}"#)
        #expect(scroll == .scroll(DriverScrollGesture(lines: -40, momentumLines: 10, at: .window(x: 20, y: 30))))

        let click = try DriverCommand.parse(line: #"{"action":"click","row":2,"col":5,"count":2,"modifiers":["shift","cmd"]}"#)
        #expect(click == .click(DriverClick(at: .cell(row: 2, col: 5), count: 2, modifiers: [.shift, .command])))
    }

    @Test("a line that is not a valid instance action is rejected with a reason")
    func rejections() {
        let cases: [(String, DriverParseError)] = [
            ("not json", .notJSON),
            (#"{"keys":"j"}"#, .missingAction),
            (#"{"action":"assert","that":"topLine"}"#, .runnerAction("assert")),
            (#"{"action":"launch"}"#, .runnerAction("launch")),
            (#"{"action":"fly"}"#, .unknownAction("fly")),
            (#"{"action":"key"}"#, .invalid("key: \"keys\" is required")),
            (#"{"action":"scroll","lines":0}"#, .invalid("scroll: \"lines\" is 0")),
            (#"{"action":"scroll","lines":3,"device":"mouse","momentumLines":2}"#, .invalid("scroll: a mouse wheel has no momentum")),
            (#"{"action":"click","x":1,"row":2}"#, .invalid("click: give x and y, or row (and col), not a mix")),
            (#"{"action":"click"}"#, .invalid("click: give target, x and y (window points), or row and col (editor cells)")),
            (#"{"action":"wheel"}"#, .invalid("wheel: give dx, dy, phase or momentumPhase")),
            (#"{"action":"wheel","dy":1,"phase":"sideways"}"#, .invalid("wheel: phase \"sideways\" is not a scroll phase")),
            (#"{"action":"resize","width":"wide","height":600}"#, .invalid("resize: \"width\" is a number")),
            (#"{"action":"capture","path":"relative/x"}"#, .invalid("capture: \"path\" is absolute")),
            (#"{"action":"wheel","dy":1,"precise":1}"#, .invalid("wheel: \"precise\" is true or false")),
        ]
        for (line, expected) in cases {
            #expect(throws: expected, "\(line)") { try DriverCommand.parse(line: line) }
        }
    }
}

@Suite("minga-drive drags and windows (#4742)")
struct DriverDragAndWindowTests {
    @Test("a drag starts at a target, point or cell and ends at another, or at an offset, with its button and pacing")
    func dragParsing() throws {
        let byOffset = try DriverCommand.parse(line: #"{"action":"drag","from":{"target":"editor/divider:vertical"},"by":{"dx":-200}}"#)
        #expect(byOffset == .drag(DriverDrag(from: .target("editor/divider:vertical"), end: .by(dx: -200, dy: 0))))

        let toCell = try DriverCommand.parse(
            line: #"{"action":"drag","from":{"x":10,"y":20},"to":{"row":3,"col":4},"button":"right","modifiers":["shift"],"steps":4,"intervalMs":0}"#
        )
        #expect(toCell == .drag(DriverDrag(from: .window(x: 10, y: 20), end: .to(.cell(row: 3, col: 4)), button: .right,
                                           modifiers: .shift, steps: 4, intervalMilliseconds: 0)))

        let cases: [(String, DriverParseError)] = [
            (#"{"action":"drag","to":{"x":1,"y":2}}"#, .invalid("drag: \"from\" is an object with target, x and y, or row and col")),
            (#"{"action":"drag","from":{"x":1,"y":2}}"#, .invalid("drag: give \"to\" (a target or position) or \"by\" (dx and dy), one of them")),
            (#"{"action":"drag","from":{"x":1,"y":2},"to":{"x":3,"y":4},"by":{"dx":1}}"#,
             .invalid("drag: give \"to\" (a target or position) or \"by\" (dx and dy), one of them")),
            (#"{"action":"drag","from":{"x":1},"by":{"dx":1}}"#, .invalid("drag: from: give x and y, or row (and col), not a mix")),
            (#"{"action":"drag","from":"here","by":{"dx":1}}"#, .invalid("drag: \"from\" is an object")),
            (#"{"action":"drag","from":{"x":1,"y":2},"by":{"dx":1},"steps":0}"#, .invalid("drag: steps is 1 to 200")),
        ]
        for (line, expected) in cases {
            #expect(throws: expected, "\(line)") { try DriverCommand.parse(line: line) }
        }
    }

    @Test("a drag presses at its start, moves in even steps that end on its end point, and releases there")
    @MainActor
    func dragEvents() throws {
        let path = DriverEvents.dragPath(from: CGPoint(x: 100, y: 50), to: CGPoint(x: 60, y: 50), steps: 4)
        #expect(path == [CGPoint(x: 100, y: 50), CGPoint(x: 90, y: 50), CGPoint(x: 80, y: 50), CGPoint(x: 70, y: 50), CGPoint(x: 60, y: 50)])

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let drag = DriverDrag(from: .window(x: 0, y: 0), end: .by(dx: 0, dy: 0), modifiers: .option)
        let events = try #require(DriverEvents.dragEvents(drag, locations: path.map { NSPoint(x: $0.x, y: $0.y) },
                                                          windowNumber: window.windowNumber, timestamp: 0))
        #expect(events.map(\.type) == [.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
        #expect(events.first?.locationInWindow == NSPoint(x: 100, y: 50) && events.last?.locationInWindow == NSPoint(x: 60, y: 50))
        #expect(events.allSatisfy { $0.modifierFlags.contains(.option) && $0.window === window })

        let right = DriverDrag(from: .window(x: 0, y: 0), end: .by(dx: 0, dy: 0), button: .right)
        let rightEvents = try #require(DriverEvents.dragEvents(right, locations: [.zero, NSPoint(x: 1, y: 1)],
                                                               windowNumber: window.windowNumber, timestamp: 0))
        #expect(rightEvents.map(\.type) == [.rightMouseDown, .rightMouseDragged, .rightMouseUp])
    }

    @Test("a pointer lands in the front-most window that holds it, and the editor window takes what lies outside every other")
    func frontmostWindow() {
        let alert = CGRect(x: 400, y: 250, width: 260, height: 220)
        let editor = CGRect(x: 0, y: 0, width: 1100, height: 760)
        #expect(DriverWindows.frontmost(at: CGPoint(x: 500, y: 300), frames: [alert, editor]) == 0)
        #expect(DriverWindows.frontmost(at: CGPoint(x: 50, y: 50), frames: [alert, editor]) == 1)
        // A drag that leaves every window still belongs to the editor window.
        #expect(DriverWindows.frontmost(at: CGPoint(x: -40, y: 900), frames: [alert, editor]) == 1)
    }

    @Test("the keyboard goes to an open sheet, else a popover that can be key, else the editor window")
    func keyWindow() {
        #expect(DriverWindows.keyIndex(kinds: [.popover, .alert, .editor], canBecomeKey: [true, true, true]) == 1)
        #expect(DriverWindows.keyIndex(kinds: [.popover, .editor], canBecomeKey: [true, true]) == 0)
        #expect(DriverWindows.keyIndex(kinds: [.window, .editor], canBecomeKey: [false, true]) == 1)
        #expect(DriverWindows.keyIndex(kinds: [.editor], canBecomeKey: [true]) == 0)
    }

    @Test("windows over the editor take the window server's stacking order, and one it does not list goes behind")
    func stacking() {
        #expect(DriverWindows.stackingOrder([30, 10, 20], frontToBack: [99, 10, 20, 30]) == [1, 2, 0])
        #expect(DriverWindows.stackingOrder([30, 40, 10], frontToBack: [10]) == [2, 0, 1])
        #expect(DriverWindows.isDecoration(className: "AppKit._NSGlassEffectWindow"))
        #expect(!DriverWindows.isDecoration(className: "_NSAlertPanel"))
    }
}

@Suite("minga-drive background placement")
struct DriverBackgroundTests {
    @Test("a parked window aims past the bottom-right corner of the right-most, lowest screen (#4795)")
    func parking() {
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let left = CGRect(x: -1920, y: 200, width: 1920, height: 1080)
        let right = CGRect(x: 1512, y: -300, width: 1920, height: 1080)
        #expect(DriverBackground.cornerScreen([laptop, left]) == 0)
        #expect(DriverBackground.cornerScreen([left, laptop, right]) == 2)
        #expect(DriverBackground.cornerScreen([]) == nil)

        let wanted = DriverBackground.beyondCorner(size: CGSize(width: 1100, height: 760), of: laptop)
        #expect(wanted.origin == CGPoint(x: 1512 + DriverBackground.gap, y: -760 - DriverBackground.gap))
        #expect(DriverBackground.onScreenFraction(wanted, screens: [laptop, left]) == 0)
    }

    @Test("the on-screen fraction counts the part of a window on each screen")
    func onScreenFraction() {
        let screens = [CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 100, y: 0, width: 100, height: 100)]
        #expect(DriverBackground.onScreenFraction(CGRect(x: 50, y: 50, width: 100, height: 100), screens: screens) == 0.5)
        #expect(DriverBackground.onScreenFraction(CGRect(x: 10, y: 10, width: 20, height: 20), screens: screens) == 1)
        #expect(DriverBackground.onScreenFraction(CGRect(x: 300, y: 0, width: 20, height: 20), screens: screens) == 0)
    }

    @Test("a window is in front of another app's window only when the window server lists it first")
    func inFront() {
        #expect(DriverBackground.isInFront(5, of: [9], frontToBack: [5, 9]))
        #expect(!DriverBackground.isInFront(5, of: [9], frontToBack: [9, 5]))
        #expect(!DriverBackground.isInFront(5, of: [9], frontToBack: [9]))
        #expect(!DriverBackground.isInFront(5, of: [], frontToBack: [5]))
    }
}

@Suite("minga-drive event building")
struct DriverEventTests {
    @Test("keys carry the characters, key code and modifiers a US keyboard sends")
    func keyStrokes() {
        let shifted = KeyStroke(DriverKey(base: .character("G"), modifiers: []))
        #expect(shifted.characters == "G" && shifted.keyCode == 5 && shifted.flags == .shift)

        let control = KeyStroke(DriverKey(base: .character("u"), modifiers: .control))
        #expect(control.characters == "\u{15}" && control.charactersIgnoringModifiers == "u" && control.flags == .control)

        let escape = KeyStroke(DriverKey(base: .named(.escape), modifiers: []))
        #expect(escape.keyCode == 53 && escape.characters == "\u{1B}")

        let colon = KeyStroke(DriverKey(base: .character(":"), modifiers: []))
        #expect(colon.keyCode == 41 && colon.flags == .shift)
    }

    @Test("a wheel event carries its deltas and phases, as a trackpad or a mouse wheel")
    @MainActor
    func wheelEvents() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: false)
        let trackpad = try #require(DriverEvents.wheelEvent(
            DriverWheel(dy: -17, precise: true, phase: .began, momentumPhase: .none),
            location: NSPoint(x: 10, y: 20), windowNumber: window.windowNumber, timestamp: 0
        ))
        #expect(trackpad.type == .scrollWheel && trackpad.hasPreciseScrollingDeltas)
        #expect(trackpad.scrollingDeltaY == -17 && trackpad.phase == .began && trackpad.momentumPhase == [])
        #expect(trackpad.window === window && trackpad.locationInWindow == NSPoint(x: 10, y: 20))

        let momentum = try #require(DriverEvents.wheelEvent(
            DriverWheel(dy: -5, precise: true, momentumPhase: .changed),
            location: .zero, windowNumber: window.windowNumber, timestamp: 0
        ))
        #expect(momentum.phase == [] && momentum.momentumPhase == .changed)

        let mouse = try #require(DriverEvents.wheelEvent(
            DriverWheel(dy: -1, precise: false), location: .zero, windowNumber: window.windowNumber, timestamp: 0
        ))
        #expect(!mouse.hasPreciseScrollingDeltas && mouse.scrollingDeltaY == -1)
    }

    @Test("a gesture's whole-point steps scroll one row each through the editor's accumulator, down and up")
    func rowSteps() {
        for height in [15.0, 15.6, 19.5, 17.333] {
            for down in [true, false] {
                var accumulator = ScrollAccumulator()
                for (index, step) in DriverEvents.rowSteps(40, rowHeight: height, down: down).enumerated() {
                    #expect(step == step.rounded())
                    let rows = accumulator.accumulateVertical(deltaY: down ? -step : step, cellHeight: height)
                    #expect(rows == [down ? .scrollDown : .scrollUp], "height \(height), down \(down), step \(index)")
                }
            }
        }
    }

    @Test("a trackpad gesture begins, moves, ends and coasts; a mouse wheel ticks")
    func gestures() {
        let swipe = DriverEvents.gesture(DriverScrollGesture(lines: 3, momentumLines: 2), rowHeight: 16)
        #expect(swipe.map(\.phase) == [.began, .changed, .changed, .changed, .ended, .none, .none, .none])
        #expect(swipe.map(\.momentumPhase) == [.none, .none, .none, .none, .none, .began, .changed, .ended])
        #expect(swipe.map(\.dy) == [0, -17, -16, -16, 0, -16, -16, 0])

        let up = DriverEvents.gesture(DriverScrollGesture(lines: -2, device: .mouse), rowHeight: 16)
        #expect(up.map(\.dy) == [1, 1] && up.allSatisfy { !$0.precise })
    }

    @Test("a barrier echo is the barrier's sequence or a later one, across the wrap")
    func barrierEcho() {
        #expect(DriverSession.echoes(10, barrier: 10))
        #expect(DriverSession.echoes(11, barrier: 10))
        #expect(!DriverSession.echoes(9, barrier: 10))
        #expect(!DriverSession.echoes(0, barrier: 10))
        #expect(DriverSession.echoes(2, barrier: UInt32.max))
    }
}

@Suite("minga-drive socket handlers", .serialized)
@MainActor
struct DriverHandlerTests {
    private static let rows: UInt16 = 20
    private static let cols: UInt16 = 60
    private static let lineCount = 200

    private struct Mounted {
        let editor: EditorNSView
        let window: NSWindow
        let spy: SpyEncoder
        let controller: DriverController
    }

    /// A 200-line resident store with the BEAM's viewport at `anchorTop`.
    private func content(anchorTop: UInt32) throws -> GUIWindowContent {
        let rows = (0..<Self.lineCount).map { index in
            GUIVisualRow(kind: .normal, rowId: UInt64(index + 1), bufLine: UInt32(index),
                         contentHash: UInt32(index + 1), text: "line \(index)", spans: [])
        }
        let pane = GUICellRect(row: 0, col: 0, width: Self.cols, height: Self.rows)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: pane, contentRect: pane, textRect: pane,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: Self.rows), clipRect: pane,
            viewport: GUIViewportSummary(
                top: anchorTop, left: 0, rows: Self.rows, cols: Self.cols,
                totalLines: UInt32(Self.lineCount), visualRowOffset: 0, totalVisualRows: UInt32(Self.lineCount)
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
            hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: anchorTop, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: anchorTop, visibleEndLine: anchorTop + UInt32(Self.rows) - 1,
            overscanStartLine: 0, overscanEndLine: UInt32(Self.lineCount),
            contentEpoch: 1, layoutGeneration: 1, scrollSeq: 1,
            canPanHorizontally: false, horizontalPanAck: 0, horizontalPanLimit: 0
        )
        return try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 1, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0, rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: geometry, scrollPresentation: scroll
        )
    }

    /// Commits a keyframe echoing `inputSeq` and promotes it as the presented frame.
    private func commit(_ editor: EditorNSView, frame: UInt32, inputSeq: UInt32 = 0) throws {
        let dispatcher = editor.dispatcher
        dispatcher.dispatch(.beginFrame(frameSeq: frame, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: CommandDispatcher.requiredThemeSlots.map { ($0, $0, $0, $0) }))
        dispatcher.dispatch(.guiWindowContent(data: try content(anchorTop: 50)))
        dispatcher.dispatch(.commitFrame(frameSeq: frame, seq: inputSeq))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(snapshot: snapshot, localTransform: nil)
    }

    private func mount() throws -> Mounted {
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        let renderer = try #require(makeOffscreenRenderer(factories: offscreenNativeTestFactories(), fontManager: fontManager))
        let dispatcher = CommandDispatcher(cols: Self.cols, rows: Self.rows, guiState: GUIState())
        let spy = SpyEncoder()
        let editor = EditorNSView(encoder: spy, dispatcher: dispatcher, coreTextRenderer: renderer, fontManager: fontManager)
        let size = NSSize(width: editor.cellWidth * CGFloat(Self.cols), height: editor.cellHeight * CGFloat(Self.rows))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor
        // AppKit routes a scroll event only into a window that is on screen; a driven app's window always is.
        window.orderFrontRegardless()
        window.makeFirstResponder(editor)
        try commit(editor, frame: 1)
        editor.draw(editor.bounds)
        let controller = DriverController(session: DriverSession(editor: editor, quit: {}, observedPanelDirectory: { _ in nil }))
        return Mounted(editor: editor, window: window, spy: spy, controller: controller)
    }

    private func reply(_ text: String) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func scrolledLines(_ spy: SpyEncoder) -> Int {
        spy.actions.reduce(0) { total, action in
            guard case .scrollBatch(_, let lines, _) = action else { return total }
            return total + Int(lines)
        }
    }

    @Test("a trackpad scroll reaches the editor's own scroll path and reports its lines to the BEAM")
    func trackpadScroll() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let answer = try reply(await mounted.controller.handle(line: #"{"action":"scroll","lines":7,"id":3}"#))
        #expect(answer["ok"] as? Bool == true && answer["id"] as? Int == 3 && answer["action"] as? String == "scroll")
        #expect(scrolledLines(mounted.spy) == 7)
        // A scroll batch leaves only while a trackpad gesture targets a pane. The local offset itself is not checked, because the settle animation that holds it after the gesture ends runs on the wall clock and may already be done.
        let targets = mounted.spy.actions.compactMap { action -> UInt16? in
            guard case .scrollBatch(let windowID, _, _) = action else { return nil }
            return windowID
        }
        #expect(!targets.isEmpty && targets.allSatisfy { $0 == 1 }, "the gesture targeted the editor pane")
    }

    @Test("a mouse wheel tick reaches the editor's discrete scroll path")
    func mouseWheel() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        _ = try reply(await mounted.controller.handle(line: #"{"action":"scroll","lines":-2,"device":"mouse"}"#))
        let sent = mounted.spy.actions.filter {
            switch $0 {
            case .scrollBatch, .mouse, .editorText: true
            default: false
            }
        }
        #expect(!sent.isEmpty, "a wheel tick sends a scroll intent")
    }

    @Test("keys reach the first responder and leave as key presses with their modifiers")
    func keys() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let answer = try reply(await mounted.controller.handle(line: #"{"action":"key","keys":"<C-u><Esc>"}"#))
        #expect(answer["ok"] as? Bool == true && answer["keys"] as? Int == 2)
        let presses = mounted.spy.actions.compactMap { action -> [UInt32]? in
            guard case .keyPress(let codepoint, let modifiers, _, _) = action else { return nil }
            return [codepoint, UInt32(modifiers)]
        }
        #expect(presses == [[0x75, 0x02], [27, 0]])
    }

    @Test("waitFrame sends an input barrier and returns once a presented frame echoes it")
    func waitFrameDrains() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let pending = Task { await mounted.controller.handle(line: #"{"action":"waitFrame","quietMs":0,"timeoutMs":5000}"#) }
        var barrier: UInt32?
        for _ in 0..<200 where barrier == nil {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(5))
            barrier = mounted.spy.actions.lazy.compactMap { action -> UInt32? in
                guard case .inputBarrier(let sequence) = action else { return nil }
                return sequence
            }.first
        }
        let sequence = try #require(barrier)
        try commit(mounted.editor, frame: 2, inputSeq: sequence)
        let answer = try reply(await pending.value)
        #expect(answer["ok"] as? Bool == true)
        #expect(answer["frameSeq"] as? Int == 2 && answer["inputSeq"] as? Int == Int(sequence))
    }

    @Test("waitFrame fails with the reason when the BEAM never echoes the barrier")
    func waitFrameTimesOut() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let answer = try reply(await mounted.controller.handle(line: #"{"action":"waitFrame","timeoutMs":50}"#))
        #expect(answer["ok"] as? Bool == false)
        #expect((answer["error"] as? String)?.contains("has not echoed input barrier") == true)
    }

    @Test("a bad line answers with its parse error, and a runner action is refused")
    func badLines() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let unknown = try reply(await mounted.controller.handle(line: #"{"action":"fly","id":"a"}"#))
        #expect(unknown["ok"] as? Bool == false && unknown["id"] as? String == "a")
        #expect(unknown["error"] as? String == "unknown action \"fly\"")
        let runner = try reply(await mounted.controller.handle(line: #"{"action":"assert"}"#))
        #expect((runner["error"] as? String)?.contains("runner action") == true)
        let broken = try reply(await mounted.controller.handle(line: "{"))
        #expect(broken["error"] as? String == "the line is not a JSON object")
    }

    @Test("a click names its target: the window hit-tests a real click there, and a name that matches nothing sends nothing")
    func clickByTarget() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let listed = try reply(await mounted.controller.handle(line: #"{"action":"targets"}"#))
        let names = (listed["targets"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        let pane = try #require(names.first { $0.hasPrefix("editor/pane:") }, "the editor pane is a target: \(names)")

        let clicked = try reply(await mounted.controller.handle(line: #"{"action":"click","target":"\#(pane)"}"#))
        #expect(clicked["ok"] as? Bool == true, "\(clicked)")
        #expect((clicked["target"] as? [String: Any])?["name"] as? String == pane)
        let clicks = mounted.spy.actions.filter { if case .mouse = $0 { true } else { false } }
        #expect(!clicks.isEmpty, "the click reached the editor's mouse handlers")

        let before = mounted.spy.actions.count
        let missing = try reply(await mounted.controller.handle(line: #"{"action":"click","target":"filetree/row:lib/nowhere"}"#))
        #expect(missing["ok"] as? Bool == false)
        #expect((missing["error"] as? String)?.hasPrefix("no target named filetree/row:lib/nowhere") == true)
        #expect(mounted.spy.actions.count == before, "a failed target sends no event")
    }

    @Test("a drag reaches the editor's own press, drag and release handlers in order (#4742)")
    func dragReachesEditor() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let answer = try reply(await mounted.controller.handle(
            line: #"{"action":"drag","from":{"row":2,"col":2},"to":{"row":2,"col":20},"steps":3,"intervalMs":0}"#
        ))
        #expect(answer["ok"] as? Bool == true && answer["events"] as? Int == 5, "\(answer)")
        let kinds = mounted.spy.actions.compactMap { action -> UInt8? in
            guard case .mouse(_, _, _, _, let eventType, _) = action else { return nil }
            return eventType
        }
        #expect(kinds.first == MOUSE_PRESS && kinds.last == MOUSE_RELEASE && kinds.contains(MOUSE_DRAG), "\(kinds)")
    }

    @Test("an alert sheet's buttons are targets, the window under it is covered, and a click goes to the alert (#4742)")
    func alertSheet() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let alert = NSAlert()
        alert.messageText = "Save changes?"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: mounted.window) { _ in }
        defer { mounted.window.endSheet(alert.window) }

        let all = try reply(await mounted.controller.handle(line: #"{"action":"targets","all":true}"#))
        let entries = all["targets"] as? [[String: Any]] ?? []
        let names = entries.compactMap { $0["name"] as? String }
        #expect(names.contains("alert/button:Save") && names.contains("alert/button:Cancel"), "\(names)")
        let pane = try #require(entries.first { ($0["name"] as? String)?.hasPrefix("editor/pane:") == true })
        #expect((pane["unreachable"] as? String)?.contains("the open alert") == true, "\(pane)")
        #expect((all["windows"] as? [[String: Any]])?.first?["kind"] as? String == "alert")

        // Whether AppKit then presses the button depends on the process being a running, active app, which a test bundle is not; test/drive/quit_alert_sheet.jsonl proves the press in a real instance.
        let before = mounted.spy.actions.count
        let clicked = try reply(await mounted.controller.handle(line: #"{"action":"click","target":"alert/button:Cancel"}"#))
        #expect(clicked["ok"] as? Bool == true, "\(clicked)")
        #expect(mounted.spy.actions.count == before, "the click went to the alert, not the editor under it")
        drainQueuedMouseUps()
    }

    @Test("a press on a view that tracks it in a loop of its own goes to the child window with its release already queued, so the view never waits for one (#4742)",
          arguments: ["button", "text view"])
    func childWindowClick(view kind: String) async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let origin = mounted.window.frame.origin
        let overlay = RecordingPopoverWindow(contentRect: NSRect(x: origin.x + 40, y: origin.y + 40, width: 200, height: 100),
                                             styleMask: [.borderless], backing: .buffered, defer: false)
        overlay.isReleasedWhenClosed = false
        // A text view, such as a save sheet's field editor, reads a press's drags and release from the queue as a control does.
        let pressed: NSView = kind == "button" ? NSButton(title: "Apply", target: nil, action: nil) : NSTextView()
        pressed.frame = NSRect(x: 20, y: 20, width: 100, height: 30)
        overlay.contentView?.addSubview(pressed)
        mounted.window.addChildWindow(overlay, ordered: .above)
        defer { mounted.window.removeChildWindow(overlay); overlay.close() }

        let request: String
        if kind == "button" {
            let listed = try reply(await mounted.controller.handle(line: #"{"action":"targets"}"#))
            let names = (listed["targets"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            #expect(names.contains("popover/button:Apply"), "\(names)")
            request = #"{"action":"click","target":"popover/button:Apply"}"#
        } else {
            let frame = DriverWindows.frame(of: overlay, in: mounted.window)
            request = #"{"action":"click","x":\#(frame.minX + 70),"y":\#(frame.minY + 65)}"#
        }

        let before = mounted.spy.actions.count
        let clicked = try reply(await mounted.controller.handle(line: request))
        #expect(clicked["ok"] as? Bool == true, "\(clicked)")
        let down = try #require(overlay.received.first, "the press went to the child window")
        #expect(down.type == .leftMouseDown && overlay.received.count == 1, "\(overlay.received)")
        let content = try #require(overlay.contentView)
        #expect(content.hitTest(content.superview?.convert(down.locationInWindow, from: nil) ?? down.locationInWindow) === pressed)
        let release = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
        #expect(release?.windowNumber == overlay.windowNumber && release?.locationInWindow == down.locationInWindow,
                "the release waits on the queue, where the view's tracking loop reads it")
        #expect(mounted.spy.actions.count == before, "the editor under the child window got nothing")
    }

    @Test("a listed duplicate target reference cannot click the button that takes its numbered name")
    func duplicateTargetReference() async throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let origin = mounted.window.frame.origin
        let overlay = RecordingPopoverWindow(contentRect: NSRect(x: origin.x + 40, y: origin.y + 40, width: 200, height: 175),
                                             styleMask: [.borderless], backing: .buffered, defer: false)
        overlay.isReleasedWhenClosed = false
        let content = try #require(overlay.contentView)
        let buttons = [100.0, 60.0, 20.0].map { y in
            let button = NSButton(title: "Apply", target: nil, action: nil)
            button.frame = CGRect(x: 20, y: y, width: 100, height: 24)
            content.addSubview(button)
            return button
        }
        let literal = NSButton(title: "Apply#1", target: nil, action: nil)
        literal.frame = CGRect(x: 20, y: 140, width: 100, height: 24)
        content.addSubview(literal)
        mounted.window.addChildWindow(overlay, ordered: .above)
        defer { mounted.window.removeChildWindow(overlay); overlay.close(); drainQueuedMouseUps() }

        func reference() async throws -> String {
            let response = try reply(await mounted.controller.handle(line: #"{"action":"targets"}"#))
            let targets = try #require(response["targets"] as? [[String: Any]])
            let matches = targets.filter { $0["name"] as? String == "popover/button:Apply#1" }
            #expect(matches.count == 2, "the literal label collides with the numbered duplicate")
            return try #require(matches.compactMap { $0["targetRef"] as? String }.first)
        }
        func click(_ target: String) async throws -> [String: Any] {
            try reply(await mounted.controller.handle(line: #"{"action":"click","target":"\#(target)"}"#))
        }
        func hitLastPress() -> NSView? {
            guard let point = overlay.received.last?.locationInWindow else { return nil }
            return content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        }

        let original = try await reference()
        #expect(try await click(original)["ok"] as? Bool == true)
        #expect(hitLastPress() === buttons[0])
        drainQueuedMouseUps()

        buttons[0].removeFromSuperview()
        let delivered = overlay.received.count
        let stale = try await click(original)
        #expect(stale["ok"] as? Bool == false)
        #expect((stale["error"] as? String)?.contains("no longer matches") == true)
        #expect(overlay.received.count == delivered)

        let refreshed = try await reference()
        #expect(try await click(refreshed)["ok"] as? Bool == true)
        #expect(hitLastPress() === buttons[1])
    }

    @Test("keys deferred after a Command key go one run loop turn each, so a key after one that opens a modal loop is sent inside that loop (#4742)")
    func deferredKeysInTurns() async {
        let sent = SentLog()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DriverSession.sendInTurns(["<D-q>", "<Esc>", "j"]) { key in
                sent.items.append(sent.promptOpen ? "\(key) to the prompt" : key)
                if key == "<D-q>" {
                    // Stands in for Quit's save prompt: a modal loop that runs until a later key answers it. The deadline only stops a broken build from hanging the run.
                    sent.promptOpen = true
                    let deadline = Date().addingTimeInterval(30)
                    while sent.promptOpen, Date() < deadline {
                        RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.01))
                    }
                }
                if key == "<Esc>" { sent.promptOpen = false }
                if key == "j" { done.resume() }
            }
        }
        #expect(sent.items == ["<D-q>", "<Esc> to the prompt", "j"])
    }

    /// Takes any release the driver queued for a control that never read it, so no later test's tracking loop sees it.
    private func drainQueuedMouseUps() {
        while NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil {}
    }

    @Test("the capture's editor state names the presented rows and scroll position")
    func editorState() throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let state = DriverCapture.editorPanes(editor: mounted.editor)
        let active = try #require(state["active"] as? [String: Any])
        #expect(active["topLine"] as? Int == 50 && active["bottomLine"] as? Int == 69)
        #expect((active["rows"] as? [[String: Any]])?.first?["text"] as? String == "line 50")
        #expect((active["committed"] as? [String: Any])?["anchorTop"] as? Int == 50)
    }

    @Test("a compact capture reports the shown pane and its scroll position without visible text")
    func compactCapture() throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let summary = DriverCapture.summary(editor: mounted.editor, window: mounted.window)
        let editor = try #require(summary["editor"] as? [String: Any])
        let active = try #require(editor["active"] as? [String: Any])
        #expect(active["topRank"] as? Double == 50)
        #expect((active["viewport"] as? [String: Any])?["rows"] as? Int == 20)
        #expect(active["rows"] == nil)
    }

    @Test("a compact capture identifies the native control actually receiving keys")
    func compactCaptureFocus() throws {
        let mounted = try mount()
        defer { mounted.window.close() }
        let query = NSTextField(string: "not exposed in capture")
        query.frame = CGRect(x: 20, y: 20, width: 130, height: 24)
        query.setAccessibilityIdentifier("test-focus-field")
        mounted.editor.addSubview(query)
        try #require(mounted.window.makeFirstResponder(query))
        let summary = DriverCapture.summary(editor: mounted.editor, window: mounted.window)
        let focus = try #require(summary["focus"] as? [String: Any])
        #expect((focus["control"] as? [String: String])?["identifier"] == "test-focus-field")
    }
}

/// A child window whose class name marks it as a popover, which records the events sent to it instead of handling them, so a test sees exactly what the driver sent.
private final class RecordingPopoverWindow: NSWindow {
    private(set) var received: [NSEvent] = []

    override func sendEvent(_ event: NSEvent) { received.append(event) }
}

/// The keys a deferred-send test saw, in order.
@MainActor
private final class SentLog {
    var items: [String] = []
    var promptOpen = false
}
