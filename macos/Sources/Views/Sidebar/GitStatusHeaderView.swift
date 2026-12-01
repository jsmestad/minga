/// Git status header view for the unified toolbar.
///
/// Shows project name, branch name, and ahead/behind indicators. Rendered
/// inside the shared toolbar row so it shares the same background as the tab bar.

import SwiftUI

public struct GitStatusHeaderView: View {
    public init(state: GitStatusState, projectName: String, leadingPadding: CGFloat) {
        self.state = state
        self.projectName = projectName
        self.leadingPadding = leadingPadding
    }
    public let state: GitStatusState
    @Environment(\.themeColors) private var theme

    public let projectName: String
    public let leadingPadding: CGFloat

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            if hasStatusDetails {
                HStack(spacing: Spacing.sm) {
                    repositoryContext
                    Spacer(minLength: 0)
                    statusDetails
                }
            }

            repositoryContext

            HStack(spacing: Spacing.sm) {
                projectLabel
                branchLabel
            }
            .fixedSize(horizontal: true, vertical: false)

            branchLabel.fixedSize(horizontal: true, vertical: false)
            projectLabel.fixedSize(horizontal: true, vertical: false)
            branchLabel
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, leadingPadding)
        .padding(.trailing, Spacing.md)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityValue(accessibilityStatusText)
    }

    private var repositoryContext: some View {
        HStack(spacing: Spacing.sm) {
            projectIcon
            projectLabel

            Text("\u{E725}")
                .font(.custom("Symbols Nerd Font Mono", size: Typography.Step.body.rawValue))
                .foregroundStyle(theme.treeDirFg.opacity(0.7))

            branchLabel
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var projectIcon: some View {
        Text("\u{F0256}")
            .font(.custom("Symbols Nerd Font Mono", size: Typography.Step.body.rawValue))
            .foregroundStyle(theme.treeDirFg)
    }

    private var projectLabel: some View {
        Text(projectName)
            .font(Typography.font(.body, weight: .semibold))
            .foregroundStyle(theme.tabActiveFg)
            .lineLimit(1)
    }

    private var branchName: String {
        state.snapshot.branchName.isEmpty ? "No branch" : state.snapshot.branchName
    }

    private var branchLabel: some View {
        Text(branchName)
            .font(Typography.font(.body, weight: .regular))
            .foregroundStyle(theme.tabActiveFg.opacity(0.7))
            .truncationMode(.middle)
            .lineLimit(1)
    }

    var accessibilityLabelText: String {
        let branchContext = state.snapshot.branchName.isEmpty ? branchName : "branch \(branchName)"
        return "Git status for \(projectName), \(branchContext)"
    }

    private var hasStatusDetails: Bool {
        state.snapshot.syncing || state.snapshot.stashCount > 0 || state.snapshot.ahead > 0 || state.snapshot.behind > 0
    }

    private var accessibilityStatusText: String {
        var details: [String] = []
        if state.snapshot.syncing { details.append("Syncing") }
        if state.snapshot.stashCount > 0 { details.append("Stashes: \(state.snapshot.stashCount)") }
        if state.snapshot.ahead > 0 { details.append("\(state.snapshot.ahead) ahead") }
        if state.snapshot.behind > 0 { details.append("\(state.snapshot.behind) behind") }
        return details.joined(separator: ", ")
    }

    private var statusDetails: some View {
        HStack(spacing: Spacing.sm) {
            if state.snapshot.syncing {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
                    .frame(width: 14, height: 14)
            }

            if state.snapshot.stashCount > 0 {
                stashBadge
            }

            if state.snapshot.ahead > 0 || state.snapshot.behind > 0 {
                aheadBehindBadge
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var stashBadge: some View {
        Text("Stashes: \(state.snapshot.stashCount)")
            .font(Typography.font(.caption, weight: .medium).monospacedDigit())
            .foregroundStyle(theme.tabActiveFg.opacity(0.7))
    }

    @ViewBuilder
    private var aheadBehindBadge: some View {
        HStack(spacing: Spacing.xs) {
            if state.snapshot.ahead > 0 {
                HStack(spacing: Spacing.pixel) {
                    Image(systemName: "arrow.up")
                        .font(Typography.font(.symbol, weight: .bold))
                    Text("\(state.snapshot.ahead)")
                        .font(Typography.font(.caption, weight: .medium).monospacedDigit())
                }
                .foregroundStyle(theme.gitAddedFg)
            }
            if state.snapshot.behind > 0 {
                HStack(spacing: Spacing.pixel) {
                    Image(systemName: "arrow.down")
                        .font(Typography.font(.symbol, weight: .bold))
                    Text("\(state.snapshot.behind)")
                        .font(Typography.font(.caption, weight: .medium).monospacedDigit())
                }
                .foregroundStyle(theme.gutterErrorFg)
            }
        }
    }
}
