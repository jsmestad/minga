/// Tests for keyboard input handling in EditorNSView.
///
/// Verifies that special keys (arrows, Escape, Enter, etc.) are mapped
/// to the correct Kitty keyboard protocol codepoints, and that modifier
/// bits are encoded correctly.
///
/// Note: testing regular character input (e.g., typing "a") requires
/// the NSTextInputClient / IME pipeline, which needs a window and input
/// context. These tests focus on the special key mapping and modifier
/// encoding that bypass IME.

@testable import MingaUI
import Testing
import Foundation
import AppKit
import MingaProtocol

private enum FileTreeNavigationTestConstants {
    static let visibleFlag: UInt8 = 0x01
    static let focusedFlag: UInt8 = 0x02
    static let localNavigationFlag: UInt8 = 0x20
    static let readyState: UInt8 = 3
    static let keyCodeK: UInt16 = 40
    static let keyCodeDownArrow: UInt16 = 125
    static let keyCodeUpArrow: UInt16 = 126
    static let kittyLeftCodepoint: UInt32 = 57350
    static let kittyRightCodepoint: UInt32 = 57351
    static let kittyUpCodepoint: UInt32 = 57352
    static let kittyDownCodepoint: UInt32 = 57353
    static let characterKCodepoint: UInt32 = 0x6B
}

@Suite("EditorNSView Keyboard Input")
struct KeyboardInputTests {

    @MainActor
    private func makeView(spy: SpyEncoder) -> EditorNSView? {
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let guiState = GUIState()
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        guard let ctRenderer = CoreTextMetalRenderer() else { return nil }
        ctRenderer.setupRenderers(fontManager: fm)
        return EditorNSView(encoder: spy, dispatcher: disp,
                            coreTextRenderer: ctRenderer, fontManager: fm)
    }

    @MainActor
    private func makeRequiredView(spy: SpyEncoder, guiState: GUIState? = nil) -> EditorNSView? {
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let guiState = guiState ?? GUIState()
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        guard let ctRenderer = CoreTextMetalRenderer(factories: factories) else { return nil }
        ctRenderer.setupRenderers(fontManager: fm)
        return EditorNSView(encoder: spy, dispatcher: disp,
                            coreTextRenderer: ctRenderer, fontManager: fm)
    }

    @MainActor
    private func makeRequiredWindowedView(spy: SpyEncoder) -> (view: EditorNSView, window: NSWindow, textField: NSTextField)? {
        guard let view = makeRequiredView(spy: spy) else { return nil }
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        let container = NSView(frame: view.frame)
        let textField = NSTextField(frame: NSRect(x: 16, y: 16, width: 180, height: 24))
        container.addSubview(view)
        container.addSubview(textField)
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        return (view, window, textField)
    }

    @MainActor
    private func makeWindowedView(spy: SpyEncoder) -> (view: EditorNSView, window: NSWindow, textField: NSTextField)? {
        guard let view = makeView(spy: spy) else { return nil }
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        let container = NSView(frame: view.frame)
        let textField = NSTextField(frame: NSRect(x: 16, y: 16, width: 180, height: 24))
        container.addSubview(view)
        container.addSubview(textField)
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        return (view, window, textField)
    }

    /// Creates a key event with the given keyCode and modifiers.
    private func keyEvent(
        type: NSEvent.EventType = .keyDown,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String = "",
        charactersIgnoringModifiers: String = "",
        isRepeat: Bool = false,
        windowNumber: Int = 0,
        location: NSPoint = .zero,
        timestamp: TimeInterval = 0
    ) -> NSEvent? {
        NSEvent.keyEvent(
            with: type,
            location: location,
            modifierFlags: modifiers,
            timestamp: timestamp,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            isARepeat: isRepeat,
            keyCode: keyCode
        )
    }

    @Test("the Act menu forwards literal filtering and selection keys instead of editor commands")
    @MainActor func actMenuKeysGoToBeam() throws {
        let spy = SpyEncoder()
        let gui = GUIState()
        let view = try #require(makeRequiredView(spy: spy, guiState: gui))
        gui.actMenuState.update(.init(offerID: 81, role: .minga, anchorRow: .max, anchorColumn: .max,
                                      selectedID: 0, title: "Act", query: "", lead: [], rows: []))
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: Wire.FocusOwner.actMenuSurface, windowID: 1, generation: 1))
        let space = try #require(keyEvent(keyCode: 49, characters: " ", charactersIgnoringModifiers: " "))
        let enter = try #require(keyEvent(keyCode: 36, characters: "\r", charactersIgnoringModifiers: "\r"))
        let paste = try #require(keyEvent(keyCode: 9, modifiers: .command, characters: "v", charactersIgnoringModifiers: "v"))
        view.inputMethodEventHandlerForTesting = { [weak view] _ in
            view?.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }

        view.keyDown(with: space)
        view.keyDown(with: enter)
        #expect(view.performKeyEquivalent(with: paste))

        #expect(spy.keyPressCalls.map(\.codepoint) == [32, 13, 118])
        #expect(spy.keyPressCalls.map(\.modifiers) == [0, 0, 0x08])
        #expect(spy.pasteCalls.isEmpty)
    }

    @Test("Cmd-V requests ordered clipboard paste instead of sampling the pasteboard")
    @MainActor func keyboardPasteRequestsEditorClipboard() throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))
        let paste = try #require(keyEvent(keyCode: 9, modifiers: .command, characters: "v", charactersIgnoringModifiers: "v"))
        let before = spy.actions

        // AppKit's menu owns the bare key equivalent. The editor view also
        // has a keyDown fallback for a directly delivered shortcut.
        #expect(!view.performKeyEquivalent(with: paste))
        #expect(spy.actions == before)
        view.keyDown(with: paste)
        #expect(Array(spy.actions.dropFirst(before.count)) == [.executeCommand(name: "paste_system_clipboard")])
        #expect(spy.pasteCalls.isEmpty)
    }

    @Test("counted confirmation refuses a key that predates the exact draw")
    @MainActor func reviewConfirmationRejectsUnpaintedKeys() {
        let state = MinibufferState(visible: true, mode: .reviewConfirm, generation: 71)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let probe = NSView(frame: NSRect(x: 5, y: 5, width: 200, height: 50))
        window.contentView?.addSubview(probe)
        let receipt = state.confirmationPresentation
        let oldInput = ProcessInfo.processInfo.systemUptime - 1
        receipt.keyboardPresentationDidDraw(71, in: window, probe: probe, epoch: receipt.keyboardPresentationEpoch)
        #expect(state.presentedConfirmation(in: window, receivedAt: oldInput) == nil)
        #expect(state.presentedConfirmation(in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == 71)

        state.generation = 72
        #expect(state.presentedConfirmation(in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == nil)
        receipt.keyboardPresentationDidDraw(72, in: window, probe: probe, epoch: receipt.keyboardPresentationEpoch)
        #expect(state.presentedConfirmation(in: window, receivedAt: oldInput) == nil)
        #expect(state.presentedConfirmation(in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == 72)

        probe.removeFromSuperview()
        #expect(state.presentedConfirmation(in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == nil)
    }

    @Test("queued Act-menu keys cannot acquire a replacement menu or its newly drawn question")
    @MainActor func actMenuKeysRespectBothDrawTimestamps() throws {
        let spy = SpyEncoder()
        let gui = GUIState()
        let view = try #require(makeRequiredView(spy: spy, guiState: gui))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        let menuProbe = NSView(frame: NSRect(x: 8, y: 8, width: 12, height: 12))
        let questionProbe = NSView(frame: NSRect(x: 8, y: 24, width: 120, height: 24))
        view.addSubview(menuProbe)
        view.addSubview(questionProbe)
        let menu = gui.actMenuState

        func present(_ offer: UInt64) {
            menu.update(.init(offerID: offer, role: .minga, anchorRow: .max, anchorColumn: .max,
                              selectedID: 0, title: "Reject all?", query: "", lead: [], rows: [], boundKeys: true))
            let root = menu.keyboardPresentation
            root.keyboardPresentationDidDraw(offer, in: window, probe: menuProbe, epoch: root.keyboardPresentationEpoch)
        }

        func drawQuestion(_ offer: UInt64) {
            let request = menu.requestPresentation
            request.keyboardPresentationDidDraw(offer, in: window, probe: questionProbe, epoch: request.keyboardPresentationEpoch)
        }

        func receiveY() throws -> NSEvent {
            try #require(keyEvent(keyCode: 16, characters: "y", charactersIgnoringModifiers: "y",
                                  timestamp: ProcessInfo.processInfo.systemUptime))
        }

        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: Wire.FocusOwner.actMenuSurface, windowID: 1, generation: 1))
        view.inputMethodEventHandlerForTesting = { [weak view] event in
            view?.insertText(event.characters ?? "", replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }
        present(81)
        drawQuestion(81)
        let queuedOnOldMenu = try receiveY()
        present(82)
        let queuedBeforeQuestion = try receiveY()
        drawQuestion(82)
        let start = spy.actions.count

        view.keyDown(with: queuedOnOldMenu)
        #expect(spy.actions.count == start)
        view.keyDown(with: queuedBeforeQuestion)
        view.keyDown(with: try receiveY())
        #expect(Array(spy.actions.dropFirst(start)) == [
            .actMenuKey(offerID: 82, codepoint: 121, modifiers: 0, targetVisible: false),
            .actMenuKey(offerID: 82, codepoint: 121, modifiers: 0, targetVisible: true)
        ])
    }

    @Test("Review decision keys never fall through to a replacement offer; ordinary source keys still do")
    @MainActor func reviewDecisionKeysRequireExactPresentedOffer() throws {
        let spy = SpyEncoder()
        let gui = GUIState()
        let view = try #require(makeRequiredView(spy: spy, guiState: gui))
        view.statusBarState = gui.statusBarState
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        let probe = NSView(frame: NSRect(x: 8, y: 8, width: 120, height: 24))
        view.addSubview(probe)
        let content = try GUIWindowContent(windowId: 7, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [], selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [])
        let node = Wire.TaskReview.Node(id: "selected", parentID: "file", kind: .change, line: 0, flags: 0, fields: [])
        let state = gui.taskReviewPaneState
        func present(_ offer: UInt64) throws {
            let update = Wire.TaskReview(windowID: 7, generation: 11, offer: offer, selectedLine: 0,
                                         closedGroups: [], replaceNodes: true, nodes: [node])
            let document = try #require(Wire.TaskReviewDocument(update: update, previous: nil))
            state.publish([TaskReviewPane(document: document, content: content)])
        }
        func paint(_ offer: UInt64) throws {
            let witness = try #require(state.presentation(for: 7)?.selection)
            witness.keyboardPresentationDidDraw(offer, in: window, probe: probe, epoch: witness.keyboardPresentationEpoch)
        }
        func receiveY(repeating: Bool = false) throws -> NSEvent {
            try #require(keyEvent(keyCode: 16, characters: "y", charactersIgnoringModifiers: "y",
                                  isRepeat: repeating, timestamp: ProcessInfo.processInfo.systemUptime))
        }

        view.inputMethodEventHandlerForTesting = { [weak view] event in
            view?.insertText(event.characters ?? "", replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 7, generation: 1))
        try present(101)
        try paint(101)
        let queued = try receiveY()
        try present(202)
        let beforeDraw = try receiveY()
        try paint(202)
        let start = spy.actions.count
        view.keyDown(with: queued)
        view.keyDown(with: beforeDraw)
        #expect(spy.actions.count == start)
        view.keyDown(with: try receiveY())
        #expect(Array(spy.actions.dropFirst(start)) == [.taskReviewAction(windowID: 7, generation: 11, offer: 202, intent: .keep)])
        view.insertText("y", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(spy.actions.count == start + 1)
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 8, generation: 2))
        view.keyDown(with: try receiveY(repeating: true))
        #expect(spy.actions.count == start + 1)
        view.keyDown(with: try receiveY())
        guard case .keyPress(121, 0, _, 0)? = spy.actions.last else {
            Issue.record("A fresh source key must remain ordinary editor input")
            return
        }
    }

    @Test("Tasks keys require the painted offer and never renew it on repeat")
    @MainActor func tasksKeysCarryPresentedOffer() throws {
        let spy = SpyEncoder()
        let gui = GUIState()
        let view = try #require(makeRequiredView(spy: spy, guiState: gui))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        let probe = NSView(frame: NSRect(x: 8, y: 8, width: 12, height: 12))
        view.addSubview(probe)
        let detail = NSView(frame: NSRect(x: 8, y: 24, width: 120, height: 24))
        view.addSubview(detail)
        func paint(_ offer: UInt64?) {
            let state = gui.tasksDrawerState.keyboardPresentation
            state.keyboardPresentationDidDraw(offer, in: window, probe: probe, epoch: state.keyboardPresentationEpoch)
            let request = gui.tasksDrawerState.requestPresentation
            request.keyboardPresentationDidDraw(offer, in: window, probe: detail, epoch: request.keyboardPresentationEpoch)
        }
        let y = try #require(keyEvent(keyCode: 16, characters: "y", charactersIgnoringModifiers: "y"))
        let heldY = try #require(keyEvent(keyCode: 16, characters: "y", charactersIgnoringModifiers: "y", isRepeat: true))
        view.inputMethodEventHandlerForTesting = { [weak view] event in
            view?.insertText(event.characters ?? "", replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }

        func present(offer: UInt64) {
            gui.tasksDrawerState.update(.init(
                visible: true, focused: true, name: "*minga-tasks*", title: "Minga Tasks",
                note: "", counts: [], hints: [], rows: [], keyOffer: offer
            ))
        }
        present(offer: 81)
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: Wire.FocusOwner.tasksSurface, windowID: 1, generation: 0))
        paint(81)
        let setupActionCount = spy.actions.count
        view.keyDown(with: y)
        present(offer: 82)
        view.keyDown(with: y)
        paint(82)
        view.keyDown(with: heldY)
        view.keyUp(with: y)
        view.keyDown(with: y)
        detail.frame.origin.y = view.bounds.maxY + 1
        view.keyDown(with: y)
        let reveal = try #require(keyEvent(keyCode: 24, characters: "=", charactersIgnoringModifiers: "="))
        view.keyDown(with: reveal)
        detail.frame.origin.y = 24
        paint(82)

        // Old drawn Tasks chrome still tags the key, even when the commit says source.
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: 0, windowID: 1, generation: 0))
        view.keyDown(with: y)
        paint(nil)
        view.keyDown(with: y)

        let keys = Array(spy.actions.dropFirst(setupActionCount))
        #expect(Array(keys.dropLast()) == [
            .tasksDrawerKey(codepoint: 121, modifiers: 0, offer: 81, targetVisible: true),
            .tasksDrawerKey(codepoint: 121, modifiers: 0, offer: 0),
            .tasksDrawerKey(codepoint: 121, modifiers: 0, offer: 0),
            .tasksDrawerKey(codepoint: 121, modifiers: 0, offer: 82, targetVisible: true),
            .tasksDrawerKey(codepoint: 121, modifiers: 0, offer: 82, targetVisible: false),
            .tasksDrawerKey(codepoint: 61, modifiers: 0, offer: 82, targetVisible: false),
            .tasksDrawerKey(codepoint: 121, modifiers: 0, offer: 0)
        ])
        guard case .keyPress(121, 0, _, 0)? = keys.last else {
            Issue.record("Source typing must end with a single raw y")
            return
        }
    }

    @Test("Tasks consumes composed text; its Act menu filters it whole under the displayed offer")
    @MainActor func tasksComposedTextDoesNotBecomeDecisionKeys() throws {
        let spy = SpyEncoder()
        let gui = GUIState()
        let view = try #require(makeRequiredView(spy: spy, guiState: gui))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        let probe = NSView(frame: NSRect(x: 8, y: 8, width: 12, height: 12))
        view.addSubview(probe)
        func paint(_ witness: ApprovalKeyboardPresentation, _ offer: UInt64) {
            witness.keyboardPresentationDidDraw(offer, in: window, probe: probe, epoch: witness.keyboardPresentationEpoch)
        }
        func menu(_ offer: UInt64) {
            gui.actMenuState.update(.init(offerID: offer, role: .minga, anchorRow: .max, anchorColumn: .max,
                                          selectedID: 0, title: "Delete notes", query: "", lead: [], rows: [], boundKeys: true))
        }
        let text = "y\u{301}"
        let replacement = NSRange(location: NSNotFound, length: 0)
        gui.tasksDrawerState.update(.init(visible: true, focused: true, name: "*minga-tasks*", title: "Minga Tasks",
                                          note: "", counts: [], hints: [], rows: [], keyOffer: 81))
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: Wire.FocusOwner.tasksSurface, windowID: 1, generation: 1))
        paint(gui.tasksDrawerState.keyboardPresentation, 81)
        let drawerStart = spy.actions.count
        view.insertText(text, replacementRange: replacement)
        #expect(spy.actions.count == drawerStart)

        menu(82)
        view.focusPolicy.focusOwnerDidChange(.init(responder: 0, surface: Wire.FocusOwner.actMenuSurface, windowID: 1, generation: 1))
        paint(gui.actMenuState.keyboardPresentation, 82)
        let menuStart = spy.actions.count
        view.insertText(text, replacementRange: replacement)
        menu(83)
        view.insertText(text, replacementRange: replacement)
        paint(gui.actMenuState.keyboardPresentation, 83)
        view.insertText(text, replacementRange: replacement)
        view.insertText("y", replacementRange: replacement)
        paint(gui.actMenuState.requestPresentation, 83)
        view.insertText("y", replacementRange: replacement)
        #expect(Array(spy.actions.dropFirst(menuStart)) == [
            .actMenuFilterText(offerID: 82, text: text),
            .actMenuFilterText(offerID: 83, text: text),
            .actMenuKey(offerID: 83, codepoint: 121, modifiers: 0, targetVisible: false),
            .actMenuKey(offerID: 83, codepoint: 121, modifiers: 0, targetVisible: true)
        ])
    }

    // MARK: - Special key mapping

    @Test("Escape sends codepoint 27")
    @MainActor func escapeKey() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = keyEvent(keyCode: 53) else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls.count == 1)
        #expect(spy.keyPressCalls[0].codepoint == 27)
    }

    @Test("Return sends codepoint 13")
    @MainActor func returnKey() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = keyEvent(keyCode: 36) else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls.count == 1)
        #expect(spy.keyPressCalls[0].codepoint == 13)
    }

    @Test("Tab sends codepoint 9")
    @MainActor func tabKey() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = keyEvent(keyCode: 48) else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls[0].codepoint == 9)
    }

    @Test("Backspace sends codepoint 127")
    @MainActor func backspaceKey() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = keyEvent(keyCode: 51) else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls[0].codepoint == 127)
    }

    @Test("Arrow keys send Kitty codepoints")
    @MainActor func arrowKeys() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        let arrows: [(keyCode: UInt16, expected: UInt32)] = [
            (123, FileTreeNavigationTestConstants.kittyLeftCodepoint),
            (124, FileTreeNavigationTestConstants.kittyRightCodepoint),
            (FileTreeNavigationTestConstants.keyCodeUpArrow, FileTreeNavigationTestConstants.kittyUpCodepoint),
            (FileTreeNavigationTestConstants.keyCodeDownArrow, FileTreeNavigationTestConstants.kittyDownCodepoint),
        ]

        for (keyCode, _) in arrows {
            guard let event = keyEvent(keyCode: keyCode) else { continue }
            view.keyDown(with: event)
        }

        #expect(spy.keyPressCalls.count == 4)
        for (index, (_, expected)) in arrows.enumerated() {
            #expect(spy.keyPressCalls[index].codepoint == expected,
                    "Arrow key at index \(index) should be \(expected)")
        }
    }

    @Test("Down arrow previews eligible file tree selection and still sends key")
    @MainActor func downArrowPreviewsFileTreeSelection() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let entries = [
            keyboardFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            keyboardFileTreeEntry(pathHash: 2, isFocused: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        view.dispatcher.applyForTesting(
            .guiFileTree(
                version: 2,
                treeFlags: FileTreeNavigationTestConstants.visibleFlag |
                    FileTreeNavigationTestConstants.focusedFlag |
                    FileTreeNavigationTestConstants.localNavigationFlag,
                treeState: FileTreeNavigationTestConstants.readyState,
                selectedId: "/project/a",
                treeWidth: 30,
                rootPath: "/project",
                errorReason: "",
                entries: entries
            )
        )

        guard let event = keyEvent(keyCode: FileTreeNavigationTestConstants.keyCodeDownArrow) else { return }
        view.keyDown(with: event)

        #expect(view.dispatcher.guiState.fileTreeState.selectedId == "/project/b")
        #expect(view.dispatcher.guiState.fileTreeState.selectedIndex == 1)
        #expect(spy.keyPressCalls.count == 1)
        #expect(spy.keyPressCalls[0].codepoint == FileTreeNavigationTestConstants.kittyDownCodepoint)
    }

    @Test("k previews eligible file tree selection and still sends key")
    @MainActor func kKeyPreviewsFileTreeSelection() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let entries = [
            keyboardFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            keyboardFileTreeEntry(pathHash: 2, isFocused: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        view.dispatcher.applyForTesting(
            .guiFileTree(
                version: 2,
                treeFlags: FileTreeNavigationTestConstants.visibleFlag |
                    FileTreeNavigationTestConstants.focusedFlag |
                    FileTreeNavigationTestConstants.localNavigationFlag,
                treeState: FileTreeNavigationTestConstants.readyState,
                selectedId: "/project/a",
                treeWidth: 30,
                rootPath: "/project",
                errorReason: "",
                entries: entries
            )
        )

        guard let event = keyEvent(keyCode: FileTreeNavigationTestConstants.keyCodeK, characters: "k", charactersIgnoringModifiers: "k") else { return }
        view.keyDown(with: event)

        #expect(view.dispatcher.guiState.fileTreeState.selectedId == "/project/b")
        #expect(view.dispatcher.guiState.fileTreeState.selectedIndex == 1)
        #expect(spy.keyPressCalls.count == 1)
        #expect(spy.keyPressCalls[0].codepoint == FileTreeNavigationTestConstants.characterKCodepoint)
    }

    @Test("Up arrow previews eligible file tree selection and still sends key")
    @MainActor func upArrowPreviewsFileTreeSelection() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let entries = [
            keyboardFileTreeEntry(pathHash: 1, isSelected: false, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            keyboardFileTreeEntry(pathHash: 2, isSelected: true, isFocused: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        view.dispatcher.applyForTesting(
            .guiFileTree(
                version: 2,
                treeFlags: FileTreeNavigationTestConstants.visibleFlag |
                    FileTreeNavigationTestConstants.focusedFlag |
                    FileTreeNavigationTestConstants.localNavigationFlag,
                treeState: FileTreeNavigationTestConstants.readyState,
                selectedId: "/project/b",
                treeWidth: 30,
                rootPath: "/project",
                errorReason: "",
                entries: entries
            )
        )

        guard let event = keyEvent(keyCode: FileTreeNavigationTestConstants.keyCodeUpArrow) else { return }
        view.keyDown(with: event)

        #expect(view.dispatcher.guiState.fileTreeState.selectedId == "/project/a")
        #expect(view.dispatcher.guiState.fileTreeState.selectedIndex == 0)
        #expect(spy.keyPressCalls.count == 1)
        #expect(spy.keyPressCalls[0].codepoint == FileTreeNavigationTestConstants.kittyUpCodepoint)
    }

    @Test("Home/End/PageUp/PageDown send correct codepoints")
    @MainActor func navigationKeys() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        let keys: [(keyCode: UInt16, expected: UInt32)] = [
            (115, 57360), // Home
            (119, 57361), // End
            (116, 57362), // PageUp
            (121, 57363), // PageDown
        ]

        for (keyCode, _) in keys {
            guard let event = keyEvent(keyCode: keyCode) else { continue }
            view.keyDown(with: event)
        }

        #expect(spy.keyPressCalls.count == 4)
        for (index, (_, expected)) in keys.enumerated() {
            #expect(spy.keyPressCalls[index].codepoint == expected)
        }
    }

    @Test("Forward Delete sends codepoint 57376")
    @MainActor func forwardDelete() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = keyEvent(keyCode: 117) else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls[0].codepoint == 57376)
    }

    @Test("composition editing and candidate keys reach the input method without BEAM fallthrough")
    @MainActor func compositionKeysRouteToInputMethod() throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))
        var handledKeyCodes: [UInt16] = []
        view.inputMethodEventHandlerForTesting = { event in
            handledKeyCodes.append(event.keyCode)
            return event.keyCode != 51
        }
        view.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        let keyCodes: [UInt16] = [51, 117, 123, 124, 125, 126, 116, 121, 48, 36]
        for keyCode in keyCodes {
            view.keyDown(with: try #require(keyEvent(keyCode: keyCode)))
        }

        #expect(handledKeyCodes == keyCodes)
        #expect(spy.keyPressCalls.isEmpty)
        #expect(view.hasMarkedText())
    }

    @Test("input method confirmation commits resolved text exactly once")
    @MainActor func compositionConfirmationCommitsOnce() throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))
        view.setMarkedText(
            "にほん",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        view.inputMethodEventHandlerForTesting = { event in
            guard event.keyCode == 36 else { return false }
            view.insertText(
                "日本",
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            return true
        }

        view.keyDown(with: try #require(keyEvent(keyCode: 36)))

        #expect(spy.keyPressCalls.map(\.codepoint) == "日本".unicodeScalars.map(\.value))
        #expect(view.hasMarkedText() == false)
    }

    @Test("child composition commits one semantic action to its exact peek composer")
    @MainActor func peekCompositionCommitsToExactChild() throws {
        let spy = SpyEncoder()
        let gui = GUIState()
        let view = try #require(makeRequiredView(spy: spy, guiState: gui))
        let rect = Wire.SubagentPeek.Rect(row: 0, col: 0, width: 40, height: 24)
        let sibling = Wire.SubagentPeek.Sibling(token: "exact-child", title: "Child", state: 1)
        let pane = Wire.SubagentPeek.Pane(
            windowID: 8, parentRect: rect, peekRect: rect, token: sibling.token,
            parent: "Parent", title: sibling.title, state: 1, elapsed: "1s",
            index: 1, siblings: [sibling], brief: "Inspect", result: "", prompt: "",
            cursorRow: 0, cursorColumn: 0, flags: 3, notice: ""
        )
        gui.subagentPeekState.publish(metadata: .init(parentWindowID: 7, steps: [], pane: pane), transcript: nil)
        let notFound = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: notFound)
        view.insertText("日本", replacementRange: notFound)

        #expect(spy.keyPressCalls.isEmpty)
        #expect(spy.actions.contains(.subagentPeek(.insertText, windowID: 8, displayed: "exact-child", target: "日本", row: 0, column: 0)))
        #expect(view.hasMarkedText() == false)
    }

    @Test("composer Escape and ordinary typing reach the BEAM in key order, even before a new frame")
    @MainActor func parentComposerKeysFollowModalDispatch() throws {
        let spy = SpyEncoder()
        let gui = GUIState()
        let view = try #require(makeRequiredView(spy: spy, guiState: gui))
        gui.agentChatState.update(
            visible: true, status: .idle, model: "", thinkingLevel: "", prompt: "draft",
            promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 5, promptMode: .insert,
            promptVisibleRows: 1, promptCompletion: nil, promptPresentation: 201, promptFocused: true
        )
        view.inputMethodEventHandlerForTesting = { [weak view] event in
            view?.insertText(event.characters ?? "", replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }
        let escape = try #require(keyEvent(keyCode: 53))
        let i = try #require(keyEvent(keyCode: 34, characters: "i", charactersIgnoringModifiers: "i"))

        view.keyDown(with: escape)
        view.keyDown(with: i)
        view.keyDown(with: i)

        #expect(spy.keyPressCalls.map(\.codepoint) == [27, 105, 105])
        #expect(!spy.actions.contains { if case .subagentPeek = $0 { true } else { false } })
    }

    @Test("parent composition commits with its displayed draft presentation rather than generic keys")
    @MainActor func parentCompositionCommitsToExactDraft() throws {
        let spy = SpyEncoder()
        let gui = GUIState()
        let view = try #require(makeRequiredView(spy: spy, guiState: gui))
        gui.agentChatState.update(
            visible: true, status: .idle, model: "", thinkingLevel: "", prompt: "",
            promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0, promptMode: .insert,
            promptVisibleRows: 1, promptCompletion: nil, promptPresentation: 201, promptFocused: true
        )
        let notFound = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0), replacementRange: notFound)
        view.insertText("日本", replacementRange: notFound)

        #expect(spy.keyPressCalls.isEmpty)
        #expect(spy.actions.contains(.subagentPeek(.insertText, windowID: 65_534, displayed: "201", target: "日本", row: 0, column: 0)))
    }

    @Test("input method cancellation clears marked text without changing the document")
    @MainActor func compositionCancellationDoesNotCommit() throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))
        view.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        view.inputMethodEventHandlerForTesting = { event in
            guard event.keyCode == 53 else { return false }
            view.setMarkedText(
                "",
                selectedRange: NSRange(location: 0, length: 0),
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            return true
        }

        view.keyDown(with: try #require(keyEvent(keyCode: 53)))

        #expect(spy.keyPressCalls.isEmpty)
        #expect(view.hasMarkedText() == false)
    }

    @Test("focus loss cancels composition and rejects a late commit callback")
    @MainActor func focusLossRejectsLateCompositionCommit() throws {
        let spy = SpyEncoder()
        let mounted = try #require(makeRequiredWindowedView(spy: spy))
        #expect(mounted.window.makeFirstResponder(mounted.view))
        mounted.view.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        #expect(mounted.window.makeFirstResponder(mounted.textField))
        mounted.view.insertText(
            "仮名",
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        #expect(spy.keyPressCalls.isEmpty)
        #expect(mounted.view.hasMarkedText() == false)
    }

    @Test("connection replacement rejects old composition callbacks and admits fresh text")
    @MainActor func connectionReplacementRejectsOldCompositionCommit() throws {
        let oldSpy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: oldSpy))
        view.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let replacementSpy = SpyEncoder()
        view.replaceConnection(encoder: replacementSpy)

        view.insertText(
            "仮名",
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(replacementSpy.keyPressCalls.isEmpty)

        view.inputMethodEventHandlerForTesting = { event in
            view.insertText(
                event.characters ?? "",
                replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            return true
        }
        view.keyDown(with: try #require(keyEvent(
            keyCode: 0,
            characters: "a",
            charactersIgnoringModifiers: "a"
        )))

        #expect(replacementSpy.keyPressCalls.map(\.codepoint) == [UnicodeScalar("a").value])
    }

    // MARK: - Modifier encoding

    @Test("Shift modifier on special key is encoded as bit 0")
    @MainActor func shiftOnSpecialKey() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = keyEvent(keyCode: 53, modifiers: .shift) else { return } // Shift+Escape
        view.keyDown(with: event)

        #expect(spy.keyPressCalls[0].modifiers & 0x01 != 0) // shift bit
    }

    @Test("Control modifier is encoded as bit 1")
    @MainActor func controlModifier() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        // Ctrl+Left arrow
        guard let event = keyEvent(keyCode: 123, modifiers: .control) else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls[0].modifiers & 0x02 != 0) // control bit
    }

    @Test("Option modifier is encoded as bit 2")
    @MainActor func optionModifier() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = keyEvent(keyCode: 123, modifiers: .option) else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls[0].modifiers & 0x04 != 0) // option bit
    }

    @Test("Command modifier is encoded as bit 3")
    @MainActor func commandModifier() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = keyEvent(keyCode: 123, modifiers: .command) else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls[0].modifiers & 0x08 != 0) // command bit
    }

    @Test("System command shortcuts are yielded to AppKit")
    @MainActor func systemCommandShortcutsYield() throws {
        guard let quit = keyEvent(keyCode: 12, modifiers: .command, characters: "q", charactersIgnoringModifiers: "q") else { return }
        guard let paste = keyEvent(keyCode: 9, modifiers: .command, characters: "v", charactersIgnoringModifiers: "v") else { return }
        guard let saveAs = keyEvent(keyCode: 1, modifiers: [.command, .shift], characters: "S", charactersIgnoringModifiers: "s") else { return }
        guard let modifiedQuit = keyEvent(keyCode: 12, modifiers: [.command, .shift], characters: "Q", charactersIgnoringModifiers: "q") else { return }
        guard let back = keyEvent(keyCode: 33, modifiers: .command, characters: "[", charactersIgnoringModifiers: "[") else { return }
        guard let forward = keyEvent(keyCode: 30, modifiers: .command, characters: "]", charactersIgnoringModifiers: "]") else { return }

        #expect(EditorNSView.shouldYieldSystemCommandShortcut(quit))
        // ⌘[ and ⌘] reach the Go menu's Back and Forward (the jump list).
        #expect(EditorNSView.shouldYieldSystemCommandShortcut(back))
        #expect(EditorNSView.shouldYieldSystemCommandShortcut(forward))
        #expect(EditorNSView.shouldYieldSystemCommandShortcut(paste))
        #expect(EditorNSView.shouldYieldSystemCommandShortcut(saveAs))
        #expect(!EditorNSView.shouldYieldSystemCommandShortcut(modifiedQuit))
    }

    // The BEAM binds ⌘S and ⌘Z for terminals that report ⌘. On macOS the menu runs them, so the key itself must
    // never also arrive as a key press, or one press would save or undo twice.
    @Test("⌘S, ⌘Z, ⌘[ and ⌘] go to the menu and never arrive as key presses")
    @MainActor func platformKeysStayMenuCommands() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        let keys: [(UInt16, String)] = [(1, "s"), (6, "z"), (33, "["), (30, "]")]
        for (keyCode, character) in keys {
            guard let event = keyEvent(
                keyCode: keyCode, modifiers: .command, characters: character, charactersIgnoringModifiers: character
            ) else { return }

            #expect(EditorNSView.shouldYieldSystemCommandShortcut(event), "⌘\(character) belongs to the menu")
            #expect(!view.performKeyEquivalent(with: event), "⌘\(character) must be left for the menu")
        }

        #expect(spy.keyPressCalls.isEmpty)
    }

    @Test("native modal scope suspends focus reclamation and restores the editor")
    @MainActor func nativeModalFocusLifecycle() throws {
        let spy = SpyEncoder()
        guard let (view, window, textField) = makeWindowedView(spy: spy) else { return }
        window.makeFirstResponder(textField)

        view.focusPolicy.beginNativeModal()
        view.focusPolicy.pointerReturnedToEditor()
        #expect(window.firstResponder === textField)

        view.focusPolicy.endNativeModalAndRestore()
        #expect(window.firstResponder === view)
    }

    @Test("agent overlay routes key down, repeat, key up, and modifiers exactly once while yielding native input and system shortcuts")
    @MainActor func agentOverlayRoutesCompleteKeySequences() async throws {
        let spy = SpyEncoder()
        guard let (view, window, textField) = makeWindowedView(spy: spy) else { return }
        view.setAgentChatVisible(true)
        #expect(window.makeFirstResponder(view))

        let escape = try #require(keyEvent(keyCode: 53, windowNumber: window.windowNumber))
        let repeatEscape = try #require(keyEvent(keyCode: 53, isRepeat: true, windowNumber: window.windowNumber))
        let spaceDown = try #require(keyEvent(keyCode: 49, characters: " ", charactersIgnoringModifiers: " ", windowNumber: window.windowNumber))
        let spaceUp = try #require(keyEvent(type: .keyUp, keyCode: 49, characters: " ", charactersIgnoringModifiers: " ", windowNumber: window.windowNumber))
        let commandChanged = try #require(keyEvent(type: .flagsChanged, keyCode: 55, modifiers: .command, windowNumber: window.windowNumber, location: NSPoint(x: 40, y: 40)))
        let quit = try #require(keyEvent(keyCode: 12, modifiers: .command, characters: "q", charactersIgnoringModifiers: "q", windowNumber: window.windowNumber))

        #expect(view.focusPolicy.routeAgentOverlayEvent(escape) == nil)
        #expect(view.focusPolicy.routeAgentOverlayEvent(repeatEscape) == nil)
        #expect(view.focusPolicy.routeAgentOverlayEvent(spaceDown) == nil)
        #expect(view.focusPolicy.routeAgentOverlayEvent(spaceUp) == nil)
        #expect(view.focusPolicy.routeAgentOverlayEvent(commandChanged) == nil)
        #expect(view.focusPolicy.routeAgentOverlayEvent(quit) === quit)
        #expect(spy.keyPressCalls.map(\.codepoint) == [27, 27, 0x20])
        #expect(spy.mouseEventCalls.count == 1)

        view.setAgentChatVisible(false)
        await Task.yield()
        await Task.yield()
        #expect(window.firstResponder === view)

        view.setAgentChatVisible(true)
        #expect(window.makeFirstResponder(textField))
        let fieldEditor = try #require(window.firstResponder as? NSTextView)
        let callsBeforeNativeInput = spy.keyPressCalls.count
        #expect(view.focusPolicy.routeAgentOverlayEvent(escape) === escape)
        #expect(window.firstResponder === fieldEditor)
        #expect(spy.keyPressCalls.count == callsBeforeNativeInput)

        view.setAgentChatVisible(false)
        await Task.yield()
        await Task.yield()
        #expect(view.focusPolicy.routeAgentOverlayEvent(escape) === escape)
        #expect(window.firstResponder === fieldEditor)
    }

    @Test("Text input modes treat space as literal")
    func statusModesUsingLiteralSpace() throws {
        #expect(!EditorNSView.statusModeUsesLiteralSpace(statusMode: nil))
        #expect(!EditorNSView.statusModeUsesLiteralSpace(statusMode: .normal))
        #expect(EditorNSView.statusModeUsesLiteralSpace(statusMode: .insert))
        #expect(!EditorNSView.statusModeUsesLiteralSpace(statusMode: .visual))
        #expect(EditorNSView.statusModeUsesLiteralSpace(statusMode: .command))
        #expect(!EditorNSView.statusModeUsesLiteralSpace(statusMode: .operatorPending))
        #expect(EditorNSView.statusModeUsesLiteralSpace(statusMode: .search))
        #expect(EditorNSView.statusModeUsesLiteralSpace(statusMode: .replace))
    }

    @Test("Vim normal insert-entering keys use optimistic text input mode")
    func optimisticTextInputModeKeys() throws {
        let insertKeys: [(String, UInt32)] = [
            ("i", 0x69), ("I", 0x49), ("a", 0x61), ("A", 0x41), ("o", 0x6F),
            ("O", 0x4F), ("s", 0x73), ("S", 0x53), ("C", 0x43), ("R", 0x52)
        ]

        for (key, scalar) in insertKeys {
            #expect(EditorNSView.shouldOptimisticallyEnterTextInputMode(codepoint: scalar, statusMode: .normal, cursorShape: .block), "\(key) should predict text input mode")
        }

        #expect(!EditorNSView.shouldOptimisticallyEnterTextInputMode(codepoint: UnicodeScalar("x").value, statusMode: .normal, cursorShape: .block))
        #expect(!EditorNSView.shouldOptimisticallyEnterTextInputMode(codepoint: UnicodeScalar(" ").value, statusMode: .normal, cursorShape: .block))
        #expect(!EditorNSView.shouldOptimisticallyEnterTextInputMode(codepoint: UnicodeScalar("s").value, statusMode: .normal, cursorShape: .beam))
        #expect(!EditorNSView.shouldOptimisticallyEnterTextInputMode(codepoint: UnicodeScalar("i").value, statusMode: .insert, cursorShape: .beam))
        #expect(!EditorNSView.shouldOptimisticallyEnterTextInputMode(codepoint: UnicodeScalar("i").value, statusMode: nil, cursorShape: .block))
    }

    // MARK: - Space leader chord

    private static let keyCodeSpace: UInt16 = 49
    private static let keyCodeA: UInt16 = 0

    private func spaceEvent(_ type: NSEvent.EventType = .keyDown, isRepeat: Bool = false) throws -> NSEvent {
        try #require(keyEvent(type: type, keyCode: Self.keyCodeSpace, characters: " ", charactersIgnoringModifiers: " ", isRepeat: isRepeat))
    }

    private func letterEvent(_ type: NSEvent.EventType = .keyDown, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        let letter = modifiers.contains(.shift) ? "A" : "a"
        return try #require(keyEvent(type: type, keyCode: Self.keyCodeA, modifiers: modifiers, characters: letter, charactersIgnoringModifiers: "a"))
    }

    private enum SpaceLeaderTraffic: Equatable {
        case space
        case chord(UInt32, UInt8)
        case retract(UInt32, UInt8)
    }

    /// The space-leader actions and typed spaces the view sent, in order.
    private func spaceLeaderTraffic(_ spy: SpyEncoder) -> [SpaceLeaderTraffic] {
        spy.actions.compactMap { action in
            switch action {
            case .spaceLeaderChord(let codepoint, let modifiers): .chord(codepoint, modifiers)
            case .spaceLeaderRetract(let codepoint, let modifiers): .retract(codepoint, modifiers)
            case .keyPress(0x20, 0, _, _): .space
            default: nil
            }
        }
    }

    /// Waits well past the 30ms grace window so a pending SPC has had every chance to become a space.
    private func outlastGraceWindow() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }

    /// Waits until the grace timer has sent the held SPC as a space, so a loaded machine cannot turn a late chord into a clean one.
    private func waitForGraceSpace(_ spy: SpyEncoder) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !spaceLeaderTraffic(spy).contains(.space), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(spaceLeaderTraffic(spy) == [.space])
    }

    @Test("a held SPC chord sends one chord and never the space, whichever key is released first")
    @MainActor func spaceLeaderChordInBothReleaseOrders() async throws {
        for spaceReleasedFirst in [true, false] {
            let spy = SpyEncoder()
            let view = try #require(makeRequiredView(spy: spy))

            view.keyDown(with: try spaceEvent())
            view.keyDown(with: try letterEvent())
            if spaceReleasedFirst {
                view.keyUp(with: try spaceEvent(.keyUp))
                view.keyUp(with: try letterEvent(.keyUp))
            } else {
                view.keyUp(with: try letterEvent(.keyUp))
                view.keyUp(with: try spaceEvent(.keyUp))
            }
            try await outlastGraceWindow()

            #expect(spaceLeaderTraffic(spy) == [.chord(0x61, 0)])
        }
    }

    @Test("a modifier pressed with the chord key travels with the one chord")
    @MainActor func spaceLeaderChordCarriesModifier() async throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))

        view.keyDown(with: try spaceEvent())
        view.keyDown(with: try letterEvent(modifiers: .shift))
        view.keyUp(with: try letterEvent(.keyUp, modifiers: .shift))
        view.keyUp(with: try spaceEvent(.keyUp))
        try await outlastGraceWindow()

        #expect(spaceLeaderTraffic(spy) == [.chord(0x41, 0x01)])
    }

    @Test("a SPC tap types exactly one space")
    @MainActor func spaceLeaderTapTypesOneSpace() async throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))

        view.keyDown(with: try spaceEvent())
        view.keyUp(with: try spaceEvent(.keyUp))
        try await outlastGraceWindow()

        #expect(spaceLeaderTraffic(spy) == [.space])
    }

    @Test("a SPC held past the grace window and released alone types exactly one space")
    @MainActor func spaceLeaderHeldAloneTypesOneSpace() async throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))

        view.keyDown(with: try spaceEvent())
        try await outlastGraceWindow()
        view.keyUp(with: try spaceEvent(.keyUp))
        try await outlastGraceWindow()

        #expect(spaceLeaderTraffic(spy) == [.space])
    }

    @Test("a key pressed after the grace window retracts the sent space instead of sending a second one")
    @MainActor func spaceLeaderLateChordRetracts() async throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))

        view.keyDown(with: try spaceEvent())
        try await waitForGraceSpace(spy)
        view.keyDown(with: try letterEvent())
        view.keyUp(with: try spaceEvent(.keyUp))

        #expect(spaceLeaderTraffic(spy) == [.space, .retract(0x61, 0)])
    }

    @Test("auto-repeat while SPC is held types spaces and never opens the leader")
    @MainActor func spaceLeaderRepeatTypesSpaces() async throws {
        let spy = SpyEncoder()
        let view = try #require(makeRequiredView(spy: spy))

        view.keyDown(with: try spaceEvent())
        try await outlastGraceWindow()
        view.keyDown(with: try spaceEvent(isRepeat: true))
        view.keyDown(with: try spaceEvent(isRepeat: true))
        view.keyDown(with: try letterEvent())
        view.keyUp(with: try spaceEvent(.keyUp))

        #expect(spaceLeaderTraffic(spy) == [.space, .space, .space])
    }

    // MARK: - Control key bypass

    @Test("Ctrl+A sends character codepoint with control modifier")
    @MainActor func ctrlA() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        // Ctrl+A: keyCode 0, charactersIgnoringModifiers "a"
        guard let event = keyEvent(keyCode: 0, modifiers: .control,
                                   characters: "\u{01}",
                                   charactersIgnoringModifiers: "a") else { return }
        view.keyDown(with: event)

        #expect(spy.keyPressCalls.count == 1)
        // Ctrl+A sends 'a' with control modifier (shift stripped)
        #expect(spy.keyPressCalls[0].codepoint == UnicodeScalar("a").value)
        #expect(spy.keyPressCalls[0].modifiers & 0x02 != 0) // control bit set
    }

    // MARK: - Function keys

    @Test("F1-F4 send correct Kitty codepoints")
    @MainActor func functionKeys() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        let fkeys: [(keyCode: UInt16, expected: UInt32)] = [
            (122, 57364), // F1
            (120, 57365), // F2
            (99, 57366),  // F3
            (118, 57367), // F4
        ]

        for (keyCode, _) in fkeys {
            guard let event = keyEvent(keyCode: keyCode) else { continue }
            view.keyDown(with: event)
        }

        #expect(spy.keyPressCalls.count == 4)
        for (index, (_, expected)) in fkeys.enumerated() {
            #expect(spy.keyPressCalls[index].codepoint == expected)
        }
    }
}

private func keyboardFileTreeEntry(
    pathHash: UInt32,
    isSelected: Bool = false,
    isFocused: Bool = false,
    id: String,
    path: String,
    name: String,
    relPath: String
) -> Wire.FileTreeEntry {
    Wire.FileTreeEntry(
        pathHash: pathHash,
        id: id,
        path: path,
        isDir: false,
        isExpanded: false,
        isSelected: isSelected,
        isFocused: isFocused,
        isActive: false,
        isDirty: false,
        isEditing: false,
        isLastChild: false,
        depth: 0,
        gitStatus: 0,
        diagnosticErrorCount: 0,
        diagnosticWarningCount: 0,
        diagnosticInfoCount: 0,
        diagnosticHintCount: 0,
        guides: [],
        icon: "",
        iconColorR: 0x6D,
        iconColorG: 0x80,
        iconColorB: 0x86,
        name: name,
        relPath: relPath,
        editingType: 0xFF,
        editingText: ""
    )
}
