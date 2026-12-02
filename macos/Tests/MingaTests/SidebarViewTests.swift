/// View structure tests for sidebar components (ActivityBar, FileTreeView,
/// GitStatusView, SidebarContainer, SidebarHeaderButton).
///
/// Verifies that structural refactors (header backgrounds, button extraction,
/// shared resize handle) didn't break text rendering or button counts.
/// Cosmetic details (opacity, padding, colors) are left to visual QA.

@testable import MingaUI
import Testing
import SwiftUI
import AppKit
import ViewInspector
import MingaProtocol

private func currentModifierBitsForTest() -> UInt8 {
    var mods: UInt8 = 0
    let flags = NSEvent.modifierFlags
    if flags.contains(.shift) { mods |= 0x01 }
    if flags.contains(.control) { mods |= 0x02 }
    if flags.contains(.option) { mods |= 0x04 }
    if flags.contains(.command) { mods |= 0x08 }
    return mods
}

@MainActor
private func publishGitStatus(
    _ state: GitStatusState,
    repoState: GitRepoState = .normal,
    branchName: String = "main",
    entries: [GitStatusEntry] = [],
    lastCommitMessage: String = "",
    stashCount: UInt16 = 0,
    panelID: UInt64 = 1,
    commitTargetID: UInt64 = 101
) {
    state.update(repoState: repoState, branchName: branchName, ahead: 0, behind: 0, syncing: false, entries: entries, toast: nil, entryBasePath: "/repo", lastCommitMessage: lastCommitMessage, stashCount: stashCount, panelID: panelID, commitTargetID: commitTargetID)
}

// MARK: - ActivityBar

@Suite("ActivityBar View Structure")
struct ActivityBarViewTests {

    @Test("Renders one icon per sidebar panel")
    @MainActor func rendersPanelIcons() throws {
        let guiState = GUIState()
        guiState.sidebarHostState.update(activeId: "file_tree", sidebars: sidebarMetadata())
        let sut = ActivityBar(input: guiState.shellInput, sidebarHostState: guiState.sidebarHostState, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let buttons = body.findAll(ViewType.Button.self)

        #expect(buttons.count == 3)
    }

    @Test("Tap sends semantic sidebar toggle actions")
    @MainActor func tapSendsPanelToggle() throws {
        let guiState = GUIState()
        guiState.sidebarHostState.update(activeId: "file_tree", sidebars: sidebarMetadata())
        let recorder = LocalActionRecorder<ActivityBar.Action>()
        let sut = ActivityBar(input: guiState.shellInput, sidebarHostState: guiState.sidebarHostState, sendAction: recorder.handler)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let buttons = body.findAll(ViewType.Button.self)

        for button in buttons {
            try button.tap()
        }

        #expect(recorder.actions == [
            .activate(sidebarID: "file_tree", kind: "file_tree", action: "toggle"),
            .activate(sidebarID: "git_status", kind: "git_status", action: "activate"),
            .activate(sidebarID: "observatory", kind: "observatory", action: "activate")
        ])
    }

    @Test("Git badge falls back to full total count without narrowing")
    @MainActor func gitBadgeUsesLargeTotalCount() throws {
        let guiState = GUIState()
        let entries = (0..<70_000).map { index in
            GitStatusEntry(pathHash: UInt32(index), section: .changed, status: .modified, path: "file_\(index).ex")
        }
        publishGitStatus(guiState.gitStatusState, entries: entries)
        guiState.sidebarHostState.update(activeId: "git_status", sidebars: sidebarMetadata())
        let sut = ActivityBar(input: guiState.shellInput, sidebarHostState: guiState.sidebarHostState, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("99+"))
    }

    @Test("Git badge shows changed file count and buttons keep accessibility labels")
    @MainActor func gitBadgeAndLabels() throws {
        let guiState = GUIState()
        guiState.sidebarHostState.update(activeId: "git_status", sidebars: sidebarMetadata(gitBadgeCount: 7))
        let sut = ActivityBar(input: guiState.shellInput, sidebarHostState: guiState.sidebarHostState, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let buttons = body.findAll(ViewType.Button.self)
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(buttons.count == 3)
        #expect(try buttons[1].accessibilityLabel().string() == "Git Status")
        #expect(try buttons[0].accessibilityLabel().string() == "File Tree")
        #expect(strings.contains("7"))
    }

    private func sidebarMetadata(gitBadgeCount: UInt16? = nil) -> [Wire.SidebarMetadata] {
        [
            Wire.SidebarMetadata(id: "file_tree", displayName: "File Tree", semanticKind: "file_tree", icon: "folder", order: 10, visible: true, focused: false, preferredWidth: 30, badgeCount: nil),
            Wire.SidebarMetadata(id: "git_status", displayName: "Git Status", semanticKind: "git_status", icon: "point.3.filled.connected.trianglepath.dotted", order: 20, visible: true, focused: false, preferredWidth: 30, badgeCount: gitBadgeCount),
            Wire.SidebarMetadata(id: "observatory", displayName: "BEAM Observatory", semanticKind: "observatory", icon: "network", order: 30, visible: true, focused: false, preferredWidth: 52, badgeCount: nil)
        ]
    }
}

// MARK: - SidebarContainer

@Suite("SidebarContainer View Structure")
struct SidebarContainerViewTests {
    @Test("Each supported kind composes its concrete header and body")
    @MainActor func supportedKindsComposeConcreteViews() throws {
        let guiState = GUIState()
        guiState.fileTreeState.projectRoot = "/tmp/minga"
        publishGitStatus(guiState.gitStatusState, branchName: "main")

        let fileTree = sidebarItem(id: "file_tree", displayName: "File Tree", kind: "file_tree")
        let gitStatus = sidebarItem(id: "git_status", displayName: "Git Status", kind: "git_status")
        let observatory = sidebarItem(id: "observatory", displayName: "BEAM Observatory", kind: "observatory")

        let fileTreeHeader = NativeSidebarHeader(input: guiState.shellInput, item: fileTree, sendAction: nil, projectName: "minga", gitBranch: "main", leadingPadding: 10)
        let gitStatusHeader = NativeSidebarHeader(input: guiState.shellInput, item: gitStatus, sendAction: nil, projectName: "minga", gitBranch: "main", leadingPadding: 10)
        let observatoryHeader = NativeSidebarHeader(input: guiState.shellInput, item: observatory, sendAction: nil, projectName: "minga", gitBranch: "main", leadingPadding: 10)

        #expect(try fileTreeHeader.inspect().findAll(FileTreeHeaderView.self).count == 1)
        #expect(try gitStatusHeader.inspect().findAll(GitStatusHeaderView.self).count == 1)
        let observatoryHeaderText = try observatoryHeader.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(observatoryHeaderText.contains("BEAM Observatory"))
        #expect(observatoryHeaderText.contains("0 processes"))

        let fileTreeBody = NativeSidebarBody(input: guiState.shellInput, item: fileTree, sendAction: nil, frameProbe: nil)
        let gitStatusBody = NativeSidebarBody(input: guiState.shellInput, item: gitStatus, sendAction: nil, frameProbe: nil)
        let observatoryBody = NativeSidebarBody(input: guiState.shellInput, item: observatory, sendAction: nil, frameProbe: nil)

        #expect(try fileTreeBody.inspect().findAll(FileTreeView.self).count == 1)
        #expect(try gitStatusBody.inspect().findAll(GitStatusView.self).count == 1)
        #expect(try observatoryBody.inspect().findAll(ObservatoryView.self).count == 1)
    }

    @Test("Observatory preferred width expands initial and maximum sidebar width")
    @MainActor func observatoryPreferredWidthExpandsSidebarWidth() {
        let item = SidebarItem(Wire.SidebarMetadata(id: "observatory", displayName: "BEAM Observatory", semanticKind: "observatory", icon: "network", order: 30, visible: true, focused: true, preferredWidth: 52, badgeCount: nil))

        #expect(SidebarSizing.preferredWidth(for: item) == 416)
        #expect(SidebarSizing.maxWidth(for: item) == 560)
        #expect(SidebarSizing.widthByApplyingPreferred(for: item, currentWidth: 240) == 416)
    }

    @Test("Default-width sidebars keep compact maximum width")
    @MainActor func defaultWidthSidebarsKeepCompactMaximumWidth() {
        let item = SidebarItem(Wire.SidebarMetadata(id: "file_tree", displayName: "File Tree", semanticKind: "file_tree", icon: "folder", order: 10, visible: true, focused: true, preferredWidth: 30, badgeCount: nil))

        #expect(SidebarSizing.preferredWidth(for: item) == 240)
        #expect(SidebarSizing.maxWidth(for: item) == 360)
        #expect(SidebarSizing.widthByApplyingPreferred(for: item, currentWidth: 240) == 240)
    }

    @Test("The resize handle is an 8 point drag target centred on the sidebar's trailing edge (#4682)")
    @MainActor func resizeHandleStraddlesBoundary() throws {
        let guiState = GUIState()
        let fileTree = sidebarItem(id: "file_tree", displayName: "File Tree", kind: "file_tree")
        let sut = SidebarContainer(input: guiState.shellInput, activeSidebar: fileTree, sendAction: nil, sidebarWidth: .constant(240))
            .environment(\.themeColors, ThemeColors())
        let handle = try sut.inspect().find(viewWithAccessibilityLabel: "Sidebar resize handle")

        // At least as wide as the 8 point handle it replaces, overlaid on the trailing edge and moved out by half its width.
        #expect(try handle.fixedWidth() == SidebarSizing.resizeHandleWidth)
        #expect(SidebarSizing.resizeHandleWidth >= 8)
        #expect(try handle.offset() == CGSize(width: SidebarSizing.resizeHandleWidth / 2, height: 0))
        // The drag that resizes the sidebar rides on the same view as the hit target.
        _ = try handle.gesture(DragGesture.self)
    }

    @Test("Unknown visible sidebar renders generic fallback")
    @MainActor func unknownSidebarFallback() throws {
        let guiState = GUIState()
        let item = Wire.SidebarMetadata(id: "custom", displayName: "Custom Tools", semanticKind: "custom_sidebar", icon: "sparkles", order: 40, visible: true, focused: true, preferredWidth: 30, badgeCount: nil)
        guiState.sidebarHostState.update(activeId: "custom", sidebars: [item])
        let active = try #require(guiState.sidebarHostState.activeSidebar)
        let sut = SidebarContainer(input: guiState.shellInput, activeSidebar: active, sendAction: nil, sidebarWidth: .constant(240))
            .environment(\.themeColors, ThemeColors())
        let strings = try sut.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("Unsupported sidebar"))
        #expect(strings.contains("The native frontend does not have an adapter for \"custom_sidebar\"."))
    }

    @Test("Switching to an unknown kind replaces the previous supported composition")
    @MainActor func unknownSidebarReplacesSupportedBody() throws {
        let guiState = GUIState()
        let fileTree = sidebarItem(id: "file_tree", displayName: "File Tree", kind: "file_tree")
        let custom = sidebarItem(id: "custom", displayName: "Custom Tools", kind: "custom_sidebar")

        let supported = NativeSidebarBody(input: guiState.shellInput, item: fileTree, sendAction: nil, frameProbe: nil)
        #expect(try supported.inspect().findAll(FileTreeView.self).count == 1)

        let fallback = NativeSidebarBody(input: guiState.shellInput, item: custom, sendAction: nil, frameProbe: nil)
            .environment(\.themeColors, ThemeColors())
        let fallbackBody = try fallback.inspect()
        let strings = fallbackBody.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(fallbackBody.findAll(FileTreeView.self).isEmpty)
        #expect(strings.contains("Unsupported sidebar"))
        #expect(strings.contains("The native frontend does not have an adapter for \"custom_sidebar\"."))
    }

    @MainActor private func sidebarItem(id: String, displayName: String, kind: String) -> SidebarItem {
        SidebarItem(Wire.SidebarMetadata(
            id: id,
            displayName: displayName,
            semanticKind: kind,
            icon: "",
            order: 10,
            visible: true,
            focused: true,
            preferredWidth: 30,
            badgeCount: nil
        ))
    }
}

// MARK: - SidebarHeaderButton

@Suite("SidebarHeaderButton View Structure")
struct SidebarHeaderButtonTests {

    @Test("Renders with provided SF Symbol")
    @MainActor func rendersIcon() throws {
        let sut = SidebarHeaderButton(
            systemName: "doc.badge.plus",
            barFg: .white,
            tooltip: "New File…",
            action: {}
        )
        let body = try sut.inspect()
        let images = body.findAll(ViewType.Image.self)
        #expect(!images.isEmpty)
    }

    @Test("Tap triggers the action closure")
    @MainActor func tapTriggersAction() throws {
        var tapped = false
        let sut = SidebarHeaderButton(
            systemName: "plus",
            barFg: .white,
            tooltip: "Add",
            action: { tapped = true }
        )
        let body = try sut.inspect()
        let button = try body.find(ViewType.Button.self)
        try button.tap()
        #expect(tapped)
    }

    @Test("Tooltip also backs the accessibility label")
    @MainActor func tooltipBacksAccessibilityLabel() throws {
        let sut = SidebarHeaderButton(
            systemName: "plus",
            barFg: .white,
            tooltip: "New File…",
            action: {}
        )
        let button = try sut.inspect().find(ViewType.Button.self)
        #expect(try button.accessibilityLabel().string() == "New File…")
    }
}

// MARK: - GitStatusView Empty States

@Suite("GitStatusView Empty States")
struct GitStatusViewEmptyStateTests {

    @Test("Not-a-repo state shows explanation text")
    @MainActor func notARepo() throws {
        let state = GitStatusState()
        publishGitStatus(state, repoState: .notARepo)

        let sut = GitStatusView(state: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("Not a git repository"))
    }

    @Test("Loading state shows loading indicator text")
    @MainActor func loading() throws {
        let state = GitStatusState()
        publishGitStatus(state, repoState: .loading)

        let sut = GitStatusView(state: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("Loading\u{2026}"))
    }

    @Test("Clean repo shows working-tree-clean message")
    @MainActor func cleanRepo() throws {
        let state = GitStatusState()
        publishGitStatus(state)
        // No entries = clean

        let sut = GitStatusView(state: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("Nothing to commit"))
        #expect(strings.contains("Working tree clean"))
    }
}

// MARK: - GitStatusView Branch Header

@Suite("GitStatusHeaderView Branch Header")
struct GitStatusViewBranchHeaderTests {

    @Test("Branch header shows project and branch name")
    @MainActor func showsBranchName() throws {
        let state = GitStatusState()
        publishGitStatus(state, branchName: "feat/sidebar-polish")

        let sut = GitStatusHeaderView(state: state, projectName: "minga", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("minga"))
        #expect(strings.contains("feat/sidebar-polish"))
    }

    @Test("Empty branch name falls back to 'No branch'")
    @MainActor func fallbackBranchName() throws {
        let state = GitStatusState()
        publishGitStatus(state, branchName: "")

        let sut = GitStatusHeaderView(state: state, projectName: "minga", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("No branch"))
    }

    @Test("Branch header shows stash count when present")
    @MainActor func showsStashCount() throws {
        let state = GitStatusState()
        publishGitStatus(state, stashCount: 2)

        let sut = GitStatusHeaderView(state: state, projectName: "minga", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("Stashes: 2"))
    }
}

// MARK: - FileTreeView

@Suite("FileTreeView View Structure")
struct FileTreeViewTests {

    @Test("Project header shows project and branch from projectRoot path")
    @MainActor func showsProjectName() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = "/Users/test/code/minga"

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: nil, branchName: "main", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("minga"))
        #expect(strings.contains("main"))
    }

    @Test("Empty projectRoot falls back to 'Project' name")
    @MainActor func fallbackProjectName() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = ""

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: nil, branchName: "", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("Project"))
    }

    @Test("Header action buttons reserve layout space at rest")
    @MainActor func headerActionButtonsReserveLayoutSpaceAtRest() throws {
        let state = FileTreeState()
        state.visible = true

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: nil, branchName: "", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let buttons = body.findAll(ViewType.Button.self)
        // The full, compact and narrowest header layouts (#3933) each keep New File, New Folder, Refresh and Collapse All.
        let headerLayouts = 3
        #expect(buttons.count == 4 * headerLayouts)
    }

    @Test("Header action buttons send file-tree actions")
    @MainActor func headerActionButtonsSendFileTreeActions() throws {
        let state = FileTreeState()
        state.visible = true
        state.selectedIndex = 7
        state.generation = 41
        let spy = SpyEncoder()

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: { action in _ = spy.send(FrontendActionComposition.outbound(action)) }, branchName: "main", leadingPadding: 10)
            .environment(\.themeColors, ThemeColors())
        let buttons = try sut.inspect().findAll(ViewType.Button.self)

        try buttons[0].tap()
        try buttons[1].tap()
        try buttons[2].tap()
        try buttons[3].tap()

        #expect(spy.actions == [
            .semanticItemActivate(surface: .fileTree, intent: 7, generation: 41, itemID: Data()),
            .semanticItemActivate(surface: .fileTree, intent: 8, generation: 41, itemID: Data()),
            .fileTreeRefresh,
            .fileTreeCollapseAll,
        ])
    }

    @Test("Header accessibility summarizes project and branch context")
    @MainActor func headerAccessibilitySummarizesProjectAndBranchContext() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = "/Users/test/code/minga"

        let sut = FileTreeHeaderView(fileTreeState: state, sendAction: nil, branchName: "main", leadingPadding: 10)

        #expect(sut.accessibilityLabelText == "File tree for minga, branch main")
    }

    @Test("File entries render their names")
    @MainActor func fileEntriesRenderNames() throws {
        let state = FileTreeState()
        state.visible = true
        state.entries = [
            sidebarFileTreeEntry(id: 1, index: 0, isDir: true, isExpanded: true,
                                 icon: "\u{F0256}", name: "lib", relPath: "lib"),
            sidebarFileTreeEntry(id: 2, index: 1, isSelected: true, depth: 1,
                                 icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"),
        ]

        let sut = FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("lib"))
        #expect(strings.contains("editor.ex"))
    }

    @Test("Dirty marker renders independently from selected and git state")
    @MainActor func dirtyMarkerRendersWithSelectedAndGitState() throws {
        let state = FileTreeState()
        state.visible = true
        state.entries = [
            sidebarFileTreeEntry(id: 1, index: 0, isSelected: true, isFocused: false, isDirty: true, gitStatus: 1,
                                 icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"),
        ]

        let sut = FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("editor.ex"))
        #expect(strings.contains("●"))
    }

    @Test("Drop sends BEAM-owned intent instead of performing filesystem work")
    @MainActor func dropSendsBeamOwnedIntent() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = "/project"
        let entry = sidebarFileTreeEntry(id: 0xABCD, index: 4, isDir: false, icon: "\u{E62D}", name: "file.ex", relPath: "lib/file.ex", path: "/project/lib/file.ex")
        state.entries = [entry]
        let spy = SpyEncoder()

        let sut = FileTreeView(fileTreeState: state, sendAction: { action in _ = spy.send(FrontendActionComposition.outbound(action)) })
        let expectedModifiers = currentModifierBitsForTest()
        let handled = sut.handleDrop(urls: [URL(fileURLWithPath: "/tmp/from.txt")], onto: entry, generation: 23)

        #expect(handled)
        #expect(spy.actions == [
            .fileTreeDrop(sourcePaths: ["/tmp/from.txt"], targetIndex: 4, targetID: "lib/file.ex", targetPathHash: 0xABCD, targetPath: "/project/lib/file.ex", targetIsDirectory: false, modifiers: expectedModifiers, generation: 23)
        ])
    }

    @Test("Drop is not handled when encoder is unavailable")
    @MainActor func dropWithoutEncoderIsRejected() throws {
        let state = FileTreeState()
        state.visible = true
        state.projectRoot = "/project"
        let entry = sidebarFileTreeEntry(id: 0xABCD, index: 4, isDir: false, icon: "\u{E62D}", name: "file.ex", relPath: "lib/file.ex", path: "/project/lib/file.ex")
        state.entries = [entry]

        let sut = FileTreeView(fileTreeState: state, sendAction: nil)
        let handled = sut.handleDrop(urls: [URL(fileURLWithPath: "/tmp/from.txt")], onto: entry, generation: 23)

        #expect(!handled)
    }

    @Test("Editing row renders inline edit field")
    @MainActor func editingRowRendersInlineEditField() throws {
        let state = FileTreeState()
        state.visible = true
        state.entries = [
            sidebarFileTreeEntry(id: 1, index: 0, isEditing: true, editingType: 2, editingText: "renamed.ex",
                                 icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"),
        ]

        let sut = FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let fields = body.findAll(InlineEditField.self)

        #expect(fields.count == 1)
    }

    @Test("Empty loading and error states render friendly messages")
    @MainActor func fileTreeEmptyLoadingErrorStatesRenderMessages() throws {
        let state = FileTreeState()
        state.visible = true
        state.treeState = .empty
        state.entries = []

        var strings = try FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("No files yet"))
        #expect(strings.contains("Create a file or refresh after adding project files."))

        state.treeState = .loading
        strings = try FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("Loading files…"))

        state.treeState = .error
        state.errorReason = "permission denied"
        strings = try FileTreeView(fileTreeState: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(strings.contains("Couldn’t load file tree"))
        #expect(strings.contains("permission denied"))
    }
}

// MARK: - FileTreeRowView

@Suite("FileTreeRowView View Structure")
struct FileTreeRowViewTests {

    @Test("Accessibility labels and hints describe row state")
    @MainActor func accessibilityLabelsAndHintsDescribeRowState() throws {
        let file = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        #expect(file.accessibilityLabelText == "File: editor.ex")
        #expect(file.accessibilityHintText == "Press Return to open.")

        let collapsedDir = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isDir: true, icon: "\u{F0256}", name: "lib", relPath: "lib"))
        #expect(collapsedDir.accessibilityLabelText == "Folder: lib")
        #expect(collapsedDir.accessibilityHintText == "Collapsed folder. Press Return to expand.")

        let expandedDir = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, isDir: true, isExpanded: true, icon: "\u{F0256}", name: "test", relPath: "test"))
        #expect(expandedDir.accessibilityHintText == "Expanded folder. Press Return to collapse.")

        let editing = fileTreeRowView(entry: sidebarFileTreeEntry(id: 4, index: 3, isEditing: true, editingType: 2, editingText: "renamed.ex", icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        #expect(editing.accessibilityLabelText == "Editing: editor.ex")
        #expect(editing.accessibilityHintText == "Type a new name, then press Return to confirm or Escape to cancel.")
    }

    @Test("Files directories and expanded folders have distinct row affordances")
    @MainActor func filesDirectoriesAndExpandedFoldersHaveDistinctAffordances() throws {
        let file = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        let collapsedDir = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isDir: true, icon: "\u{F0256}", name: "lib", relPath: "lib"))
        let expandedDir = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, isDir: true, isExpanded: true, icon: "\u{F0256}", name: "test", relPath: "test"))

        #expect(try file.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Image.self).isEmpty)
        #expect(try collapsedDir.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Image.self).count == 1)
        #expect(try expandedDir.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Image.self).count == 1)
        #expect(try collapsedDir.environment(\.themeColors, ThemeColors()).inspect().find(ViewType.Image.self).rotation().angle.degrees == 0)
        #expect(try expandedDir.environment(\.themeColors, ThemeColors()).inspect().find(ViewType.Image.self).rotation().angle.degrees == 90)
    }

    @Test("Status markers remain separate from name text")
    @MainActor func statusMarkersRemainSeparateFromNameText() throws {
        let row = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isSelected: true, isFocused: true, isActive: true, isDirty: true, gitStatus: 1, diagnosticErrorCount: 2, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        let strings = try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("editor.ex"))
        #expect(strings.contains("✖2"))
        #expect(strings.contains("●"))
        #expect(try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Shape.self).count >= 1)
    }

    @Test("Accessibility labels include independent status summaries")
    @MainActor func accessibilityLabelsIncludeStatusSummaries() throws {
        let row = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isDirty: true, gitStatus: 4, diagnosticWarningCount: 1, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))

        #expect(row.accessibilityLabelText == "File: editor.ex, 1 warning, unsaved changes, git conflict")
    }

    @Test("Accessibility values expose selected current expanded and focused state")
    @MainActor func accessibilityValuesExposeSelectionAndTreeState() throws {
        let currentFile = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isSelected: true, isFocused: true, isActive: true, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        #expect(currentFile.accessibilityValueText == "selected, current file, keyboard focus")
        #expect(currentFile.accessibilityTraits.contains(.isSelected))
        #expect(currentFile.accessibilityTraits.contains(.isButton))

        let folder = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isDir: true, isExpanded: true, icon: "\u{F0256}", name: "lib", relPath: "lib"))
        #expect(folder.accessibilityValueText == "expanded")

        let editing = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, isEditing: true, editingType: 2, editingText: "renamed.ex", icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        #expect(editing.accessibilityLabelText == "Editing: editor.ex")
        #expect(editing.accessibilityValueText == "editing name")
        #expect(editing.accessibilityTraits.contains(.isButton) == false)
    }

    @Test("Stable row ids resolve the current entry even after the row list changes")
    @MainActor func stableRowIdsResolveTheCurrentEntry() throws {
        let state = FileTreeState()
        state.entries = [
            sidebarFileTreeEntry(id: 1, index: 8, icon: "\u{E62D}", name: "alpha.ex", relPath: "/project/alpha.ex", path: "/project/alpha.ex"),
            sidebarFileTreeEntry(id: 2, index: 3, icon: "\u{E62D}", name: "beta.ex", relPath: "/project/beta.ex", path: "/project/beta.ex"),
        ]

        #expect(state.entry(withID: "/project/alpha.ex")?.index == 8)
        #expect(state.entry(withID: "/project/beta.ex")?.index == 3)
        #expect(state.entry(withID: "/project/missing.ex") == nil)

        state.entries = [
            sidebarFileTreeEntry(id: 2, index: 1, icon: "\u{E62D}", name: "beta.ex", relPath: "/project/beta.ex", path: "/project/beta.ex"),
            sidebarFileTreeEntry(id: 1, index: 0, icon: "\u{E62D}", name: "alpha.ex", relPath: "/project/alpha.ex", path: "/project/alpha.ex"),
        ]

        #expect(state.entry(withID: "/project/alpha.ex")?.index == 0)
        #expect(state.entry(withID: "/project/beta.ex")?.index == 1)
    }

    @Test("Diagnostic info and hint severities render distinct markers")
    @MainActor func diagnosticInfoAndHintSeveritiesRenderDistinctMarkers() throws {
        let info = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, diagnosticInfoCount: 1, icon: "\u{E62D}", name: "info.ex", relPath: "info.ex"))
        let hint = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, diagnosticHintCount: 3, icon: "\u{E62D}", name: "hint.ex", relPath: "hint.ex"))
        let noisy = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, diagnosticErrorCount: 120, icon: "\u{E62D}", name: "noisy.ex", relPath: "noisy.ex"))

        let infoStrings = try info.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        let hintStrings = try hint.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        let noisyStrings = try noisy.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(infoStrings.contains("ℹ"))
        #expect(hintStrings.contains("·3"))
        #expect(noisyStrings.contains("✖9+"))
    }

    @Test("Deep rows compress indentation before it overwhelms names")
    @MainActor func deepRowsCompressIndentationBeforeItOverwhelmsNames() throws {
        let shallow = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, depth: 2, icon: "\u{E62D}", name: "editor.ex", relPath: "lib/editor.ex"))
        let deep = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, depth: 8, icon: "\u{E62D}", name: "very_long_component_view.ex", relPath: "lib/minga_editor/shell/traditional/very_long_component_view.ex"))

        #expect(deep.leadingPadding > shallow.leadingPadding)
        #expect(deep.leadingPadding < 8 + CGFloat(8) * 14)
    }

    @Test("Selected rows quiet indent guides")
    @MainActor func selectedRowsQuietIndentGuides() throws {
        let normal = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, depth: 4, guides: [true, true, false, true], icon: "\u{E62D}", name: "normal.ex", relPath: "lib/normal.ex"))
        let selected = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isSelected: true, depth: 4, guides: [true, true, false, true], icon: "\u{E62D}", name: "selected.ex", relPath: "lib/selected.ex"))

        #expect(selected.indentGuideOpacity < normal.indentGuideOpacity)
    }

    @Test("Nested rows keep names and status badges as independent views")
    @MainActor func nestedRowsKeepNamesAndStatusBadgesAsIndependentViews() throws {
        let row = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isDirty: true, gitStatus: 1, diagnosticWarningCount: 1, depth: 8, guides: [true, true, false, true, false, true, true, false], icon: "\u{E62D}", name: "非常に長い_component_view.ex", relPath: "lib/minga_editor/shell/traditional/非常に長い_component_view.ex"))
        let strings = try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("非常に長い_component_view.ex"))
        #expect(strings.contains("⚠"))
        #expect(strings.contains("●"))
        #expect(try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewType.Shape.self).count >= 1)
    }

    @Test("Selected active and hovered rows keep status markers readable")
    @MainActor func selectedActiveAndHoveredRowsKeepStatusMarkersReadable() throws {
        let selected = fileTreeRowView(entry: sidebarFileTreeEntry(id: 1, index: 0, isSelected: true, isFocused: false, isDirty: true, gitStatus: 1, diagnosticWarningCount: 1, icon: "\u{E62D}", name: "selected.ex", relPath: "selected.ex"))
        let active = fileTreeRowView(entry: sidebarFileTreeEntry(id: 2, index: 1, isSelected: true, isFocused: true, isActive: true, isDirty: true, gitStatus: 4, diagnosticErrorCount: 1, icon: "\u{E62D}", name: "active.ex", relPath: "active.ex"))
        let hovered = fileTreeRowView(entry: sidebarFileTreeEntry(id: 3, index: 2, isDirty: true, gitStatus: 2, diagnosticInfoCount: 1, icon: "\u{E62D}", name: "hovered.ex", relPath: "hovered.ex"), isHovered: true)

        for row in [selected, active, hovered] {
            let strings = try row.environment(\.themeColors, ThemeColors()).inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
            #expect(strings.contains("●"))
            #expect(row.accessibilityLabelText.contains("unsaved changes"))
            #expect(row.accessibilityLabelText.contains("git"))
        }
    }
}

// MARK: - GitStatusView Section Headers

@Suite("GitStatusView Section Headers")
struct GitStatusViewSectionTests {

    @Test("All four section labels render when entries exist in each section")
    @MainActor func allSectionLabelsRender() throws {
        let state = GitStatusState()
        let entries = [
            GitStatusEntry(pathHash: 1, section: .staged, status: .modified, path: "lib/a.ex"),
            GitStatusEntry(pathHash: 2, section: .changed, status: .modified, path: "lib/b.ex"),
            GitStatusEntry(pathHash: 3, section: .untracked, status: .untracked, path: "lib/c.ex"),
            GitStatusEntry(pathHash: 4, section: .conflicted, status: .conflicted, path: "lib/d.ex"),
        ]
        publishGitStatus(state, entries: entries)

        let sut = GitStatusView(state: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        // Section labels are uppercased in the view via .textCase(.uppercase),
        // but the source string is the label property value.
        #expect(strings.contains(where: { $0.localizedCaseInsensitiveContains("Staged") }))
        #expect(strings.contains(where: { $0.localizedCaseInsensitiveContains("Changes") }))
        #expect(strings.contains(where: { $0.localizedCaseInsensitiveContains("Untracked") }))
        #expect(strings.contains(where: { $0.localizedCaseInsensitiveContains("Merge Conflicts") || $0.localizedCaseInsensitiveContains("Conflicted") }))
    }

    @Test("Amend mode pre-fills previous commit message without clobbering user text")
    @MainActor func amendModePrefillsPreviousCommitMessageWithoutClobberingUserText() {
        let state = GitStatusState()
        publishGitStatus(state, lastCommitMessage: "feat: previous subject")

        state.setAmendMode(true, for: 1)
        #expect(state.session.draft == "feat: previous subject")

        state.setAmendMode(false, for: 1)
        state.updateDraft("fix: user typed subject", for: 1)
        state.setAmendMode(true, for: 1)
        #expect(state.session.draft == "fix: user typed subject")
    }

    @Test("File entries show status letter and filename")
    @MainActor func fileEntriesShowStatusAndName() throws {
        let state = GitStatusState()
        publishGitStatus(state, entries: [
            GitStatusEntry(pathHash: 1, section: .changed, status: .modified, path: "lib/minga/editor.ex"),
        ])

        let sut = GitStatusView(state: state, sendAction: nil)
            .environment(\.themeColors, ThemeColors())
        let body = try sut.inspect()
        let strings = body.findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }

        #expect(strings.contains("M"))
        #expect(strings.contains("editor.ex"))
    }

    @Test("Git sections and rows expose names and current state without hover")
    @MainActor func gitAccessibilityContract() throws {
        let state = GitStatusState()
        publishGitStatus(state, entries: [
            GitStatusEntry(pathHash: 1, section: .changed, status: .modified, path: "lib/minga/editor.ex"),
        ])
        let body = try GitStatusView(state: state, sendAction: nil, usesPreviewEagerLayout: true)
            .environment(\.themeColors, ThemeColors())
            .inspect()
        let stacks = body.findAll(ViewType.HStack.self)
        let section = try #require(stacks.first {
            (try? $0.accessibilityLabel().string()) == "Changes"
        })
        let row = try #require(stacks.first {
            (try? $0.accessibilityLabel().string()) == "Modified file: editor.ex"
        })

        #expect(try section.accessibilityValue().string() == "1 file, expanded")
        #expect(try row.accessibilityValue().string() == "Changes, lib/minga/editor.ex")

        state.toggleSection(.changed)
        let collapsedBody = try GitStatusView(state: state, sendAction: nil, usesPreviewEagerLayout: true)
            .environment(\.themeColors, ThemeColors())
            .inspect()
        let collapsed = try #require(collapsedBody.findAll(ViewType.HStack.self).first {
            (try? $0.accessibilityLabel().string()) == "Changes"
        })
        #expect(try collapsed.accessibilityValue().string() == "1 file, collapsed")
    }

    @Test("Draft and collapsed sections survive Git sidebar view reconstruction")
    @MainActor func localSessionSurvivesViewReconstruction() throws {
        let state = GitStatusState()
        publishGitStatus(state, entries: [
            GitStatusEntry(pathHash: 1, section: .staged, status: .modified, path: "lib/staged.ex"),
            GitStatusEntry(pathHash: 2, section: .changed, status: .modified, path: "lib/changed.ex"),
        ], lastCommitMessage: "previous subject")
        state.updateDraft("typed subject\n\nbody", for: 1)
        state.setAmendMode(true, for: 1)
        state.toggleSection(.changed)

        let firstView = GitStatusView(state: state, sendAction: nil, usesPreviewEagerLayout: true)
            .environment(\.themeColors, ThemeColors())
        let firstStrings = try firstView.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(firstStrings.contains("staged.ex"))
        #expect(!firstStrings.contains("changed.ex"))

        let reconstructedView = GitStatusView(state: state, sendAction: nil, usesPreviewEagerLayout: true)
            .environment(\.themeColors, ThemeColors())
        let reconstructedStrings = try reconstructedView.inspect().findAll(ViewInspectorQuery.text).compactMap { try? $0.string() }
        #expect(reconstructedStrings.contains("staged.ex"))
        #expect(!reconstructedStrings.contains("changed.ex"))
        #expect(state.session.draft == "typed subject\n\nbody")
        #expect(state.session.amendMode == true)
        #expect(state.session.collapsedSections == [.changed])
    }

    @Test("Commit controls submit from the refreshed panel without retargeting an older draft")
    @MainActor func commitButtonUsesOwnerSubmission() throws {
        let state = GitStatusState()
        let changed = GitStatusEntry(pathHash: 1, section: .changed, status: .modified, path: "lib/stage-me.ex")
        let staged = GitStatusEntry(pathHash: 1, section: .staged, status: .modified, path: "lib/stage-me.ex")
        publishGitStatus(state, entries: [changed], panelID: 41)
        state.updateDraft("  commit subject  ", for: 41)
        state.toggleSection(.staged)
        let spy = SpyEncoder()

        func commitButton() throws -> InspectableView<ViewType.Button> {
            let view = GitStatusView(
                state: state,
                sendAction: { action in _ = spy.send(FrontendActionComposition.outbound(action)) },
                usesPreviewEagerLayout: true
            )
            .environment(\.themeColors, ThemeColors())
            return try #require(view.inspect().findAll(ViewType.Button.self).last)
        }

        #expect(try commitButton().isDisabled())
        publishGitStatus(state, entries: [staged], panelID: 42)
        try commitButton().tap()

        let commit = OutboundAction.gitCommit(panelID: 42, message: "commit subject")
        #expect(spy.actions == [commit])
        #expect(state.session.draft.isEmpty)
        #expect(state.session.amendMode == false)
        #expect(state.session.collapsedSections == [.staged])

        state.updateDraft("amended subject", for: 42)
        state.setAmendMode(true, for: 42)
        let oldAmendButton = try commitButton()
        publishGitStatus(state, panelID: 43)

        try oldAmendButton.tap()
        #expect(spy.actions == [commit])
        try commitButton().tap()

        let amend = OutboundAction.gitCommitAmend(panelID: 43, message: "amended subject")
        #expect(spy.actions == [commit, amend])
        #expect(state.session.draft.isEmpty)
        #expect(state.session.amendMode == false)
        #expect(state.session.collapsedSections == [.staged])

        state.updateDraft("draft for main", for: 43)
        state.setAmendMode(true, for: 43)
        let oldTargetButton = try commitButton()
        publishGitStatus(state, branchName: "feature/other", entries: [staged], panelID: 44, commitTargetID: 102)
        #expect(try commitButton().isDisabled())
        try oldTargetButton.tap()
        #expect(spy.actions == [commit, amend])
    }

    @Test("a remote button keeps the panel that offered it through action composition")
    @MainActor func remoteButtonRetainsRenderedPanel() throws {
        let state = GitStatusState()
        let spy = SpyEncoder()

        func fetchButton(in panelID: UInt64) throws -> InspectableView<ViewType.Button> {
            publishGitStatus(state, panelID: panelID)
            let view = GitStatusView(
                state: state,
                sendAction: { action in _ = spy.send(FrontendActionComposition.outbound(action)) },
                usesPreviewEagerLayout: true
            )
            .environment(\.themeColors, ThemeColors())

            return try #require(view.inspect().findAll(ViewType.Button.self).first {
                (try? $0.labelView().find(ViewType.Text.self).string()) == "Fetch"
            })
        }

        let oldFetch = try fetchButton(in: 41)
        let newFetch = try fetchButton(in: 42)
        try oldFetch.tap()
        try newFetch.tap()

        #expect(spy.actions == [.gitFetch(panelID: 41), .gitFetch(panelID: 42)])
    }
}

@MainActor
private func fileTreeRowView(entry: FileTreeEntry, isHovered: Bool = false, isDropTarget: Bool = false) -> FileTreeRowView {
    FileTreeRowView(
        entry: entry,
        rowHeight: 22,
        indentWidth: 14,
        chevronWidth: 12,
        isHovered: isHovered,
        isDropTarget: isDropTarget,
        animDuration: 0,
        onActivate: {},
        onEditCommit: { _ in },
        onEditCancel: {}
    )
}

@MainActor
private func sidebarFileTreeEntry(
    id: UInt32,
    index: Int,
    isDir: Bool = false,
    isExpanded: Bool = false,
    isSelected: Bool = false,
    isFocused: Bool = false,
    isActive: Bool = false,
    isDirty: Bool = false,
    gitStatus: UInt8 = 0,
    diagnosticErrorCount: UInt16 = 0,
    diagnosticWarningCount: UInt16 = 0,
    diagnosticInfoCount: UInt16 = 0,
    diagnosticHintCount: UInt16 = 0,
    isEditing: Bool = false,
    editingType: UInt8 = 0xFF,
    editingText: String = "",
    depth: Int = 0,
    guides: [Bool] = [],
    icon: String,
    name: String,
    relPath: String,
    path: String? = nil
) -> FileTreeEntry {
    FileTreeEntry(id: relPath, pathHash: id, index: index, isDir: isDir, isExpanded: isExpanded, isSelected: isSelected,
                  isFocused: isFocused, isActive: isActive, isDirty: isDirty, isEditing: isEditing,
                  isLastChild: false, depth: depth, gitStatus: gitStatus, diagnosticErrorCount: diagnosticErrorCount,
                  diagnosticWarningCount: diagnosticWarningCount, diagnosticInfoCount: diagnosticInfoCount, diagnosticHintCount: diagnosticHintCount,
                  guides: guides, icon: icon,
                  iconColor: Color(red: 0x6D / 255, green: 0x80 / 255, blue: 0x86 / 255),
                  name: name, relPath: relPath, path: path ?? relPath,
                  editingType: editingType, editingText: editingText)
}

