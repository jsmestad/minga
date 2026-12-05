import AppKit
import Foundation
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing

@Suite("Native task Review pane", .serialized)
@MainActor
struct TaskReviewPaneTests {
    private typealias Node = Wire.TaskReview.Node
    private typealias Field = Wire.TaskReview.Field

    @Test("Semantic decode preserves the exact UTF-8 field range, command availability, and offer")
    func decodeReview() throws {
        var payload = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.bigEndian) { payload.append(contentsOf: $0) } }
        func string16(_ text: String) { append(UInt16(text.utf8.count)); payload.append(contentsOf: text.utf8) }
        func string32(_ text: String) { append(UInt32(text.utf8.count)); payload.append(contentsOf: text.utf8) }
        append(UInt16(7)); append(UInt64(0x0102030405060708)); append(UInt64(99))
        append(UInt32.max); append(UInt32(0)); append(UInt8(1)); append(UInt32(1))
        string16("act:keep"); string16(""); append(UInt8(1)); append(UInt32(0xFFFFFFF1)); append(UInt8(0)); append(UInt16(1))
        append(UInt8(9)); append(UInt8(0)); append(UInt8(4)); append(UInt32(3)); append(UInt32(5)); string32("é")
        var framed = Data([OP_GUI_TASK_REVIEW])
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { framed.append(contentsOf: $0) }
        framed.append(payload)
        let decoded = try decodeFrame(from: framed)
        guard case .guiTaskReview(let review) = decoded.commands.first?.command else {
            Issue.record("Expected Review projection")
            return
        }
        #expect(review.windowID == 7)
        #expect(review.generation == 0x0102030405060708)
        #expect(review.offer == 99)
        #expect(review.selectedLine == nil)
        #expect(review.nodes.first?.line == 0xFFFFFFF1)
        #expect(review.nodes.first?.fields == [.init(role: .keepKey, state: 0, action: 4, firstByte: 3, lastByte: 5, text: "é")])
        #expect(throws: ProtocolDecodeError.self) { try decodeFrame(from: framed.dropLast()) }
    }

    @Test("Metadata retains resident nodes and folds read committed visual ranks, not the list index")
    func residentRows() throws {
        let original = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        let folded = try #require(Wire.TaskReviewDocument(update: update(offer: 102, selected: nil, closed: [0], replace: false), previous: original))
        #expect(folded.nodes == original.nodes)
        #expect(folded.pinned.map(\.line) == [0xFFFFFFF0, 0xFFFFFFF1])
        #expect(folded.selectedLine == nil)
        #expect(Wire.TaskReviewDocument(update: update(generation: 2, replace: false), previous: original) == nil)
        let hidden = try #require(HiddenRowRanges(ranges: [(startRow: 1, rowCount: 1)]))
        let content = try windowContent(anchor: 0, hidden: hidden, resident: true)
        let pane = TaskReviewPane(document: folded, content: content)
        #expect(pane.bodyRows(capacity: 2).map { $0.node.line } == [0, 2])
        #expect(pane.bodyRows(capacity: 2).map(\.viewportRow) == [0, 1])
        let scrolled = TaskReviewPane(document: folded, content: try windowContent(anchor: 2, hidden: hidden, resident: true))
        #expect(scrolled.bodyRows(capacity: 2).map { $0.node.line } == [2])
        #expect(scrolled.bodyRows(capacity: 2).first?.viewportRow == 0)
        #expect(pane.selectedFileID == "file:a")
    }

    @Test("Native fitting reserves header and toolbar once, independent of editor pitch")
    func fitAndRanges() throws {
        let fit = TaskReviewFit(size: CGSize(width: 264, height: 121), headerRows: 2, columnWidth: 8)
        #expect(fit.columns == 30)
        #expect(fit.rows == 3)
        #expect(TaskReviewFit(size: CGSize(width: 264, height: 119), headerRows: 2, columnWidth: 8).rows == 2)
        let row = TaskReviewBodyRow(node: update().nodes[2], logicalText: "aé中", viewportRow: 0)
        #expect(row.byteRange(columns: 1..<2) == 1..<3)
        #expect(row.byteRange(columns: 2..<4) == 3..<6)
    }

    @Test("Uncommitted and rejected Review replacements do not leak into the mounted pane")
    func atomicCommit() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let slots = CommandDispatcher.requiredThemeSlots.map { ($0, $0, $0, $0) }
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: slots))
        let content = try windowContent(anchor: 0)
        dispatcher.dispatch(.guiWindowContent(data: content))
        dispatcher.dispatch(.guiTaskReview(update()))
        #expect(gui.taskReviewPaneState.panes.isEmpty)
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let committed = try #require(gui.taskReviewPaneState.panes.first)
        #expect(committed.document.offer == 101)
        #expect(committed.content.renderIdentity == dispatcher.committedEditorSnapshot?.content(for: 7)?.renderIdentity)
        #expect(dispatcher.committedEditorSnapshot?.surface(for: 7)?.review?.offer == 101)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTaskReview(update(offer: 202, replace: false)))
        #expect(gui.taskReviewPaneState.panes.first?.document.offer == 101)
        dispatcher.dispatch(.commitFrame(frameSeq: 99, seq: 0))
        #expect(gui.taskReviewPaneState.panes.first?.document.offer == 101)
    }

    @Test("A fresh review selection cannot acquire an old draw witness, including the keep-all toolbar")
    func staleDraw() throws {
        let state = TaskReviewPaneState()
        let content = try windowContent(anchor: 0)
        let old = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        state.publish([TaskReviewPane(document: old, content: content)])
        let witness = try #require(state.presentation(for: 7))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let header = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        let selected = NSView(frame: CGRect(x: 0, y: 30, width: 100, height: 24))
        window.contentView?.addSubview(header)
        window.contentView?.addSubview(selected)
        let beforeDraw = ProcessInfo.processInfo.systemUptime - 1
        witness.header.keyboardPresentationDidDraw(101, in: window, probe: header, epoch: witness.header.keyboardPresentationEpoch)
        witness.selection.keyboardPresentationDidDraw(101, in: window, probe: selected, epoch: witness.selection.keyboardPresentationEpoch)
        #expect(state.presentedDecision(windowID: 7, intent: .keep, in: window, receivedAt: beforeDraw) == nil)
        #expect(state.presentedDecision(windowID: 7, intent: .keep, in: window, receivedAt: ProcessInfo.processInfo.systemUptime)?.offer == 101)
        let next = try #require(Wire.TaskReviewDocument(update: update(offer: 202, selected: nil, replace: false), previous: old))
        state.publish([TaskReviewPane(document: next, content: content)])
        #expect(state.presentedDecision(windowID: 7, intent: .keepAll, in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == nil)
        witness.header.keyboardPresentationDidDraw(202, in: window, probe: header, epoch: witness.header.keyboardPresentationEpoch)
        #expect(state.presentedDecision(windowID: 7, intent: .reject, in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == nil)
        #expect(state.presentedDecision(windowID: 7, intent: .keepAll, in: window, receivedAt: ProcessInfo.processInfo.systemUptime)?.offer == 202)
        state.publish([])
        #expect(state.presentedDecision(windowID: 7, intent: .keepAll, in: window, receivedAt: ProcessInfo.processInfo.systemUptime) == nil)
    }

    @Test("Review pointer commands require the painted selection or bulk control and retain their captured offer")
    func pointerDraw() throws {
        let state = TaskReviewPaneState()
        var sent: [TaskReviewPaneView.Action] = []
        func view(_ pane: TaskReviewPane) -> TaskReviewPaneView {
            TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors()) { sent.append($0) }
        }
        let content = try windowContent(anchor: 0, resident: true)
        let original = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        let first = TaskReviewPane(document: original, content: content)
        state.publish([first])
        let firstView = view(first)
        let toolbar = try #require(original.nodes[0xFFFFFFF1])
        let witness = try #require(state.presentation(for: 7))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        let header = NSView(frame: CGRect(x: 0, y: 0, width: 100, height: 24))
        let selected = NSView(frame: CGRect(x: 0, y: 30, width: 100, height: 24))
        window.contentView?.addSubview(header)
        window.contentView?.addSubview(selected)
        witness.header.keyboardPresentationDidDraw(101, in: window, probe: header, epoch: witness.header.keyboardPresentationEpoch)
        witness.selection.keyboardPresentationDidDraw(101, in: window, probe: selected, epoch: witness.selection.keyboardPresentationEpoch)

        firstView.press(toolbar, index: 0)
        #expect(sent == [.intent(windowID: 7, generation: 1, offer: 101, intent: .field(line: toolbar.line, index: 0))])
        sent.removeAll()

        // Wheel away without changing the selection or offer. Even a delayed
        // activation of the old toolbar control must not decide the hidden row.
        let scrolled = TaskReviewPane(document: original, content: try windowContent(anchor: 2, resident: true))
        state.publish([scrolled])
        selected.removeFromSuperview()
        #expect(scrolled.bodyRows(capacity: 3).map(\.node.line) == [2])
        view(scrolled).press(toolbar, index: 0)
        firstView.press(toolbar, index: 1)
        #expect(sent.isEmpty)
        view(scrolled).press(toolbar, index: 2)
        #expect(sent == [.intent(windowID: 7, generation: 1, offer: 101, intent: .field(line: toolbar.line, index: 2))])
        sent.removeAll()
        header.removeFromSuperview()
        view(scrolled).press(toolbar, index: 2)
        #expect(sent.isEmpty)

        // A replacement in the same window and at the same logical row cannot
        // acquire the old mouse-down. The new offer needs its own receipt.
        let replacement = try #require(Wire.TaskReviewDocument(update: update(generation: 2, offer: 202), previous: original))
        let next = TaskReviewPane(document: replacement, content: content)
        state.publish([next])
        let nextView = view(next)
        let nextToolbar = try #require(replacement.nodes[toolbar.line])
        nextView.press(nextToolbar, index: 0)
        nextView.press(nextToolbar, index: 2)
        #expect(sent.isEmpty)
        window.contentView?.addSubview(header)
        window.contentView?.addSubview(selected)
        witness.header.keyboardPresentationDidDraw(202, in: window, probe: header, epoch: witness.header.keyboardPresentationEpoch)
        witness.selection.keyboardPresentationDidDraw(202, in: window, probe: selected, epoch: witness.selection.keyboardPresentationEpoch)
        firstView.press(toolbar, index: 0)
        firstView.press(toolbar, index: 2)
        #expect(sent.isEmpty)
        nextView.press(nextToolbar, index: 1)
        nextView.press(nextToolbar, index: 2)
        #expect(sent == [
            .intent(windowID: 7, generation: 2, offer: 202, intent: .field(line: toolbar.line, index: 1)),
            .intent(windowID: 7, generation: 2, offer: 202, intent: .field(line: toolbar.line, index: 2))
        ])
    }

    @Test("The mounted Review repaints the witness when a decision replaces the selected row at the same line")
    func replacementSelectionDraw() async throws {
        let state = TaskReviewPaneState()
        let content = try windowContent(anchor: 0, resident: true)
        let original = try #require(Wire.TaskReviewDocument(update: update(), previous: nil))
        let next = try #require(Wire.TaskReviewDocument(
            update: update(generation: 2, offer: 202, changeID: "change:b"),
            previous: original
        ))
        state.publish([TaskReviewPane(document: original, content: content)])

        let host = NSHostingView(rootView: MountedReview(state: state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 350, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        func awaitDraw(_ offer: UInt64) async throws {
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if state.presentedDecision(windowID: 7, intent: .reject, in: window,
                                           receivedAt: ProcessInfo.processInfo.systemUptime)?.offer == offer { return }
                await Task.yield()
            }
            try #require(state.presentedDecision(windowID: 7, intent: .reject, in: window,
                                                  receivedAt: ProcessInfo.processInfo.systemUptime)?.offer == offer)
        }

        try await awaitDraw(101)
        let beforeReplacement = ProcessInfo.processInfo.systemUptime
        state.publish([TaskReviewPane(document: next, content: content)])
        #expect(state.presentedDecision(windowID: 7, intent: .reject, in: window, receivedAt: beforeReplacement) == nil)

        try await awaitDraw(202)
        let reject = try #require(next.nodes[0xFFFFFFF1]?.fields[1])
        #expect(state.admitsPointer(document: next, field: reject))
        #expect(!state.admitsPointer(document: original, field: reject))
        #expect(state.presentedDecision(windowID: 7, intent: .reject, in: window, receivedAt: beforeReplacement) == nil)
    }

    @Test("Empty Review shows both next steps and follows the committed resident cursor at the 1440 and 480 storyboard pane sizes",
          arguments: [CGFloat(1432.5), 477.5])
    func emptyActionsDraw(width: CGFloat) async throws {
        let gui = GUIState()
        let state = gui.taskReviewPaneState
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        func action(_ line: UInt32, key: String, label: String, primary: Bool) -> Node {
            Node(id: "empty-\(line)", parentID: "", kind: .emptyAction, line: line, flags: 0, fields: [
                Field(role: primary ? .primaryKey : .key, state: 0, action: 3,
                      firstByte: 0, lastByte: UInt32(key.utf8.count), text: key),
                Field(role: primary ? .primaryAction : .action, state: 0, action: 3,
                      firstByte: UInt32(key.utf8.count), lastByte: UInt32(key.utf8.count + label.utf8.count), text: label)
            ])
        }
        let show = action(3, key: "SPC a a", label: " Show tasks", primary: true)
        let create = action(4, key: "SPC a n", label: " New task", primary: false)
        let why = "Minga’s changes appear here when a task finishes or asks you to look."
        let nodes = [
            Node(id: "header", parentID: "", kind: .header, line: 0xFFFFFFF0, flags: 0, fields: [
                Field(role: .title, state: 0, action: 0, firstByte: 0, lastByte: 14, text: "*minga-review*"),
                Field(role: .meta, state: 0, action: 0, firstByte: 14, lastByte: 25, text: " · SPC a r")
            ]),
            Node(id: "actions", parentID: "", kind: .actions, line: 0xFFFFFFF1, flags: 0, fields: [
                Field(role: .key, state: 0, action: 3, firstByte: 0, lastByte: 1, text: "q"),
                Field(role: .action, state: 0, action: 3, firstByte: 1, lastByte: 7, text: " Close")
            ]),
            Node(id: "title", parentID: "", kind: .outcome, line: 0, flags: 0, fields: [
                Field(role: .plain, state: 0, action: 0, firstByte: 0, lastByte: 2, text: "  "),
                Field(role: .title, state: 0, action: 0, firstByte: 2, lastByte: 20, text: "Nothing to review.")
            ]),
            Node(id: "why", parentID: "", kind: .outcome, line: 1, flags: 0, fields: [
                Field(role: .plain, state: 0, action: 0, firstByte: 0, lastByte: 2, text: "  "),
                Field(role: .meta, state: 0, action: 0, firstByte: 2, lastByte: 2 + UInt32(why.utf8.count), text: why)
            ]),
            Node(id: "blank", parentID: "", kind: .outcome, line: 2, flags: 0, fields: []),
            show, create
        ]
        // Like the recorded empty Review frames, this document has a
        // nonzero offer identity despite having no selected change.
        let review = Wire.TaskReview(windowID: 7, generation: 1, offer: 101,
            selectedLine: nil, closedGroups: [], replaceNodes: true, nodes: nodes)
        let texts = ["  Nothing to review.", "  " + why, "", "SPC a a Show tasks", "SPC a n New task"]
        let content = try windowContent(anchor: 0, resident: true, texts: texts, cursorVisible: false)
        let count = UInt32(texts.count)
        func semantics(row: UInt32, revision: UInt32, eligible: Bool = true) -> GUIResidentSemanticsUpdate {
            let keyframe = revision == 1
            return GUIResidentSemanticsUpdate(
                version: 1, mode: keyframe ? 0 : 1, windowId: 7, contentEpoch: 1,
                baseRevision: revision - 1, revision: revision, targetRowRevision: 1,
                rowCount: count, firstRowId: 1, lastRowId: UInt64(count),
                cursor: GUIResidentCursor(eligible: eligible, row: row, col: 0), cursorline: nil,
                selection: nil, tabWidth: 2, activeGuideCol: 0, guideCols: [], rowSplices: [],
                guideReplacements: keyframe ? [GUIResidentGuideReplacement(start: 0, end: count, runs: [
                    GUIResidentGuideRun(start: 0, end: count, level: 0)
                ])] : [],
                diagnostics: keyframe ? .replace([]) : .retain,
                annotations: keyframe ? .replace([]) : .retain)
        }
        let slots = CommandDispatcher.requiredThemeSlots.map { ($0, $0, $0, $0) }
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: slots))
        dispatcher.dispatch(.guiWindowContent(data: content))
        dispatcher.dispatch(.guiResidentSemantics(data: semantics(row: 3, revision: 1)))
        dispatcher.dispatch(.guiTaskReview(review))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let pane = try #require(state.panes.first)
        #expect(!pane.content.cursorVisible)
        var sent: [TaskReviewPaneView.Action] = []
        let view = TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors()) { sent.append($0) }
        let host = NSHostingView(rootView: MountedReview(state: state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 160),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func awaitSelection(_ label: String?) async throws {
            func matches() -> Bool {
                let parts = recorder.frames
                guard parts.contains(where: { $0.text == " Show tasks" }),
                      parts.contains(where: { $0.text == " New task" }) else { return false }
                let selections = parts.filter { $0.name == "review.emptySelection" }
                guard let label else { return selections.isEmpty }
                guard let labelPart = parts.first(where: { $0.text == label }) else { return false }
                return selections.count == 1 && selections[0].frame.contains(labelPart.frame)
            }
            for _ in 0..<10 {
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                if matches() { return }
                await Task.yield()
            }
            try #require(matches())
        }
        try await awaitSelection(" Show tasks")
        let parts = recorder.frames
        let paneFrame = try #require(parts.first { $0.name == "review.pane" }).frame
        let header = try #require(parts.first { $0.name == "review.header" }).frame
        #expect(paneFrame.height == 160)
        #expect(header.height == TaskReviewFit.rowPitch)
        let selected = try #require(parts.first { $0.name == "review.emptySelection" })
        for (node, key, label) in [(show, "SPC a a", " Show tasks"), (create, "SPC a n", " New task")] {
            let keyPart = try #require(parts.first { $0.text == key })
            let labelPart = try #require(parts.first { $0.text == label })
            #expect(keyPart.frame.width > 0 && labelPart.frame.width > 0)
            #expect(paneFrame.contains(keyPart.frame) && paneFrame.contains(labelPart.frame))
            #expect(labelPart.frame.minY >= header.maxY && abs(keyPart.frame.midY - labelPart.frame.midY) < 2)
            #expect(selected.frame.contains(labelPart.frame) == (node.id == show.id))
            view.press(node, index: 0)
        }
        #expect(sent.filter { if case .intent(_, _, _, .field) = $0 { return true }; return false } == [
            .intent(windowID: 7, generation: 1, offer: review.offer, intent: .field(line: 3, index: 0)),
            .intent(windowID: 7, generation: 1, offer: review.offer, intent: .field(line: 4, index: 0))
        ])

        // A cursor-only A9 commit changes neither the document nor its row
        // store. The mounted pane must still move its selection to New task.
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiResidentSemantics(data: semantics(row: 4, revision: 2)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        try await awaitSelection(" New task")
        #expect(state.panes.first?.content.renderIdentity == pane.content.renderIdentity)

        // Hiding the committed cursor cannot restore the primary action's tint.
        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiResidentSemantics(data: semantics(row: 4, revision: 3, eligible: false)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        try await awaitSelection(nil)
    }

    @Test("The native Review toolbar retains labeled decisions and Hide diff beside source",
          arguments: [CGFloat(460), 234])
    func compactDecisionsDraw(width: CGFloat) throws {
        let recorder = AnatomyPartRecorder()
        AnatomyPartRecorder.shared = recorder
        defer { AnatomyPartRecorder.shared = nil }
        let original = update()
        var fields: [Field] = []
        var offset: UInt32 = 0
        let pairs: [(String, String, Wire.TaskReview.Role, UInt8)] = [
            ("y", " Keep", .keepKey, 4), ("n", " Reject", .rejectKey, 4),
            ("=", " Hide diff", .key, 4), ("Y", " Keep all", .key, 3),
            ("]h", " Next", .key, 3), ("↩", " Go to", .key, 4), ("q", " Close", .key, 3)
        ]
        for (key, label, role, command) in pairs {
            for (text, fieldRole) in [(key, role), (label, Wire.TaskReview.Role.action)] {
                let end = offset + UInt32(text.utf8.count)
                fields.append(Field(role: fieldRole, state: 0, action: command, firstByte: offset, lastByte: end, text: text))
                offset = end
            }
        }
        let actions = Node(id: "actions", parentID: "", kind: .actions, line: 0xFFFFFFF1, flags: 0, fields: fields)
        let document = try #require(Wire.TaskReviewDocument(update: .init(windowID: 7, generation: 1, offer: 101,
            selectedLine: 1, closedGroups: [], replaceNodes: true,
            nodes: original.nodes.map { $0.kind == .actions ? actions : $0 }), previous: nil))
        let state = TaskReviewPaneState()
        let pane = TaskReviewPane(document: document, content: try windowContent(anchor: 0, resident: true))
        state.publish([pane])
        let host = NSHostingView(rootView: TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors(), sendAction: nil))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        for (key, label) in [("y", " Keep"), ("n", " Reject"), ("=", " Hide diff")] {
            let keyPart = try #require(recorder.frames.first { $0.name == "review.hintKey" && $0.text == key })
            let labelPart = try #require(recorder.frames.first { $0.name == "review.hintLabel" && $0.text == label })
            let font = NSFont.systemFont(ofSize: Typography.Step.small.rawValue)
            let textWidth = (label.trimmingCharacters(in: .whitespaces) as NSString).size(withAttributes: [.font: font]).width
            #expect(labelPart.frame.width >= textWidth - 1)
            #expect(keyPart.frame.minX >= 0 && labelPart.frame.maxX <= width)
            #expect(abs(keyPart.frame.midY - labelPart.frame.midY) < 2)
        }
    }

    private struct MountedReview: View {
        let state: TaskReviewPaneState
        var body: some View {
            if let pane = state.panes.first {
                TaskReviewPaneView(pane: pane, state: state, focused: true, theme: ThemeColors(), sendAction: nil)
            }
        }
    }

    private func update(generation: UInt64 = 1, offer: UInt64 = 101, selected: UInt32? = 1,
                        closed: Set<UInt32> = [], replace: Bool = true, changeID: String = "change:a") -> Wire.TaskReview {
        let nodes = [
            Node(id: "header", parentID: "", kind: .header, line: 0xFFFFFFF0, flags: 0, fields: []),
            Node(id: "actions", parentID: "", kind: .actions, line: 0xFFFFFFF1, flags: 0, fields: [
                Field(role: .keepKey, state: 0, action: 4, firstByte: 0, lastByte: 1, text: "y"),
                Field(role: .rejectKey, state: 0, action: 4, firstByte: 1, lastByte: 2, text: "n"),
                Field(role: .key, state: 0, action: 3, firstByte: 2, lastByte: 3, text: "Y")
            ]),
            Node(id: "file:a", parentID: "pending", kind: .file, line: 0, flags: 1, fields: [.init(role: .file, state: 0, action: 1, firstByte: 0, lastByte: 6, text: "aé中")]),
            Node(id: changeID, parentID: "file:a", kind: .change, line: 1, flags: 0, fields: []),
            Node(id: "file:b", parentID: "pending", kind: .file, line: 2, flags: 1, fields: [])
        ]
        return .init(windowID: 7, generation: generation, offer: offer, selectedLine: selected,
                     closedGroups: closed, replaceNodes: replace, nodes: replace ? nodes : [])
    }

    private func windowContent(anchor: UInt32, hidden: HiddenRowRanges = .empty, resident: Bool = false,
                               texts: [String] = ["aé中", "@@ 1", "lib/b.ex"],
                               cursorVisible: Bool = true) throws -> GUIWindowContent {
        let rect = GUICellRect(row: 0, col: 0, width: 30, height: 12)
        let count = UInt32(texts.count)
        let geometry = GUIPaneGeometry(windowId: 7, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: .init(row: 0, col: 0, width: 0, height: 12), clipRect: rect,
            viewport: .init(top: anchor, left: 0, rows: UInt16(count), cols: 30, totalLines: count, visualRowOffset: 0, totalVisualRows: count),
            gutterMetrics: .init(lineNumberWidth: 0, signColWidth: 0), hitRegions: [])
        let scroll = GUIScrollPresentation(windowId: 7, resetRequired: false, anchorTop: anchor, anchorLeft: 0,
            anchorVisualRowOffset: 0, visibleStartLine: anchor, visibleEndLine: count, overscanStartLine: 0,
            overscanEndLine: count, contentEpoch: 1, layoutGeneration: 1)
        let rows = texts.enumerated().map { index, text in
            GUIVisualRow(kind: .normal, rowId: UInt64(index + 1), bufLine: UInt32(index), contentHash: UInt32(index), text: text, spans: [])
        }
        return try GUIWindowContent(windowId: 7, fullRefresh: true, contentEpoch: 1, cursorVisible: cursorVisible,
            cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rowStoreMode: resident ? .resident : .windowed, rows: rows,
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll, hiddenRows: hidden)
    }
}
