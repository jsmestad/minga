/// Native picker. Popups preserve their top-centred panel and preview; the file
/// switcher uses the shell's bottom drawer slot with the same list and query.

import SwiftUI
import MingaProtocol

public struct PickerOverlay: View {
    public enum Action: Equatable, Sendable {
        case queryChanged(generation: UInt32, editSequence: UInt32, text: String)
        case activateItem(generation: UInt32, activationID: UInt32)
        case openActMenu(generation: UInt32, activationID: UInt32)
        /// The result rows the list shows for one picker generation. The BEAM pages the picker by `rows`.
        case fitChanged(generation: UInt32, rows: UInt16)
    }

    /// The row fit of the open picker: how many result rows its list shows.
    struct Fit: Equatable {
        let generation: UInt32
        let rows: UInt16
    }

    public init(state: PickerState, sendAction: ViewActionHandler<Action>?, sendKey: (@MainActor (UInt32, UInt8) -> Void)? = nil, drawerAvailableHeight: CGFloat? = nil) {
        self.state = state
        self.sendAction = sendAction
        self.sendKey = sendKey
        self.drawerAvailableHeight = drawerAvailableHeight
    }
    public let state: PickerState
    @Environment(\.themeColors) private var theme

    public let sendAction: ViewActionHandler<Action>?
    private let sendKey: (@MainActor (UInt32, UInt8) -> Void)?
    private let drawerAvailableHeight: CGFloat?
    private var isDrawer: Bool { drawerAvailableHeight != nil }
    @State private var drawerViewport: CGRect = .zero

    private let panelWidth: CGFloat = 600
    /// Where a row's label starts: the row inset, the 14pt leading slot and its gap. An empty state's title shares this leading edge.
    static let rowTextLeading: CGFloat = Spacing.md + 14 + Spacing.sm
    static let itemHeight: CGFloat = 24
    /// Status rows stack their description under the label so readiness and plan usage get the full row width.
    static let stackedItemHeight: CGFloat = 40
    /// A section header names the group of the rows below it, such as a model route.
    static let sectionHeaderHeight: CGFloat = 22

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var accessibilityFocus: PickerAccessibilityFocus?

    private var animDuration: Double {
        reduceMotion ? 0 : 0.1
    }

    public var body: some View {
        if state.visible && state.switcherVisible == isDrawer {
            Group {
                if let drawerAvailableHeight {
                    switcherDrawer(availableHeight: drawerAvailableHeight)
                } else {
                    popupPanel
                }
            }
            .transition(.opacity.animation(.easeInOut(duration: animDuration)))
            .onAppear {
                updateAccessibilityFocus()
            }
            .onChange(of: state.visible) { _, _ in
                updateAccessibilityFocus()
            }
            .onChange(of: state.effectiveSelectedIndex) { _, _ in
                updateAccessibilityFocus()
            }
            .onChange(of: currentActivationGeneration) { _, _ in
                updateAccessibilityFocus()
            }
        }
    }

    private var popupPanel: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    searchField

                    Divider()
                        .overlay(theme.popupBorder.opacity(0.3))

                    let totalItemsHeight = Self.listContentHeight(state.items)
                    let maxHeight = geo.size.height * 0.4
                    let listHeight = min(totalItemsHeight, max(maxHeight, 120))
                    resultsList(maxListHeight: listHeight)
                        .onChange(of: Self.fit(state, listHeight: listHeight), initial: true) { _, fit in
                            guard let fit else { return }
                            sendAction?(.fitChanged(generation: fit.generation, rows: fit.rows))
                        }
                    if state.hasPreview && !state.previewLines.isEmpty {
                        Divider().overlay(theme.popupBorder.opacity(0.3))
                        previewPanel(maxHeight: geo.size.height * 0.18)
                    }
                }
                .frame(width: min(panelWidth, geo.size.width - 40))
                .background {
                    let panel = RoundedRectangle(cornerRadius: Radius.md).fill(theme.popupBg)
                    if state.empty == nil {
                        panel
                            .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                    } else {
                        // Empty pickers use an outline without a shadow so the visible editor text at their edges stays readable.
                        panel
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.md)
                        .strokeBorder(theme.popupBorder.opacity(0.4), lineWidth: 1)
                )
                .anatomyPart("picker.panel", enabled: state.empty != nil)
                .padding(.top, Spacing.pixel)

                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func switcherDrawer(availableHeight: CGFloat) -> some View {
        let height = max(availableHeight * TasksDrawerMetrics.defaultShare, TasksDrawerMetrics.minimumHeight)
        return VStack(spacing: 0) {
            Rectangle()
                .fill(theme.popupBorder)
                .frame(height: Spacing.pixel)
                .anatomyPart("drawer.divider")
            switcherHeader
            resultsList(maxListHeight: height - TasksDrawerMetrics.headerHeight - Spacing.pixel - Spacing.sm)
                .padding(.top, Spacing.sm)
                .frame(maxHeight: .infinity, alignment: .top)
                .onChange(of: drawerFit, initial: true) { _, fit in
                    guard let fit else { return }
                    sendAction?(.fitChanged(generation: fit.generation, rows: fit.rows))
                }
        }
        .frame(height: height)
        .background(theme.popupBg)
        .anatomyPart("drawer")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(pickerTitle)
    }

    private var drawerFit: Fit? {
        guard state.activationGeneration > 0 else { return nil }
        let rows = Self.visibleDrawerRows(state.items, viewport: drawerViewport)
        guard rows > 0 else { return nil }
        return Fit(generation: state.activationGeneration, rows: UInt16(clamping: rows))
    }

    /// Count whole rows in the actual scrolled viewport, excluding section headings.
    static func visibleDrawerRows(_ items: [PickerItem], viewport: CGRect) -> Int {
        guard viewport.height > 0 else { return 0 }
        var top: CGFloat = 0
        var count = 0
        for index in items.indices {
            top += headerHeight(items, at: index)
            let bottom = top + itemHeight
            if top >= viewport.minY - 0.5 && bottom <= viewport.maxY + 0.5 {
                count += 1
            }
            if bottom > viewport.maxY { break }
            top = bottom
        }
        return count
    }

    private var switcherHeader: some View {
        HStack(spacing: Spacing.md) {
            Text("\(pickerTitle) ›")
                .font(Typography.font(.emphasis, weight: .semibold))
                .foregroundStyle(theme.accent)
                .lineLimit(1)
                .fixedSize()
                .anatomyPart("drawer.title", text: "\(pickerTitle) ›", font: .emphasis)
            if !state.modePrefix.isEmpty {
                modePrefixBadge
            }
            if !state.listKeys {
                queryField
                    .frame(minWidth: 80, maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    .background {
                        Color.clear
                            .anatomyPart("prompt.query", text: state.query)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
            }
            Text("\(state.filteredCount) of \(state.totalCount)")
                .font(Typography.font(.small))
                .foregroundStyle(theme.popupSecondaryFg)
                .fixedSize()
                .anatomyPart("drawer.count", text: "\(state.filteredCount) of \(state.totalCount)", font: .small)
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                switcherHints(compact: false)
                switcherHints(compact: true)
                ScrollView(.horizontal) {
                    switcherHints(compact: true)
                }
                .scrollIndicators(.hidden)
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, Spacing.lg)
        .frame(height: TasksDrawerMetrics.headerHeight)
        .anatomyPart("drawer.header")
    }

    private func switcherHints(compact: Bool) -> some View {
        HStack(spacing: compact ? Spacing.sm : Spacing.xl) {
            ForEach(Array(state.hints.enumerated()), id: \.offset) { _, hint in
                HStack(spacing: Spacing.xs) {
                    Text(hint.keys)
                        .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.accent)
                    Text(hint.word)
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.popupSecondaryFg)
                }
                .anatomyPart("drawer.hint", text: "\(hint.keys) \(hint.word)", font: .small)
                .accessibilityLabel("\(hint.keys) \(hint.word)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func previewPanel(maxHeight: CGFloat) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                ForEach(state.previewLines) { line in
                    Text(attributedPreviewLine(line))
                        .font(Typography.font(.small, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Spacing.md)
            .textSelection(.enabled)
        }
        .frame(maxHeight: maxHeight)
        .accessibilityLabel("Selected result preview")
    }

    private func attributedPreviewLine(_ line: PreviewLine) -> AttributedString {
        var text = AttributedString()
        for segment in line.segments {
            let color = segment.fgColor
            var span = AttributedString(segment.text)
            span.foregroundColor = Color(
                red: Double((color >> 16) & 255) / 255,
                green: Double((color >> 8) & 255) / 255,
                blue: Double(color & 255) / 255
            )
            if segment.bold {
                span.inlinePresentationIntent = .stronglyEmphasized
            }
            text.append(span)
        }
        return text
    }

    // MARK: - Search field

    @ViewBuilder
    private var searchField: some View {
        HStack(spacing: Spacing.md) {
            Image(systemName: "magnifyingglass")
                .font(Typography.font(.emphasis))
                .foregroundStyle(theme.popupFg.opacity(0.4))

            if !state.modePrefix.isEmpty {
                modePrefixBadge
            }

            if state.listKeys {
                // Nothing to filter, so there is no query to type: the title stands in for the field and the editor view keeps the keyboard.
                Text(pickerTitle)
                    .font(Typography.font(.body))
                    .foregroundStyle(theme.popupFg)
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
            } else {
                queryField
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
            }

            if state.empty != nil {
                Text(state.hints.map { "\($0.keys) \($0.word)" }.joined(separator: "   "))
                    .font(Typography.font(.small))
                    .foregroundStyle(theme.popupFg)
                    .lineLimit(1)
                    .fixedSize()
                    .anatomyPart("picker.hints", text: "move run close", font: .small)
            }

            if state.totalCount > 0 && state.empty == nil {
                Text("\(state.filteredCount)/\(state.totalCount)")
                    .font(Typography.font(.small, design: .monospaced))
                    .foregroundStyle(theme.popupFg.opacity(0.35))
            }
        }
        .padding(.horizontal, Spacing.lg)
        .padding(.vertical, Spacing.md)
    }

    private var queryField: some View {
        PickerQueryField(
            authoritativeText: state.query,
            generation: state.queryGeneration,
            acknowledgedEditSequence: state.acknowledgedQueryEditSeq,
            placeholder: isDrawer ? "" : (state.title.isEmpty ? "Search..." : state.title),
            style: InlineEditFieldStyle(
                textColor: theme.popupFg,
                selectionBackgroundColor: theme.accent.opacity(0.35),
                selectionForegroundColor: theme.popupFg,
                insertionPointColor: theme.accent
            ),
            binds: state.binds,
            sendAction: queryFieldAction,
            completionPending: state.awaitingQueryCompletion,
            awaitingCompletion: { state.awaitingQueryCompletion }
        )
    }

    @ViewBuilder
    private var modePrefixBadge: some View {
        Text("[\(state.modePrefix)]")
            .font(Typography.font(.body, design: .monospaced))
            .foregroundStyle(theme.accent)
            .padding(.horizontal, Spacing.sm)
            .padding(.vertical, Spacing.hairline)
            .background(
                Capsule()
                    .fill(theme.accent.opacity(0.14))
            )
            .accessibilityLabel(Text("Picker mode \(state.modePrefix)"))
    }

    // MARK: - Results list

    @ViewBuilder
    private func resultsList(maxListHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            if case .loading = state.loadStatus {
                HStack(spacing: Spacing.sm) {
                    ProgressView()
                        .controlSize(.small)
                    Text(state.title.isEmpty ? "Loading..." : "\(state.title)...")
                        .font(Typography.font(.emphasis))
                        .foregroundStyle(theme.popupFg.opacity(0.8))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .frame(minHeight: 48)
            } else if case .error(let message) = state.loadStatus {
                Text(message)
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.popupFg)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .frame(minHeight: 48)
            }

            if let empty = state.empty {
                EmptyListHeader(empty: empty, textColor: theme.popupFg, mutedColor: theme.popupFg)
                    .padding(.leading, Self.rowTextLeading)
                    .padding(.trailing, Spacing.md)
                    .padding(.top, EmptyStateMetrics.inset)
                    .padding(.bottom, EmptyStateMetrics.whyToActions)
            }

            if case .ready = state.loadStatus, state.empty == nil, state.items.isEmpty && !state.query.isEmpty {
                Text(isDrawer ? "No matches. Change your query or press Escape to return." : "No matches")
                    .font(Typography.font(.emphasis))
                    .foregroundStyle(theme.popupFg.opacity(0.35))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .frame(maxHeight: maxListHeight)
                    .frame(minHeight: 48)
            } else if !state.items.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 0) {
                            ForEach(state.items) { item in
                                // A section header is presentation only: it is not a button, has no activation identity, and selection, scrolling and clicks address the item below it.
                                if let header = Self.sectionHeader(state.items, at: item.id) {
                                    PickerSectionHeader(title: header)
                                        .anatomyPart("listRow.section", text: header, font: .small, enabled: isDrawer)
                                }
                                if let subheader = Self.subgroupHeader(state.items, at: item.id) {
                                    PickerSubgroupHeader(title: subheader)
                                        .anatomyPart("listRow.section", text: subheader, font: .small, enabled: isDrawer)
                                }
                                Button {
                                    activate(item)
                                } label: {
                                    PickerItemRow(
                                        item: item,
                                        isSelected: item.id == state.effectiveSelectedIndex,
                                        query: state.query,
                                        itemHeight: isDrawer ? Self.itemHeight : Self.rowHeight(item),
                                        isNextStep: state.empty != nil,
                                        isDrawer: isDrawer
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .focusable(false)
                                .disabled(!item.activation.isAvailable)
                                .overlay {
                                    SecondaryClick {
                                        guard item.activation.isAvailable else { return }
                                        sendAction?(.openActMenu(generation: item.activation.generation, activationID: item.activation.activationID))
                                    }
                                    .accessibilityHidden(true)
                                }
                                .accessibilityIdentifier("picker-choice-\(item.activation.generation)-\(item.activation.activationID)")
                                .accessibilityLabel(Text(item.displayLabel))
                                .accessibilityValue(pickerItemAccessibilityValue(item))
                                .accessibilityAddTraits(item.id == state.effectiveSelectedIndex ? .isSelected : [])
                                .accessibilityFocused(
                                    $accessibilityFocus,
                                    equals: .item(item.activation.generation, item.activation.activationID)
                                )
                            }
                        }
                    }
                    .frame(maxHeight: maxListHeight)
                    .onScrollGeometryChange(for: CGRect.self) { geometry in
                        geometry.visibleRect
                    } action: { _, viewport in
                        if isDrawer { drawerViewport = viewport }
                    }
                    .onChange(of: state.effectiveSelectedIndex, initial: isDrawer) { _, newIndex in
                        withAnimation(nil) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                    .onChange(of: state.items.count) { _, _ in
                        withAnimation(nil) {
                            proxy.scrollTo(state.effectiveSelectedIndex, anchor: .center)
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(pickerTitle) choices")
        .accessibilityValue(resultsAccessibilityValue)
    }

    private var pickerTitle: String {
        state.title.isEmpty ? "Picker" : state.title
    }

    private var currentActivationGeneration: UInt32 {
        state.items.first?.activation.generation ?? 0
    }

    private var resultsAccessibilityValue: String {
        switch state.loadStatus {
        case .loading:
            return "Loading"
        case .error(let message):
            return "Error: \(message)"
        case .ready:
            return state.items.isEmpty ? "No choices" : "\(state.items.count) choices"
        }
    }

    /// The row's spoken label: the name, then its status, then its description.
    static func rowAccessibilityLabel(_ item: PickerItem) -> String {
        [item.displayLabel, item.hasStatus ? item.status : "", item.description]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    static func rowHeight(_ item: PickerItem) -> CGFloat {
        item.stacksDescription ? stackedItemHeight : itemHeight
    }

    /// The subgroup to name in a sub-header above `items[index]`, or nil. A sub-header goes above an item whose subgroup is not empty and differs from the previous item's, or whose group changed.
    static func subgroupHeader(_ items: [PickerItem], at index: Int) -> String? {
        guard items.indices.contains(index) else { return nil }
        let item = items[index]
        if item.subgroup.isEmpty { return nil }
        if index > 0 && items[index - 1].group == item.group && items[index - 1].subgroup == item.subgroup { return nil }
        return item.subgroup
    }

    /// The height of the headers drawn above `items[index]`: its section header, its subgroup sub-header, both or neither.
    static func headerHeight(_ items: [PickerItem], at index: Int) -> CGFloat {
        (sectionHeader(items, at: index) == nil ? 0 : sectionHeaderHeight)
            + (subgroupHeader(items, at: index) == nil ? 0 : sectionHeaderHeight)
    }

    /// The group to name in a section header above `items[index]`, or nil. A header goes above an item whose group is not empty and differs from the previous item's.
    static func sectionHeader(_ items: [PickerItem], at index: Int) -> String? {
        guard index >= 0, index < items.count else { return nil }
        let group = items[index].group
        if group.isEmpty { return nil }
        if index > 0 && items[index - 1].group == group { return nil }
        return group
    }

    /// The fit to report for the open picker, or nil while it has no result rows to show.
    static func fit(_ state: PickerState, listHeight: CGFloat) -> Fit? {
        let rows = visibleRowCount(state.items, listHeight: listHeight, selectedIndex: state.effectiveSelectedIndex)
        guard state.visible, state.activationGeneration > 0, rows > 0 else { return nil }
        return Fit(generation: state.activationGeneration, rows: UInt16(clamping: rows))
    }

    /// The number of result rows that fit whole in a list `listHeight` tall.
    ///
    /// The list keeps the highlighted row centered, so the count grows outward from that row, below and above in turn. A row counts only when it fits together with the section header above it. The highlighted row always counts, so a page never moves zero rows.
    static func visibleRowCount(_ items: [PickerItem], listHeight: CGFloat, selectedIndex: Int) -> Int {
        guard !items.isEmpty, listHeight > 0 else { return 0 }
        let selected = min(max(selectedIndex, 0), items.count - 1)
        // Half a point of slack keeps a list sized to exactly N rows from losing one to rounding.
        let budget = listHeight + 0.5
        var used = rowCost(items, at: selected)
        var count = 1
        var below = selected + 1
        var above = selected - 1
        var growBelow = below < items.count
        var growAbove = above >= 0

        while growBelow || growAbove {
            if growBelow {
                let cost = rowCost(items, at: below)
                if used + cost <= budget {
                    used += cost
                    count += 1
                    below += 1
                    growBelow = below < items.count
                } else {
                    growBelow = false
                }
            }
            if growAbove {
                let cost = rowCost(items, at: above)
                if used + cost <= budget {
                    used += cost
                    count += 1
                    above -= 1
                    growAbove = above >= 0
                } else {
                    growAbove = false
                }
            }
        }
        return count
    }

    /// The height one row takes in the list, with the section header drawn above it.
    private static func rowCost(_ items: [PickerItem], at index: Int) -> CGFloat {
        rowHeight(items[index]) + headerHeight(items, at: index)
    }

    /// The unclipped height of every row and section header, which bounds the scrolling list.
    static func listContentHeight(_ items: [PickerItem]) -> CGFloat {
        var height: CGFloat = 0
        for index in items.indices {
            height += rowHeight(items[index]) + headerHeight(items, at: index)
        }
        return height
    }

    private func pickerItemAccessibilityValue(_ item: PickerItem) -> String {
        var values: [String] = []
        values.append(item.id == state.effectiveSelectedIndex ? "selected" : "available")
        if item.isActive {
            values.append("current")
        }
        if item.hasStatus {
            values.append(item.status)
        }
        if !item.activation.isAvailable {
            values.append("unavailable")
        }
        if !item.description.isEmpty {
            values.append(item.description)
        }
        return values.joined(separator: ", ")
    }

    private func activate(_ item: PickerItem) {
        guard item.activation.isAvailable else { return }
        sendAction?(.activateItem(generation: item.activation.generation, activationID: item.activation.activationID))
    }

    private var queryFieldAction: ViewActionHandler<PickerQueryField.Action>? {
        guard let sendAction else { return nil }
        return { action in
            switch action {
            case .queryChanged(let generation, let editSequence, let text):
                state.noteQueryEdit(generation: generation, sequence: editSequence)
                sendAction(.queryChanged(generation: generation, editSequence: editSequence, text: text))
            case .keyPress(let codepoint, let modifiers):
                sendKey?(codepoint, modifiers)
            }
        }
    }

    private func updateAccessibilityFocus() {
        guard state.visible else {
            accessibilityFocus = nil
            return
        }
        guard let item = state.items.first(where: { $0.id == state.effectiveSelectedIndex }),
              item.activation.isAvailable else {
            accessibilityFocus = nil
            return
        }
        accessibilityFocus = .item(item.activation.generation, item.activation.activationID)
    }

}

private enum PickerAccessibilityFocus: Hashable {
    case item(UInt32, UInt32)
}

// MARK: - Section header

/// A non-selectable row that names the group of the items below it.
private struct PickerSectionHeader: View {
    let title: String

    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(title)
                .font(Typography.font(.small, weight: .semibold))
                .foregroundStyle(theme.popupFg.opacity(0.5))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.md)
        .padding(.top, Spacing.xs)
        .frame(height: PickerOverlay.sectionHeaderHeight, alignment: .bottomLeading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A non-selectable row that names a sub-section inside the section above it, such as one Minga task's files under Changed. It is quieter than a section header: regular weight and indented.
private struct PickerSubgroupHeader: View {
    let title: String

    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.sm) {
            Text(title)
                .font(Typography.font(.small))
                .foregroundStyle(theme.popupFg.opacity(0.5))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.leading, Spacing.md + Spacing.lg)
        .padding(.trailing, Spacing.md)
        .padding(.top, Spacing.xs)
        .frame(height: PickerOverlay.sectionHeaderHeight, alignment: .bottomLeading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Picker item row (separate View for observation isolation)

private struct PickerItemRow: View {
    let item: PickerItem
    let isSelected: Bool
    let query: String
    let itemHeight: CGFloat
    let isNextStep: Bool
    let isDrawer: Bool

    @Environment(\.themeColors) private var theme

    var body: some View {
        HStack(spacing: Spacing.sm) {
            leadingSlot
            itemIcon
            if item.stacksDescription && !isDrawer {
                VStack(alignment: .leading, spacing: Spacing.hairline) {
                    HStack(spacing: Spacing.sm) {
                        highlightedLabel
                        Spacer(minLength: 4)
                        itemAnnotation
                        statusChip
                    }
                    highlightedDescription
                }
            } else {
                highlightedLabel

                if !item.description.isEmpty {
                    highlightedDescription
                }

                Spacer(minLength: 4)
                itemAnnotation
                statusChip
            }
        }
        .padding(.horizontal, isDrawer ? Spacing.lg : Spacing.md)
        .frame(height: itemHeight)
        .background(selectionBackground)
        .anatomyPart("listRow.selection", enabled: isDrawer && isSelected)
        .overlay(alignment: .leading) {
            if isDrawer && isSelected {
                RoundedRectangle(cornerRadius: Radius.accent)
                    .fill(theme.accent)
                    .frame(width: TasksDrawerMetrics.selectionEdgeWidth, height: itemHeight - Spacing.xs)
                    .padding(.leading, Spacing.xs)
            }
        }
        .id(item.id)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(PickerOverlay.rowAccessibilityLabel(item)))
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: - Subviews

    /// The leading slot distinguishes the current value from the selection.
    private var leadingSlot: some View {
        Group {
            if item.isActive {
                Image(systemName: "circle.fill")
                    .font(Typography.font(.symbol))
                    .foregroundStyle(theme.accent)
            } else {
                Color.clear
            }
        }
        .frame(width: 14)
        .accessibilityHidden(true)
    }

    /// The BEAM's status text in a tinted chip. The text always carries the meaning; the tone only colors it.
    @ViewBuilder
    private var statusChip: some View {
        if item.hasStatus {
            let tone = statusToneColor(item.statusTone)
            Text(item.status)
                .font(Typography.font(.small, design: .monospaced))
                .foregroundStyle(tone)
                .lineLimit(1)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.pixel)
                .background(
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(tone.opacity(0.12))
                )
                .fixedSize()
                .layoutPriority(1)
        }
    }

    private func statusToneColor(_ tone: Wire.PickerStatusTone) -> Color {
        switch tone {
        case .ready: return theme.gitAddedFg
        case .warn: return theme.gutterWarningFg
        case .error: return theme.gutterErrorFg
        case .checking, .neutral, .absent: return theme.popupFg.opacity(0.5)
        }
    }

    @ViewBuilder
    private var itemIcon: some View {
        if item.hasLeadingIcon {
            Text(item.icon)
                .font(.custom("Symbols Nerd Font Mono", size: Typography.Step.emphasis.rawValue))
                .foregroundStyle(iconColor(item.iconColor))
                .frame(width: 18, alignment: .center)
        }
    }

    @ViewBuilder
    private var itemAnnotation: some View {
        if !item.annotation.isEmpty {
            Text(item.annotation)
                .font(isNextStep ? Typography.monospacedSmall : Typography.font(.small, design: .monospaced))
                .foregroundStyle(isNextStep ? theme.popupFg : theme.popupFg.opacity(0.3))
                .anatomyPart("picker.stepAnnotation", text: item.annotation, font: .small, monospaced: true, enabled: isNextStep)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, Spacing.pixel)
                .background {
                    if !isNextStep {
                        RoundedRectangle(cornerRadius: Radius.sm)
                            .fill(theme.popupFg.opacity(0.06))
                    }
                }
                .layoutPriority(item.hasStatus ? 1 : 0)
        }
    }

    // MARK: - Match highlighting

    @ViewBuilder
    private var highlightedLabel: some View {
        let label = item.displayLabel
        let matchSet = item.displayMatchPositions
        let fg = isSelected ? theme.popupSelFg : theme.popupFg
        let step: Typography.Step = isDrawer ? .body : .small
        let font = isDrawer ? Typography.font(.body, design: .monospaced) : Typography.monospacedSmall

        Group {
            if isNextStep || matchSet.isEmpty {
                Text(label)
                    .font(font)
                    .foregroundStyle(isNextStep ? theme.popupFg : fg)
                    .lineLimit(1)
                    .anatomyPart("picker.stepLabel", text: label, font: step, monospaced: true, enabled: isNextStep)
            } else {
                Text(TextHighlighting.attributedString(
                    label,
                    matchPositions: matchSet,
                    baseFont: font,
                    matchFont: Typography.font(step, weight: .semibold, design: .monospaced),
                    baseColor: Color(fg),
                    matchColor: Color(theme.accent)
                ))
                .lineLimit(1)
            }
        }
        .anatomyPart("listRow.title", text: label, font: .body, monospaced: true, enabled: isDrawer)
    }

    @ViewBuilder
    private var highlightedDescription: some View {
        let desc = item.description
        let descPositions = TextHighlighting.fuzzyMatchPositions(desc, query: query)
        let fg = isSelected ? theme.popupSelFg.opacity(0.6) : (isDrawer ? theme.popupSecondaryFg : theme.popupFg.opacity(0.35))
        let step: Typography.Step = isDrawer ? .small : .body

        Group {
            if descPositions.isEmpty {
                Text(desc)
                    .font(Typography.font(step))
                    .foregroundStyle(fg)
                    .lineLimit(1)
                    .truncationMode(descriptionTruncation)
            } else {
                Text(TextHighlighting.attributedString(
                    desc,
                    matchPositions: descPositions,
                    baseFont: Typography.font(step),
                    matchFont: Typography.font(step, weight: .semibold),
                    baseColor: Color(fg),
                    matchColor: Color(theme.accent)
                ))
                .lineLimit(1)
                .truncationMode(descriptionTruncation)
            }
        }
        .anatomyPart("listRow.meta", text: desc, font: step, enabled: isDrawer)
    }

    /// Paths keep their end (the file name). A row with a status chip keeps the start of its description (the route and account).
    private var descriptionTruncation: Text.TruncationMode {
        item.hasStatus ? .tail : .head
    }

    // MARK: - Helpers

    @ViewBuilder
    private var selectionBackground: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: Radius.sm)
                .fill(theme.popupSelBg.opacity(isNextStep ? 0.35 : 0.7))
                .padding(.horizontal, isDrawer ? Spacing.xs : Spacing.hairline)
        } else {
            Color.clear
        }
    }

    private func iconColor(_ rgb: UInt32) -> Color {
        if rgb == 0 { return theme.popupFg.opacity(0.5) }
        return Color(
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }
}

private func pickerPreviewState() -> PickerState {
    let state = PickerState()
    state.update(
        visible: true,
        selectedIndex: 1,
        filteredCount: 5,
        totalCount: 42,
        title: "Find File",
        query: "edit",
        hasPreview: false,
        rawItems: [
            Wire.PickerItem(iconColor: 0x98BE65, flags: 0, label: "\u{f0e7}editor.ex", description: "lib/minga/editor.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
            Wire.PickerItem(iconColor: 0x98BE65, flags: 0, label: "\u{f0e7}editor_test.exs", description: "test/minga/editor_test.exs", annotation: "test", matchPositions: [1, 2, 3, 4]),
            Wire.PickerItem(iconColor: 0x51AFEF, flags: 0, label: "\u{f0e7}EditorNSView.swift", description: "macos/Sources/EditorNSView.swift", annotation: "swift", matchPositions: [1, 2, 3, 4]),
            Wire.PickerItem(iconColor: 0xECBE7B, flags: 0, label: "\u{f085}edit_mode.ex", description: "lib/minga/mode/edit_mode.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
            Wire.PickerItem(iconColor: 0xC678DD, flags: 0, label: "\u{f0e7}editor_config.ex", description: "lib/minga/editor/config.ex", annotation: "", matchPositions: [1, 2, 3, 4]),
        ],
        modePrefix: ""
    )
    return state
}

#Preview("Picker") {
    let theme = PreviewFixtures.theme()
    ZStack(alignment: .top) {
        theme.editorBg
        PickerOverlay(state: pickerPreviewState(), sendAction: { _ in })
    }
    .frame(width: 700, height: 500)
    .clipped()
    .environment(\.themeColors, theme)
}
