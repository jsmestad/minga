import AppKit
import MingaProtocol
import SwiftUI

/// Native Review panel. Its body is a projection of the committed window row store;
/// no ScrollView, local selection, or locally toggled disclosure state.
public struct TaskReviewPaneView: View {
    public enum Action: Equatable, Sendable {
        case intent(windowID: UInt16, generation: UInt64, offer: UInt64, intent: Wire.TaskReviewIntent)
        case scroll(windowID: UInt16, rows: Int16)
    }

    let pane: TaskReviewPane
    let state: TaskReviewPaneState
    let focused: Bool
    let theme: ThemeColors
    let sendAction: ViewActionHandler<Action>?

    public init(pane: TaskReviewPane, state: TaskReviewPaneState, focused: Bool,
                theme: ThemeColors, sendAction: ViewActionHandler<Action>?) {
        self.pane = pane; self.state = state; self.focused = focused
        self.theme = theme; self.sendAction = sendAction
    }

    private var document: Wire.TaskReviewDocument { pane.document }
    private var columnWidth: CGFloat {
        ("M" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: Typography.Step.body.rawValue, weight: .regular)]).width
    }

    public var body: some View {
        GeometryReader { geo in
            let titles = document.pinned.filter { $0.kind == .header }
            let actionRows = document.pinned.filter { $0.kind == .actions }
            // The empty drawer's close action shares its title row, leaving
            // room for both committed next-step rows within the allocated split.
            let inlineHeader = document.offer == 0 && document.nodes.values.contains { $0.kind == .emptyAction }
            let fit = TaskReviewFit(size: geo.size, headerRows: titles.count + (actionRows.isEmpty || inlineHeader ? 0 : 1), columnWidth: columnWidth)
            let rows = pane.bodyRows(capacity: Int(fit.rows))
            let selectionVisible = rows.contains { $0.node.line == document.selectedLine }
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    if inlineHeader, let primary = actionRows.first {
                        HStack(spacing: 0) {
                            ForEach(titles) { node in row(node, bodyRow: nil, selectionVisible: selectionVisible) }
                            headerActions(primary, secondary: Array(actionRows.dropFirst()), compact: false, selectionVisible: selectionVisible)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        ForEach(titles) { node in row(node, bodyRow: nil, selectionVisible: selectionVisible) }
                        if let primary = actionRows.first {
                            ViewThatFits(in: .horizontal) {
                                headerActions(primary, secondary: Array(actionRows.dropFirst()), compact: false, selectionVisible: selectionVisible)
                                    .fixedSize(horizontal: true, vertical: false)
                                headerActions(primary, secondary: Array(actionRows.dropFirst()), compact: true, selectionVisible: selectionVisible)
                                    .fixedSize(horizontal: true, vertical: false)
                                headerActions(primary, secondary: Array(actionRows.dropFirst()), compact: true, minimal: true, selectionVisible: selectionVisible)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .background(theme.roleColor(.surfaceRaised))
                .overlay(alignment: .bottom) { Rectangle().fill(theme.roleColor(.border)).frame(height: Spacing.pixel) }
                .anatomyPart("review.header")

                ForEach(rows) { bodyRow in
                    row(bodyRow.node, bodyRow: bodyRow, selectionVisible: selectionVisible)
                        .background {
                            if document.selectedLine == bodyRow.node.line,
                               let presentation = state.presentation(for: pane.id) {
                                ApprovalKeyboardDrawProbe(state: presentation.selection, offer: document.offer, ownsKeyboard: focused)
                                    .id(ReviewDrawIdentity(generation: document.generation, offer: document.offer))
                                    .allowsHitTesting(false)
                            }
                        }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.roleColor(.surface))
            .overlay(alignment: .trailing) { Rectangle().fill(theme.roleColor(.border)).frame(width: Spacing.pixel) }
            .overlay(alignment: .top) {
                if focused { Rectangle().fill(theme.roleColor(.focus)).frame(height: Spacing.pixel) }
            }
            .overlay {
                ReviewWheelCapture { rows in sendAction?(.scroll(windowID: pane.id, rows: rows)) }
                    .accessibilityHidden(true)
            }
            .onChange(of: FitIdentity(generation: document.generation, fit: fit), initial: true) { _, value in
                if value.fit.rows > 0, value.fit.columns > 0 {
                    sendAction?(.intent(windowID: pane.id, generation: value.generation, offer: 0,
                                        intent: .fit(columns: value.fit.columns, rows: value.fit.rows)))
                }
            }
        }
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review")
        .accessibilityIdentifier("review-pane-\(pane.id)")
        .anatomyPart("review.pane")
    }

    private struct FitIdentity: Equatable {
        let generation: UInt64
        let fit: TaskReviewFit
    }

    /// A newly committed offer needs a new actual draw, even when its selected row occupies the same place.
    private struct ReviewDrawIdentity: Hashable {
        let generation: UInt64
        let offer: UInt64
    }

    /// One logical row; proportional chrome and mono paths occupy the same pitch.
    private func row(_ node: Wire.TaskReview.Node, bodyRow: TaskReviewBodyRow?, selectionVisible: Bool) -> some View {
        let selectedFile = node.kind == .file && pane.selectedFileID == node.id
        let selectedChange = node.kind == .change && document.selectedLine == node.line
        let selectedEmptyAction = node.kind == .emptyAction && bodyRow.map {
            if pane.content.cursorVisible { return Int(pane.content.cursorRow) == $0.viewportRow }
            // The BEAM supplies the primary empty-state action even when
            // there is no visible editor cursor, e.g. an unfocused pane.
            return node.fields.contains { $0.role == .primaryKey }
        } == true
        let fields = node.fields.indices.filter { index in
            let field = node.fields[index]
            return !(field.role == .plain && field.text.allSatisfy(\.isWhitespace))
                && !(node.kind == .change && field.role == .connector)
                && !(node.kind == .emptyAction && (field.role == .action || field.role == .primaryAction))
        }
        let pathIndex = fields.firstIndex { node.fields[$0].role == .file }
        let trailingStart = fields.indices.first { index in
            if node.kind == .file, let pathIndex { return index > pathIndex && trailing(node.fields[fields[index]], in: node) }
            return false
        } ?? fields.endIndex
        return HStack(spacing: Spacing.sm) {
            if node.kind == .change {
                Text(selectedChange ? "›" : " ")
                    .font(Typography.font(.body, weight: .semibold, design: .monospaced))
                    .foregroundStyle(theme.roleColor(.minga))
                    .accessibilityHidden(true)
            }
            ForEach(fields[..<trailingStart], id: \.self) { index in
                fieldView(node, index: index, bodyRow: bodyRow, selectionVisible: selectionVisible)
            }
            Spacer(minLength: Spacing.xs)
            HStack(spacing: Spacing.xs) {
                ForEach(fields[trailingStart...], id: \.self) { index in
                    fieldView(node, index: index, bodyRow: bodyRow, selectionVisible: selectionVisible)
                }
                if selectedChange {
                    Text("current")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.minga))
                        .anatomyPart("review.current", text: "current", font: .small)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, node.kind == .change || node.kind == .diff || node.kind == .summary ? Spacing.section : Spacing.lg)
        .padding(.trailing, Spacing.lg)
        .frame(height: TaskReviewFit.rowPitch)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if selectedFile || selectedEmptyAction {
                RoundedRectangle(cornerRadius: Radius.sm)
                    .fill(theme.roleColor(.mingaShade).opacity(focused ? 1 : 0.5))
                    .padding(.horizontal, Spacing.xs)
                    .anatomyPart("review.emptySelection", enabled: selectedEmptyAction)
            } else if node.kind == .diff, let sign = node.fields.first(where: { $0.role == .added || $0.role == .removed }) {
                Rectangle().fill(ink(sign).opacity(0.10))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selectedFile || selectedChange || selectedEmptyAction ? .isSelected : [])
        .anatomyPart("listRow")
        .anatomyPart("review.row")
    }

    private func trailing(_ field: Wire.TaskReview.Field, in node: Wire.TaskReview.Node) -> Bool {
        guard node.kind == .file else { return false }
        switch field.role {
        case .meta, .addition, .removal: return true
        default: return false
        }
    }

    @ViewBuilder private func fieldView(_ node: Wire.TaskReview.Node, index: Int, bodyRow: TaskReviewBodyRow?, selectionVisible: Bool) -> some View {
        let field = node.fields[index]
        let disclosure = node.kind == .file && field.role == .file ? node.fields.firstIndex { $0.action == 2 } : nil
        let actionIndex = field.action != 0 ? index : disclosure
        if let actionIndex {
            Button { press(node, index: actionIndex) } label: {
                HStack(spacing: Spacing.xs) {
                    fieldLabel(node, index: index, bodyRow: bodyRow)
                    if node.kind == .emptyAction, isKey(field.role),
                       let labelIndex = actionLabelIndex(node, keyIndex: index) {
                        fieldLabel(node, index: labelIndex, bodyRow: bodyRow)
                    }
                }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!available(node.fields[actionIndex], selectionVisible: selectionVisible))
            .accessibilityLabel(field.action == 2 ? "\(document.closedGroups.contains(node.line) ? "Expand" : "Collapse") \(node.fields.first { $0.role == .file }?.text ?? "")" :
                                (node.kind == .emptyAction ? actionLabel(node, keyIndex: index)?.text.trimmingCharacters(in: .whitespaces) ?? field.text : field.text))
            .accessibilityIdentifier("review-field-\(node.id)-\(index)")
            .id(ReviewActionIdentity(generation: document.generation, offer: document.offer, node: node.id, index: index))
        } else {
            fieldLabel(node, index: index, bodyRow: bodyRow)
        }
    }

    /// Scope tracking to the semantic action control, never to the Review pane.
    /// A replacement offer or document must cancel an outstanding mouse-down.
    private struct ReviewActionIdentity: Hashable {
        let generation: UInt64
        let offer: UInt64
        let node: String
        let index: Int
    }

    @ViewBuilder private func fieldLabel(_ node: Wire.TaskReview.Node, index: Int, bodyRow: TaskReviewBodyRow?) -> some View {
        let field = node.fields[index]
        if field.action == 2 {
            Image(systemName: document.closedGroups.contains(node.line) ? "chevron.right" : "chevron.down")
                .font(Typography.font(.symbol, weight: .semibold))
                .foregroundStyle(theme.roleColor(.textMuted))
                .frame(width: Spacing.lg)
                .anatomyPart("review.disclosure")
        } else if node.kind == .file && field.role == .connector && document.sectionIDs.contains(node.parentID) {
            Image(systemName: "chevron.right")
                .font(Typography.font(.symbol, weight: .semibold))
                .foregroundStyle(theme.roleColor(.textMuted))
                .frame(width: Spacing.lg)
                .accessibilityHidden(true)
        } else if field.role == .done && node.kind == .task {
            StateMark(state: .done)
                .frame(width: Spacing.lg, height: Spacing.lg)
                .accessibilityLabel(SpineState.done.word)
                .anatomyPart("review.taskMark")
        } else {
            let step = fontStep(field, node: node)
            Text(attributed(field, bodyRow: bodyRow))
                .font(node.kind == .outcome && field.role == .done
                      ? (WordmarkFont.isAvailable ? .custom(WordmarkFont.postScriptName, fixedSize: step.rawValue) : Typography.font(step, design: .serif).italic())
                      : Typography.font(step, weight: weight(field, node: node), design: mono(field, node: node) ? .monospaced : .default))
                .foregroundStyle(node.kind == .file && !node.expandable && field.role == .file
                                 ? theme.roleColor(.textMuted) : ink(field))
                .lineLimit(1)
                .truncationMode(field.role == .file ? .middle : .tail)
                .layoutPriority(trailing(field, in: node) ? 1 : 0)
                .anatomyPart(part(field, node: node), text: field.text, font: step)
        }
    }

    /// Keys and labels are adjacent semantic fields, not text parsed from a legend.
    private func headerActions(_ node: Wire.TaskReview.Node, secondary: [Wire.TaskReview.Node], compact: Bool,
                               minimal: Bool = false, selectionVisible: Bool) -> some View {
        let allKeys = actionKeys(node)
        let keys = minimal ? allKeys.filter { index in
            let field = node.fields[index]
            return essentialHint(field) || field.isReviewBulkDecision
        } : allKeys
        let overflow = allKeys.filter { !keys.contains($0) }
        return HStack(spacing: compact ? Spacing.sm : Spacing.md) {
            ForEach(keys, id: \.self) { index in
                let key = node.fields[index]
                let label = actionLabel(node, keyIndex: index)
                Button { press(node, index: index) } label: {
                    HStack(spacing: Spacing.xs) {
                        Text(key.text)
                            .font(Typography.font(.small, weight: .semibold, design: .monospaced))
                            .foregroundStyle(ink(key))
                            .anatomyPart("review.hintKey", text: key.text, font: .small)
                        if (!compact || essentialHint(key)), let label {
                            Text(label.text.trimmingCharacters(in: .whitespaces))
                                .font(Typography.font(.small))
                                .foregroundStyle(theme.roleColor(.textMuted))
                                .anatomyPart("review.hintLabel", text: label.text, font: .small)
                        }
                    }
                    .lineLimit(1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!available(key, selectionVisible: selectionVisible))
                .accessibilityLabel(label?.text.trimmingCharacters(in: .whitespaces) ?? key.text)
                .accessibilityHint(key.text)
                .background {
                    if key.isReviewBulkDecision, let presentation = state.presentation(for: pane.id) {
                        ApprovalKeyboardDrawProbe(state: presentation.header, offer: document.offer, ownsKeyboard: focused)
                            .allowsHitTesting(false)
                    }
                }
                .id(ReviewActionIdentity(generation: document.generation, offer: document.offer, node: node.id, index: index))
            }
            if !secondary.isEmpty || !overflow.isEmpty {
                Menu {
                    ForEach([node] + secondary) { group in
                        ForEach(group.id == node.id ? overflow : actionKeys(group), id: \.self) { index in
                            let key = group.fields[index]
                            Button("\(actionLabel(group, keyIndex: index)?.text ?? key.text)  \(key.text)") {
                                press(group, index: index)
                            }
                            .id(ReviewActionIdentity(generation: document.generation, offer: document.offer, node: group.id, index: index))
                            .disabled(!available(key, selectionVisible: selectionVisible))
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(Typography.font(.small))
                        .foregroundStyle(theme.roleColor(.textMuted))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel("More Review actions")
                .id(document.offer)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.lg)
        .frame(height: TaskReviewFit.rowPitch)
        .clipped()
    }

    private func essentialHint(_ field: Wire.TaskReview.Field) -> Bool {
        field.role == .keepKey || field.role == .rejectKey || field.text == "="
    }

    private func actionKeys(_ node: Wire.TaskReview.Node) -> [Int] {
        node.fields.indices.filter { isKey(node.fields[$0].role) }
    }

    private func actionLabelIndex(_ node: Wire.TaskReview.Node, keyIndex: Int) -> Int? {
        node.fields.indices.suffix(from: keyIndex + 1)
            .prefix(while: { !isKey(node.fields[$0].role) })
            .first { node.fields[$0].role == .action || node.fields[$0].role == .primaryAction }
    }

    private func actionLabel(_ node: Wire.TaskReview.Node, keyIndex: Int) -> Wire.TaskReview.Field? {
        actionLabelIndex(node, keyIndex: keyIndex).map { node.fields[$0] }
    }
    private func available(_ field: Wire.TaskReview.Field, selectionVisible: Bool) -> Bool {
        if field.requiresReviewSelection { return document.offer != 0 && selectionVisible }
        if field.isReviewBulkDecision { return document.offer != 0 }
        return true
    }


    func press(_ node: Wire.TaskReview.Node, index: Int) {
        guard state.admitsPointer(document: document, field: node.fields[index]) else { return }
        sendAction?(.intent(windowID: pane.id, generation: document.generation, offer: document.offer,
                            intent: .field(line: node.line, index: UInt16(clamping: index))))
    }

    private func isKey(_ role: Wire.TaskReview.Role) -> Bool {
        [.key, .primaryKey, .keepKey, .rejectKey].contains(role)
    }

    private func ink(_ field: Wire.TaskReview.Field) -> Color {
        switch field.role {
        case .done, .added, .addition, .keepKey: return theme.roleColor(.done)
        case .removed, .removal, .rejectKey: return theme.roleColor(.failure)
        case .blocked: return theme.roleColor(.warning)
        case .key, .primaryKey, .primaryAction: return theme.roleColor(.minga)
        case .meta, .section, .connector, .position, .action: return theme.roleColor(.textMuted)
        case .state:
            if let state = SpineState(wire: field.state) { return theme.stateColor(state) }
            return theme.roleColor(.textMuted)
        default: return theme.roleColor(.text)
        }
    }

    private func fontStep(_ field: Wire.TaskReview.Field, node: Wire.TaskReview.Node) -> Typography.Step {
        if node.kind == .outcome && field.role == .done { return .completion }
        if (node.kind == .task || node.kind == .outcome) && field.role == .title { return .title }
        if [.meta, .action].contains(field.role) || node.kind == .summary { return .small }
        return .body
    }

    private func weight(_ field: Wire.TaskReview.Field, node: Wire.TaskReview.Node) -> Font.Weight {
        field.role == .title || field.role == .section || isKey(field.role) ? .semibold : .regular
    }

    private func mono(_ field: Wire.TaskReview.Field, node: Wire.TaskReview.Node) -> Bool {
        [.file, .hunk, .position, .current, .added, .removed, .diffCode, .connector].contains(field.role)
            || isKey(field.role) || node.kind == .header
    }

    private func part(_ field: Wire.TaskReview.Field, node: Wire.TaskReview.Node) -> String {
        switch field.role {
        case .file: "review.path"
        case .meta, .position: "review.metadata"
        case .section: "review.section"
        case .current: "review.change"
        case .diffCode, .added, .removed: "review.diff"
        case .title: node.kind == .task ? "review.taskTitle" : "review.title"
        default: "review.field"
        }
    }

    /// Highlight source ranges on the actual native field, including when its font is proportional.
    private func attributed(_ field: Wire.TaskReview.Field, bodyRow: TaskReviewBodyRow?) -> AttributedString {
        var result = AttributedString(field.text)
        guard let row = bodyRow else { return result }
        let range = Int(field.firstByte)..<Int(field.lastByte)
        func apply(_ columns: Range<Int>, color: Color) {
            let bytes = row.byteRange(columns: columns).clamped(to: range)
            guard !bytes.isEmpty else { return }
            let localStart = bytes.lowerBound - range.lowerBound
            let localEnd = bytes.upperBound - range.lowerBound
            let utf8 = field.text.utf8
            guard let first = utf8.index(utf8.startIndex, offsetBy: localStart, limitedBy: utf8.endIndex),
                  let last = utf8.index(utf8.startIndex, offsetBy: localEnd, limitedBy: utf8.endIndex),
                  let firstString = String.Index(first, within: field.text),
                  let lastString = String.Index(last, within: field.text),
                  let firstAttr = AttributedString.Index(firstString, within: result),
                  let lastAttr = AttributedString.Index(lastString, within: result) else { return }
            result[firstAttr..<lastAttr].backgroundColor = color
        }
        for match in pane.content.searchMatches where Int(match.row) == row.viewportRow {
            apply(Int(match.startCol)..<Int(match.endCol), color: theme.roleColor(.needsYou).opacity(match.isCurrent ? 0.5 : 0.25))
        }
        if let selection = pane.content.selection,
           (min(Int(selection.startRow), Int(selection.endRow))...max(Int(selection.startRow), Int(selection.endRow))).contains(row.viewportRow) {
            let allColumns = GUIDisplayColumnMap(row.logicalText).displayWidth
            let start: Int
            let end: Int
            switch selection.type {
            case .line:
                start = 0; end = allColumns
            case .block:
                start = Int(min(selection.startCol, selection.endCol))
                end = Int(max(selection.startCol, selection.endCol)) + 1
            case .char:
                start = row.viewportRow > Int(selection.startRow) ? 0 : Int(selection.startCol)
                end = row.viewportRow < Int(selection.endRow) ? allColumns : Int(selection.endCol) + 1
            }
            if end >= start { apply(start..<end, color: theme.selectionBg) }
        }
        if focused && pane.content.cursorVisible && Int(pane.content.cursorRow) == row.viewportRow &&
            (document.selectedLine != row.node.line || pane.content.cursorCol > 0) {
            let col = Int(pane.content.cursorCol)
            apply(col..<(col + 1), color: theme.roleColor(.focus).opacity(0.5))
        }
        return result
    }
}

/// Forward native wheel input as a viewport intent. Only a fractional gesture remainder
/// is local; the next committed anchor, not an independent SwiftUI offset, moves the rows.
private struct ReviewWheelCapture: NSViewRepresentable {
    let scroll: (Int16) -> Void
    func makeNSView(context: Context) -> Capture { Capture() }
    func updateNSView(_ view: Capture, context: Context) { view.scroll = scroll }

    final class Capture: NSView {
        var scroll: ((Int16) -> Void)?
        var remainder: CGFloat = 0

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.window === window, event.type == .scrollWheel else { return nil }
            return super.hitTest(point)
        }

        override func scrollWheel(with event: NSEvent) {
            if event.phase == .began { remainder = 0 }
            let delta = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY / TaskReviewFit.rowPitch : -event.scrollingDeltaY
            remainder += delta
            let rows = Int16(clamping: Int(remainder.rounded(.towardZero)))
            if rows != 0 {
                remainder -= CGFloat(rows)
                scroll?(rows)
            }
            if event.phase == .ended || event.phase == .cancelled { remainder = 0 }
        }
    }
}
