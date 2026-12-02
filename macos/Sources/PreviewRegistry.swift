/// Maps view names to constructed SwiftUI chrome views with mock state.

import MingaUI
import AppKit
import SwiftUI
import MingaProtocol

@MainActor
enum PreviewRegistry {
    /// Retains the production shell owner for capture readiness and metadata.
    private(set) static var captureAppState: AppState?


    /// Returns the intended screenshot size for a preview.
    static func size(named name: String) -> CGSize {
        PreviewSnapshotPolicy.size(named: name)
    }

    /// Builds the full-shell `ContentView` from a production preview `AppState`,
    /// wiring the app-only editor geometry, window chrome, and Metal editor
    /// surface exactly the way `MingaApp` does.
    static func productionContentView(_ appState: AppState) -> some View {
        ContentView(
            gui: appState.gui,
            encoder: { appState.encoder },
            editorGeometry: { EditorGeometry(editorNSView: appState.editorNSView) },
            chrome: WindowChrome(appState: appState),
            onAgentChatVisibleChange: { visible in
                appState.editorNSView?.setAgentChatVisible(visible)
            },
            makeEditorSurface: {
                if let nsView = appState.editorNSView {
                    EditorView(editorNSView: nsView)
                } else {
                    previewFailureView(message: "Production editor surface is unavailable.")
                }
            }
        )
        .environment(\.agentPromptSurface, appState.editorNSView.map { AgentPromptSurface(editor: $0) })
    }
    /// Standalone chrome captures still mount and draw the production canonical prompt.
    static func productionAgentChatView(state: AgentChatState, width: CGFloat, height: CGFloat) -> AnyView {
        let appState = AppState()
        let encoder = PreviewFixtures.encoder()
        appState.encoder = encoder
        let chat = appState.gui.agentChatState
        chat.update(
            visible: true, status: state.status, model: state.model, thinkingLevel: state.thinkingLevel,
            prompt: state.prompt, promptLineCount: state.promptLineCount,
            promptCursorLine: state.promptCursorLine, promptCursorCol: state.promptCursorCol,
            promptMode: state.promptMode, promptVisibleRows: state.promptVisibleRows,
            promptCompletion: state.promptCompletion
        )
        guard let editor = previewEditorNSView(appState: appState, encoder: encoder) else {
            return AnyView(previewFailureView(message: "Canonical agent prompt renderer is unavailable."))
        }
        chat.publishTranscript(state.transcriptSnapshot)
        appState.editorNSView = editor
        captureAppState = appState
        return AnyView(
            ZStack {
                EditorView(editorNSView: editor)
                AgentChatView(state: chat, isInsertMode: chat.isPromptInsertMode, sendAction: { _ in })
            }
            .frame(width: width, height: height)
            // Match the production window surface behind transparent Metal pixels.
            .background(appState.gui.themeColors.editorBg)
            .environment(\.agentPromptSurface, AgentPromptSurface(editor: editor))
            .environment(\.themeColors, PreviewFixtures.theme())
        )
    }

    /// Returns a preview for the named view, or an error label for unknown names.
    @ViewBuilder
    static func view(named name: String) -> some View {
        switch name {
        case "EditorChromeView":
            editorChromePreview()
        case "AgentChromeView":
            agentChromePreview()
        case "AgentWorkspaceChromeView":
            agentWorkspaceChromePreview()
        case "WorkspaceChromeView":
            workspaceChromePreview(empty: false)
        case "WorkspaceEmptyChromeView":
            workspaceChromePreview(empty: true)
        case "WorkspaceLongNameChromeView":
            workspaceChromePreview(empty: false, longName: true)
        case "GitStatusView":
            gitStatusPreview()
        case "GitStatusClean":
            gitStatusCleanPreview()
        case "GitStatusConflict":
            gitStatusConflictPreview()
        case "GitStatusDense":
            gitStatusDensePreview()
        case "FileTreeView":
            fileTreePreview()
        case "FileTreeEmpty":
            fileTreeEmptyPreview()
        case "FileTreeError":
            fileTreeErrorPreview()
        case "FileTreeDeep":
            fileTreeDeepPreview()
        case "CompletionOverlay":
            completionPreview()
        case "StatusBarView":
            statusBarPreview()
        case "TabBarView":
            tabBarPreview()
        case "EmptyStateView":
            emptyStatePreview()
        case "EmptyStateFirstRun":
            emptyStateFirstRunPreview()
        case "NotificationCenterView":
            notificationPreview()
        case "NotificationStack":
            notificationStackPreview()
        case "OutputDrawer":
            outputDrawerPreview(title: "Messages")
        case "OutputDrawerEmpty":
            outputDrawerPreview(title: "Messages", empty: true)
        case "OutputDrawerNarrow":
            outputDrawerPreview(title: "Messages", narrow: true)
        case "SettingsView":
            settingsPreview()
        case "ObservatoryView":
            observatoryPreview()
        case "AgentChatView":
            agentChatPreview()
        case "AgentChatStreaming":
            agentChatStreamingPreview()
        case "AgentChatApproval":
            agentChatApprovalPreview()
        case "AgentChatError":
            agentChatErrorPreview()
        case "AgentChatCompletion":
            agentChatCompletionPreview()
        case "AgentChatSummary":
            agentChatSummaryPreview()
        case "PickerOverlay":
            pickerPreview()
        case "PickerModelRows":
            pickerModelRowsPreview()
        case "PickerMixedScroll":
            pickerMixedScrollPreview()
        case "MinibufferView":
            minibufferPreview()
        case "WhichKeyOverlay":
            whichKeyPreview()
        case "SearchToolbar":
            searchToolbarPreview()
        case "HoverPopupOverlay":
            hoverPopupPreview()
        case "SignatureHelpOverlay":
            signatureHelpPreview()
        case "DiagnosticsEditorView":
            diagnosticsEditorPreview()
        case "TabBarOverflow":
            tabBarOverflowPreview()
        case "InsertModeEditorView":
            insertModeEditorPreview()
        case "HoverEditorView":
            hoverEditorPreview()
        case "SignatureHelpEditorView":
            signatureHelpEditorPreview()
        case "OutputDrawerWarnings":
            outputDrawerPreview(title: "Warnings")
        case "NotificationOverflow":
            notificationOverflowPreview()
        case "FileTreeRename":
            fileTreeRenamePreview()
        case "WhichKeyPaged":
            whichKeyPagedPreview()
        case "LatencyHUDOverlay":
            latencyHUDPreview()
        case "LatencyHUDEmpty":
            latencyHUDEmptyPreview()
        // BEGIN chrome migration preview cases
        case "WorkspaceIconPicker":
            migrationWorkspaceIconPickerPreview()
        case "WorkspaceHeaderView":
            migrationWorkspaceHeaderPreview()
        case "WorkspaceIndicatorView":
            migrationWorkspaceIndicatorPreview()
        case "ExtensionOverlayView":
            migrationExtensionOverlayPreview()
        case "ExtensionPanelView":
            migrationExtensionPanelPreview()
        case "FloatPopupOverlay":
            migrationFloatPopupPreview()
        case "ProtocolErrorOverlay":
            migrationProtocolErrorPreview()
        case "ResyncOverlay":
            migrationResyncPreview()
        case "EditTimelineFiles":
            migrationTimelineFilesPreview()
        case "EditTimelineTrack":
            migrationTimelineTrackPreview()
        case "EditorSettingsView":
            migrationEditorSettingsPreview()
        case "KeybindingsSettingsView":
            migrationKeybindingsSettingsPreview()
        // END chrome migration preview cases
        default:
            Text("Unknown view: \(name)")
                .font(.title)
                .foregroundStyle(.red)
                .padding(24)
        }
    }

    // MARK: - EditorChromeView

    private static func editorChromePreview() -> some View {
        previewChromeView(agentVisible: false, failureMessage: "EditorChromeView could not initialize the production editor renderer.")
    }

    private static func agentChromePreview() -> some View {
        previewChromeView(agentVisible: true, failureMessage: "AgentChromeView could not initialize the production editor renderer.")
    }

    // MARK: - AgentWorkspaceChromeView

    /// The Agent workspace without a sidebar, as a narrow window shows it.
    @ViewBuilder
    private static func agentWorkspaceChromePreview() -> some View {
        let size = PreviewSnapshotPolicy.size(named: "AgentWorkspaceChromeView")
        if let appState = productionPreviewAppState(agentVisible: true) {
            let _ = PreviewFixtures.populateAgentWorkspace(appState.gui)
            productionContentView(appState)
                .frame(width: size.width, height: size.height)
        } else {
            previewFailureView(message: "AgentWorkspaceChromeView could not initialize the production editor renderer.")
                .frame(width: size.width, height: size.height)
        }
    }

    // MARK: - InsertModeEditorView

    @ViewBuilder
    private static func insertModeEditorPreview() -> some View {
        let size = PreviewSnapshotPolicy.size(named: "InsertModeEditorView")
        if let appState = productionPreviewAppState(agentVisible: false, mode: .insert) {
            productionContentView(appState)
                .frame(width: size.width, height: size.height)
        } else {
            previewFailureView(message: "InsertModeEditorView could not initialize the production editor renderer.")
                .frame(width: size.width, height: size.height)
        }
    }

    // MARK: - HoverEditorView

    @ViewBuilder
    private static func hoverEditorPreview() -> some View {
        let size = PreviewSnapshotPolicy.size(named: "HoverEditorView")
        if let appState = hoverEditorAppState() {
            productionContentView(appState)
                .frame(width: size.width, height: size.height)
        } else {
            previewFailureView(message: "HoverEditorView could not initialize the production editor renderer.")
                .frame(width: size.width, height: size.height)
        }
    }

    private static func hoverEditorAppState() -> AppState? {
        guard let appState = productionPreviewAppState(agentVisible: false) else { return nil }
        appState.gui.completionState.hide()
        appState.gui.hoverPopupState.update(
            visible: true, anchorRow: 4, anchorCol: 10,
            focused: false, scrollOffset: 0,
            rawLines: previewHoverLines()
        )
        return appState
    }

    // MARK: - SignatureHelpEditorView

    @ViewBuilder
    private static func signatureHelpEditorPreview() -> some View {
        let size = PreviewSnapshotPolicy.size(named: "SignatureHelpEditorView")
        if let appState = signatureHelpEditorAppState() {
            productionContentView(appState)
                .frame(width: size.width, height: size.height)
        } else {
            previewFailureView(message: "SignatureHelpEditorView could not initialize the production editor renderer.")
                .frame(width: size.width, height: size.height)
        }
    }

    private static func signatureHelpEditorAppState() -> AppState? {
        guard let appState = productionPreviewAppState(agentVisible: false) else { return nil }
        appState.gui.completionState.hide()
        appState.gui.signatureHelpState.update(
            visible: true, anchorRow: 5, anchorCol: 10,
            activeSignature: 0, activeParameter: 1,
            rawSignatures: previewSignatures()
        )
        return appState
    }

    @ViewBuilder
    private static func previewChromeView(agentVisible: Bool, failureMessage: String) -> some View {
        let viewName = agentVisible ? "AgentChromeView" : "EditorChromeView"
        let size = PreviewSnapshotPolicy.size(named: viewName)

        if let appState = productionPreviewAppState(agentVisible: agentVisible) {
            productionContentView(appState)
                .frame(width: size.width, height: size.height)
        } else {
            previewFailureView(message: failureMessage)
                .frame(width: size.width, height: size.height)
        }
    }
    @ViewBuilder
    private static func workspaceChromePreview(empty: Bool, longName: Bool = false) -> some View {
        if let appState = productionPreviewAppState(agentVisible: false, showsFileTitle: !empty) {
            let tabs: [Wire.WorkspaceTabEntry] = empty ? [] : [
                Wire.WorkspaceTabEntry(id: 41, workspaceId: 7, kind: 0, flags: 1, pathHash: 41, tintColorRGB: 0, icon: "", label: "editor.ex", path: "/tmp/editor.ex"),
                Wire.WorkspaceTabEntry(id: 42, workspaceId: 7, kind: 0, flags: 0, pathHash: 42, tintColorRGB: 0, icon: "", label: "buffer.ex", path: "/tmp/buffer.ex")
            ]
            let snapshot = WorkspacePresentationSnapshot(
                version: 1, activeWorkspaceId: 7, mode: .editor, flags: [],
                workspaces: [
                    Wire.WorkspaceEntry(id: 7, kind: 0, status: 0, flags: 2,
                        colorR: 0x51, colorG: 0xAF, colorB: 0xEF,
                        tabCount: UInt16(tabs.count), draftCount: 0, conflictCount: 0,
                        runningBackgroundCount: 0,
                        label: longName ? "workspace-with-a-very-long-name-that-must-not-hide-open-tabs" : "minga",
                        icon: "folder")
                ],
                visibleTabs: tabs
            )
            let _ = appState.gui.workspaceState.install(snapshot)
            let _ = appState.gui.tabBarState.install(snapshot)
            let _ = appState.gui.replaceTheme(slots: [])
            productionContentView(appState)
                .frame(width: longName ? 800 : 1280, height: longName ? 600 : 800)
        } else {
            previewFailureView(message: "Workspace shell could not initialize the production editor renderer.")
        }
    }


    private static func previewFailureView(message: String) -> Color {
        fputs("error: \(message)\n", stderr)
        exit(1)
    }

    /// Alias for the preview mode enum moved to PreviewFixtures.
    typealias PreviewMode = PreviewFixtures.PreviewMode

    private static func productionPreviewAppState(agentVisible: Bool, mode: PreviewMode = .normal,
                                                  showsFileTitle: Bool = true) -> AppState? {
        let appState = AppState()
        if agentVisible {
            appState.windowTitle = "Agent — Minga"
        } else if !showsFileTitle {
            appState.windowTitle = "Home — Minga"
        } else {
            appState.windowTitle = "Minga"
        }
        appState.windowBgIsDark = true
        appState.trafficLightMidY = 14

        let encoder = PreviewFixtures.encoder()
        appState.encoder = encoder
        appState.gui.settingsState.sendAction = FrontendActionComposition.settingsStateHandler(encoder: encoder)

        PreviewFixtures.populateFileTree(appState.gui.fileTreeState)
        PreviewFixtures.populateGitStatus(appState.gui.gitStatusState)
        appState.gui.gitStatusState.hide()
        PreviewFixtures.populateTabBar(appState.gui.tabBarState)
        appState.gui.statusBarState.update(from: PreviewFixtures.statusBarUpdate(agentVisible: agentVisible, mode: mode, motionFrozen: agentVisible))

        if agentVisible {
            PreviewFixtures.populateAgentChat(appState.gui.agentChatState)
            // A completed, immutable transcript has no indeterminate progress
            // indicator. Freeze fixture motion here, never live agent behavior.
            appState.gui.agentChatState.status = .idle
            appState.gui.sidebarHostState.update(
                activeId: "file_tree",
                sidebars: [
                    Wire.SidebarMetadata(
                        id: "file_tree", displayName: "File Tree", semanticKind: "file_tree",
                        icon: "folder", order: 10, visible: true, focused: false,
                        preferredWidth: 30, badgeCount: nil)
                ])
        } else if mode == .insert {
            // Completion fires while typing, so show it in the insert-mode
            // preview. The normal-mode editor stays clean so its snapshot
            // shows the editor surface (cursorline, indent guides, diagnostics)
            // rather than a popup covering the code.
            PreviewFixtures.populateCompletion(appState.gui.completionState)
        }

        guard let editorNSView = previewEditorNSView(appState: appState, encoder: encoder, showsFileTitle: showsFileTitle) else { return nil }
        appState.editorNSView = editorNSView
        captureAppState = appState
        return appState
    }

    static func previewEditorNSView(appState: AppState, encoder: OutboundActionEncoding,
                                   showsFileTitle: Bool = true) -> EditorNSView? {
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let fontManager = FontManager(name: "Menlo", size: 13, scale: scale)
        guard let renderer = CoreTextMetalRenderer() else { return nil }
        renderer.setupRenderers(fontManager: fontManager)

        let dispatcher = CommandDispatcher(
            cols: 112, rows: 36, guiState: appState.gui,
            applicationEffectSink: { _ in }
        )
        dispatcher.fontManager = fontManager
        populateEditorFrame(dispatcher: dispatcher, guiState: appState.gui, showsFileTitle: showsFileTitle)

        guard dispatcher.committedEditorSnapshot != nil else {
            fputs("error: production preview editor keyframe was rejected\n", stderr)
            return nil
        }
        let nsView = EditorNSView(
            encoder: encoder, dispatcher: dispatcher, coreTextRenderer: renderer,
            fontManager: fontManager, reduceMotionEnabled: true)
        nsView.setCursorBlinkEnabled(false)
        nsView.editorInput = appState.gui.editorInput
        nsView.statusBarState = appState.gui.statusBarState
        nsView.renderFrame()
        return nsView
    }

    private static func populateEditorFrame(dispatcher: CommandDispatcher, guiState: GUIState, showsFileTitle: Bool) {
        if guiState.agentChatState.visible {
            populatePromptFrame(dispatcher: dispatcher, state: guiState.agentChatState)
            return
        }
        let gutter = Wire.WindowGutter(
            windowId: 1,
            contentRow: 1,
            contentCol: 0,
            contentHeight: 22,
            isActive: true,
            contentWidth: 108,
            cursorLine: 43,
            lineNumberStyle: .absolute,
            lineNumberWidth: 3,
            signColWidth: 1,
            entries: previewGutterEntries()
        )
        // Indent guides for the visible window, matching previewEditorRows()
        // (2-space Elixir indent). The cursor's enclosing level (col 2) is the
        // active guide. Exercises the same render path the BEAM drives via the
        // gui_indent_guides (0x91) opcode so the committed snapshot reflects the
        // real editor surface rather than underselling it.
        let indentGuides = IndentGuideData(
            windowId: 1,
            tabWidth: 2,
            activeGuideCol: 2,
            guideCols: [0, 2],
            lineIndentLevels: [0, 1, 1, 1, 2, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        )
        guard let content = try? GUIWindowContent(
            windowId: 1,
            fullRefresh: true,
            cursorVisible: true,
            cursorRow: 5,
            cursorCol: 12,
            cursorShape: .beam,
            rows: previewEditorRows(),
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [GUIDiagnosticUnderline(startRow: 4, startCol: 20, endRow: 4, endCol: 31, severity: .warning)],
            documentHighlights: [GUIDocumentHighlight(startRow: 5, startCol: 4, endRow: 5, endCol: 10, kind: .read)],
            lineAnnotations: [],
            paneGeometry: previewPaneGeometry(for: gutter, totalLineCount: 1250),
            // Current-line band on the cursor row. The renderer reads the
            // per-window cursorline (CoreTextMetalRenderer drawWindowedContent),
            // not frameState, so it must be set here to render.
            cursorline: GUICursorline(row: 5, bg: 0x2C323C),
            fileIdentity: showsFileTitle ? GUIFileIdentity(basename: "editor.ex", directory: "lib/minga", isFocused: true) : nil
        ) else { return }
        commitPreviewEditorFrame(
            dispatcher: dispatcher,
            defaultBg: 0x282C34,
            gutterSeparatorColor: 0x3E4452,
            cursorlineRow: 5,
            cursorlineBg: 0x2C323C,
            totalLineCount: 1250,
            scrollIndicatorColor: 0x5C6370,
            cursorShape: .beam,
            content: content,
            gutter: gutter,
            indentGuides: indentGuides
        )
    }
    /// Seeds the same reserved, source-backed semantic window used by the live composer.
    private static func populatePromptFrame(dispatcher: CommandDispatcher, state: AgentChatState) {
        let gutter = Wire.WindowGutter(
            windowId: 65534, contentRow: 0, contentCol: 0, contentHeight: 1,
            isActive: true, contentWidth: 80, cursorLine: 0,
            lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0, entries: []
        )
        let row = GUIVisualRow(
            kind: .normal, rowId: 1, bufLine: 0, contentHash: 1, text: state.prompt,
            spans: [span(0, UInt16(clamping: state.prompt.utf16.count), 0xBBC2CF)]
        )
        guard let content = try? GUIWindowContent(
            windowId: 65534, fullRefresh: true, contentEpoch: 1,
            cursorVisible: !state.status.hasActiveTurn, cursorRow: 0,
            cursorCol: UInt16(clamping: state.prompt.utf16.count),
            cursorShape: state.promptMode.usesBlockCursor ? .block : .beam,
            rows: [row], selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: previewPaneGeometry(for: gutter, totalLineCount: 1),
            accessibilityLabel: "Agent prompt", accessibilityGeneration: 1,
            accessibilityCursor: GUIAccessibilityCursor(row: 0, utf16: UInt32(state.prompt.utf16.count))
        ) else {
            preconditionFailure("Invalid canonical prompt preview fixture")
        }
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: previewThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: content))
        dispatcher.dispatch(.guiGutter(data: gutter))
        dispatcher.dispatch(.guiTextPresentation(windowID: 65534, presentationID: 1))
        dispatcher.dispatch(.guiAgentChat(
            visible: true, status: state.status, model: state.model, thinkingLevel: state.thinkingLevel,
            prompt: state.prompt, promptLineCount: 1, promptCursorLine: 0,
            promptCursorCol: state.promptCursorCol, promptMode: state.promptMode, promptVisibleRows: 1,
            promptCompletion: state.promptCompletion, pendingToolName: nil, pendingToolSummary: ""
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
    }

    /// Derives a committed pane geometry from a preview gutter so the snapshot
    /// freeze accepts the surface. The editor authority (window content, gutter,
    /// cursor shape, indent guides) now lives only on `CommittedEditorSnapshot`
    /// (#2999 AC6), so previews must drive a real keyframe rather than mutating
    /// removed `FrameState` fields.
    private static func previewPaneGeometry(for gutter: Wire.WindowGutter, totalLineCount: UInt32) -> GUIPaneGeometry {
        let gutterWidth = UInt16(gutter.lineNumberWidth) + UInt16(gutter.signColWidth)
        let totalRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol, width: gutter.contentWidth, height: gutter.contentHeight)
        let textRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol + gutterWidth, width: gutter.contentWidth - gutterWidth, height: gutter.contentHeight)
        let gutterRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol, width: gutterWidth, height: gutter.contentHeight)
        let totalLines = max(totalLineCount, UInt32(gutter.contentHeight))
        return GUIPaneGeometry(
            windowId: gutter.windowId,
            totalRect: totalRect,
            contentRect: totalRect,
            textRect: textRect,
            gutterRect: gutterRect,
            clipRect: totalRect,
            viewport: GUIViewportSummary(top: 0, left: 0, rows: gutter.contentHeight, cols: textRect.width, totalLines: totalLines, visualRowOffset: 0, totalVisualRows: totalLines),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: UInt16(gutter.lineNumberWidth), signColWidth: UInt16(gutter.signColWidth)),
            hitRegions: gutterWidth == 0 ? [] : [GUIHitRegion(kind: .gutter, rect: gutterRect, windowId: gutter.windowId)]
        )
    }

    /// A keyframe applies these slots to live chrome too; neutral filler colors
    /// erase all contrast in the agent workspace.
    private static func previewThemeSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
        PreviewFixtures.themeSlots
    }

    /// Publishes a preview editor keyframe through the real begin/commit path so
    /// `dispatcher.committedEditorSnapshot` is populated for `draw`. Chrome-only
    /// `FrameState` fields (background, cursorline band, totals, scroll indicator)
    /// are seeded directly because they still live on `FrameState`; editor
    /// authority is carried by the dispatched commands (#2999 AC6).
    private static func commitPreviewEditorFrame(
        dispatcher: CommandDispatcher,
        defaultBg: UInt32,
        gutterSeparatorColor: UInt32,
        cursorlineRow: UInt16,
        cursorlineBg: UInt32,
        totalLineCount: UInt32,
        scrollIndicatorColor: UInt32,
        cursorShape: CursorShape,
        content: GUIWindowContent,
        gutter: Wire.WindowGutter,
        indentGuides: IndentGuideData?
    ) {
        dispatcher.frameState.defaultBg = defaultBg
        dispatcher.frameState.gutterSeparatorColor = gutterSeparatorColor
        dispatcher.frameState.cursorlineRow = cursorlineRow
        dispatcher.frameState.cursorlineBg = cursorlineBg
        dispatcher.frameState.totalLineCount = totalLineCount
        dispatcher.frameState.scrollIndicatorColor = scrollIndicatorColor

        PreviewFixtures.applyPreviewTheme(to: dispatcher.guiState.themeColors)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: previewThemeSlots()))
        dispatcher.dispatch(.setCursorShape(cursorShape))
        dispatcher.dispatch(.guiWindowContent(data: content))
        dispatcher.dispatch(.guiGutter(data: gutter))
        if let indentGuides {
            dispatcher.dispatch(.guiIndentGuides(data: indentGuides))
        }
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
    }

    private static func previewGutterEntries() -> [Wire.GutterEntry] {
        (38...59).map { line in
            let sign: Wire.GutterSignType = line == 42 || line == 47 ? .gitModified : .none
            return Wire.GutterEntry(bufLine: UInt32(line), displayType: .normal, signType: sign)
        }
    }

    private static func previewEditorRows() -> [GUIVisualRow] {
        let rows: [(String, [GUIHighlightSpan])] = [
            ("defmodule Minga.Editor do", [span(0, 9, 0xC678DD, attrs: 1), span(10, 22, 0xBBC2CF), span(23, 25, 0x51AFEF, attrs: 1)]),
            ("  alias Minga.Buffer", [span(2, 7, 0xC678DD), span(8, 20, 0xBBC2CF)]),
            ("", []),
            ("  def open(path) do", [span(2, 5, 0xC678DD, attrs: 1), span(6, 10, 0x98BE65), span(17, 19, 0x51AFEF)]),
            ("    {:ok, buffer} = Buffer.open(path)", [span(5, 8, 0xECBE7B), span(10, 16, 0xBBC2CF), span(20, 26, 0x51AFEF), span(27, 31, 0x98BE65)]),
            ("    render(buffer)", [span(4, 10, 0x51AFEF), span(11, 17, 0xBBC2CF)]),
            ("  end", [span(2, 5, 0xC678DD)]),
            ("end", [span(0, 3, 0xC678DD)]),
            ("", []),
            ("# PreviewHost captures this through ContentView.", [span(0, 45, 0x5C6370, attrs: 2)]),
        ]

        return rows.enumerated().map { index, row in
            let bufLine = UInt32(38 + index)
            let rowId = (UInt64(1) << 60) | (UInt64(bufLine) << 28)
            return GUIVisualRow(kind: .normal, rowId: rowId, bufLine: bufLine, contentHash: UInt32(index + 1), text: row.0, spans: row.1)
        }
    }

    private static func span(_ start: UInt16, _ end: UInt16, _ fg: UInt32, bg: UInt32 = 0, attrs: UInt8 = 0) -> GUIHighlightSpan {
        GUIHighlightSpan(startCol: start, endCol: end, fg: fg, bg: bg, attrs: attrs, fontWeight: 0, fontId: 0)
    }

    // MARK: - Moved sections removed (now in extension files)
    // See: PreviewRegistry+GitStatus.swift, PreviewRegistry+FileTree.swift,
    //      PreviewRegistry+AgentChat.swift, PreviewRegistry+Overlays.swift,
    //      PreviewRegistry+Chrome.swift


    // MARK: - DiagnosticsEditorView


    private static func diagnosticsEditorPreview() -> some View {
        previewDiagnosticsChromeView(failureMessage: "DiagnosticsEditorView could not initialize the production editor renderer.")
    }

    @ViewBuilder
    private static func previewDiagnosticsChromeView(failureMessage: String) -> some View {
        let size = PreviewSnapshotPolicy.size(named: "DiagnosticsEditorView")

        if let appState = diagnosticsPreviewAppState() {
            productionContentView(appState)
                .frame(width: size.width, height: size.height)
        } else {
            previewFailureView(message: failureMessage)
                .frame(width: size.width, height: size.height)
        }
    }

    private static func diagnosticsPreviewAppState() -> AppState? {
        let appState = AppState()
        appState.windowTitle = "Minga"
        appState.windowBgIsDark = true
        appState.trafficLightMidY = 14

        let encoder = PreviewFixtures.encoder()
        appState.encoder = encoder
        appState.gui.settingsState.sendAction = FrontendActionComposition.settingsStateHandler(encoder: encoder)

        PreviewFixtures.populateFileTree(appState.gui.fileTreeState)
        PreviewFixtures.populateGitStatus(appState.gui.gitStatusState)
        appState.gui.gitStatusState.hide()
        PreviewFixtures.populateTabBar(appState.gui.tabBarState)
        appState.gui.statusBarState.update(from: PreviewFixtures.statusBarUpdate(agentVisible: false))

        guard let editorNSView = previewDiagnosticsEditorNSView(appState: appState, encoder: encoder) else { return nil }
        appState.editorNSView = editorNSView
        return appState
    }

    private static func previewDiagnosticsEditorNSView(appState: AppState, encoder: OutboundActionEncoding) -> EditorNSView? {
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let fontManager = FontManager(name: "Menlo", size: 13, scale: scale)
        guard let renderer = CoreTextMetalRenderer() else { return nil }
        renderer.setupRenderers(fontManager: fontManager)

        let dispatcher = CommandDispatcher(
            cols: 112, rows: 36, guiState: appState.gui,
            applicationEffectSink: { _ in }
        )
        dispatcher.fontManager = fontManager
        populateDiagnosticsEditorFrame(dispatcher: dispatcher, guiState: appState.gui)

        let nsView = EditorNSView(encoder: encoder, dispatcher: dispatcher, coreTextRenderer: renderer, fontManager: fontManager)
        nsView.editorInput = appState.gui.editorInput
        nsView.statusBarState = appState.gui.statusBarState
        nsView.renderFrame()
        return nsView
    }

    private static func populateDiagnosticsEditorFrame(dispatcher: CommandDispatcher, guiState: GUIState) {
        let gutter = Wire.WindowGutter(
            windowId: 1,
            contentRow: 1,
            contentCol: 0,
            contentHeight: 22,
            isActive: true,
            contentWidth: 108,
            cursorLine: 42,
            lineNumberStyle: .absolute,
            lineNumberWidth: 3,
            signColWidth: 1,
            entries: previewDiagnosticsGutterEntries()
        )
        guard let content = try? GUIWindowContent(
            windowId: 1,
            fullRefresh: true,
            cursorVisible: true,
            cursorRow: 5,
            cursorCol: 12,
            cursorShape: .beam,
            rows: previewEditorRows(),
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [
                GUIDiagnosticUnderline(startRow: 4, startCol: 20, endRow: 4, endCol: 31, severity: .error),
                GUIDiagnosticUnderline(startRow: 5, startCol: 4, endRow: 5, endCol: 10, severity: .warning),
                GUIDiagnosticUnderline(startRow: 1, startCol: 8, endRow: 1, endCol: 20, severity: .info),
            ],
            documentHighlights: [],
            lineAnnotations: [],
            paneGeometry: previewPaneGeometry(for: gutter, totalLineCount: 1250)
        ) else { return }
        commitPreviewEditorFrame(
            dispatcher: dispatcher,
            defaultBg: 0x282C34,
            gutterSeparatorColor: 0x3E4452,
            cursorlineRow: 5,
            cursorlineBg: 0x2C323C,
            totalLineCount: 1250,
            scrollIndicatorColor: 0x5C6370,
            cursorShape: .beam,
            content: content,
            gutter: gutter,
            indentGuides: nil
        )
    }

    private static func previewDiagnosticsGutterEntries() -> [Wire.GutterEntry] {
        (38...59).map { line in
            let sign: Wire.GutterSignType
            switch line {
            case 42: sign = .diagError
            case 43: sign = .diagWarning
            case 39: sign = .diagInfo
            case 47: sign = .gitModified
            default: sign = .none
            }
            return Wire.GutterEntry(bufLine: UInt32(line), displayType: .normal, signType: sign)
        }
    }

    // MARK: - Hover / Signature Help data

    private static func previewHoverLines() -> [Wire.HoverLine] {
        [
            Wire.HoverLine(lineType: .codeHeader, segments: [
                Wire.HoverSegment(style: .code, fgColor: 0x5C6370, flags: 0, text: "elixir"),
            ]),
            Wire.HoverLine(lineType: .code, segments: [
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xC678DD, flags: 0, text: "@spec "),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0x98BE65, flags: 0, text: "open"),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xBBC2CF, flags: 0, text: "("),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xECBE7B, flags: 0, text: "String.t()"),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xBBC2CF, flags: 0, text: ") :: "),
                Wire.HoverSegment(style: .syntaxHighlighted, fgColor: 0xECBE7B, flags: 0, text: "{:ok, Buffer.t()}"),
            ]),
            Wire.HoverLine(lineType: .empty, segments: []),
            Wire.HoverLine(lineType: .text, segments: [
                Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "Opens a file at the given path and returns the buffer."),
            ]),
            Wire.HoverLine(lineType: .text, segments: [
                Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: "Returns "),
                Wire.HoverSegment(style: .code, fgColor: nil, flags: 0, text: "{:ok, buffer}"),
                Wire.HoverSegment(style: .plain, fgColor: nil, flags: 0, text: " on success."),
            ]),
        ]
    }

    private static func previewSignatures() -> [Wire.Signature] {
        [
            Wire.Signature(
                label: "Buffer.open(path, opts \\\\ [])",
                documentation: "Opens a file buffer at the given path with optional configuration.",
                parameters: [
                    Wire.SignatureParameter(label: "path", documentation: "Absolute or relative file path to open."),
                    Wire.SignatureParameter(label: "opts", documentation: "Keyword list of options: :encoding, :line_ending."),
                ]
            ),
        ]
    }
}
