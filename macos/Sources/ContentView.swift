import AppKit
import SwiftUI
import MingaProtocol

public struct AnchoredOverlayPlacement: Equatable {
    public let offsetY: CGFloat
    public let maxHeight: CGFloat
    public let side: AnchoredOverlaySide

    public var showsAbove: Bool {
        side == .above
    }

    public static func resolve(
        anchorRow: Int,
        cellHeight: CGFloat,
        measuredHeight: CGFloat,
        viewportHeight: CGFloat,
        desiredMaxHeight: CGFloat,
        preferredSide: AnchoredOverlaySide,
        gap: CGFloat,
        bottomInset: CGFloat,
        protectedCaret: CGRect? = nil
    ) -> AnchoredOverlayPlacement {
        var anchorTop = CGFloat(anchorRow) * cellHeight
        var anchorBottom = anchorTop + cellHeight
        var topBoundary: CGFloat = 0
        var bottomBoundary = viewportHeight - bottomInset
        if let caret = protectedCaret {
            if caret.maxY <= anchorTop {
                topBoundary = max(0, caret.maxY)
            } else if caret.minY >= anchorBottom {
                bottomBoundary = min(bottomBoundary, caret.minY)
            } else {
                anchorTop = min(anchorTop, caret.minY)
                anchorBottom = max(anchorBottom, caret.maxY)
            }
        }
        let availableAbove = max(anchorTop - topBoundary - gap, 0)
        let availableBelow = max(bottomBoundary - anchorBottom - gap, 0)
        let candidateHeight = measuredHeight > 0 ? min(measuredHeight, desiredMaxHeight) : desiredMaxHeight
        let side = resolveSide(preferredSide: preferredSide, candidateHeight: candidateHeight, availableAbove: availableAbove, availableBelow: availableBelow)
        let availableOnSide = side == .above ? availableAbove : availableBelow
        let maxHeight = min(desiredMaxHeight, availableOnSide)
        let renderedHeight = min(measuredHeight > 0 ? measuredHeight : maxHeight, maxHeight)
        let offsetY = side == .above ? max(anchorTop - gap - renderedHeight, 0) : anchorBottom + gap

        return AnchoredOverlayPlacement(offsetY: offsetY, maxHeight: maxHeight, side: side)
    }

    public static func offsetX(
        anchorCol: Int,
        cellWidth: CGFloat,
        measuredWidth: CGFloat,
        viewportWidth: CGFloat,
        gutterPad: CGFloat,
        rightInset: CGFloat = 8
    ) -> CGFloat {
        let rawX = CGFloat(anchorCol) * cellWidth + gutterPad
        let maxX = max(viewportWidth - measuredWidth - rightInset, 0)
        return min(rawX, maxX)
    }

    private static func resolveSide(
        preferredSide: AnchoredOverlaySide,
        candidateHeight: CGFloat,
        availableAbove: CGFloat,
        availableBelow: CGFloat
    ) -> AnchoredOverlaySide {
        switch preferredSide {
        case .above:
            if availableAbove >= candidateHeight {
                return .above
            }
            if availableBelow >= candidateHeight {
                return .below
            }
        case .below:
            if availableBelow >= candidateHeight {
                return .below
            }
            if availableAbove >= candidateHeight {
                return .above
            }
        }

        return availableAbove >= availableBelow ? .above : .below
    }
}

/// Preference key for measuring the right pane's total height.
/// Basis for the output drawer's committed height, without a greedy GeometryReader.
private struct PaneHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 600
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        // Single measurement source (one GeometryReader); last write wins.
        value = nextValue()
    }
}

/// Preference key for measuring the editor column's total width.
/// Used as a stable basis for percent-sized extension panels: the panels live
/// inside this column, so its width does not shrink when a panel mounts (unlike
/// the editor NSView, which is the surface left over after the panel takes space).
private struct PaneWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 800
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

enum ContentViewFrameProbePoint: Hashable {
    case shell
    case fileTree
    case editor
    case editorOverlay
    case extensionOverlay
    case windowOverlay
}

struct ContentViewFrameProbe {
    let makeView: (ContentViewFrameProbePoint, String, AnyObject) -> AnyView
}

private struct MenuFrameProbe: View {
    let state: MenuBarState
    let probe: ContentViewFrameProbe

    var body: some View {
        probe.makeView(.shell, state.items.map(\.label).joined(separator: ","), state)
    }
}

private struct ShellFramePresentationHost<Content: View>: View {
    let metrics: GUIFramePresentationMetrics
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frameNativeDrawProbe(domain: .shell, metrics: metrics)
    }
}

private struct UnifiedToolbarHost<Content: View>: View {
    let input: ShellHostInput
    @ViewBuilder let content: (ShellHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct SidebarHost<Content: View>: View {
    let input: ShellHostInput
    @ViewBuilder let content: (ShellHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct EditorColumnHost<Content: View>: View {
    let input: ShellHostInput
    @ViewBuilder let content: (ShellHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct EditorSurfaceHost<Content: View>: View {
    let input: EditorHostInput
    @ViewBuilder let content: (EditorHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct StatusBarHost<Content: View>: View {
    let input: ShellHostInput
    @ViewBuilder let content: (ShellHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
    }
}

private struct WindowOverlayHost<Content: View>: View {
    let input: WindowOverlayHostInput
    let metrics: GUIFramePresentationMetrics
    @ViewBuilder let content: (WindowOverlayHostInput) -> Content

    var body: some View {
        content(input)
            .environment(\.themeColors, input.currentTheme)
            .frameNativeDrawProbe(domain: .windowOverlay, metrics: metrics)
    }
}

/// Keeps the whole-window menu aligned to the continuously mounted editor,
/// including when the sidebar or bottom panel changes the editor's origin.
private struct ActMenuEditorBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = nextValue() ?? value
    }
}

private enum EditorOverlayAction: Equatable, Sendable {
    case openHover(offer: UInt64, action: UInt16)
    case focusHover(offer: UInt64)
    case selectCompletion(generation: UInt32, itemID: String)
}

private struct EditorOverlayHost<ExtensionContent: View>: View {

    let input: EditorOverlayHostInput
    let metrics: GUIFramePresentationMetrics
    let geometry: EditorGeometry
    let viewportHeight: CGFloat
    let sendAction: ViewActionHandler<EditorOverlayAction>?
    let frameProbe: ContentViewFrameProbe?
    @ViewBuilder let extensionContent: () -> ExtensionContent

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let content = input.signatureHelpState.content {
                GeometryReader { viewport in
                    anchoredOverlay(row: content.anchorRow, col: content.anchorCol, preferredSide: .above, maxHeight: 220, viewportSize: viewport.size) { placement in
                        if placement.maxHeight > 0 {
                            SignatureHelpOverlay(state: input.signatureHelpState)
                                .frame(maxWidth: max(0, viewport.size.width - Spacing.md), alignment: .leading)
                        }
                    }
                }
                .zIndex(10)
            }

            if let content = input.hoverPopupState.content {
                GeometryReader { viewport in
                    anchoredOverlay(row: content.anchorRow, col: content.anchorCol, preferredSide: .above, maxHeight: 300, viewportSize: viewport.size, protectedCaret: geometry.presentedCaret, anchorCellHeight: geometry.actMenuGridCellSize?.height) { placement in
                        if placement.maxHeight > 0 {
                            HoverPopupOverlay(state: input.hoverPopupState, maxWidth: max(0, viewport.size.width - Spacing.md), sendAction: translatedAction {
                                switch $0 {
                                case .activate(let offer, let action): .openHover(offer: offer, action: action)
                                case .focus(let offer): .focusHover(offer: offer)
                                }
                            })
                        }
                    }
                }
                .zIndex(20)
            }

            if let content = input.completionState.content {
                anchoredOverlay(row: content.anchorRow, col: content.anchorCol, preferredSide: .below, maxHeight: 420, gap: 2) { _ in
                    CompletionOverlay(state: input.completionState, sendAction: translatedAction { action in
                        switch action {
                        case .select(let generation, let itemID): .selectCompletion(generation: generation, itemID: itemID)
                        }
                    })
                        .background {
                            probe(
                                .editorOverlay,
                                value: content.items.map(\.label).joined(separator: ","),
                                stateObject: input.completionState
                            )
                        }
                }
                .zIndex(30)
            }

            extensionContent()
        }
        .environment(\.themeColors, input.currentTheme)
        .frameNativeDrawProbe(domain: .editorOverlay, metrics: metrics)
    }

    @ViewBuilder
    private func probe(_ point: ContentViewFrameProbePoint, value: String, stateObject: AnyObject) -> some View {
        if let frameProbe {
            frameProbe.makeView(point, value, stateObject)
        }
    }

    private func translatedAction<ChildAction: Sendable>(_ translate: @escaping @Sendable (ChildAction) -> EditorOverlayAction) -> ViewActionHandler<ChildAction>? {
        guard let sendAction else { return nil }
        return { action in sendAction(translate(action)) }
    }

    private func anchoredOverlay<Content: View>(
        row: Int,
        col: Int,
        preferredSide: AnchoredOverlaySide,
        maxHeight: CGFloat,
        gap: CGFloat = 4,
        viewportSize: CGSize? = nil,
        protectedCaret: CGRect? = nil,
        anchorCellHeight: CGFloat? = nil,
        @ViewBuilder content: @escaping (AnchoredOverlayPlacement) -> Content
    ) -> some View {
        AnchoredEditorOverlay(
            anchorRow: row,
            anchorCol: col,
            cellWidth: geometry.cellWidth,
            cellHeight: anchorCellHeight ?? geometry.cellHeight,
            viewportHeight: viewportSize?.height ?? viewportHeight,
            viewportWidth: viewportSize?.width ?? geometry.viewportWidth,
            gutterPad: anchoredOverlayGutterPad(col: col),
            desiredMaxHeight: maxHeight,
            preferredSide: preferredSide,
            gap: gap,
            protectedCaret: protectedCaret,
            content: content
        )
    }

    private func anchoredOverlayGutterPad(col: Int) -> CGFloat {
        if geometry.gutterCol > 0 {
            return col >= geometry.gutterCol ? geometry.gutterLeftMargin + geometry.gutterRightGap : geometry.gutterLeftMargin
        }

        return 0
    }
}

private struct AnchoredEditorOverlay<Content: View>: View {
    let anchorRow: Int
    let anchorCol: Int
    let cellWidth: CGFloat
    let cellHeight: CGFloat
    let viewportHeight: CGFloat
    let viewportWidth: CGFloat
    let gutterPad: CGFloat
    let desiredMaxHeight: CGFloat
    let preferredSide: AnchoredOverlaySide
    let gap: CGFloat
    let bottomInset: CGFloat
    let protectedCaret: CGRect?
    let content: (AnchoredOverlayPlacement) -> Content

    @State private var measuredHeight: CGFloat = 0
    @State private var measuredWidth: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        anchorRow: Int,
        anchorCol: Int,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        viewportHeight: CGFloat,
        viewportWidth: CGFloat,
        gutterPad: CGFloat,
        desiredMaxHeight: CGFloat,
        preferredSide: AnchoredOverlaySide,
        gap: CGFloat,
        bottomInset: CGFloat = 8,
        protectedCaret: CGRect? = nil,
        @ViewBuilder content: @escaping (AnchoredOverlayPlacement) -> Content
    ) {
        self.anchorRow = anchorRow
        self.anchorCol = anchorCol
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.viewportHeight = viewportHeight
        self.viewportWidth = viewportWidth
        self.gutterPad = gutterPad
        self.desiredMaxHeight = desiredMaxHeight
        self.preferredSide = preferredSide
        self.gap = gap
        self.bottomInset = bottomInset
        self.protectedCaret = protectedCaret
        self.content = content
    }

    private var placement: AnchoredOverlayPlacement {
        AnchoredOverlayPlacement.resolve(anchorRow: anchorRow, cellHeight: cellHeight, measuredHeight: measuredHeight, viewportHeight: viewportHeight, desiredMaxHeight: desiredMaxHeight, preferredSide: preferredSide, gap: gap, bottomInset: bottomInset, protectedCaret: protectedCaret)
    }

    private var offsetX: CGFloat {
        AnchoredOverlayPlacement.offsetX(anchorCol: anchorCol, cellWidth: cellWidth, measuredWidth: measuredWidth, viewportWidth: viewportWidth, gutterPad: gutterPad)
    }

    var body: some View {
        let placement = placement
        content(placement)
            .environment(\.anchoredOverlayContext, AnchoredOverlayContext(side: placement.side, maxHeight: placement.maxHeight))
            .frame(maxHeight: placement.maxHeight, alignment: .topLeading)
            .background(
                GeometryReader { geo in
                    Color.clear
                        .preference(key: AnchoredOverlayHeightKey.self, value: geo.size.height)
                        .preference(key: AnchoredOverlayWidthKey.self, value: geo.size.width)
                }
            )
            .onPreferenceChange(AnchoredOverlayHeightKey.self) { measuredHeight = $0 }
            .onPreferenceChange(AnchoredOverlayWidthKey.self) { measuredWidth = $0 }
            .offset(x: offsetX, y: placement.offsetY)
            .transition(transition(for: placement.side))
    }

    private func transition(for side: AnchoredOverlaySide) -> AnyTransition {
        if reduceMotion {
            return .identity
        }

        let anchor: UnitPoint = side == .above ? .bottomLeading : .topLeading
        let motionY: CGFloat = side == .above ? 6 : -6

        return .asymmetric(
            insertion: .opacity
                .combined(with: .scale(scale: 0.985, anchor: anchor))
                .combined(with: .offset(x: 0, y: motionY))
                .animation(.easeOut(duration: 0.14)),
            removal: .opacity.animation(.easeIn(duration: 0.08))
        )
    }
}

private struct AnchoredOverlayHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct AnchoredOverlayWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Transparent AppKit hit region that preserves standard title-bar interactions for the custom toolbar.
private struct TitleBarDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        TitleBarDragNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class TitleBarDragNSView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            performSystemDoubleClickAction()
            return
        }

        super.mouseDown(with: event)
    }

    private func performSystemDoubleClickAction() {
        let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick")?.lowercased()
        switch action {
        case "minimize":
            window?.performMiniaturize(nil)
        case "none":
            return
        default:
            window?.performZoom(nil)
        }
    }
}

/// What the title bar shows after the traffic lights: the wordmark at the leading edge and the title centred on the window.
struct TitleBarContent: View {
    let focusedFile: GUIFileIdentity?
    /// The window's semantic title, shown when no file has focus.
    let semanticTitle: String?
    let theme: ThemeColors
    /// Where the wordmark starts: after the traffic lights, or at the leading edge in full screen.
    let leadingInset: CGFloat

    var body: some View {
        ZStack {
            TitleBarWordmark()
                .padding(.leading, leadingInset)
                .frame(maxWidth: .infinity, alignment: .leading)

            title
                // The same inset on both sides keeps the title centred on the window and clear of the wordmark.
                .padding(.horizontal, leadingInset + TitleBarMetrics.wordmarkWidth + Spacing.lg)
        }
        // Clicks and double-clicks reach the drag region underneath, as on the native title bar.
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var title: some View {
        if let focusedFile {
            FocusedFileTitleView(identity: focusedFile, theme: theme)
        } else if let semanticTitle {
            Text(verbatim: semanticTitle)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("workspace-semantic-title")
        }
    }
}

/// The focused file's basename, then its project-relative directory in the secondary colour.
private struct FocusedFileTitleView: View {
    let identity: GUIFileIdentity
    let theme: ThemeColors

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(verbatim: identity.basename)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.roleColor(.text))
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .anatomyPart("titleBar.basename", text: identity.basename, font: .body)

            let directory = identity.displayDirectory
            if !directory.isEmpty {
                Text(verbatim: directory)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.roleColor(.textMuted))
                    .lineLimit(1)
                    .truncationMode(.head)
                    .anatomyPart("titleBar.directory", text: directory, font: .body)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(identity.accessibilityName)
        .accessibilityIdentifier("workspace-focused-file")
    }
}

/// ContentView observes AppState and switches from a placeholder to the
/// editor surface once the AppDelegate finishes initialization.
///
/// Layout hierarchy:
///   ZStack {
///     VStack { unifiedToolbar, HStack { sidebarBody, editorBody }, statusBar }
///     windowOverlays
///   }
///
/// The title bar is a single row spanning the full window width: the traffic lights, the wordmark and the centred focused-file title.
/// The active sidebar's header sits at the top of the sidebar column, below it.
public struct ContentView<EditorSurface: View>: View {
    let gui: GUIState
    let encoderProvider: () -> OutboundActionEncoding?
    var encoder: OutboundActionEncoding? { encoderProvider() }
    var sendAction: ViewActionHandler<OutboundAction>? {
        guard let encoder else { return nil }
        return { action in
            encoder.send(action)
        }
    }
    private func translatedAction<Action: Sendable>(_ translate: @escaping @Sendable (Action) -> OutboundAction) -> ViewActionHandler<Action>? {
        guard let sendAction else { return nil }
        return { action in
            sendAction(translate(action))
        }
    }
    /// Editor geometry read just-in-time inside the body. This is a closure (not
    /// a stored value) so each read reflects the live editor metrics: a value
    /// computed in MingaApp's body would go stale because MingaApp under-renders
    /// relative to ContentView.
    let editorGeometry: () -> EditorGeometry
    /// Window chrome. A plain value is safe: its inputs are `@Observable` on
    /// AppState, so it stays fresh across ContentView body re-evaluations.
    let chrome: WindowChrome
    /// Called when the agent chat visibility changes so the app can hide/show the
    /// Metal editor NSView layer underneath the SwiftUI chat overlay.
    let onAgentChatVisibleChange: (Bool) -> Void
    private let sendPickerKey: (@MainActor (UInt32, UInt8) -> Void)?
    @ViewBuilder let makeEditorSurface: () -> EditorSurface

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    @State private var rightPaneHeight: CGFloat = 600
    @State private var workspaceWidth: CGFloat = 800
    @State private var sidebarWidth: CGFloat = SidebarSizing.defaultWidth
    @Namespace private var frontendExtensionNamespace

    let frameProbe: ContentViewFrameProbe?

    public init(
        gui: GUIState,
        encoder: @escaping () -> OutboundActionEncoding?,
        editorGeometry: @escaping () -> EditorGeometry,
        chrome: WindowChrome,
        onAgentChatVisibleChange: @escaping (Bool) -> Void,
        sendPickerKey: (@MainActor (UInt32, UInt8) -> Void)? = nil,
        @ViewBuilder makeEditorSurface: @escaping () -> EditorSurface
    ) {
        self.gui = gui
        self.encoderProvider = encoder
        self.editorGeometry = editorGeometry
        self.chrome = chrome
        self.onAgentChatVisibleChange = onAgentChatVisibleChange
        self.sendPickerKey = sendPickerKey
        self.makeEditorSurface = makeEditorSurface
        frameProbe = nil
    }

    init(
        gui: GUIState,
        encoder: @escaping () -> OutboundActionEncoding?,
        editorGeometry: @escaping () -> EditorGeometry,
        chrome: WindowChrome,
        onAgentChatVisibleChange: @escaping (Bool) -> Void,
        frameProbe: ContentViewFrameProbe,
        @ViewBuilder makeEditorSurface: @escaping () -> EditorSurface
    ) {
        self.gui = gui
        self.encoderProvider = encoder
        self.editorGeometry = editorGeometry
        self.chrome = chrome
        self.onAgentChatVisibleChange = onAgentChatVisibleChange
        self.sendPickerKey = nil
        self.makeEditorSurface = makeEditorSurface
        self.frameProbe = frameProbe
    }

    @ViewBuilder
    private func frameProbeView(_ point: ContentViewFrameProbePoint, value: String, stateObject: AnyObject) -> some View {
        if let frameProbe {
            frameProbe.makeView(point, value, stateObject)
        }
    }

    private func notificationCenterBottomInset(_ input: WindowOverlayHostInput) -> CGFloat {
        let statusBarHeight: CGFloat = 24
        let panelHeight: CGFloat

        if let drawer = input.outputDrawerState.presentation {
            panelHeight = OutputDrawerView.height(percent: drawer.heightPercent, available: rightPaneHeight)
        } else {
            panelHeight = 0
        }

        return statusBarHeight + panelHeight + 18
    }

    public var body: some View {
        let metrics = gui.presentationMetrics
        let shellInput = gui.shellInput
        let editorInput = gui.editorInput
        let editorOverlayInput = gui.editorOverlayInput
        let windowOverlayInput = gui.windowOverlayInput
        let focusedFile = gui.focusedFileIdentity

        return ZStack {
            ShellFramePresentationHost(metrics: metrics) {
                VStack(spacing: 0) {
                    UnifiedToolbarHost(input: shellInput) { input in
                        unifiedToolbar(input, focusedFile: focusedFile)
                    }
                    SidebarSplitLayout(contentMinimum: SidebarSizing.contentMinWidth) {
                        SidebarHost(input: shellInput) { input in
                            sidebarBody(input)
                                .onAppear { applyActiveSidebarPreferredWidth(input) }
                                .onChange(of: input.sidebarHostState.activeSidebar) { _, _ in
                                    applyActiveSidebarPreferredWidth(input)
                                }
                        }
                        // The sidebar's resize handle straddles the boundary, so the sidebar draws and hit tests above the content column.
                        .zIndex(1)
                        EditorColumnHost(input: shellInput) { input in
                            editorBody(
                                input,
                                editorInput: editorInput,
                                editorOverlayInput: editorOverlayInput,
                                metrics: metrics
                            )
                        }
                    }
                    StatusBarHost(input: shellInput) { input in
                        statusBar(input)
                    }
                }
            }
            WindowOverlayHost(input: windowOverlayInput, metrics: metrics) { input in
                ZStack {
                    frontendExtensionRuntimeLayer(input)
                    windowOverlays(input)
                }
            }
        }
        .overlayPreferenceValue(ActMenuEditorBoundsKey.self) { editorBounds in
            if !windowOverlayInput.protocolErrorState.isPresented {
                ActMenuOverlay(
                    state: gui.actMenuState, editorBounds: editorBounds, editorGeometry: editorGeometry,
                    sendAction: translatedAction { (action: ActMenuOverlay.Action) in
                        .actMenuAction(offerID: action.offerID, actionID: action.actionID,
                                       targetVisible: action.targetVisible)
                    }
                )
                .environment(\.themeColors, windowOverlayInput.currentTheme)
                .frameNativeDrawProbe(domain: .windowOverlay, metrics: metrics)
            }
        }
        .navigationTitle(focusedFile?.accessibilityName ?? chrome.title)
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(chrome.backgroundIsDark ? .dark : .light)
    }

    private func applyActiveSidebarPreferredWidth(_ input: ShellHostInput) {
        sidebarWidth = SidebarSizing.widthByApplyingPreferred(
            for: input.sidebarHostState.activeSidebar,
            currentWidth: sidebarWidth
        )
    }

    // MARK: - Title Bar

    /// Traffic lights, the wordmark, and the centred focused-file title (docs/design/surfaces.md, "Title bar"). Nothing else.
    @ViewBuilder
    private func unifiedToolbar(_ input: ShellHostInput, focusedFile: GUIFileIdentity?) -> some View {
        let theme = input.currentTheme
        TitleBarContent(
            focusedFile: focusedFile,
            semanticTitle: chrome.title == "Minga" ? nil : chrome.title,
            theme: theme,
            leadingInset: chrome.titleBarLeadingInset
        )
        .frame(maxWidth: .infinity)
        .frame(height: chrome.titleBarHeight)
        .offset(y: chrome.titleBarCenterY - chrome.titleBarHeight / 2)
        .background {
            ZStack {
                theme.roleColor(.surfaceBar)
                TitleBarDragRegion()
                    .accessibilityHidden(true)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(theme.tabSeparatorFg.opacity(0.3))
                .frame(height: 1)
                .allowsHitTesting(false)
        }
        .background {
            if let frameProbe {
                MenuFrameProbe(state: gui.menuBarState, probe: frameProbe)
            }
        }
    }

    // MARK: - Sidebar Body

    private func sidebarBody(_ input: ShellHostInput) -> some View {
        // Keep a leading layout subview even when its width is zero, so the editor keeps its identity.
        HStack(spacing: 0) {
            if let activeSidebar = input.sidebarHostState.activeSidebar {
                SidebarContainer(
                    input: input,
                    activeSidebar: activeSidebar,
                    sendAction: translatedAction(FrontendActionComposition.outbound),
                    sidebarWidth: $sidebarWidth,
                    frameProbe: frameProbe
                )
            }
        }
    }


    // MARK: - Editor Body


    private func editorBody(
        _ input: ShellHostInput,
        editorInput: EditorHostInput,
        editorOverlayInput: EditorOverlayHostInput,
        metrics: GUIFramePresentationMetrics
    ) -> some View {
        VStack(spacing: 0) {
            if input.searchState.visible {
                SearchToolbar(
                    searchState: input.searchState,
                    sendAction: translatedAction(FrontendActionComposition.outbound)
                )
                .transition(
                    reduceMotion
                        ? .opacity.animation(.easeInOut(duration: 0.1))
                        : .move(edge: .top)
                            .combined(with: .opacity)
                            .animation(.easeInOut(duration: 0.15))
                )
            }

            HStack(spacing: 0) {
                EditorSurfaceHost(input: editorInput) { focusedInput in
                    editorSurface(
                        focusedInput,
                        overlayInput: editorOverlayInput,
                        metrics: metrics,
                        tasksFocused: !input.pickerState.switcherVisible && input.tasksDrawerState.visible && input.tasksDrawerState.drawer.focused
                    )
                }

                extensionRightPanels(input)
            }
            .onChange(of: input.agentChatState.visible) { _, visible in
                onAgentChatVisibleChange(visible)
            }

            EditTimelineView(
                state: input.editTimelineState,
                sendAction: translatedAction(FrontendActionComposition.outbound)
            )

            if input.pickerState.switcherVisible {
                PickerOverlay(
                    state: input.pickerState,
                    sendAction: translatedAction(FrontendActionComposition.outbound),
                    sendKey: sendPickerKey,
                    drawerAvailableHeight: rightPaneHeight
                )
            } else {
                if input.tasksDrawerState.visible {
                    TasksDrawerView(
                        state: input.tasksDrawerState,
                        sendAction: translatedAction(FrontendActionComposition.outbound),
                        availableHeight: rightPaneHeight
                    )
                }

                if input.diagnosticsDrawerState.drawer.offer != 0 {
                    DiagnosticsDrawerView(
                        state: input.diagnosticsDrawerState,
                        sendAction: translatedAction(FrontendActionComposition.outbound),
                        availableHeight: rightPaneHeight
                    )
                }

                if input.quickfixDrawerState.drawer.offer != 0 {
                    QuickfixDrawerView(
                        state: input.quickfixDrawerState,
                        sendAction: translatedAction(FrontendActionComposition.outbound),
                        availableHeight: rightPaneHeight
                    )
                }

                if input.outputDrawerState.presentation != nil {
                    OutputDrawerView(
                        state: input.outputDrawerState,
                        sendAction: translatedAction(FrontendActionComposition.outbound),
                        availableHeight: rightPaneHeight
                    )
                }
            }

            extensionBottomPanels(input)

            if input.minibufferState.visible {
                MinibufferView(
                    state: input.minibufferState,
                    sendAction: translatedAction(FrontendActionComposition.outbound)
                )
                .transition(
                    reduceMotion
                        ? .opacity.animation(.easeInOut(duration: 0.1))
                        : .move(edge: .bottom)
                            .combined(with: .opacity)
                            .animation(.easeInOut(duration: 0.15))
                )
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .preference(key: PaneHeightKey.self, value: geo.size.height)
                    .preference(key: PaneWidthKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(PaneHeightKey.self) { height in
            rightPaneHeight = height
        }
        .onPreferenceChange(PaneWidthKey.self) { width in
            workspaceWidth = width
        }
    }

    // MARK: - Editor Surface (Metal + editor-local overlays)

    private func editorSurface(
        _ input: EditorHostInput,
        overlayInput: EditorOverlayHostInput,
        metrics: GUIFramePresentationMetrics,
        tasksFocused: Bool
    ) -> some View {
        let geo = editorGeometry()
        return ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                // The Metal surface is unconditional so its AppKit and resident identity survives.
                makeEditorSurface()
                    .anchorPreference(key: ActMenuEditorBoundsKey.self, value: .bounds) { $0 }
                    // A presentation tint only: the resident Metal view, cursor and mouse mapping stay intact.
                    .overlay {
                        if tasksFocused {
                            input.currentTheme.editorBg.opacity(0.3)
                                .anatomyPart("editor.tasksDimming")
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }

                ForEach(input.taskReviewPaneState.panes) { pane in
                    if let rect = pane.content.paneGeometry?.totalRect {
                        let owner = gui.focusOwnerState.decodedOwner
                        TaskReviewPaneView(
                            pane: pane, state: input.taskReviewPaneState,
                            focused: owner?.surface == 0 && owner?.windowID == UInt32(pane.id),
                            theme: input.currentTheme,
                            sendAction: translatedAction { (action: TaskReviewPaneView.Action) in
                                switch action {
                                case .intent(let windowID, let generation, let offer, let intent):
                                    .taskReviewAction(windowID: windowID, generation: generation, offer: offer, intent: intent)
                                case .scroll(let windowID, let rows):
                                    .scrollBatch(windowID: windowID, deltaLines: rows, direction: rows > 0 ? 0 : 1)
                                }
                            }
                        )
                        .frame(width: CGFloat(rect.width) * geo.cellWidth, height: CGFloat(rect.height) * geo.cellHeight)
                        .clipped()
                        .offset(x: CGFloat(rect.col) * geo.cellWidth, y: CGFloat(rect.row) * geo.cellHeight)
                    }
                }

                if input.agentChatState.visible, let rect = input.agentChatState.conversationRect {
                    agentConversationSurface(input, rect: rect, geometry: geo)
                }

                if input.emptyStateState.visible {
                    EmptyStateView(
                        state: input.emptyStateState,
                        sendAction: translatedAction(FrontendActionComposition.outbound)
                    )
                    .background {
                        frameProbeView(
                            .editor,
                            value: input.emptyStateState.sections.flatMap(\.items).map(\.label).joined(separator: ","),
                            stateObject: input.emptyStateState
                        )
                    }
                }
            }
            .accessibilityHidden(input.agentHelpState.visible)
            .allowsHitTesting(!input.agentHelpState.visible)

            if input.agentHelpState.visible {
                AgentHelpView(
                    state: input.agentHelpState,
                    sendAction: translatedAction(FrontendActionComposition.outbound)
                )
            }

            EditorOverlayHost(
                input: overlayInput,
                metrics: metrics,
                geometry: geo,
                viewportHeight: rightPaneHeight,
                sendAction: translatedAction { (action: EditorOverlayAction) in
                    switch action {
                    case .openHover(let offer, let action): .hoverOpen(offer: offer, action: action)
                    case .focusHover(let offer): .hoverFocus(offer: offer)
                    case .selectCompletion(let generation, let itemID): .semanticItemActivate(surface: .completion, intent: 1, generation: generation, itemID: Data(itemID.utf8))
                    }
                },
                frameProbe: frameProbe
            ) {
                extensionOverlayLayer(overlayInput)
            }
        }
    }
    private func agentConversationSurface(_ input: EditorHostInput, rect: GUICellRect, geometry: EditorGeometry) -> some View {
        let peek = input.subagentPeekState
        let pane = peek.metadata.pane
        let pitch = geometry.cellHeight
        return GeometryReader { viewport in
            let outsets = geometry.conversationHeaderOutsets(
                for: rect, viewportWidth: viewport.size.width, displayScale: displayScale
            )
            ZStack(alignment: .topLeading) {
                AgentChatView(
                    state: input.agentChatState,
                    queueState: input.agentQueueState,
                    peekState: peek,
                    isInsertMode: input.agentChatState.isPromptInsertMode,
                    sendAction: translatedAction(FrontendActionComposition.outbound)
                )
                .frame(
                    width: CGFloat(rect.width) * geometry.cellWidth,
                    height: CGFloat(rect.height) * pitch
                )
                .clipped()
                // Extend only the header paint, after clipping the cell-sized conversation.
                .overlayPreferenceValue(AgentChatHeaderBoundsKey.self) { bounds in
                    if let bounds, outsets.left > 0 || outsets.right > 0 {
                        GeometryReader { proxy in
                            let header = proxy[bounds]
                            ZStack(alignment: .topLeading) {
                                if outsets.left > 0 {
                                    AgentChatHeaderView.Surface()
                                        .frame(width: outsets.left, height: header.height)
                                        .offset(x: header.minX, y: header.minY)
                                }
                                if outsets.right > 0 {
                                    AgentChatHeaderView.Surface()
                                        .frame(width: outsets.right, height: header.height)
                                        .offset(x: outsets.left + header.maxX, y: header.minY)
                                }
                            }
                            .frame(width: proxy.size.width + outsets.left + outsets.right, height: proxy.size.height, alignment: .topLeading)
                            .clipped()
                            .offset(x: -outsets.left)
                        }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .offset(
                    x: CGFloat(rect.col) * geometry.cellWidth,
                    y: CGFloat(rect.row) * pitch
                )

                if let pane {
                    SubagentPeekView(pane: pane, transcript: peek.transcript, sendAction: translatedAction(FrontendActionComposition.outbound))
                        .frame(
                            width: CGFloat(pane.peekRect.width) * geometry.cellWidth,
                            height: CGFloat(pane.peekRect.height) * pitch
                        )
                        .clipped()
                        .offset(x: CGFloat(pane.peekRect.col) * geometry.cellWidth, y: CGFloat(pane.peekRect.row) * pitch)
                }
            }
        }
    }


    /// Origin (in points) of a window's text rect on the editor surface, matching the
    /// Metal renderer's per-window text origin: `textCol * cellW + gutterPad - scrollLeft *
    /// cellW` horizontally and `textRow * cellH` vertically. Overlay row/col are
    /// window-local text coordinates, so an entry then lands at `origin + col*cellW`.
    nonisolated static func overlayContentOrigin(
        textCol: UInt16,
        textRow: UInt16,
        scrollLeft: UInt16,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        gutterPad: CGFloat
    ) -> CGPoint {
        CGPoint(
            x: CGFloat(textCol) * cellWidth + gutterPad - CGFloat(scrollLeft) * cellWidth,
            y: CGFloat(textRow) * cellHeight
        )
    }

    /// Editor-surface overlays contributed by extensions (gui_extension_overlay, 0x9C).
    /// Overlay row/col are window-local text coordinates, so each window's origin is derived
    /// from that window's retained pane geometry (`textRect`) and horizontal scroll
    /// (`scrollLeft`), which is how the Metal renderer positions the window's text. This
    /// keeps overlays aligned in split panes and under horizontal scroll. Falls back to the
    /// active window's gutter column when pane geometry has not been retained yet.
    @ViewBuilder
    private func extensionOverlayLayer(_ input: EditorOverlayHostInput) -> some View {
        if !input.extensionOverlayState.entries.isEmpty {
            let geo = editorGeometry()
            let cw = geo.cellWidth
            let ch = geo.cellHeight
            let frameGutterCols = UInt16(geo.gutterCol)
            let gutterPad: CGFloat = frameGutterCols > 0
                ? geo.gutterLeftMargin + geo.gutterRightGap
                : 0

            ForEach(input.extensionOverlayState.windowIDs, id: \.self) { wid in
                let content = input.windowContent(for: wid)
                let geometry = content?.paneGeometry
                let scrollLeft = content?.scrollLeft ?? 0
                let origin = Self.overlayContentOrigin(
                    textCol: geometry?.textRect.col ?? frameGutterCols,
                    textRow: geometry?.textRect.row ?? 0,
                    scrollLeft: scrollLeft,
                    cellWidth: cw,
                    cellHeight: ch,
                    gutterPad: gutterPad
                )

                ExtensionOverlayView(
                    overlayState: input.extensionOverlayState,
                    windowID: wid,
                    cellWidth: cw,
                    cellHeight: ch,
                    contentOrigin: origin,
                    firstColumn: scrollLeft,
                    columnCount: geometry?.textRect.width ?? 0,
                    rowCount: geometry?.textRect.height ?? 0
                )
                .background {
                    frameProbeView(
                        .extensionOverlay,
                        value: input.extensionOverlayState.entries.map(\.content).joined(separator: ","),
                        stateObject: input.extensionOverlayState
                    )
                }
            }
        }
    }

    // MARK: - Extension Panels (gui_extension_panel, 0x9D)

    /// One extension panel rendered as a themed card.
    @ViewBuilder
    private func extensionPanelCard(
        _ panel: Wire.ExtensionPanelEntry,
        theme: ThemeColors
    ) -> some View {
        ExtensionPanelView(panel: panel)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.treeBg)
    }

    /// Resolves an extension panel's requested cross-axis size (`sizeType`/`sizeValue`)
    /// to points. `sizeType` 0 = percent of `basis`; 1 = lines/columns (× `cellExtent`).
    /// Clamped to `[minimum, basis * 0.8]` so a panel can neither vanish nor crowd out
    /// the editor.
    nonisolated static func panelCrossSize(
        sizeType: UInt8,
        sizeValue: UInt8,
        cellExtent: CGFloat,
        basis: CGFloat,
        minimum: CGFloat
    ) -> CGFloat {
        let requested: CGFloat = sizeType == 0
            ? basis * CGFloat(sizeValue) / 100
            : CGFloat(sizeValue) * cellExtent
        return min(max(requested, minimum), basis * 0.8)
    }

    private func panelCrossSize(
        _ panel: Wire.ExtensionPanelEntry,
        cellExtent: CGFloat,
        basis: CGFloat,
        minimum: CGFloat
    ) -> CGFloat {
        Self.panelCrossSize(
            sizeType: panel.sizeType,
            sizeValue: panel.sizeValue,
            cellExtent: cellExtent,
            basis: basis,
            minimum: minimum
        )
    }

    /// Right-docked extension panels (position 1), shown as a sidebar column sized to
    /// the widest panel's requested size.
    @ViewBuilder
    private func extensionRightPanels(_ input: ShellHostInput) -> some View {
        let panels = input.extensionPanelState.panels(forPosition: 1)
        let theme = input.currentTheme
        if !panels.isEmpty {
            let cw = editorGeometry().cellWidth
            let basis = workspaceWidth
            let width = panels
                .map { panelCrossSize($0, cellExtent: cw, basis: basis, minimum: 160) }
                .max() ?? 280

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(panels) { panel in
                        extensionPanelCard(panel, theme: theme)
                        Divider()
                    }
                }
            }
            .frame(width: width)
            .background(theme.treeBg)
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(theme.treeSeparatorFg.opacity(0.4))
                    .frame(width: 1)
            }
        }
    }

    /// Bottom-docked extension panels (position 0), shown above the status bar, sized to
    /// the tallest panel's requested size.
    @ViewBuilder
    private func extensionBottomPanels(_ input: ShellHostInput) -> some View {
        let panels = input.extensionPanelState.panels(forPosition: 0)
        let theme = input.currentTheme
        if !panels.isEmpty {
            let ch = editorGeometry().cellHeight
            let height = panels
                .map { panelCrossSize($0, cellExtent: ch, basis: rightPaneHeight, minimum: 80) }
                .max() ?? (rightPaneHeight * 0.4)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach(panels) { panel in
                        extensionPanelCard(panel, theme: theme)
                    }
                }
            }
            .frame(maxHeight: height)
            .background(theme.treeBg)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(theme.treeSeparatorFg.opacity(0.4))
                    .frame(height: 1)
            }
        }
    }

    /// Floating extension panels (position 2), centered over the workspace.
    @ViewBuilder
    private func extensionFloatPanels(_ input: WindowOverlayHostInput) -> some View {
        let panels = input.extensionPanelState.panels(forPosition: 2)
        let theme = input.currentTheme
        if !panels.isEmpty {
            VStack(spacing: 12) {
                ForEach(panels) { panel in
                    extensionPanelCard(panel, theme: theme)
                        .frame(maxWidth: 500)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(theme.treeSeparatorFg.opacity(0.4))
                        )
                        .shadow(radius: 12)
                }
            }
        }
    }

    // MARK: - Status Bar (full window width)

    private func statusBar(_ input: ShellHostInput) -> some View {
        StatusBarView(
            state: input.statusBarState,
            feedbackState: input.feedbackState,
            sendAction: translatedAction(FrontendActionComposition.outbound)
        )
    }

    // MARK: - Frontend Extension Runtime

    @ViewBuilder
    private func frontendExtensionRuntimeLayer(_ input: WindowOverlayHostInput) -> some View {
        let context = FrontendExtensionViewContext(
            theme: input.currentTheme,
            sendAction: translatedAction(FrontendActionComposition.outbound),
            namespace: frontendExtensionNamespace
        )
        ForEach(input.frontendExtensions.activeExtensionIDs, id: \.self) { extensionID in
            if let view = input.frontendExtensions.view(for: extensionID, context: context) {
                view
            }
        }
    }

    // MARK: - Window Overlays (floating UI on top of everything)

    @ViewBuilder
    private func windowOverlays(_ input: WindowOverlayHostInput) -> some View {

        PickerOverlay(
            state: input.pickerState,
            sendAction: translatedAction(FrontendActionComposition.outbound),
            sendKey: sendPickerKey
        )
        .padding(.top, chrome.titleBarHeight)
        .background {
            frameProbeView(
                .windowOverlay,
                value: input.pickerState.items.map(\.label).joined(separator: ","),
                stateObject: input.pickerState
            )
        }

        // Which-key sits above the modeline, md from the window edges (anatomy.md), never over it. It paints above
        // the picker: the mode pill opens a picker's own keys over it.
        VStack {
            Spacer()
            HStack {
                Spacer(minLength: Spacing.md)
                WhichKeyOverlay(state: input.whichKeyState, sendAction: translatedAction(FrontendActionComposition.outbound))
                Spacer(minLength: Spacing.md)
            }
            .padding(.bottom, StatusBarView.height + Spacing.md)
        }

        if input.floatPopupState.content != nil {
            let geo = editorGeometry()
            FloatPopupOverlay(
                state: input.floatPopupState,
                cellWidth: geo.cellWidth,
                cellHeight: geo.cellHeight
            )
        }

        extensionFloatPanels(input)

        NotificationCenterView(
            state: input.notificationCenterState,
            sendAction: translatedAction(FrontendActionComposition.outbound),
            bottomInset: notificationCenterBottomInset(input)
        )

        LatencyHUDOverlay(state: input.latencyHUDState)

        ResyncOverlay(
            state: input.resyncState,
            onRetry: { lastGoodFrameSeq, generation in
                encoder?.send(.requestKeyframe(lastGoodFrameSequence: lastGoodFrameSeq, generation: generation))
            }
        )

        if input.protocolErrorState.isPresented {
            ProtocolErrorOverlay(state: input.protocolErrorState)
        }
    }
}

// MARK: - Canvas preview

/// Builds a fully-populated `GUIState` for the canvas shell preview. No `AppState`,
/// no `EditorNSView`, and no Metal are involved: `ContentView` renders entirely
/// from injected `MingaUI` values, so the whole shell lays out in Xcode's canvas
/// with a placeholder rect where the Metal editor surface would be.
private func fullShellPreviewGUI() -> GUIState {
    let gui = GUIState()
    PreviewFixtures.applyPreviewTheme(to: gui.themeColors)
    PreviewFixtures.populateFileTree(gui.fileTreeState)
    PreviewFixtures.populateGitStatus(gui.gitStatusState)
    gui.statusBarState.update(from: PreviewFixtures.statusBarUpdate(agentVisible: false))
    // Mark the file-tree sidebar visible + active so the shell shows the sidebar.
    gui.fileTreeState.visible = true
    gui.sidebarHostState.update(
        activeId: "file_tree",
        sidebars: [
            Wire.SidebarMetadata(
                id: "file_tree",
                displayName: "File Tree",
                semanticKind: "file_tree",
                icon: "folder",
                order: 10,
                visible: true,
                focused: true,
                preferredWidth: 30,
                badgeCount: nil
            )
        ]
    )
    return gui
}

#Preview("Full Shell", traits: .mingaChrome) {
    ContentView(
        gui: fullShellPreviewGUI(),
        encoder: { ClosureOutboundActionEncoder { _ in .accepted } },
        editorGeometry: { .preview },
        chrome: .preview,
        onAgentChatVisibleChange: { _ in }
    ) {
        Color(red: 0.12, green: 0.12, blue: 0.14)
            .overlay(Text("editor surface").foregroundStyle(.secondary))
    }
    .frame(width: 1200, height: 800)
}
