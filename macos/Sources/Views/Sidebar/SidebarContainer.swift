/// Sidebar body container that renders the BEAM-active semantic sidebar.
///
/// The container owns the active sidebar's header, its body and the resize handle, so all panels share a single width. The header sits at the top of the sidebar column, below the title bar, which carries only the wordmark and the focused file (docs/design/surfaces.md). Dragging the resize handle persists across panel switches, matching Zed/VS Code behavior.
///
/// The resize handle takes no layout width: like the sash in VS Code and Zed it is an overlay that straddles the boundary between the sidebar and the content beside it, so the only thing between them is the handle's 1px separator line.

import SwiftUI

public enum SidebarSizing {
    public static let columnWidth: CGFloat = 8
    public static let defaultWidth: CGFloat = 240
    public static let minWidth: CGFloat = 180
    public static let baseMaxWidth: CGFloat = 360
    public static let maxExtraWidth: CGFloat = 144
    public static let hardMaxWidth: CGFloat = 560

    public static func preferredWidth(for item: SidebarItem?) -> CGFloat {
        guard let item else { return defaultWidth }
        return max(defaultWidth, CGFloat(item.preferredWidth) * columnWidth)
    }

    public static func maxWidth(for item: SidebarItem?) -> CGFloat {
        let preferred = preferredWidth(for: item)
        guard preferred > defaultWidth else { return baseMaxWidth }
        return min(max(baseMaxWidth, preferred + maxExtraWidth), hardMaxWidth)
    }

    public static func clamp(_ width: CGFloat, for item: SidebarItem?) -> CGFloat {
        min(max(width, minWidth), maxWidth(for: item))
    }

    public static func widthByApplyingPreferred(for item: SidebarItem?, currentWidth: CGFloat) -> CGFloat {
        clamp(max(currentWidth, preferredWidth(for: item)), for: item)
    }

    /// The saved width after a resize drag that started at `start`, the width on screen.
    /// In a narrow window `start` is below `preference`, and widening the drag cannot show more because the layout pins the width. So a drag that does not narrow the sidebar keeps the saved preference; only a drag that narrows it lowers the preference.
    public static func draggedWidth(start: CGFloat, preference: CGFloat, translation: CGFloat, for item: SidebarItem?) -> CGFloat {
        let proposed = clamp(start + translation, for: item)
        guard proposed >= start else { return proposed }
        return max(proposed, preference)
    }

    /// The width of the resize handle's hit target. The handle straddles the sidebar's trailing edge, half over the sidebar and half over the content beside it, and adds no width to the sidebar column.
    public static let resizeHandleWidth: CGFloat = 8

    /// The narrowest the sidebar is ever presented, below the 180 pt drag minimum.
    /// Its header still fits the project icon and overflow actions.
    public static let narrowMinWidth: CGFloat = 140

    /// The height of the sidebar's header row at the top of its column.
    public static let headerHeight: CGFloat = 30
    /// The header's leading inset, which matches the rows' leading edge below it.
    public static let headerLeadingInset: CGFloat = Spacing.lg

    /// The width the content beside the sidebar keeps before the sidebar narrows.
    /// 280 pt holds about 35 characters of 13 pt Agent transcript text after the card insets, which reads as prose rather than one word per line.
    public static let contentMinWidth: CGFloat = 280

    /// The presented width of the sidebar column: its ideal width when the window has room, otherwise narrower down to its minimum so the content keeps `contentMinimum`.
    nonisolated public static func presentedLeadingWidth(available: CGFloat, ideal: CGFloat, minimum: CGFloat, contentMinimum: CGFloat) -> CGFloat {
        let yielding = available - contentMinimum
        return min(ideal, max(minimum, yielding))
    }
}

public struct SidebarContainer: View {
    public enum Action: Equatable, Sendable {
        case fileTreeHeader(FileTreeHeaderView.Action)
        case fileTree(FileTreeView.Action)
        case gitStatus(GitStatusView.Action)
        case observatory(ObservatoryView.Action)
    }

    public init(input: ShellHostInput, activeSidebar: SidebarItem, sendAction: ViewActionHandler<Action>?, sidebarWidth: Binding<CGFloat>) {
        self.input = input
        self.activeSidebar = activeSidebar
        self.sendAction = sendAction
        self._sidebarWidth = sidebarWidth
        frameProbe = nil
    }

    init(input: ShellHostInput, activeSidebar: SidebarItem, sendAction: ViewActionHandler<Action>?, sidebarWidth: Binding<CGFloat>, frameProbe: ContentViewFrameProbe?) {
        self.input = input
        self.activeSidebar = activeSidebar
        self.sendAction = sendAction
        self._sidebarWidth = sidebarWidth
        self.frameProbe = frameProbe
    }

    public let input: ShellHostInput
    public let activeSidebar: SidebarItem
    @Environment(\.themeColors) private var theme

    public let sendAction: ViewActionHandler<Action>?
    @Binding public var sidebarWidth: CGFloat
    let frameProbe: ContentViewFrameProbe?

    @State private var isDraggingResize: Bool = false
    @State private var dragStartWidth: CGFloat = 0
    @State private var dragStartPreference: CGFloat = 0
    /// The width on screen, which is narrower than `sidebarWidth` in a narrow window. A drag starts from what the user sees.
    @State private var presentedWidth: CGFloat = SidebarSizing.defaultWidth

    public var body: some View {
        VStack(spacing: 0) {
            NativeSidebarHeader(
                input: input,
                item: activeSidebar,
                sendAction: sendAction,
                projectName: projectName,
                gitBranch: input.statusBarState.gitBranch,
                leadingPadding: SidebarSizing.headerLeadingInset
            )
            .frame(height: SidebarSizing.headerHeight)

            NativeSidebarBody(
                input: input,
                item: activeSidebar,
                sendAction: sendAction,
                frameProbe: frameProbe
            )
        }
        // Narrows below the user's width only when SidebarSplitLayout offers less; never wider.
        .frame(minWidth: SidebarSizing.narrowMinWidth, idealWidth: sidebarWidth, maxWidth: sidebarWidth)
        // The sidebar starts below the title bar; its paint must not extend into the window's top safe area.
        .background(theme.treeBg, ignoresSafeAreaEdges: [])
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            presentedWidth = width
        }
        // Straddles the boundary, so the content column must draw it above itself (see `zIndex` on the sidebar in ContentView).
        .overlay(alignment: .trailing) {
            resizeHandle
                .offset(x: SidebarSizing.resizeHandleWidth / 2)
        }
    }

    private var projectName: String {
        let root = input.fileTreeState.projectRoot
        return root.isEmpty ? "Minga" : (root as NSString).lastPathComponent
    }

    // MARK: - Resize handle

    /// An 8px hit target centred on the sidebar's trailing edge, drawing the 1px separator line on the sidebar's last column.
    @ViewBuilder
    private var resizeHandle: some View {
        Color.clear
            .frame(width: SidebarSizing.resizeHandleWidth)
            .overlay(alignment: .center) {
                Rectangle()
                    .fill(isDraggingResize ? theme.treeActiveFg.opacity(0.3) : theme.treeSeparatorFg.opacity(0.4))
                    .frame(width: 1)
                    .offset(x: -0.5)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if !isDraggingResize {
                            isDraggingResize = true
                            dragStartWidth = min(sidebarWidth, presentedWidth)
                            dragStartPreference = sidebarWidth
                        }
                        sidebarWidth = SidebarSizing.draggedWidth(
                            start: dragStartWidth,
                            preference: dragStartPreference,
                            translation: value.translation.width,
                            for: activeSidebar
                        )
                    }
                    .onEnded { _ in
                        isDraggingResize = false
                    }
            )
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .accessibilityLabel("Sidebar resize handle")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = 20
                switch direction {
                case .increment:
                    sidebarWidth = SidebarSizing.clamp(sidebarWidth + step, for: activeSidebar)
                case .decrement:
                    sidebarWidth = SidebarSizing.clamp(sidebarWidth - step, for: activeSidebar)
                @unknown default:
                    break
                }
            }
    }
}
