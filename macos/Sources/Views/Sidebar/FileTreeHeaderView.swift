/// File tree header view for the unified toolbar.
///
/// Shows the project name, git branch, and action buttons (new file,
/// new folder, refresh, collapse all). Rendered inside the shared toolbar row
/// so it shares the same background as the tab bar.

import SwiftUI

public struct FileTreeHeaderView: View {
    public enum Action: Equatable, Sendable {
        case newFile(generation: UInt32, parentID: String)
        case newFolder(generation: UInt32, parentID: String)
        case refresh
        case collapseAll
    }

    public init(fileTreeState: FileTreeState, sendAction: ViewActionHandler<Action>?, branchName: String, leadingPadding: CGFloat) {
        self.fileTreeState = fileTreeState
        self.sendAction = sendAction
        self.branchName = branchName
        self.leadingPadding = leadingPadding
    }
    public let fileTreeState: FileTreeState
    @Environment(\.themeColors) private var theme

    public let sendAction: ViewActionHandler<Action>?
    public let branchName: String
    public let leadingPadding: CGFloat

    @State private var isHovered = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var headerAnimationDuration: Double {
        reduceMotion ? 0 : 0.15
    }

    public var body: some View {
        // A narrow window presents the sidebar narrower (#3933). The row then drops the branch and moves New File into the overflow menu, and finally drops the project name, so every action stays reachable.
        // The full row qualifies whenever its labels can truncate to fit; the name-only row qualifies only when the whole name fits, so a name is never cut to one glyph.
        ViewThatFits(in: .horizontal) {
            headerRow(showSecondary: true, separateNewFile: true)
                .minimumAsIdealWidth()
            headerRow(showSecondary: false, separateNewFile: false)

            HStack(spacing: Spacing.xs) {
                projectIcon
                    .accessibilityLabel(projectName)

                hoverDimmed(overflowMenu(includesNewFile: true))
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.leading, leadingPadding)
        .padding(.trailing, Spacing.md)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabelText)
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeInOut(duration: headerAnimationDuration)) {
                    isHovered = hovering
                }
            }
        }
    }

    private func headerRow(showSecondary: Bool, separateNewFile: Bool) -> some View {
        HStack(spacing: Spacing.md) {
            projectContext
                .layoutPriority(2)
            if showSecondary {
                secondaryContext
            }

            hoverDimmed(
                Group {
                    if separateNewFile {
                        actionButtons
                    } else {
                        overflowMenu(includesNewFile: true)
                    }
                }
            )
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func hoverDimmed(_ content: some View) -> some View {
        content
            .opacity(isHovered ? 1.0 : 0.72)
            .animation(reduceMotion ? nil : .easeInOut(duration: headerAnimationDuration), value: isHovered)
    }

    private var projectIcon: some View {
        Text("\u{F0256}")
            .font(.custom("Symbols Nerd Font Mono", size: Typography.Step.body.rawValue))
            .foregroundStyle(theme.treeDirFg)
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var projectContext: some View {
        HStack(spacing: Spacing.sm) {
            projectIcon

            Text(projectName)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(theme.tabActiveFg)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var secondaryContext: some View {
        if !branchName.isEmpty {
            secondaryLabel(icon: "\u{E725}", label: branchName)
        } else if let stateLabel = treeStateLabel {
            secondaryLabel(icon: treeStateIcon, label: stateLabel)
        }
    }

    private func secondaryLabel(icon: String, label: String) -> some View {
        HStack(spacing: Spacing.xs) {
            if !icon.isEmpty {
                Text(icon)
                    .font(.custom("Symbols Nerd Font Mono", size: Typography.Step.small.rawValue))
                    .foregroundStyle(theme.treeDirFg.opacity(0.48))
                    .fixedSize(horizontal: true, vertical: false)
            }

            Text(label)
                .font(Typography.font(.small, weight: .regular))
                .foregroundStyle(theme.tabActiveFg.opacity(0.56))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var actionButtons: some View {
        let generation = fileTreeState.generation
        return HStack(spacing: 0) {
            headerButton(systemName: "doc.badge.plus", tooltip: "New File…") {
                sendAction?(.newFile(generation: generation, parentID: ""))
            }

            overflowMenu(includesNewFile: false)
        }
    }

    private func overflowMenu(includesNewFile: Bool) -> some View {
        let generation = fileTreeState.generation
        return Menu {
            if includesNewFile {
                Button("New File…") {
                    sendAction?(.newFile(generation: generation, parentID: ""))
                }
            }
            Button("New Folder…") {
                sendAction?(.newFolder(generation: generation, parentID: ""))
            }
            Button("Refresh") {
                sendAction?(.refresh)
            }
            Button("Collapse All") {
                sendAction?(.collapseAll)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(Typography.font(.small, weight: .medium))
                .foregroundStyle(theme.tabInactiveFg.opacity(0.55))
                .frame(width: 28, height: SidebarSizing.headerHeight)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 28)
        .help("More file tree actions")
        .accessibilityLabel("More file tree actions")
    }

    @ViewBuilder
    private func headerButton(systemName: String, tooltip: String, action: @escaping () -> Void) -> some View {
        SidebarHeaderButton(
            systemName: systemName,
            barFg: theme.tabInactiveFg,
            tooltip: tooltip,
            action: action
        )
    }

    public var accessibilityLabelText: String {
        if !branchName.isEmpty {
            return "File tree for \(projectName), branch \(branchName)"
        }
        if let treeStateLabel {
            return "File tree for \(projectName), \(treeStateLabel)"
        }
        return "File tree for \(projectName)"
    }

    private var projectName: String {
        if !fileTreeState.projectRoot.isEmpty {
            return (fileTreeState.projectRoot as NSString).lastPathComponent
        }
        return "Project"
    }

    private var treeStateLabel: String? {
        switch fileTreeState.treeState {
        case .loading: return "Loading"
        case .empty: return "Empty"
        case .error: return "Error"
        case .hidden, .ready: return nil
        }
    }

    private var treeStateIcon: String {
        switch fileTreeState.treeState {
        case .error: return "⚠"
        default: return ""
        }
    }
}
