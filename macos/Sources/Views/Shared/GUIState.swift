/// Container for stable protocol-backed GUI state and focused publication inputs.
import MingaProtocol
import Observation

@Observable
fileprivate final class GUIThemeBacking {
    var current = ThemeColors()
}

@Observable
fileprivate final class GUIWindowContentBacking {
    var current: [UInt16: GUIWindowContent]

    init(_ current: [UInt16: GUIWindowContent]) {
        self.current = current
    }
}

@Observable
public final class GUIState {
    @ObservationIgnored private let themeBacking = GUIThemeBacking()
    @ObservationIgnored private let windowContentBacking: GUIWindowContentBacking

    public let presentationMetrics = GUIFramePresentationMetrics()

    public init(
        windowContents: [UInt16: GUIWindowContent] = [:],
        bottomPanelState: BottomPanelState = BottomPanelState()
    ) {
        self.bottomPanelState = bottomPanelState
        windowContentBacking = GUIWindowContentBacking(windowContents)
        localPresentationStore = LocalPresentationStore()
        fileTreeState = FileTreeState(localPresentationStore: localPresentationStore)
        completionState = CompletionState(localPresentationStore: localPresentationStore)
        pickerState = PickerState(localPresentationStore: localPresentationStore)
    }

    /// Stable shell-scoped input created and owned by this GUI state.
    @ObservationIgnored public lazy private(set) var shellInput = ShellHostInput(
        theme: themeBacking,
        tabBarState: tabBarState, emptyStateState: emptyStateState,
        workspaceState: workspaceState, sidebarHostState: sidebarHostState,
        fileTreeState: fileTreeState, gitStatusState: gitStatusState,
        observatoryState: observatoryState, breadcrumbState: breadcrumbState,
        statusBarState: statusBarState, feedbackState: feedbackState,
        agentChatState: agentChatState, bottomPanelState: bottomPanelState,
        minibufferState: minibufferState, agentContextBarState: agentContextBarState,
        editTimelineState: editTimelineState, extensionPanelState: extensionPanelState,
        searchState: searchState, tasksDrawerState: tasksDrawerState,
        diagnosticsDrawerState: diagnosticsDrawerState
    )

    /// Stable editor-scoped input created and owned by this GUI state.
    @ObservationIgnored public lazy private(set) var editorInput = EditorHostInput(
        theme: themeBacking, windows: windowContentBacking,
        statusBarState: statusBarState, agentChatState: agentChatState,
        agentQueueState: agentQueueState,
        agentHelpState: agentHelpState,
        subagentPeekState: subagentPeekState,
        emptyStateState: emptyStateState, extensionPanelState: extensionPanelState
    )

    /// Stable editor-overlay-scoped input created and owned by this GUI state.
    @ObservationIgnored public lazy private(set) var editorOverlayInput = EditorOverlayHostInput(
        theme: themeBacking, windows: windowContentBacking,
        completionState: completionState, hoverPopupState: hoverPopupState,
        signatureHelpState: signatureHelpState, extensionOverlayState: extensionOverlayState
    )

    /// Stable window-overlay-scoped input created and owned by this GUI state.
    @ObservationIgnored public lazy private(set) var windowOverlayInput = WindowOverlayHostInput(
        theme: themeBacking, notificationCenterState: notificationCenterState,
        whichKeyState: whichKeyState, pickerState: pickerState,
        bottomPanelState: bottomPanelState, floatPopupState: floatPopupState,
        extensionPanelState: extensionPanelState,
        frontendExtensions: frontendExtensions, protocolErrorState: protocolErrorState,
        latencyHUDState: latencyHUDState, resyncState: resyncState
    )

    /// Current theme reference. Replacement is published through all four domains.
    public var themeColors: ThemeColors { themeBacking.current }

    /// Builds and installs a complete theme value without mutating the observed prior instance.
    public func replaceTheme(slots: [(slotId: UInt8, r: UInt8, g: UInt8, b: UInt8)]) {
        let replacement = ThemeColors()
        replacement.applySlots(slots)
        themeBacking.current = replacement
    }

    /// Clears BEAM-owned chrome and editor projections before a replacement connection starts.
    public func resetProtocolConnection() {
        themeBacking.current = ThemeColors()
        windowContentBacking.current = [:]
        settingsState.replaceConnection()
        notificationCenterState.update(rawNotifications: [])
        tabBarState.hide()
        emptyStateState.hide()
        workspaceState.hide()
        sidebarHostState.update(activeId: "", sidebars: [])
        fileTreeState.hide()
        gitStatusState.hide()
        observatoryState.hide()
        completionState.hide()
        whichKeyState.hide()
        breadcrumbState.hide()
        statusBarState.resetProtocolConnection()
        feedbackState.cancel()
        pickerState.hide()
        actMenuState.update(nil)
        agentChatState.hide()
        agentQueueState.update(nil)
        agentHelpState.hide()
        bottomPanelState.hide()
        minibufferState.hide()
        hoverPopupState.hide()
        signatureHelpState.hide()
        floatPopupState.hide()
        agentContextBarState.hide()
        editTimelineState.update(visible: false, viewingIndex: 0xFFFF, wireEntries: [], wireFiles: [], generation: 0)
        tasksDrawerState.hide()
        diagnosticsDrawerState.hide()
        extensionOverlayState.update([])
        extensionPanelState.update([])
        searchState.reset()
        protocolErrorState.resetConnection()
        resyncState.clear()
    }

    /// Native settings panel state.
    public let settingsState = SettingsState()

    /// Bottom-right editor notification center state.
    public let notificationCenterState = NotificationCenterState()

    /// Tab bar state.
    public let tabBarState = TabBarState()

    /// Launchpad empty state (0xA5), shown when zero buffers are open.
    public let emptyStateState = EmptyStateState()

    /// Workspace header and active-workspace file tab state.
    public let workspaceState = WorkspaceState()

    /// Native sidebar host state.
    public let sidebarHostState = SidebarHostState()

    /// Rich sidebar payload state.
    public let localPresentationStore: LocalPresentationStore
    public let fileTreeState: FileTreeState
    public let gitStatusState = GitStatusState()
    public let observatoryState = ObservatoryState()

    /// Completion popup state.
    public let completionState: CompletionState

    /// Which-key popup state.
    public let whichKeyState = WhichKeyState()

    /// The leader keymap the macOS menu bar mirrors.
    public let menuBarState = MenuBarState()

    /// Read-only keyboard owner and frontend-local text lease mirror.
    public let focusOwnerState = FocusOwnerState()

    /// Breadcrumb path bar state.
    public let breadcrumbState = BreadcrumbState()

    /// Status bar state.
    public let statusBarState = StatusBarState()

    /// Action feedback state (delay-then-show spinner, hold floor).
    public let feedbackState = FeedbackState()

    /// Picker (command palette) state.
    public let pickerState: PickerState

    /// The frame-committed shared Act menu.
    public let actMenuState = ActMenuState()

    /// Agent chat state.
    public let agentChatState = AgentChatState()

    /// Agent queued inputs, published independently of the transcript and composer.
    public let agentQueueState = AgentQueueState()

    /// Independent Agent Help state (0xAB).
    public let agentHelpState = AgentHelpState()

    public let subagentPeekState = SubagentPeekState()

    /// Bottom panel container state.
    public let bottomPanelState: BottomPanelState


    /// Native minibuffer state (0x7F).
    public let minibufferState = MinibufferState()

    /// Hover popup state (0x81).
    public let hoverPopupState = HoverPopupState()

    /// Signature help popup state (0x82).
    public let signatureHelpState = SignatureHelpState()

    /// Float popup state (0x83).
    public let floatPopupState = FloatPopupState()

    /// Agent context bar state (0x88).
    public let agentContextBarState = AgentContextBarState()

    /// Edit timeline scrubber state.
    public let editTimelineState = EditTimelineState()

    /// The tasks drawer (`*minga-tasks*`, gui_tasks_drawer 0xAC).
    public let tasksDrawerState = TasksDrawerState()

    /// The Diagnostics drawer's committed offer and resident rows.
    public let diagnosticsDrawerState = DiagnosticsDrawerState()

    /// Extension overlay state (0x9C).
    public let extensionOverlayState = ExtensionOverlayState()

    /// Extension panel state (0x9D).
    public let extensionPanelState = ExtensionPanelState()

    /// Frontend extension runtime registry for extension-owned decoders and views.
    public let frontendExtensions = FrontendExtensionRuntimeRegistry()

    /// Search toolbar state (0x9E).
    public let searchState = SearchState()

    /// Blocking protocol_error state (0x18). Set when the BEAM rejects this
    /// frontend's handshake protocol_version; drives a full-window error overlay
    /// so a version-mismatched frontend shows an explicit reason instead of a
    /// blank screen (ticket #2237).
    public let protocolErrorState = ProtocolErrorState()

    /// Keystroke-to-present latency HUD state (ticket #2215). Client-local debug
    /// overlay; boots visible when MINGA_LATENCY_HUD=1, toggled from the View menu.
    public let latencyHUDState = LatencyHUDState()

    /// Pending frame-transaction resync hint (#2219 child D). Raised by
    /// CommandDispatcher when a frame is invalidated and a keyframe is requested;
    /// cleared on the next clean commit. Ephemeral: it lives between commits and
    /// never routes through staging.
    public let resyncState = ResyncState()

    /// Semantic window content from gui_window_content (0x80).
    /// Keyed by windowId. NOT cleared between frames; the guiWindowContent
    /// dispatch overwrites per-window data each frame. Stale entries serve
    /// as fallback to prevent blank viewport flashes.
    public var windowContents: [UInt16: GUIWindowContent] {
        get { windowContentBacking.current }
        set { windowContentBacking.current = newValue }
    }
}

/// Stable explicit references used only by shell consumers.
public final class ShellHostInput {
    fileprivate let theme: GUIThemeBacking
    public let tabBarState: TabBarState
    public let emptyStateState: EmptyStateState
    public let workspaceState: WorkspaceState
    public let sidebarHostState: SidebarHostState
    public let fileTreeState: FileTreeState
    public let gitStatusState: GitStatusState
    public let observatoryState: ObservatoryState
    public let breadcrumbState: BreadcrumbState
    public let statusBarState: StatusBarState
    public let feedbackState: FeedbackState
    public let agentChatState: AgentChatState
    public let bottomPanelState: BottomPanelState
    public let minibufferState: MinibufferState
    public let agentContextBarState: AgentContextBarState
    public let editTimelineState: EditTimelineState
    public let extensionPanelState: ExtensionPanelState
    public let searchState: SearchState
    public let tasksDrawerState: TasksDrawerState
    public let diagnosticsDrawerState: DiagnosticsDrawerState

    public var currentTheme: ThemeColors { theme.current }

    fileprivate init(
        theme: GUIThemeBacking,
        tabBarState: TabBarState, emptyStateState: EmptyStateState,
        workspaceState: WorkspaceState, sidebarHostState: SidebarHostState,
        fileTreeState: FileTreeState, gitStatusState: GitStatusState,
        observatoryState: ObservatoryState, breadcrumbState: BreadcrumbState,
        statusBarState: StatusBarState, feedbackState: FeedbackState,
        agentChatState: AgentChatState, bottomPanelState: BottomPanelState,
        minibufferState: MinibufferState, agentContextBarState: AgentContextBarState,
        editTimelineState: EditTimelineState, extensionPanelState: ExtensionPanelState,
        searchState: SearchState, tasksDrawerState: TasksDrawerState,
        diagnosticsDrawerState: DiagnosticsDrawerState
    ) {
        self.theme = theme
        self.tabBarState = tabBarState
        self.emptyStateState = emptyStateState
        self.workspaceState = workspaceState
        self.sidebarHostState = sidebarHostState
        self.fileTreeState = fileTreeState
        self.gitStatusState = gitStatusState
        self.observatoryState = observatoryState
        self.breadcrumbState = breadcrumbState
        self.statusBarState = statusBarState
        self.feedbackState = feedbackState
        self.agentChatState = agentChatState
        self.bottomPanelState = bottomPanelState
        self.minibufferState = minibufferState
        self.agentContextBarState = agentContextBarState
        self.editTimelineState = editTimelineState
        self.extensionPanelState = extensionPanelState
        self.searchState = searchState
        self.tasksDrawerState = tasksDrawerState
        self.diagnosticsDrawerState = diagnosticsDrawerState
    }
}

/// Stable explicit references used only by the resident editor surface.
public final class EditorHostInput {
    fileprivate let theme: GUIThemeBacking
    fileprivate let windows: GUIWindowContentBacking
    public let statusBarState: StatusBarState
    public let agentChatState: AgentChatState
    public let agentQueueState: AgentQueueState
    public let agentHelpState: AgentHelpState
    public let subagentPeekState: SubagentPeekState
    public let emptyStateState: EmptyStateState
    public let extensionPanelState: ExtensionPanelState

    public var currentTheme: ThemeColors { theme.current }
    public var currentWindowContents: [UInt16: GUIWindowContent] { windows.current }
    public func windowContent(for windowID: UInt16) -> GUIWindowContent? { windows.current[windowID] }

    fileprivate init(
        theme: GUIThemeBacking, windows: GUIWindowContentBacking,
        statusBarState: StatusBarState, agentChatState: AgentChatState,
        agentQueueState: AgentQueueState, agentHelpState: AgentHelpState,
        subagentPeekState: SubagentPeekState,
        emptyStateState: EmptyStateState, extensionPanelState: ExtensionPanelState
    ) {
        self.theme = theme
        self.windows = windows
        self.statusBarState = statusBarState
        self.agentChatState = agentChatState
        self.agentQueueState = agentQueueState
        self.agentHelpState = agentHelpState
        self.subagentPeekState = subagentPeekState
        self.emptyStateState = emptyStateState
        self.extensionPanelState = extensionPanelState
    }
}

/// Stable explicit references used only by editor-anchored overlays.
public final class EditorOverlayHostInput {
    fileprivate let theme: GUIThemeBacking
    fileprivate let windows: GUIWindowContentBacking
    public let completionState: CompletionState
    public let hoverPopupState: HoverPopupState
    public let signatureHelpState: SignatureHelpState
    public let extensionOverlayState: ExtensionOverlayState

    public var currentTheme: ThemeColors { theme.current }
    public func windowContent(for windowID: UInt16) -> GUIWindowContent? { windows.current[windowID] }

    fileprivate init(
        theme: GUIThemeBacking, windows: GUIWindowContentBacking,
        completionState: CompletionState, hoverPopupState: HoverPopupState,
        signatureHelpState: SignatureHelpState, extensionOverlayState: ExtensionOverlayState
    ) {
        self.theme = theme
        self.windows = windows
        self.completionState = completionState
        self.hoverPopupState = hoverPopupState
        self.signatureHelpState = signatureHelpState
        self.extensionOverlayState = extensionOverlayState
    }
}

/// Stable explicit references used only by whole-window overlays.
public final class WindowOverlayHostInput {
    fileprivate let theme: GUIThemeBacking
    public let notificationCenterState: NotificationCenterState
    public let whichKeyState: WhichKeyState
    public let pickerState: PickerState
    public let bottomPanelState: BottomPanelState
    public let floatPopupState: FloatPopupState
    public let extensionPanelState: ExtensionPanelState
    public let frontendExtensions: FrontendExtensionRuntimeRegistry
    public let protocolErrorState: ProtocolErrorState
    public let latencyHUDState: LatencyHUDState
    public let resyncState: ResyncState

    public var currentTheme: ThemeColors { theme.current }

    fileprivate init(
        theme: GUIThemeBacking, notificationCenterState: NotificationCenterState,
        whichKeyState: WhichKeyState, pickerState: PickerState,
        bottomPanelState: BottomPanelState, floatPopupState: FloatPopupState,
        extensionPanelState: ExtensionPanelState,
        frontendExtensions: FrontendExtensionRuntimeRegistry,
        protocolErrorState: ProtocolErrorState, latencyHUDState: LatencyHUDState,
        resyncState: ResyncState
    ) {
        self.theme = theme
        self.notificationCenterState = notificationCenterState
        self.whichKeyState = whichKeyState
        self.pickerState = pickerState
        self.bottomPanelState = bottomPanelState
        self.floatPopupState = floatPopupState
        self.extensionPanelState = extensionPanelState
        self.frontendExtensions = frontendExtensions
        self.protocolErrorState = protocolErrorState
        self.latencyHUDState = latencyHUDState
        self.resyncState = resyncState
    }
}
