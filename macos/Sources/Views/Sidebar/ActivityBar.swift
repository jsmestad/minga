/// Vertical activity bar for switching sidebar panels in the macOS GUI.
///
/// The activity bar is intentionally separate from `SidebarContainer`: it stays visible when the sidebar content is collapsed so users can reopen the last panel with a click.

import SwiftUI

/// Thin VS Code-style icon strip for sidebar panel discovery and switching.
public struct ActivityBar: View {
    public enum Action: Equatable, Sendable {
        case activate(sidebarID: String, kind: String, action: String)
    }

    public init(input: ShellHostInput, sidebarHostState: SidebarHostState, sendAction: ViewActionHandler<Action>?) {
        self.input = input
        self.sidebarHostState = sidebarHostState
        self.sendAction = sendAction
    }
    public let input: ShellHostInput
    public let sidebarHostState: SidebarHostState
    @Environment(\.themeColors) private var theme

    public let sendAction: ViewActionHandler<Action>?

    private let width: CGFloat = 32
    private let buttonSize: CGFloat = 28

    public var body: some View {
        VStack(spacing: Spacing.xs) {
            ForEach(sidebarHostState.visibleSidebars) { item in
                activityButton(for: item)
            }

            Spacer(minLength: 0)
        }
        .padding(.top, Spacing.sm)
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(theme.treeHeaderBg)
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(theme.treeSeparatorFg.opacity(0.45))
                .frame(width: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activity-bar")
    }

    @ViewBuilder
    private func activityButton(for item: SidebarItem) -> some View {
        let isActive = item.id == sidebarHostState.activeSidebar?.id
        let button = activityButtonBase(for: item, isActive: isActive)
        let spokenValue = accessibilityValue(for: item)

        if let spokenValue {
            if isActive {
                button
                    .accessibilityValue(spokenValue)
                    .accessibilityAddTraits(.isSelected)
            } else {
                button.accessibilityValue(spokenValue)
            }
        } else if isActive {
            button.accessibilityAddTraits(.isSelected)
        } else {
            button
        }
    }

    private func activityButtonBase(for item: SidebarItem, isActive: Bool) -> some View {
        return Button {
            sendAction?(.activate(sidebarID: item.id, kind: item.semanticKind.wireValue, action: isActive ? "toggle" : "activate"
            ))
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: item.icon.isEmpty ? item.semanticKind.fallbackIcon : item.icon)
                    .font(Typography.font(.toolbar, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isActive ? theme.accent : theme.treeFg.opacity(0.45))
                    .frame(width: buttonSize, height: buttonSize)

                if let badgeText = badgeText(for: item) {
                    Text(badgeText)
                        .font(Typography.font(.micro, weight: .bold))
                        .foregroundStyle(theme.modeNormalFg)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .padding(.horizontal, Spacing.xs)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Capsule().fill(theme.accent))
                        .offset(x: 3, y: -2)
                }
            }
            .frame(width: buttonSize, height: buttonSize)
            .background {
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(isActive ? theme.accent.opacity(0.14) : Color.clear)
            }
            .overlay(alignment: .leading) {
                if isActive {
                    Capsule()
                        .fill(theme.accent)
                        .frame(width: 3, height: 18)
                        .offset(x: -2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .help(item.displayName)
        .accessibilityLabel(item.displayName)
    }

    private func badgeText(for item: SidebarItem) -> String? {
        item.semanticKind.badgeText(
            metadataCount: item.badgeCount,
            gitStatusCount: input.gitStatusState.totalCount
        )
    }

    private func accessibilityValue(for item: SidebarItem) -> String? {
        guard item.semanticKind == .gitStatus, let count = item.badgeCount, count > 0 else { return nil }
        let countText = count > 99 ? "99+" : String(count)
        return count == 1 ? "1 changed file" : "\(countText) changed files"
    }
}

public struct PressableButtonStyle: ButtonStyle {
    public init() {}
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.1), value: configuration.isPressed)
    }
}
