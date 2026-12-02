import Foundation
import MingaProtocol
import SwiftUI

/// One output list below the editor. Its keyboard commands stay on the BEAM's editor responder.
public struct OutputDrawerView: View {
    public struct Action: Equatable, Sendable {
        public let offer: UInt64
        public let streamInstance: UInt32
        public let intent: Wire.OutputDrawerIntent
    }

    private let state: OutputDrawerState
    private let sendAction: ViewActionHandler<Action>?
    private let availableHeight: CGFloat
    @Environment(\.themeColors) private var theme
    @GestureState private var resizeTranslation: CGFloat = 0

    public init(state: OutputDrawerState, sendAction: ViewActionHandler<Action>?, availableHeight: CGFloat) {
        self.state = state
        self.sendAction = sendAction
        self.availableHeight = availableHeight
    }

    public var body: some View {
        if let presented = state.presentation {
            let height = Self.height(percent: presented.heightPercent, available: availableHeight)
            VStack(spacing: 0) {
                resizeHandle(presented, height: height)
                header(presented)
                ViewThatFits(in: .horizontal) {
                    filters(presented, labelStyle: .wide)
                    filters(presented, labelStyle: .compact)
                }
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                Rectangle()
                    .fill(theme.treeSeparatorFg.opacity(0.55))
                    .frame(height: Spacing.pixel)
                    .accessibilityHidden(true)

                OutputDrawerRows(state: state, presentation: presented) {
                    emit($0, from: presented)
                }
                .id(Identity(offer: presented.offer, stream: presented.streamInstance))
            }
            .disabled(sendAction == nil)
            .frame(height: Self.clamp(height - resizeTranslation, available: availableHeight))
            .background(theme.editorBg)
            .anatomyPart("drawer")
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("output-drawer")
        }
    }

    /// Uses the editor column's measured height; the editor still reports its actual row fit.
    public static func height(percent: UInt8, available: CGFloat) -> CGFloat {
        clamp(available * CGFloat(percent) / 100, available: available)
    }

    private static func clamp(_ height: CGFloat, available: CGFloat) -> CGFloat {
        min(max(height, 100), available * 0.6)
    }

    private struct Identity: Hashable {
        let offer: UInt64
        let stream: UInt32
    }

    private func resizeHandle(_ presented: OutputDrawerState.Presentation, height: CGFloat) -> some View {
        Rectangle()
            .fill(presented.focused ? theme.accent : theme.treeSeparatorFg)
            .frame(height: Spacing.pixel)
            .padding(.vertical, Spacing.hairline)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: Spacing.pixel)
                    .updating($resizeTranslation) { value, translation, _ in translation = value.translation.height }
                    .onEnded { value in
                        guard availableHeight > 0 else { return }
                        let percent = (height - value.translation.height) / availableHeight * 100
                        resize(to: Int(percent.rounded()), from: presented)
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("Output drawer height")
            .accessibilityValue("\(presented.heightPercent) percent")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(to: Int(presented.heightPercent) + 5, from: presented)
                case .decrement: resize(to: Int(presented.heightPercent) - 5, from: presented)
                @unknown default: break
                }
            }
    }

    private func resize(to percent: Int, from presented: OutputDrawerState.Presentation) {
        emit(.resize(UInt8(min(max(percent, 10), 60))), from: presented)
    }

    private func header(_ presented: OutputDrawerState.Presentation) -> some View {
        HStack(spacing: Spacing.md) {
            Text(presented.title)
                .font(Typography.font(.emphasis, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(theme.editorFg)
                .accessibilityAddTraits(.isHeader)
                .anatomyPart("drawer.title", text: presented.title, font: .emphasis)
                .layoutPriority(1)
            if presented.follow {
                Label("Following", systemImage: "arrow.down.to.line")
                    .foregroundStyle(theme.chromeSecondaryFg)
                    .lineLimit(1)
                    .help("Following latest output")
            } else {
                Button {
                    emit(.latest, from: presented)
                } label: {
                    Label("Latest", systemImage: "pin")
                        .foregroundStyle(theme.editorFg)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump to latest output")
                .accessibilityValue("Pinned")
                .help("Pinned. Jump to latest (G)")
            }
            Spacer(minLength: 0)

            Button {
                emit(.close, from: presented)
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(theme.editorFg)
                    .padding(Spacing.xs)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close \(presented.title)")
            .help("Close \(presented.title) (q)")
        }
        .font(Typography.font(.small))
        .padding(.horizontal, Spacing.md)
        .padding(.top, Spacing.xs)
        .anatomyPart("drawer.header")
    }

    private enum FilterLabelStyle { case wide, compact }

    private func filters(_ presented: OutputDrawerState.Presentation, labelStyle: FilterLabelStyle) -> some View {
        HStack(spacing: Spacing.md) {
            pickerButton("Severity", symbol: "exclamationmark.circle", mask: presented.levelMask,
                         count: Self.levels.count, labelStyle: labelStyle) {
                emit(.openLevels, from: presented)
            }
            .help("Filter by severity (l)")
            pickerButton("Subsystem", symbol: "square.stack", mask: presented.subsystemMask,
                         count: Self.subsystems.count, labelStyle: labelStyle) {
                emit(.openSubsystems, from: presented)
            }
            .help("Filter by subsystem (s)")
            Button {
                emit(.openQuery, from: presented)
            } label: {
                filterLabel("Query…", symbol: "magnifyingglass", style: labelStyle)
                    .foregroundStyle(theme.editorFg)
            }
            .accessibilityLabel("Filter output by text")
            .accessibilityValue(presented.query)
            .help("Filter output by text (/)")
            Button {
                emit(.resetFilters, from: presented)
            } label: {
                filterLabel("Reset", symbol: "arrow.counterclockwise", style: labelStyle)
                    .foregroundStyle(theme.editorFg)
            }
            .accessibilityLabel("Reset output filters")
            .help("Reset output filters (R)")
            if !presented.query.isEmpty {
                Text(presented.query)
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.chromeSecondaryFg)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(presented.query)
                    .accessibilityHidden(true)
            }
        }
        .font(Typography.font(.small))
        .buttonStyle(.plain)
    }

    private static let levels = ["Debug", "Info", "Warning", "Error"]
    private static let subsystems = ["Editor", "LSP", "Parser", "Git", "Render", "Agent", "Zig", "GUI"]

    private func pickerButton(
        _ label: String, symbol: String, mask: UInt8, count: Int,
        labelStyle: FilterLabelStyle, open: @escaping () -> Void
    ) -> some View {
        Button(action: open) {
            HStack(spacing: Spacing.xs) {
                filterLabel("\(label) \(mask.nonzeroBitCount)/\(count)", symbol: symbol, style: labelStyle)
                if labelStyle == .compact {
                    Text("\(mask.nonzeroBitCount)/\(count)")
                        .monospacedDigit()
                } else {
                    Image(systemName: "chevron.down")
                        .font(Typography.font(.symbol, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(theme.editorFg)
        }
        .fixedSize()
        .accessibilityLabel(label)
        .accessibilityValue("\(mask.nonzeroBitCount) of \(count) shown")
    }

    @ViewBuilder
    private func filterLabel(_ label: String, symbol: String, style: FilterLabelStyle) -> some View {
        switch style {
        case .wide: Text(label).fixedSize()
        case .compact: Label(label, systemImage: symbol).labelStyle(.iconOnly)
        }
    }

    fileprivate static func label(for level: MessageLevel) -> String {
        let index = Int(level.rawValue)
        return levels.indices.contains(index) ? levels[index] : "Unknown severity"
    }

    fileprivate static func label(for subsystem: MessageSubsystem) -> String {
        let index = Int(subsystem.rawValue)
        return subsystems.indices.contains(index) ? subsystems[index] : "Unknown subsystem"
    }

    /// Routes the intent using the offer that drew the control, not whatever offer now occupies its place.
    func emit(_ intent: Wire.OutputDrawerIntent, from presented: OutputDrawerState.Presentation) {
        guard let current = state.presentation, current.offer == presented.offer,
              current.streamInstance == presented.streamInstance else { return }
        switch intent {
        case .visit(let id):
            guard state.row(id: id)?.hasSource == true else { return }
        case .select(let id), .scrolledAway(let id, _), .viewport(let id, _):
            guard state.row(id: id) != nil else { return }
        default: break
        }
        sendAction?(Action(offer: presented.offer, streamInstance: presented.streamInstance, intent: intent))
    }
}

/// The viewport may get ahead of its committed hold. Only a new offer or a
/// committed resume can replace a valid local reading position.
struct OutputDrawerScroll {
    enum Destination: Equatable {
        case top(UInt32)
        case bottom(UInt32)
    }

    private(set) var readingAnchor: UInt32?
    private var scrollSequence: UInt32 = 0
    private var appliedResume: UInt32?
    private var reportedAnchor: UInt32?
    private var reportedResume: UInt32 = 0

    mutating func hold(at id: UInt32) -> UInt32? {
        guard readingAnchor != id else { return nil }
        readingAnchor = id
        scrollSequence = scrollSequence == UInt32.max ? 1 : scrollSequence + 1
        return scrollSequence
    }

    mutating func observe(at id: UInt32, presentation: OutputDrawerState.Presentation) -> Bool {
        if !presentation.follow { readingAnchor = id }
        guard reportedAnchor != id || reportedResume != presentation.resumeGeneration else { return false }
        reportedAnchor = id
        reportedResume = presentation.resumeGeneration
        return true
    }

    mutating func update(
        state: OutputDrawerState, previous: OutputDrawerState.Presentation?,
        newestChanged: Bool, firstVisible: UInt32?, selectionVisible: Bool, isUserScrolling: Bool
    ) -> Destination? {
        guard let next = state.presentation else { return nil }
        if appliedResume == nil {
            scrollSequence = next.scrollSequence
            appliedResume = next.resumeGeneration
        }
        if previous == nil {
            readingAnchor = next.follow || next.anchorID == 0 ? nil : state.clampedAnchor(next.anchorID)
            if let readingAnchor { return .top(readingAnchor) }
            return state.rows.last.map { .bottom($0.id) }
        }

        let settled = next.scrollSequence == scrollSequence
        if next.follow, settled, next.resumeGeneration != appliedResume {
            appliedResume = next.resumeGeneration
            readingAnchor = nil
            return state.rows.last.map { .bottom($0.id) }
        }

        if let previous, !next.follow, settled, next.resumeGeneration == previous.resumeGeneration,
           next.selectedID != previous.selectedID, next.hasSameFilter(as: previous),
           state.row(id: previous.selectedID) != nil, state.row(id: next.selectedID) != nil,
           !selectionVisible {
            readingAnchor = next.selectedID
            return .top(next.selectedID)
        }

        if let readingAnchor {
            let clamped = state.clampedAnchor(readingAnchor)
            self.readingAnchor = clamped
            return clamped == readingAnchor ? nil : clamped.map(Destination.top)
        }
        if !next.follow {
            readingAnchor = firstVisible ?? (next.anchorID == 0 ? nil : state.clampedAnchor(next.anchorID))
            return nil
        }
        if newestChanged, !isUserScrolling {
            return state.rows.last.map { .bottom($0.id) }
        }
        return nil
    }
}

/// SwiftUI owns viewport geometry, not the filter, selected item, or follow fact.
private struct OutputDrawerRows: View {
    let state: OutputDrawerState
    let presentation: OutputDrawerState.Presentation
    let send: (Wire.OutputDrawerIntent) -> Void

    @Environment(\.themeColors) private var theme
    @State private var position = ScrollPosition(idType: UInt32.self)
    @State private var atBottom = true
    @State private var phase = ScrollPhase.idle
    @State private var visibleIDs: [UInt32] = []
    @State private var scroll = OutputDrawerScroll()

    private struct Target: Equatable {
        let presentation: OutputDrawerState.Presentation
        let first: UInt32?
        let newest: UInt32?
    }

    var body: some View {
        if state.rows.isEmpty {
            Text("No matching messages")
                .font(Typography.font(.body))
                .foregroundStyle(theme.chromeSecondaryFg)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, Spacing.md)
                .padding(.vertical, Spacing.sm)
        } else {
            let target = Target(presentation: presentation, first: state.rows.first?.id, newest: state.rows.last?.id)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(state.rows) { row in
                        rowView(row)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition($position, anchor: .top)
            .onChange(of: target, initial: true, applyScrollTarget)
            .onScrollTargetVisibilityChange(idType: UInt32.self, threshold: 0.01) { ids in
                visibleIDs = ids
                if isUserScrolling {
                    reportReadingAnchor()
                } else {
                    reportObservedViewport()
                }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.visibleRect.maxY >= geometry.contentSize.height - Spacing.pixel
            } action: { _, bottom in
                atBottom = bottom
                if isUserScrolling { reportReadingAnchor() }
            }
            .onScrollPhaseChange { old, next, context in
                phase = next
                if next == .idle, old == .interacting || old == .decelerating || old == .tracking {
                    atBottom = context.geometry.visibleRect.maxY >= context.geometry.contentSize.height - Spacing.pixel
                    reportReadingAnchor()
                }
            }
        }
    }

    private var isUserScrolling: Bool {
        phase == .interacting || phase == .decelerating || phase == .tracking
    }

    private func reportReadingAnchor() {
        guard !presentation.follow || !atBottom,
              let id = visibleIDs.min() ?? position.viewID(type: UInt32.self),
              state.row(id: id) != nil, let sequence = scroll.hold(at: id) else { return }
        send(.scrolledAway(id, sequence: sequence))
    }

    private func reportObservedViewport() {
        guard !isUserScrolling, let id = visibleIDs.min(),
              state.row(id: id) != nil, scroll.observe(at: id, presentation: presentation) else { return }
        send(.viewport(id, resumeGeneration: presentation.resumeGeneration))
    }

    private func applyScrollTarget(_ old: Target, _ new: Target) {
        // On initial appearance SwiftUI supplies the same value as both arguments.
        // A covered drawer has a new identity and hydrates from the committed anchor.
        switch scroll.update(
            state: state, previous: old == new ? nil : old.presentation,
            newestChanged: old.newest != new.newest, firstVisible: visibleIDs.min(),
            selectionVisible: visibleIDs.contains(new.presentation.selectedID), isUserScrolling: isUserScrolling
        ) {
        case .top(let id): position.scrollTo(id: id, anchor: .top)
        case .bottom(let id):
            position.scrollTo(id: id, anchor: .bottom)
            if old != new, old.newest == new.newest, atBottom { reportObservedViewport() }
        case nil: reportObservedViewport()
        }
    }

    private func rowView(_ row: Wire.OutputDrawerRow) -> some View {
        let selected = row.id == presentation.selectedID
        let level = OutputDrawerView.label(for: row.level)
        let subsystem = OutputDrawerView.label(for: row.subsystem)
        let time = String(format: "%02d:%02d:%02d", Int(row.tsSecs / 3600), Int((row.tsSecs / 60) % 60), Int(row.tsSecs % 60))
        return HStack(alignment: .top, spacing: Spacing.sm) {
            Button {
                send(.select(row.id))
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.lg) {
                        rowMetadata(level: level, levelColor: levelColor(row.level), subsystem: subsystem, time: time, aligned: true)
                        messageText(row.text)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: Spacing.hairline) {
                        rowMetadata(level: level, levelColor: levelColor(row.level), subsystem: subsystem, time: time)
                        messageText(row.text)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(level), \(subsystem), \(time), \(row.text)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            if row.hasSource {
                Button {
                    send(.visit(row.id))
                } label: {
                    Image(systemName: "arrow.up.right")
                        .font(Typography.font(.small, weight: .medium))
                        .foregroundStyle(theme.editorFg)
                        .padding(Spacing.xs)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open source")
                .help("Open the source of this output")
            }
        }
        .padding(.horizontal, Spacing.md)
        .padding(.vertical, Spacing.xs)
        .background(selected ? theme.treeSelectionBg.opacity(0.4) : Color.clear)
        .overlay(alignment: .leading) {
            if selected { Rectangle().fill(levelColor(row.level)).frame(width: Spacing.hairline).allowsHitTesting(false) }
        }
        .anatomyPart("listRow")
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("output-drawer-row-\(row.id)")
    }

    private func rowMetadata(level: String, levelColor: Color, subsystem: String, time: String, aligned: Bool = false) -> some View {
        HStack(spacing: Spacing.sm) {
            ZStack(alignment: .leading) {
                if aligned { Text("Warning").hidden() }
                Text(level).foregroundStyle(levelColor)
            }
            ZStack(alignment: .leading) {
                if aligned { Text("Editor").hidden() }
                Text(subsystem).foregroundStyle(theme.chromeSecondaryFg)
            }
            Text(time)
                .foregroundStyle(theme.chromeSecondaryFg)
        }
        .font(Typography.font(.caption, weight: .medium, design: .monospaced))
        .lineLimit(1)
    }

    private func messageText(_ text: String) -> some View {
        Text(text)
            .font(Typography.font(.small, design: .monospaced))
            .foregroundStyle(theme.editorFg)
            .fixedSize(horizontal: false, vertical: true)
            .anatomyPart("listRow.title", text: text, font: .small)
    }

    private func levelColor(_ level: MessageLevel) -> Color {
        switch level {
        case .warning: theme.gutterWarningFg
        case .error: theme.gutterErrorFg
        default: theme.chromeSecondaryFg
        }
    }
}
