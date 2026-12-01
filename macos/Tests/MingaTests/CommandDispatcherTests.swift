/// Tests for CommandDispatcher routing logic.
///
/// Verifies that each RenderCommand type updates the correct GUIState
/// sub-state when dispatched. Catches wiring bugs where a command is
/// routed to the wrong state or not routed at all.

import MingaUI
import Observation
import SwiftUI
import Synchronization
import Testing
import Foundation
import AppKit
import MingaProtocol

@MainActor
fileprivate func completeThemeSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
    CommandDispatcher.requiredThemeSlots.map { slot in
        (slot, slot, slot, slot)
    }
}

@MainActor
extension CommandDispatcher {
    convenience init(
        cols: UInt16, rows: UInt16, guiState: GUIState,
        resourcePolicy: FrameResourcePolicy = .default
    ) {
        self.init(
            cols: cols, rows: rows, guiState: guiState,
            resourcePolicy: resourcePolicy,
            applicationEffectSink: { _ in }
        )
    }
}

@Suite("CommandDispatcher Routing")
struct CommandDispatcherRoutingTests {

    @MainActor
    private func makeDispatcher(
        applicationEffectSink: @escaping CommandDispatcher.ApplicationEffectSink = { _ in }
    ) -> (CommandDispatcher, GUIState) {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            applicationEffectSink: applicationEffectSink
        )
        return (dispatcher, gui)
    }

    @Test("Diagnostics selection can retain rows installed earlier in the same frame")
    @MainActor func diagnosticsReplacementThenSelection() {
        let (dispatcher, gui) = makeDispatcher()
        let rows = [
            Wire.DiagnosticDrawerRow(id: 27, severity: 1, message: "Undefined function", location: "4:5", producer: "Expert"),
            Wire.DiagnosticDrawerRow(id: 28, severity: 2, message: "Unused binding", location: "5:7", producer: "Expert")
        ]
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiDiagnosticsDrawer(.init(
            offer: 5, focused: true, selectedID: 27, title: "Diagnostics",
            hints: [], empty: nil, replaceRows: true, rows: rows
        )))
        dispatcher.dispatch(.guiDiagnosticsDrawer(.init(
            offer: 5, focused: true, selectedID: 28, title: "Diagnostics",
            hints: [], empty: nil, replaceRows: false, rows: []
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(gui.diagnosticsDrawerState.drawer.rows.map(\.message) == ["Undefined function", "Unused binding"])
        #expect(gui.diagnosticsDrawerState.drawer.selectedID == 28)
    }

    @Test("Independent Help commits while Chat is hidden without changing draft or focus")
    @MainActor func independentHelpWhileChatHidden() throws {
        let gui = GUIState()
        let editor = NSView()
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: gui.focusOwnerState)
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui, applicationEffectSink: { effect in
            if case .focusOwnerChanged(let owner) = effect {
                policy.focusOwnerDidChange(owner)
            }
        })
        gui.agentChatState.update(
            visible: false, status: .idle, model: "test", thinkingLevel: "high",
            prompt: "retained draft 👩‍💻", promptLineCount: 3, promptCursorLine: 1,
            promptCursorCol: 5, promptMode: .insert, promptVisibleRows: 3, promptCompletion: nil
        )
        let focus = Wire.FocusOwner(responder: 0, surface: 7, windowID: 1, generation: 9)
        let groups = [Wire.HelpGroup(title: "Review", bindings: [(key: "Tab", description: "Back to chat")])]
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiFocusOwner(focus))
        dispatcher.dispatch(.guiAgentHelp(visible: true, groups: groups))
        #expect(!gui.agentHelpState.visible)
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.first?.title == "Review")
        #expect(!gui.agentChatState.visible)
        #expect(gui.agentChatState.prompt == "retained draft 👩‍💻")
        #expect(gui.agentChatState.promptCursorLine == 1)
        #expect(gui.agentChatState.promptCursorCol == 5)
        #expect(gui.agentChatState.promptMode == .insert)
        #expect(gui.agentChatState.promptVisibleRows == 3)
        #expect(gui.focusOwnerState.decodedOwner == focus)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiAgentHelp(visible: false, groups: []))
        #expect(gui.agentHelpState.visible)
        dispatcher.dispatch(.commitFrame(frameSeq: 99, seq: 0))
        #expect(gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.count == 1)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiAgentHelp(visible: false, groups: []))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(!gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.isEmpty)
        #expect(gui.agentChatState.prompt == "retained draft 👩‍💻")
        #expect(gui.agentChatState.promptCursorLine == 1)
        #expect(gui.agentChatState.promptCursorCol == 5)
        #expect(gui.agentChatState.promptMode == .insert)
        #expect(gui.agentChatState.promptVisibleRows == 3)
    }

    @Test("Chat hiding cannot dismiss independent Help and connection reset clears it")
    @MainActor func helpLifetimeIndependentOfChat() {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiAgentHelp(visible: true, groups: [
            .init(title: "Help", bindings: [])
        ]))
        dispatcher.applyForTesting(.guiAgentChat(
            visible: false, status: .idle, model: "", thinkingLevel: "", prompt: "",
            promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .normal, promptVisibleRows: 1, promptCompletion: nil,
            pendingToolName: nil, pendingToolSummary: ""
        ))
        #expect(gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.count == 1)
        #expect(gui.editorInput.agentHelpState === gui.agentHelpState)
        gui.resetProtocolConnection()
        #expect(!gui.agentHelpState.visible)
        #expect(gui.agentHelpState.groups.isEmpty)
    }

    @Test("Absent Review section and connection replacement reset committed Review state")
    @MainActor func optionalReviewReset() throws {
        let (dispatcher, gui) = makeDispatcher()
        // path='p', stale, generation=7, opaque item ID='i'
        let reviewData = Data([OP_GUI_STATUS_BAR, 1, 0x10, 0, 11, 0, 1, 112, 1, 0, 0, 0, 7, 0, 1, 105])
        let (reviewCommand, _) = try decodeCommand(data: reviewData, offset: 0)
        let review = try #require(reviewCommand)
        dispatcher.applyForTesting(review)
        #expect(gui.statusBarState.review?.itemID == "i")
        #expect(gui.statusBarState.review?.freshness == .stale)
        let (ordinaryCommand, _) = try decodeCommand(data: Data([OP_GUI_STATUS_BAR, 0]), offset: 0)
        dispatcher.applyForTesting(try #require(ordinaryCommand))
        #expect(gui.statusBarState.review == nil)
        dispatcher.applyForTesting(review)
        gui.resetProtocolConnection()
        #expect(gui.statusBarState.review == nil)
    }

    // MARK: - Basic commands

    @Test("focus owner effect and policy mirror publish only on an accepted atomic commit")
    @MainActor func focusOwnerFollowsAtomicCommit() throws {
        let gui = GUIState()
        let editor = NSView()
        let policy = EditorFocusPolicy(editorView: editor, focusOwnerState: gui.focusOwnerState)
        var deliveredOwners: [Wire.FocusOwner] = []
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui, applicationEffectSink: { effect in
            if case .focusOwnerChanged(let owner) = effect {
                deliveredOwners.append(owner)
                policy.focusOwnerDidChange(owner)
            }
        })
        let original = Wire.FocusOwner(responder: 1, surface: 8, windowID: 1, generation: 5)
        let rejected = Wire.FocusOwner(responder: 3, surface: 5, windowID: 1, generation: 6)
        let recovery = Wire.FocusOwner(responder: 0, surface: 7, windowID: 1, generation: 7)

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiFocusOwner(original))
        #expect(deliveredOwners.isEmpty)
        #expect(gui.focusOwnerState.decodedOwner == nil)
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(deliveredOwners == [original])
        #expect(gui.focusOwnerState.decodedOwner?.responderKind == .pickerQuery)
        #expect(gui.focusOwnerState.decodedOwner?.generation == 5)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiFocusOwner(rejected))
        #expect(deliveredOwners == [original])
        dispatcher.dispatch(.commitFrame(frameSeq: 99, seq: 0))
        #expect(deliveredOwners == [original])
        #expect(gui.focusOwnerState.decodedOwner?.responderKind == .pickerQuery)
        #expect(gui.focusOwnerState.decodedOwner?.generation == 5)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiFocusOwner(recovery))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(deliveredOwners == [original, recovery])
        #expect(gui.focusOwnerState.decodedOwner?.responderKind == .editorView)
        #expect(gui.focusOwnerState.decodedOwner?.surface == 7)
        #expect(gui.focusOwnerState.decodedOwner?.generation == 7)
    }

    @Test("empty keyframe prunes retained windows and stale gutter globals")
    @MainActor func emptyKeyframePrunesRetainedWindowState() throws {
        let (dispatcher, gui) = makeDispatcher()

        // Establish retained editor state through a committed keyframe: the prior
        // committed snapshot is the sole authority the next transaction seeds from.
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 24,
            isActive: true, contentWidth: 80, cursorLine: 9, lineNumberStyle: .hybrid,
            lineNumberWidth: 4, signColWidth: 3,
            entries: [Wire.GutterEntry(bufLine: 9, displayType: .normal, signType: .none, foldEndLine: 0xFFFF_FFFF, signFg: 0, signText: "")]
        )))
        dispatcher.dispatch(.guiIndentGuides(data: IndentGuideData(
            windowId: 1, tabWidth: 4, activeGuideCol: 0xFFFF,
            guideCols: [2], lineIndentLevels: [1]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let seeded = try #require(dispatcher.committedEditorSnapshot)
        #expect(seeded.windowGutters[1] != nil)
        #expect(seeded.gutterCol == 7)
        #expect(seeded.windowIndentGuides[1] != nil)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.windowContents.isEmpty)
        let pruned = try #require(dispatcher.committedEditorSnapshot)
        #expect(pruned.windowGutters.isEmpty)
        #expect(pruned.windowIndentGuides.isEmpty)
        #expect(pruned.windowIds.isEmpty)
        #expect(pruned.gutterCol == 0)
    }

    @Test("keyframe commit prunes stale split separator metadata")
    @MainActor func keyframeCommitPrunesStaleSplitMetadata() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)

        // Establish split separator metadata through a committed keyframe.
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiSplitSeparators(
            borderColor: 0xAABBCC,
            verticals: [Wire.VerticalSeparator(col: 40, startRow: 0, endRow: 23)],
            horizontals: [Wire.HorizontalSeparator(row: 12, col: 0, width: 80, filename: "stale.ex")]
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let seeded = try #require(dispatcher.committedEditorSnapshot)
        #expect(seeded.metadata.splitBorderColor == 0xAABBCC)
        #expect(!seeded.metadata.verticalSeparators.isEmpty)
        #expect(!seeded.metadata.horizontalSeparators.isEmpty)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.metadata.splitBorderColor == 0)
        #expect(snapshot.metadata.verticalSeparators.isEmpty)
        #expect(snapshot.metadata.horizontalSeparators.isEmpty)
    }

    @Test("keyframe commit prunes stale window content, gutters, and indent guides")
    @MainActor func keyframeCommitPrunesStaleWindowState() throws {
        let (dispatcher, gui) = makeDispatcher()
        let staleGeometry = editorGeometry(windowId: 2, lineNumberWidth: 4, signColWidth: 3)

        // Establish stale window 2 through a committed keyframe.
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 2, geometry: staleGeometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 2, geometry: staleGeometry)))
        dispatcher.dispatch(.guiIndentGuides(data: IndentGuideData(
            windowId: 2, tabWidth: 4, activeGuideCol: 0xFFFF,
            guideCols: [], lineIndentLevels: []
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.windowIds == [2])

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiIndentGuides(data: IndentGuideData(
            windowId: 1, tabWidth: 4, activeGuideCol: 0xFFFF,
            guideCols: [], lineIndentLevels: []
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        #expect(gui.windowContents[1] != nil)
        #expect(gui.windowContents[2] == nil)
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.windowGutters[1] != nil)
        #expect(snapshot.windowGutters[2] == nil)
        #expect(snapshot.windowIndentGuides[1] != nil)
        #expect(snapshot.windowIndentGuides[2] == nil)
        #expect(snapshot.windowIds == [1])
    }

    @Test("setCursorShape updates committed metadata cursor shape")
    @MainActor func setCursorShapeCommand() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(geometry: geometry)))
        dispatcher.dispatch(.setCursorShape(.beam))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.metadata.cursorShape == .beam)
    }

    @Test("protocolError latches a blocking message on protocolErrorState")
    @MainActor func protocolErrorRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        #expect(gui.protocolErrorState.isPresented == false)

        dispatcher.applyForTesting(.protocolError(message: "protocol_version mismatch: frontend 1, beam 2"))

        #expect(gui.protocolErrorState.isPresented == true)
        #expect(gui.protocolErrorState.message == "protocol_version mismatch: frontend 1, beam 2")
    }

    @Test("application quit response is delivered outside frame transactions")
    @MainActor func applicationQuitResponseRouting() {
        let (dispatcher, _) = makeDispatcher()
        let expected = ApplicationQuitResponse(
            requestID: 17,
            outcome: .needsDecision,
            dirtyCount: 3,
            bufferName: "",
            detail: ""
        )
        var received: [ApplicationQuitResponse] = []
        dispatcher.onApplicationQuitResponse = { received.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.applicationQuitResponse(expected))

        #expect(received == [expected])
    }

    @Test("native file-dialog request is delivered outside frame transactions")
    @MainActor func nativeFileDialogRequestRouting() {
        let (dispatcher, _) = makeDispatcher()
        let expected = NativeFileDialogRequest(
            requestID: 23,
            kind: .open,
            suggestedPath: ""
        )
        var received: [NativeFileDialogRequest] = []
        dispatcher.onFileDialogRequest = { received.append($0) }

        dispatcher.dispatch(.guiRequest(expected))

        #expect(received == [expected])
    }

    @Test("setWindowBg updates frameState defaultBg")
    @MainActor func setWindowBgCommand() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.applyForTesting(.setWindowBg(r: 0x28, g: 0x2C, b: 0x34))
        let expected: UInt32 = (0x28 << 16) | (0x2C << 8) | 0x34
        #expect(dispatcher.frameState.defaultBg == expected)
    }

    // MARK: - View-driven FrameState mutations

    @Test("applyViewportResize writes grid dimensions")
    @MainActor func applyViewportResizeUpdatesGrid() throws {
        let (dispatcher, _) = makeDispatcher()

        // A view-driven resize (e.g. font change) funnels through the dispatcher.
        dispatcher.applyViewportResize(newCols: 120, newRows: 40)

        #expect(dispatcher.frameState.cols == 120)
        #expect(dispatcher.frameState.rows == 40)
    }

    @Test("applyViewportResize is a no-op when dimensions are unchanged")
    @MainActor func applyViewportResizeNoOp() throws {
        let (dispatcher, _) = makeDispatcher()

        dispatcher.applyViewportResize(newCols: 80, newRows: 24)

        #expect(dispatcher.frameState.cols == 80)
        #expect(dispatcher.frameState.rows == 24)
    }

    // MARK: - GUI chrome routing

    @Test("guiTabBar updates tabBarState")
    @MainActor func guiTabBarRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let tabs = [
            Wire.TabEntry(id: 1, groupId: 0, isActive: true, isDirty: false, isAgent: false,
                       hasAttention: false, agentStatus: 0, isPinned: false, tintColorRGB: 0, icon: "", label: "test.ex")
        ]
        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: tabs))

        #expect(gui.tabBarState.tabs.count == 1)
        #expect(gui.tabBarState.tabs[0].label == "test.ex")
        #expect(gui.tabBarState.activeIndex == 0)
    }

    private func documentTab(id: UInt32, active: Bool, dirty: Bool, agent: Bool = false) -> Wire.TabEntry {
        Wire.TabEntry(id: id, groupId: 0, isActive: active, isDirty: dirty, isAgent: agent,
                      hasAttention: false, agentStatus: 0, isPinned: false, tintColorRGB: 0, icon: "", label: "tab\(id)")
    }

    @MainActor
    private func documentEditedValues(_ effects: [ApplicationCommitEffect]) -> [Bool] {
        var values: [Bool] = []
        for effect in effects {
            if case .documentEditedChanged(let edited) = effect { values.append(edited) }
        }
        return values
    }

    @Test("an unsaved active file tab marks the window edited, once, and saving clears it")
    @MainActor func documentEditedFollowsActiveFileTab() {
        var effects: [ApplicationCommitEffect] = []
        let (dispatcher, _) = makeDispatcher { effects.append($0) }

        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: [documentTab(id: 1, active: true, dirty: false)]))
        #expect(documentEditedValues(effects) == [])

        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: [documentTab(id: 1, active: true, dirty: true)]))
        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: [documentTab(id: 1, active: true, dirty: true)]))
        #expect(documentEditedValues(effects) == [true])

        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: [documentTab(id: 1, active: true, dirty: false)]))
        #expect(documentEditedValues(effects) == [true, false])
    }

    @Test("switching tabs follows the active tab's unsaved state")
    @MainActor func documentEditedFollowsTabSwitch() {
        var effects: [ApplicationCommitEffect] = []
        let (dispatcher, _) = makeDispatcher { effects.append($0) }
        let dirtyActive: [Wire.TabEntry] = [documentTab(id: 1, active: true, dirty: true), documentTab(id: 2, active: false, dirty: false)]
        let cleanActive: [Wire.TabEntry] = [documentTab(id: 1, active: false, dirty: true), documentTab(id: 2, active: true, dirty: false)]

        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: dirtyActive))
        dispatcher.applyForTesting(.guiTabBar(activeIndex: 1, tabs: cleanActive))
        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: dirtyActive))

        #expect(documentEditedValues(effects) == [true, false, true])
    }

    @Test("agent tabs and an empty tab bar never mark the window edited")
    @MainActor func documentEditedIgnoresAgentAndEmptyTabBar() {
        var effects: [ApplicationCommitEffect] = []
        let (dispatcher, gui) = makeDispatcher { effects.append($0) }
        let dirtyFile: [Wire.TabEntry] = [documentTab(id: 1, active: true, dirty: true)]
        let activeAgent: [Wire.TabEntry] = [documentTab(id: 1, active: false, dirty: true), documentTab(id: 2, active: true, dirty: true, agent: true)]

        dispatcher.applyForTesting(.guiTabBar(activeIndex: 1, tabs: activeAgent))
        #expect(documentEditedValues(effects) == [])
        #expect(gui.tabBarState.activeTabHasUnsavedChanges == false)

        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: dirtyFile))
        dispatcher.applyForTesting(.guiTabBar(activeIndex: 1, tabs: activeAgent))
        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: dirtyFile))
        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: []))

        #expect(documentEditedValues(effects) == [true, false, true, false])
    }

    @Test("canonical workspace tabs drive the unsaved indicator with one settled value per frame")
    @MainActor func documentEditedUsesCanonicalWorkspaceTabs() {
        var effects: [ApplicationCommitEffect] = []
        let (dispatcher, gui) = makeDispatcher { effects.append($0) }
        let workspace = Wire.WorkspaceEntry(
            id: 7, kind: 0, status: 0, flags: 0, colorR: 0, colorG: 0, colorB: 0,
            tabCount: 2, draftCount: 0, conflictCount: 0, runningBackgroundCount: 0, label: "Main", icon: ""
        )
        let dirtyFile = Wire.WorkspaceTabEntry(
            id: 41, workspaceId: 7, kind: 0, flags: 0x0001, pathHash: 41, tintColorRGB: 0,
            icon: "", label: "dirty.ex", path: "/tmp/dirty.ex"
        )
        let cleanFile = Wire.WorkspaceTabEntry(
            id: 42, workspaceId: 7, kind: 0, flags: 0, pathHash: 42, tintColorRGB: 0,
            icon: "", label: "clean.ex", path: "/tmp/clean.ex"
        )
        let visibleTabs: [Wire.WorkspaceTabEntry] = [dirtyFile, cleanFile]
        // The compatibility tab list disagrees on purpose: the canonical workspace tabs are what the tab bar shows.
        let compatibility: [Wire.TabEntry] = [documentTab(id: 41, active: true, dirty: false)]

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: compatibility))
        dispatcher.dispatch(.guiWorkspaces(
            version: 1, activeWorkspaceId: 7, mode: .editor, flags: [],
            workspaces: [workspace], visibleTabs: visibleTabs
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(gui.tabBarState.displayTabs.first?.isDirty == true)
        #expect(documentEditedValues(effects) == [true])

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 1, tabs: compatibility))
        dispatcher.dispatch(.guiWorkspaces(
            version: 2, activeWorkspaceId: 7, mode: .editor, flags: [],
            workspaces: [workspace], visibleTabs: visibleTabs
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(documentEditedValues(effects) == [true, false])
    }

    @Test("a replacement connection clears the unsaved indicator and re-arms deduplication")
    @MainActor func documentEditedResetsOnConnectionReplacement() {
        var effects: [ApplicationCommitEffect] = []
        let (dispatcher, _) = makeDispatcher { effects.append($0) }
        let dirtyFile: [Wire.TabEntry] = [documentTab(id: 1, active: true, dirty: true)]

        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: dirtyFile))
        dispatcher.replaceConnection(with: 2)
        dispatcher.applyForTesting(.guiTabBar(activeIndex: 0, tabs: dirtyFile))

        #expect(documentEditedValues(effects) == [true, false, true])
    }

    @Test("canonical chrome payloads keep compatibility mirrors in presentation parity")
    @MainActor func canonicalChromeCompatibilityParity() {
        let (dispatcher, gui) = makeDispatcher()
        let workspaces = [
            Wire.WorkspaceEntry(
                id: 7, kind: 1, status: 0, flags: 0,
                colorR: 0x11, colorG: 0x22, colorB: 0x33,
                tabCount: 1, draftCount: 0, conflictCount: 0,
                runningBackgroundCount: 0, label: "Review", icon: "cpu"
            )
        ]
        let workspaceTabs = [
            Wire.WorkspaceTabEntry(
                id: 41, workspaceId: 7, kind: 0, flags: 0x0023,
                pathHash: 41, tintColorRGB: 0x112233, icon: "file-code", label: "first.ex",
                path: "/tmp/first.ex"
            ),
            Wire.WorkspaceTabEntry(
                id: 42, workspaceId: 7, kind: 0, flags: 0x0040,
                pathHash: 42, tintColorRGB: 0, icon: "file", label: "review.ex",
                path: "/tmp/review.ex"
            ),
        ]

        dispatcher.applyForTesting(.guiTabBar(activeIndex: 1, tabs: []))
        dispatcher.applyForTesting(.guiWorkspaces(
            version: 1,
            activeWorkspaceId: 7,
            mode: .agent,
            flags: [],
            workspaces: workspaces,
            visibleTabs: workspaceTabs
        ))
        dispatcher.applyForTesting(.guiSidebars(
            version: 1,
            activeId: "file_tree",
            sidebars: [Wire.SidebarMetadata(
                id: "file_tree",
                displayName: "File Tree",
                semanticKind: "file_tree",
                icon: "folder",
                order: 10,
                visible: true,
                focused: true,
                preferredWidth: 30,
                badgeCount: nil
            )]
        ))
        dispatcher.applyForTesting(.guiFileTree(
            version: 1,
            treeFlags: 0x03,
            treeState: FileTreeVisibilityState.ready.rawValue,
            selectedId: "",
            treeWidth: 30,
            rootPath: "/tmp",
            errorReason: "",
            entries: []
        ))
        dispatcher.applyForTesting(.guiStatusBar(StatusBarUpdate(
            contentKind: 0, mode: 0, cursorLine: 1, cursorCol: 1, lineCount: 1,
            flags: 0x02, lspStatus: 0, gitBranch: "feature/publication",
            message: "", filetype: "elixir", errorCount: 0, warningCount: 0,
            modelName: "", messageCount: 0, sessionStatus: 0, infoCount: 0,
            hintCount: 0, macroRecording: 0, parserStatus: 0, agentStatus: 0,
            gitAdded: 0, gitModified: 0, gitDeleted: 0, icon: "",
            iconColorR: 0, iconColorG: 0, iconColorB: 0, filename: "",
            backgroundSubagentCount: 0,
            backgroundSubagentLabel: ""
        )))
        dispatcher.applyForTesting(.guiGitStatus(
            repoState: 0,
            syncing: false,
            ahead: 0,
            behind: 0,
            branchName: "feature/publication",
            entries: [],
            toast: nil,
            entryBasePath: "/tmp",
            lastCommitMessage: "",
            stashCount: 0,
            panelID: 1,
            commitTargetID: 101
        ))

        #expect(gui.workspaceState.activeWorkspaceId == 7)
        #expect(gui.tabBarState.activeWorkspaceId == 7)
        #expect(gui.workspaceState.visibleTabs.map(\.id) == [41, 42])
        #expect(gui.tabBarState.workspaceTabs.map(\.id) == [41, 42])
        #expect(gui.workspaceState.visibleTabs.map(\.workspaceId) == [7, 7])
        #expect(gui.tabBarState.workspaceTabs.map(\.workspaceId) == [7, 7])
        #expect(gui.workspaceState.visibleTabs.map(\.label) == ["first.ex", "review.ex"])
        #expect(gui.tabBarState.workspaceTabs.map(\.label) == ["first.ex", "review.ex"])
        #expect(gui.workspaceState.visibleTabs.map(\.path) == ["/tmp/first.ex", "/tmp/review.ex"])
        #expect(gui.tabBarState.workspaceTabs.map(\.path) == ["/tmp/first.ex", "/tmp/review.ex"])
        #expect(gui.workspaceState.visibleTabs.map(\.flags.rawValue) == [0x0023, 0x0040])
        #expect(gui.tabBarState.workspaceTabs.map(\.flags.rawValue) == [0x0023, 0x0040])

        let displayedTabs = gui.tabBarState.displayTabs
        #expect(displayedTabs.map(\.id) == [41, 42])
        #expect(displayedTabs.map(\.label) == ["first.ex", "review.ex"])
        #expect(displayedTabs.map(\.groupId) == [7, 7])
        #expect(displayedTabs.map(\.isActive) == [false, true])
        #expect(displayedTabs.map(\.isDirty) == [true, false])
        #expect(displayedTabs.map(\.hasAttention) == [true, false])
        #expect(displayedTabs.map(\.isPinned) == [true, false])
        #expect(displayedTabs.map(\.isEphemeral) == [false, true])

        #expect(gui.sidebarHostState.activeSidebar?.semanticKind == .fileTree)
        #expect(gui.fileTreeState.visible)
        #expect(gui.statusBarState.gitBranch == "feature/publication")
        #expect(gui.gitStatusState.snapshot.branchName == "feature/publication")
    }

    @Test("guiWorkspaces replaces both independent owners from one presentation snapshot")
    @MainActor func guiWorkspacesReplacesBothOwners() throws {
        let (dispatcher, gui) = makeDispatcher()
        let workspaces = [
            Wire.WorkspaceEntry(id: 0, kind: 0, status: 1, flags: 0x0001, colorR: 0x11, colorG: 0x22, colorB: 0x33, tabCount: 2, draftCount: 3, conflictCount: 4, runningBackgroundCount: 5, label: "Manual", icon: "folder"),
            Wire.WorkspaceEntry(id: 9, kind: 1, status: 2, flags: 0x0002, colorR: 0x44, colorG: 0x55, colorB: 0x66, tabCount: 6, draftCount: 7, conflictCount: 8, runningBackgroundCount: 9, label: "Review", icon: "cpu"),
        ]
        let tabs = [
            Wire.WorkspaceTabEntry(id: 42, workspaceId: 9, kind: 0, flags: 0x003F, pathHash: 0x12345678, tintColorRGB: 0x7AA2F7, icon: "file-code", label: "first.ex", path: "/tmp/first.ex"),
            Wire.WorkspaceTabEntry(id: 43, workspaceId: 9, kind: 0, flags: 0x0040, pathHash: 0x87654321, tintColorRGB: 0, icon: "file", label: "untitled", path: ""),
        ]

        dispatcher.applyForTesting(.guiWorkspaces(version: 3, activeWorkspaceId: 9, mode: .fileTree, flags: WorkspaceFlags(rawValue: 0x05), workspaces: workspaces, visibleTabs: tabs))

        #expect(gui.workspaceState.activeWorkspaceId == 9)
        #expect(gui.tabBarState.activeWorkspaceId == 9)
        #expect(gui.workspaceState.viewMode == .fileTree)
        #expect(gui.tabBarState.workspaceMode == .fileTree)
        #expect(gui.workspaceState.flags.rawValue == 0x05)
        #expect(gui.tabBarState.workspaceFlags.rawValue == 0x05)
        #expect(gui.workspaceState.hasCanonicalPayload)
        #expect(gui.tabBarState.hasCanonicalWorkspaceTabs)
        #expect(gui.workspaceState.workspaces.map(\.id) == [0, 9])
        #expect(gui.tabBarState.workspaces.map(\.id) == [0, 9])
        #expect(gui.workspaceState.workspaces.map(\.agentStatus) == [.thinking, .executingTool])
        #expect(gui.tabBarState.workspaces.map(\.agentStatus) == [.thinking, .executingTool])
        #expect(gui.workspaceState.workspaces.map(\.flags.rawValue) == [0x0001, 0x0002])
        #expect(gui.tabBarState.workspaces.map(\.flags.rawValue) == [0x0001, 0x0002])
        #expect(gui.workspaceState.workspaces.map(\.tabCount) == [2, 6])
        #expect(gui.tabBarState.workspaces.map(\.tabCount) == [2, 6])
        #expect(gui.workspaceState.workspaces.map(\.draftCount) == [3, 7])
        #expect(gui.tabBarState.workspaces.map(\.draftCount) == [3, 7])
        #expect(gui.workspaceState.workspaces.map(\.conflictCount) == [4, 8])
        #expect(gui.tabBarState.workspaces.map(\.conflictCount) == [4, 8])
        #expect(gui.workspaceState.workspaces.map(\.runningBackgroundCount) == [5, 9])
        #expect(gui.tabBarState.workspaces.map(\.runningBackgroundCount) == [5, 9])
        #expect(gui.workspaceState.workspaces.map(\.label) == ["Manual", "Review"])
        #expect(gui.tabBarState.workspaces.map(\.label) == ["Manual", "Review"])
        #expect(gui.workspaceState.workspaces.map(\.icon) == ["folder", "cpu"])
        #expect(gui.tabBarState.workspaces.map(\.icon) == ["folder", "cpu"])
        #expect(gui.workspaceState.visibleTabs.map(\.id) == [42, 43])
        #expect(gui.tabBarState.workspaceTabs.map(\.id) == [42, 43])
        #expect(gui.workspaceState.visibleTabs.map(\.pathHash) == [0x12345678, 0x87654321])
        #expect(gui.tabBarState.workspaceTabs.map(\.pathHash) == [0x12345678, 0x87654321])
        #expect(gui.workspaceState.visibleTabs[0].tintColor != nil)
        #expect(gui.tabBarState.workspaceTabs[0].tintColor != nil)
        #expect(gui.workspaceState.visibleTabs[1].tintColor == nil)
        #expect(gui.tabBarState.workspaceTabs[1].tintColor == nil)

        dispatcher.applyForTesting(.guiWorkspaces(version: 0, activeWorkspaceId: 0, mode: .editor, flags: [], workspaces: [], visibleTabs: []))

        #expect(gui.workspaceState.activeWorkspaceId == 0)
        #expect(gui.tabBarState.activeWorkspaceId == 0)
        #expect(gui.workspaceState.workspaces.isEmpty)
        #expect(gui.tabBarState.workspaces.isEmpty)
        #expect(gui.workspaceState.visibleTabs.isEmpty)
        #expect(gui.tabBarState.workspaceTabs.isEmpty)
        #expect(!gui.workspaceState.hasCanonicalPayload)
        #expect(gui.tabBarState.hasCanonicalWorkspaceTabs)
    }

    @Test("rejected workspace replacement retains both owners' last-good snapshot")
    @MainActor func rejectedWorkspaceReplacementRetainsLastGoodSnapshot() {
        let (dispatcher, gui) = makeDispatcher()
        let originalWorkspace = Wire.WorkspaceEntry(id: 1, kind: 1, status: 1, flags: 0x0001, colorR: 0x11, colorG: 0x22, colorB: 0x33, tabCount: 1, draftCount: 0, conflictCount: 0, runningBackgroundCount: 0, label: "Original", icon: "cpu")
        let replacementWorkspace = Wire.WorkspaceEntry(id: 2, kind: 1, status: 2, flags: 0x0002, colorR: 0x44, colorG: 0x55, colorB: 0x66, tabCount: 2, draftCount: 1, conflictCount: 1, runningBackgroundCount: 1, label: "Replacement", icon: "cpu")

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWorkspaces(version: 1, activeWorkspaceId: 1, mode: .agent, flags: [.hasAttention], workspaces: [originalWorkspace], visibleTabs: []))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 1))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWorkspaces(version: 2, activeWorkspaceId: 2, mode: .fileTree, flags: WorkspaceFlags(rawValue: 2), workspaces: [replacementWorkspace], visibleTabs: []))
        dispatcher.dispatch(.commitFrame(frameSeq: 99, seq: 1))

        #expect(gui.workspaceState.activeWorkspaceId == 1)
        #expect(gui.tabBarState.activeWorkspaceId == 1)
        #expect(gui.workspaceState.workspaces.map(\.label) == ["Original"])
        #expect(gui.tabBarState.workspaces.map(\.label) == ["Original"])
        #expect(gui.workspaceState.viewMode == .agent)
        #expect(gui.tabBarState.workspaceMode == .agent)
        #expect(gui.workspaceState.flags == [.hasAttention])
        #expect(gui.tabBarState.workspaceFlags == [.hasAttention])
    }

    @Test("guiObservatory updates observatoryState")
    @MainActor func guiObservatoryRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let nodes = [Wire.ObservatoryNode(pid: "<0.1.0>", parentPid: "", name: "Minga.Supervisor", processClass: 0, depth: 0, memory: 1024, messageQueueLen: 0, reductions: 10, sparkline: [0, 0.5])]

        dispatcher.applyForTesting(.guiObservatory(visible: true, nodeCount: 1, nodes: nodes))

        #expect(gui.observatoryState.visible == true)
        #expect(gui.observatoryState.nodes.count == 1)
        #expect(gui.observatoryState.nodes[0].pid == "<0.1.0>")
        #expect(gui.observatoryState.nodes[0].sparkline == [0, 0.5])
    }

    @Test("guiObservatory hidden payload hides observatoryState")
    @MainActor func guiObservatoryHiddenRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let nodes = [Wire.ObservatoryNode(pid: "<0.1.0>", parentPid: "", name: "Minga.Supervisor", processClass: 0, depth: 0, memory: 1024, messageQueueLen: 0, reductions: 10, sparkline: [])]
        dispatcher.applyForTesting(.guiObservatory(visible: true, nodeCount: 1, nodes: nodes))

        dispatcher.applyForTesting(.guiObservatory(visible: false, nodeCount: 0, nodes: []))

        #expect(gui.observatoryState.visible == false)
        #expect(gui.observatoryState.nodes.isEmpty)
    }

    @Test("guiFileTree updates fileTreeState when entries present")
    @MainActor func guiFileTreeRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let entries = [wireFileTreeEntry(pathHash: 123, isDir: true, isExpanded: true, id: "/project/lib", path: "/project/lib", name: "lib", relPath: "lib")]
        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x03, treeState: 3, selectedId: "/project/lib", treeWidth: 30,
                                          rootPath: "/project", errorReason: "", entries: entries))

        #expect(gui.fileTreeState.visible == true)
        #expect(gui.fileTreeState.focused == true)
        #expect(gui.fileTreeState.treeState == .ready)
        #expect(gui.fileTreeState.entries.count == 1)
        #expect(gui.fileTreeState.entries[0].name == "lib")
        #expect(gui.fileTreeState.projectRoot == "/project")
    }

    @Test("guiFileTreeSelection updates selection and focus without replacing entries")
    @MainActor func guiFileTreeSelectionRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            wireFileTreeEntry(pathHash: 2, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x03, treeState: 3, selectedId: "/project/a", treeWidth: 30,
                                          rootPath: "/project", errorReason: "", entries: entries))

        dispatcher.applyForTesting(.guiFileTreeSelection(selectedId: "/project/b", focused: false))

        #expect(gui.fileTreeState.entries.count == 2)
        #expect(gui.fileTreeState.entries[0].id == "/project/a")
        #expect(gui.fileTreeState.entries[1].id == "/project/b")
        #expect(gui.fileTreeState.selectedId == "/project/b")
        #expect(gui.fileTreeState.selectedIndex == 1)
        #expect(gui.fileTreeState.focused == false)
        #expect(gui.fileTreeState.entries[0].isSelected == false)
        #expect(gui.fileTreeState.entries[1].isSelected == true)
        #expect(gui.fileTreeState.entries.allSatisfy { $0.isFocused == false })
    }

    @Test("guiFileTreeSelection ignores unknown selected id without clearing selection")
    @MainActor func guiFileTreeSelectionIgnoresUnknownId() throws {
        let (dispatcher, gui) = makeDispatcher()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a")
        ]
        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x03, treeState: 3, selectedId: "/project/a", treeWidth: 30,
                                          rootPath: "/project", errorReason: "", entries: entries))

        dispatcher.applyForTesting(.guiFileTreeSelection(selectedId: "/project/missing", focused: false))

        #expect(gui.fileTreeState.selectedId == "/project/a")
        #expect(gui.fileTreeState.selectedIndex == 0)
        #expect(gui.fileTreeState.focused == false)
        #expect(gui.fileTreeState.entries[0].isSelected == true)
        #expect(gui.fileTreeState.entries[0].isFocused == false)
    }

    @Test("file tree local navigation preview moves selection when eligible")
    @MainActor func fileTreeLocalNavigationPreviewMovesSelectionWhenEligible() throws {
        let (dispatcher, gui) = makeDispatcher()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            wireFileTreeEntry(pathHash: 2, isFocused: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x23, treeState: 3, selectedId: "/project/a", treeWidth: 30,
                                          rootPath: "/project", errorReason: "", entries: entries))

        let moved = dispatcher.previewFileTreeNavigation(codepoint: 106, modifiers: 0)

        #expect(moved == true)
        #expect(gui.fileTreeState.selectedId == "/project/b")
        #expect(gui.fileTreeState.selectedIndex == 1)
        #expect(gui.fileTreeState.entries[0].isSelected == false)
        #expect(gui.fileTreeState.entries[1].isSelected == true)
    }

    @Test("file tree local navigation preview is disabled without BEAM eligibility flag")
    @MainActor func fileTreeLocalNavigationPreviewRequiresEligibilityFlag() throws {
        let (dispatcher, gui) = makeDispatcher()
        let entries = [
            wireFileTreeEntry(pathHash: 1, isSelected: true, isFocused: true, id: "/project/a", path: "/project/a", name: "a", relPath: "a"),
            wireFileTreeEntry(pathHash: 2, isFocused: true, id: "/project/b", path: "/project/b", name: "b", relPath: "b")
        ]
        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x03, treeState: 3, selectedId: "/project/a", treeWidth: 30,
                                          rootPath: "/project", errorReason: "", entries: entries))

        let moved = dispatcher.previewFileTreeNavigation(codepoint: 106, modifiers: 0)

        #expect(moved == false)
        #expect(gui.fileTreeState.selectedId == "/project/a")
        #expect(gui.fileTreeState.selectedIndex == 0)
        #expect(gui.fileTreeState.entries[0].isSelected == true)
        #expect(gui.fileTreeState.entries[1].isSelected == false)
    }

    @Test("guiFileTree hides when explicit tree state is hidden")
    @MainActor func guiFileTreeHidesOnHiddenState() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x01, treeState: 3, selectedId: "/project/a", treeWidth: 30,
                                          rootPath: "/project", errorReason: "",
                                          entries: [wireFileTreeEntry(pathHash: 1, id: "/project/a", path: "/project/a", name: "a", relPath: "a")]))
        #expect(gui.fileTreeState.visible == true)

        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x00, treeState: 0, selectedId: "", treeWidth: 0,
                                          rootPath: "/project", errorReason: "", entries: []))
        #expect(gui.fileTreeState.visible == false)
        #expect(gui.fileTreeState.projectRoot == "/project")
    }

    @Test("guiFileTree clears project root when hidden payload has no root")
    @MainActor func guiFileTreeClearsRootOnHiddenPayload() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x01, treeState: 3, selectedId: "/project/a", treeWidth: 30,
                                          rootPath: "/project", errorReason: "",
                                          entries: [wireFileTreeEntry(pathHash: 1, id: "/project/a", path: "/project/a", name: "a", relPath: "a")]))

        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x00, treeState: 0, selectedId: "", treeWidth: 0,
                                          rootPath: "", errorReason: "", entries: []))

        #expect(gui.fileTreeState.visible == false)
        #expect(gui.fileTreeState.projectRoot == "")
    }

    @Test("guiFileTree keeps an empty visible tree open")
    @MainActor func guiFileTreeKeepsEmptyVisibleTreeOpen() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x11, treeState: 2, selectedId: "", treeWidth: 30,
                                          rootPath: "/empty-project", errorReason: "", entries: []))

        #expect(gui.fileTreeState.visible == true)
        #expect(gui.fileTreeState.treeState == .empty)
        #expect(gui.fileTreeState.entries.isEmpty)
        #expect(gui.fileTreeState.projectRoot == "/empty-project")
    }

    @Test("guiFileTree preserves loading and error states with empty entries")
    @MainActor func guiFileTreePreservesLoadingAndErrorStates() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x01, treeState: 1, selectedId: "", treeWidth: 30,
                                          rootPath: "/project", errorReason: "", entries: []))
        #expect(gui.fileTreeState.visible == true)
        #expect(gui.fileTreeState.treeState == .loading)

        dispatcher.applyForTesting(.guiFileTree(version: 2, treeFlags: 0x01, treeState: 4, selectedId: "", treeWidth: 30,
                                          rootPath: "/project", errorReason: "permission denied", entries: []))
        #expect(gui.fileTreeState.visible == true)
        #expect(gui.fileTreeState.treeState == .error)
        #expect(gui.fileTreeState.errorReason == "permission denied")
    }

    @Test("guiGitStatus updates state when repo has entries")
    @MainActor func guiGitStatusRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let rawEntries = [
            Wire.GitStatusEntry(pathHash: 12345, section: 1, status: 1, path: "lib/editor.ex")
        ]
        dispatcher.applyForTesting(.guiGitStatus(repoState: 0, syncing: false, ahead: 2, behind: 0,
                                           branchName: "main", entries: rawEntries, toast: nil, entryBasePath: "", lastCommitMessage: "", stashCount: 4, panelID: 41, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.visible == true)
        #expect(gui.gitStatusState.snapshot.panelID == 41)
        #expect(gui.gitStatusState.snapshot.commitTargetID == 101)
        #expect(gui.gitStatusState.snapshot.branchName == "main")
        #expect(gui.gitStatusState.snapshot.ahead == 2)
        #expect(gui.gitStatusState.snapshot.stashCount == 4)
        #expect(gui.gitStatusState.snapshot.changedEntries.count == 1)
        #expect(gui.gitStatusState.snapshot.changedEntries[0].path == "lib/editor.ex")
    }

    @Test("git status refresh rotates the panel but preserves the commit target session")
    @MainActor func guiGitStatusRefreshPreservesLocalSession() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiGitStatus(repoState: 0, syncing: false, ahead: 0, behind: 0,
                                          branchName: "main", entries: [], toast: nil, entryBasePath: "/repo", lastCommitMessage: "old subject", stashCount: 0, panelID: 41, commitTargetID: 101))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        gui.gitStatusState.updateDraft("typed subject\n\nbody", for: 41)
        gui.gitStatusState.setAmendMode(true, for: 41)
        gui.gitStatusState.toggleSection(.changed)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiGitStatus(repoState: 0, syncing: true, ahead: 3, behind: 1,
                                          branchName: "main", entries: [], toast: nil, entryBasePath: "/repo", lastCommitMessage: "new subject", stashCount: 2, panelID: 42, commitTargetID: 101))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.gitStatusState.snapshot.branchName == "main")
        #expect(gui.gitStatusState.snapshot.panelID == 42)
        #expect(gui.gitStatusState.snapshot.commitTargetID == 101)
        #expect(gui.gitStatusState.snapshot.lastCommitMessage == "new subject")
        #expect(gui.gitStatusState.snapshot.ahead == 3)
        #expect(gui.gitStatusState.session.draft == "typed subject\n\nbody")
        #expect(gui.gitStatusState.session.amendMode == true)
        #expect(gui.gitStatusState.session.collapsedSections == [.changed])
        #expect(gui.gitStatusState.canSubmit)
    }

    @Test("rejected frame preserves last-good git snapshot and local session")
    @MainActor func rejectedFramePreservesGitStatusAuthorities() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiGitStatus(repoState: 0, syncing: false, ahead: 0, behind: 0,
                                          branchName: "last-good", entries: [], toast: nil, entryBasePath: "/repo", lastCommitMessage: "last good subject", stashCount: 0, panelID: 41, commitTargetID: 101))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        gui.gitStatusState.updateDraft("local draft", for: 41)
        gui.gitStatusState.toggleSection(.staged)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiGitStatus(repoState: 0, syncing: true, ahead: 9, behind: 0,
                                          branchName: "rejected", entries: [], toast: nil, entryBasePath: "/other", lastCommitMessage: "rejected subject", stashCount: 4, panelID: 42, commitTargetID: 102))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.gitStatusState.snapshot.branchName == "last-good")
        #expect(gui.gitStatusState.snapshot.panelID == 41)
        #expect(gui.gitStatusState.snapshot.commitTargetID == 101)
        #expect(gui.gitStatusState.snapshot.lastCommitMessage == "last good subject")
        #expect(gui.gitStatusState.session.draft == "local draft")
        #expect(gui.gitStatusState.session.collapsedSections == [.staged])
    }

    @Test("guiGitStatus hides when no panel token is installed")
    @MainActor func guiGitStatusHidesOnClearSignal() throws {
        let (dispatcher, gui) = makeDispatcher()
        // First show it with real data
        let rawEntries = [
            Wire.GitStatusEntry(pathHash: 12345, section: 1, status: 1, path: "lib/editor.ex")
        ]
        dispatcher.applyForTesting(.guiGitStatus(repoState: 0, syncing: false, ahead: 0, behind: 0,
                                           branchName: "main", entries: rawEntries, toast: nil, entryBasePath: "", lastCommitMessage: "", stashCount: 0, panelID: 41, commitTargetID: 101))
        #expect(gui.gitStatusState.snapshot.visible == true)

        // Syncing and toast can update even after the installed panel closes.
        dispatcher.applyForTesting(.guiGitStatus(repoState: 1, syncing: true, ahead: 0, behind: 0,
                                           branchName: "", entries: [], toast: (message: "Push failed", level: 1, action: 1), entryBasePath: "", lastCommitMessage: "", stashCount: 0, panelID: 0, commitTargetID: 0))
        #expect(gui.gitStatusState.snapshot.visible == false)
        #expect(gui.gitStatusState.snapshot.panelID == 0)
        #expect(gui.gitStatusState.snapshot.commitTargetID == 0)
        #expect(gui.gitStatusState.snapshot.syncing == true)
        #expect(gui.gitStatusState.snapshot.toastMessage == "Push failed")
        #expect(gui.gitStatusState.snapshot.toastAction == .pullAndRetry)
    }

    @Test("guiGitStatus keeps unknown git status entries")
    @MainActor func guiGitStatusKeepsUnknownStatus() throws {
        let (dispatcher, gui) = makeDispatcher()
        let rawEntries = [
            Wire.GitStatusEntry(pathHash: 12345, section: 1, status: 0, path: "lib/unknown.ex"),
            Wire.GitStatusEntry(pathHash: 12346, section: 1, status: 99, path: "lib/invalid-status.ex")
        ]
        dispatcher.applyForTesting(.guiGitStatus(repoState: 0, syncing: false, ahead: 0, behind: 0,
                                           branchName: "main", entries: rawEntries, toast: nil, entryBasePath: "", lastCommitMessage: "", stashCount: 0, panelID: 41, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.changedEntries.count == 2)
        #expect(gui.gitStatusState.snapshot.changedEntries[0].status == .unknown)
        #expect(gui.gitStatusState.snapshot.changedEntries[1].status == .unknown)
    }

    @Test("guiGitStatus drops entries with invalid sections")
    @MainActor func guiGitStatusDropsInvalidSections() throws {
        let (dispatcher, gui) = makeDispatcher()
        let rawEntries = [
            Wire.GitStatusEntry(pathHash: 12345, section: 99, status: 1, path: "lib/bad-section.ex")
        ]
        dispatcher.applyForTesting(.guiGitStatus(repoState: 0, syncing: false, ahead: 0, behind: 0,
                                           branchName: "main", entries: rawEntries, toast: nil, entryBasePath: "", lastCommitMessage: "", stashCount: 0, panelID: 41, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.totalCount == 0)
    }

    @Test("guiGitStatus shows an installed not-a-repo panel without a project root")
    @MainActor func guiGitStatusShowsNotARepoPanel() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.applyForTesting(.guiGitStatus(repoState: 1, syncing: false, ahead: 0, behind: 0,
                                           branchName: "", entries: [], toast: nil, entryBasePath: "", lastCommitMessage: "", stashCount: 0, panelID: 41, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.visible == true)
        #expect(gui.gitStatusState.snapshot.repoState == .notARepo)
        #expect(gui.gitStatusState.snapshot.panelID == 41)
    }

    @Test("guiGitStatus shows panel for normal repo with clean working tree")
    @MainActor func guiGitStatusShowsCleanRepo() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiGitStatus(repoState: 0, syncing: false, ahead: 0, behind: 0,
                                           branchName: "main", entries: [], toast: nil, entryBasePath: "", lastCommitMessage: "", stashCount: 0, panelID: 41, commitTargetID: 101))
        #expect(gui.gitStatusState.snapshot.visible == true)
        #expect(gui.gitStatusState.snapshot.branchName == "main")
    }

    @Test("guiGitStatus preserves toast message when metadata is unknown")
    @MainActor func guiGitStatusToastFallback() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiGitStatus(repoState: 0, syncing: false, ahead: 0, behind: 0,
                                           branchName: "main", entries: [], toast: (message: "Remote failed", level: 99, action: 99), entryBasePath: "", lastCommitMessage: "", stashCount: 0, panelID: 41, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.toastMessage == "Remote failed")
        #expect(gui.gitStatusState.snapshot.toastLevel == .error)
        #expect(gui.gitStatusState.snapshot.toastAction == .none)

        dispatcher.applyForTesting(.guiGitStatus(repoState: 0, syncing: false, ahead: 0, behind: 0,
                                           branchName: "main", entries: [], toast: nil, entryBasePath: "", lastCommitMessage: "", stashCount: 0, panelID: 42, commitTargetID: 101))

        #expect(gui.gitStatusState.snapshot.toastMessage == nil)
        #expect(gui.gitStatusState.snapshot.toastLevel == .success)
        #expect(gui.gitStatusState.snapshot.toastAction == .none)
    }

    @Test("guiCompletion visible updates completionState")
    @MainActor func guiCompletionVisible() throws {
        let (dispatcher, gui) = makeDispatcher()
        let items = [Wire.CompletionItem(kind: 1, label: "def", detail: "keyword")]
        dispatcher.applyForTesting(.guiCompletion(visible: true, anchorRow: 5, anchorCol: 10,
                                            selectedIndex: 0, items: items, documentation: "Defines a function."))

        #expect(gui.completionState.content?.items.count == 1)
        #expect(gui.completionState.content?.anchorRow == 5)
        #expect(gui.completionState.content?.documentation == "Defines a function.")
    }

    @Test("guiCompletion hidden clears completionState")
    @MainActor func guiCompletionHidden() throws {
        let (dispatcher, gui) = makeDispatcher()
        // Show then hide
        let items = [Wire.CompletionItem(kind: 1, label: "def", detail: "keyword")]
        dispatcher.applyForTesting(.guiCompletion(visible: true, anchorRow: 5, anchorCol: 10,
                                            selectedIndex: 0, items: items, documentation: "doc"))
        dispatcher.applyForTesting(.guiCompletion(visible: false, anchorRow: 0, anchorCol: 0,
                                            selectedIndex: 0, items: [], documentation: ""))

        #expect(gui.completionState.content == nil)
    }

    @Test("completion replacement and hide cannot leak preview or documentation")
    @MainActor func guiCompletionReplacementLifecycle() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiCompletion(
            visible: true, anchorRow: 2, anchorCol: 3, selectedIndex: 0,
            items: [
                Wire.CompletionItem(kind: 1, label: "old", detail: ""),
                Wire.CompletionItem(kind: 1, label: "old second", detail: ""),
            ],
            documentation: "old docs"
        ))
        #expect(gui.completionState.previewNavigation(delta: 1))

        dispatcher.applyForTesting(.guiCompletion(
            visible: true, anchorRow: 7, anchorCol: 8, selectedIndex: 0,
            items: [Wire.CompletionItem(kind: 2, label: "replacement", detail: "")],
            documentation: "replacement docs"
        ))

        #expect(gui.completionState.content?.items.map(\.label) == ["replacement"])
        #expect(gui.completionState.content?.previewSelectedIndex == nil)
        #expect(gui.completionState.content?.documentation == "replacement docs")

        dispatcher.applyForTesting(.guiCompletion(visible: false, anchorRow: 0, anchorCol: 0, selectedIndex: 0, items: [], documentation: ""))
        #expect(gui.completionState.content == nil)
    }

    @Test("guiWhichKey visible updates whichKeyState")
    @MainActor func guiWhichKeyVisible() throws {
        let (dispatcher, gui) = makeDispatcher()
        let model = Wire.WhichKey(visible: true, path: "SPC", breadcrumb: [.init(key: "SPC", path: "SPC")],
                                  entries: [.init(kind: 0, key: "f", label: "Find file")])
        dispatcher.applyForTesting(.guiWhichKey(model))

        #expect(gui.whichKeyState.visible == true)
        #expect(gui.whichKeyState.path == "SPC")
        #expect(gui.whichKeyState.entries.count == 1)
    }

    @Test("guiWhichKey hidden clears whichKeyState")
    @MainActor func guiWhichKeyHidden() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiWhichKey(.hidden))
        #expect(gui.whichKeyState.visible == false)
    }

    @Test("guiStatusBar updates statusBarState and clears safeMode")
    @MainActor func guiStatusBarRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiStatusBar(StatusBarUpdate(contentKind: 0, mode: 1, cursorLine: 42,
                                           cursorCol: 9, lineCount: 500, flags: 0x0B,
                                           lspStatus: 1, gitBranch: "main",
                                           message: "-- INSERT --", filetype: "elixir",
                                           errorCount: 3, warningCount: 7,
                                           modelName: "", messageCount: 0, sessionStatus: 0,
                                           infoCount: 1, hintCount: 2,
                                           macroRecording: 0, parserStatus: 0, agentStatus: 0,
                                           activeToolName: "",
                                           gitAdded: 5, gitModified: 3, gitDeleted: 1,
                                           icon: "", iconColorR: 0, iconColorG: 0, iconColorB: 0,
                                           filename: "editor.ex",
                                           backgroundSubagentCount: 0, backgroundSubagentLabel: "",
                                           indent: .init(kind: 1, size: 4),
                                           modelineLeftSegments: [Wire.StatusBarSegment(id: 0, text: " NORMAL ", fgColor: 0xFFFFFF, bgColor: 0x000000, attrs: 1, command: "")],
                                           modelineRightSegments: [],
                                           selection: .init(mode: 2, size: 3))))

        #expect(gui.statusBarState.mode == .insert)
        #expect(gui.statusBarState.cursorLine == 42)
        #expect(gui.statusBarState.flags.contains(.safeMode))
        #expect(gui.statusBarState.gitBranch == "main")
        #expect(gui.statusBarState.filetype == "elixir")
        #expect(gui.statusBarState.errorCount == 3)
        #expect(gui.statusBarState.indent.kind == 1)
        #expect(gui.statusBarState.indent.size == 4)
        #expect(gui.statusBarState.modelineLeftSegments.count == 1)
        #expect(gui.statusBarState.modelineLeftSegments[0].text == " NORMAL ")
        #expect(gui.statusBarState.selection.mode == 2)
        #expect(gui.statusBarState.selection.size == 3)
        #expect(gui.statusBarState.activeToolName.isEmpty)

        dispatcher.applyForTesting(.guiStatusBar(StatusBarUpdate(contentKind: 0, mode: 1, cursorLine: 42,
                                           cursorCol: 9, lineCount: 500, flags: 0x03,
                                           lspStatus: 1, gitBranch: "main",
                                           message: "-- INSERT --", filetype: "elixir",
                                           errorCount: 3, warningCount: 7,
                                           modelName: "", messageCount: 0, sessionStatus: 0,
                                           infoCount: 1, hintCount: 2,
                                           macroRecording: 0, parserStatus: 0, agentStatus: 0,
                                           activeToolName: "",
                                           gitAdded: 5, gitModified: 3, gitDeleted: 1,
                                           icon: "", iconColorR: 0, iconColorG: 0, iconColorB: 0,
                                           filename: "editor.ex",
                                           backgroundSubagentCount: 0, backgroundSubagentLabel: "",
                                           indent: .init(kind: 1, size: 4),
                                           modelineLeftSegments: [Wire.StatusBarSegment(id: 0, text: " NORMAL ", fgColor: 0xFFFFFF, bgColor: 0x000000, attrs: 1, command: "")],
                                           modelineRightSegments: [],
                                           selection: .init(mode: 2, size: 3))))

        #expect(!gui.statusBarState.flags.contains(.safeMode))
    }

    @Test("guiStatusBar agent variant populates background buffer fields")
    @MainActor func guiStatusBarAgentRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiStatusBar(StatusBarUpdate(contentKind: 1, mode: 0, cursorLine: 11,
                                           cursorCol: 6, lineCount: 100, flags: 0x03,
                                           lspStatus: 1, gitBranch: "feat/agent",
                                           message: "", filetype: "elixir",
                                           errorCount: 1, warningCount: 2,
                                           modelName: "claude-3-5-sonnet", messageCount: 7, sessionStatus: 1,
                                           infoCount: 0, hintCount: 1,
                                           macroRecording: 0, parserStatus: 0, agentStatus: 1,
                                           activeToolName: "read_file",
                                           gitAdded: 3, gitModified: 2, gitDeleted: 0,
                                           icon: "", iconColorR: 0, iconColorG: 0, iconColorB: 0,
                                           filename: "editor.ex",
                                           backgroundSubagentCount: 2, backgroundSubagentLabel: "session-2: tests",
                                           modelineLeftSegments: [], modelineRightSegments: [])))

        #expect(gui.statusBarState.contentKind == .agent)
        #expect(gui.statusBarState.isAgentWindow == true)
        #expect(gui.statusBarState.modelName == "claude-3-5-sonnet")
        #expect(gui.statusBarState.messageCount == 7)
        // Background buffer fields populated
        #expect(gui.statusBarState.cursorLine == 11)
        #expect(gui.statusBarState.gitBranch == "feat/agent")
        #expect(gui.statusBarState.filetype == "elixir")
        #expect(gui.statusBarState.errorCount == 1)
        #expect(gui.statusBarState.gitAdded == 3)
        #expect(gui.statusBarState.activeToolName == "read_file")
        #expect(gui.statusBarState.backgroundSubagentCount == 2)
        #expect(gui.statusBarState.backgroundSubagentLabel == "session-2: tests")
    }

    @Test("guiBreadcrumb updates breadcrumbState")
    @MainActor func guiBreadcrumbRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiBreadcrumb(segments: ["lib", "minga", "editor.ex"]))

        #expect(gui.breadcrumbState.segments == ["lib", "minga", "editor.ex"])
    }

    @Test("guiPicker visible updates pickerState")
    @MainActor func guiPickerVisible() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiPicker(visible: true, selectedIndex: 0, filteredCount: 5,
                                        totalCount: 100, title: "Find File", query: "edi",
                                        hasPreview: false, items: [], modePrefix: ">", loadStatus: .ready,
                                        queryGeneration: 7, acknowledgedQueryEditSeq: 11, activationGeneration: 13))

        #expect(gui.pickerState.visible == true)
        #expect(gui.pickerState.title == "Find File")
        #expect(gui.pickerState.query == "edi")
        #expect(gui.pickerState.queryGeneration == 7)
        #expect(gui.pickerState.acknowledgedQueryEditSeq == 11)
        #expect(gui.pickerState.modePrefix == ">")
    }

    @Test("picker local preview moves only for the keys the BEAM lists as movement")
    @MainActor func pickerLocalPreviewFollowsBEAMMovementKeys() throws {
        let (dispatcher, gui) = makeDispatcher()
        let items = (0..<5).map {
            Wire.PickerItem(iconColor: 0, flags: 0, label: "item\($0)", description: "", annotation: "", matchPositions: [], activationID: UInt32($0 + 1))
        }
        let keys = [
            Wire.PickerKey(codepoint: 106, modifiers: 0x02, delta: 1),
            Wire.PickerKey(codepoint: 107, modifiers: 0x02, delta: -1),
            Wire.PickerKey(codepoint: 57_353, modifiers: 0, delta: 1)
        ]
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiPicker(visible: true, selectedIndex: 2, filteredCount: 5,
                                       totalCount: 5, title: "Find File", query: "",
                                       hasPreview: false, items: items, modePrefix: "", loadStatus: .ready,
                                       queryGeneration: 7, acknowledgedQueryEditSeq: 0, activationGeneration: 7, keys: keys))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        // Plain j and k type into the query on the BEAM, so they never move the preview.
        #expect(dispatcher.previewPickerNavigation(codepoint: 106, modifiers: 0, sequence: 1) == false)
        #expect(dispatcher.previewPickerNavigation(codepoint: 107, modifiers: 0, sequence: 2) == false)
        // ↑ is not in this picker's list, for example after a user unbound it.
        #expect(dispatcher.previewPickerNavigation(codepoint: 57_352, modifiers: 0, sequence: 3) == false)
        #expect(gui.pickerState.effectiveSelectedIndex == 2)

        // Wait for the BEAM to confirm the raw keys before predicting another move.
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiPickerSelection(generation: 7, selectedItemID: 3))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 3))

        #expect(dispatcher.previewPickerNavigation(codepoint: 106, modifiers: 0x02, sequence: 4))
        #expect(gui.pickerState.effectiveSelectedIndex == 3)
        #expect(dispatcher.previewPickerNavigation(codepoint: 107, modifiers: 0x02, sequence: 5))
        #expect(dispatcher.previewPickerNavigation(codepoint: 57_353, modifiers: 0, sequence: 6))
        #expect(gui.pickerState.effectiveSelectedIndex == 3)
        #expect(gui.pickerState.selectedIndex == 2)
    }

    @Test("guiPicker hidden clears pickerState")
    @MainActor func guiPickerHidden() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiPicker(visible: true, selectedIndex: 0, filteredCount: 5,
                                        totalCount: 100, title: "Find File", query: "edi",
                                        hasPreview: false, items: [], modePrefix: ">", loadStatus: .ready,
                                        queryGeneration: 7, acknowledgedQueryEditSeq: 11, activationGeneration: 13))
        dispatcher.applyForTesting(.guiPicker(visible: false, selectedIndex: 0, filteredCount: 0,
                                        totalCount: 0, title: "", query: "",
                                        hasPreview: false, items: [], modePrefix: "", loadStatus: .ready,
                                        queryGeneration: 0, acknowledgedQueryEditSeq: 0, activationGeneration: 0))

        #expect(gui.pickerState.visible == false)
        #expect(gui.pickerState.items.isEmpty)
        #expect(gui.pickerState.modePrefix.isEmpty)
    }

    @Test("guiAgentChat updates chrome and leaves resident messages unchanged")
    @MainActor func guiAgentChatVisible() throws {
        let (dispatcher, gui) = makeDispatcher()
        gui.agentChatState.applyTranscript(mode: 0, epoch: 1, baseCount: 0, messages: [
            Wire.ChatMessage(beamId: 1, content: .user(text: "hello"))
        ])
        dispatcher.applyForTesting(.guiAgentChat(visible: true, status: .thinking, model: "claude",
                                           thinkingLevel: "medium", prompt: "Fix this", promptLineCount: 1,
                                           promptCursorLine: 0, promptCursorCol: 0,
                                           promptMode: .insert, promptVisibleRows: 1,
                                           promptCompletion: nil, pendingToolName: nil,
                                           pendingToolSummary: ""))

        #expect(gui.agentChatState.visible == true)
        #expect(gui.agentChatState.model == "claude")
        #expect(gui.agentChatState.thinkingLevel == "medium")
        #expect(gui.agentChatState.messages.map(\.id) == [1])
    }

    @Test("guiAgentTranscript populates agentChatState messages")
    @MainActor func guiAgentTranscriptPopulatesMessages() throws {
        let (dispatcher, gui) = makeDispatcher()
        // Chrome frame first (visible), then the resident transcript stream.
        dispatcher.applyForTesting(.guiAgentChat(visible: true, status: .thinking, model: "claude",
                                           thinkingLevel: "medium", prompt: "", promptLineCount: 1,
                                           promptCursorLine: 0, promptCursorCol: 0,
                                           promptMode: .insert, promptVisibleRows: 1,
                                           promptCompletion: nil, pendingToolName: nil,
                                           pendingToolSummary: ""))
        dispatcher.applyForTesting(.guiAgentTranscript(mode: 0, epoch: 3, truncated: false, trimFront: 0, baseCount: 0, messages: [
            Wire.ChatMessage(beamId: 1, content: .user(text: "hello")),
            Wire.ChatMessage(beamId: 2, content: .assistant(text: "hi"))
        ]))

        #expect(gui.agentChatState.messages.map(\.id) == [1, 2])
        #expect(gui.agentChatState.transcriptEpoch == 3)
    }

    @Test("guiAgentChat hidden clears agentChatState")
    @MainActor func guiAgentChatHidden() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiAgentChat(visible: false, status: .idle, model: "",
                                           thinkingLevel: "", prompt: "", promptLineCount: 1,
                                           promptCursorLine: 0, promptCursorCol: 0,
                                           promptMode: .normal, promptVisibleRows: 1,
                                           promptCompletion: nil, pendingToolName: nil,
                                           pendingToolSummary: ""))

        #expect(gui.agentChatState.visible == false)
        #expect(gui.agentChatState.messages.isEmpty)
    }

    @Test("guiBottomPanel visible updates bottomPanelState and appends entries")
    @MainActor func guiBottomPanelVisible() throws {
        let (dispatcher, gui) = makeDispatcher()
        let tabs = [Wire.BottomPanelTab(tabType: 0, name: "Messages")]
        let entries = [Wire.MessageEntry(streamInstance: 1, id: 1, level: 1, subsystem: 0,
                                       timestampSecs: 3600, filePath: "", text: "test")]
        dispatcher.applyForTesting(.guiBottomPanel(visible: true, activeTabIndex: 0,
                                             heightPercent: 30, filterPreset: 0,
                                             tabs: tabs, entries: entries))

        #expect(gui.bottomPanelState.visible == true)
        #expect(gui.bottomPanelState.tabs.count == 1)
        #expect(gui.bottomPanelState.messagesState.entries.count == 1)
    }

    @Test("guiBottomPanel hidden hides bottomPanelState")
    @MainActor func guiBottomPanelHidden() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.applyForTesting(.guiBottomPanel(visible: false, activeTabIndex: 0,
                                             heightPercent: 30, filterPreset: 0,
                                             tabs: [], entries: []))
        #expect(gui.bottomPanelState.visible == false)
    }


    @Test("guiWindowContent stores content in guiState")
    @MainActor func guiWindowContentRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let content = try GUIWindowContent(
            windowId: 7, fullRefresh: true,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )
        dispatcher.applyForTesting(.guiWindowContent(data: content))

        #expect(gui.windowContents[7] != nil)
        #expect(gui.windowContents[7]?.cursorRow == 5)
    }

    @Test("reset-required scroll presentation clears local smooth-scroll state once per promoted frame")
    @MainActor func resetRequiredScrollPresentationClearsLocalStateOnce() throws {
        var resetCount = 0
        let (dispatcher, gui) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { resetCount += 1 }
        }

        let resetPresentation = GUIScrollPresentation(
            windowId: 7,
            resetRequired: true,
            anchorTop: 5,
            anchorLeft: 2,
            anchorVisualRowOffset: 0,
            visibleStartLine: 5,
            visibleEndLine: 8,
            overscanStartLine: 4,
            overscanEndLine: 9,
            contentEpoch: 42,
            layoutGeneration: 77
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: resetPresentation
        )))
        #expect(resetCount == 1)

        dispatcher.applyForTesting(.guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 42,
            cursorVisible: true, cursorRow: 5, cursorCol: 10,
            cursorShape: .beam, cursorline: nil
        )))
        #expect(resetCount == 1)

        gui.windowContents[7] = try GUIWindowContent(
            windowId: 7, fullRefresh: false, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )

        dispatcher.applyForTesting(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 7,
            contentEpoch: 42,
            cursorVisible: true,
            cursorRow: 5,
            cursorCol: 10,
            cursorShape: .beam,
            scrollLeft: 0,
            rows: [],
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: [],
            lineAnnotations: [],
            paneGeometry: nil,
            cursorline: nil,
            scrollPresentation: resetPresentation
        )))
        #expect(resetCount == 2)
    }

    @Test("layoutGeneration-only change fires scroll presentation discard")
    @MainActor func layoutGenerationChangeFiresDiscard() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: base
        )))
        #expect(discardCount == 0)

        let bumped = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 2
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: bumped
        )))
        #expect(discardCount == 1)
    }

    @Test("identical anchor key does not fire scroll presentation discard")
    @MainActor func identicalAnchorKeyDoesNotDiscard() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let presentation = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: presentation
        )))
        #expect(discardCount == 0)

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 6, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: presentation
        )))
        #expect(discardCount == 0)
    }

    @Test("identical anchor key with a newer scroll_seq still fires discard (#2661 race case)")
    @MainActor func newerScrollSeqDiscardsEvenWithSameAnchorKey() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1, scrollSeq: 3
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: base
        )))
        #expect(discardCount == 0)

        // A BEAM-initiated jump (search, ctrl-d, zz) races a local scroll report
        // and coincidentally lands back on the exact same anchor key. Without
        // the scroll_seq check this would be indistinguishable from an echo of
        // the frontend's own report and would wrongly keep the stale local offset.
        let coincidentallySameAnchor = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1, scrollSeq: 4
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: coincidentallySameAnchor
        )))
        #expect(discardCount == 1)
    }

    @Test("an unchanged or lower scroll_seq with the same anchor key does not discard")
    @MainActor func unchangedScrollSeqDoesNotDiscard() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1, scrollSeq: 5
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: base
        )))
        #expect(discardCount == 0)

        // Same scroll_seq: this is the routine echo-loop case (#2661) — the
        // wheel report kept the cursor inside scrolloff, so the BEAM committed
        // the same anchor and did not advance the authority sequence.
        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: base
        )))
        #expect(discardCount == 0)
    }

    @Test("ordinary anchor movement preserves local scroll presentation")
    @MainActor func anchorEchoPreservesPresentation() throws {
        var discardCount = 0
        let (dispatcher, _) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { discardCount += 1 }
        }

        let base = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 10, visibleEndLine: 20,
            overscanStartLine: 5, overscanEndLine: 25,
            contentEpoch: 42, layoutGeneration: 1
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: base
        )))
        #expect(discardCount == 0)

        let shifted = GUIScrollPresentation(
            windowId: 7, resetRequired: false,
            anchorTop: 15, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 15, visibleEndLine: 25,
            overscanStartLine: 10, overscanEndLine: 30,
            contentEpoch: 42, layoutGeneration: 1
        )

        dispatcher.applyForTesting(.guiWindowContent(data: try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .beam,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: shifted
        )))
        #expect(discardCount == 0)
    }

    @Test("guiWindowOverlayDelta updates matching retained content")
    @MainActor func guiWindowOverlayDeltaRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        gui.windowContents[7] = try GUIWindowContent(
            windowId: 7, fullRefresh: false, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .block,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )

        dispatcher.applyForTesting(.guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: false,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam,
            cursorline: GUICursorline(row: 6, bg: 0x112233)
        )))

        #expect(gui.windowContents[7]?.cursorVisible == false)
        #expect(gui.windowContents[7]?.cursorRow == 6)
        #expect(gui.windowContents[7]?.cursorCol == 11)
        #expect(gui.windowContents[7]?.cursorShape == .beam)
        #expect(gui.windowContents[7]?.cursorline == GUICursorline(row: 6, bg: 0x112233))
        #expect(gui.windowContents[7] != nil)
    }

    @Test("guiWindowOverlayDelta clears retained cursorline when cursorline is omitted")
    @MainActor func guiWindowOverlayDeltaClearsRetainedCursorline() throws {
        let (dispatcher, gui) = makeDispatcher()
        gui.windowContents[7] = try GUIWindowContent(
            windowId: 7, fullRefresh: false, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .block,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            cursorline: GUICursorline(row: 5, bg: 0x112233)
        )

        dispatcher.applyForTesting(.guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam,
            cursorline: nil
        )))

        #expect(gui.windowContents[7]?.cursorline == nil)
        #expect(gui.windowContents[7]?.cursorRow == 6)
        #expect(gui.windowContents[7]?.cursorCol == 11)
        #expect(gui.windowContents[7]?.cursorShape == .beam)
        #expect(gui.windowContents[7] != nil)
    }

    @Test("stale guiWindowOverlayDelta is ignored without marking the window live")
    @MainActor func staleGuiWindowOverlayDeltaIgnored() throws {
        let (dispatcher, gui) = makeDispatcher()
        let content = try GUIWindowContent(
            windowId: 7, fullRefresh: false, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .block,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )
        gui.windowContents[7] = content

        dispatcher.applyForTesting(.guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 41, cursorVisible: false,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam,
            cursorline: nil
        )))

        #expect(gui.windowContents[7] === content)
    }

    @Test("guiWindowOverlayDelta without retained content is ignored")
    @MainActor func missingGuiWindowOverlayDeltaIgnored() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.applyForTesting(.guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: false,
            cursorRow: 6, cursorCol: 11, cursorShape: .beam,
            cursorline: nil
        )))

        #expect(gui.windowContents[7] == nil)
    }

    @Test("guiWindowRowsDelta updates retained rows and marks window live")
    @MainActor func guiWindowRowsDeltaRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let retained = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 11, text: "old", spans: [])
        let replacement = GUIVisualRow(kind: .normal, rowId: 2, bufLine: 1, contentHash: 22, text: "new", spans: [])
        gui.windowContents[7] = try GUIWindowContent(
            windowId: 7, fullRefresh: false, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .block,
            rows: [retained], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )

        dispatcher.applyForTesting(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 7,
            contentEpoch: 42,
            cursorVisible: true,
            cursorRow: 6,
            cursorCol: 11,
            cursorShape: .beam,
            scrollLeft: 2,
            rows: [.reference(rowId: 1, contentHash: 11), .full(replacement)],
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: [],
            lineAnnotations: [],
            paneGeometry: nil,
            cursorline: nil
        )))

        #expect(gui.windowContents[7]?.rows.map(\.text) == ["old", "new"])
        #expect(gui.windowContents[7]?.scrollLeft == 2)
        #expect(gui.windowContents[7]?.cursorShape == .beam)
        #expect(gui.windowContents[7] != nil)
    }

    @Test("guiWindowViewportDelta updates retained rows and marks window live")
    @MainActor func guiWindowViewportDeltaRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let retained = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 11, text: "old", spans: [])
        gui.windowContents[7] = try GUIWindowContent(
            windowId: 7, fullRefresh: false, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .block,
            rows: [retained], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )

        dispatcher.applyForTesting(.guiWindowViewportDelta(data: GUIWindowRowsDelta(
            windowId: 7,
            contentEpoch: 42,
            cursorVisible: true,
            cursorRow: 6,
            cursorCol: 11,
            cursorShape: .beam,
            scrollLeft: 2,
            rows: [.reference(rowId: 1, contentHash: 11)],
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: [],
            lineAnnotations: [],
            paneGeometry: nil,
            cursorline: nil
        )))

        #expect(gui.windowContents[7]?.rows.map(\.text) == ["old"])
        #expect(gui.windowContents[7]?.scrollLeft == 2)
        #expect(gui.windowContents[7]?.cursorShape == .beam)
        #expect(gui.windowContents[7] != nil)
    }

    @Test("stale guiWindowRowsDelta is ignored without clearing current content")
    @MainActor func staleGuiWindowRowsDeltaIgnored() throws {
        let (dispatcher, gui) = makeDispatcher()
        let retained = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 11, text: "old", spans: [])
        let content = try GUIWindowContent(
            windowId: 7, fullRefresh: false, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .block,
            rows: [retained], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )
        gui.windowContents[7] = content

        dispatcher.applyForTesting(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 7,
            contentEpoch: 41,
            cursorVisible: true,
            cursorRow: 6,
            cursorCol: 11,
            cursorShape: .beam,
            scrollLeft: 0,
            rows: [.reference(rowId: 1, contentHash: 11)],
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: [],
            lineAnnotations: [],
            paneGeometry: nil,
            cursorline: nil
        )))

        #expect(gui.windowContents[7] === content)
    }

    @Test("guiWindowRowsDelta missing retained ref clears content for full-refresh recovery")
    @MainActor func guiWindowRowsDeltaMissingRefClearsContent() throws {
        let (dispatcher, gui) = makeDispatcher()
        let retained = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 11, text: "old", spans: [])
        gui.windowContents[7] = try GUIWindowContent(
            windowId: 7, fullRefresh: false, contentEpoch: 42,
            cursorRow: 5, cursorCol: 10, cursorShape: .block,
            rows: [retained], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )

        dispatcher.applyForTesting(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 7,
            contentEpoch: 42,
            cursorVisible: true,
            cursorRow: 6,
            cursorCol: 11,
            cursorShape: .beam,
            scrollLeft: 0,
            rows: [.reference(rowId: 999, contentHash: 11)],
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: [],
            lineAnnotations: [],
            paneGeometry: nil,
            cursorline: nil
        )))

        #expect(gui.windowContents[7] == nil)
    }

    @Test("guiGutterSeparator updates gutter chrome and committed gutter column")
    @MainActor func guiGutterSepRouting() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiGutterSeparator(col: 4, r: 0x3F, g: 0x44, b: 0x4A))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.metadata.gutterCol == 4)
        let expected: UInt32 = (0x3F << 16) | (0x44 << 8) | 0x4A
        #expect(dispatcher.frameState.gutterSeparatorColor == expected)
        #expect(snapshot.frameState.gutterSeparatorColor == expected)
    }

    @Test("guiCursorline updates frameState cursorline state")
    @MainActor func guiCursorlineRouting() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.applyForTesting(.guiCursorline(row: 12, r: 0x2C, g: 0x32, b: 0x3C))

        #expect(dispatcher.frameState.cursorlineRow == 12)
        let expected: UInt32 = (0x2C << 16) | (0x32 << 8) | 0x3C
        #expect(dispatcher.frameState.cursorlineBg == expected)
    }

    @Test("guiGutter stores gutter data in the committed snapshot")
    @MainActor func guiGutterRouting() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 1)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.windowGutters[1] != nil)
        // Active window gutter syncs gutterCol
        #expect(snapshot.gutterCol == 5) // 4 + 1
    }

    @Test("guiHoverPopup exposes lines after scroll offset")
    @MainActor func guiHoverPopupScrollOffset() throws {
        let (dispatcher, gui) = makeDispatcher()
        let lines = [
            Wire.HoverLine(lineType: .text, segments: [Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "one")]),
            Wire.HoverLine(lineType: .text, segments: [Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "two")]),
            Wire.HoverLine(lineType: .text, segments: [Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "three")])
        ]

        dispatcher.applyForTesting(.guiHoverPopup(visible: true, anchorRow: 4, anchorCol: 8, focused: true, scrollOffset: 1, lines: lines))

        #expect(gui.hoverPopupState.content?.scrollOffset == 1)
        #expect(gui.hoverPopupState.content?.visibleLines.map { $0.segments.first?.text } == ["two", "three"])
    }

    @Test("guiHoverAction preserves action-first and payload-first delivery")
    @MainActor func guiHoverActionOrdering() throws {
        let line = Wire.HoverLine(lineType: .text, segments: [
            Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "hover"),
        ])

        let (actionFirstDispatcher, actionFirstGUI) = makeDispatcher()
        actionFirstDispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        actionFirstDispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        actionFirstDispatcher.dispatch(.guiHoverAction(.init(id: 32, showsActions: true, openLabel: "Open docs")))
        actionFirstDispatcher.dispatch(.guiHoverPopup(visible: true, anchorRow: 1, anchorCol: 2, focused: false, scrollOffset: 0, lines: [line]))
        actionFirstDispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(actionFirstGUI.hoverPopupState.content?.offer == .init(id: 32, showsActions: true, openLabel: "Open docs"))

        let (payloadFirstDispatcher, payloadFirstGUI) = makeDispatcher()
        payloadFirstDispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        payloadFirstDispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        payloadFirstDispatcher.dispatch(.guiHoverPopup(visible: true, anchorRow: 3, anchorCol: 4, focused: false, scrollOffset: 0, lines: [line]))
        payloadFirstDispatcher.dispatch(.guiHoverAction(.init(id: 33, showsActions: false, openLabel: "Open source")))
        payloadFirstDispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(payloadFirstGUI.hoverPopupState.content?.offer == .init(id: 33, showsActions: false, openLabel: "Open source"))

        payloadFirstDispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        payloadFirstDispatcher.dispatch(.guiHoverAction(.hidden))
        payloadFirstDispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(payloadFirstGUI.hoverPopupState.content?.offer == nil)
        #expect(payloadFirstGUI.hoverPopupState.content?.lines.count == 1)
    }

    @Test("unmatched hover action cannot attach to a later popup lifecycle")
    @MainActor func unmatchedHoverActionIsDiscarded() throws {
        let (dispatcher, gui) = makeDispatcher()
        let line = Wire.HoverLine(lineType: .text, segments: [
            Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "later hover"),
        ])

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiHoverAction(.init(id: 32, showsActions: true, openLabel: "Stale action")))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(gui.hoverPopupState.content == nil)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiHoverPopup(visible: true, anchorRow: 6, anchorCol: 7, focused: false, scrollOffset: 0, lines: [line]))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.hoverPopupState.content?.lines.first?.segments.first?.text == "later hover")
        #expect(gui.hoverPopupState.content?.offer == nil)
    }

    @Test("signature help and float popup route complete visible content")
    @MainActor func completeOverlayRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let signature = Wire.Signature(label: "call(value)", documentation: "docs", parameters: [
            Wire.SignatureParameter(label: "value", documentation: "parameter docs"),
        ])

        dispatcher.applyForTesting(.guiSignatureHelp(visible: true, anchorRow: 5, anchorCol: 6, activeSignature: 0, activeParameter: 0, signatures: [signature]))
        dispatcher.applyForTesting(.guiFloatPopup(visible: true, width: 40, height: 12, title: "Help", lines: ["line"]))

        #expect(gui.signatureHelpState.content?.anchorRow == 5)
        #expect(gui.signatureHelpState.content?.signatures.first?.label == "call(value)")
        #expect(gui.floatPopupState.content?.title == "Help")
        #expect(gui.floatPopupState.content?.lines == ["line"])

        dispatcher.applyForTesting(.guiSignatureHelp(visible: false, anchorRow: 0, anchorCol: 0, activeSignature: 0, activeParameter: 0, signatures: []))
        dispatcher.applyForTesting(.guiFloatPopup(visible: false, width: 0, height: 0, title: "", lines: []))
        #expect(gui.signatureHelpState.content == nil)
        #expect(gui.floatPopupState.content == nil)
    }

    @Test("failed frame preparation preserves last-good overlay content")
    @MainActor func failedFramePreservesOverlayContent() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiCompletion(
            visible: true, anchorRow: 2, anchorCol: 3, selectedIndex: 0,
            items: [Wire.CompletionItem(kind: 1, label: "last good", detail: "")],
            documentation: "published"
        ))
        dispatcher.dispatch(.guiHoverPopup(
            visible: true, anchorRow: 4, anchorCol: 5, focused: false,
            scrollOffset: 0,
            lines: [Wire.HoverLine(lineType: .text, segments: [
                Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "last good hover"),
            ])]
        ))
        dispatcher.dispatch(.guiHoverAction(.init(id: 30, showsActions: true, openLabel: "Open last good")))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(gui.completionState.content?.items.first?.label == "last good")
        #expect(gui.hoverPopupState.content?.offer?.id == 30)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiCompletion(
            visible: true, anchorRow: 9, anchorCol: 10, selectedIndex: 0,
            items: [Wire.CompletionItem(kind: 2, label: "rejected", detail: "")],
            documentation: "must not publish"
        ))
        dispatcher.dispatch(.guiHoverAction(.init(id: 31, showsActions: false, openLabel: "Rejected action")))
        dispatcher.dispatch(.guiHoverPopup(
            visible: true, anchorRow: 9, anchorCol: 10, focused: true,
            scrollOffset: 0,
            lines: [Wire.HoverLine(lineType: .text, segments: [
                Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "rejected hover"),
            ])]
        ))
        dispatcher.dispatch(.guiWindowContent(data: try editorContentRequiringFont(fontId: 7)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .missingFontResource(fontId: 7)
        ))
        #expect(gui.completionState.content?.items.first?.label == "last good")
        #expect(gui.completionState.content?.documentation == "published")
        #expect(gui.completionState.content?.anchorRow == 2)
        #expect(gui.hoverPopupState.content?.lines.first?.segments.first?.text == "last good hover")
        #expect(gui.hoverPopupState.content?.offer == .init(id: 30, showsActions: true, openLabel: "Open last good"))
    }

    // MARK: - Batch lifecycle

    @Test("commitFrame fires onFirstRender once across later frames and connections")
    @MainActor func commitFrameFiresFirstRenderOnce() throws {
        let (dispatcher, _) = makeDispatcher()
        var callCount = 0
        dispatcher.onFirstRender = { callCount += 1 }

        // Two well-formed keyframe transactions; onFirstRender fires only once.
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(callCount == 1)
        #expect(dispatcher.onFirstRender == nil)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(callCount == 1)

        dispatcher.replaceConnection(with: 2)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 2))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(callCount == 1)
    }

    // MARK: - Theme

    @Test("guiTheme updates themeColors and syncs to frameState")
    @MainActor func guiThemeRouting() throws {
        let (dispatcher, gui) = makeDispatcher()
        let slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)] = [
            (GUI_COLOR_GUTTER_FG, 0xAA, 0xBB, 0xCC)
        ]
        dispatcher.applyForTesting(.guiTheme(slots: slots))

        // Check frameState got the RGB value synced
        let expected: UInt32 = (0xAA << 16) | (0xBB << 8) | 0xCC
        #expect(dispatcher.frameState.gutterColors.fg == expected)
        #expect(gui.themeColors.gutterFgRGB == expected)
        #expect(gui.themeColors.hasAppliedTheme)
    }

    @Test("staged theme colors are frozen into the committed editor snapshot")
    @MainActor func stagedThemeColorsFreezeIntoCommittedEditorSnapshot() throws {
        let (dispatcher, _) = makeDispatcher()
        let expected: UInt32 = (0x12 << 16) | (0x34 << 8) | 0x56
        let slots = completeThemeSlots().map { slot, r, g, b in
            slot == GUI_COLOR_GUTTER_FG ? (slot, 0x12, 0x34, 0x56) : (slot, r, g, b)
        }
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)

        dispatcher.dispatch(.beginFrame(frameSeq: 4, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: slots))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiIndentGuides(data: IndentGuideData(
            windowId: 1, tabWidth: 4, activeGuideCol: 0xFFFF,
            guideCols: [], lineIndentLevels: []
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 4, seq: 0))

        #expect(dispatcher.committedEditorSnapshot?.frameState.gutterColors.fg == expected)
        #expect(dispatcher.frameState.gutterColors.fg == expected)
    }

    @Test("staged window background is frozen into the committed editor snapshot")
    @MainActor func stagedWindowBackgroundFreezeIntoCommittedEditorSnapshot() throws {
        let (dispatcher, _) = makeDispatcher()
        let expected: UInt32 = (0x28 << 16) | (0x2C << 8) | 0x34
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 4, signColWidth: 3)

        dispatcher.dispatch(.beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.setWindowBg(r: 0x28, g: 0x2C, b: 0x34))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 1, geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 5, seq: 0))

        #expect(dispatcher.committedEditorSnapshot?.frameState.defaultBg == expected)
        #expect(dispatcher.frameState.defaultBg == expected)
    }

    @Test("gutterless committed snapshot remains active for cursor and resident scroll ownership")
    @MainActor func gutterlessCommittedSnapshotRemainsActive() throws {
        let (dispatcher, _) = makeDispatcher()
        let inactiveGeometry = editorGeometry(windowId: 1, lineNumberWidth: 0, signColWidth: 0)
        let activeGeometry = editorGeometry(windowId: 2, lineNumberWidth: 0, signColWidth: 0)

        dispatcher.dispatch(.beginFrame(frameSeq: 6, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: inactiveGeometry, cursorVisible: false)))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 2, geometry: activeGeometry, cursorVisible: true)))
        dispatcher.dispatch(.commitFrame(frameSeq: 6, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.activeSurface?.windowId == 2)
        #expect(snapshot.windowGutters.isEmpty)
        guard case .none = try #require(snapshot.activeSurface).gutter else {
            Issue.record("expected gutterless active surface")
            return
        }
    }

    @Test("keyframe with content but no guiTheme returns a typed rejection")
    @MainActor func keyframeWithoutThemeErrors() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [Wire.TabEntry(id: 1, groupId: 0, isActive: true, isDirty: false, isAgent: false, hasAttention: false, agentStatus: 0, isPinned: false, tintColorRGB: 0, icon: "", label: "unthemed.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(gui.protocolErrorState.isPresented == false)
        #expect(gui.tabBarState.tabs.isEmpty)
        #expect(results == [.rejected(generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0, reason: .missingTheme)])
    }

    @Test("keyframe with empty guiTheme rejects promotion")
    @MainActor func keyframeWithEmptyThemeErrors() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: []))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [Wire.TabEntry(id: 1, groupId: 0, isActive: true, isDirty: false, isAgent: false, hasAttention: false, agentStatus: 0, isPinned: false, tintColorRGB: 0, icon: "", label: "empty.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.protocolErrorState.isPresented == false)
        #expect(gui.themeColors.hasAppliedTheme == false)
        #expect(gui.tabBarState.tabs.isEmpty)
        guard case .rejected(generation: 1, frameSeq: 2, lastAppliedFrameSeq: _, reason: .incompleteTheme(let missing)) = results.first else {
            Issue.record("expected incomplete-theme rejection")
            return
        }
        #expect(missing.contains(0x01))
    }

    @Test("keyframe with partial guiTheme rejects promotion")
    @MainActor func keyframeWithPartialThemeErrors() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: [(GUI_COLOR_EDITOR_BG, 0x00, 0x00, 0x00)]))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [Wire.TabEntry(id: 1, groupId: 0, isActive: true, isDirty: false, isAgent: false, hasAttention: false, agentStatus: 0, isPinned: false, tintColorRGB: 0, icon: "", label: "partial.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        #expect(gui.protocolErrorState.isPresented == false)
        #expect(gui.themeColors.hasAppliedTheme == false)
        #expect(gui.tabBarState.tabs.isEmpty)
        guard case .rejected(generation: 1, frameSeq: 3, lastAppliedFrameSeq: _, reason: .incompleteTheme(let missing)) = results.first else {
            Issue.record("expected incomplete-theme rejection")
            return
        }
        #expect(missing.contains(0x02))
        #expect(missing.contains(0xA0))
    }
}

/// AC tests for frame-transaction staging and commit (#2219 child D).
///
/// Mirrors the epic headline in Swift: observable state is unchanged between
/// begin and commit, commit promotes atomically, invalidation requests a
/// keyframe with no partial promotion, and out-of-band commands apply without a
/// transaction.
fileprivate func editorGeometry(windowId: UInt16 = 1, lineNumberWidth: UInt16 = 4, signColWidth: UInt16 = 1) -> GUIPaneGeometry {
    GUIPaneGeometry(
        windowId: windowId,
        totalRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
        contentRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
        textRect: GUICellRect(row: 0, col: UInt16(lineNumberWidth + signColWidth), width: UInt16(80 - lineNumberWidth - signColWidth), height: 24),
        gutterRect: GUICellRect(row: 0, col: 0, width: UInt16(lineNumberWidth + signColWidth), height: 24),
        clipRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
        viewport: GUIViewportSummary(top: 0, left: 0, rows: 24, cols: 80, totalLines: 24, visualRowOffset: 0, totalVisualRows: 24),
        gutterMetrics: GUIGutterMetrics(lineNumberWidth: lineNumberWidth, signColWidth: signColWidth),
        hitRegions: lineNumberWidth + signColWidth == 0 ? [] : [GUIHitRegion(kind: .gutter, rect: GUICellRect(row: 0, col: 0, width: UInt16(lineNumberWidth + signColWidth), height: 24), windowId: windowId)]
    )
}

fileprivate func editorContent(windowId: UInt16 = 1, geometry: GUIPaneGeometry? = editorGeometry(), cursorVisible: Bool = true) throws -> GUIWindowContent {
    try GUIWindowContent(
        windowId: windowId, fullRefresh: true,
        cursorVisible: cursorVisible,
        cursorRow: 0, cursorCol: 0, cursorShape: .block,
        rows: [], selection: nil,
        searchMatches: [], diagnosticUnderlines: [],
        documentHighlights: [], paneGeometry: geometry
    )
}

fileprivate func editorContentRequiringFont(fontId: UInt8) throws -> GUIWindowContent {
    let span = GUIHighlightSpan(
        startCol: 0, endCol: 3, fg: 0xFFFFFF, bg: 0,
        attrs: 0, fontWeight: 0, fontId: fontId
    )
    let row = GUIVisualRow(
        kind: .normal, rowId: 1, bufLine: 0,
        contentHash: 11, text: "old", spans: [span]
    )
    return try GUIWindowContent(
        windowId: 1, fullRefresh: true,
        cursorRow: 0, cursorCol: 0, cursorShape: .block,
        rows: [row], selection: nil, searchMatches: [],
        diagnosticUnderlines: [], documentHighlights: [],
        paneGeometry: editorGeometry()
    )
}

fileprivate func editorGutter(windowId: UInt16 = 1, geometry: GUIPaneGeometry = editorGeometry()) -> Wire.WindowGutter {
    Wire.WindowGutter(
        windowId: windowId, contentRow: geometry.contentRect.row, contentCol: geometry.contentRect.col, contentHeight: geometry.contentRect.height,
        isActive: true, contentWidth: geometry.contentRect.width, cursorLine: 0, lineNumberStyle: .hybrid,
        lineNumberWidth: UInt8(geometry.gutterMetrics.lineNumberWidth), signColWidth: UInt8(geometry.gutterMetrics.signColWidth), entries: []
    )
}

@Suite("CommandDispatcher Frame Staging")
struct CommandDispatcherStagingTests {

    @MainActor
    private func makeDispatcher(
        applicationEffectSink: @escaping CommandDispatcher.ApplicationEffectSink = { _ in }
    ) -> (CommandDispatcher, GUIState) {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            applicationEffectSink: applicationEffectSink
        )
        return (dispatcher, gui)
    }

    @Test("committed Act menu alone discards a raced picker preview and a committed hide clears the offer")
    @MainActor func actMenuCommitsAndClears() {
        let (dispatcher, gui) = makeDispatcher()
        let rows = ["One", "Two"].enumerated().map { index, label in
            Wire.PickerItem(iconColor: 0, flags: 0, label: label, description: "", annotation: "", matchPositions: [], activationID: UInt32(index + 1))
        }
        let menu = Wire.ActMenu(offerID: 7, role: .neutral, anchorRow: .max, anchorColumn: .max, selectedID: 1,
                                title: "Act on One", query: "", lead: [], rows: [
                                    .init(id: 1, key: "o", label: "Open", hint: "", detail: "", section: "Item", destructive: false)
                                ])
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiPicker(visible: true, selectedIndex: 0, filteredCount: 2, totalCount: 2,
                                       title: "Picker", query: "", hasPreview: false, items: rows, modePrefix: "",
                                       loadStatus: .ready, queryGeneration: 1, acknowledgedQueryEditSeq: 0, activationGeneration: 1,
                                       keys: [.init(codepoint: 57_353, modifiers: 0, delta: 1)]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(gui.pickerState.previewNavigation(codepoint: 57_353, modifiers: 0, sequence: 1))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiActMenu(menu))
        #expect(gui.actMenuState.menu == nil)
        #expect(gui.pickerState.effectiveSelectedIndex == 1)
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(gui.actMenuState.menu == menu)
        #expect(gui.pickerState.effectiveSelectedIndex == 0)
        #expect(gui.pickerState.visible)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiActMenu(nil))
        #expect(gui.actMenuState.menu == menu)
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(gui.actMenuState.menu == nil)
        #expect(gui.pickerState.visible)
    }

    private func tab(_ label: String) -> Wire.TabEntry {
        Wire.TabEntry(id: 1, groupId: 0, isActive: true, isDirty: false, isAgent: false,
                      hasAttention: false, agentStatus: 0, isPinned: false, tintColorRGB: 0,
                      icon: "", label: label)
    }

    private func windowContent(
        windowId: UInt16 = 7,
        epoch: UInt32 = 42,
        fontId: UInt8 = 0,
        scrollPresentation: GUIScrollPresentation? = nil
    ) throws -> GUIWindowContent {
        let span = GUIHighlightSpan(
            startCol: 0, endCol: 3, fg: 0xFFFFFF, bg: 0,
            attrs: 0, fontWeight: 0, fontId: fontId
        )
        let row = GUIVisualRow(
            kind: .normal, rowId: 1, bufLine: 0,
            contentHash: 11, text: "old", spans: [span]
        )
        return try GUIWindowContent(
            windowId: windowId, fullRefresh: true, contentEpoch: epoch,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: [row], selection: nil, searchMatches: [],
            diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: editorGeometry(windowId: windowId, lineNumberWidth: 0, signColWidth: 0),
            scrollPresentation: scrollPresentation
        )
    }

    private func residentWindowContent(
        epoch: UInt32,
        rowCount: Int = 24,
        totalLines: UInt32 = 24,
        mode: ResidentRowStoreMode = .resident
    ) throws -> GUIWindowContent {
        var rows: [GUIVisualRow] = []
        rows.reserveCapacity(rowCount)
        for index in 0..<rowCount {
            let rowId = UInt64(index + 1)
            let bufferLine = UInt32(index)
            let contentHash = UInt32(index + 1)
            let row = GUIVisualRow(
                kind: .normal, rowId: rowId, bufLine: bufferLine,
                contentHash: contentHash, text: "row \(index)", spans: []
            )
            rows.append(row)
        }
        return try GUIWindowContent(
            windowId: 7, fullRefresh: true, contentEpoch: epoch,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: mode,
            rows: rows, selection: nil, searchMatches: [],
            diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: residentGeometry(totalLines: totalLines)
        )
    }

    private func residentGeometry(totalLines: UInt32) -> GUIPaneGeometry {
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 24)
        return GUIPaneGeometry(
            windowId: 7, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 24),
            clipRect: rect,
            viewport: GUIViewportSummary(
                top: 0, left: 0, rows: 24, cols: 80, totalLines: totalLines,
                visualRowOffset: 0, totalVisualRows: totalLines
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
            hitRegions: []
        )
    }

    private func status(mode: UInt8 = 1) -> StatusBarUpdate {
        StatusBarUpdate(
            contentKind: 0, mode: mode, cursorLine: 4, cursorCol: 2,
            lineCount: 12, flags: 0, lspStatus: 0, gitBranch: "",
            message: "committed", filetype: "swift", errorCount: 0,
            warningCount: 0, modelName: "", messageCount: 0,
            sessionStatus: 0, infoCount: 0, hintCount: 0,
            macroRecording: 0, parserStatus: 0, agentStatus: 0,
            gitAdded: 0, gitModified: 0, gitDeleted: 0, icon: "",
            iconColorR: 0, iconColorG: 0, iconColorB: 0,
            filename: "Commit.swift",
            backgroundSubagentCount: 0, backgroundSubagentLabel: ""
        )
    }

    private func residentGutter(
        windowId: UInt16 = 7,
        epoch: UInt32,
        lineCount: UInt32 = 24,
        contentHeight: UInt16 = 24,
        cursorLine: UInt32 = 0,
        overrides: [Wire.GutterEntry]
    ) throws -> Wire.WindowGutter {
        let entries = try #require(Wire.GutterEntries.resident(
            contentEpoch: epoch, lineCount: lineCount, overrides: overrides
        ))
        return Wire.WindowGutter(
            windowId: windowId, contentRow: 0, contentCol: 0, contentHeight: contentHeight,
            isActive: true, contentWidth: 80, cursorLine: cursorLine,
            lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0,
            entries: entries
        )
    }

    private func retainedGutterUpdate(
        windowId: UInt16 = 7,
        epoch: UInt32,
        lineCount: UInt32 = 24,
        cursorLine: UInt32
    ) -> Wire.WindowGutterUpdate {
        Wire.WindowGutterUpdate(
            windowId: windowId, contentRow: 0, contentCol: 0, contentHeight: 24,
            isActive: true, contentWidth: 80, cursorLine: cursorLine,
            lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0,
            entryUpdate: .retainResident(Wire.ResidentGutterIdentity(
                contentEpoch: epoch, lineCount: lineCount
            ))
        )
    }

    private func config(cursorBlink: Bool, fontSize: Int = 13) -> Wire.ConfigState {
        Wire.ConfigState(
            options: [
                "cursor_blink": .bool(cursorBlink),
                "font_size": .int(fontSize),
            ],
            themePreviews: [],
            keybindings: []
        )
    }

    private func decodedFrame(_ commands: [RenderCommand]) throws -> DecodedFrame {
        let decoded = try commands.map { command in
            DecodedCommand(
                command: command,
                opcode: 0,
                resourceWeight: try FrameResourceWeight.measuringOwnedPayload(command)
            )
        }
        return DecodedFrame(
            commands: decoded,
            resourceWeight: .init(),
            metrics: FrameDecodeMetrics(
                packetBytes: 0, bytesCopied: 0, allocations: 0,
                decodeDuration: .zero, actorHopCount: 0
            )
        )
    }

    @Test("replacement connection clears frame authority and accepts a lower keyframe")
    @MainActor func replacementConnectionAcceptsLowerKeyframe() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.replaceConnection(with: 1)

        dispatcher.dispatch(.registerFont(id: 7, family: "Menlo"))
        dispatcher.dispatch(.beginFrame(frameSeq: 90, baseFrameSeq: 0, generation: 40))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("old.ex")]))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))
        dispatcher.dispatch(.guiEditTimeline(
            visible: true,
            viewingIndex: 0,
            entries: [Wire.TimelineEntry(entryID: "old-entry", index: 0, toolName: "edit", timestampDelta: 0)],
            files: [],
            generation: 41
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 90, seq: 0))
        dispatcher.dispatch(.protocolError(message: "old handshake failed"))
        #expect(gui.protocolErrorState.isPresented)
        #expect(gui.editTimelineState.generation == 41)
        #expect(gui.editTimelineState.entries.first?.entryID == "old-entry")
        let oldSnapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: oldSnapshot, localTransform: nil, connectionID: 1
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 91, baseFrameSeq: 1, generation: 40))
        dispatcher.dispatch(.commitFrame(frameSeq: 91, seq: 0))
        #expect(gui.resyncState.pending)
        dispatcher.dispatch(.beginFrame(frameSeq: 92, baseFrameSeq: 0, generation: 40))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("staged-old.ex")]))
        #expect(dispatcher.openFrameSeq == 92)

        dispatcher.replaceConnection(with: 2)

        #expect(dispatcher.connectionID == 2)
        #expect(dispatcher.frameState.cols == 80)
        #expect(dispatcher.frameState.rows == 24)
        #expect(dispatcher.openFrameSeq == nil)
        #expect(dispatcher.lastCommittedGeneration == 0)
        #expect(dispatcher.lastCommittedFrameSeq == 0)
        #expect(dispatcher.committedEditorSnapshot == nil)
        #expect(dispatcher.visibleEditorSnapshot == nil)
        #expect(dispatcher.pendingPresentationFrame() == nil)
        #expect(gui.resyncState.pending == false)
        #expect(gui.themeColors.hasAppliedTheme == false)
        #expect(gui.tabBarState.tabs.isEmpty)
        #expect(gui.windowContents.isEmpty)
        #expect(gui.protocolErrorState.isPresented == false)
        #expect(gui.editTimelineState.generation == 0)
        #expect(gui.editTimelineState.entries.isEmpty)

        let lateOld = try decodedFrame([
            .beginFrame(frameSeq: 93, baseFrameSeq: 90, generation: 40),
            .guiTabBar(activeIndex: 0, tabs: [tab("late-old.ex")]),
            .commitFrame(frameSeq: 93, seq: 0),
        ])
        dispatcher.dispatch(lateOld, connectionID: 1)
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: oldSnapshot, localTransform: nil, connectionID: 1
        )
        #expect(gui.tabBarState.tabs.isEmpty)
        #expect(dispatcher.visibleEditorSnapshot == nil)

        let firstNew = try decodedFrame([
            .beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1),
            .guiTheme(slots: completeThemeSlots()),
            .guiTabBar(activeIndex: 0, tabs: [tab("new.ex")]),
            .guiWindowContent(data: try windowContent()),
            .commitFrame(frameSeq: 1, seq: 0),
        ])
        dispatcher.dispatch(firstNew, connectionID: 2)

        #expect(dispatcher.lastCommittedGeneration == 1)
        #expect(dispatcher.lastCommittedFrameSeq == 1)
        #expect(gui.tabBarState.tabs.first?.label == "new.ex")
        #expect(results.last == .applied(generation: 1, frameSeq: 1))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent(fontId: 7)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .missingFontResource(fontId: 7)
        ))
    }

    @Test("full snapshot promotes row-store mode within the durable content epoch")
    @MainActor func fullSnapshotPromotesResidentMode() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 42, mode: .windowed)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 1)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(epoch: 42, overrides: [])))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 2)
        #expect(dispatcher.committedEditorSnapshot?.windowContents[7]?.rowStore.mode == .resident)
    }

    @Test("wrapped residence hydrates, shares rows on an echo, and commits a matching A2/A9")
    @MainActor func wrappedResidentTransaction() throws {
        let (dispatcher, _) = makeDispatcher()
        let fixture = WrappedScrollFixture()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 0, continuation: 2, resident: false)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.content(for: 1)?.rowStore.mode == .windowed)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 0, continuation: 2)))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            windowId: 1, epoch: 8, lineCount: 3, contentHeight: fixture.fittedRows, overrides: []
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        let initial = try #require(dispatcher.committedEditorSnapshot?.content(for: 1))
        #expect(initial.rowStore.mode == .residentWrapped)
        #expect(initial.wrappedResidentAnchor == 2)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: fixture.delta(top: 1, continuation: 0)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        let echoed = try #require(dispatcher.committedEditorSnapshot?.content(for: 1))
        #expect(echoed.wrappedResidentAnchor == 3)
        #expect(echoed.rowStore.sharesStorage(with: initial.rowStore))
        #expect(echoed.rowStoreOperationCounters == ResidentRowStoreCounters())

        let insert = GUIVisualRow(kind: .wrapContinuation, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: [])
        var resultingRows = fixture.rows
        resultingRows.insert(insert, at: 3)
        let grown = WrappedScrollFixture(groups: [4, 1, 4])
        dispatcher.dispatch(.beginFrame(frameSeq: 4, baseFrameSeq: 3, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: grown.delta(
            top: 1, continuation: 0, baseRowCount: 8,
            rowSplices: [GUIWindowRowSplice(startIndex: 3, deleteCount: 0, insertEntries: [.full(insert)])]
        )))
        dispatcher.dispatch(.guiResidentSemantics(data: grown.semantics(
            rows: resultingRows, splices: [GUIResidentRowSplice(start: 3, deleteCount: 0, insertCount: 1)]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 4, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        let applied = try #require(snapshot.content(for: 1))
        #expect(snapshot.frameSeq == 4)
        #expect(applied.contentEpoch == initial.contentEpoch)
        #expect(applied.wrappedResidentAnchor == 4)
        #expect(applied.rowStore.row(at: 8) == initial.rowStore.row(at: 7))
        #expect(applied.rowStoreOperationCounters.fullResets == 0)
        #expect(snapshot.surface(for: 1)?.residentSemantics?.rowRevision == 2)
    }

    enum InvalidWrappedUpdate: CaseIterable, Sendable {
        case missingSemantics, mismatchedSemantics, staleReference, foldBeyondTotals, detachedContinuation, invalidAnchor, mismatchedTotals, leadingContinuation
    }

    @Test("invalid wrapped transactions preserve the last-good presentation", arguments: InvalidWrappedUpdate.allCases)
    @MainActor func rejectsInvalidWrappedTransaction(invalid: InvalidWrappedUpdate) throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let fixture = WrappedScrollFixture()
        let before = try fixture.content(top: 0, continuation: 0)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: before))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.dispatch(.guiTextPresentation(windowID: 1, presentationID: 88))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let lastGood = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(lastGood)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        let invalidRows = PreparedFrameRejection.invalidRetainedRows(windowId: 1, contentEpoch: 8)
        var expected = FrameTransactionResult.rejected(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, reason: invalidRows)
        switch invalid {
        case .invalidAnchor:
            // The offset spills into the next source line even though rank 3 exists.
            dispatcher.dispatch(.guiWindowRowsDelta(data: fixture.delta(top: 0, continuation: 3)))
        case .mismatchedTotals:
            let badTotals = WrappedScrollFixture(groups: [2, 2, 4, 1])
            dispatcher.dispatch(.guiWindowContent(data: try badTotals.content(top: 0, continuation: 0, rowPayload: fixture.rows)))
            dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        case .leadingContinuation:
            var rows = fixture.rows
            rows.swapAt(0, 1)
            dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 0, continuation: 0, rowPayload: rows)))
            dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: rows)))
        case .foldBeyondTotals, .detachedContinuation:
            // Each splice is legal on its own; the final store breaks the source-line rule.
            let (kind, start): (GUIVisualRow.Kind, Int) = invalid == .foldBeyondTotals
                ? (.foldStart(sourceLines: 2), 3)
                : (.virtualLine, 1)
            let insert = GUIVisualRow(kind: kind, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: [])
            var rows = fixture.rows
            rows.insert(insert, at: start)
            let grown = WrappedScrollFixture(groups: [4, 1, 4])
            dispatcher.dispatch(.guiWindowRowsDelta(data: grown.delta(
                top: 0, continuation: 0, baseRowCount: 8,
                rowSplices: [GUIWindowRowSplice(startIndex: UInt32(start), deleteCount: 0, insertEntries: [.full(insert)])]
            )))
            dispatcher.dispatch(.guiResidentSemantics(data: grown.semantics(
                rows: rows, splices: [GUIResidentRowSplice(start: UInt32(start), deleteCount: 0, insertCount: 1)]
            )))
        case .missingSemantics, .mismatchedSemantics, .staleReference:
            let insert = GUIVisualRow(
                kind: .wrapContinuation, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: []
            )
            let entry: GUIWindowRowDeltaEntry = invalid == .staleReference
                ? .reference(rowId: 2, contentHash: 999)
                : .full(insert)
            let grown = WrappedScrollFixture(groups: [4, 1, 4])
            dispatcher.dispatch(.guiWindowRowsDelta(data: grown.delta(
                top: 0, continuation: 0, baseRowCount: 8,
                rowSplices: [GUIWindowRowSplice(startIndex: 3, deleteCount: 0, insertEntries: [entry])]
            )))
            if invalid == .mismatchedSemantics {
                var rows = fixture.rows
                rows.insert(insert, at: 3)
                dispatcher.dispatch(.guiResidentSemantics(data: grown.semantics(
                    rows: rows, splices: [GUIResidentRowSplice(start: 2, deleteCount: 0, insertCount: 1)]
                )))
            } else if invalid == .staleReference {
                expected = .windowRefMiss(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, windowId: 1)
            }
        }
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(results.last == expected)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == lastGood.frameSeq)
        #expect(dispatcher.committedEditorSnapshot?.surface(for: 1)?.residentSemantics?.rowRevision == 1)
        #expect(dispatcher.visibleEditorSnapshot?.metadata.textPresentations[1] == 88)
    }

    // Regression for #3886: a buffer window committed resident semantics, then
    // the same window id carried a fork-conflict review, which has no
    // semantics. A keyframe replaces every window, so the old semantics must
    // not make every recovery keyframe invalid.
    @Test("a keyframe accepts a resident window without semantics after its id carried semantics")
    @MainActor func keyframeForgetsReplacedResidentSemantics() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let fixture = WrappedScrollFixture()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 0, continuation: 0)))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.surface(for: 1)?.residentSemantics != nil)

        var reviewRows: [GUIVisualRow] = []
        for index in 0..<3 {
            let rowNumber: Int = 100 + index
            let row = GUIVisualRow(
                kind: .normal, rowId: UInt64(rowNumber), bufLine: UInt32(index),
                contentHash: UInt32(rowNumber), text: "review \(index)", spans: []
            )
            reviewRows.append(row)
        }
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 3)
        let review = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 9,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: .resident, rows: reviewRows,
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: GUIPaneGeometry(
                windowId: 1, totalRect: rect, contentRect: rect, textRect: rect,
                gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 3), clipRect: rect,
                viewport: GUIViewportSummary(
                    top: 0, left: 0, rows: 3, cols: 80, totalLines: 3,
                    visualRowOffset: 0, totalVisualRows: 3
                ),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
            )
        )

        for frameSeq in UInt32(2)...UInt32(3) {
            dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: frameSeq))
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
            dispatcher.dispatch(.guiWindowContent(data: review))
            dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))
            #expect(dispatcher.lastCommittedFrameSeq == frameSeq)
        }

        #expect(!results.contains { if case .rejected = $0 { return true } else { return false } })
        let committed = try #require(dispatcher.committedEditorSnapshot)
        #expect(committed.content(for: 1)?.contentEpoch == 9)
        #expect(committed.surface(for: 1)?.residentSemantics == nil)
    }

    @Test("resident gutter rejects a windowed row store")
    @MainActor func residentGutterRejectsWindowedStore() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 42, mode: .windowed)))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(epoch: 42, overrides: [])))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 0)
    }

    @Test("incomplete resident document rejects even without a gutter")
    @MainActor func incompleteResidentStoreWithoutGutterRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 42, rowCount: 12, totalLines: 300)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 0)
    }

    /// One final resident store per source-line invariant. Only the two valid stores commit.
    enum FinalResidentStore: CaseIterable, Sendable {
        case valid, validAnchorInsideFoldGroup, linesBeyondCounts, linesBelowCounts, rowsBeyondVisualRows, noCountBearingRow,
             wrappedScrollPresentation, anchorBeyondLines, anchorOutsideGroup, countsBeyondUInt32,
             anchorHiddenByFold, hiddenRowsBeyondStore,
             wrappedValid, wrappedDetachedContinuation, wrappedLeadingContinuation, wrappedAnchorOutsideGroup
    }

    @Test("final resident stores satisfy the source-line rule or the frame rejects", arguments: FinalResidentStore.allCases)
    @MainActor func finalResidentStoreValidation(store: FinalResidentStore) throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        // Line 0, a fold over lines 1 to 4 whose hidden rows are 2 to 4, a virtual row above line 5, then line 5: seven rows, six lines.
        let folded: [GUIVisualRow.Kind] = [.normal, .foldStart(sourceLines: 1), .normal, .normal, .normal, .virtualLine, .normal]
        let hidden = try #require(HiddenRowRanges(ranges: [(startRow: 2, rowCount: 3)]))
        let wrapped: [GUIVisualRow.Kind] = [.normal, .wrapContinuation, .foldStart(sourceLines: 3), .wrapContinuation, .normal]
        let content: GUIWindowContent
        switch store {
        case .valid:
            content = try sourceLineContent(folded, totalLines: 6, hiddenRows: hidden)
        case .linesBeyondCounts:
            content = try sourceLineContent(folded, totalLines: 7, hiddenRows: hidden)
        case .linesBelowCounts:
            content = try sourceLineContent(folded, totalLines: 4, hiddenRows: hidden)
        case .rowsBeyondVisualRows:
            // The viewport counts every store row, hidden or not; the visible count is not the store's size.
            content = try sourceLineContent(folded, totalLines: 6, totalVisualRows: 4, hiddenRows: hidden)
        case .noCountBearingRow:
            content = try sourceLineContent([.virtualLine, .block], totalLines: 1)
        case .wrappedScrollPresentation:
            content = try sourceLineContent(folded, totalLines: 6, wrappedScroll: true, hiddenRows: hidden)
        case .anchorBeyondLines:
            content = try sourceLineContent(folded, totalLines: 6, top: 6, hiddenRows: hidden)
        case .validAnchorInsideFoldGroup:
            // Line 4 is hidden, but the virtual row above line 5 belongs to its group and shows.
            content = try sourceLineContent(folded, totalLines: 6, top: 4, offset: 1, hiddenRows: hidden)
        case .anchorOutsideGroup:
            content = try sourceLineContent(folded, totalLines: 6, top: 1, offset: 2, hiddenRows: hidden)
        case .anchorHiddenByFold:
            content = try sourceLineContent(folded, totalLines: 6, top: 3, hiddenRows: hidden)
        case .hiddenRowsBeyondStore:
            content = try sourceLineContent(
                folded, totalLines: 6, hiddenRows: try #require(HiddenRowRanges(ranges: [(startRow: 2, rowCount: 6)]))
            )
        case .countsBeyondUInt32:
            // 66 maximal folds sum past UInt32.max. Projection must not trap, and no viewport total can match.
            let kinds = [GUIVisualRow.Kind](repeating: .foldStart(sourceLines: GUIVisualRow.maxFoldSourceLines), count: 66)
            content = try sourceLineContent(kinds, totalLines: .max, mode: .residentWrapped, wrappedScroll: true)
            #expect(content.rowStore.row(at: 65)?.bufLine == .max)
        case .wrappedValid:
            content = try sourceLineContent(wrapped, totalLines: 5, mode: .residentWrapped, top: 1, offset: 1)
        case .wrappedDetachedContinuation:
            content = try sourceLineContent(
                [.normal, .virtualLine, .wrapContinuation, .normal], totalLines: 2, mode: .residentWrapped
            )
        case .wrappedLeadingContinuation:
            content = try sourceLineContent([.virtualLine, .wrapContinuation, .normal], totalLines: 1, mode: .residentWrapped)
        case .wrappedAnchorOutsideGroup:
            // The fold's group holds two rows, so offset 2 reaches the next line.
            content = try sourceLineContent(wrapped, totalLines: 5, mode: .residentWrapped, top: 1, offset: 2)
        }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: content))
        if content.rowStore.mode == .residentWrapped {
            // A wrapped keyframe needs its semantics hydration, so only the store can cause a rejection.
            dispatcher.dispatch(.guiResidentSemantics(data: WrappedScrollFixture().semantics(rows: content.rows)))
        }
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        if store == .valid || store == .validAnchorInsideFoldGroup || store == .wrappedValid {
            #expect(dispatcher.lastCommittedFrameSeq == 1)
        } else {
            #expect(results.last == .rejected(
                generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
                reason: .invalidRetainedRows(windowId: 1, contentEpoch: 8)
            ))
        }
    }

    @Test("an A2 splice of a wrap continuation into an unwrapped resident store rejects the frame")
    @MainActor func unwrappedResidentSpliceRejectsContinuation() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 1)

        let continuation = GUIVisualRow(kind: .wrapContinuation, rowId: 500, bufLine: 3, contentHash: 500, text: "wrap", spans: [])
        let delta = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 24, resultRowCount: 25,
            rowSplices: [GUIWindowRowSplice(startIndex: 4, deleteCount: 0, insertEntries: [.full(continuation)])],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [],
            paneGeometry: residentGeometry(totalLines: 24), cursorline: nil
        )
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: delta))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .invalidRowSplice(windowId: 7, contentEpoch: 42)
        ))
        #expect(dispatcher.lastCommittedFrameSeq == 1)
    }

    @Test("a wrapped A2 splice admits a virtual row and a fold header that keep the source-line rule", arguments: [
        (kind: GUIVisualRow.Kind.virtualLine, start: 3),
        (kind: .foldStart(sourceLines: 1), start: 3),
    ])
    @MainActor func wrappedSpliceAdmitsNonNormalRows(kind: GUIVisualRow.Kind, start: Int) throws {
        let (dispatcher, _) = makeDispatcher()
        let fixture = WrappedScrollFixture()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 0, continuation: 0)))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 1)

        // A virtual row joins line 0's group. A one-line fold header adds a line, so the fixture grows a group.
        let insert = GUIVisualRow(kind: kind, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: [])
        var rows = fixture.rows
        rows.insert(insert, at: start)
        let grown = WrappedScrollFixture(groups: insert.sourceLineCount == 0 ? [4, 1, 4] : [3, 1, 1, 4])
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: grown.delta(
            top: 0, continuation: 0, baseRowCount: 8,
            rowSplices: [GUIWindowRowSplice(startIndex: UInt32(start), deleteCount: 0, insertEntries: [.full(insert)])]
        )))
        dispatcher.dispatch(.guiResidentSemantics(data: grown.semantics(
            rows: rows, splices: [GUIResidentRowSplice(start: UInt32(start), deleteCount: 0, insertCount: 1)]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.lastCommittedFrameSeq == 2)
        let store = try #require(dispatcher.committedEditorSnapshot?.content(for: 1)?.rowStore)
        #expect(store.row(at: start)?.kind == kind)
        #expect(store.sourceLineCount == grown.groups.count)
    }

    @Test("a folded resident store projects lines and draws the gutter on visible count-bearing rows")
    @MainActor func foldedResidentStoreProjection() throws {
        let content = try sourceLineContent(
            [.virtualLine, .normal, .foldStart(sourceLines: 1), .normal, .normal, .normal, .virtualLine, .normal], totalLines: 6,
            hiddenRows: try #require(HiddenRowRanges(ranges: [(startRow: 3, rowCount: 3)]))
        )
        #expect(content.rowStore.rows(in: 0..<8).rows.map(\.bufLine) == [0, 0, 1, 2, 3, 4, 4, 5])
        #expect(content.presentationRowOrigin == 0)

        let entries = (UInt32(0)..<6).map { Wire.GutterEntry(bufLine: $0, displayType: .normal, signType: .diagWarning) }
        let gutter = try residentGutter(windowId: 1, epoch: 8, lineCount: 6, overrides: entries)
        let presented = content.presentedRows(visibleRanks: 0..<content.presentationRowCount)
        let drawn = zip(presented.rows, presented.storeIndices).map { row, index in
            gutter.entries.entry(visualRow: row, rowIndex: index)?.bufLine
        }
        #expect(drawn == [nil, 0, 1, nil, 5])
    }

    private func sourceLineContent(
        _ kinds: [GUIVisualRow.Kind], totalLines: UInt32, totalVisualRows: UInt32? = nil,
        mode: ResidentRowStoreMode = .resident, top: UInt32 = 0, offset: UInt16 = 0, wrappedScroll: Bool = false,
        hiddenRows: HiddenRowRanges = .empty
    ) throws -> GUIWindowContent {
        let rows = kinds.enumerated().map { index, kind in
            GUIVisualRow(kind: kind, rowId: UInt64(index + 1), bufLine: 0, contentHash: UInt32(index + 1),
                         text: "row \(index)", spans: [])
        }
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 2)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 2), clipRect: rect,
            viewport: GUIViewportSummary(
                top: top, left: 0, rows: 2, cols: 80, totalLines: totalLines,
                visualRowOffset: UInt32(offset), totalVisualRows: totalVisualRows ?? UInt32(rows.count)
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: top, anchorLeft: 0, anchorVisualRowOffset: offset,
            visibleStartLine: top, visibleEndLine: totalLines, overscanStartLine: 0, overscanEndLine: totalLines,
            contentEpoch: 8, layoutGeneration: 1, scrollSeq: 0, isWrapped: mode == .residentWrapped || wrappedScroll
        )
        return try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: mode, rows: rows,
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll, hiddenRows: hiddenRows
        )
    }

    @Test("resident gutter retains a matching base and explicit empty replacement clears overrides")
    @MainActor func residentGutterRetainAndClear() throws {
        let (dispatcher, _) = makeDispatcher()
        let warning = Wire.GutterEntry(
            bufLine: 5, displayType: .normal, signType: .diagWarning
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            epoch: 42, overrides: [warning]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiGutter(data: retainedGutterUpdate(
            epoch: 42, cursorLine: 6
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        let retained = try #require(dispatcher.committedEditorSnapshot?.windowGutters[7])
        #expect(retained.cursorLine == 6)
        #expect(retained.entries[5].signType == .diagWarning)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            epoch: 42, cursorLine: 7, overrides: []
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        let cleared = try #require(dispatcher.committedEditorSnapshot?.windowGutters[7])
        #expect(cleared.cursorLine == 7)
        #expect(cleared.entries[5].signType == .none)
    }

    @Test("resident gutter epoch switch replaces its base and stale retain rejects transaction")
    @MainActor func residentGutterEpochSwitchAndReject() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            epoch: 42,
            overrides: [Wire.GutterEntry(
                bufLine: 5, displayType: .normal, signType: .diagWarning
            )]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 43)))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            epoch: 43,
            overrides: [Wire.GutterEntry(
                bufLine: 8, displayType: .normal, signType: .gitAdded
            )]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        let switched = try #require(dispatcher.committedEditorSnapshot?.windowGutters[7])
        #expect(switched.entries.residentIdentity == Wire.ResidentGutterIdentity(
            contentEpoch: 43, lineCount: 24
        ))
        #expect(switched.entries[5].signType == .none)
        #expect(switched.entries[8].signType == .gitAdded)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiGutter(data: retainedGutterUpdate(
            epoch: 42, cursorLine: 9
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 3, lastAppliedFrameSeq: 2,
            reason: .invalidResidentGutter(windowId: 7, contentEpoch: 42)
        ))
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 2)
    }

    @Test("resident gutter replacement rejects a line count outside the final row store")
    @MainActor func residentGutterLineCountRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(
            epoch: 42, rowCount: 12, totalLines: 12
        )))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            epoch: 42, lineCount: 300, overrides: []
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: .invalidResidentGutter(windowId: 7, contentEpoch: 42)
        ))
        #expect(dispatcher.committedEditorSnapshot == nil)
    }

    @Test("resident gutter retain rejects on a keyframe without a committed base")
    @MainActor func residentGutterKeyframeRetainRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(epoch: 42)))
        dispatcher.dispatch(.guiGutter(data: retainedGutterUpdate(
            epoch: 42, cursorLine: 0
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(results.last == .rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: .invalidResidentGutter(windowId: 7, contentEpoch: 42)
        ))
        #expect(dispatcher.committedEditorSnapshot == nil)
    }

    @Test("resident A2 insert and delete project retained suffix rows by final index")
    @MainActor func residentStructuralEditProjectsSuffixRows() throws {
        let (dispatcher, _) = makeDispatcher()

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try residentWindowContent(
            epoch: 42, rowCount: 300, totalLines: 300
        )))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            epoch: 42, lineCount: 300, overrides: []
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let inserted: [GUIWindowRowDeltaEntry] = (0..<3).map { (offset: Int) in
            let row = GUIVisualRow(
                kind: .normal, rowId: UInt64(1_001 + offset),
                bufLine: UInt32(50 + offset), contentHash: UInt32(1_001 + offset),
                text: "inserted \(offset)", spans: []
            )
            return .full(row)
        }
        let insertDelta = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 300, resultRowCount: 302,
            rowSplices: [GUIWindowRowSplice(
                startIndex: 50, deleteCount: 1, insertEntries: inserted
            )],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [],
            paneGeometry: residentGeometry(totalLines: 302), cursorline: nil
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: insertDelta))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            epoch: 42, lineCount: 302,
            overrides: [Wire.GutterEntry(
                bufLine: 53, displayType: .normal, signType: .diagWarning
            )]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        let insertedSnapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(insertedSnapshot.windowContents[7]?.rowStore.mode == .resident)
        let shiftedSuffix = try #require(insertedSnapshot.windowContents[7]?.rowStore.row(at: 53))
        #expect(shiftedSuffix.text == "row 51")
        #expect(shiftedSuffix.bufLine == 53)
        #expect(insertedSnapshot.windowGutters[7]?.entries.entry(rowIndex: 53)?.signType == .diagWarning)

        let restoredLine = GUIWindowRowDeltaEntry.full(GUIVisualRow(
            kind: .normal, rowId: 51, bufLine: 50,
            contentHash: 51, text: "row 50", spans: []
        ))
        let deleteDelta = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 302, resultRowCount: 300,
            rowSplices: [GUIWindowRowSplice(
                startIndex: 50, deleteCount: 3, insertEntries: [restoredLine]
            )],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [],
            paneGeometry: residentGeometry(totalLines: 300), cursorline: nil
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: deleteDelta))
        dispatcher.dispatch(.guiGutter(data: try residentGutter(
            epoch: 42, lineCount: 300,
            overrides: [Wire.GutterEntry(
                bufLine: 51, displayType: .normal, signType: .gitAdded
            )]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        let restoredSnapshot = try #require(dispatcher.committedEditorSnapshot)
        let restoredSuffix = try #require(restoredSnapshot.windowContents[7]?.rowStore.row(at: 51))
        #expect(restoredSuffix.text == "row 51")
        #expect(restoredSuffix.bufLine == 51)
        #expect(restoredSnapshot.windowGutters[7]?.entries.entry(rowIndex: 51)?.signType == .gitAdded)
    }

    /// #2816: line spacing is a row-fit input, so it survives the connection reset.
    @Test("reconnect keeps the configured line spacing and re-fits only for a changed spacing")
    @MainActor func reconnectKeepsConfiguredLineSpacing() throws {
        var spacings: [Float] = []
        let (dispatcher, _) = makeDispatcher { effect in
            if case .lineSpacingChanged(let spacing) = effect { spacings.append(spacing) }
        }
        func commitSpacing(_ spacing: Float, frameSeq: UInt32) {
            dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: 1))
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
            dispatcher.dispatch(.guiLineSpacing(spacing: spacing))
            dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))
        }
        dispatcher.replaceConnection(with: 1)
        commitSpacing(1.5, frameSeq: 1)
        dispatcher.applyViewportResize(newCols: 100, newRows: 33)
        #expect(spacings == [1.5])

        dispatcher.replaceConnection(with: 2)
        #expect(dispatcher.frameState.lineSpacing == 1.5)
        #expect(dispatcher.frameState.cols == 100)
        #expect(dispatcher.frameState.rows == 33)

        commitSpacing(1.5, frameSeq: 1)
        #expect(dispatcher.frameState.lineSpacing == 1.5)
        #expect(spacings == [1.5])

        commitSpacing(2, frameSeq: 2)
        #expect(dispatcher.frameState.lineSpacing == 2)
        #expect(spacings == [1.5, 2])
    }

    @Test("late old title and background effects cannot overwrite replacement chrome")
    @MainActor func lateOldChromeEffectsAreRejected() throws {
        var title = ""
        var background = (red: UInt8(0), green: UInt8(0), blue: UInt8(0))
        let (dispatcher, _) = makeDispatcher { effect in
            switch effect {
            case .titleChanged(let value):
                title = value
            case .windowBackgroundChanged(let red, let green, let blue):
                background = (red, green, blue)
            default:
                break
            }
        }
        dispatcher.replaceConnection(with: 1)

        let old = try decodedFrame([
            .setTitle("old"),
            .setWindowBg(r: 255, g: 0, b: 0),
        ])
        dispatcher.dispatch(old, connectionID: 1)
        #expect(title == "old")
        #expect(background.red == 255)

        dispatcher.replaceConnection(with: 2)
        let replacement = try decodedFrame([
            .setTitle("replacement"),
            .setWindowBg(r: 0, g: 0, b: 255),
        ])
        dispatcher.dispatch(replacement, connectionID: 2)
        #expect(title == "replacement")
        #expect(background.blue == 255)

        dispatcher.dispatch(old, connectionID: 1)
        #expect(title == "replacement")
        #expect(background.red == 0)
        #expect(background.blue == 255)
    }

    @Test("late old failure and presentation cannot disturb replacement connection")
    @MainActor func lateOldCallbacksCannotDisturbReplacement() throws {
        let (dispatcher, _) = makeDispatcher()
        dispatcher.replaceConnection(with: 1)
        dispatcher.dispatch(.beginFrame(frameSeq: 80, baseFrameSeq: 0, generation: 30))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))
        dispatcher.dispatch(.commitFrame(frameSeq: 80, seq: 0))
        let oldSnapshot = try #require(dispatcher.committedEditorSnapshot)

        dispatcher.replaceConnection(with: 2)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))

        dispatcher.decodedFrameFailed(
            DecodedFrameFailure(
                error: .unknownOpcode(0xFF),
                envelope: FrameEnvelope(generation: 30, frameSeq: 81, baseFrameSeq: 80)
            ),
            connectionID: 1
        )
        #expect(dispatcher.openFrameSeq == 1)
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let newSnapshot = try #require(dispatcher.committedEditorSnapshot)
        let pending = try #require(dispatcher.pendingPresentationFrame())

        dispatcher.promoteVisibleEditorPresentation(
            snapshot: oldSnapshot, localTransform: nil, connectionID: 1
        )
        #expect(dispatcher.visibleEditorSnapshot == nil)
        #expect(dispatcher.pendingPresentationFrame() == pending)

        dispatcher.promoteVisibleEditorPresentation(
            snapshot: newSnapshot, localTransform: nil, connectionID: 2
        )
        #expect(dispatcher.visibleEditorSnapshot?.generation == 1)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == nil)
    }

    private func overlayDelta(windowId: UInt16 = 7, epoch: UInt32 = 42) -> GUIWindowOverlayDelta {
        GUIWindowOverlayDelta(
            windowId: windowId, contentEpoch: epoch, cursorVisible: true,
            cursorRow: 0, cursorCol: 1, cursorShape: .beam, cursorline: nil
        )
    }

    private func policy(stagingWeight: FrameResourceWeight) -> FrameResourcePolicy {
        let defaults = FrameResourcePolicy.default
        return FrameResourcePolicy(
            wire: defaults.wire, decode: defaults.decode,
            staging: .init(weight: stagingWeight), resident: defaults.resident
        )
    }

    @Test("committed editor snapshot contains complete surfaces after freeze")
    @MainActor func committedEditorSnapshotContainsCompleteSurfaces() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry()

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.frameSeq == 1)
        #expect(snapshot.surfaces.count == 1)
        #expect(snapshot.windowContents[1] != nil)
        #expect(snapshot.windowGutters[1] != nil)
        #expect(snapshot.surfaces.first?.paneGeometry == geometry)
    }

    @Test("snapshot factory rejects orphan gutter and indent-guide state")
    func snapshotFactoryRejectsOrphanSurfaceState() throws {
        let geometry = editorGeometry(windowId: 1, lineNumberWidth: 0, signColWidth: 0)
        let content = try editorContent(windowId: 1, geometry: geometry)
        let orphanGeometry = editorGeometry(windowId: 2)
        let orphanGutter = editorGutter(windowId: 2, geometry: orphanGeometry)
        let orphanGuides = IndentGuideData(windowId: 2, tabWidth: 4, activeGuideCol: 0xFFFF, guideCols: [2], lineIndentLevels: [1])

        let gutterResult = CommittedEditorSnapshot.make(
            generation: 1,
            frameSeq: 1,
            frameState: FrameState(cols: 80, rows: 24),
            themeColors: nil,
            windowContents: [1: content],
            windowGutters: [2: orphanGutter],
            windowIndentGuides: [:]
        )
        guard case .failure(.missingWindowReference(windowId: 2)) = gutterResult else {
            Issue.record("expected orphan gutter rejection")
            return
        }

        let guidesResult = CommittedEditorSnapshot.make(
            generation: 1,
            frameSeq: 1,
            frameState: FrameState(cols: 80, rows: 24),
            themeColors: nil,
            windowContents: [1: content],
            windowGutters: [:],
            windowIndentGuides: [2: orphanGuides]
        )
        guard case .failure(.missingWindowReference(windowId: 2)) = guidesResult else {
            Issue.record("expected orphan indent-guide rejection")
            return
        }
    }

    @Test("metadata and unrelated-window commits preserve resident projection and scroll state")
    @MainActor func unrelatedEditorCommitsPreserveResidentProjection() throws {
        var resetCount = 0
        let (dispatcher, gui) = makeDispatcher { effect in
            if case .scrollPresentationReset = effect { resetCount += 1 }
        }
        let observationCount = Mutex(0)
        let resetPresentation = GUIScrollPresentation(
            windowId: 7,
            resetRequired: true,
            anchorTop: 5,
            anchorLeft: 0,
            anchorVisualRowOffset: 0,
            visibleStartLine: 5,
            visibleEndLine: 20,
            overscanStartLine: 4,
            overscanEndLine: 21,
            contentEpoch: 42,
            layoutGeneration: 1
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent(scrollPresentation: resetPresentation)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(resetCount == 1)

        withObservationTracking {
            _ = gui.windowContents
        } onChange: {
            observationCount.withLock { $0 += 1 }
        }

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 2))
        dispatcher.dispatch(.setCursorShape(.beam))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(observationCount.withLock { $0 } == 0)
        #expect(resetCount == 1)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 3))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent(windowId: 8)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(observationCount.withLock { $0 } == 1)
        #expect(resetCount == 1)
        #expect(gui.windowContents.keys.sorted() == [7, 8])
    }

    @Test("freeze rejects content that requires a missing gutter")
    @MainActor func freezeRejectsMissingRequiredGutter() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let geometry = editorGeometry()

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.windowContents.isEmpty)
        #expect(dispatcher.committedEditorSnapshot == nil)
        guard case .rejected(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 0, reason: .missingWindowGutter(windowId: 1)) = results.first else {
            Issue.record("expected missing gutter rejection")
            return
        }
    }

    @Test("freeze accepts explicitly gutterless zero-width geometry")
    @MainActor func freezeAcceptsExplicitGutterlessGeometry() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(lineNumberWidth: 0, signColWidth: 0)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.windowGutters.isEmpty)
        guard case .none = try #require(snapshot.surfaces.first).gutter else {
            Issue.record("expected explicit gutterless surface")
            return
        }
    }

    @Test("freeze rejects gutter widths that differ from pane geometry")
    @MainActor func freezeRejectsIncompatibleGutterWidths() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let geometry = editorGeometry(lineNumberWidth: 4, signColWidth: 1)
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: geometry.contentRect.row, contentCol: geometry.contentRect.col, contentHeight: geometry.contentRect.height,
            isActive: true, contentWidth: geometry.contentRect.width + 1, cursorLine: 0, lineNumberStyle: .hybrid,
            lineNumberWidth: 3, signColWidth: UInt8(geometry.gutterMetrics.signColWidth), entries: []
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 4, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.guiGutter(data: gutter))
        dispatcher.dispatch(.commitFrame(frameSeq: 4, seq: 0))

        #expect(gui.windowContents.isEmpty)
        #expect(dispatcher.committedEditorSnapshot == nil)
        guard case .rejected(generation: 1, frameSeq: 4, lastAppliedFrameSeq: 0, reason: .incompatibleWindowGeometry(windowId: 1)) = results.first else {
            Issue.record("expected incompatible geometry rejection")
            return
        }
    }

    @Test("freeze rejects multiple active gutter owners before publication")
    @MainActor func freezeRejectsMultipleActiveGutters() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let firstGeometry = editorGeometry(windowId: 1)
        let secondGeometry = editorGeometry(windowId: 2)

        dispatcher.dispatch(.beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1, geometry: firstGeometry)))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 2, geometry: secondGeometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 1, geometry: firstGeometry)))
        dispatcher.dispatch(.guiGutter(data: editorGutter(windowId: 2, geometry: secondGeometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 5, seq: 0))

        #expect(gui.windowContents.isEmpty)
        #expect(dispatcher.committedEditorSnapshot == nil)
        guard case .rejected(generation: 1, frameSeq: 5, lastAppliedFrameSeq: 0, reason: .invalidActiveWindow(windowId: 2)) = results.first else {
            Issue.record("expected multiple-active-window rejection")
            return
        }
    }

    @Test("visible editor snapshot advances only after matching presentation")
    @MainActor func visibleSnapshotAdvancesOnlyAfterMatchingPresentation() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(lineNumberWidth: 0, signColWidth: 0)

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let firstSnapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(dispatcher.visibleEditorSnapshot == nil)
        #expect(dispatcher.pendingPresentationFrame() == GUICommittedFrame(generation: 1, frameSeq: 1))

        dispatcher.promoteVisibleEditorSnapshot(firstSnapshot)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == nil)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("shell-only")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == nil)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        let thirdSnapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(thirdSnapshot.frameSeq == 3)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == GUICommittedFrame(generation: 1, frameSeq: 3))

        dispatcher.promoteVisibleEditorSnapshot(firstSnapshot)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame() == GUICommittedFrame(generation: 1, frameSeq: 3))

        dispatcher.promoteVisibleEditorSnapshot(thirdSnapshot)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 3)
        #expect(dispatcher.pendingPresentationFrame() == nil)
    }

    @Test("older in-flight presentation promotes when a newer commit is pending")
    @MainActor func olderInFlightPresentationPromotesWhileNewerCommitIsPending() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(lineNumberWidth: 0, signColWidth: 0)

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let visibleBase = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(visibleBase)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        let inFlightA = try #require(dispatcher.committedEditorSnapshot)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        let inFlightB = try #require(dispatcher.committedEditorSnapshot)
        let inFlightBFrame = GUICommittedFrame(generation: inFlightB.generation, frameSeq: inFlightB.frameSeq)
        #expect(dispatcher.pendingPresentationFrame() == inFlightBFrame)

        dispatcher.promoteVisibleEditorSnapshot(inFlightA)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        #expect(dispatcher.pendingPresentationFrame() == inFlightBFrame)
    }

    @Test("visible presentation retains captured local transform")
    @MainActor func visiblePresentationRetainsCapturedLocalTransform() throws {
        let (dispatcher, _) = makeDispatcher()
        let geometry = editorGeometry(lineNumberWidth: 0, signColWidth: 0)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(geometry: geometry)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        let transform = EditorLocalPresentationTransform(windowId: 1, offset: CGPoint(x: 7, y: 11))

        dispatcher.promoteVisibleEditorPresentation(snapshot: snapshot, localTransform: transform)

        #expect(dispatcher.visibleEditorPresentation?.snapshot.frameSeq == 1)
        #expect(dispatcher.visibleEditorPresentation?.localTransform == transform)
    }

    // MARK: - Nothing paints between begin and commit

    @Test("observable GUIState is unchanged between begin and a partial frame")
    @MainActor func guiStateUnchangedMidTransaction() throws {
        let (dispatcher, gui) = makeDispatcher()

        // Establish a committed baseline so we have a "presented" tab bar.
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("old.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(gui.tabBarState.tabs.first?.label == "old.ex")

        // Open a new transaction and stage a different tab bar, but do NOT commit.
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("new.ex")]))

        // The presented state still shows the last committed frame.
        #expect(gui.tabBarState.tabs.first?.label == "old.ex")
    }

    @Test("committed cursor shape is unchanged between begin and a partial frame")
    @MainActor func frameStateUnchangedMidTransaction() throws {
        let (dispatcher, _) = makeDispatcher()

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.setCursorShape(.block))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.metadata.cursorShape == .block)

        // Stage a shape change without committing; the presented shape holds.
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.setCursorShape(.beam))
        #expect(dispatcher.committedEditorSnapshot?.metadata.cursorShape == .block)
    }

    // MARK: - Commit promotes atomically

    @Test("commit promotes all staged commands in one batch")
    @MainActor func commitPromotesStagedCommands() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("a.ex")]))
        dispatcher.dispatch(.setCursorShape(.beam))
        // Nothing promoted yet.
        #expect(gui.tabBarState.tabs.isEmpty)
        #expect(dispatcher.committedEditorSnapshot == nil)

        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        // Both staged mutations land together at commit.
        #expect(gui.tabBarState.tabs.first?.label == "a.ex")
        #expect(dispatcher.committedEditorSnapshot?.metadata.cursorShape == .beam)
        #expect(dispatcher.lastCommittedFrameSeq == 1)
    }

    @Test("onFrameReady fires only at commit, not on staged commands")
    @MainActor func frameReadyFiresAtCommit() throws {
        let (dispatcher, _) = makeDispatcher()
        var readyCount = 0
        dispatcher.onFrameReady = { readyCount += 1 }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("a.ex")]))
        #expect(readyCount == 0)

        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(readyCount == 1)
    }

    // MARK: - Delta-base validation

    @Test("delta frame committing against the last committed seq promotes cleanly")
    @MainActor func deltaBaseMatchesCommits() throws {
        let (dispatcher, gui) = makeDispatcher()

        dispatcher.dispatch(.beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("base.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 5, seq: 0))

        // Next frame is a delta whose base names the frame we just committed.
        dispatcher.dispatch(.beginFrame(frameSeq: 6, baseFrameSeq: 5, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("delta.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 6, seq: 0))

        #expect(gui.tabBarState.tabs.first?.label == "delta.ex")
        #expect(dispatcher.lastCommittedFrameSeq == 6)
    }

    @Test("delta frame with empty guiTheme rejects promotion")
    @MainActor func deltaFrameWithEmptyThemeErrors() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("base.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 5, seq: 0))
        let baselineThemeBg = gui.themeColors.editorBg

        dispatcher.dispatch(.beginFrame(frameSeq: 6, baseFrameSeq: 5, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: []))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("empty-delta.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 6, seq: 0))

        #expect(gui.protocolErrorState.isPresented == false)
        #expect(gui.themeColors.editorBg == baselineThemeBg)
        #expect(gui.tabBarState.tabs.first?.label == "base.ex")
        #expect(results.count == 2)
        guard case .rejected(generation: 1, frameSeq: 6, lastAppliedFrameSeq: _, reason: .incompleteTheme(let missing)) = results.last else {
            Issue.record("expected incomplete-theme rejection")
            return
        }
        #expect(missing.contains(0x01))
        #expect(missing.contains(0xA0))
    }

    @Test("delta frame with partial guiTheme rejects promotion")
    @MainActor func deltaFrameWithPartialThemeErrors() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("base.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 5, seq: 0))
        let baselineThemeBg = gui.themeColors.editorBg

        dispatcher.dispatch(.beginFrame(frameSeq: 6, baseFrameSeq: 5, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: [(GUI_COLOR_EDITOR_BG, 0x00, 0x00, 0x00)]))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("partial-delta.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 6, seq: 0))

        #expect(gui.protocolErrorState.isPresented == false)
        #expect(gui.themeColors.editorBg == baselineThemeBg)
        #expect(gui.tabBarState.tabs.first?.label == "base.ex")
        #expect(results.count == 2)
        guard case .rejected(generation: 1, frameSeq: 6, lastAppliedFrameSeq: _, reason: .incompleteTheme(let missing)) = results.last else {
            Issue.record("expected incomplete-theme rejection")
            return
        }
        #expect(missing.contains(0x02))
        #expect(missing.contains(0xA0))
    }

    // MARK: - Invalidation requests a keyframe with no partial promotion

    @Test("commit seq mismatch invalidates with no promotion and requests keyframe")
    @MainActor func seqMismatchInvalidates() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        // Commit a clean baseline so lastCommittedFrameSeq is known.
        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("good.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        // Open a frame, stage a change, then commit with the WRONG seq.
        dispatcher.dispatch(.beginFrame(frameSeq: 4, baseFrameSeq: 3, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("bad.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 99, seq: 0))

        // No partial promotion: the presented tab bar is still the good frame.
        #expect(gui.tabBarState.tabs.first?.label == "good.ex")
        // Keyframe requested carrying the last good frame_seq.
        #expect(requested == [3])
        // Resync hint raised.
        #expect(gui.resyncState.pending == true)
        #expect(gui.resyncState.lastGoodFrameSeq == 3)
        #expect(dispatcher.lastCommittedFrameSeq == 3)
    }

    @Test("pending resync debounces further keyframe requests until a valid commit")
    @MainActor func resyncDebouncesRequests() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        // First invalidation: commit with no open transaction.
        dispatcher.dispatch(.commitFrame(frameSeq: 7, seq: 0))
        #expect(requested == [0])

        // Stale in-flight frame: base mismatch while resync is already pending.
        // It must discard silently without re-requesting (#2267 review: every
        // stale frame after an invalidation fails its base check; re-requesting
        // per frame would force a duplicate BEAM render each).
        dispatcher.dispatch(.beginFrame(frameSeq: 8, baseFrameSeq: 7, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("stale.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 8, seq: 0))
        #expect(requested == [0])

        // The keyframe arrives: pending clears and content promotes.
        dispatcher.dispatch(.beginFrame(frameSeq: 9, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("fresh.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 9, seq: 0))
        #expect(gui.resyncState.pending == false)
        #expect(gui.tabBarState.tabs.first?.label == "fresh.ex")
    }

    @Test("a stale delta commit does not clear a pending resync")
    @MainActor func staleDeltaDoesNotClearPendingResync() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("rogue.ex")]))
        #expect(requested == [1])

        // This delta is valid against our retained baseline, but it is not the
        // requested base-0 recovery frame and must not dismiss the pending hint.
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("stale.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(gui.resyncState.pending == true)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(gui.resyncState.pending == false)
    }

    @Test("invalidating a requested keyframe sends one replacement request")
    @MainActor func failedKeyframeRequestsReplacement() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(requested == [0])
        #expect(gui.resyncState.lastGoodFrameSeq == 0)

        // A base-0 frame has answered the request, but fails validation before it
        // can commit. It must reopen the request window instead of hanging forever.
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: []))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(requested == [0, 0])
        #expect(gui.resyncState.pending == true)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(gui.resyncState.pending == false)
    }

    @Test("double begin (truncation) invalidates the open frame and requests keyframe")
    @MainActor func doubleBeginTruncates() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("staged.ex")]))
        // A new begin before commit: the first frame was truncated.
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))

        // The truncated frame promoted nothing.
        #expect(gui.tabBarState.tabs.isEmpty)
        #expect(requested == [0]) // no good frame yet
        #expect(gui.resyncState.pending == true)
    }

    @Test("base mismatch invalidates without promotion")
    @MainActor func baseMismatchInvalidates() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 10, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("base.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 10, seq: 0))

        // Delta whose base names a frame this client never committed (7, not 10).
        dispatcher.dispatch(.beginFrame(frameSeq: 11, baseFrameSeq: 7, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("orphan.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 11, seq: 0))

        #expect(gui.tabBarState.tabs.first?.label == "base.ex")
        #expect(requested == [10])
        #expect(gui.resyncState.pending == true)
        #expect(gui.resyncState.lastGoodFrameSeq == 10)
    }

    @Test("commit with no open begin invalidates and requests keyframe")
    @MainActor func commitWithoutBeginInvalidates() throws {
        let (dispatcher, _) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(requested == [0])
    }

    @Test("decodeFailed inside an open transaction invalidates and requests keyframe")
    @MainActor func decodeFailureInsideTransactionInvalidates() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("partial.ex")]))
        dispatcher.decodeFailed()

        #expect(gui.tabBarState.tabs.isEmpty)
        #expect(requested == [0])
        #expect(gui.resyncState.pending == true)
        // A subsequent decode failure with no open transaction is a no-op.
        requested.removeAll()
        dispatcher.decodeFailed()
        #expect(requested.isEmpty)
    }

    @Test("correlated decode failure rejects once, preserves snapshots, and recovers through keyframe and delta")
    @MainActor func correlatedDecodeFailureRecoversImmediately() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.replaceConnection(with: 1)
        var results: [FrameTransactionResult] = []
        var requested: [UInt32] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 4))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("last-good.ex")]))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let baseline = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: baseline,
            localTransform: nil,
            connectionID: 1
        )

        let failure = DecodedFrameFailure(
            error: .unknownOpcode(0xFF),
            envelope: FrameEnvelope(generation: 4, frameSeq: 2, baseFrameSeq: 1)
        )
        dispatcher.decodedFrameFailed(failure, connectionID: 1)

        #expect(results.last == .rejected(
            generation: 4,
            frameSeq: 2,
            lastAppliedFrameSeq: 1,
            reason: .decodeFailure(frameSeq: 2)
        ))
        #expect(results.count == 2)
        #expect(requested == [1])
        #expect(dispatcher.publicationCount == 1)
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == baseline.frameSeq)
        #expect(dispatcher.committedEditorSnapshot?.generation == baseline.generation)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == baseline.frameSeq)
        #expect(dispatcher.visibleEditorSnapshot?.generation == baseline.generation)
        #expect(gui.tabBarState.tabs.first?.label == "last-good.ex")
        #expect(gui.resyncState.pending)

        dispatcher.decodedFrameFailed(failure, connectionID: 1)
        dispatcher.decodedFrameFailed(DecodedFrameFailure(
            error: .malformed,
            envelope: FrameEnvelope(generation: 3, frameSeq: 99, baseFrameSeq: 1)
        ), connectionID: 1)
        dispatcher.decodedFrameFailed(
            DecodedFrameFailure(error: .insufficientData, envelope: nil),
            connectionID: 1
        )
        #expect(results.count == 2)
        #expect(requested == [1])
        #expect(dispatcher.publicationCount == 1)

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 5))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("recovered.ex")]))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent(epoch: 43)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(gui.resyncState.pending == false)
        #expect(gui.tabBarState.tabs.first?.label == "recovered.ex")
        #expect(results.last == .applied(generation: 5, frameSeq: 3))

        dispatcher.dispatch(.beginFrame(frameSeq: 4, baseFrameSeq: 3, generation: 5))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("next-delta.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 4, seq: 0))
        #expect(gui.tabBarState.tabs.first?.label == "next-delta.ex")
        #expect(results.last == .applied(generation: 5, frameSeq: 4))
        #expect(dispatcher.publicationCount == 3)
    }

    @Test("stale correlated resource failure preserves the newer generation")
    @MainActor func staleCorrelatedResourceFailureIsIgnored() {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 10, baseFrameSeq: 0, generation: 5))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 10, seq: 0))
        dispatcher.decodedFrameFailed(DecodedFrameFailure(
            error: .resource(.limitExceeded(
                dimension: .commands, used: 1, requested: 1, limit: 1
            )),
            envelope: FrameEnvelope(generation: 4, frameSeq: 99, baseFrameSeq: 0)
        ))

        #expect(results == [.applied(generation: 5, frameSeq: 10)])
        #expect(dispatcher.lastCommittedGeneration == 5)
        #expect(dispatcher.lastCommittedFrameSeq == 10)
        #expect(gui.resyncState.pending == false)
    }

    @Test("a clean commit after a resync clears the pending hint")
    @MainActor func cleanCommitClearsResyncHint() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.onRequestKeyframe = { _ in }

        // Force a resync.
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(gui.resyncState.pending == true)

        // The recovering keyframe arrives and commits cleanly.
        dispatcher.dispatch(.beginFrame(frameSeq: 7, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("recovered.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 7, seq: 0))

        #expect(gui.resyncState.pending == false)
        #expect(gui.resyncState.lastGoodFrameSeq == 0)
        #expect(gui.tabBarState.tabs.first?.label == "recovered.ex")
    }

    // MARK: - Prepared transaction publication contract (#2747)

    @Test("prepared publication is equivalent to the direct command fixture")
    @MainActor func preparedPublicationEquivalence() throws {
        let (direct, directGUI) = makeDispatcher()
        let (prepared, preparedGUI) = makeDispatcher()
        let content = try windowContent()
        let commands: [RenderCommand] = [
            .guiTheme(slots: completeThemeSlots()),
            .guiWindowContent(data: content),
            .guiTabBar(activeIndex: 0, tabs: [tab("equivalent.ex")]),
            .setCursorShape(.beam),
        ]

        for command in commands { direct.applyForTesting(command) }
        prepared.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        for command in commands { prepared.dispatch(command) }
        prepared.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(preparedGUI.themeColors.editorBg == directGUI.themeColors.editorBg)
        #expect(preparedGUI.windowContents[7]?.rows.map(\.text) == directGUI.windowContents[7]?.rows.map(\.text))
        #expect(preparedGUI.tabBarState.tabs.map(\.label) == directGUI.tabBarState.tabs.map(\.label))
        // The editor-global cursor shape is authoritative only on the committed
        // snapshot's metadata after the prepared publication (#2999 AC6).
        #expect(prepared.committedEditorSnapshot?.metadata.cursorShape == .beam)
    }

    @Test("one valid frame enters the publication boundary exactly once")
    @MainActor func onePublicationPerFrame() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("prepared.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(dispatcher.publicationCount == 1)
        #expect(results == [.applied(generation: 1, frameSeq: 1)])
        #expect(gui.windowContents[7]?.rows.first?.text == "old")
        #expect(gui.tabBarState.tabs.first?.label == "prepared.ex")
    }

    @Test("applied follows semantic publication and does not wait for Metal presentation")
    @MainActor func appliedAtSemanticBoundary() throws {
        let (dispatcher, gui) = makeDispatcher()
        var readyCount = 0
        var publicationSeenByApplied = false
        dispatcher.onFrameReady = { readyCount += 1 }
        dispatcher.onTransactionResult = { result in
            guard case .applied(generation: 4, frameSeq: 8) = result else { return }
            publicationSeenByApplied = dispatcher.publicationCount == 1 &&
                gui.tabBarState.tabs.first?.label == "semantic.ex" && readyCount == 0
        }

        dispatcher.dispatch(.beginFrame(frameSeq: 8, baseFrameSeq: 0, generation: 4))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("semantic.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 8, seq: 0))

        #expect(publicationSeenByApplied)
        #expect(readyCount == 1)
    }

    @Test("a delta frame without a presentation target clears the prior file identity")
    @MainActor func targetlessDeltaClearsPresentationTarget() throws {
        let (dispatcher, _) = makeDispatcher()
        let target = PresentationTarget(
            token: 41, windowID: 2, applicationRevision: 7, focusRequired: true
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.presentationTarget(target))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.metadata.presentationTarget == target)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.setCursorShape(.beam))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.committedEditorSnapshot?.metadata.presentationTarget == nil)
    }

    @Test("focused direct owner observes one committed update")
    @MainActor func focusedObservationIsAtomic() throws {
        let (dispatcher, gui) = makeDispatcher()
        let notificationCount = Mutex(0)

        withObservationTracking {
            _ = gui.tabBarState.tabs
        } onChange: {
            notificationCount.withLock { $0 += 1 }
        }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("atomic.ex")]))
        dispatcher.dispatch(.guiAgentChat(
            visible: true, status: .idle, model: "prepared-model", thinkingLevel: "medium",
            prompt: "", promptLineCount: 1, promptCursorLine: 0, promptCursorCol: 0,
            promptMode: .insert, promptVisibleRows: 1, promptCompletion: nil,
            pendingToolName: nil, pendingToolSummary: ""
        ))
        #expect(notificationCount.withLock { $0 } == 0)
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(notificationCount.withLock { $0 } == 1)
        #expect(gui.tabBarState.tabs.first?.label == "atomic.ex")
        #expect(gui.agentChatState.model == "prepared-model")
    }

    @Test("an early prepared callback observes all later semantic state")
    @MainActor func preparedCallbackObservesCompleteState() throws {
        let gui = GUIState()
        var observation: (Bool, String?, String, Set<UInt16>, Bool)?
        var dispatcherReference: CommandDispatcher?
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            applicationEffectSink: { effect in
                guard case .fontChanged = effect else { return }
                observation = (
                    gui.themeColors.hasAppliedTheme,
                    gui.windowContents[7]?.rows.first?.text,
                    gui.statusBarState.modeName,
                    dispatcherReference?.committedEditorSnapshot?.windowIds ?? [],
                    gui.completionState.content != nil
                )
            }
        )
        dispatcherReference = dispatcher

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.setFont(family: "Menlo", size: 14, ligatures: true, weight: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))
        dispatcher.dispatch(.guiStatusBar(status()))
        dispatcher.dispatch(.guiCompletion(
            visible: true, anchorRow: 3, anchorCol: 4, selectedIndex: 0,
            items: [Wire.CompletionItem(kind: 1, label: "commit", detail: "state")],
            documentation: "installed after the resource domain"
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(observation?.0 == true)
        #expect(observation?.1 == "old")
        #expect(observation?.2 == "INSERT")
        #expect(observation?.3 == Set([7]))
        #expect(observation?.4 == true)
    }

    @Test("prepared effects replay once in canonical order before acknowledgement")
    @MainActor func preparedEffectsReplayInCanonicalOrder() throws {
        var events: [String] = []
        var applicationEffects: [ApplicationCommitEffect] = []
        let (dispatcher, gui) = makeDispatcher { effect in
            applicationEffects.append(effect)
            switch effect {
            case .fontChanged: events.append("font")
            case .scrollPresentationReset: events.append("scroll")
            case .titleChanged: events.append("title")
            case .windowBackgroundChanged: events.append("background")
            case .documentEditedChanged: events.append("document-edited")
            case .accessibilityModeChanged: events.append("mode")
            case .lineSpacingChanged: events.append("spacing")
            case .cursorAnimationChanged: events.append("cursor-animation")
            case .agentChatVisibilityChanged: events.append("agent-chat")
            case .linkCursorChanged: events.append("link")
            case .focusOwnerChanged: events.append("focus-owner")
            case .agentDesktopNotification: events.append("agent-desktop-notification")
            case .nativeFileLocationAction: events.append("native-file-location")
            case .needsYouCountChanged: events.append("needs-you-count")
            }
        }
        gui.frontendExtensions.register(
            extensionID: "effects-test",
            decoder: { _ in events.append("extension") },
            view: { _ in AnyView(EmptyView()) }
        )
        dispatcher.onTransactionResult = { _ in events.append("transaction") }
        dispatcher.onFirstRender = { events.append("first-render") }
        dispatcher.onFramePresented = { events.append("presented") }
        dispatcher.onFrameReady = { events.append("ready") }

        let reset = GUIScrollPresentation(
            windowId: 7, resetRequired: true, anchorTop: 5, anchorLeft: 0,
            anchorVisualRowOffset: 0, visibleStartLine: 5, visibleEndLine: 8,
            overscanStartLine: 4, overscanEndLine: 9, contentEpoch: 42,
            layoutGeneration: 1
        )
        let runtime = FrontendExtensionRuntimeMessage(
            extensionID: "effects-test", channel: "commit", payload: Data([1])
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        // Deliberately scramble input order; prepared domains define replay order.
        dispatcher.dispatch(.setLinkCursor(active: true))
        dispatcher.dispatch(.guiAgentChat(
            visible: true, status: .idle, model: "model", thinkingLevel: "medium",
            prompt: "", promptLineCount: 1, promptCursorLine: 0,
            promptCursorCol: 0, promptMode: .insert, promptVisibleRows: 1,
            promptCompletion: nil, pendingToolName: nil, pendingToolSummary: ""
        ))
        dispatcher.dispatch(.guiExtensionRuntime(runtime))
        dispatcher.dispatch(.guiCursorAnimation(enabled: false))
        dispatcher.dispatch(.guiLineSpacing(spacing: 1.5))
        dispatcher.dispatch(.guiStatusBar(status()))
        dispatcher.dispatch(.setWindowBg(r: 0x22, g: 0x33, b: 0x44))
        dispatcher.dispatch(.setTitle("Committed"))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent(scrollPresentation: reset)))
        dispatcher.dispatch(.setFont(family: "Menlo", size: 14, ligatures: true, weight: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(events == [
            "font", "scroll", "cursor-animation", "spacing", "mode",
            "background", "title", "extension", "agent-chat", "link",
            "transaction", "first-render", "presented", "ready"
        ])
        #expect(applicationEffects == [
            .fontChanged(family: "Menlo", size: 14, ligatures: true, weight: 1),
            .scrollPresentationReset(windowID: 7),
            .cursorAnimationChanged(false),
            .lineSpacingChanged(1.5),
            .accessibilityModeChanged("INSERT"),
            .windowBackgroundChanged(red: 0x22, green: 0x33, blue: 0x44),
            .titleChanged("Committed"),
            .agentChatVisibilityChanged(true),
            .linkCursorChanged(true),
        ])
    }

    @Test("gutter and indent guide keys cannot collide across window ids")
    @MainActor func typedWindowCoalescingKeysDoNotCollide() throws {
        let (dispatcher, _) = makeDispatcher()
        let gutterGeometry = editorGeometry(windowId: 1001, lineNumberWidth: 3, signColWidth: 1)
        let gutter = editorGutter(windowId: 1001, geometry: gutterGeometry)
        let guides = IndentGuideData(
            windowId: 1, tabWidth: 4, activeGuideCol: 4,
            guideCols: [4, 8], lineIndentLevels: [2]
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try editorContent(windowId: 1001, geometry: gutterGeometry)))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent(windowId: 1)))
        dispatcher.dispatch(.guiGutter(data: gutter))
        dispatcher.dispatch(.guiIndentGuides(data: guides))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.windowGutters[1001]?.lineNumberWidth == 3)
        #expect(snapshot.windowIndentGuides[1]?.guideCols == [4, 8])
    }

    @Test("terminal resource-policy rejection preserves committed state and emits once")
    @MainActor func terminalResourcePolicyRejectionPreservesLastGood() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        var requested: [UInt32] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("committed.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("rejected.ex")]))
        dispatcher.resourcePolicyRejected()
        dispatcher.resourcePolicyRejected()

        #expect(dispatcher.lastCommittedFrameSeq == 1)
        #expect(gui.tabBarState.tabs.first?.label == "committed.ex")
        #expect(gui.resyncState.pending == false)
        #expect(requested.isEmpty)
        #expect(results.count == 2)
        guard case .rejected(
            generation: 1,
            frameSeq: 2,
            lastAppliedFrameSeq: 1,
            reason: .resourcePolicy
        ) = results.last else {
            Issue.record("expected one terminal resource-policy rejection")
            return
        }

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("adapted.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        #expect(dispatcher.lastCommittedFrameSeq == 3)
        #expect(gui.tabBarState.tabs.first?.label == "adapted.ex")
        #expect(gui.resyncState.pending == false)
        #expect(results.count == 3)
        #expect(results.last == .applied(generation: 1, frameSeq: 3))
    }

    @Test("semantic staging subtracts coalesced command replacements")
    @MainActor func stagingSubtractsCoalescedReplacements() throws {
        let staging = FrameResourceWeight(
            commands: 2, ownedUTF8Bytes: .max, arrayEntries: .max,
            rows: .max, spans: .max, overlays: .max,
            spliceEntries: .max, locatorEntries: .max
        )
        let gui = GUIState()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            resourcePolicy: policy(stagingWeight: staging)
        )
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("first.ex")]))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("replacement.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(gui.tabBarState.tabs.first?.label == "replacement.ex")
        #expect(results == [.applied(generation: 1, frameSeq: 1)])
    }

    @Test("semantic staging bounds append-only chrome across packets")
    @MainActor func stagingBoundsAppendOnlyChrome() throws {
        let staging = FrameResourceWeight(
            commands: 2, ownedUTF8Bytes: .max, arrayEntries: .max,
            rows: .max, spans: .max, overlays: .max,
            spliceEntries: .max, locatorEntries: .max
        )
        let gui = GUIState()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            resourcePolicy: policy(stagingWeight: staging)
        )
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let tabs = [Wire.BottomPanelTab(tabType: 0, name: "Messages")]
        let entry = Wire.MessageEntry(
            streamInstance: 1, id: 1, level: 1, subsystem: 0,
            timestampSecs: 0, filePath: "", text: "entry"
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiBottomPanel(
            visible: true, activeTabIndex: 0, heightPercent: 30,
            filterPreset: 0, tabs: tabs, entries: [entry]
        ))
        dispatcher.dispatch(.guiBottomPanel(
            visible: true, activeTabIndex: 0, heightPercent: 30,
            filterPreset: 0, tabs: tabs, entries: [entry]
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(dispatcher.publicationCount == 0)
        #expect(results == [.rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: .resourcePolicy
        )])
    }

    @Test("resource rejection preserves the complete resident transcript snapshot")
    @MainActor func stagingBoundsResultingTranscript() throws {
        let staging = FrameResourceWeight(
            commands: .max, ownedUTF8Bytes: 5, arrayEntries: .max,
            rows: .max, spans: .max, overlays: .max,
            spliceEntries: .max, locatorEntries: .max
        )
        let gui = GUIState()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            resourcePolicy: policy(stagingWeight: staging)
        )
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiAgentTranscript(
            mode: 0, epoch: 1, truncated: false, trimFront: 0, baseCount: 0,
            messages: [Wire.ChatMessage(beamId: 1, content: .user(text: "seed"))]
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let baseline = gui.agentChatState.transcriptSnapshot
        let baselineEpoch = gui.agentChatState.transcriptEpoch
        let baselineTruncated = gui.agentChatState.transcriptTruncated
        let baselineRevision = gui.agentChatState.transcriptRevision
        let baselinePrompt = gui.agentChatState.prompt
        let baselineModel = gui.agentChatState.model
        let baselineStatus = gui.agentChatState.status

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiAgentTranscript(
            mode: 1, epoch: 1, truncated: false, trimFront: 0, baseCount: 1,
            messages: [Wire.ChatMessage(beamId: 2, content: .assistant(text: "more"))]
        ))
        dispatcher.dispatch(.guiAgentChat(
            visible: true, status: .thinking, model: "would-publish", thinkingLevel: "high",
            prompt: "would-publish", promptLineCount: 1, promptCursorLine: 0,
            promptCursorCol: 0, promptMode: .normal, promptVisibleRows: 1,
            promptCompletion: nil, pendingToolName: nil, pendingToolSummary: ""
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.agentChatState.messages.map(\.id) == [1])
        #expect(gui.agentChatState.transcriptEpoch == baselineEpoch)
        #expect(gui.agentChatState.transcriptTruncated == baselineTruncated)
        #expect(gui.agentChatState.transcriptRevision == baselineRevision)
        #expect(gui.agentChatState.prompt == baselinePrompt)
        #expect(gui.agentChatState.model == baselineModel)
        #expect(gui.agentChatState.status == baselineStatus)
        #expect(gui.agentChatState.transcriptSnapshot.resourceWeight == baseline.resourceWeight)
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .resourcePolicy
        ))
    }

    @Test("cursor-only staging performs zero transcript accounting work")
    @MainActor func cursorOnlyStagingSkipsResidentTranscript() {
        for messageCount in [100, 10_000] {
            let (dispatcher, _) = makeDispatcher()
            let messages = (0..<messageCount).map { index in
                Wire.ChatMessage(
                    beamId: UInt32(index + 1),
                    content: .user(text: "resident message \(index)")
                )
            }

            dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
            dispatcher.dispatch(.guiAgentTranscript(
                mode: 0, epoch: 1, truncated: false, trimFront: 0,
                baseCount: 0, messages: messages
            ))
            dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

            #expect(dispatcher.lastTranscriptAccountingCounters?.changedEntriesMeasured == messageCount)

            dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
            dispatcher.dispatch(.setCursorShape(.beam))
            dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

            #expect(dispatcher.lastTranscriptAccountingCounters == AgentTranscriptAccountingCounters())
        }
    }

    @Test("resource failure in a later packet terminally rejects the open frame")
    @MainActor func crossPacketResourceFailureIsTerminal() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        var requested: [UInt32] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("last-good.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.decodedFrameFailed(DecodedFrameFailure(
            error: .resource(.limitExceeded(
                dimension: .ownedUTF8Bytes, used: 4, requested: 8, limit: 5
            )),
            envelope: nil
        ))

        #expect(gui.tabBarState.tabs.first?.label == "last-good.ex")
        #expect(requested.isEmpty)
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .resourcePolicy
        ))
    }

    @Test("semantic staging rejects resident result weight before publication")
    @MainActor func residentWeightRejectsBeforePublication() throws {
        let defaults = FrameResourcePolicy.default
        let residentLimit = FrameResourceWeight(
            commands: .max, ownedUTF8Bytes: .max, arrayEntries: .max,
            rows: 1, spans: .max, overlays: .max,
            spliceEntries: .max, locatorEntries: 1
        )
        let policy = FrameResourcePolicy(
            wire: defaults.wire,
            decode: defaults.decode,
            staging: defaults.staging,
            resident: .init(weightPerWindow: residentLimit)
        )
        let gui = GUIState()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui, resourcePolicy: policy
        )
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block,
            rows: [
                GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0,
                             contentHash: 1, text: "one", spans: []),
                GUIVisualRow(kind: .normal, rowId: 2, bufLine: 1,
                             contentHash: 2, text: "two", spans: [])
            ],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: []
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: content))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(gui.windowContents.isEmpty)
        #expect(results == [.rejected(
            generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0,
            reason: .resourcePolicy
        )])
    }

    @Test("correlated decode rejection is terminal, deduplicated, and preserves last-good")
    @MainActor func correlatedDecodeResourceRejection() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        var requested: [UInt32] = []
        dispatcher.onTransactionResult = { results.append($0) }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 4))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("last-good.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let envelope = FrameEnvelope(generation: 4, frameSeq: 2, baseFrameSeq: 1)
        dispatcher.resourcePolicyRejected(envelope: envelope)
        dispatcher.resourcePolicyRejected(envelope: envelope)

        #expect(dispatcher.lastCommittedFrameSeq == 1)
        #expect(gui.tabBarState.tabs.first?.label == "last-good.ex")
        #expect(gui.resyncState.pending == false)
        #expect(requested.isEmpty)
        #expect(results == [
            .applied(generation: 4, frameSeq: 1),
            .rejected(
                generation: 4, frameSeq: 2, lastAppliedFrameSeq: 1,
                reason: .resourcePolicy
            )
        ])
    }

    @Test("a later invalid domain rejects the whole frame without publication")
    @MainActor func partialFrameRejectionPublishesNothing() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("must-not-publish.ex")]))
        dispatcher.dispatch(.guiWindowOverlayDelta(data: overlayDelta(windowId: 99)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(dispatcher.publicationCount == 0)
        #expect(gui.tabBarState.tabs.isEmpty)
        #expect(gui.resyncState.pending == false)
        #expect(results == [.windowRefMiss(generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0, windowId: 99)])
    }

    @Test("incomplete, resource-rejected, and superseded frames replay no effects")
    @MainActor func nonPublishedFramesReplayNoEffects() throws {
        var effectCount = 0
        let countRelevantEffects: CommandDispatcher.ApplicationEffectSink = { effect in
            switch effect {
            case .titleChanged, .fontChanged:
                effectCount += 1
            default:
                break
            }
        }

        let (incomplete, _) = makeDispatcher(applicationEffectSink: countRelevantEffects)
        incomplete.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        incomplete.dispatch(.setTitle("incomplete"))
        incomplete.dispatch(.setFont(family: "Menlo", size: 14, ligatures: true, weight: 1))
        incomplete.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let (resourceRejected, _) = makeDispatcher(applicationEffectSink: countRelevantEffects)
        resourceRejected.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        resourceRejected.dispatch(.guiTheme(slots: completeThemeSlots()))
        resourceRejected.dispatch(.setTitle("resource rejected"))
        resourceRejected.resourcePolicyRejected()

        let (superseded, _) = makeDispatcher(applicationEffectSink: countRelevantEffects)
        superseded.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 2))
        superseded.dispatch(.guiTheme(slots: completeThemeSlots()))
        superseded.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        superseded.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        superseded.dispatch(.setTitle("superseded"))
        superseded.dispatch(.setFont(family: "Menlo", size: 14, ligatures: true, weight: 1))
        superseded.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(effectCount == 0)
    }

    @Test("settings from a frame missing its required theme remain unpublished")
    @MainActor func rejectedConfigStatePreservesLastGoodSettings() throws {
        let (dispatcher, gui) = makeDispatcher()
        var cursorBlinkChanges: [Bool] = []
        var results: [FrameTransactionResult] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: false, fontSize: 14)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: true, fontSize: 18)))

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 14)
        #expect(cursorBlinkChanges == [false])

        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 14)
        #expect(cursorBlinkChanges == [false])
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .missingTheme
        ))
    }

    @Test("settings from an abandoned frame never publish")
    @MainActor func abandonedConfigStatePreservesLastGoodSettings() throws {
        let (dispatcher, gui) = makeDispatcher()
        var cursorBlinkChanges: [Bool] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: false, fontSize: 14)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: true, fontSize: 18)))
        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 14)
        #expect(cursorBlinkChanges == [false])
    }

    @Test("settings publish once when their complete frame commits")
    @MainActor func committedConfigStatePublishesOnce() throws {
        let (dispatcher, gui) = makeDispatcher()
        var cursorBlinkChanges: [Bool] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: false, fontSize: 18)))

        #expect(gui.settingsState.isLoading)
        #expect(gui.settingsState.cursorBlink)
        #expect(cursorBlinkChanges.isEmpty)

        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(gui.settingsState.isLoading == false)
        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 18)
        #expect(cursorBlinkChanges == [false])
    }

    @Test("repeated settings replace in place under the staging resource limit")
    @MainActor func repeatedConfigStateUsesLastUpdateAndReplacementWeight() throws {
        let staging = FrameResourceWeight(
            commands: 2, ownedUTF8Bytes: .max, arrayEntries: .max,
            rows: .max, spans: .max, overlays: .max,
            spliceEntries: .max, locatorEntries: .max
        )
        let gui = GUIState()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            resourcePolicy: policy(stagingWeight: staging)
        )
        var cursorBlinkChanges: [Bool] = []
        var results: [FrameTransactionResult] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: true, fontSize: 14)))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: false, fontSize: 18)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 18)
        #expect(cursorBlinkChanges == [false])
        #expect(results == [.applied(generation: 1, frameSeq: 1)])
    }

    @Test("settings remain last-good when another staged command exceeds the resource limit")
    @MainActor func resourceRejectedConfigStatePreservesLastGoodSettings() throws {
        let staging = FrameResourceWeight(
            commands: 2, ownedUTF8Bytes: .max, arrayEntries: .max,
            rows: .max, spans: .max, overlays: .max,
            spliceEntries: .max, locatorEntries: .max
        )
        let gui = GUIState()
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            resourcePolicy: policy(stagingWeight: staging)
        )
        var cursorBlinkChanges: [Bool] = []
        var results: [FrameTransactionResult] = []
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: false, fontSize: 14)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiConfigState(config(cursorBlink: true, fontSize: 18)))
        dispatcher.dispatch(.setTitle("staged"))
        dispatcher.dispatch(.setWindowBg(r: 0x22, g: 0x33, b: 0x44))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(gui.settingsState.cursorBlink == false)
        #expect(gui.settingsState.fontSize == 14)
        #expect(cursorBlinkChanges == [false])
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .resourcePolicy
        ))
    }

    @Test("invalid transcript operations reject without publishing sibling state")
    @MainActor func invalidTranscriptRejectsWholeTransaction() throws {
        let invalidCommands: [(RenderCommand, PreparedFrameRejection)] = [
            (
                .guiAgentTranscript(mode: 1, epoch: 1, truncated: false, trimFront: 0, baseCount: 0, messages: []),
                .transcriptBeforeSeed
            ),
            (
                .guiAgentTranscript(mode: 1, epoch: 2, truncated: false, trimFront: 0, baseCount: 1, messages: []),
                .transcriptEpochMismatch
            ),
            (
                .guiAgentTranscript(mode: 1, epoch: 1, truncated: false, trimFront: 0, baseCount: 9, messages: []),
                .transcriptDesynced
            ),
        ]

        for (index, invalid) in invalidCommands.enumerated() {
            let (dispatcher, gui) = makeDispatcher()
            var results: [FrameTransactionResult] = []
            dispatcher.onTransactionResult = { results.append($0) }

            if index > 0 {
                dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
                dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
                dispatcher.dispatch(.guiAgentTranscript(
                    mode: 0, epoch: 1, truncated: false, trimFront: 0, baseCount: 0,
                    messages: [Wire.ChatMessage(beamId: 1, content: .user(text: "seed"))]
                ))
                dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("baseline.ex")]))
                dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
            }

            let baselinePublications = dispatcher.publicationCount
            let baselineTranscript = gui.agentChatState.transcriptSnapshot
            let baselineEpoch = gui.agentChatState.transcriptEpoch
            let baselineTruncated = gui.agentChatState.transcriptTruncated
            let baselineRevision = gui.agentChatState.transcriptRevision
            let baselinePrompt = gui.agentChatState.prompt
            let baselineModel = gui.agentChatState.model
            let baselineStatus = gui.agentChatState.status
            let frameSeq = UInt32(index > 0 ? 2 : 1)
            let baseSeq = UInt32(index > 0 ? 1 : 0)
            dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: baseSeq, generation: 1))
            if baseSeq == 0 { dispatcher.dispatch(.guiTheme(slots: completeThemeSlots())) }
            dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("must-not-publish.ex")]))
            dispatcher.dispatch(.guiAgentChat(
                visible: true, status: .thinking, model: "would-publish", thinkingLevel: "high",
                prompt: "would-publish", promptLineCount: 1, promptCursorLine: 0,
                promptCursorCol: 0, promptMode: .normal, promptVisibleRows: 1,
                promptCompletion: nil, pendingToolName: nil, pendingToolSummary: ""
            ))
            dispatcher.dispatch(invalid.0)
            dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))

            #expect(dispatcher.publicationCount == baselinePublications)
            #expect(gui.tabBarState.tabs.first?.label == (index > 0 ? "baseline.ex" : nil))
            #expect(results.last == .rejected(generation: 1, frameSeq: frameSeq, lastAppliedFrameSeq: UInt32(index > 0 ? 1 : 0), reason: invalid.1))
            #expect(gui.agentChatState.messages.map(\.id) == (index > 0 ? [1] : []))
            #expect(gui.agentChatState.transcriptEpoch == baselineEpoch)
            #expect(gui.agentChatState.transcriptTruncated == baselineTruncated)
            #expect(gui.agentChatState.transcriptRevision == baselineRevision)
            #expect(gui.agentChatState.prompt == baselinePrompt)
            #expect(gui.agentChatState.model == baselineModel)
            #expect(gui.agentChatState.status == baselineStatus)
            #expect(gui.agentChatState.transcriptSnapshot.resourceWeight == baselineTranscript.resourceWeight)
        }
    }

    @Test("a sibling cannot append to the prior child's equal-epoch transcript")
    @MainActor func subagentPeekRejectsAnotherChildsAppend() {
        func peek(_ index: UInt16) -> Wire.SubagentPeek {
            let left = Wire.SubagentPeek.Rect(row: 0, col: 0, width: 40, height: 30)
            let right = Wire.SubagentPeek.Rect(row: 0, col: 41, width: 40, height: 30)
            let siblings = [
                Wire.SubagentPeek.Sibling(token: "one", title: "One", state: 1),
                Wire.SubagentPeek.Sibling(token: "two", title: "Two", state: 1)
            ]
            let sibling = siblings[Int(index) - 1]
            let pane = Wire.SubagentPeek.Pane(
                windowID: 8, parentRect: left, peekRect: right, token: sibling.token,
                parent: "Parent", title: sibling.title, state: sibling.state, elapsed: "2s",
                index: index, siblings: siblings, brief: "Inspect", result: "", prompt: "",
                cursorRow: 0, cursorColumn: 0, flags: 1, notice: ""
            )
            return .init(parentWindowID: 7, steps: [], pane: pane)
        }

        let (dispatcher, gui) = makeDispatcher()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiAgentTranscript(
            mode: 0, epoch: 7, truncated: false, trimFront: 0, baseCount: 0,
            messages: [.init(beamId: 11, content: .user(text: "Parent seed"))]
        ))
        dispatcher.dispatch(.guiSubagentPeek(peek(1)))
        dispatcher.dispatch(.guiSubagentPeekTranscript(
            mode: 0, epoch: 7, truncated: false, trimFront: 0, baseCount: 0,
            messages: [.init(beamId: 11, content: .assistant(text: "First child seed"))]
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiAgentTranscript(
            mode: 1, epoch: 7, truncated: false, trimFront: 0, baseCount: 1,
            messages: [.init(beamId: 12, content: .assistant(text: "Do not publish"))]
        ))
        dispatcher.dispatch(.guiSubagentPeek(peek(2)))
        dispatcher.dispatch(.guiSubagentPeekTranscript(
            mode: 1, epoch: 7, truncated: false, trimFront: 0, baseCount: 1,
            messages: [.init(beamId: 12, content: .assistant(text: "Do not alias"))]
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(gui.subagentPeekState.metadata.pane?.token == "one")
        #expect(gui.subagentPeekState.transcript.messages.map(\.id) == [11])
        #expect(gui.agentChatState.messages.map(\.id) == [11])

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiSubagentPeek(peek(2)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(gui.subagentPeekState.metadata.pane?.token == "two")
        #expect(gui.subagentPeekState.transcript.messages.isEmpty)
        #expect(gui.agentChatState.messages.map(\.id) == [11])
    }

    @Test("duplicate and out-of-order frame sequences return typed rejections")
    @MainActor func duplicateAndOutOfOrderFramesReject() throws {
        for incoming: UInt32 in [5, 4] {
            let (dispatcher, _) = makeDispatcher()
            var results: [FrameTransactionResult] = []
            dispatcher.onTransactionResult = { results.append($0) }
            dispatcher.dispatch(.beginFrame(frameSeq: 5, baseFrameSeq: 0, generation: 1))
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
            dispatcher.dispatch(.commitFrame(frameSeq: 5, seq: 0))

            dispatcher.dispatch(.beginFrame(frameSeq: incoming, baseFrameSeq: 0, generation: 1))
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
            dispatcher.dispatch(.commitFrame(frameSeq: incoming, seq: 0))

            #expect(results.last == .rejected(generation: 1, frameSeq: incoming, lastAppliedFrameSeq: 5, reason: .frameSequenceNotIncreasing(lastFrameSeq: 5, incomingFrameSeq: incoming)))
            #expect(dispatcher.publicationCount == 1)
        }
    }

    @Test("missing window references and stale epochs reject before publication")
    @MainActor func windowReferenceAndEpochValidation() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowOverlayDelta(data: overlayDelta(epoch: 41)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.publicationCount == 1)
        #expect(results.last == .rejected(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, reason: .windowEpochMismatch(windowId: 7, expected: 42, actual: 41)))
        #expect(gui.windowContents[7]?.cursorShape == .block)
    }

    @Test("unsorted full content fails before resident construction or publication")
    @MainActor func unsortedContentIsTransactional() throws {
        let (dispatcher, gui) = makeDispatcher()
        let high = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 2,
            contentHash: 11, text: "high", spans: [])
        let low = GUIVisualRow(kind: .normal, rowId: 2, bufLine: 1,
            contentHash: 22, text: "low", spans: [])

        #expect(throws: ResidentRowStoreError.unsortedBufferLine(previous: 2, next: 1)) {
            _ = try GUIWindowContent(windowId: 7, fullRefresh: true, contentEpoch: 42,
                cursorRow: 0, cursorCol: 0, cursorShape: .block, rows: [high, low],
                selection: nil, searchMatches: [], diagnosticUnderlines: [],
                documentHighlights: [])
        }
        #expect(dispatcher.publicationCount == 0)
        #expect(gui.windowContents.isEmpty)
    }

    @Test("missing retained row reports targeted miss without partial publication")
    @MainActor func missingRetainedRowIsTransactional() throws {
        let (dispatcher, gui) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("baseline.ex")]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let missing = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            rows: [
                .reference(rowId: 1, contentHash: 11),
                .reference(rowId: 999, contentHash: 999)
            ], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            lineAnnotations: [], paneGeometry: nil, cursorline: nil
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("must-not-publish.ex")]))
        dispatcher.dispatch(.guiWindowRowsDelta(data: missing))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.publicationCount == 1)
        #expect(gui.tabBarState.tabs.first?.label == "baseline.ex")
        #expect(gui.windowContents[7]?.rows.first?.text == "old")
        #expect(results.last == .windowRefMiss(generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1, windowId: 7))
    }

    @Test("unregistered font resources reject a prepared frame")
    @MainActor func missingFontResourceRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent(fontId: 3)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(dispatcher.publicationCount == 0)
        #expect(results == [.rejected(generation: 1, frameSeq: 1, lastAppliedFrameSeq: 0, reason: .missingFontResource(fontId: 3))])
    }

    @Test("unregistered font resources in row splices reject a prepared frame")
    @MainActor func missingSpliceFontResourceRejects() throws {
        let (dispatcher, _) = makeDispatcher()
        var results: [FrameTransactionResult] = []
        dispatcher.onTransactionResult = { results.append($0) }

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try windowContent()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let replacement = GUIVisualRow(
            kind: .normal, rowId: 2, bufLine: 0, contentHash: 22,
            text: "new", spans: [GUIHighlightSpan(
                startCol: 0, endCol: 3, fg: 0xFFFFFF, bg: 0,
                attrs: 0, fontWeight: 0, fontId: 3
            )]
        )
        let delta = GUIWindowRowsDelta(
            windowId: 7, contentEpoch: 42, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 1, resultRowCount: 1,
            rowSplices: [GUIWindowRowSplice(
                startIndex: 0, deleteCount: 1, insertEntries: [.full(replacement)]
            )],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [], paneGeometry: nil,
            cursorline: nil
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: delta))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.publicationCount == 1)
        #expect(results.last == .rejected(
            generation: 1, frameSeq: 2, lastAppliedFrameSeq: 1,
            reason: .missingFontResource(fontId: 3)
        ))
    }

    @Test("publication operation count depends on changed domains, not command count")
    @MainActor func changedDomainOperationCount() throws {
        let (dispatcher, gui) = makeDispatcher()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        for index in 0..<100 {
            dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("\(index).ex")]))
        }
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        #expect(dispatcher.lastPublicationOperationCounts == PreparedFrameOperationCounts(
            theme: 0, windows: 0, chrome: 1, overlays: 0,
            resources: 0, focus: 0, metadata: 0
        ))
        #expect(dispatcher.publicationCount == 2)
        #expect(gui.tabBarState.tabs.first?.label == "99.ex")
    }

    // MARK: - Negative-guard dispatch (#2634)
    //
    // Sanctioned out-of-band commands have explicit match arms in dispatch() and
    // apply (or stage) directly. Everything else outside a transaction hits the
    // default branch: active recovery via invalidation and a keyframe request.
    // This is the negative-guard pattern from Go's model.go applyCommands.

    @Test("set_title applies immediately with no open transaction")
    @MainActor func titleAppliesOutOfBand() throws {
        var requested: [UInt32] = []
        var title: String?
        let (dispatcher, _) = makeDispatcher { effect in
            guard case .titleChanged(let value) = effect else { return }
            title = value
        }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.setTitle("buffer.ex"))

        #expect(title == "buffer.ex")
        #expect(requested.isEmpty) // out-of-band, not an invalidation
    }

    @Test("set_window_bg replays its local effect immediately after mutation")
    @MainActor func windowBgAppliesOutOfBand() throws {
        var requested: [UInt32] = []
        var callbackCount = 0
        var callbackSawInstalledState = false
        var dispatcherReference: CommandDispatcher?
        let expected: UInt32 = (0x28 << 16) | (0x2C << 8) | 0x34
        let (dispatcher, _) = makeDispatcher { effect in
            guard case .windowBackgroundChanged = effect else { return }
            callbackCount += 1
            callbackSawInstalledState = dispatcherReference?.frameState.defaultBg == expected
        }
        dispatcherReference = dispatcher
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.setWindowBg(r: 0x28, g: 0x2C, b: 0x34))

        #expect(dispatcher.frameState.defaultBg == expected)
        #expect(callbackCount == 1)
        #expect(callbackSawInstalledState)
        #expect(requested.isEmpty)
    }

    @Test("protocol_error applies immediately with no open transaction")
    @MainActor func protocolErrorAppliesOutOfBand() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.protocolError(message: "version mismatch"))

        #expect(gui.protocolErrorState.isPresented == true)
        #expect(requested.isEmpty)
    }

    @Test("set_font applies immediately with no open transaction")
    @MainActor func setFontAppliesOutOfBand() throws {
        var requested: [UInt32] = []
        var fontArgs: (family: String, size: UInt16, ligatures: Bool, weight: UInt8)?
        let (dispatcher, _) = makeDispatcher { effect in
            guard case .fontChanged(let family, let size, let ligatures, let weight) = effect else { return }
            fontArgs = (family, size, ligatures, weight)
        }
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.setFont(family: "JetBrainsMono Nerd Font", size: 14, ligatures: true, weight: 2))

        #expect(fontArgs?.family == "JetBrainsMono Nerd Font")
        #expect(fontArgs?.size == 14)
        #expect(fontArgs?.ligatures == true)
        #expect(fontArgs?.weight == 2)
        #expect(requested.isEmpty)
    }

    @Test("set_font_fallback applies immediately with no open transaction")
    @MainActor func setFontFallbackAppliesOutOfBand() throws {
        let (dispatcher, _) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        let fontManager = FontManager(name: "Menlo", size: 13.0, scale: 2.0)
        dispatcher.fontManager = fontManager

        dispatcher.dispatch(.setFontFallback(families: ["Symbols Nerd Font Mono", "Apple Color Emoji"]))

        #expect(requested.isEmpty)
    }

    @Test("register_font applies immediately with no open transaction")
    @MainActor func registerFontAppliesOutOfBand() throws {
        let (dispatcher, _) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        let fontManager = FontManager(name: "Menlo", size: 13.0, scale: 2.0)
        dispatcher.fontManager = fontManager

        dispatcher.dispatch(.registerFont(id: 1, family: "JetBrainsMono Nerd Font"))

        #expect(requested.isEmpty)
    }

    @Test("a committed gui_menu_bar reaches the menu bar state, which builds the Search menu")
    @MainActor func guiMenuBarReachesMenuBarState() throws {
        let (dispatcher, gui) = makeDispatcher()
        let items = [
            Wire.MenuBarItem(path: "s", label: "Search", kind: 1),
            Wire.MenuBarItem(path: "s s", label: "Search buffer", kind: 0, command: "search_buffer"),
        ]

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiMenuBar(items))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        #expect(gui.menuBarState.items == items)
        #expect(gui.menuBarState.nodes(.search).map(\.title) == ["Search buffer"])
    }

    @Test("gui_config_state outside a transaction rejects without mutating settings")
    @MainActor func guiConfigStateOutOfBandRejects() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        var cursorBlinkChanges: [Bool] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }
        gui.settingsState.onCursorBlinkChanged = { cursorBlinkChanges.append($0) }

        let configState = Wire.ConfigState(
            options: ["cursor_blink": .bool(false)],
            themePreviews: [],
            keybindings: []
        )
        dispatcher.dispatch(.guiConfigState(configState))

        #expect(gui.settingsState.isLoading)
        #expect(gui.settingsState.cursorBlink)
        #expect(cursorBlinkChanges.isEmpty)
        #expect(requested == [0])
        #expect(gui.resyncState.pending)
    }

    @Test("clipboard_write applies immediately with no open transaction")
    @MainActor func clipboardWriteAppliesOutOfBand() throws {
        let (dispatcher, _) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        dispatcher.dispatch(.clipboardWrite(target: 0, text: "yanked text"))

        let pasted = NSPasteboard.general.string(forType: .string)
        #expect(pasted == "yanked text")
        #expect(requested.isEmpty)
    }

    @Test("non-sanctioned command outside a transaction triggers keyframe request, not silent drop")
    @MainActor func chromeOutOfBandInvalidates() throws {
        let (dispatcher, gui) = makeDispatcher()
        var requested: [UInt32] = []
        dispatcher.onRequestKeyframe = { requested.append($0) }

        // guiTabBar has no explicit sanctioned match arm in dispatch() — negative guard.
        // Sending it outside a transaction must trigger active recovery (AC#5 / #2634):
        // the keyframe callback fires and the command is not applied, rather than being
        // silently dropped or partially applied.
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [tab("rogue.ex")]))

        #expect(gui.tabBarState.tabs.isEmpty)
        #expect(requested == [0])
        #expect(gui.resyncState.pending == true)
    }
}

private func wireFileTreeEntry(
    pathHash: UInt32,
    isDir: Bool = false,
    isExpanded: Bool = false,
    isSelected: Bool = false,
    isFocused: Bool = false,
    isActive: Bool = false,
    isDirty: Bool = false,
    isEditing: Bool = false,
    isLastChild: Bool = false,
    id: String,
    path: String,
    name: String,
    relPath: String,
    editingType: UInt8 = 0xFF,
    editingText: String = ""
) -> Wire.FileTreeEntry {
    Wire.FileTreeEntry(
        pathHash: pathHash,
        id: id,
        path: path,
        isDir: isDir,
        isExpanded: isExpanded,
        isSelected: isSelected,
        isFocused: isFocused,
        isActive: isActive,
        isDirty: isDirty,
        isEditing: isEditing,
        isLastChild: isLastChild,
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
        editingType: editingType,
        editingText: editingText
    )
}

@Suite("CommandDispatcher presentation samples")
struct CommandDispatcherPresentationSampleTests {
    @MainActor
    private func makeDispatcher() -> CommandDispatcher {
        CommandDispatcher(cols: 80, rows: 24, guiState: GUIState())
    }

    @MainActor
    private func commit(_ dispatcher: CommandDispatcher, frameSeq: UInt32,
                        baseFrameSeq: UInt32, inputSeq: UInt32) {
        dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: baseFrameSeq, generation: 1))
        if frameSeq == 1 {
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        }
        dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: inputSeq))
    }

    @Test("a newer semantic frame discards the unsubmitted sample as superseded")
    @MainActor func supersededSampleIsDiscarded() throws {
        let dispatcher = makeDispatcher()
        let first = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: first)
        let second = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 2, baseFrameSeq: 1, inputSeq: second)

        #expect(dispatcher.latency.snapshot().discardCounts[.superseded] == 1)
        #expect(dispatcher.capturePresentationInputSeq() == second)
    }

    @Test("capturing a presentation sequence does not consume it before submission")
    @MainActor func captureDoesNotConsumeBeforeSubmission() {
        let dispatcher = makeDispatcher()
        let seq = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: seq)

        #expect(dispatcher.capturePresentationInputSeq() == seq)
        #expect(dispatcher.capturePresentationInputSeq() == seq)

        dispatcher.acknowledgePresentationSubmission(inputSeq: seq)
        #expect(dispatcher.capturePresentationInputSeq() == 0)
    }

    @Test("an old submitted sequence cannot clear a newer pending correlation")
    @MainActor func oldSubmissionCannotConsumeNewerCorrelation() {
        let dispatcher = makeDispatcher()
        let old = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: old)
        let capturedOld = dispatcher.capturePresentationInputSeq()

        let newer = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 2, baseFrameSeq: 1, inputSeq: newer)
        dispatcher.acknowledgePresentationSubmission(inputSeq: capturedOld)

        #expect(dispatcher.capturePresentationInputSeq() == newer)
        dispatcher.acknowledgePresentationSubmission(inputSeq: newer)
        #expect(dispatcher.capturePresentationInputSeq() == 0)
    }

    @Test("an unavailable surface discards rather than selects the pending sample")
    @MainActor func unavailableSurfaceDiscardsPendingSample() throws {
        let dispatcher = makeDispatcher()
        let seq = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: seq)

        dispatcher.discardPendingPresentation(reason: .occluded)

        #expect(dispatcher.capturePresentationInputSeq() == 0)
        #expect(dispatcher.latency.snapshot().discardCounts[.occluded] == 1)
    }

    @Test("transient occlusion retains the committed frame for an event-driven retry")
    @MainActor func occlusionDefersPendingPresentation() throws {
        let dispatcher = makeDispatcher()
        let seq = dispatcher.latency.stamp()
        commit(dispatcher, frameSeq: 1, baseFrameSeq: 0, inputSeq: seq)

        let pendingFrame = dispatcher.pendingPresentationFrame()
        dispatcher.deferOccludedPresentation()

        #expect(dispatcher.capturePresentationInputSeq() == 0)
        #expect(dispatcher.latency.snapshot().discardCounts[.occluded] == 1)
        #expect(dispatcher.pendingPresentationFrame() == pendingFrame)
    }

    @Test("occlusion preserves exact operation correlation until retry or supersession")
    @MainActor func occlusionPreservesOperationCorrelation() throws {
        let dispatcher = makeDispatcher()
        var results: [NativeOperationResult] = []
        dispatcher.onOperationNativeResult = { results.append($0) }
        let firstOperation = PresentationOperation(
            operationID: 1, targetToken: 11, windowID: 2, applicationRevision: 8, focusRequired: true
        )
        let firstTarget = PresentationTarget(
            token: 11, windowID: 2, applicationRevision: 8, focusRequired: true
        )
        dispatcher.operationReadiness.register(firstOperation)
        dispatcher.operationReadiness.observeCommitted(target: firstTarget, generation: 3, frameSeq: 5)

        dispatcher.deferOccludedPresentation()
        #expect(results.isEmpty)

        dispatcher.operationReadiness.observePresented(
            target: firstTarget, generation: 3, frameSeq: 5, focusReady: true
        )
        #expect(results.count == 1)
        #expect(results.first?.operationID == 1)
        #expect(results.first?.outcome == .ready)

        let secondOperation = PresentationOperation(
            operationID: 2, targetToken: 12, windowID: 2, applicationRevision: 9, focusRequired: true
        )
        dispatcher.operationReadiness.register(secondOperation)
        dispatcher.operationReadiness.observeCommitted(
            target: PresentationTarget(
                token: 13, windowID: 2, applicationRevision: 10, focusRequired: true
            ),
            generation: 3,
            frameSeq: 6
        )
        #expect(results.last?.operationID == 2)
        #expect(results.last?.outcome == .superseded)
    }
}
