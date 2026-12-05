import AppKit
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

/// A narrow window is a supported geometry (#3926). Every view in the Agent
/// workspace must be able to shrink below the window width; one rigid child
/// forces the whole window content wider and clips it on both sides.
@Suite("Agent workspace narrow layout")
@MainActor
struct AgentWorkspaceNarrowLayoutTests {
    private let narrowWindowWidth: CGFloat = 420

    @Test("The Agent workspace shell fits a 420 point window")
    func shellFitsNarrowWindow() {
        let gui = agentWorkspaceGUI()
        let root = ContentView(
            gui: gui,
            encoder: { nil },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            Color.clear
        }

        #expect(minimumWidth(root) <= narrowWindowWidth)
    }

    @Test("Each Agent pane element fits a 420 point window with the sidebar closed")
    func paneElementsFitNarrowWindow() {
        let pane = narrowWindowWidth
        let gui = agentWorkspaceGUI()
        let chat = gui.agentChatState

        #expect(minimumWidth(AgentChatHeaderView(state: chat, sendAction: nil)) <= narrowWindowWidth)
        chat.model = "Claude (subscription):claude-haiku-4-5"
        #expect(minimumWidth(AgentChatHeaderView(state: chat, sendAction: nil)) <= pane)
        #expect(minimumWidth(AgentPromptView(state: chat, isInsertMode: true, sendAction: nil)) <= pane)
        #expect(minimumWidth(AgentChatView(state: chat, isInsertMode: true, sendAction: nil)) <= pane)
        #expect(minimumWidth(EditTimelineView(state: gui.editTimelineState, sendAction: nil)) <= pane)
    }

    @Test("Header paint reaches the native edge but leaves one device pixel for the split",
          arguments: [(CGFloat(1), CGFloat(7.25)), (2, 7.75)])
    func conversationHeaderAtViewportEdge(scale: CGFloat, leftFill: CGFloat) {
        var geometry = EditorGeometry.preview
        geometry.cellWidth = 8.25
        geometry.verticalSeparators = [.init(col: 22, startRow: 0, endRow: 25)]
        let conversation = GUICellRect(row: 0, col: 23, width: 28, height: 26)

        let outsets = geometry.conversationHeaderOutsets(for: conversation, viewportWidth: 427, displayScale: scale)

        #expect(outsets.left == leftFill)
        #expect(outsets.right == 6.25)
    }

    @Test("Header paint stops before a neighbor's divider at the conversation's row")
    func conversationHeaderBesideNeighbor() {
        var geometry = EditorGeometry.preview
        let conversation = GUICellRect(row: 15, col: 0, width: 28, height: 20)
        geometry.verticalSeparators = [
            .init(col: 28, startRow: 0, endRow: 13),
            .init(col: 28, startRow: 15, endRow: 34)
        ]

        let interior = geometry.conversationHeaderOutsets(for: conversation, viewportWidth: 420, displayScale: 2)
        #expect(interior.left == 0 && interior.right == 0)

        geometry.verticalSeparators?.removeLast()
        let outer = geometry.conversationHeaderOutsets(for: conversation, viewportWidth: 229, displayScale: 2)
        #expect(outer.left == 0 && outer.right == 5)
    }

    @Test("The editor regains the search toolbar's height when search closes")
    func editorReclaimsSearchToolbarHeight() {
        let gui = agentWorkspaceGUI()
        let windowWidth: CGFloat = 900
        let chatHeight = editorColumnSize(gui, windowWidth: windowWidth).height

        gui.agentChatState.hide()
        let restingHeight = editorColumnSize(gui, windowWidth: windowWidth).height
        gui.searchState.update(active: true, matchCount: 1, currentIndex: 1, flags: 0,
                               query: "editor", sessionID: 1, acknowledgedEditSeq: 0)
        let searchHeight = editorColumnSize(gui, windowWidth: windowWidth).height
        gui.searchState.update(active: false, matchCount: 0, currentIndex: 0, flags: 0,
                               query: "", sessionID: 1, acknowledgedEditSeq: 0)
        let restoredHeight = editorColumnSize(gui, windowWidth: windowWidth).height

        #expect(searchHeight > 0)
        #expect(searchHeight < restingHeight)
        #expect(restoredHeight == restingHeight)
        #expect(chatHeight == restingHeight)
    }

    @Test("With the sidebar open, the shell and its toolbar fit a 420 point window")
    func shellWithSidebarFitsNarrowWindow() {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)

        let shell = minimumWidth(contentView(gui))
        #expect(shell <= narrowWindowWidth, "shell minimum width \(shell)")
    }

    @Test("Every sidebar header and body fits the narrowest presented sidebar",
          arguments: ["file_tree", "git_status", "observatory", "unknown_kind"])
    func sidebarFitsNarrowestWidth(kind: String) {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)
        PreviewFixtures.populateGitStatus(gui.gitStatusState)
        let item = SidebarItem(Wire.SidebarMetadata(
            id: kind, displayName: "Sidebar", semanticKind: kind, icon: "folder",
            order: 10, visible: true, focused: true, preferredWidth: 30, badgeCount: nil
        ))
        let header = minimumWidth(NativeSidebarHeader(
            input: gui.shellInput, item: item, sendAction: nil,
            projectName: "minga", gitBranch: "main", leadingPadding: SidebarSizing.headerLeadingInset
        ))
        let body = minimumWidth(NativeSidebarBody(input: gui.shellInput, item: item, sendAction: nil, frameProbe: nil))

        #expect(header <= SidebarSizing.narrowMinWidth, "header minimum width \(header)")
        #expect(body <= SidebarSizing.narrowMinWidth, "body minimum width \(body)")
    }

    @Test("The narrow file tree header keeps New File in its overflow menu")
    func narrowFileTreeHeaderKeepsNewFile() throws {
        let recorder = LocalActionRecorder<FileTreeHeaderView.Action>()
        let fileTree = FileTreeState()
        PreviewFixtures.populateFileTree(fileTree)
        let header = FileTreeHeaderView(
            fileTreeState: fileTree, sendAction: recorder.handler, branchName: "main",
            leadingPadding: SidebarSizing.headerLeadingInset
        )
            .environment(\.themeColors, ThemeColors())
        let menus = try header.inspect().findAll(ViewType.Menu.self) { menu in
            (try? menu.accessibilityLabel().string()) == "More file tree actions"
        }
        let newFile = try #require(menus.lazy.compactMap { menu in
            try? menu.find(ViewType.Button.self) { button in
                (try? button.labelView().text().string()) == "New File…"
            }
        }.first)

        try newFile.tap()

        #expect(recorder.actions == [.newFile(generation: fileTree.generation, parentID: "")])
    }

    @Test("Long project and branch names truncate so the default-width header keeps its full row")
    func longHeaderNamesTruncateAtDefaultWidth() {
        let fileTree = FileTreeState()
        fileTree.projectRoot = "/tmp/an-exceptionally-long-project-directory-name-for-minga"
        let header = FileTreeHeaderView(
            fileTreeState: fileTree, sendAction: nil, branchName: "feature/an-exceptionally-long-branch-name",
            leadingPadding: SidebarSizing.headerLeadingInset
        )

        // `ViewThatFits` keeps the first row whose ideal width fits, and the full row reports its truncated minimum as its ideal.
        let fullRow = width(header.fixedSize(horizontal: true, vertical: false), offered: 1)

        #expect(fullRow <= SidebarSizing.defaultWidth, "full header row width \(fullRow)")
    }

    @Test("A registered but hidden sidebar leaves the whole width to the editor")
    func hiddenSidebarLeavesEditorAtLeftEdge() throws {
        let gui = agentWorkspaceGUI()
        gui.sidebarHostState.update(activeId: "file_tree", sidebars: [
            Wire.SidebarMetadata(
                id: "file_tree", displayName: "File Tree", semanticKind: "file_tree", icon: "folder",
                order: 10, visible: false, focused: false, preferredWidth: 30, badgeCount: nil
            )
        ])

        let editor = try editorColumnFrame(gui, windowWidth: narrowWindowWidth)

        #expect(editor.minX == 0)
        #expect(editor.width == narrowWindowWidth)
    }

    @Test("With the sidebar open in a 420 point window, the Agent pane keeps a readable width")
    func agentPaneStaysReadableWithSidebar() throws {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)

        let editor = try editorColumnFrame(gui, windowWidth: narrowWindowWidth)

        #expect(editor.width >= SidebarSizing.contentMinWidth, "Agent pane width \(editor.width)")
        // The BEAM said the sidebar is open, so its body still takes space.
        #expect(editor.minX >= SidebarSizing.narrowMinWidth)
        #expect(editor.maxX == narrowWindowWidth)
    }

    @Test("With the sidebar open in a wide window, the sidebar keeps the user's width",
          arguments: [900, 1200] as [CGFloat])
    func wideWindowKeepsSidebarWidth(windowWidth: CGFloat) throws {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)
        let fullSidebar = SidebarSizing.defaultWidth

        let editor = try editorColumnFrame(gui, windowWidth: windowWidth)

        #expect(editor.minX == fullSidebar)
        #expect(editor.width == windowWidth - fullSidebar)
    }

    @Test("The sidebar column is exactly the sidebar's width, with nothing between the tree and the content (#4682)")
    func sidebarColumnHasNoHandleGap() throws {
        let gui = agentWorkspaceGUI()
        showFileTreeSidebar(gui)
        let active = try #require(gui.sidebarHostState.activeSidebar)
        let container = SidebarContainer(input: gui.shellInput, activeSidebar: active, sendAction: nil, sidebarWidth: .constant(SidebarSizing.defaultWidth))

        #expect(width(container, offered: 2000) == SidebarSizing.defaultWidth)
        // The header's sidebar section uses the same minimum, so the two rows narrow together and stay aligned.
        #expect(minimumWidth(container) == SidebarSizing.narrowMinWidth)
    }

    @Test("The half of the resize handle over the editor takes the pointer from the AppKit editor surface (#4682)")
    func resizeHandleWinsOverEditorSurface() {
        let gui = GUIState()
        showFileTreeSidebar(gui)
        let marker = NSView()
        let root = contentView(gui, editorSurface: PlatformSurface(view: marker)).environment(\.themeColors, PreviewFixtures.theme())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: root)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let boundary = SidebarSizing.defaultWidth
        // The view AppKit sends a click at `x` to is the editor surface or a container SwiftUI wraps it in.
        let hitsEditor = { (x: CGFloat) -> Bool in
            guard let hit = host.hitTest(host.convert(NSPoint(x: x, y: 350), to: host.superview)) else { return false }
            return hit === marker || (hit !== host && marker.isDescendant(of: hit))
        }

        // Well inside the editor the AppKit surface takes the click, so the probe sees it...
        #expect(hitsEditor(boundary + 20))
        // ...but within the handle's half over the editor, SwiftUI's handle does.
        #expect(!hitsEditor(boundary + SidebarSizing.resizeHandleWidth / 2 - 1))
        #expect(!hitsEditor(boundary + 1))
    }

    @Test("The sidebar column yields width only below its ideal plus the content minimum")
    func presentedLeadingWidth() {
        let ideal: CGFloat = 280
        let minimum: CGFloat = 140
        let content = SidebarSizing.contentMinWidth
        let width = { (available: CGFloat) in
            SidebarSizing.presentedLeadingWidth(available: available, ideal: ideal, minimum: minimum, contentMinimum: content)
        }

        #expect(width(1200) == ideal)
        #expect(width(ideal + content) == ideal)
        #expect(width(ideal + content - 1) == ideal - 1)
        #expect(width(420) == 420 - content)
        #expect(width(minimum + content) == minimum)
        #expect(width(200) == minimum)
    }

    @Test("A resize drag keeps the saved sidebar width unless it narrows the sidebar on screen",
          arguments: [
              // (start on screen, saved preference, drag, expected saved width)
              (250, 360, 30, 360),   // narrowed, rightward: the layout pins the width, keep the preference
              (200, 300, 130, 330),  // narrowed, rightward past the preference: widen it
              (250, 360, -40, 210),  // narrowed, leftward: narrows below the presented width and lowers the preference
              (240, 240, 40, 280),   // not narrowed, rightward: unchanged behavior
              (240, 240, -40, 200),  // not narrowed, leftward: unchanged behavior
              (240, 240, -100, 180), // not narrowed, leftward past the drag minimum
              (150, 300, 0, 300),    // below the drag minimum, zero drag: 180 does not override the preference
              (150, 300, 20, 300),   // below the drag minimum, rightward: keeps the preference
          ] as [(CGFloat, CGFloat, CGFloat, CGFloat)])
    func draggedWidth(start: CGFloat, preference: CGFloat, translation: CGFloat, expected: CGFloat) {
        #expect(SidebarSizing.draggedWidth(start: start, preference: preference, translation: translation, for: nil) == expected)
    }

    @Test("The narrow header dispatches its menu commands and its direct Close button",
          arguments: AgentChatHeaderView.HeaderCommand.allCases)
    func compactHeaderDispatchesCommands(command: AgentChatHeaderView.HeaderCommand) throws {
        let recorder = LocalActionRecorder<AgentChatHeaderView.Action>()
        let state = AgentChatState(status: .idle, model: "claude-sonnet-4")
        let header = AgentChatHeaderView(state: state, sendAction: recorder.handler)
            .environment(\.themeColors, ThemeColors())
        let menu = try header.inspect().find(ViewType.Menu.self) { menu in
            (try? menu.accessibilityLabel().string()) == "More Agent actions"
        }
        let matchesCommand: (InspectableView<ViewType.Button>) -> Bool = { button in
            (try? button.accessibilityLabel().string()) == command.accessibilityLabel
        }
        let button: InspectableView<ViewType.Button>
        if command == .close {
            #expect((try? menu.find(ViewType.Button.self, where: matchesCommand)) == nil)
            button = try menu.parent().find(ViewType.Button.self, where: matchesCommand)
        } else {
            button = try menu.find(ViewType.Button.self, where: matchesCommand)
        }

        try button.tap()

        #expect(recorder.actions == [.executeCommand(name: command.rawValue)])
    }

    private func agentWorkspaceGUI() -> GUIState {
        let gui = GUIState()
        PreviewFixtures.populateAgentChat(gui.agentChatState)
        PreviewFixtures.populateAgentWorkspace(gui)
        return gui
    }

    private func contentView(_ gui: GUIState, editorSurface: some View = Color.clear) -> some View {
        ContentView(
            gui: gui,
            encoder: { nil },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            editorSurface
        }
    }

    private func showFileTreeSidebar(_ gui: GUIState) {
        PreviewFixtures.populateFileTree(gui.fileTreeState)
        gui.fileTreeState.visible = true
        gui.sidebarHostState.update(activeId: "file_tree", sidebars: [
            Wire.SidebarMetadata(
                id: "file_tree", displayName: "File Tree", semanticKind: "file_tree", icon: "folder",
                order: 10, visible: true, focused: true, preferredWidth: 30, badgeCount: nil
            )
        ])
    }

    private func editorColumnSize(_ gui: GUIState, windowWidth: CGFloat) -> CGSize {
        (try? editorColumnFrame(gui, windowWidth: windowWidth))?.size ?? .zero
    }

    /// Lays out the shell and returns the editor column's frame relative to the shell.
    private func editorColumnFrame(_ gui: GUIState, windowWidth: CGFloat) throws -> CGRect {
        let probe = EditorFrameProbe()
        let surface = Color.clear.onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("shell"))
        } action: { frame in
            probe.frame = frame
        }
        let root = contentView(gui, editorSurface: surface)
            .environment(\.themeColors, PreviewFixtures.theme())
            .coordinateSpace(name: "shell")
        let frame = NSRect(x: 0, y: 0, width: windowWidth, height: 700)
        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = frame
        hostingView.layoutSubtreeIfNeeded()
        return try #require(probe.frame)
    }

    private func minimumWidth<V: View>(_ view: V) -> CGFloat {
        width(view, offered: 1)
    }

    private func width<V: View>(_ view: V, offered: CGFloat) -> CGFloat {
        let themed = view.environment(\.themeColors, PreviewFixtures.theme())
        let host = NSHostingController(rootView: themed)
        let size = host.sizeThatFits(in: CGSize(width: offered, height: 4000))
        return size.width
    }
}

@MainActor
private final class EditorFrameProbe {
    var frame: CGRect?
}

private struct PlatformSurface: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
