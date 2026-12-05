/// Observable picker/command palette state driven by BEAM gui_picker messages.
///
/// Holds all state needed to render the picker overlay: items with match
/// highlighting, annotations, filtered/total counts, preview content,
/// and multi-select marks.

import SwiftUI
import MingaProtocol

public struct PickerActivationIdentity: Equatable, Sendable {
    public init(generation: UInt32, activationID: UInt32) {
        self.generation = generation
        self.activationID = activationID
    }

    public let generation: UInt32
    public let activationID: UInt32

    public var isAvailable: Bool { generation != 0 && activationID != 0 }
}

public struct PickerItem: Identifiable {
    public init(id: Int, activation: PickerActivationIdentity = PickerActivationIdentity(generation: 0, activationID: 0), iconColor: UInt32, label: String, description: String, annotation: String, matchPositions: [UInt16], isActive: Bool = false, status: String = "", statusTone: Wire.PickerStatusTone = .absent, group: String = "", subgroup: String = "") {
        self.id = id
        self.activation = activation
        self.iconColor = iconColor
        self.label = label
        self.description = description
        self.annotation = annotation
        self.matchPositions = matchPositions
        self.isActive = isActive
        self.status = status
        self.statusTone = statusTone
        self.group = group
        self.subgroup = subgroup
    }
    public let id: Int
    public let activation: PickerActivationIdentity
    public let iconColor: UInt32
    public let label: String
    public let description: String
    public let annotation: String
    public let matchPositions: [UInt16]
    /// The item is the current value, such as the current model.
    public let isActive: Bool
    /// BEAM-authored status chip text, such as a model row's readiness and plan usage. Rendered verbatim.
    public let status: String
    public let statusTone: Wire.PickerStatusTone
    /// The BEAM-authored section, such as a model's route. Empty when the item has no section.
    public let group: String
    /// The BEAM-authored sub-section inside the group, such as one Minga task under Changed. Empty when the item has none.
    public let subgroup: String

    /// Whether the row shows a status chip.
    public var hasStatus: Bool {
        !status.isEmpty && statusTone != .absent
    }

    /// A row with a status chip puts its description on a second line and keeps the description's start. A row without one stays inline and keeps the end of a path.
    public var stacksDescription: Bool {
        hasStatus && !description.isEmpty
    }

    /// Whether the label starts with a separate icon glyph.
    public var hasLeadingIcon: Bool {
        guard let first = label.first else { return false }
        return first.isPrivateUseScalar
    }

    /// Extract the leading icon glyph when the label intentionally includes one.
    public var icon: String {
        guard hasLeadingIcon, let first = label.first else { return "" }
        return String(first)
    }

    /// The label text without the leading icon glyph and its spacer.
    public var displayLabel: String {
        String(label.dropFirst(displayPrefixLength))
    }

    /// Match positions adjusted for the visible label after removing an icon prefix.
    /// Only includes positions that fall within the display label range.
    public var displayMatchPositions: Set<Int> {
        Set(matchPositions.compactMap { pos in
            let adjusted = Int(pos) - displayPrefixLength
            return adjusted >= 0 && adjusted < displayLabel.count ? adjusted : nil
        })
    }

    private var displayPrefixLength: Int {
        guard hasLeadingIcon else { return 0 }
        let afterIcon = label.dropFirst()
        return afterIcon.first == " " ? 2 : 1
    }
}

/// A line of preview content with styled segments.
public struct PreviewLine: Identifiable {
    public init(id: Int, segments: [PreviewSegment]) {
        self.id = id
        self.segments = segments
    }
    public let id: Int
    public let segments: [PreviewSegment]
}

public struct PreviewSegment: Identifiable {
    public init(id: Int, text: String, fgColor: UInt32, bold: Bool) {
        self.id = id
        self.text = text
        self.fgColor = fgColor
        self.bold = bold
    }
    public let id: Int
    public let text: String
    public let fgColor: UInt32
    public let bold: Bool
}

@Observable
public final class PickerState {
    public init(visible: Bool = false, selectedIndex: Int = 0, previewSelectedIndex: Int? = nil, filteredCount: Int = 0, totalCount: Int = 0, title: String = "", query: String = "", modePrefix: String = "", hasPreview: Bool = false, loadStatus: Wire.PickerLoadStatus = .ready, items: [PickerItem] = [], previewLines: [PreviewLine] = [], queryGeneration: UInt32 = 0, acknowledgedQueryEditSeq: UInt32 = 0, localPresentationStore: LocalPresentationStore = LocalPresentationStore()) {
        self.localPresentationStore = localPresentationStore
        self.visible = visible
        self.selectedIndex = selectedIndex
        self.previewSelectedIndex = previewSelectedIndex
        self.filteredCount = filteredCount
        self.totalCount = totalCount
        self.title = title
        self.query = query
        self.queryGeneration = queryGeneration
        self.acknowledgedQueryEditSeq = acknowledgedQueryEditSeq
        self.modePrefix = modePrefix
        self.hasPreview = hasPreview
        self.loadStatus = loadStatus
        self.items = items
        self.previewLines = previewLines
        self.activationGeneration = items.first?.activation.generation ?? 0
    }
    @ObservationIgnored private let localPresentationStore: LocalPresentationStore
    public var visible: Bool = false
    public private(set) var presentation: Wire.PickerPresentation = .popup
    public var switcherVisible: Bool { visible && presentation == .switcher }
    public var selectedIndex: Int = 0
    public var previewSelectedIndex: Int?

    public var effectiveSelectedIndex: Int {
        if let preview = previewSelectedIndex, preview >= 0, preview < items.count {
            return preview
        }
        return selectedIndex
    }
    public var filteredCount: Int = 0
    public var totalCount: Int = 0
    public var title: String = ""
    public var query: String = ""
    public var queryGeneration: UInt32 = 0
    public var acknowledgedQueryEditSeq: UInt32 = 0
    public var activationGeneration: UInt32 = 0
    public var modePrefix: String = ""
    public var hasPreview: Bool = false
    public var loadStatus: Wire.PickerLoadStatus = .ready
    public var items: [PickerItem] = []
    public var previewLines: [PreviewLine] = []
    /// Set while the picker offers its source's next steps instead of results: the header says what happened and why, and `items` are the next-step rows.
    public var empty: Wire.EmptyList? = nil
    /// True while the picker has nothing to filter: it takes no text, so the query field steps aside and the editor view's keys (j and k move, q closes) reach the picker.
    public var listKeys: Bool = false
    /// Single-key commands the BEAM resolved in this picker's active scope.
    public private(set) var keys: [Wire.PickerKey] = []
    /// Identity of the currently offered row order within `activationGeneration`.
    public private(set) var listRevision: UInt32 = 0
    private var enterSelects = false
    private var pendingNavigationInput: UInt32?
    private var pendingQueryEdit: UInt32?
    private var completionInput: UInt32?
    var awaitingQueryCompletion: Bool { completionInput != nil }
    /// The displayed key hints, resolved by the BEAM from the live keymap.
    public var hints: [Wire.KeyHint] = []

    public func update(visible: Bool, selectedIndex: UInt16, filteredCount: UInt16, totalCount: UInt16, title: String, query: String, hasPreview: Bool, rawItems: [Wire.PickerItem], modePrefix: String = "", loadStatus: Wire.PickerLoadStatus = .ready, queryGeneration: UInt32 = 0, acknowledgedQueryEditSeq: UInt32 = 0, activationGeneration: UInt32 = 0, listRevision: UInt32 = 0, empty: Wire.EmptyList? = nil, listKeys: Bool = false, keys: [Wire.PickerKey] = [], enterSelects: Bool = false, hints: [Wire.KeyHint] = [], presentation: Wire.PickerPresentation = .popup) {
        if !visible {
            pendingNavigationInput = nil
            completionInput = nil
        }
        if !visible || queryGeneration != self.queryGeneration ||
           pendingQueryEdit.map({ acknowledgedQueryEditSeq >= $0 }) == true {
            pendingQueryEdit = nil
        }
        self.visible = visible
        self.presentation = presentation
        self.empty = empty
        self.listKeys = listKeys
        self.keys = keys
        self.listRevision = listRevision
        self.enterSelects = enterSelects
        self.hints = hints
        self.filteredCount = Int(filteredCount)
        self.totalCount = Int(totalCount)
        self.title = title
        self.query = query
        self.queryGeneration = queryGeneration
        self.acknowledgedQueryEditSeq = acknowledgedQueryEditSeq
        self.modePrefix = modePrefix
        self.hasPreview = hasPreview
        self.loadStatus = loadStatus
        let nextItems = rawItems.enumerated().map { i, item in
            PickerItem(
                id: i,
                activation: PickerActivationIdentity(
                    generation: activationGeneration,
                    activationID: item.activationID
                ),
                iconColor: item.iconColor,
                label: item.label,
                description: item.description,
                annotation: item.annotation,
                matchPositions: item.matchPositions,
                isActive: item.isActive,
                status: item.status,
                statusTone: item.statusTone,
                group: item.group,
                subgroup: item.subgroup
            )
        }
        self.items = nextItems
        self.activationGeneration = activationGeneration
        self.selectedIndex = min(Int(selectedIndex), max(nextItems.count - 1, 0))
        let selectedActivationID = nextItems[safe: self.selectedIndex]?.activation.activationID ?? 0
        let retainedIDs = Set(nextItems.map { String($0.activation.activationID) })
        let effectiveID = localPresentationStore.reconcile(surface: .picker, generation: activationGeneration, listRevision: listRevision, committedItemID: String(selectedActivationID), retainedItemIDs: retainedIDs, visible: visible)
        self.previewSelectedIndex = nextItems.firstIndex(where: { String($0.activation.activationID) == effectiveID }).flatMap { $0 == self.selectedIndex ? nil : $0 }
    }

    public func updateSelection(generation: UInt32, selectedItemID: UInt32) {
        guard generation == activationGeneration else {
            localPresentationStore.discard(.picker)
            previewSelectedIndex = nil
            return
        }
        if let committedIndex = items.firstIndex(where: { $0.activation.activationID == selectedItemID }) {
            selectedIndex = committedIndex
            let retainedIDs = Set(items.map { String($0.activation.activationID) })
            let effectiveID = localPresentationStore.reconcile(surface: .picker, generation: generation, listRevision: listRevision, committedItemID: String(selectedItemID), retainedItemIDs: retainedIDs)
            previewSelectedIndex = items.firstIndex(where: { String($0.activation.activationID) == effectiveID }).flatMap { $0 == committedIndex ? nil : $0 }
        } else {
            localPresentationStore.discard(.picker)
            previewSelectedIndex = nil
        }
    }

    /// Drops any optimistic list move made before the shared menu took keyboard ownership.
    public func discardNavigationPreview() {
        localPresentationStore.discard(.picker)
        previewSelectedIndex = nil
    }

    /// A local text edit can change the offered rows before the next key reaches the BEAM.
    func noteQueryEdit(generation: UInt32, sequence: UInt32) {
        guard generation == queryGeneration else { return }
        pendingQueryEdit = sequence
        discardNavigationPreview()
    }

    public func updatePreview(lines: [Wire.PickerPreviewLine]) {
        self.previewLines = lines.enumerated().map { lineIdx, segments in
            PreviewLine(
                id: lineIdx,
                segments: segments.enumerated().map { segIdx, seg in
                    PreviewSegment(
                        id: segIdx,
                        text: seg.text,
                        fgColor: seg.fgColor,
                        bold: seg.bold
                    )
                }
            )
        }
    }

    public func clearPreview() {
        self.previewLines = []
    }

    /// Whether the BEAM resolved this exact key to a picker command.
    func binds(_ key: KeyPressIdentity) -> Bool {
        keys.contains { $0.codepoint == key.codepoint && $0.modifiers == key.modifiers }
    }

    /// Applies an allowed preview; all other input leaves prediction to the BEAM until acknowledged.
    @discardableResult
    public func previewNavigation(codepoint: UInt32, modifiers: UInt8, sequence: UInt32) -> Bool {
        guard visible else { return false }
        let resolvedKey = keys.first { $0.codepoint == codepoint && $0.modifiers == modifiers }
        if resolvedKey?.completesQuery == true {
            completionInput = sequence
        }
        if pendingNavigationInput != nil || pendingQueryEdit != nil {
            pendingNavigationInput = sequence
            return false
        }
        guard !items.isEmpty, let key = resolvedKey, key.delta != 0 else {
            pendingNavigationInput = sequence
            discardNavigationPreview()
            return false
        }
        let current = effectiveSelectedIndex
        guard let next = previewTarget(from: current, delta: key.delta) else {
            // Keep the last visible highlight, but Return must follow the BEAM past this window.
            pendingNavigationInput = sequence
            return false
        }
        guard next != current else { return false }
        localPresentationStore.setPreview(LocalPresentationIdentity(generation: activationGeneration, listRevision: listRevision, itemID: String(items[next].activation.activationID)), for: .picker)
        previewSelectedIndex = next
        return true
    }

    /// Resumes prediction only after the committed frame includes every key sent while waiting.
    public func acknowledgeNavigation(inputSequence: UInt32) {
        if let completionInput, inputSequence != 0, Int32(bitPattern: inputSequence &- completionInput) >= 0 {
            self.completionInput = nil
        }
        guard let pendingNavigationInput,
              inputSequence != 0, Int32(bitPattern: inputSequence &- pendingNavigationInput) >= 0 else { return }
        self.pendingNavigationInput = nil
        discardNavigationPreview()
    }

    /// Returns the currently previewed row when plain Enter is authorized to activate it.
    public func previewActivation(codepoint: UInt32, modifiers: UInt8) -> PickerActivationIdentity? {
        guard visible, pendingNavigationInput == nil, pendingQueryEdit == nil, enterSelects, modePrefix.isEmpty, codepoint == 13, modifiers == 0,
              let preview = localPresentationStore.preview(for: .picker),
              preview.generation == activationGeneration, preview.listRevision == listRevision,
              let index = previewSelectedIndex, let item = items[safe: index],
              item.activation.isAvailable else { return nil }
        return item.activation
    }

    /// Returns nil when the BEAM moves beyond the window this frontend holds.
    private func previewTarget(from current: Int, delta: Int) -> Int? {
        let next = current + delta
        if items.indices.contains(next) { return next }
        guard holdsWholeList else { return nil }
        return next < 0 ? items.count - 1 : 0
    }

    /// True when `items` are every row the BEAM's selection can reach. The BEAM offers at most a window of a long result list, and counts no matches while the rows are a source's next steps.
    private var holdsWholeList: Bool {
        empty != nil || items.count == filteredCount
    }

    public func hide() {
        localPresentationStore.discard(.picker)
        visible = false
        presentation = .popup
        items = []
        previewLines = []
        previewSelectedIndex = nil
        queryGeneration = 0
        acknowledgedQueryEditSeq = 0
        activationGeneration = 0
        modePrefix = ""
        hasPreview = false
        empty = nil
        listKeys = false
        hints = []
        loadStatus = .ready
        keys = []
        listRevision = 0
        enterSelects = false
        pendingNavigationInput = nil
        pendingQueryEdit = nil
        completionInput = nil
    }
}

private extension Array {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private extension Character {
    var isPrivateUseScalar: Bool {
        unicodeScalars.contains { scalar in
            let value = scalar.value
            return (value >= 0xE000 && value <= 0xF8FF) ||
                (value >= 0xF0000 && value <= 0xFFFFD) ||
                (value >= 0x100000 && value <= 0x10FFFD)
        }
    }
}
