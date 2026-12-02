import Testing
@testable import MingaUI
import MingaProtocol
import CoreGraphics
@testable import Minga

@MainActor
@Suite("PickerState local preview")
struct PickerStateTests {
    private func makeItems(_ count: Int) -> [Wire.PickerItem] {
        (0..<count).map { i in
            Wire.PickerItem(iconColor: 0, flags: 0, label: "item\(i)", description: "", annotation: "", matchPositions: [], activationID: UInt32(i + 1))
        }
    }

    private func populateState(_ state: PickerState, selected: UInt16 = 0, count: Int = 5) {
        state.update(visible: true, selectedIndex: selected, filteredCount: UInt16(count), totalCount: UInt16(count), title: "Test", query: "", hasPreview: false, rawItems: makeItems(count), activationGeneration: 7, keys: defaultKeys)
    }

    private let defaultKeys = [
        Wire.PickerKey(codepoint: 106, modifiers: 0x02, delta: 1),
        Wire.PickerKey(codepoint: 57_353, modifiers: 0, delta: 1),
        Wire.PickerKey(codepoint: 107, modifiers: 0x02, delta: -1),
        Wire.PickerKey(codepoint: 57_352, modifiers: 0, delta: -1)
    ]

    @discardableResult
    private func move(_ state: PickerState, _ direction: Int, sequence: UInt32 = 1) -> Bool {
        state.previewNavigation(codepoint: direction > 0 ? 57_353 : 57_352, modifiers: 0, sequence: sequence)
    }

    @Test("a key moves the preview only when the BEAM listed that exact key as picker movement")
    func previewFollowsTheListedKeys() {
        let state = PickerState()
        populateState(state, selected: 2)

        #expect(state.previewNavigation(codepoint: 106, modifiers: 0x02, sequence: 1))
        #expect(state.effectiveSelectedIndex == 3)
        #expect(!state.previewNavigation(codepoint: 106, modifiers: 0, sequence: 2))
        #expect(state.effectiveSelectedIndex == 2)
        state.acknowledgeNavigation(inputSequence: 2)
        #expect(state.previewNavigation(codepoint: 107, modifiers: 0x02, sequence: 3))
        #expect(state.effectiveSelectedIndex == 1)
        #expect(!state.previewNavigation(codepoint: 57_353, modifiers: 0x01, sequence: 4))
        #expect(state.effectiveSelectedIndex == 2)
    }

    @Test("without listed keys nothing moves the preview, and hiding forgets the keys")
    func noProjectedKeysMeansNoPreview() {
        let state = PickerState()
        state.update(visible: true, selectedIndex: 0, filteredCount: 5, totalCount: 5, title: "Test", query: "", hasPreview: false, rawItems: makeItems(5), activationGeneration: 7)
        #expect(!move(state, 1))

        populateState(state)
        state.hide()
        #expect(state.keys.isEmpty)
    }

    @Test("previewNavigation increments without mutating selectedIndex")
    func previewNavigationDown() {
        let state = PickerState()
        populateState(state, selected: 0)

        let handled = move(state, 1)

        #expect(handled == true)
        #expect(state.effectiveSelectedIndex == 1)
        #expect(state.selectedIndex == 0)
    }

    @Test("previewNavigation decrements from committed index")
    func previewNavigationUp() {
        let state = PickerState()
        populateState(state, selected: 3)

        let handled = move(state, -1)

        #expect(handled == true)
        #expect(state.effectiveSelectedIndex == 2)
        #expect(state.selectedIndex == 3)
    }

    @Test("a one-row preview wraps at the ends only when the picker holds the whole list", arguments: [
        // rows, selected, filtered, next steps, deltas, expected row
        (3, 0, 3, false, [-1], 2),
        (3, 2, 3, false, [1], 0),
        (3, 0, 3, false, [-1, 1], 0),
        (3, 2, 3, false, [1, -1], 2),
        (1, 0, 1, false, [1], 0),
        // The BEAM offers a window of a long list: the row it moves to is not here.
        (5, 0, 250, false, [-1], 0),
        (5, 4, 250, false, [1], 4),
        (5, 3, 250, false, [1], 4),
        // Next-step rows are counted as no matches, and they are the whole list.
        (2, 1, 0, true, [1], 0),
        (2, 0, 0, true, [-1], 1)
    ])
    func previewNavigationWrapsLikeTheBEAM(rows: Int, selected: Int, filtered: Int, nextSteps: Bool, deltas: [Int], expected: Int) {
        let state = PickerState()
        let empty = nextSteps ? Wire.EmptyList(glyph: "", title: "No projects yet.", why: "", selected: 0, actions: []) : nil
        state.update(visible: true, selectedIndex: UInt16(selected), filteredCount: UInt16(filtered), totalCount: UInt16(filtered), title: "Test", query: "", hasPreview: false, rawItems: makeItems(rows), activationGeneration: 7, empty: empty, keys: defaultKeys)

        for delta in deltas { move(state, delta) }

        #expect(state.effectiveSelectedIndex == expected)
        #expect(state.selectedIndex == selected)
        // A key with nothing to preview leaves no preview behind, so the next frame's row is shown as it is.
        if deltas.count == 1 { #expect((state.previewSelectedIndex != nil) == (expected != selected)) }
    }

    @Test("completion holds query input until its raw key is committed even when it changes nothing")
    func completionAcknowledgement() {
        let state = PickerState()
        let completion = Wire.PickerKey(codepoint: 9, modifiers: 0, completesQuery: true)
        state.update(
            visible: true, selectedIndex: 0, filteredCount: 0, totalCount: 0,
            title: "Find file", query: "no matches", hasPreview: false,
            rawItems: [], queryGeneration: 11, keys: [completion]
        )
        state.previewNavigation(codepoint: 9, modifiers: 0, sequence: 42)
        state.acknowledgeNavigation(inputSequence: 41)
        #expect(state.awaitingQueryCompletion)

        state.acknowledgeNavigation(inputSequence: 42)
        #expect(!state.awaitingQueryCompletion)
        #expect(state.query == "no matches")

        state.previewNavigation(codepoint: 9, modifiers: 0, sequence: 43)
        state.hide()
        #expect(!state.awaitingQueryCompletion)
    }

    @Test("update clears preview index")
    func updateClearsPreview() {
        let state = PickerState()
        populateState(state, selected: 0)

        move(state, 1)
        #expect(state.previewSelectedIndex != nil)

        state.updateSelection(generation: 7, selectedItemID: 2)
        #expect(state.previewSelectedIndex == nil)
    }

    @Test("hide clears preview index")
    func hideClearsPreview() {
        let state = PickerState()
        populateState(state, selected: 0)
        move(state, 1)

        state.hide()
        #expect(state.previewSelectedIndex == nil)
    }

    @Test("effectiveSelectedIndex falls back to committed when no preview")
    func effectiveIndexFallback() {
        let state = PickerState()
        populateState(state, selected: 2)

        #expect(state.effectiveSelectedIndex == 2)
    }

    @Test("previewNavigation ignored when picker is hidden")
    func previewNavigationIgnoredWhenHidden() {
        let state = PickerState()
        populateState(state, selected: 0)
        state.hide()

        let handled = move(state, 1)
        #expect(handled == false)
    }

    @Test("consecutive preview moves chain correctly")
    func consecutivePreviewMoves() {
        let state = PickerState()
        populateState(state, selected: 0)

        move(state, 1)
        move(state, 1)
        move(state, 1)

        #expect(state.effectiveSelectedIndex == 3)
        #expect(state.selectedIndex == 0)
    }

    @Test("a preview is retained only for the same offered rows", arguments: [
        ([0, 1, 2], UInt32(7), UInt32(4), 1),
        ([0, 1, 2, 3], UInt32(7), UInt32(5), 0),
        ([0, 1], UInt32(7), UInt32(5), 0),
        ([0, 2, 1], UInt32(7), UInt32(5), 0),
        ([0, 1, 2], UInt32(8), UInt32(4), 0)
    ])
    func previewMatchesOffer(rows: [Int], generation: UInt32, revision: UInt32, expected: Int) {
        let state = PickerState()
        let items = makeItems(4)
        state.update(visible: true, selectedIndex: 0, filteredCount: 3, totalCount: 3, title: "Test", query: "", hasPreview: false, rawItems: Array(items.prefix(3)), activationGeneration: 7, listRevision: 4, keys: defaultKeys)
        #expect(move(state, 1))

        state.update(visible: true, selectedIndex: 0, filteredCount: UInt16(rows.count), totalCount: UInt16(rows.count), title: "Test", query: "", hasPreview: false, rawItems: rows.map { items[$0] }, activationGeneration: generation, listRevision: revision, keys: defaultKeys)
        #expect(state.effectiveSelectedIndex == expected)
    }

    @Test("Enter activates the preview only with BEAM permission and no source prefix", arguments: [
        (true, "", UInt32?.some(2)),
        (false, "", nil),
        (true, "find", nil)
    ])
    func entersOnlyAnAuthorizedPreview(enterSelects: Bool, prefix: String, expected: UInt32?) {
        let state = PickerState()
        state.update(visible: true, selectedIndex: 0, filteredCount: 3, totalCount: 3, title: "Test", query: "", hasPreview: false, rawItems: makeItems(3), modePrefix: prefix, activationGeneration: 7, keys: defaultKeys, enterSelects: enterSelects)
        #expect(move(state, 1))
        #expect(state.previewActivation(codepoint: 13, modifiers: 0)?.activationID == expected)
        #expect(state.previewActivation(codepoint: 13, modifiers: 2) == nil)
    }

    @Test("Return waits for all forwarded movement after crossing the offered window")
    func enterAfterMovingOutsideResults() {
        let state = PickerState()
        let items = makeItems(101)
        state.update(visible: true, selectedIndex: 98, filteredCount: 101, totalCount: 101, title: "Find", query: "", hasPreview: false, rawItems: Array(items.prefix(100)), activationGeneration: 7, listRevision: 1, keys: defaultKeys, enterSelects: true)

        #expect(move(state, 1, sequence: 10))
        #expect(state.previewActivation(codepoint: 13, modifiers: 0)?.activationID == 100)
        #expect(!move(state, 1, sequence: 11))
        #expect(state.effectiveSelectedIndex == 99)
        state.updateSelection(generation: 7, selectedItemID: 100)
        state.acknowledgeNavigation(inputSequence: 10)
        #expect(!move(state, -1, sequence: 12))
        state.acknowledgeNavigation(inputSequence: 11)
        #expect(state.previewActivation(codepoint: 13, modifiers: 0) == nil)

        state.acknowledgeNavigation(inputSequence: 12)
        #expect(move(state, -1, sequence: 13))
        #expect(state.previewActivation(codepoint: 13, modifiers: 0)?.activationID == 99)
    }

    @Test("Return does not select a pre-page row while paging and movement are still queued")
    func returnAfterPaging() {
        let state = PickerState()
        state.update(visible: true, selectedIndex: 0, filteredCount: 12, totalCount: 12, title: "Find", query: "", hasPreview: false, rawItems: makeItems(12), activationGeneration: 7, listRevision: 1, keys: defaultKeys + [Wire.PickerKey(codepoint: 57_363, modifiers: 0, delta: 0)], enterSelects: true)

        #expect(!state.previewNavigation(codepoint: 57_363, modifiers: 0, sequence: 10))
        #expect(!move(state, 1, sequence: 11))
        #expect(state.previewActivation(codepoint: 13, modifiers: 0) == nil)

        state.updateSelection(generation: 7, selectedItemID: 6)
        state.acknowledgeNavigation(inputSequence: 10)
        #expect(!move(state, 1, sequence: 12))
        #expect(state.previewActivation(codepoint: 13, modifiers: 0) == nil)
        state.updateSelection(generation: 7, selectedItemID: 8)
        state.acknowledgeNavigation(inputSequence: 12)
        #expect(move(state, 1, sequence: 13))
        #expect(state.previewActivation(codepoint: 13, modifiers: 0)?.activationID == 9)
    }

    @Test("a local query edit prevents Return from using the list before that edit")
    func returnDuringNativeQueryEdit() {
        let state = PickerState()
        let items = makeItems(4)
        state.update(visible: true, selectedIndex: 0, filteredCount: 4, totalCount: 4, title: "Find", query: "", hasPreview: false, rawItems: items, queryGeneration: 2, activationGeneration: 7, listRevision: 1, keys: defaultKeys, enterSelects: true)
        #expect(move(state, 1, sequence: 10))
        state.noteQueryEdit(generation: 2, sequence: 1)
        #expect(!move(state, 1, sequence: 11))
        #expect(state.previewActivation(codepoint: 13, modifiers: 0) == nil)

        state.update(visible: true, selectedIndex: 1, filteredCount: 2, totalCount: 4, title: "Find", query: "1", hasPreview: false, rawItems: [items[3], items[1]], queryGeneration: 2, acknowledgedQueryEditSeq: 1, activationGeneration: 7, listRevision: 2, keys: defaultKeys, enterSelects: true)
        state.acknowledgeNavigation(inputSequence: 11)
        #expect(move(state, -1, sequence: 12))
        #expect(state.previewActivation(codepoint: 13, modifiers: 0)?.activationID == 4)
    }
}

@MainActor
@Suite("Picker section headers")
struct PickerSectionHeaderTests {
    private func items(_ groups: [String]) -> [PickerItem] {
        var result: [PickerItem] = []
        for (index, group) in groups.enumerated() {
            result.append(PickerItem(id: index, iconColor: 0, label: "item\(index)", description: "", annotation: "", matchPositions: [], group: group))
        }
        return result
    }

    @Test("a header goes above the first item of each group and never above an ungrouped item")
    func headersAtGroupChanges() {
        let list = items(["A", "A", "", "B", "B", "A"])
        var headers: [String?] = []
        for index in list.indices {
            headers.append(PickerOverlay.sectionHeader(list, at: index))
        }
        let expected: [String?] = ["A", nil, nil, "B", nil, "A"]
        #expect(headers == expected)
        #expect(PickerOverlay.sectionHeader(list, at: 6) == nil)
    }

    @Test("a subgroup sub-header goes above the first item of each task inside a section, and adds its own height")
    func subgroupHeadersInsideASection() {
        let list = [
            PickerItem(id: 0, iconColor: 0, label: "mine.ex", description: "", annotation: "", matchPositions: [], group: "Changed"),
            PickerItem(id: 1, iconColor: 0, label: "a.ex", description: "", annotation: "", matchPositions: [], group: "Changed", subgroup: "Minga · One · working"),
            PickerItem(id: 2, iconColor: 0, label: "b.ex", description: "", annotation: "", matchPositions: [], group: "Changed", subgroup: "Minga · One · working"),
            PickerItem(id: 3, iconColor: 0, label: "c.ex", description: "", annotation: "", matchPositions: [], group: "Changed", subgroup: "Minga · Two · done"),
        ]
        let subheaders = list.indices.map { PickerOverlay.subgroupHeader(list, at: $0) }
        let expected: [String?] = [nil, "Minga · One · working", nil, "Minga · Two · done"]
        #expect(subheaders == expected)

        let height: CGFloat = 4 * PickerOverlay.itemHeight + 3 * PickerOverlay.sectionHeaderHeight
        #expect(PickerOverlay.listContentHeight(list) == height)
    }

    @Test("ungrouped lists keep their height; each section header adds its own height")
    func listHeightCountsHeaders() {
        let ungrouped = items(["", "", ""])
        let rows: CGFloat = 3 * PickerOverlay.itemHeight
        #expect(PickerOverlay.listContentHeight(ungrouped) == rows)

        let grouped = items(["A", "A", "B"])
        let withHeaders: CGFloat = rows + 2 * PickerOverlay.sectionHeaderHeight
        #expect(PickerOverlay.listContentHeight(grouped) == withHeaders)
    }

    @Test("the reported fit counts the whole rows the list shows")
    func visibleRowCountForUniformRows() {
        let rows = items(Array(repeating: "", count: 65))
        let height = PickerOverlay.itemHeight

        #expect(PickerOverlay.visibleRowCount(rows, listHeight: 13 * height, selectedIndex: 0) == 13)
        // A partly shown row is not a row the user has seen whole.
        #expect(PickerOverlay.visibleRowCount(rows, listHeight: 13.6 * height, selectedIndex: 30) == 13)
        // The count does not depend on where the highlighted row is.
        #expect(PickerOverlay.visibleRowCount(rows, listHeight: 13 * height, selectedIndex: 64) == 13)
        #expect(PickerOverlay.visibleRowCount(items(["", "", ""]), listHeight: 13 * height, selectedIndex: 1) == 3)
    }

    @Test("section headers take list height, so fewer rows fit")
    func visibleRowCountCountsHeaders() {
        let grouped = items(["A", "A", "B", "B", "C", "C"])
        let height = 4 * PickerOverlay.itemHeight

        #expect(PickerOverlay.visibleRowCount(items(Array(repeating: "", count: 6)), listHeight: height, selectedIndex: 0) == 4)
        // Header A and its two rows fit. Header B fits too, but its first row does not, so that row is not counted.
        #expect(PickerOverlay.visibleRowCount(grouped, listHeight: height, selectedIndex: 0) == 2)

        // A list exactly as tall as two headers and three rows shows the first row of group B whole.
        let threeRows = 2 * PickerOverlay.sectionHeaderHeight + 3 * PickerOverlay.itemHeight
        #expect(PickerOverlay.visibleRowCount(grouped, listHeight: threeRows, selectedIndex: 0) == 3)
    }

    @Test("the highlighted row always counts, and an empty list has no fit")
    func visibleRowCountBounds() {
        let rows = items(["", ""])

        #expect(PickerOverlay.visibleRowCount(rows, listHeight: 1, selectedIndex: 0) == 1)
        #expect(PickerOverlay.visibleRowCount([], listHeight: 240, selectedIndex: 0) == 0)

        let state = PickerState()
        #expect(PickerOverlay.fit(state, listHeight: 240) == nil)
        state.update(visible: true, selectedIndex: 0, filteredCount: 2, totalCount: 2, title: "Grouped", query: "", hasPreview: false, rawItems: [
            Wire.PickerItem(iconColor: 0, flags: 0, label: "a", description: "", annotation: "", matchPositions: [], activationID: 1),
            Wire.PickerItem(iconColor: 0, flags: 0, label: "b", description: "", annotation: "", matchPositions: [], activationID: 2)
        ], activationGeneration: 7)
        #expect(PickerOverlay.fit(state, listHeight: 240) == PickerOverlay.Fit(generation: 7, rows: 2))
    }

    @Test("moving the selection crosses a section boundary in one step because headers are not items")
    func previewNavigationSkipsHeaders() {
        let state = PickerState()
        var raw: [Wire.PickerItem] = []
        let groups = ["A", "A", "B"]
        for (index, group) in groups.enumerated() {
            raw.append(Wire.PickerItem(iconColor: 0, flags: 0, label: "item\(index)", description: "", annotation: "", matchPositions: [], activationID: UInt32(index + 1), group: group))
        }
        state.update(visible: true, selectedIndex: 1, filteredCount: 3, totalCount: 3, title: "Grouped", query: "", hasPreview: false, rawItems: raw, activationGeneration: 7, keys: [.init(codepoint: 57_353, modifiers: 0, delta: 1)])

        #expect(state.items.count == 3)
        #expect(state.items[2].group == "B")
        #expect(state.previewNavigation(codepoint: 57_353, modifiers: 0, sequence: 1))
        #expect(state.effectiveSelectedIndex == 2)
        #expect(state.items[state.effectiveSelectedIndex].activation.activationID == 3)
    }
}
