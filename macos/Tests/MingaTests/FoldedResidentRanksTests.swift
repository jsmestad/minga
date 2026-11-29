import CoreGraphics
import Testing
import MingaProtocol

/// Builds an unwrapped resident window from a row plan, so a store can have fewer or more rows than source lines.
struct FoldedResidentFixture {
    enum Planned {
        /// A normal row standing for one line.
        case line
        /// A closed fold header standing for this many lines.
        case fold(UInt32)
        /// A virtual row standing for no line.
        case virtual
    }

    var plan: [Planned]
    var viewportRows: UInt16 = 10

    /// Rows with their current source lines, and the source-line count of the store.
    var rows: [GUIVisualRow] {
        var result: [GUIVisualRow] = []
        var nextLine: UInt32 = 0
        var groupLine: UInt32 = 0
        for (index, planned) in plan.enumerated() {
            let kind: GUIVisualRow.Kind
            switch planned {
            case .line:
                kind = .normal
                groupLine = nextLine
                nextLine += 1
            case .fold(let count):
                kind = .foldStart(sourceLines: count)
                groupLine = nextLine
                nextLine += count
            case .virtual:
                kind = .virtualLine
            }
            let text: String = switch planned {
            case .line: "line \(groupLine)"
            case .fold: "fold \(groupLine)"
            case .virtual: "virtual"
            }
            result.append(GUIVisualRow(
                kind: kind, rowId: UInt64(index + 1), bufLine: groupLine,
                contentHash: UInt32(index + 1), text: text, spans: []
            ))
        }
        return result
    }

    var lineCount: UInt32 {
        plan.reduce(0) { total, planned in
            switch planned {
            case .line: total + 1
            case .fold(let count): total + count
            case .virtual: total
            }
        }
    }

    func content(anchorTop: UInt32, anchorOffset: UInt16 = 0, mode: ResidentRowStoreMode = .resident) throws -> GUIWindowContent {
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: viewportRows)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: viewportRows), clipRect: rect,
            viewport: GUIViewportSummary(
                top: anchorTop, left: 0, rows: viewportRows, cols: 80, totalLines: lineCount,
                visualRowOffset: UInt32(anchorOffset), totalVisualRows: UInt32(plan.count)
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: anchorTop, anchorLeft: 0,
            anchorVisualRowOffset: anchorOffset, visibleStartLine: anchorTop, visibleEndLine: lineCount,
            overscanStartLine: 0, overscanEndLine: lineCount, contentEpoch: 3, layoutGeneration: 1
        )
        return try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 3,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: mode, rows: rows,
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll
        )
    }

    /// Lines 0 to 9, a fold over lines 10 to 30, then lines 31 to 49: 50 lines in 30 rows.
    static let middle = FoldedResidentFixture(plan: Array(repeating: .line, count: 10) + [.fold(21)] + Array(repeating: .line, count: 19))
    /// A fold over lines 0 to 9, then lines 10 to 19: 20 lines in 11 rows.
    static let start = FoldedResidentFixture(plan: [.fold(10)] + Array(repeating: .line, count: 10), viewportRows: 5)
    /// Lines 0 to 9, then a fold over lines 10 to 19: 20 lines in 11 rows.
    static let end = FoldedResidentFixture(plan: Array(repeating: .line, count: 10) + [.fold(10)], viewportRows: 5)
    /// Lines 0 to 2, folds over lines 3 to 5 and 6 to 9, then lines 10 to 14: 15 lines in 10 rows.
    static let adjacent = FoldedResidentFixture(
        plan: Array(repeating: .line, count: 3) + [.fold(3), .fold(4)] + Array(repeating: .line, count: 5), viewportRows: 4
    )
    /// A virtual row above line 0, a virtual row after line 1, and a fold over lines 3 to 6: 8 lines in 7 rows.
    static let virtual = FoldedResidentFixture(plan: [.virtual, .line, .line, .virtual, .line, .fold(4), .line], viewportRows: 3)
    /// Fifty plain lines in fifty rows.
    static let plain = FoldedResidentFixture(plan: Array(repeating: .line, count: 50))
}

@Suite("Unwrapped resident stores with fewer or more rows than lines (#4388)")
@MainActor struct FoldedResidentRanksTests {
    private func bounds(_ content: GUIWindowContent) throws -> EditorNSView.PresentationScrollBounds {
        EditorNSView.presentationScrollBounds(for: content, scrollPresentation: try #require(content.scrollPresentation))
    }

    /// The line a pointer row shows after a local scroll of `localRows` rows.
    private func pointerLine(_ content: GUIWindowContent, row: Int, localRows: Int) -> UInt32? {
        content.row(atPresentationRow: row + localRows)?.row.bufLine
    }

    @Test("scroll bounds and the max top count rows", arguments: [
        // (fixture, anchor line, max top, payload before, payload after)
        (FoldedResidentFixture.middle, UInt32(5), 29, 5, 15),
        (FoldedResidentFixture.middle, UInt32(33), 29, 13, 7),
        (FoldedResidentFixture.start, UInt32(10), 10, 1, 5),
        (FoldedResidentFixture.end, UInt32(3), 10, 3, 3),
        (FoldedResidentFixture.adjacent, UInt32(6), 9, 4, 2),
        (FoldedResidentFixture.virtual, UInt32(1), 6, 2, 2),
    ])
    func scrollBoundsCountRows(fixture: FoldedResidentFixture, anchor: UInt32, maxTop: Int, before: Int, after: Int) throws {
        let content = try fixture.content(anchorTop: anchor)
        #expect(content.residentMaxTop == maxTop)
        let local = try bounds(content)
        #expect(local.payloadBefore == before)
        #expect(local.payloadAfter == after)
        #expect(local.boundaryAfter == 1)
        #expect(local.boundaryBefore == (before > 0 ? 1 : 0))
    }

    @Test("a top past the last full page may still travel to the last row, never to the last line")
    func pastEndTravelCountsRows() throws {
        // Line 44 is rank 24, past the last full page at rank 20, so the scroll past the end runs to rank 29.
        let pastMaxTop = try bounds(try FoldedResidentFixture.middle.content(anchorTop: 44))
        #expect(pastMaxTop.payloadAfter == 5)
        let atLastRow = try bounds(try FoldedResidentFixture.middle.content(anchorTop: 49))
        #expect(atLastRow.payloadAfter == 0)
        #expect(atLastRow.boundaryAfter == 0)
    }

    @Test("the last row can come to the top locally, in a plain and in a folded store")
    func lastRowReachesTheTop() throws {
        // A plain anchor on the last full page, line 40, can scroll locally until line 49 is at the top.
        let plain = try FoldedResidentFixture.plain.content(anchorTop: 40)
        #expect(plain.residentMaxTop == 49)
        #expect(try bounds(plain).payloadAfter == 49 - 40)
        // A folded anchor on the last full page, line 40 at rank 20, can scroll until rank 29 is at the top: line 49, not rank 49.
        let folded = try FoldedResidentFixture.middle.content(anchorTop: 40)
        #expect(folded.residentAnchorRank == 20)
        #expect(folded.residentMaxTop == 29)
        let travel = try bounds(folded).payloadAfter
        #expect(travel == 29 - 20)
        #expect(folded.rowStore.row(at: 20 + travel)?.bufLine == 49)
    }

    @Test("a fold at the start puts the first line after it at rank 1")
    func foldAtStartHasNothingBefore() throws {
        let inFold = try bounds(try FoldedResidentFixture.start.content(anchorTop: 0))
        #expect(inFold.payloadBefore == 0)
        #expect(inFold.boundaryBefore == 0)
    }

    @Test("the committed anchor resolves to a rank before, on, inside and after a fold", arguments: [
        // (fixture, anchor line, anchor offset, rank)
        (FoldedResidentFixture.middle, UInt32(5), UInt16(0), 5),
        (FoldedResidentFixture.middle, UInt32(10), UInt16(0), 10),
        (FoldedResidentFixture.middle, UInt32(15), UInt16(0), 10),
        (FoldedResidentFixture.middle, UInt32(31), UInt16(0), 11),
        (FoldedResidentFixture.middle, UInt32(33), UInt16(0), 13),
        (FoldedResidentFixture.start, UInt32(0), UInt16(0), 0),
        (FoldedResidentFixture.start, UInt32(4), UInt16(0), 0),
        (FoldedResidentFixture.start, UInt32(15), UInt16(0), 6),
        (FoldedResidentFixture.end, UInt32(9), UInt16(0), 9),
        (FoldedResidentFixture.end, UInt32(19), UInt16(0), 10),
        (FoldedResidentFixture.adjacent, UInt32(3), UInt16(0), 3),
        (FoldedResidentFixture.adjacent, UInt32(8), UInt16(0), 4),
        (FoldedResidentFixture.adjacent, UInt32(10), UInt16(0), 5),
        (FoldedResidentFixture.virtual, UInt32(0), UInt16(0), 0),
        (FoldedResidentFixture.virtual, UInt32(0), UInt16(1), 1),
        (FoldedResidentFixture.virtual, UInt32(1), UInt16(1), 3),
        (FoldedResidentFixture.virtual, UInt32(5), UInt16(0), 5),
        (FoldedResidentFixture.virtual, UInt32(7), UInt16(0), 6),
    ])
    func anchorRank(fixture: FoldedResidentFixture, line: UInt32, offset: UInt16, rank: Int) throws {
        let content = try fixture.content(anchorTop: line, anchorOffset: offset)
        #expect(content.residentAnchorRank == rank)
        #expect(content.wrappedResidentAnchor == nil)
        #expect(content.presentationRowOrigin == rank)
    }

    @Test("a pointer row maps through the local offset to a rank and then to that row's line", arguments: [
        // (fixture, anchor line, anchor offset, local rows, pointer row, line)
        (FoldedResidentFixture.middle, UInt32(5), UInt16(0), 4, 1, UInt32(10)),
        (FoldedResidentFixture.middle, UInt32(5), UInt16(0), 4, 3, UInt32(32)),
        (FoldedResidentFixture.start, UInt32(10), UInt16(0), -1, 0, UInt32(0)),
        (FoldedResidentFixture.end, UInt32(5), UInt16(0), 3, 2, UInt32(10)),
        (FoldedResidentFixture.adjacent, UInt32(0), UInt16(0), 2, 2, UInt32(6)),
        (FoldedResidentFixture.virtual, UInt32(1), UInt16(0), 1, 1, UInt32(2)),
        (FoldedResidentFixture.virtual, UInt32(1), UInt16(0), 1, 0, UInt32(1)),
    ])
    func pointerMapsThroughRank(
        fixture: FoldedResidentFixture, line: UInt32, offset: UInt16, localRows: Int, row: Int, expected: UInt32
    ) throws {
        let content = try fixture.content(anchorTop: line, anchorOffset: offset)
        #expect(pointerLine(content, row: row, localRows: localRows) == expected)
    }

    // MARK: - Re-basing a pending local offset

    /// The rank a pending local offset shows after `next` commits, the way the view reconciles it.
    private func rebasedTop(pending: Int, from previous: GUIWindowContent, to next: GUIWindowContent) throws -> Int {
        let old = try #require(previous.scrollPresentation)
        let new = try #require(next.scrollPresentation)
        let delta = try #require(EditorNSView.wheelAnchorDelta(
            from: .source(line: old.anchorTop, visualRowOffset: old.anchorVisualRowOffset),
            to: .source(line: new.anchorTop, visualRowOffset: new.anchorVisualRowOffset), in: next
        ))
        let remaining = EditorNSView.reconciledUnconfirmedLines(current: pending, anchorDelta: delta)
        // The view bounds the offset by the new store's local scroll bounds.
        let local = try bounds(next)
        return next.presentationRowOrigin + min(max(remaining, -local.payloadBefore), local.payloadAfter)
    }

    private let foldAboveViewport = FoldedResidentFixture(
        plan: Array(repeating: .line, count: 5) + [.fold(10)] + Array(repeating: .line, count: 35)
    )

    @Test("closing a fold above the viewport keeps the shown top on the same buffer row")
    func closingFoldAboveKeepsTopRow() throws {
        let before = try FoldedResidentFixture.plain.content(anchorTop: 30)
        let after = try foldAboveViewport.content(anchorTop: 30)
        #expect(before.rowStore.row(at: before.presentationRowOrigin + 3)?.bufLine == 33)
        let top = try rebasedTop(pending: 3, from: before, to: after)
        #expect(top == 24)
        #expect(after.rowStore.row(at: top)?.bufLine == 33)
    }

    @Test("opening a fold above the viewport keeps the shown top on the same buffer row")
    func openingFoldAboveKeepsTopRow() throws {
        let before = try foldAboveViewport.content(anchorTop: 30)
        let after = try FoldedResidentFixture.plain.content(anchorTop: 30)
        #expect(before.rowStore.row(at: before.presentationRowOrigin + 3)?.bufLine == 33)
        let top = try rebasedTop(pending: 3, from: before, to: after)
        #expect(after.rowStore.row(at: top)?.bufLine == 33)
    }

    @Test("a plain typed edit keeps the pending offset")
    func typedEditKeepsPendingOffset() throws {
        let before = try FoldedResidentFixture.middle.content(anchorTop: 5)
        // Typing changes a row's text, not the rows or the anchor.
        let after = try FoldedResidentFixture.middle.content(anchorTop: 5)
        let top = try rebasedTop(pending: 4, from: before, to: after)
        #expect(top == 9)
        #expect(after.rowStore.row(at: top)?.bufLine == 9)
    }

    @Test("an echo across a closed fold retires exactly the rows it scrolled")
    func echoAcrossFoldRetiresRows() throws {
        // Five rows down from line 8 reach line 33 through the fold over lines 10 to 30.
        let before = try FoldedResidentFixture.middle.content(anchorTop: 8)
        let after = try FoldedResidentFixture.middle.content(anchorTop: 33)
        let delta = EditorNSView.wheelAnchorDelta(
            from: .source(line: 8, visualRowOffset: 0), to: .source(line: 33, visualRowOffset: 0), in: after
        )
        #expect(delta == 5)
        #expect(try rebasedTop(pending: 5, from: before, to: after) == 13)
    }

    @Test("an echo onto a virtual row counts the row offset inside the group")
    func echoOntoVirtualRowCountsOffset() throws {
        let after = try FoldedResidentFixture.virtual.content(anchorTop: 1, anchorOffset: 1)
        let delta = EditorNSView.wheelAnchorDelta(
            from: .source(line: 1, visualRowOffset: 0), to: .source(line: 1, visualRowOffset: 1), in: after
        )
        #expect(delta == 1)
    }

    @Test("an echo whose movement a fold hides cannot be measured", arguments: [
        // (old anchor line, new anchor line): the fold over lines 10 to 30 hides the old line, or both land on its header.
        (UInt32(20), UInt32(23)),
        (UInt32(15), UInt32(15)),
        (UInt32(10), UInt32(23)),
    ])
    func echoHiddenByFoldIsUnmeasured(old: UInt32, new: UInt32) throws {
        let after = try FoldedResidentFixture.middle.content(anchorTop: new)
        #expect(EditorNSView.wheelAnchorDelta(
            from: .source(line: old, visualRowOffset: 0), to: .source(line: new, visualRowOffset: 0), in: after
        ) == nil)
    }

    @Test("an echo from the line a fold starts on to a later row is measured")
    func echoFromFoldHeaderIsMeasured() throws {
        let after = try FoldedResidentFixture.middle.content(anchorTop: 32)
        #expect(EditorNSView.wheelAnchorDelta(
            from: .source(line: 10, visualRowOffset: 0), to: .source(line: 32, visualRowOffset: 0), in: after
        ) == 2)
    }

    @Test("the cursor diagnostic follows the last row of the cursor line or of the fold header that hides it")
    func cursorDiagnosticRow() {
        func row(_ kind: GUIVisualRow.Kind, _ line: UInt32, _ id: UInt64) -> GUIVisualRow {
            GUIVisualRow(kind: kind, rowId: id, bufLine: line, contentHash: UInt32(id), text: "row \(id)", spans: [])
        }
        // A wrapped fold header over lines 4 to 9, then line 10 wrapped once.
        let rows = [
            row(.normal, 3, 1), row(.foldStart(sourceLines: 6), 4, 2), row(.wrapContinuation, 4, 3),
            row(.wrapContinuation, 4, 4), row(.virtualLine, 4, 5), row(.normal, 10, 6), row(.wrapContinuation, 10, 7),
        ]
        #expect(CoreTextMetalRenderer.cursorDiagnosticRowOffset(in: rows, cursorLine: 7) == 3)
        #expect(CoreTextMetalRenderer.cursorDiagnosticRowOffset(in: rows, cursorLine: 4) == 3)
        #expect(CoreTextMetalRenderer.cursorDiagnosticRowOffset(in: rows, cursorLine: 10) == 6)
        #expect(CoreTextMetalRenderer.cursorDiagnosticRowOffset(in: rows, cursorLine: 3) == 0)
        #expect(CoreTextMetalRenderer.cursorDiagnosticRowOffset(in: rows, cursorLine: 11) == nil)
    }

    @Test("a re-based top clamps to the new store's local bounds")
    func rebasedTopClamps() throws {
        // Three rows past the anchor at rank 19 would pass the last full page at rank 20 in the folded store.
        let before = try FoldedResidentFixture.plain.content(anchorTop: 39)
        let after = try FoldedResidentFixture.middle.content(anchorTop: 39)
        #expect(try rebasedTop(pending: 3, from: before, to: after) == 20)
    }

    // MARK: - Fold headers as source rows

    @Test("a fold header is the count-bearing source row of every line its fold hides")
    func foldHeaderShowsHiddenLines() throws {
        let content = try FoldedResidentFixture.middle.content(anchorTop: 5)
        let header = try #require(content.rowStore.row(at: 10))
        #expect(header.rowType == .foldStart)
        #expect(header.showsSourceText)
        for line in UInt32(10)...30 { #expect(header.showsSource(line: line)) }
        #expect(!header.showsSource(line: 9))
        #expect(!header.showsSource(line: 31))
        // The cursor line inside the fold resolves to the header through the store as well.
        #expect(content.rowStore.group(containingSourceLine: 15)?.countRowRank == 10)
        let following = try #require(content.rowStore.row(at: 11))
        #expect(following.bufLine == 31 && following.showsSource(line: 31) && !following.showsSource(line: 15))
    }

    @Test("virtual rows show no source text and match no cursor line")
    func virtualRowsShowNoSource() throws {
        let content = try FoldedResidentFixture.virtual.content(anchorTop: 0)
        for rank in [0, 3] {
            let row = try #require(content.rowStore.row(at: rank))
            #expect(row.rowType == .virtualLine)
            #expect(!row.showsSourceText)
            #expect(!row.showsSource(line: row.bufLine))
        }
    }

    @Test("a fold header gets its line's gutter entry and virtual rows get none")
    func gutterEntriesOnFoldHeader() throws {
        let content = try FoldedResidentFixture.virtual.content(anchorTop: 0)
        let entries = try #require(Wire.GutterEntries.resident(
            contentEpoch: 3, lineCount: FoldedResidentFixture.virtual.lineCount,
            overrides: [Wire.GutterEntry(bufLine: 3, displayType: .foldStart, signType: .none)]
        ))
        let lines = (0..<content.rowStore.count).map { rank in
            content.rowStore.row(at: rank).flatMap { entries.entry(visualRow: $0, rowIndex: rank) }.map(\.bufLine)
        }
        #expect(lines == [nil, 0, 1, nil, 2, 3, 7])
        let header = try #require(content.rowStore.row(at: 5))
        #expect(entries.entry(visualRow: header, rowIndex: 5)?.displayType == .foldStart)
    }

    @Test("the fold range highlight counts the rows of the range", arguments: [
        // (fixture, header line, fold end line, header rank, rows)
        (FoldedResidentFixture.middle, UInt32(5), UInt32(32), 5, 8),
        (FoldedResidentFixture.adjacent, UInt32(2), UInt32(9), 2, 3),
        (FoldedResidentFixture.virtual, UInt32(1), UInt32(2), 2, 3),
        (FoldedResidentFixture.end, UInt32(8), UInt32(19), 8, 3),
        (FoldedResidentFixture.plain, UInt32(4), UInt32(9), 4, 6),
    ])
    func foldRangeRows(fixture: FoldedResidentFixture, header: UInt32, end: UInt32, rank: Int, rows: Int) throws {
        let store = try fixture.content(anchorTop: 0).rowStore
        #expect(CoreTextMetalRenderer.foldRangeRowCount(headerLine: header, foldEndLine: end, headerRank: rank, store: store) == rows)
    }

    @Test("a windowed store keeps the line count for the fold range highlight")
    func windowedFoldRangeCountsLines() throws {
        let store = try ResidentRowStore(rows: FoldedResidentFixture.plain.rows)
        #expect(CoreTextMetalRenderer.foldRangeRowCount(headerLine: 4, foldEndLine: 9, headerRank: 4, store: store) == 6)
    }

    // MARK: - Scroll track

    @Test("the scroll track counts rows and sends the line of the row it lands on")
    func scrollTrackCountsRows() throws {
        let content = try FoldedResidentFixture.middle.content(anchorTop: 5)
        let geometry = try #require(content.paneGeometry)
        let surface = PresentedWindowSurface(content: content, gutter: .none, paneGeometry: geometry, indentGuides: nil)
        let metrics = try #require(EditorScrollTrack.metrics(
            surface: surface, localTransform: EditorLocalPresentationTransform(windowId: 1, offset: CGPoint(x: 0, y: 40)),
            rowPitch: 20
        ))
        #expect(metrics.coordinate == .residentRow)
        #expect(metrics.totalRows == 30)
        #expect(metrics.displayedTop == 7)
        #expect(metrics.maxTop == 29)
        #expect(metrics.presentsLocally)
        // Rank 12 is line 32, and a scroll to line 32 commits rank 12.
        #expect(content.residentLineScrollTarget(nearRank: 12)?.rank == 12)
        #expect(content.residentLineScrollTarget(nearRank: 12)?.line == 32)
        #expect(content.residentLineScrollTarget(nearRank: 10)?.line == 10)
    }

    @Test("a track position on a virtual row snaps to the first row of its group")
    func trackSnapsToGroupStart() throws {
        let content = try FoldedResidentFixture.virtual.content(anchorTop: 0)
        #expect(content.residentLineScrollTarget(nearRank: 3)?.rank == 2)
        #expect(content.residentLineScrollTarget(nearRank: 3)?.line == 1)
        #expect(content.residentLineScrollTarget(nearRank: 0)?.rank == 0)
    }

    // MARK: - Plain files

    private func trackMetrics(_ content: GUIWindowContent) throws -> EditorScrollTrack.Metrics? {
        let surface = PresentedWindowSurface(
            content: content, gutter: .none, paneGeometry: try #require(content.paneGeometry), indentGuides: nil
        )
        return EditorScrollTrack.metrics(surface: surface, localTransform: nil, rowPitch: 20)
    }

    @Test("a plain resident store matches the line arithmetic of a whole-document windowed pane")
    func plainStoreBehavesAsBefore() throws {
        for anchor in [UInt32(0), 5, 30, 40, 45, 49] {
            let resident = try FoldedResidentFixture.plain.content(anchorTop: anchor)
            let windowed = try FoldedResidentFixture.plain.content(anchorTop: anchor, mode: .windowed)
            #expect(resident.residentAnchorRank == Int(anchor))
            #expect(windowed.residentAnchorRank == nil)
            #expect(try bounds(resident) == bounds(windowed))
            for local in [-3, 0, 4] {
                #expect(pointerLine(resident, row: 2, localRows: local) == pointerLine(windowed, row: 2, localRows: local))
            }
            let residentMetrics = try #require(try trackMetrics(resident))
            let windowedMetrics = try #require(try trackMetrics(windowed))
            #expect(residentMetrics.coordinate == .residentRow && windowedMetrics.coordinate == .logicalLine)
            #expect(residentMetrics.totalRows == windowedMetrics.totalRows)
            #expect(residentMetrics.maxTop == windowedMetrics.maxTop)
            #expect(residentMetrics.displayedTop == windowedMetrics.displayedTop)
            #expect(resident.residentLineScrollTarget(nearRank: Int(anchor))?.line == anchor)
        }
        let next = try FoldedResidentFixture.plain.content(anchorTop: 12)
        #expect(EditorNSView.wheelAnchorDelta(
            from: .source(line: 9, visualRowOffset: 0), to: .source(line: 12, visualRowOffset: 0), in: next
        ) == 3)
        // An old anchor that no longer resolves falls back to the line difference.
        #expect(EditorNSView.wheelAnchorDelta(
            from: .source(line: 70, visualRowOffset: 0), to: .source(line: 12, visualRowOffset: 0), in: next
        ) == -58)
    }
}
