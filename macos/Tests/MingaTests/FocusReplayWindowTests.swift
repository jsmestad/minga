import AppKit
import Foundation
import SwiftUI
import Testing
import MingaProtocol
import MingaUI

/// Uses production ContentView, EditorNSView and all three registered native
/// fields. No accessibility permission, signed release app or synthetic fields.
@Suite("Focus corpus in a production window", .serialized)
@MainActor
struct FocusReplayWindowTests {
    @Test("focus scenarios are enumerated for both consumers")
    func corpusIsEnumerated() {
        let entries = ConformanceTranscriptTests.loadIndex().filter { $0.category == "focus" && $0.go }
        #expect(Set(entries.map(\.name)) == [
            "picker_open_close", "search_open_close", "rename_confirm", "rename_cancel",
            "agent_toggle", "reattach_keyframe", "hover_and_empty"
        ])
        #expect(entries.allSatisfy { $0.swift && $0.go })
    }

    @Test("same shared frames establish responder and AX identity", arguments: conformanceSwiftEntries.filter { $0.category == "focus" && $0.go })
    func replay(_ entry: ConformanceIndexEntry) async throws {
        let application = try await FocusTestApplicationScope(entry.name)
        defer { application.close() }
        var context = try FocusReplayWindowContext()
        defer { context.close() }
        try await context.waitUntilAttached()

        for (index, step) in try ConformanceTranscriptTests.loadSteps(entry.file).enumerated() {
            if step["reset_frontend"] as? Bool == true {
                context.close()
                context = try FocusReplayWindowContext()
                #expect(context.gui.focusOwnerState.decodedOwner == nil)
                #expect(context.editor.focusPolicy.decodedOwner == nil)
                try await context.waitUntilAttached()
            }
            let gui = context.gui
            let dispatcher = context.dispatcher
            let editor = context.editor
            let host = context.host
            let window = context.window
            let encoded = try #require(step["payload_base64"] as? String)
            let payload = try #require(Data(base64Encoded: encoded))
            dispatcher.dispatch(try decodeFrame(from: payload))
            let snapshot = try #require(dispatcher.committedEditorSnapshot)
            dispatcher.promoteVisibleEditorSnapshot(snapshot)
            if !context.firstFrameRendered {
                context.firstFrameRendered = true
                editor.focusPolicy.firstFrameDidRender()
                // MingaApp requests presentation focus after dismissing its first-frame overlay.
                // Reproduce that startup event once after attachment, rather than repairing focus while polling.
                let requested = editor.focusPolicy.requestPresentationFocus()
                print("[Focus \(entry.name) step \(index)] presentationRequested=\(requested) \(application.diagnostics)")
            }
            let expect = try #require(step["expect"] as? [String: Any])
            let target = try #require(expect["focus_target"] as? [String: Any])
            ConformanceTranscriptTests.assertFocusTarget(expect, gui: gui, index: index, name: entry.name)
            let kind = try #require(target["responder"] as? String)
            let observation = "\(entry.name) step \(index)"
            let responder = try await settle(kind: kind, editor: editor, host: host, window: window, application: application, observation: "\(observation) committed")
            try assertIdentity(responder, kind: kind, editor: editor, window: window, observation: "\(observation) committed")

            // Explicit lifecycle replay is separate from observing the frame's
            // production registration/update hooks establish focus above.
            editor.focusPolicy.beginNativeModal()
            editor.focusPolicy.beginNativeModal()
            window.endEditing(for: responder)
            try #require(window.makeFirstResponder(nil))
            editor.focusPolicy.pointerReturnedToEditor()
            #expect(!hasFocus(responder, in: window))
            editor.focusPolicy.endNativeModalAndRestore()
            #expect(!hasFocus(responder, in: window), "Nested modal must still suspend application")
            editor.focusPolicy.endNativeModalAndRestore()
            editor.focusPolicy.windowDidBecomeKey()
            editor.focusPolicy.pointerReturnedToEditor()
            editor.focusPolicy.fileDropDidComplete()
            _ = try await settle(kind: kind, editor: editor, host: host, window: window, application: application, observation: "\(observation) restored")
            try assertIdentity(responder, kind: kind, editor: editor, window: window, observation: "\(observation) restored")
        }
    }

    enum CoveredDrawer: CaseIterable, Sendable {
        case tasks, diagnostics, quickfix
    }

    @Test("A switcher commit mounts one query above the modeline and restores the covered reading position",
          arguments: CoveredDrawer.allCases)
    func switcherDrawerFocusAndPlacement(_ covered: CoveredDrawer) async throws {
        let application = try await FocusTestApplicationScope("switcher_drawer_\(covered)")
        defer { application.close() }
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let context = try FocusReplayWindowContext()
        defer { context.close() }
        try await context.waitUntilAttached()
        let dispatcher = context.dispatcher
        let editor = context.editor
        let window = context.window
        let host = context.host

        // Start with the same real editor keyframe the shared focus corpus uses.
        let steps = try ConformanceTranscriptTests.loadSteps("focus/picker_open_close.json")
        let initial = try #require(steps.first?["payload_base64"] as? String)
        dispatcher.dispatch(try decodeFrame(from: #require(Data(base64Encoded: initial))))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        editor.focusPolicy.firstFrameDidRender()
        _ = editor.focusPolicy.requestPresentationFocus()

        let title: String
        let hidden: RenderCommand
        switch covered {
        case .tasks:
            title = "Minga Tasks"
            hidden = .guiTasksDrawer(.hidden)
            context.gui.tasksDrawerState.resizePresentation(to: 0.6)
        case .diagnostics:
            title = "Diagnostics"
            hidden = .guiDiagnosticsDrawer(.hidden)
        case .quickfix:
            title = "Quickfix"
            hidden = .guiQuickfixDrawer(.hidden)
        }
        func drawerCommand(selected: Int) -> RenderCommand {
            switch covered {
            case .tasks:
                return .guiTasksDrawer(.init(
                    visible: true, focused: true, name: "*minga-tasks*", title: title, note: "",
                    counts: [(.working, 80)], hints: [],
                    rows: (1...80).map { index in
                        .init(id: "task-\(index)", depth: 0, isLastChild: false, isSelected: index == selected,
                              state: .working, title: "Task \(index)", words: "Working",
                              age: "1m", detail: [], actions: [])
                    }
                ))
            case .diagnostics:
                return .guiDiagnosticsDrawer(.init(
                    offer: 41, focused: true, selectedID: UInt64(selected), title: title,
                    hints: [], empty: nil, replaceRows: true,
                    rows: (1...80).map { index in
                        .init(id: UInt64(index), severity: 1, message: "Diagnostic \(index)",
                              location: "\(index):1", producer: "test")
                    }
                ))
            case .quickfix:
                return .guiQuickfixDrawer(.init(
                    offer: 42, focused: true, selectedID: UInt32(selected), currentID: 1, title: title,
                    hints: [], replaceRows: true,
                    rows: (1...80).map { index in
                        .init(id: UInt32(index), location: "file.txt:\(index)", text: "Match \(index)")
                    }
                ))
            }
        }
        func selectedID() -> Int? {
            switch covered {
            case .tasks:
                return context.gui.tasksDrawerState.drawer.rows.firstIndex(where: \.isSelected).map { $0 + 1 }
            case .diagnostics: return Int(context.gui.diagnosticsDrawerState.drawer.selectedID)
            case .quickfix: return Int(context.gui.quickfixDrawerState.drawer.selectedID)
            }
        }
        let editorOwner = Wire.FocusOwner(responder: 0, surface: 0, windowID: 1, generation: 0)
        let pickerOwner = Wire.FocusOwner(responder: 1, surface: 8, windowID: 1, generation: 3)
        func commit(_ sequence: UInt32, _ commands: [RenderCommand]) throws {
            dispatcher.dispatch(.beginFrame(frameSeq: sequence, baseFrameSeq: sequence - 1, generation: 1))
            for command in commands { dispatcher.dispatch(command) }
            dispatcher.dispatch(.commitFrame(frameSeq: sequence, seq: 0))
            dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        }
        func settlePart(_ name: String, text: String? = nil) async throws -> AnatomyPartFrame {
            for _ in 0..<100 {
                if let part = recorder.frames.first(where: { $0.name == name && (text == nil || $0.text == text) }) {
                    return part
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try #require(recorder.frames.first { $0.name == name && (text == nil || $0.text == text) })
        }
        func scrollView(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               document.bounds.height > scroll.contentView.bounds.height { return scroll }
            return view.subviews.lazy.compactMap { scrollView(in: $0) }.first
        }
        func distance(_ scroll: NSScrollView) -> CGFloat {
            scroll.contentView.bounds.origin.y + scroll.contentInsets.top
        }
        func settleScroll(where predicate: (NSScrollView) -> Bool) async throws -> NSScrollView {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if let scroll = scrollView(in: host), predicate(scroll) { return scroll }
                try await Task.sleep(for: .milliseconds(10))
            }
            let scroll = try #require(scrollView(in: host), "The mounted drawer must have a native scroll view")
            try #require(predicate(scroll), "Drawer scroll did not settle: offset=\(distance(scroll))")
            return scroll
        }
        // A mounted scroll view can first expose the selected row before the
        // programmatic reveal and its native layout finish. Wait for the actual
        // clip and document geometry to agree across presented layout turns.
        func settledAt(_ predicate: (NSScrollView) -> Bool) async throws -> NSScrollView {
            var previous: (CGRect, CGSize)?
            var stable = 0
            return try await settleScroll { scroll in
                let clip = scroll.contentView.bounds
                let document = scroll.documentView?.bounds.size ?? .zero
                if predicate(scroll), previous?.0 == clip, previous?.1 == document {
                    stable += 1
                } else {
                    stable = 0
                }
                previous = (clip, document)
                return stable >= 2
            }
        }
        func wheelTo(_ offset: CGFloat, from scroll: NSScrollView) async throws {
            let delta = Int32((offset - distance(scroll)).rounded())
            try #require(delta != 0)
            let wheel = try #require(CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -delta, wheel2: 0, wheel3: 0
            ))
            scroll.scrollWheel(with: try #require(NSEvent(cgEvent: wheel)))
            _ = try await settleScroll { abs(distance($0) - offset) <= 0.5 }
        }

        func rowTitle(_ index: Int) -> String {
            switch covered {
            case .tasks: "Task \(index)"
            case .diagnostics: "Diagnostic \(index)"
            case .quickfix: "file.txt:\(index)"
            }
        }
        func waitForVisibleRow(_ index: Int, in drawer: AnatomyPartFrame) async throws {
            let rowTitle = rowTitle(index)
            func isVisible() -> Bool {
                recorder.frames.contains {
                    $0.name == "listRow.title" && $0.text == rowTitle && drawer.frame.contains($0.frame)
                }
            }
            for _ in 0..<100 {
                if isVisible() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(isVisible(), "\(rowTitle) did not appear inside the drawer")
        }

        try commit(2, [drawerCommand(selected: 25), .guiFocusOwner(editorOwner)])
        _ = try await settlePart("drawer.title", text: title)
        let originalDrawer = try await settlePart("drawer")
        _ = try await settlePart("listRow.selection", text: rowTitle(25))
        let originalScroll = try await settledAt { distance($0) > 0 }
        try await waitForVisibleRow(25, in: originalDrawer)
        // Move the real clip view by wheel, not by selecting another task or result.
        // A non-row-aligned offset detects restorations that remember only the first row.
        let readingOffset: CGFloat = 917
        try await wheelTo(readingOffset, from: originalScroll)
        #expect(selectedID() == 25)
        // Let the scrolled row layout and geometry observation complete before the cover commit.
        try await waitForVisibleRow(40, in: originalDrawer)

        let items: [Wire.PickerItem] = [
            .init(iconColor: 0, flags: 0, label: "settings.txt", description: "apps/api/config", annotation: "unsaved",
                  matchPositions: [], activationID: 17, group: "Changed"),
            .init(iconColor: 0, flags: 0, label: "settings.txt", description: "apps/web/config", annotation: "2 min",
                  matchPositions: [], activationID: 82, group: "Recent")
        ]
        func switcher(query: String, selected: UInt16) -> RenderCommand {
            .guiPicker(visible: true, selectedIndex: selected, filteredCount: 2, totalCount: 2, title: "Find file",
                       query: query, hasPreview: false, items: items, modePrefix: "", loadStatus: .ready,
                       queryGeneration: 3, acknowledgedQueryEditSeq: 0, activationGeneration: 7,
                       hints: [.init(keys: "⌃T", word: "pin")], presentation: .switcher)
        }
        try commit(3, [hidden, switcher(query: "", selected: 1), .guiFocusOwner(pickerOwner)])
        let field = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                                     application: application, observation: "switcher opened")
        let switcherTitle = try await settlePart("drawer.title", text: "Find file ›")
        let drawer = try await settlePart("drawer")
        let modeline = try await settlePart("modeline")
        let web = try await settlePart("listRow.meta", text: "apps/web/config")
        #expect(abs(drawer.frame.maxY - modeline.frame.minY) <= 2)
        #expect(drawer.frame.contains(switcherTitle.frame))
        #expect(drawer.frame.contains(web.frame))
        #expect(editor.convert(editor.bounds, to: nil).minY >= drawer.frame.height + modeline.frame.height - 2)
        if covered == .tasks {
            #expect(drawer.frame.height < originalDrawer.frame.height)
        }
        #expect(recorder.frames.filter { $0.name == "drawer.title" }.compactMap(\.text) == ["Find file ›"])
        #expect(nativeFields(in: host).filter { $0.accessibilityIdentifier() == "minga.picker.query" }.count == 1)

        // A new query commit changes rows in place, rather than remounting a second field or taking editor focus.
        try commit(4, [switcher(query: "settings", selected: 1), .guiFocusOwner(pickerOwner)])
        let updated = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                                       application: application, observation: "switcher query changed")
        #expect(updated === field)
        #expect(context.gui.pickerState.items[1].activation.activationID == 82)

        // Escape's commit uncovers the identical list, selection, local reading position and height.
        try commit(5, [
            .guiPicker(visible: false, selectedIndex: 0, filteredCount: 0, totalCount: 0, title: "", query: "",
                       hasPreview: false, items: [], modePrefix: "", loadStatus: .ready,
                       queryGeneration: 0, acknowledgedQueryEditSeq: 0, activationGeneration: 0),
            drawerCommand(selected: 25),
            .guiFocusOwner(editorOwner)
        ])
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "switcher dismissed")
        _ = try await settlePart("drawer.title", text: title)
        let restoredScroll = try await settledAt { abs(distance($0) - readingOffset) <= 0.5 }
        let restoredDrawer = try await settlePart("drawer")
        #expect(abs(restoredDrawer.frame.height - originalDrawer.frame.height) <= 2)
        #expect(selectedID() == 25)
        try await waitForVisibleRow(40, in: restoredDrawer)
        #expect(nativeFields(in: host).allSatisfy { $0.accessibilityIdentifier() != "minga.picker.query" })

        // Reproduce the actual wheel-then-selection path. The BEAM changes its
        // selection to a fully visible row, so the native geometry need not change.
        let selectionReadingOffset: CGFloat = 941
        try await wheelTo(selectionReadingOffset, from: restoredScroll)
        try await waitForVisibleRow(42, in: restoredDrawer)
        try commit(6, [drawerCommand(selected: 42), .guiFocusOwner(editorOwner)])
        _ = try await settlePart("listRow.selection", text: rowTitle(42))
        _ = try await settleScroll { abs(distance($0) - selectionReadingOffset) <= 0.5 }
        #expect(selectedID() == 42)
        try commit(7, [hidden, switcher(query: "", selected: 1), .guiFocusOwner(pickerOwner)])
        _ = try await settle(kind: "picker_query", editor: editor, host: host, window: window,
                             application: application, observation: "switcher covers visible selection")
        try commit(8, [
            .guiPicker(visible: false, selectedIndex: 0, filteredCount: 0, totalCount: 0, title: "", query: "",
                       hasPreview: false, items: [], modePrefix: "", loadStatus: .ready,
                       queryGeneration: 0, acknowledgedQueryEditSeq: 0, activationGeneration: 0),
            drawerCommand(selected: 42),
            .guiFocusOwner(editorOwner)
        ])
        _ = try await settle(kind: "editor_view", editor: editor, host: host, window: window,
                             application: application, observation: "switcher restores visible selection")
        _ = try await settlePart("listRow.selection", text: rowTitle(42))
        _ = try await settleScroll { abs(distance($0) - selectionReadingOffset) <= 0.5 }
        #expect(selectedID() == 42)

        // A subsequent committed selection still takes precedence over the local reading position.
        try commit(9, [drawerCommand(selected: 80), .guiFocusOwner(editorOwner)])
        _ = try await settleScroll { distance($0) > selectionReadingOffset + 300 }
        #expect(selectedID() == 80)
    }

    private func settle(
        kind: String, editor: EditorNSView, host: NSView, window: NSWindow,
        application: FocusTestApplicationScope, observation: String
    ) async throws -> NSView {
        for iteration in 0..<100 {
            if NSApp.isActive, window.isKeyWindow,
               let target = responder(kind: kind, editor: editor, host: host),
               target.window === window, hasFocus(target, in: window), hasPublishedAXIdentity(target, editor: editor) {
                print("[Focus settled] \(observation) responder=\(kind) iteration=\(iteration)")
                return target
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let target = try #require(responder(kind: kind, editor: editor, host: host), "Production field did not register: \(kind)")
        try #require(
            NSApp.isActive && window.isKeyWindow,
            "Production replay requires active/key presentation; visible=\(window.isVisible) canBecomeKey=\(window.canBecomeKey): \(application.diagnostics)"
        )
        try #require(target.window === window, "Committed responder must belong to the replay window")
        try #require(
            hasFocus(target, in: window),
            "Committed responder not focused: \(kind); attached=\(editor.window === window) visible=\(window.isVisible) key=\(window.isKeyWindow) active=\(NSApp.isActive) pending=\(editor.focusPolicy.pendingOwnerApply) firstResponder=\(String(describing: window.firstResponder))"
        )
        return target
    }

    private func responder(kind: String, editor: EditorNSView, host: NSView) -> NSView? {
        if kind == "editor_view" { return editor }
        let identifiers = ["picker_query": "minga.picker.query", "search_query": "minga.search.query", "inline_edit": "minga.file-tree.inline-edit"]
        guard let identifier = identifiers[kind] else { return nil }
        return nativeFields(in: host).first { $0.accessibilityIdentifier() == identifier }
    }

    private func nativeFields(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { nativeFields(in: $0) }
    }

    private func hasFocus(_ target: NSView, in window: NSWindow) -> Bool {
        if window.firstResponder === target { return true }
        guard let field = target as? NSTextField, let fieldEditor = field.currentEditor() else { return false }
        return window.firstResponder === fieldEditor
    }

    private func applicationAXFocus() -> AnyObject? {
        let selector = NSSelectorFromString("accessibilityFocusedUIElement")
        guard NSApp.responds(to: selector) else { return nil }
        return NSApp.perform(selector)?.takeUnretainedValue()
    }

    private func nativeAXIdentityMatches(_ focused: AnyObject?, field: NSTextField) -> Bool {
        guard let cell = field.cell else { return false }
        return cell.controlView === field && focused === cell
    }

    private func hasPublishedAXIdentity(_ target: NSView, editor: EditorNSView) -> Bool {
        guard let field = target as? NSTextField else {
            guard target === editor,
                  let pane = editor.accessibilityChildren()?.first(where: { $0 is EditorPaneAccessibilityElement }) as? EditorPaneAccessibilityElement else { return false }
            return editor.accessibilityFocusedUIElement as? EditorPaneAccessibilityElement === pane
        }
        guard field.currentEditor() != nil else { return false }
        return editor.accessibilityFocusedUIElement == nil
            && nativeAXIdentityMatches(applicationAXFocus(), field: field)
    }

    private func describeAXObject(_ object: AnyObject?) -> String {
        guard let object else { return "nil" }
        return "\(String(reflecting: type(of: object))) \(ObjectIdentifier(object)): \(String(describing: object))"
    }

    private func assertIdentity(_ target: NSView, kind: String, editor: EditorNSView, window: NSWindow, observation: String) throws {
        try #require(NSApp.isActive && window.isKeyWindow, "AX identity requires the actual active key window")
        try #require(target.window === window)
        #expect(hasFocus(target, in: window), "First responder must belong to \(kind)")
        if target === editor {
            let pane = try #require(editor.accessibilityChildren()?.first(where: { $0 is EditorPaneAccessibilityElement }) as? EditorPaneAccessibilityElement)
            #expect(editor.accessibilityFocusedUIElement as? EditorPaneAccessibilityElement === pane)
        } else {
            let field = try #require(target as? NSTextField)
            let fieldEditor = try #require(field.currentEditor())
            let cell = try #require(field.cell)
            #expect(cell.controlView === field, "\(observation): the AX cell must belong to the expected production field")
            #expect(window.firstResponder === fieldEditor)
            #expect(editor.accessibilityFocusedUIElement == nil)
            let selector = NSSelectorFromString("accessibilityFocusedUIElement")
            try #require(NSApp.responds(to: selector))
            let focused = applicationAXFocus()
            #expect(nativeAXIdentityMatches(focused, field: field),
                    "\(observation): AX focus=\(describeAXObject(focused)) must be cell=\(describeAXObject(cell)) owned by production field=\(describeAXObject(field)); cellControlView=\(describeAXObject(cell.controlView)); fieldEditor=\(describeAXObject(fieldEditor))")
        }
        print("[Focus identity] responder=\(kind) fieldID=\(target.accessibilityIdentifier() ?? "-") active=\(NSApp.isActive) key=\(window.isKeyWindow) owner=\(String(describing: editor.focusPolicy.decodedOwner)) firstResponder=\(String(describing: window.firstResponder))")
    }
}

/// One native consumer lifetime. Reattach replaces this entire context before
/// dispatching the keyframe, so no model, registration or responder survives.
@MainActor
private final class FocusReplayWindowContext {
    let gui: GUIState
    let dispatcher: CommandDispatcher
    let editor: EditorNSView
    let host: NSView
    let window: NSWindow
    var firstFrameRendered = false

    init() throws {
        _ = NSApplication.shared
        let gui = GUIState()
        let bridge = FocusReplayBridge()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui, applicationEffectSink: { effect in
            switch effect {
            case .focusOwnerChanged(let owner): bridge.editor?.focusPolicy.focusOwnerDidChange(owner)
            case .agentChatVisibilityChanged(let visible): bridge.editor?.setAgentChatVisible(visible)
            default: break
            }
        })
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        let renderer = try #require(CoreTextMetalRenderer(factories: factories))
        renderer.setupRenderers(fontManager: font)
        let encoder = ClosureOutboundActionEncoder { _ in .accepted }
        let editor = EditorNSView(encoder: encoder, dispatcher: dispatcher, coreTextRenderer: renderer, fontManager: font)
        editor.editorInput = gui.editorInput
        bridge.editor = editor
        let root = ContentView(
            gui: gui, encoder: { encoder }, editorGeometry: { .preview }, chrome: .preview,
            onAgentChatVisibleChange: { editor.setAgentChatVisible($0) }
        ) { FocusReplayEditorSurface(editor: editor) }
            .environment(\.editorFocusPolicy, editor.focusPolicy)
            .focusable(false)
        let host = NSHostingView(rootView: root)
        let rect = NSRect(x: 0, y: 0, width: 900, height: 650)
        host.frame = rect
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        self.gui = gui
        self.dispatcher = dispatcher
        self.editor = editor
        self.host = host
        self.window = window
    }

    /// Production cannot receive a frame until the mounted EditorNSView has supplied its ready dimensions.
    /// NSHostingView mounts asynchronously in this standalone test window, so observe that prerequisite without laying out the hierarchy or invoking focus policy from the polling loop.
    func waitUntilAttached() async throws {
        for _ in 0..<100 {
            if editor.window === window, editor.bounds.width > 0, editor.bounds.height > 0 {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(editor.window === window, "Production EditorNSView did not attach before the first frame")
        try #require(editor.bounds.width > 0 && editor.bounds.height > 0, "Production EditorNSView has no ready dimensions")
    }

    func close() {
        editor.focusPolicy.detach()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
    }
}

@MainActor
private final class FocusReplayBridge {
    weak var editor: EditorNSView?
}

private struct FocusReplayEditorSurface: NSViewRepresentable {
    let editor: EditorNSView
    func makeNSView(context: Context) -> EditorNSView { editor }
    func updateNSView(_ nsView: EditorNSView, context: Context) { nsView.swiftUIUpdateDidOccur() }
}
