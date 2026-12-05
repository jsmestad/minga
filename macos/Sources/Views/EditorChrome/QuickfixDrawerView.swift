import MingaProtocol
import SwiftUI

/// The `*quickfix*` split below the editor. It stays on screen after a jump, so its rows answer clicks without the keyboard.
/// Each control echoes the list it displays.
public struct QuickfixDrawerView: View {
    public enum Action: Equatable, Sendable {
        case close(offer: UInt64)
        case visit(offer: UInt64, row: UInt32)
    }

    private let state: QuickfixDrawerState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme

    public init(state: QuickfixDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
    }

    public var body: some View {
        let drawer = state.drawer
        VStack(spacing: 0) {
            Rectangle()
                .fill(drawer.focused ? theme.accent : theme.chromeSecondaryFg.opacity(0.45))
                .frame(height: Spacing.pixel)
            header(drawer)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(drawer.rows) { row in
                            quickfixRow(
                                row, offer: drawer.offer,
                                selected: drawer.focused && row.id == drawer.selectedID,
                                current: row.id == drawer.currentID
                            )
                            .id(row.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Spacing.lg)
                    .padding(.vertical, Spacing.sm)
                }
                .modifier(RetainListDrawerViewport(
                    viewport: state.viewport,
                    key: drawer.offer != 0 ? .quickfix(offer: drawer.offer, selected: drawer.selectedID) : nil
                ) {
                    if drawer.selectedID != 0 { proxy.scrollTo(drawer.selectedID) }
                })
            }
        }
        .frame(height: max(availableHeight * TasksDrawerMetrics.defaultShare, TasksDrawerMetrics.minimumHeight))
        .background(theme.editorBg)
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(drawer.title)
    }

    private func header(_ drawer: Wire.QuickfixDrawer) -> some View {
        HStack(spacing: Spacing.md) {
            Text("*quickfix*")
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(theme.chromeSecondaryFg)
            Text(drawer.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.editorFg)
                .lineLimit(1)
                .anatomyPart("drawer.title", text: drawer.title, font: .emphasis)
            Spacer(minLength: Spacing.md)
            ForEach(drawer.hints, id: \.key) { hint in
                if hint.key == "q" {
                    Button { sendAction?(.close(offer: drawer.offer)) } label: { hintLabel(hint) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close Quickfix")
                } else {
                    hintLabel(hint)
                }
            }
        }
        .padding(.horizontal, Spacing.lg)
        .frame(height: TasksDrawerMetrics.headerHeight)
        .anatomyPart("drawer.header")
    }

    private func hintLabel(_ hint: Wire.TasksDrawer.Hint) -> some View {
        HStack(spacing: Spacing.xs) {
            Text(hint.key).fontWeight(.semibold).foregroundStyle(theme.editorFg)
            Text(hint.label).foregroundStyle(theme.chromeSecondaryFg)
        }
        .font(Typography.font(.small))
    }

    private func quickfixRow(_ row: Wire.QuickfixDrawerRow, offer: UInt64, selected: Bool, current: Bool) -> some View {
        Button { sendAction?(.visit(offer: offer, row: row.id)) } label: {
            HStack(spacing: Spacing.sm) {
                Text(current ? "→" : " ")
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.accent)
                    .frame(width: TasksDrawerMetrics.markSize)
                Text(row.location)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.accent)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .anatomyPart("listRow.title", text: row.location, font: .body)
                Text(row.text)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.chromeSecondaryFg)
                    .lineLimit(1)
                Spacer(minLength: Spacing.xl)
            }
            .padding(.horizontal, Spacing.lg)
            .frame(height: TasksDrawerMetrics.rowPitch)
            .background(selected ? theme.treeSelectionBg.opacity(0.4) : Color.clear, in: RoundedRectangle(cornerRadius: Radius.sm))
            .overlay(alignment: .leading) {
                if selected {
                    Rectangle().fill(theme.accent).frame(width: TasksDrawerMetrics.selectionEdgeWidth)
                        .padding(.leading, Spacing.xs)
                        .anatomyPart("listRow.selection", text: row.location)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .anatomyPart("listRow")
        .accessibilityLabel(row.text.isEmpty ? row.location : "\(row.location), \(row.text)")
        .accessibilityValue(current ? "current" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
