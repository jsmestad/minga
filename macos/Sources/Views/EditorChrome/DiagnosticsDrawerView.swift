import MingaProtocol
import SwiftUI

/// The real Diagnostics split below the editor. Each control echoes the offer it displays.
public struct DiagnosticsDrawerView: View {
    public enum Action: Equatable, Sendable {
        case close(offer: UInt64)
        case visit(offer: UInt64, row: UInt64)
        case remedy(offer: UInt64, action: Wire.DiagnosticRecovery)
    }

    private let state: DiagnosticsDrawerState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme

    public init(state: DiagnosticsDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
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
                        if let empty = drawer.empty {
                            emptyBody(empty, offer: drawer.offer)
                        } else {
                            ForEach(drawer.rows) { row in
                                diagnosticRow(row, offer: drawer.offer, selected: row.id == drawer.selectedID)
                                    .id(row.id)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Spacing.lg)
                    .padding(.vertical, Spacing.sm)
                }
                .modifier(RetainListDrawerViewport(
                    viewport: state.viewport,
                    key: drawer.offer != 0 ? .diagnostics(offer: drawer.offer, selected: drawer.selectedID,
                                                        emptySelection: drawer.empty?.selected) : nil
                ) {
                    if drawer.selectedID != 0 { proxy.scrollTo(drawer.selectedID) }
                    if let selected = drawer.empty?.selected { proxy.scrollTo(Int(selected)) }
                })
            }
        }
        .frame(height: max(availableHeight * TasksDrawerMetrics.defaultShare, TasksDrawerMetrics.minimumHeight))
        .background(theme.editorBg)
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .allowsHitTesting(drawer.focused)
        .accessibilityLabel(drawer.title)
    }

    private func header(_ drawer: Wire.DiagnosticsDrawer) -> some View {
        HStack(spacing: Spacing.md) {
            Text(drawer.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.editorFg)
                .anatomyPart("drawer.title", text: drawer.title, font: .emphasis)
            Spacer(minLength: Spacing.md)
            ForEach(drawer.hints, id: \.key) { hint in
                if hint.key == "q" {
                    Button { sendAction?(.close(offer: drawer.offer)) } label: { hintLabel(hint) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close Diagnostics")
                } else if drawer.focused {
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
            Text(hint.label).foregroundStyle(theme.editorFg)
        }
        .font(Typography.font(.small))
    }

    private func diagnosticRow(_ row: Wire.DiagnosticDrawerRow, offer: UInt64, selected: Bool) -> some View {
        let (glyph, color) = severity(row.severity)
        return Button { sendAction?(.visit(offer: offer, row: row.id)) } label: {
            HStack(spacing: Spacing.sm) {
                Text(glyph)
                    .font(Typography.font(.small, weight: .semibold))
                    .foregroundStyle(theme.editorFg)
                    .frame(width: TasksDrawerMetrics.markSize)
                Text(row.message)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.editorFg)
                    .lineLimit(1)
                    .anatomyPart("listRow.title", text: row.message, font: .body)
                Spacer(minLength: Spacing.xl)
                Text(row.producer.isEmpty ? row.location : "\(row.location)  \(row.producer)")
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.editorFg)
                    .lineLimit(1)
            }
            .padding(.horizontal, Spacing.lg)
            .frame(height: TasksDrawerMetrics.rowPitch)
            .background(selected ? theme.treeSelectionBg.opacity(0.4) : Color.clear, in: RoundedRectangle(cornerRadius: Radius.sm))
            .overlay(alignment: .leading) {
                if selected {
                    Rectangle().fill(color).frame(width: TasksDrawerMetrics.selectionEdgeWidth)
                        .padding(.leading, Spacing.xs)
                        .anatomyPart("listRow.selection", text: row.message)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .anatomyPart("listRow")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private func emptyBody(_ empty: Wire.EmptyList, offer: UInt64) -> some View {
        EmptyListHeader(empty: empty, textColor: theme.editorFg, mutedColor: theme.editorFg)
            .padding(.leading, EmptyStateMetrics.inset)
            .padding(.top, EmptyStateMetrics.inset)
            .padding(.bottom, EmptyStateMetrics.whyToActions)
        EmptyListActions(
            empty: empty, textColor: theme.editorFg, accentColor: theme.editorFg,
            selectionColor: theme.treeSelectionBg.opacity(0.4), selectedTextColor: theme.editorFg
        ) { action in
            if let remedy = Wire.DiagnosticRecovery(rawValue: action.id) {
                sendAction?(.remedy(offer: offer, action: remedy))
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func severity(_ severity: UInt8) -> (String, Color) {
        switch severity {
        case 1: ("E", theme.gutterErrorFg)
        case 2: ("W", theme.gutterWarningFg)
        case 3: ("I", theme.chromeSecondaryFg)
        default: ("H", theme.chromeSecondaryFg)
        }
    }
}
