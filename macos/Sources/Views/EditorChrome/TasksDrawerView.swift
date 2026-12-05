import AppKit
import MingaProtocol
import SwiftUI

/// `*minga-tasks*`: every task Minga is working on, in a bottom drawer that is a real split of the window.
///
/// The BEAM decides every word, the order, the selection and the actions (`Wire.TasksDrawer`); this view lays them out
/// by the "Drawer" and "List row" anatomy in `docs/design/anatomy.md`. A click names the row it hit by identity and
/// what it did there, so it acts on the task the user saw even when rows move.
public struct TasksDrawerView: View {
    public enum Action: Equatable, Sendable {
        /// `select`, an approval key (`y`, `a`, `t`, `n`), or `q` with an empty row id to close the drawer.
        case rowAction(rowID: String, action: String, offer: UInt64 = 0, targetVisible: Bool = false)
        case openActMenu(rowID: String, offer: UInt64)
        /// An empty state's next step: the command its action names.
        case runCommand(name: String)
    }

    public init(state: TasksDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
    }

    public let state: TasksDrawerState
    public let sendAction: ViewActionHandler<Action>?
    /// Height of the window's content column, for the drawer's share of it.
    public let availableHeight: CGFloat

    @Environment(\.themeColors) private var theme
    @State private var dragStartShare: CGFloat?

    public var body: some View {
        let drawer = state.drawer
        VStack(spacing: 0) {
            divider
            header(drawer)
            GeometryReader { geometry in
                let columns = TasksDrawerColumns(rows: drawer.rows, width: geometry.size.width)
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if drawer.view == .list, let empty = drawer.empty {
                                emptyBody(empty)
                                    .padding(.horizontal, Spacing.lg)
                            } else if drawer.view == .list {
                                ForEach(drawer.rows) { row in
                                    TasksDrawerRowView(
                                        row: row, columns: columns, focused: drawer.focused, sendAction: sendAction,
                                        requestPresentation: drawer.prompt.isEmpty && row.approvalOffer != 0
                                            ? state.requestPresentation : nil
                                    )
                                    .id(row.id)
                                }
                            } else {
                                viewBody(drawer)
                                    .padding(.horizontal, Spacing.lg)
                            }
                        }
                        .padding(.vertical, Spacing.sm)
                    }
                    .modifier(RetainListDrawerViewport(
                        viewport: state.viewport,
                        key: drawer.visible ? .tasks(view: drawer.view, title: drawer.viewTitle, offset: drawer.viewOffset,
                                                   selected: selectedID(drawer), emptySelection: drawer.empty?.selected) : nil
                    ) {
                        if drawer.view == .list, let id = selectedID(drawer) { proxy.scrollTo(id) }
                    })
                }
            }
            if !drawer.prompt.isEmpty {
                Text(drawer.prompt)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .font(Typography.font(.body, weight: .semibold))
                    .foregroundStyle(theme.stateColor(.needsYou))
                    .padding(.horizontal, Spacing.lg)
                    .frame(maxWidth: .infinity, minHeight: TasksDrawerMetrics.rowPitch, alignment: .leading)
                    .anatomyPart("drawer.prompt", text: drawer.prompt, font: .body)
                    .background {
                        if drawer.focused {
                            ApprovalKeyboardDrawProbe(state: state.requestPresentation, offer: drawer.keyOffer)
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
        .frame(height: max(availableHeight * state.heightShare, TasksDrawerMetrics.minimumHeight))
        .background(theme.popupBg)
        .background(alignment: .topLeading) {
            ApprovalKeyboardDrawProbe(state: state.keyboardPresentation, offer: drawer.focused ? drawer.keyOffer : nil)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
        }
        // A click on empty space gives the drawer the keyboard; rows and actions handle their own clicks first.
        .contentShape(Rectangle())
        .onTapGesture { sendAction?(.rowAction(rowID: "", action: "focus")) }
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(drawer.title)
    }

    private func selectedID(_ drawer: Wire.TasksDrawer) -> String? {
        drawer.rows.first(where: \.isSelected)?.id
    }

    /// The empty state (docs/design/anatomy.md, "Empty state"): what happened, why, and the next steps, on the rows' leading edge.
    @ViewBuilder private func emptyBody(_ empty: Wire.EmptyList) -> some View {
        // One leading edge: the title and why line start where the action keys do, and the selection spans the list.
        EmptyListHeader(empty: empty, textColor: theme.popupFg, mutedColor: theme.popupSecondaryFg)
            .padding(.leading, EmptyStateMetrics.inset)
            .padding(.top, EmptyStateMetrics.inset)
            .padding(.bottom, EmptyStateMetrics.whyToActions)
        EmptyListActions(
            empty: empty, textColor: theme.popupFg, accentColor: theme.accent,
            selectionColor: TasksDrawerColors.selection(theme, focused: state.drawer.focused), selectedTextColor: theme.popupFg
        ) { action in
            sendAction?(.runCommand(name: action.id))
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// One request's diff or one task's output, from the BEAM's scroll offset; a diff's lines in their colours.
    @ViewBuilder private func viewBody(_ drawer: Wire.TasksDrawer) -> some View {
        Text(drawer.viewTitle)
            .font(Typography.font(.body, weight: .semibold))
            .foregroundStyle(theme.popupFg)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                if drawer.prompt.isEmpty && drawer.focused && drawer.view == .diff, !drawer.viewTitle.isEmpty {
                    ApprovalKeyboardDrawProbe(state: state.requestPresentation, offer: drawer.keyOffer)
                        .allowsHitTesting(false)
                }
            }
            .padding(.bottom, Spacing.xs)
        ForEach(Array(drawer.viewLines.dropFirst(drawer.viewOffset).enumerated()), id: \.offset) { _, line in
            Text(line.isEmpty ? " " : line)
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(lineColor(line, diff: drawer.view == .diff))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func lineColor(_ line: String, diff: Bool) -> Color {
        guard diff else { return theme.popupFg }
        if line.hasPrefix("+") { return theme.gitAddedFg }
        if line.hasPrefix("-") { return theme.gitDeletedFg }
        if line.hasPrefix("@@") { return theme.popupSecondaryFg }
        return theme.popupFg
    }

    private var divider: some View {
        Rectangle()
            .fill(theme.popupBorder)
            .frame(height: Spacing.pixel)
            .overlay(
                Color.clear
                    .frame(height: TasksDrawerMetrics.dividerHitHeight)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                    }
                    .onTapGesture(count: 2) { state.resizePresentation(to: TasksDrawerMetrics.defaultShare) }
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                let start = dragStartShare ?? state.heightShare
                                dragStartShare = start
                                guard availableHeight > 0 else { return }
                                let next = start - value.translation.height / availableHeight
                                state.resizePresentation(to: next)
                            }
                            .onEnded { _ in dragStartShare = nil }
                    )
            )
            .anatomyPart("drawer.divider")
    }

    private func header(_ drawer: Wire.TasksDrawer) -> some View {
        ViewThatFits(in: .horizontal) {
            headerLine(drawer, compact: false)
            headerLine(drawer, compact: true)
            ScrollView(.horizontal) {
                headerLine(drawer, compact: true)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, Spacing.lg)
        .frame(height: TasksDrawerMetrics.headerHeight)
        .anatomyPart("drawer.header")
    }

    private func headerLine(_ drawer: Wire.TasksDrawer, compact: Bool) -> some View {
        HStack(spacing: Spacing.md) {
            Text(drawer.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.popupFg)
                .lineLimit(1)
                .anatomyPart("drawer.title", text: drawer.title, font: .emphasis)
            if !drawer.note.isEmpty {
                Text(drawer.note)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.popupSecondaryFg)
                    .lineLimit(1)
            }
            countGroups(drawer, spacing: compact ? Spacing.sm : Spacing.xl)
            Spacer(minLength: Spacing.xl)
            if drawer.focused {
                hints(drawer, compact: compact)
            }
        }
    }

    private func countGroups(_ drawer: Wire.TasksDrawer, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(Array(drawer.counts.enumerated()), id: \.offset) { _, count in
                HStack(spacing: Spacing.xs) {
                    StateMark(state: count.state)
                        .frame(width: TasksDrawerMetrics.countMarkSize, height: TasksDrawerMetrics.countMarkSize)
                    Text("\(count.count)")
                        .font(Typography.font(.small, weight: .semibold))
                        .foregroundStyle(theme.popupFg)
                        .anatomyPart("drawer.count", text: "\(count.count)", font: .small)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(count.count) \(count.state.word)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func hints(_ drawer: Wire.TasksDrawer, compact: Bool) -> some View {
        HStack(spacing: compact ? Spacing.sm : Spacing.xl) {
            ForEach(Array(drawer.hints.enumerated()), id: \.offset) { _, hint in
                hintView(hint, compact: compact)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder private func hintView(_ hint: Wire.TasksDrawer.Hint, compact: Bool) -> some View {
        let label = HStack(spacing: Spacing.xs) {
            Text(hint.key)
                .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                .foregroundStyle(theme.accent)
            if !compact {
                Text(hint.label)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.popupSecondaryFg)
            }
        }
        .anatomyPart("drawer.hint", text: compact ? hint.key : "\(hint.key) \(hint.label)", font: .small)
        .accessibilityLabel("\(hint.key) \(hint.label)")
        if hint.key == "q" {
            Button { sendAction?(.rowAction(rowID: "", action: "q")) } label: { label }
                .buttonStyle(.plain)
                .accessibilityLabel("Close the tasks drawer")
        } else {
            label
        }
    }
}

/// One task or subagent row, with the needs-you row's request and answers beneath it while it is selected.
struct TasksDrawerRowView: View {
    let row: Wire.TasksDrawer.Row
    let columns: TasksDrawerColumns
    let focused: Bool
    let sendAction: ViewActionHandler<TasksDrawerView.Action>?
    let requestPresentation: ApprovalKeyboardPresentation?

    @Environment(\.themeColors) private var theme

    private var stateColor: Color {
        row.state.map { theme.stateColor($0) } ?? theme.popupMutedFg
    }

    private var expanded: Bool { row.isSelected && !row.detail.isEmpty }

    private var targetVisible: Bool {
        row.approvalOffer != 0 && requestPresentation?.visibleOffer == row.approvalOffer
    }

    // Focus changes the fill, not legibility. The mark and selection edge still show the state colour.
    private var textColor: Color { theme.popupFg }
    private var secondaryColor: Color {
        row.isSelected ? textColor : TasksDrawerColors.readable(theme.popupSecondaryFg, on: theme.popupBg, fallback: textColor)
    }
    private var wordsColor: Color {
        row.isSelected ? textColor : TasksDrawerColors.readable(stateColor, on: theme.popupBg, fallback: textColor)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if columns.stacked {
                titleGroup
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: TasksDrawerMetrics.rowPitch)
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xl) {
                    stateWords
                    age
                }
                .padding(.leading, titleInset)
                .frame(minHeight: TasksDrawerMetrics.rowPitch)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xl) {
                    titleGroup
                        .frame(width: columns.leadingWidth, alignment: .leading)
                    stateWords
                    if columns.inlineActions && !expanded && !row.actions.isEmpty {
                        HStack(spacing: Spacing.xl) {
                            ForEach(row.actions, id: \.key) { action in
                                actionButton(action)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    age
                }
                .frame(height: TasksDrawerMetrics.rowPitch)
            }
            if expanded {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    ForEach(Array(row.detail.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(Typography.font(.small, design: .monospaced))
                            .foregroundStyle(textColor)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                            .anatomyPart("listRow.request", text: line, font: .small, monospaced: true)
                            .background {
                                if let requestPresentation, index == 0, !line.isEmpty {
                                    ApprovalKeyboardDrawProbe(state: requestPresentation, offer: row.approvalOffer,
                                                              ownsKeyboard: focused)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                }
                .padding(.leading, titleInset)
                .padding(.top, Spacing.xs)
            }
            if (expanded || !columns.inlineActions) && !row.actions.isEmpty {
                TasksActionFlow(horizontalSpacing: Spacing.xl, verticalSpacing: Spacing.xs) {
                    ForEach(row.actions, id: \.key) { action in
                        actionButton(action)
                    }
                }
                .padding(.leading, titleInset)
                .padding(.top, Spacing.xs)
                .padding(.bottom, Spacing.sm)
            } else if expanded {
                Color.clear.frame(height: Spacing.sm)
            }
        }
        .padding(.leading, Spacing.lg)
        .padding(.trailing, Spacing.lg)
        .background(selectionBackground)
        .overlay(alignment: .leading) {
            // The selection edge is the row's state role, flush with the selection fill's leading edge.
            if row.isSelected {
                Rectangle().fill(stateColor).frame(width: TasksDrawerMetrics.selectionEdgeWidth)
                    .padding(.leading, Spacing.xs)
                    .anatomyPart("listRow.selection", text: row.title)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { sendAction?(.rowAction(rowID: row.id, action: "select")) }
        .overlay {
            SecondaryClick { sendAction?(.openActMenu(rowID: row.id, offer: row.approvalOffer)) }
                .id(row.approvalOffer)
                .accessibilityHidden(true)
        }
        .accessibilityAction(named: Text("Show Actions")) {
            sendAction?(.openActMenu(rowID: row.id, offer: row.approvalOffer))
        }
        .anatomyPart("listRow")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.title), \(row.words), \(row.age)")
        .accessibilityAddTraits(row.isSelected ? .isSelected : [])
    }

    private var titleInset: CGFloat {
        TasksDrawerMetrics.markSize + Spacing.sm
            + (row.depth > 0 ? columns.branchWidth + Spacing.sm : 0)
    }

    private var titleGroup: some View {
        HStack(spacing: Spacing.sm) {
            if row.depth > 0 {
                Text(row.isLastChild ? "└─" : "├─")
                    .font(Typography.font(.small, design: .monospaced))
                    .foregroundStyle(theme.popupSecondaryFg)
                    .frame(width: columns.branchWidth)
            }
            mark
            Text(row.title)
                .font(Typography.font(.body, weight: .semibold))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .anatomyPart("listRow.title", text: row.title, font: .body)
        }
    }

    private var stateWords: some View {
        Text(row.words)
            .font(Typography.font(.small))
            .foregroundStyle(wordsColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .anatomyPart("listRow.meta", text: row.words, font: .small)
    }

    private var age: some View {
        Text(row.age)
            .font(Typography.font(.small))
            .foregroundStyle(secondaryColor)
            .fixedSize()
            .frame(width: columns.ageWidth, alignment: .trailing)
            .anatomyPart("listRow.age", text: row.age, font: .small)
    }

    @ViewBuilder private var mark: some View {
        if let state = row.state {
            StateMark(state: state)
                .frame(width: TasksDrawerMetrics.markSize, height: TasksDrawerMetrics.markSize)
        } else {
            Color.clear.frame(width: TasksDrawerMetrics.markSize, height: TasksDrawerMetrics.markSize)
        }
    }

    private func actionButton(_ action: Wire.TasksDrawer.Hint) -> some View {
        Button {
            sendAction?(.rowAction(rowID: row.id, action: action.key, offer: row.approvalOffer, targetVisible: targetVisible))
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                Text(action.key)
                    .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                    .foregroundStyle(row.isSelected ? textColor : TasksDrawerColors.readable(theme.accent, on: theme.popupBg, fallback: textColor))
                    .fixedSize()
                Text(action.label)
                    .font(Typography.font(.small))
                    .foregroundStyle(secondaryColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: TasksDrawerMetrics.rowPitch)
            .contentShape(Rectangle())
            .anatomyPart("listRow.action", text: "\(action.key) \(action.label)", font: .small)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action.label)
        // A press on a replaced request must not complete on its new button.
        .id(row.approvalOffer)
    }

    @ViewBuilder private var selectionBackground: some View {
        if row.isSelected {
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(TasksDrawerColors.selection(theme, focused: focused))
                .padding(.horizontal, Spacing.xs)
        }
    }
}

/// Publishes the identity captured with the visible request, not a later commit.
struct ApprovalKeyboardDrawProbe: NSViewRepresentable {
    let state: ApprovalKeyboardPresentation
    let offer: UInt64?
    var ownsKeyboard = true

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.state = state
        view.offer = offer
        view.ownsKeyboard = ownsKeyboard
        view.epoch = state.keyboardPresentationEpoch
        view.needsDisplay = true
    }

    final class Probe: NSView {
        weak var state: ApprovalKeyboardPresentation?
        var offer: UInt64?
        var ownsKeyboard = true
        var epoch: UInt64 = 0

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let window, !isHiddenOrHasHiddenAncestor, visibleRect.contains(bounds) else { return }
            state?.keyboardPresentationDidDraw(offer, in: window, probe: self, epoch: epoch,
                                               ownsKeyboard: ownsKeyboard)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                needsDisplay = true
            } else {
                state?.keyboardPresentationDidDisappear(probe: self)
            }
        }

        override func viewDidHide() {
            super.viewDidHide()
            state?.keyboardPresentationDidDisappear(probe: self)
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            needsDisplay = true
        }
    }
}

/// A new offer, view or committed selection wins over a remembered local offset.
enum ListDrawerViewportKey: Equatable {
    case tasks(view: Wire.TasksDrawer.View, title: String, offset: Int, selected: String?, emptySelection: UInt8?)
    case diagnostics(offer: UInt64, selected: UInt64, emptySelection: UInt8?)
    case quickfix(offer: UInt64, selected: UInt32)

    /// A different selection in the same resident list does not by itself
    /// invalidate its measured viewport. Replacing the offer or view does.
    func hasSameList(as other: Self) -> Bool {
        switch (self, other) {
        case (.tasks(.list, _, _, _, let empty), .tasks(.list, _, _, _, let otherEmpty)):
            return (empty == nil) == (otherEmpty == nil)
        case (.diagnostics(let offer, _, _), .diagnostics(let otherOffer, _, _)),
             (.quickfix(let offer, _), .quickfix(let otherOffer, _)):
            return offer == otherOffer
        default:
            return false
        }
    }
}

/// A discardable native reading position, owned by the drawer state rather than
/// by a SwiftUI view that is destroyed when another drawer takes its slot.
final class ListDrawerViewport {
    private var saved: (key: ListDrawerViewportKey, offset: CGFloat)?
    private var active: (mount: UUID, key: ListDrawerViewportKey)?

    func install(mount: UUID, key: ListDrawerViewportKey, restore: Bool) -> CGFloat? {
        let previous = active
        active = (mount, key)
        if restore, saved?.key == key { return saved?.offset }
        if let previous, previous.mount == mount, previous.key.hasSameList(as: key),
           let saved, saved.key == previous.key {
            // Revealing an already-visible selection can be a geometry no-op.
            // Carry the last measured position to the new committed selection;
            // a real move will replace it when the list reports its geometry.
            self.saved = (key, saved.offset)
        } else {
            saved = nil
        }
        return nil
    }

    func record(offset: CGFloat, for key: ListDrawerViewportKey, mount: UUID) {
        guard let active, active.mount == mount,
              active.key == key || active.key.hasSameList(as: key) else { return }
        saved = (active.key, offset)
    }

    func detach(mount: UUID) {
        if active?.mount == mount { active = nil }
    }

    func reset() {
        active = nil
        saved = nil
    }
}

/// Applies the same cover/uncover behavior to every native list drawer. SwiftUI
/// owns the actual scroll geometry; the BEAM continues to own the selection.
struct RetainListDrawerViewport: ViewModifier {
    let viewport: ListDrawerViewport
    let key: ListDrawerViewportKey?
    let revealSelection: () -> Void

    @State private var position = ScrollPosition()
    @State private var mount = UUID()
    @State private var installedKey: ListDrawerViewportKey?
    @State private var restoringOffset: CGFloat?

    private struct Geometry: Equatable {
        let offset: CGFloat
        let maximum: CGFloat

        init(_ scroll: ScrollGeometry) {
            maximum = max(0, scroll.contentSize.height + scroll.contentInsets.top
                          + scroll.contentInsets.bottom - scroll.containerSize.height)
            offset = min(maximum, max(0, scroll.contentOffset.y + scroll.contentInsets.top))
        }
    }

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onChange(of: key, initial: true) { _, next in
                // The committed hidden model can reach SwiftUI before the shell
                // removes this view. It is not a new list or selection.
                guard let next else {
                    installedKey = nil
                    restoringOffset = nil
                    viewport.detach(mount: mount)
                    return
                }
                let remount = installedKey == nil
                installedKey = next
                if let saved = viewport.install(mount: mount, key: next, restore: remount) {
                    restoringOffset = saved
                    position.scrollTo(y: saved)
                } else {
                    restoringOffset = nil
                    revealSelection()
                }
            }
            .onScrollGeometryChange(for: Geometry.self) { Geometry($0) } action: { _, geometry in
                guard let key else { return }
                // A new ScrollView first lays out at the top. Do not replace its
                // saved reading position with that transient initial geometry.
                if let restoringOffset {
                    guard restoringOffset == 0 || geometry.maximum > 0,
                          abs(geometry.offset - min(restoringOffset, geometry.maximum)) <= 0.5 else { return }
                    self.restoringOffset = nil
                }
                viewport.record(offset: geometry.offset, for: key, mount: mount)
            }
            .onScrollPhaseChange { _, phase, context in
                guard let key, installedKey == key, phase == .interacting || phase == .decelerating || phase == .tracking else { return }
                // A new user gesture overrides a pending presentation restoration.
                restoringOffset = nil
                viewport.record(offset: Geometry(context.geometry).offset, for: key, mount: mount)
            }
            .onDisappear { viewport.detach(mount: mount) }
    }
}

/// The drawer's measures that are not spacing steps: heights, mark sizes and its share of the window.
enum TasksDrawerMetrics {
    static let headerHeight: CGFloat = 24
    static let rowPitch: CGFloat = 24
    static let markSize: CGFloat = 10
    static let countMarkSize: CGFloat = 8
    static let selectionEdgeWidth: CGFloat = 3
    static let dividerHitHeight: CGFloat = 5
    static let minimumHeight: CGFloat = 96
    static let defaultShare: CGFloat = 0.4
    static let minimumShare: CGFloat = 0.15
    static let maximumShare: CGFloat = 0.7
}

/// Shared widths are measured once for the list, rather than right-justifying each row's state.
/// Only the goal column yields first; secondary controls move below the title at compact widths.
struct TasksDrawerColumns {
    let leadingWidth: CGFloat
    let branchWidth: CGFloat
    let ageWidth: CGFloat
    let inlineActions: Bool
    let stacked: Bool

    init(rows: [Wire.TasksDrawer.Row], width: CGFloat) {
        let small = NSFont.systemFont(ofSize: Typography.Step.small.rawValue)
        let mono = NSFont.monospacedSystemFont(ofSize: Typography.Step.small.rawValue, weight: .semibold)
        func measure(_ text: String, font: NSFont) -> CGFloat {
            ceil((text as NSString).size(withAttributes: [.font: font]).width)
        }
        branchWidth = measure("└─", font: mono)
        ageWidth = rows.map { measure($0.age, font: small) }.max() ?? 0
        let measuredStateWidth = rows.map { measure($0.words, font: small) }.max() ?? 0
        let minimumStateWidth = rows.map { measure($0.state?.word ?? "", font: small) }.max() ?? 0
        var actionWidth: CGFloat = 0
        for row in rows where !row.isSelected || row.detail.isEmpty {
            var width: CGFloat = 0
            for hint in row.actions {
                if width > 0 { width += Spacing.xl }
                width += measure(hint.key, font: mono)
                width += Spacing.xs
                width += measure(hint.label, font: small)
            }
            actionWidth = max(actionWidth, width)
        }
        let bodyWidth = max(0, width - 2 * Spacing.lg)
        let markInset = TasksDrawerMetrics.markSize + Spacing.sm
            + (rows.contains(where: { $0.depth > 0 }) ? branchWidth + Spacing.sm : 0)
        let minimumLeading = markInset + Typography.Step.body.rawValue * 3
        let trailingWidth = ageWidth + 2 * Spacing.xl
        let idealLeading = max(minimumLeading, bodyWidth * 0.32)
        // A long provider message can use the remaining state column, not the goal's share.
        let stateWidth = min(measuredStateWidth, max(minimumStateWidth, bodyWidth - idealLeading - trailingWidth))
        let actionSpace = actionWidth > 0 ? actionWidth + Spacing.xl : 0
        let needsStack = bodyWidth < minimumLeading + minimumStateWidth + trailingWidth
        stacked = needsStack
        let canInline = !needsStack && bodyWidth >= idealLeading + stateWidth + trailingWidth + actionSpace
        inlineActions = canInline
        let reserved = stateWidth + trailingWidth + (canInline ? actionSpace : 0)
        leadingWidth = max(minimumLeading, min(idealLeading, bodyWidth - reserved))
    }
}

/// Keep each offered control whole, wrapping between controls as the drawer narrows.
struct TasksActionFlow: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .greatestFiniteMagnitude
        return arrange(width: width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arrangement = arrange(width: bounds.width, subviews: subviews)
        for (subview, frame) in zip(subviews, arrangement.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        var frames: [CGRect] = []
        frames.reserveCapacity(subviews.count)
        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width <= width ? ideal
                : subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + horizontalSpacing + size.width > width {
                y += lineHeight + verticalSpacing
                x = 0
                lineHeight = 0
            }
            if x > 0 { x += horizontalSpacing }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width
            usedWidth = max(usedWidth, x)
            lineHeight = max(lineHeight, size.height)
        }
        return (CGSize(width: usedWidth, height: y + lineHeight), frames)
    }
}

/// The state mark keeps its semantic ink; state words can use primary ink when that role is too faint
/// for small text on the raised surface (especially in light themes).
enum TasksDrawerColors {
    static func selection(_ theme: ThemeColors, focused: Bool) -> Color {
        (theme.roleColors[.focus] ?? theme.accent).opacity(focused ? 0.12 : 0.06)
    }

    static func readable(_ preferred: Color, on background: Color, fallback: Color) -> Color {
        contrast(preferred, background) >= 4.5 ? preferred : fallback
    }

    static func contrast(_ foreground: Color, _ background: Color) -> Double {
        guard let fg = NSColor(foreground).usingColorSpace(.sRGB),
              let bg = NSColor(background).usingColorSpace(.sRGB) else { return 0 }
        func linear(_ component: CGFloat) -> Double {
            let channel = Double(component)
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        func luminance(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> Double {
            0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        let a = fg.alphaComponent
        let f = luminance(fg.redComponent * a + bg.redComponent * (1 - a),
                          fg.greenComponent * a + bg.greenComponent * (1 - a),
                          fg.blueComponent * a + bg.blueComponent * (1 - a))
        let b = luminance(bg.redComponent, bg.greenComponent, bg.blueComponent)
        return (max(f, b) + 0.05) / (min(f, b) + 0.05)
    }
}
