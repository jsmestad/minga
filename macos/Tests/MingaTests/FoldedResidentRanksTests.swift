import CoreGraphics
import simd
import Testing
import MingaProtocol

/// Builds an unwrapped resident window in the protocol 66 shape from a row plan: a row for every source line, closed folds as header rows over hidden line rows.
struct FoldedResidentFixture {
    enum Planned {
        /// A normal row standing for one line.
        case line
        /// A closed fold over this many lines: a header row for its first line, then a hidden row for each other line.
        case fold(UInt32)
        /// A virtual row standing for no line.
        case virtual
    }

    var plan: [Planned]
    var viewportRows: UInt16 = 10
    /// Gutter cells left of the text: line numbers, then three sign-and-fold cells. Zero draws no gutter.
    var gutterCols: UInt16 = 0

    /// Store rows with their current source lines, and the store indices the folds hide.
    private var layout: (rows: [GUIVisualRow], hidden: [(startRow: UInt32, rowCount: UInt32)]) {
        var rows: [GUIVisualRow] = []
        var hidden: [(startRow: UInt32, rowCount: UInt32)] = []
        var nextLine: UInt32 = 0
        var groupLine: UInt32 = 0
        func append(_ kind: GUIVisualRow.Kind, line: UInt32, text: String) {
            let id = UInt64(rows.count + 1)
            rows.append(GUIVisualRow(kind: kind, rowId: id, bufLine: line, contentHash: UInt32(id), text: text, spans: []))
        }
        for planned in plan {
            switch planned {
            case .line:
                groupLine = nextLine
                append(.normal, line: groupLine, text: "line \(groupLine)")
                nextLine += 1
            case .fold(let count):
                groupLine = nextLine
                append(.foldStart(sourceLines: 1), line: groupLine, text: "fold \(groupLine)")
                if count > 1 { hidden.append((UInt32(rows.count), count - 1)) }
                for offset in 1..<max(count, 1) {
                    append(.normal, line: groupLine + offset, text: "line \(groupLine + offset)")
                }
                nextLine += count
            case .virtual:
                append(.virtualLine, line: groupLine, text: "virtual")
            }
        }
        return (rows, hidden)
    }

    /// Every store row, hidden or not.
    var rows: [GUIVisualRow] { layout.rows }

    /// The hidden-row list the BEAM would send for this plan.
    var hiddenRows: HiddenRowRanges { HiddenRowRanges(ranges: layout.hidden) ?? .empty }

    var lineCount: UInt32 {
        plan.reduce(0) { total, planned in
            switch planned {
            case .line: total + 1
            case .fold(let count): total + count
            case .virtual: total
            }
        }
    }

    /// The window anchored on `anchorTop`. `hiddenRows` replaces the plan's list, for frames the transaction must reject.
    func content(
        anchorTop: UInt32, anchorOffset: UInt16 = 0, mode: ResidentRowStoreMode = .resident, hiddenRows: HiddenRowRanges? = nil,
        epoch: UInt32 = 3
    ) throws -> GUIWindowContent {
        let rows = rows
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: viewportRows)
        let gutterRect = GUICellRect(row: 0, col: 0, width: gutterCols, height: viewportRows)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect,
            textRect: GUICellRect(row: 0, col: gutterCols, width: 80 - gutterCols, height: viewportRows),
            gutterRect: gutterRect, clipRect: rect,
            viewport: GUIViewportSummary(
                top: anchorTop, left: 0, rows: viewportRows, cols: 80 - gutterCols, totalLines: lineCount,
                visualRowOffset: UInt32(anchorOffset), totalVisualRows: UInt32(rows.count)
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: gutterCols == 0 ? 0 : gutterCols - 3, signColWidth: gutterCols == 0 ? 0 : 3),
            hitRegions: gutterCols == 0 ? [] : [GUIHitRegion(kind: .gutter, rect: gutterRect, windowId: 1)]
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: anchorTop, anchorLeft: 0,
            anchorVisualRowOffset: anchorOffset, visibleStartLine: anchorTop, visibleEndLine: lineCount,
            overscanStartLine: 0, overscanEndLine: lineCount, contentEpoch: epoch, layoutGeneration: 1
        )
        return try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: epoch,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: mode, rows: rows,
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll,
            hiddenRows: hiddenRows ?? (mode == .resident ? self.hiddenRows : .empty)
        )
    }

    /// The gutter the BEAM sends for this plan when `gutterCols` is set: line numbers, and a fold mark on each fold's header, closed unless its line is in `openHeaders`.
    func gutter(openHeaders: Set<UInt32> = [], epoch: UInt32 = 3) throws -> Wire.WindowGutter {
        var headers: [Wire.GutterEntry] = []
        var line: UInt32 = 0
        for planned in plan {
            switch planned {
            case .line: line += 1
            case .virtual: break
            case .fold(let count):
                let type: Wire.GutterDisplayType = openHeaders.contains(line) ? .foldOpen : .foldStart
                headers.append(Wire.GutterEntry(bufLine: line, displayType: type, signType: .none, foldEndLine: line + count - 1))
                line += count
            }
        }
        return Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: viewportRows, isActive: true, contentWidth: 80,
            cursorLine: 0, lineNumberStyle: .absolute, lineNumberWidth: UInt8(gutterCols - 3), signColWidth: 3,
            entries: try #require(Wire.GutterEntries.resident(contentEpoch: epoch, lineCount: lineCount, overrides: headers))
        )
    }

    /// Lines 0 to 9, a fold over lines 10 to 30, then lines 31 to 49: 50 rows, 30 of them visible.
    static let middle = FoldedResidentFixture(plan: Array(repeating: .line, count: 10) + [.fold(21)] + Array(repeating: .line, count: 19))
    /// A fold over lines 0 to 9, then lines 10 to 19: 20 rows, 11 visible.
    static let start = FoldedResidentFixture(plan: [.fold(10)] + Array(repeating: .line, count: 10), viewportRows: 5)
    /// Lines 0 to 9, then a fold over lines 10 to 19: 20 rows, 11 visible.
    static let end = FoldedResidentFixture(plan: Array(repeating: .line, count: 10) + [.fold(10)], viewportRows: 5)
    /// Lines 0 to 2, folds over lines 3 to 5 and 6 to 9, then lines 10 to 14: 15 rows, 10 visible.
    static let adjacent = FoldedResidentFixture(
        plan: Array(repeating: .line, count: 3) + [.fold(3), .fold(4)] + Array(repeating: .line, count: 5), viewportRows: 4
    )
    /// A virtual row above line 0, a virtual row after line 1, and a fold over lines 3 to 6: 10 rows, 7 visible.
    static let virtual = FoldedResidentFixture(plan: [.virtual, .line, .line, .virtual, .line, .fold(4), .line], viewportRows: 3)
    /// Fifty plain lines in fifty rows.
    static let plain = FoldedResidentFixture(plan: Array(repeating: .line, count: 50))
}

@Suite("Unwrapped resident stores whose closed folds hide rows (#4388)")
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
        // The payload after runs from the anchor's rank to the max top, the last row at the top, as the BEAM's limit does.
        (FoldedResidentFixture.middle, UInt32(5), 29, 5, 24),
        (FoldedResidentFixture.middle, UInt32(33), 29, 13, 16),
        (FoldedResidentFixture.start, UInt32(10), 10, 1, 9),
        (FoldedResidentFixture.end, UInt32(3), 10, 3, 7),
        (FoldedResidentFixture.adjacent, UInt32(6), 9, 4, 5),
        (FoldedResidentFixture.virtual, UInt32(1), 6, 2, 4),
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

    @Test("a diagnostic overview mark counts visible ranks, so a line a closed fold hides marks its header")
    func overviewMarksUseVisibleRanks() throws {
        let content = try FoldedResidentFixture.middle.content(anchorTop: 5)
        let geometry = try #require(content.paneGeometry)
        let surface = PresentedWindowSurface(content: content, gutter: .none, paneGeometry: geometry, indentGuides: nil)
        let metrics = try #require(EditorScrollTrack.metrics(surface: surface, localTransform: nil, rowPitch: 10))
        #expect(metrics.coordinate == .residentRow)
        #expect(metrics.totalRows == 30)
        let position = { EditorScrollTrack.trackPosition(ofSourceLine: $0, in: content, metrics: metrics) }
        #expect(position(9) == 9)
        #expect(position(20) == 10)
        #expect(position(44) == 24)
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
        #expect(folded.row(atPresentationRow: travel)?.row.bufLine == 49)
    }

    @Test("a windowed pane that covers the document counts a fold below the top as one row at its last top")
    func windowedFoldBelowTopCountsRows() throws {
        // Lines 0 to 39, then a fold over lines 40 to 49 sent as its header row only: 41 rows for 50 lines.
        var rows = (0..<40).map { line in
            GUIVisualRow(kind: .normal, rowId: UInt64(line + 1), bufLine: UInt32(line), contentHash: UInt32(line + 1), text: "line \(line)", spans: [])
        }
        rows.append(GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 41, bufLine: 40, contentHash: 41, text: "fold 40", spans: []))
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 10)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: rect, gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 10),
            clipRect: rect,
            viewport: GUIViewportSummary(top: 31, left: 0, rows: 10, cols: 80, totalLines: 50, visualRowOffset: 0, totalVisualRows: 41),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: 31, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 31, visibleEndLine: 50, overscanStartLine: 0, overscanEndLine: 50, contentEpoch: 3, layoutGeneration: 1
        )
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 3, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: .windowed, rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll, hiddenRows: .empty
        )
        // The BEAM's last top is the fold's header, the 41st visible line: nine rows on from line 31, not eighteen lines.
        #expect(try bounds(content).payloadAfter == 9)
        #expect(content.row(atPresentationRow: 9)?.row.bufLine == 40)
    }

    @Test("a windowed pane that covers the document stops at the last line of text, not the empty line after a final newline", arguments: [
        (true, 17),
        (false, 18),
    ])
    func windowedLastTopIsTheLastLineOfText(finalNewline: Bool, after: Int) throws {
        // Lines 0 to 49; with a final newline line 49 is the empty line after it, and line 48 is the last line of text.
        let rows = (0..<50).map { line in
            let text = finalNewline && line == 49 ? "" : "line \(line)"
            return GUIVisualRow(kind: .normal, rowId: UInt64(line + 1), bufLine: UInt32(line), contentHash: UInt32(line + 1), text: text, spans: [])
        }
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 10)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: rect, gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 10),
            clipRect: rect,
            viewport: GUIViewportSummary(top: 31, left: 0, rows: 10, cols: 80, totalLines: 50, visualRowOffset: 0, totalVisualRows: 50),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: 31, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 31, visibleEndLine: 50, overscanStartLine: 0, overscanEndLine: 50, contentEpoch: 3, layoutGeneration: 1
        )
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 3, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: .windowed, rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll, hiddenRows: .empty
        )
        #expect(try bounds(content).payloadAfter == after)
    }

    @Test("a windowed pane stops on a closed fold's header when the fold ends on the last line of text")
    func windowedLastTopIsAFoldEndingOnTheLastLineOfText() throws {
        // Lines 0 to 49, a closed fold over lines 50 to 59 sent as its header row only, then the empty line 60 after the
        // final newline: 52 rows for 61 lines. The BEAM's last top is the header, which shows line 59.
        var rows = (0..<50).map { line in
            GUIVisualRow(kind: .normal, rowId: UInt64(line + 1), bufLine: UInt32(line), contentHash: UInt32(line + 1), text: "line \(line)", spans: [])
        }
        rows.append(GUIVisualRow(kind: .foldStart(sourceLines: 10), rowId: 51, bufLine: 50, contentHash: 51, text: "fold 50", spans: []))
        rows.append(GUIVisualRow(kind: .normal, rowId: 52, bufLine: 60, contentHash: 52, text: "", spans: []))
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 10)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: rect, gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 10),
            clipRect: rect,
            viewport: GUIViewportSummary(top: 31, left: 0, rows: 10, cols: 80, totalLines: 61, visualRowOffset: 0, totalVisualRows: 52),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: 31, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 31, visibleEndLine: 61, overscanStartLine: 0, overscanEndLine: 61, contentEpoch: 3, layoutGeneration: 1
        )
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 3, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: .windowed, rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry, scrollPresentation: scroll, hiddenRows: .empty
        )
        #expect(content.windowedLastTextLineIndex == 50)
        #expect(try bounds(content).payloadAfter == 50 - 31)
    }

    @Test("a fold at the start puts the first line after it at rank 1")
    func foldAtStartHasNothingBefore() throws {
        let inFold = try bounds(try FoldedResidentFixture.start.content(anchorTop: 0))
        #expect(inFold.payloadBefore == 0)
        #expect(inFold.boundaryBefore == 0)
    }

    @Test("the committed anchor resolves to a visible rank before, on and after a fold", arguments: [
        // (fixture, anchor line, anchor offset, visible rank)
        (FoldedResidentFixture.middle, UInt32(5), UInt16(0), 5),
        (FoldedResidentFixture.middle, UInt32(10), UInt16(0), 10),
        (FoldedResidentFixture.middle, UInt32(31), UInt16(0), 11),
        (FoldedResidentFixture.middle, UInt32(33), UInt16(0), 13),
        (FoldedResidentFixture.start, UInt32(0), UInt16(0), 0),
        (FoldedResidentFixture.start, UInt32(15), UInt16(0), 6),
        (FoldedResidentFixture.end, UInt32(9), UInt16(0), 9),
        (FoldedResidentFixture.end, UInt32(10), UInt16(0), 10),
        (FoldedResidentFixture.adjacent, UInt32(3), UInt16(0), 3),
        (FoldedResidentFixture.adjacent, UInt32(6), UInt16(0), 4),
        (FoldedResidentFixture.adjacent, UInt32(10), UInt16(0), 5),
        (FoldedResidentFixture.virtual, UInt32(0), UInt16(0), 0),
        (FoldedResidentFixture.virtual, UInt32(0), UInt16(1), 1),
        (FoldedResidentFixture.virtual, UInt32(1), UInt16(1), 3),
        (FoldedResidentFixture.virtual, UInt32(3), UInt16(0), 5),
        (FoldedResidentFixture.virtual, UInt32(7), UInt16(0), 6),
    ])
    func anchorRank(fixture: FoldedResidentFixture, line: UInt32, offset: UInt16, rank: Int) throws {
        let content = try fixture.content(anchorTop: line, anchorOffset: offset)
        #expect(content.residentAnchorRank == rank)
        #expect(content.wrappedResidentAnchor == nil)
        #expect(content.presentationRowOrigin == rank)
    }

    @Test("an anchor on a hidden line has no rank, and presentation falls back to the fold header", arguments: [
        // (fixture, hidden anchor line, header rank)
        (FoldedResidentFixture.middle, UInt32(15), 10),
        (FoldedResidentFixture.start, UInt32(4), 0),
        (FoldedResidentFixture.end, UInt32(19), 10),
        (FoldedResidentFixture.adjacent, UInt32(8), 4),
    ])
    func hiddenAnchorHasNoRank(fixture: FoldedResidentFixture, line: UInt32, header: Int) throws {
        let content = try fixture.content(anchorTop: line)
        #expect(content.residentAnchorRank == nil)
        #expect(content.residentRank(anchorLine: line, visualRowOffset: 0) == nil)
        #expect(content.presentationRowOrigin == header)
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
        #expect(after.rowStore.row(at: after.hiddenRows.storeIndex(ofVisibleRank: top))?.bufLine == 33)
    }

    @Test("opening a fold above the viewport keeps the shown top on the same buffer row")
    func openingFoldAboveKeepsTopRow() throws {
        let before = try foldAboveViewport.content(anchorTop: 30)
        let after = try FoldedResidentFixture.plain.content(anchorTop: 30)
        #expect(before.row(atPresentationRow: 3)?.row.bufLine == 33)
        let top = try rebasedTop(pending: 3, from: before, to: after)
        #expect(after.rowStore.row(at: after.hiddenRows.storeIndex(ofVisibleRank: top))?.bufLine == 33)
    }

    @Test("a fold toggled above the viewport under an unchanged anchor leaves no residual motion", arguments: [false, true])
    func foldToggleAboveUnderSameAnchorIsStill(closing: Bool) throws {
        let plain = try FoldedResidentFixture.plain.content(anchorTop: 30)
        let folded = try foldAboveViewport.content(anchorTop: 30)
        let (before, after) = closing ? (plain, folded) : (folded, plain)
        // The store keeps its size: only the header row and the hidden list change.
        #expect(before.rowStore.count == after.rowStore.count)
        #expect(EditorNSView.wheelAnchorDelta(
            from: .source(line: 30, visualRowOffset: 0), to: .source(line: 30, visualRowOffset: 0), in: after
        ) == 0)
        // The same rows show at the same presentation rows before and after.
        for row in -2...4 {
            #expect(before.row(atPresentationRow: row)?.row.bufLine == after.row(atPresentationRow: row)?.row.bufLine)
        }
    }

    @Test("a plain typed edit keeps the pending offset")
    func typedEditKeepsPendingOffset() throws {
        let before = try FoldedResidentFixture.middle.content(anchorTop: 5)
        // Typing changes a row's text, not the rows or the anchor.
        let after = try FoldedResidentFixture.middle.content(anchorTop: 5)
        let top = try rebasedTop(pending: 4, from: before, to: after)
        #expect(top == 9)
        #expect(after.rowStore.row(at: after.hiddenRows.storeIndex(ofVisibleRank: top))?.bufLine == 9)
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
        // (old anchor line, new anchor line): the fold over lines 10 to 30 hides one of them.
        (UInt32(20), UInt32(33)),
        (UInt32(15), UInt32(10)),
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
        // Fifteen rows past the anchor at rank 19 would pass the last row at rank 29 in the folded store, though not in the plain one.
        let before = try FoldedResidentFixture.plain.content(anchorTop: 39)
        let after = try FoldedResidentFixture.middle.content(anchorTop: 39)
        #expect(before.residentMaxTop == 49)
        #expect(try rebasedTop(pending: 15, from: before, to: after) == 29)
    }

    // MARK: - Fold headers as source rows

    @Test("a resident fold header stands for its own line, and every hidden line keeps its own hidden row")
    func foldHeaderStandsForItsLine() throws {
        let content = try FoldedResidentFixture.middle.content(anchorTop: 5)
        let header = try #require(content.rowStore.row(at: 10))
        #expect(header.rowType == .foldStart)
        #expect(header.sourceLineCount == 1)
        #expect(header.showsSourceText)
        #expect(header.showsSource(line: 10))
        #expect(!header.showsSource(line: 11))
        for line in 11...30 {
            #expect(content.rowStore.group(containingSourceLine: line)?.countRowRank == line)
            #expect(content.hiddenRows.isHidden(storeIndex: line))
        }
        #expect(content.rowStore.row(at: 31)?.bufLine == 31)
        #expect(content.hiddenRows.visibleRank(ofStoreIndex: 31) == 11)
    }

    @Test("an unwrapped resident store rejects a fold header that stands for more than its line")
    func residentFoldHeaderCountsOne() throws {
        let header = GUIVisualRow(kind: .foldStart(sourceLines: 3), rowId: 1, bufLine: 0, contentHash: 1, text: "fold", spans: [])
        #expect(throws: ResidentRowStoreError.foldHeaderSpansLinesInUnwrappedStore(rowID: 1)) {
            _ = try ResidentRowStore(rows: [header], mode: .resident)
        }
        // A windowed store keeps the v65 header that stands for its whole fold.
        #expect(try ResidentRowStore(rows: [header], mode: .windowed).count == 1)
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
        let presented = content.presentedRows(visibleRanks: 0..<content.presentationRowCount)
        let lines = zip(presented.rows, presented.storeIndices).map { row, index in
            entries.entry(visualRow: row, rowIndex: index).map(\.bufLine)
        }
        #expect(lines == [nil, 0, 1, nil, 2, 3, 7])
        #expect(presented.storeIndices == [0, 1, 2, 3, 4, 5, 9])
        let header = try #require(content.rowStore.row(at: 5))
        #expect(entries.entry(visualRow: header, rowIndex: 5)?.displayType == .foldStart)
    }

    @Test("the fold range highlight counts the visible rows of the range", arguments: [
        // (fixture, header line, fold end line, header store index, rows)
        (FoldedResidentFixture.middle, UInt32(5), UInt32(32), 5, 8),
        (FoldedResidentFixture.adjacent, UInt32(2), UInt32(9), 2, 3),
        (FoldedResidentFixture.virtual, UInt32(1), UInt32(2), 2, 3),
        (FoldedResidentFixture.end, UInt32(8), UInt32(19), 8, 3),
        (FoldedResidentFixture.plain, UInt32(4), UInt32(9), 4, 6),
    ])
    func foldRangeRows(fixture: FoldedResidentFixture, header: UInt32, end: UInt32, index: Int, rows: Int) throws {
        let content = try fixture.content(anchorTop: 0)
        #expect(CoreTextMetalRenderer.foldRangeRowCount(
            headerLine: header, foldEndLine: end, headerIndex: index, store: content.rowStore, hiddenRows: content.hiddenRows
        ) == rows)
    }

    @Test("a windowed store keeps the line count for the fold range highlight")
    func windowedFoldRangeCountsLines() throws {
        let store = try ResidentRowStore(rows: FoldedResidentFixture.plain.rows)
        #expect(CoreTextMetalRenderer.foldRangeRowCount(headerLine: 4, foldEndLine: 9, headerIndex: 4, store: store, hiddenRows: .empty) == 6)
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

    @Test("a track position on a row above the line after a fold snaps to the fold header")
    func trackSnapsPastFoldToHeader() throws {
        // A fold over lines 2 to 4 with a virtual row above line 5: the virtual row belongs to hidden line 4's group.
        let fixture = FoldedResidentFixture(plan: [.line, .line, .fold(3), .virtual, .line], viewportRows: 3)
        let content = try fixture.content(anchorTop: 0)
        #expect(content.presentationRowCount == 5)
        #expect(content.residentLineScrollTarget(nearRank: 3)?.rank == 2)
        #expect(content.residentLineScrollTarget(nearRank: 3)?.line == 2)
        #expect(content.residentLineScrollTarget(nearRank: 4)?.line == 5)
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

    // MARK: - Drawing, hits, semantics and accessibility past a fold

    /// A surface over the middle fixture anchored on line 5, with resident semantics whose cursor, cursorline and selection name store indices.
    private func middleSurface(cursor: UInt32, selection: GUIResidentSelection? = nil) throws -> PresentedWindowSurface {
        let content = try FoldedResidentFixture.middle.content(anchorTop: 5)
        let count = UInt32(content.rowStore.count)
        let update = GUIResidentSemanticsUpdate(
            version: 1, mode: 0, windowId: 1, contentEpoch: 3, baseRevision: 0, revision: 1, targetRowRevision: 1,
            rowCount: count, firstRowId: 1, lastRowId: UInt64(count),
            cursor: GUIResidentCursor(eligible: true, row: cursor, col: 2),
            cursorline: GUIResidentCursorline(row: cursor, bg: 0x223344),
            selection: selection,
            tabWidth: 2, activeGuideCol: 0, guideCols: [0], rowSplices: [],
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: count, runs: [GUIResidentGuideRun(start: 0, end: count, level: 1)])],
            diagnostics: .replace([]), annotations: .replace([])
        )
        let semantics = try ResidentSemanticStore().applying(update, content: content)
        let entries = try #require(Wire.GutterEntries.resident(contentEpoch: 3, lineCount: FoldedResidentFixture.middle.lineCount, overrides: [
            Wire.GutterEntry(bufLine: 10, displayType: .foldStart, signType: .none),
        ]))
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 10, isActive: true, contentWidth: 80,
            cursorLine: 31, lineNumberStyle: .absolute, lineNumberWidth: 2, signColWidth: 0, entries: entries
        )
        return PresentedWindowSurface(
            content: content, residentSemantics: semantics, gutter: .present(gutter),
            paneGeometry: try #require(content.paneGeometry), indentGuides: nil
        )
    }

    @Test("drawn rows skip the rows a fold hides, keep their store index and count presentation rows visibly")
    func drawnRowsSkipHiddenRows() throws {
        let content = try FoldedResidentFixture.middle.content(anchorTop: 5)
        let prepared = ResidentRenderPreparation.prepare(content: content, fallbackVisibleRows: 10, overscanRows: 2)
        #expect(prepared.visibleRanks == 3..<17)
        #expect(prepared.commands.map(\.rowIndex) == [3, 4, 5, 6, 7, 8, 9, 10, 31, 32, 33, 34, 35, 36])
        #expect(prepared.commands.map(\.presentationRow) == Array(-2..<12))
        #expect(prepared.rows.map(\.bufLine) == [3, 4, 5, 6, 7, 8, 9, 10, 31, 32, 33, 34, 35, 36])
        // One store read on each side of the fold; none of the 20 hidden rows is visited.
        #expect(prepared.counters.rowsVisited == 14)
        // A local scroll travels in visible rows: two rows down from the header shows line 32.
        let scrolled = ResidentRenderPreparation.prepare(content: content, fallbackVisibleRows: 10, overscanRows: 0, localOffsetRows: 7)
        #expect(scrolled.commands.first?.rowIndex == 32)
        #expect(scrolled.commands.first?.presentationRow == 7)
    }

    @Test("a row below a fold reports its store index and identity for a pointer hit and its line in the gutter")
    func rowBelowFoldKeepsStoreIdentity() throws {
        let surface = try middleSurface(cursor: 31)
        let hit = try #require(surface.content.row(atPresentationRow: 6))
        #expect(hit.storeIndex == 31)
        #expect(hit.row.rowId == 32)
        #expect(hit.row.bufLine == 31)
        let prepared = ResidentRenderPreparation.prepare(content: surface.content, fallbackVisibleRows: 10, overscanRows: 0)
        let command = try #require(prepared.commands.first { $0.presentationRow == 6 })
        #expect(command.rowIndex == 31 && command.row.rowId == 32)
        // The gutter numbers jump from the header's line to the first line after the fold.
        let lines = prepared.commands.map { surface.gutterEntry(atRowIndex: Int($0.rowIndex))?.bufLine }
        #expect(lines == [5, 6, 7, 8, 9, 10, 31, 32, 33, 34])
        #expect(surface.gutterEntry(atRowIndex: 10)?.displayType == .foldStart)
    }

    @Test("the cursor and cursorline land on the visible row of their store index, and a hidden cursor is not drawn")
    func cursorUsesVisibleRank() throws {
        let surface = try middleSurface(cursor: 32)
        let prepared = ResidentRenderPreparation.prepare(content: surface.content, fallbackVisibleRows: 10, overscanRows: 0)
        let presented = PreparedPresentedSurface(surface: surface, prepared: prepared)
        let cursor = CoreTextMetalRenderer.resolveCursor(
            preparedSurfaces: [presented], activeWindowId: 1, cellW: 8, displayCellH: 20, scale: 1, gutterLeftMarginPx: 0, gutterPaddingPx: 0
        )
        // Store index 32 is visible rank 12, the eighth row from the origin at rank 5.
        #expect(cursor?.y == 140)
        let hidden = try middleSurface(cursor: 20)
        let hiddenPrepared = ResidentRenderPreparation.prepare(content: hidden.content, fallbackVisibleRows: 10, overscanRows: 0)
        #expect(CoreTextMetalRenderer.resolveCursor(
            preparedSurfaces: [PreparedPresentedSurface(surface: hidden, prepared: hiddenPrepared)], activeWindowId: 1,
            cellW: 8, displayCellH: 20, scale: 1, gutterLeftMarginPx: 0, gutterPaddingPx: 0
        ) == nil)
    }

    @Test("a selection across a fold projects each end to a visible row", arguments: [
        // (start store index, end store index, start row, end row, start col kept, end col kept)
        (UInt32(8), UInt32(33), 3, 8, true, true),
        (UInt32(15), UInt32(33), 6, 8, false, true),
        (UInt32(8), UInt32(25), 3, 5, true, false),
    ])
    func selectionAcrossFold(start: UInt32, end: UInt32, startRow: Int, endRow: Int, keepsStartCol: Bool, keepsEndCol: Bool) throws {
        let hidden = FoldedResidentFixture.middle.hiddenRows
        let selection = GUIResidentSelection(type: .char, startRow: start, startCol: 1, endRow: end, endCol: 2)
        let slice = try #require(CoreTextMetalRenderer.projectedSelection(selection, hiddenRows: hidden, visibleStart: 5, visibleRows: 10))
        #expect(slice.startRow == startRow)
        #expect(slice.endRow == endRow)
        #expect((slice.startCol != nil) == keepsStartCol)
        #expect((slice.endCol != nil) == keepsEndCol)
    }

    @Test("a selection inside the hidden rows shows nothing")
    func selectionInsideFoldIsHidden() {
        let selection = GUIResidentSelection(type: .line, startRow: 12, startCol: 0, endRow: 20, endCol: 0)
        #expect(CoreTextMetalRenderer.projectedSelection(
            selection, hiddenRows: FoldedResidentFixture.middle.hiddenRows, visibleStart: 5, visibleRows: 10
        ) == nil)
    }

    @Test("a cursor line inside a closed fold resolves to the fold header for the gutter highlight and the cursor diagnostic")
    func hiddenCursorLineShowsOnHeader() throws {
        let content = try FoldedResidentFixture.middle.content(anchorTop: 5)
        #expect(content.shownSourceLine(20) == 10)
        #expect(content.shownSourceLine(30) == 10)
        #expect(content.shownSourceLine(31) == 31)
        #expect(content.shownCountRow(ofSourceLine: 20)?.storeIndex == 10)
        let prepared = ResidentRenderPreparation.prepare(content: content, fallbackVisibleRows: 10, overscanRows: 0)
        // The header is the sixth drawn row; the hidden line itself matches no drawn row.
        #expect(CoreTextMetalRenderer.cursorDiagnosticRowOffset(in: prepared.rows, cursorLine: content.shownSourceLine(20)) == 5)
        #expect(CoreTextMetalRenderer.cursorDiagnosticRowOffset(in: prepared.rows, cursorLine: 20) == nil)
        // A virtual row on a hidden line shows through its fold header too.
        let virtual = try FoldedResidentFixture(plan: [.line, .line, .fold(3), .virtual, .line], viewportRows: 3).content(anchorTop: 0)
        #expect(virtual.shownSourceLine(4) == 2)
    }

    @Test("accessibility reads the visible rows with their store indices and moves from the header to the line after the fold")
    func accessibilitySkipsHiddenRows() throws {
        let surface = try middleSurface(cursor: 31)
        let ax = EditorAccessibilityProjection.build(
            surface: surface, connectionID: 1, isActivePane: true, localTransform: nil, cellWidth: 8, cellHeight: 20
        )
        #expect(ax.rows.map(\.absoluteRow) == [5, 6, 7, 8, 9, 10, 31, 32, 33, 34])
        #expect(ax.rows.map(\.viewportRow) == Array(0..<10))
        #expect(ax.value.contains("fold 10\nline 31\n"))
        #expect(!ax.value.contains("line 20"))
        #expect(ax.insertionViewportRow == 6)
    }
}

@Suite("Hidden row ranges project store indices and visible ranks (#4388)")
struct HiddenRowRangesTests {
    /// The hidden flag of every store row, the brute-force model of a list.
    private static func model(_ ranges: [(startRow: UInt32, rowCount: UInt32)], storeRows: Int) -> [Bool] {
        var hidden = Array(repeating: false, count: storeRows)
        for range in ranges {
            for index in Int(range.startRow)..<Int(range.startRow + range.rowCount) where index < storeRows { hidden[index] = true }
        }
        return hidden
    }

    /// A deterministic list of valid ranges inside `storeRows` rows.
    private static func randomRanges(storeRows: Int, using generator: inout some RandomNumberGenerator) -> [(startRow: UInt32, rowCount: UInt32)] {
        var ranges: [(startRow: UInt32, rowCount: UInt32)] = []
        var next = 1
        while next < storeRows {
            let start = next + Int.random(in: 0...6, using: &generator)
            guard start < storeRows else { break }
            let count = Int.random(in: 1...8, using: &generator)
            guard start + count <= storeRows else { break }
            ranges.append((UInt32(start), UInt32(count)))
            next = start + count + 1
        }
        return ranges
    }

    @Test("the empty list is the identity")
    func emptyIsIdentity() {
        let empty = HiddenRowRanges.empty
        #expect(empty.isEmpty && empty.hiddenRowCount == 0)
        for index in [0, 1, 7, 1000] {
            #expect(empty.visibleRank(ofStoreIndex: index) == index)
            #expect(empty.storeIndex(ofVisibleRank: index) == index)
            #expect(!empty.isHidden(storeIndex: index))
        }
        #expect(empty.storeRuns(showingVisibleRanks: 3..<9) == [3..<9])
        #expect(empty.visibleRowCount(storeRowCount: 12) == 12)
        #expect(HiddenRowRanges(ranges: []) == HiddenRowRanges.empty)
    }

    @Test("round trips match a brute-force model over random sorted ranges")
    func matchesBruteForceModel() throws {
        var generator = SplitMix64(seed: 4388)
        for _ in 0..<300 {
            let storeRows = Int.random(in: 1...80, using: &generator)
            let ranges = Self.randomRanges(storeRows: storeRows, using: &generator)
            let hidden = try #require(HiddenRowRanges(ranges: ranges))
            let model = Self.model(ranges, storeRows: storeRows)
            let visible = model.indices.filter { !model[$0] }
            #expect(hidden.fits(storeRowCount: storeRows))
            #expect(hidden.visibleRowCount(storeRowCount: storeRows) == visible.count)
            for index in 0..<storeRows {
                #expect(hidden.isHidden(storeIndex: index) == model[index])
                #expect(hidden.visibleRank(ofStoreIndex: index) == visible.firstIndex(of: index))
                #expect(hidden.firstVisibleStoreIndex(atOrAfter: index) == (visible.first { $0 >= index } ?? storeRows))
                #expect(hidden.lastVisibleStoreIndex(atOrBefore: index) == visible.last { $0 <= index })
            }
            for (rank, index) in visible.enumerated() {
                #expect(hidden.storeIndex(ofVisibleRank: rank) == index)
            }
            let lower = Int.random(in: 0...visible.count, using: &generator)
            let upper = Int.random(in: lower...visible.count, using: &generator)
            let runs = hidden.storeRuns(showingVisibleRanks: lower..<upper)
            #expect(runs.flatMap { Array($0) } == Array(visible[lower..<upper]))
            #expect(runs.allSatisfy { !$0.isEmpty })
        }
    }

    @Test("a list breaking the wire rules is rejected", arguments: [
        // A range at row 0, an empty range, overlapping ranges, adjacent ranges with no visible row between, and unsorted ranges.
        [(UInt32(0), UInt32(2))],
        [(UInt32(3), UInt32(0))],
        [(UInt32(2), UInt32(4)), (UInt32(4), UInt32(1))],
        [(UInt32(2), UInt32(2)), (UInt32(4), UInt32(1))],
        [(UInt32(8), UInt32(1)), (UInt32(2), UInt32(1))],
    ])
    func rejectsInvalidLists(ranges: [(UInt32, UInt32)]) {
        #expect(HiddenRowRanges(ranges: ranges.map { (startRow: $0.0, rowCount: $0.1) }) == nil)
    }

    @Test("a list must fit the final store")
    func fitsFinalStore() throws {
        let hidden = try #require(HiddenRowRanges(ranges: [(startRow: 2, rowCount: 3)]))
        #expect(hidden.fits(storeRowCount: 5))
        #expect(!hidden.fits(storeRowCount: 4))
    }
}

@Suite("A fold that opens or closes slides its rows (#4556)")
@MainActor struct FoldTransitionTests {
    /// Lines 0 to 9, a closed fold over lines 10 to 16, then lines 17 to 29, in a 20-row viewport.
    private let closed = FoldedResidentFixture(
        plan: Array(repeating: .line, count: 10) + [.fold(7)] + Array(repeating: .line, count: 13), viewportRows: 20
    )
    /// The same 30 lines with the fold open.
    private let open = FoldedResidentFixture(plan: Array(repeating: .line, count: 30), viewportRows: 20)

    /// The header row the BEAM sends when the fold closes: a new identity, its line and the capsule's tail. Fixture rows number from 1, so these identities stay clear of them.
    private let closedHeader = GUIVisualRow(
        kind: .foldStart(sourceLines: 1), rowId: 900_001, bufLine: 10, contentHash: 9001, text: "fold 10  ⋯ ",
        spans: [GUIHighlightSpan(startCol: 8, endCol: 11, fg: 0xFFFFFF, bg: 0x4E5369, attrs: 0, fontWeight: 0, fontId: 0)]
    )
    /// The header row the BEAM sends when the fold opens: a new identity and its plain line.
    private let openHeader = GUIVisualRow(kind: .normal, rowId: 900_000, bufLine: 10, contentHash: 9000, text: "line 10", spans: [])

    /// Applies an A2 row splice to `content` that replaces `deleteCount` rows at `index`, names the resulting hidden-row list, and leaves the pane scrolled `scrollLeft` columns sideways.
    private func spliced(
        _ content: GUIWindowContent, at index: Int, deleteCount: Int = 1, inserting rows: [GUIVisualRow],
        hidden: [(startRow: UInt32, rowCount: UInt32)], scroll: GUIScrollPresentation? = nil, scrollLeft: UInt16 = 0
    ) throws -> GUIWindowContent {
        let base = UInt32(content.rowStore.count)
        let delta = GUIWindowRowsDelta(
            windowId: 1, contentEpoch: content.contentEpoch, cursorVisible: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, scrollLeft: scrollLeft, baseRowCount: base,
            resultRowCount: base + UInt32(rows.count) - UInt32(deleteCount),
            rowSplices: [GUIWindowRowSplice(startIndex: UInt32(index), deleteCount: UInt32(deleteCount), insertEntries: rows.map { .full($0) })],
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
            paneGeometry: nil, cursorline: nil, scrollPresentation: scroll ?? content.scrollPresentation,
            hiddenRows: hidden.isEmpty ? nil : try #require(HiddenRowRanges(ranges: hidden))
        )
        return try content.applyingRowsDeltaChecked(delta).get()
    }

    /// `content`'s scroll presentation with another anchor, layout generation or scroll sequence.
    private func scroll(
        _ content: GUIWindowContent, anchorTop: UInt32? = nil, layoutGeneration: UInt32? = nil, scrollSeq: UInt32? = nil
    ) throws -> GUIScrollPresentation {
        let scroll = try #require(content.scrollPresentation)
        return GUIScrollPresentation(
            windowId: scroll.windowId, resetRequired: false, anchorTop: anchorTop ?? scroll.anchorTop, anchorLeft: 0,
            anchorVisualRowOffset: 0, visibleStartLine: anchorTop ?? scroll.visibleStartLine, visibleEndLine: scroll.visibleEndLine,
            overscanStartLine: scroll.overscanStartLine, overscanEndLine: scroll.overscanEndLine,
            contentEpoch: scroll.contentEpoch, layoutGeneration: layoutGeneration ?? scroll.layoutGeneration,
            scrollSeq: scrollSeq ?? scroll.scrollSeq
        )
    }

    private func begin(_ previous: GUIWindowContent, _ next: GUIWindowContent, localMotion: Bool = false, reduceMotion: Bool = false) -> FoldTransition? {
        FoldTransition.begin(from: previous, to: next, at: 5, localMotion: localMotion, reduceMotion: reduceMotion)
    }

    @Test("a fold that closes in a row splice closes over its own rows")
    func closingFoldAnimates() throws {
        let previous = try open.content(anchorTop: 0)
        let next = try spliced(previous, at: 10, inserting: [closedHeader], hidden: [(11, 6)])
        let transition = try #require(begin(previous, next))
        #expect(!transition.opens)
        #expect(transition.headerRow == 10)
        #expect(transition.bodyRows == 6)
        #expect(transition.committedBodyRows == 0)
        #expect(transition.closedHeader.rowId == 900_001)
        // The drawn content shows the fold's rows again, and nothing reads it as editor state.
        #expect(transition.content.hiddenRows.isEmpty)
        #expect(next.hiddenRows.hiddenRowCount == 6)
        #expect(transition.continues(with: next))
    }

    @Test("a fold that opens in a row splice opens from under its header")
    func openingFoldAnimates() throws {
        let previous = try closed.content(anchorTop: 0)
        let next = try spliced(previous, at: 10, inserting: [openHeader], hidden: [])
        let transition = try #require(begin(previous, next))
        #expect(transition.opens)
        #expect(transition.headerRow == 10)
        #expect(transition.bodyRows == 6)
        #expect(transition.committedBodyRows == 6)
        // The capsule comes from the header the previous frame drew.
        #expect(transition.closedHeader.rowId == 11)
        #expect(transition.closedHeader.rowType == .foldStart)
    }

    @Test("a fold whose header is the top row still animates, because its header is the anchor in both frames")
    func headerAtTheTopAnimates() throws {
        let previous = try closed.content(anchorTop: 10)
        let next = try spliced(previous, at: 10, inserting: [openHeader], hidden: [])
        let transition = try #require(begin(previous, next))
        #expect(transition.headerRow == 0)
        #expect(transition.bodyRows == 6)
    }

    @Test("an edit above a fold only moves its rows, so nothing animates")
    func editAboveFoldDoesNotAnimate() throws {
        let previous = try closed.content(anchorTop: 0)
        let inserted = GUIVisualRow(kind: .normal, rowId: 2000, bufLine: 2, contentHash: 2000, text: "new line", spans: [])
        let next = try spliced(previous, at: 2, deleteCount: 0, inserting: [inserted], hidden: [(12, 6)])
        #expect(FoldTransition.changedFold(from: previous, to: next) == nil)
        #expect(begin(previous, next) == nil)
    }

    @Test("two folds that change in one frame show at once")
    func twoFoldsDoNotAnimate() throws {
        let twoFolds = FoldedResidentFixture(
            plan: Array(repeating: .line, count: 4) + [.fold(3), .line, .fold(3)] + Array(repeating: .line, count: 10), viewportRows: 20
        )
        let previous = try twoFolds.content(anchorTop: 0)
        let header = { (index: Int, id: UInt64) in
            GUIVisualRow(kind: .normal, rowId: id, bufLine: UInt32(index), contentHash: UInt32(id), text: "line", spans: [])
        }
        let bothOpen = try spliced(
            try spliced(previous, at: 4, inserting: [header(4, 3000)], hidden: [(9, 2)]), at: 8, inserting: [header(8, 3001)], hidden: []
        )
        #expect(begin(previous, bothOpen) == nil)
        // One opens while another closes: the list keeps its size but two folds changed.
        let swapped = try spliced(previous, at: 4, inserting: [header(4, 3002)], hidden: [(9, 2), (12, 3)])
        #expect(begin(previous, swapped) == nil)
    }

    @Test("a keyframe, a new epoch, layout or scroll sequence, a moved anchor, a sideways scroll, a header out of view, a local scroll or Reduce Motion show the change at once")
    func snapConditions() throws {
        let previous = try closed.content(anchorTop: 0)
        let opened = try spliced(previous, at: 10, inserting: [openHeader], hidden: [])
        #expect(begin(previous, opened) != nil, "the baseline animates")

        #expect(begin(previous, try open.content(anchorTop: 0)) == nil, "a keyframe")
        #expect(begin(try closed.content(anchorTop: 0, epoch: 4), opened) == nil, "a new epoch")
        #expect(begin(previous, try spliced(previous, at: 10, inserting: [openHeader], hidden: [], scroll: try scroll(previous, layoutGeneration: 2))) == nil, "a new layout")
        #expect(begin(previous, try spliced(previous, at: 10, inserting: [openHeader], hidden: [], scroll: try scroll(previous, scrollSeq: 1))) == nil, "a scroll sequence step")
        #expect(begin(previous, try spliced(previous, at: 10, inserting: [openHeader], hidden: [], scroll: try scroll(previous, anchorTop: 1))) == nil, "a moved anchor")
        #expect(begin(previous, try spliced(previous, at: 10, inserting: [openHeader], hidden: [], scrollLeft: 4)) == nil, "a pane scrolled sideways")
        #expect(begin(previous, opened, localMotion: true) == nil, "a local scroll in the window")
        #expect(begin(previous, opened, reduceMotion: true) == nil, "Reduce Motion")

        let short = FoldedResidentFixture(plan: closed.plan, viewportRows: 5)
        let hiddenHeader = try short.content(anchorTop: 0)
        #expect(begin(hiddenHeader, try spliced(hiddenHeader, at: 10, inserting: [openHeader], hidden: [])) == nil, "a header below the viewport")
    }

    @Test("newer content for the window ends the transition")
    func newerContentEndsTransition() throws {
        let previous = try closed.content(anchorTop: 0)
        let next = try spliced(previous, at: 10, inserting: [openHeader], hidden: [])
        let transition = try #require(begin(previous, next))
        let cursorMoved = try #require(next.applyingOverlayDelta(GUIWindowOverlayDelta(
            windowId: 1, contentEpoch: 3, cursorVisible: true, cursorRow: 1, cursorCol: 0, cursorShape: .block, cursorline: nil
        )))
        #expect(transition.continues(with: next))
        #expect(!transition.continues(with: cursorMoved))
        #expect(!transition.continues(with: nil))
        // A cursor delta keeps the rows, so it keeps the frame kind that wrote them.
        #expect(cursorMoved.rowsUpdate == .splices)
    }

    /// CSS `ease-out`, `cubic-bezier(0, 0, 0.58, 1)`, at 0, 0.25, 0.5, 0.75 and 1, from a 200-step bisection outside Swift.
    nonisolated private static let eased: [Float] = [0, 0.378138, 0.684643, 0.906535, 1]

    @Test("CSS ease-out starts at 0, ends at 1, passes 0.685 halfway and never falls back")
    func cssEaseOutCurve() {
        let curve = CubicBezierEasing.cssEaseOut
        #expect(curve == CubicBezierEasing(x1: 0, y1: 0, x2: 0.58, y2: 1))
        #expect(curve.value(at: 0) == 0)
        #expect(curve.value(at: 1) == 1)
        #expect(curve.value(at: -1) == 0 && curve.value(at: 2) == 1)
        // Values from the same curve solved outside Swift; the cubic this replaced gives 0.875 halfway, the identity 0.5.
        #expect(abs(curve.value(at: 0.5) - 0.684643) < 0.000001)
        #expect(abs(curve.value(at: 0.125) - 0.198580) < 0.000001)
        #expect(abs(curve.value(at: 0.75) - 0.906535) < 0.000001)
        let samples = (0...1000).map { curve.value(at: Double($0) / 1000) }
        #expect(zip(samples, samples.dropFirst()).allSatisfy { $0 <= $1 }, "the curve falls back somewhere")
        #expect(FoldTransition.easing == curve, "the slide, the fades, the shrink and the turn share CSS ease-out")
    }

    @Test("an opening fold widens its gap, fades and shrinks its capsule, closes up its tail and turns its mark over 160 ms", arguments: zip([0.0, 0.25, 0.5, 0.75, 1.0], eased))
    func openingFrames(progress: Double, eased: Float) throws {
        let previous = try closed.content(anchorTop: 0)
        let transition = try #require(begin(previous, try spliced(previous, at: 10, inserting: [openHeader], hidden: [])))
        let frame = transition.frame(at: 5 + progress * FoldTransition.duration)
        #expect(abs(frame.gapRows - 6 * eased) < 0.0001)
        // The rows after the fold follow the gap's bottom edge; the header and the rows above it stay.
        #expect(abs(frame.shiftRows(row: 17) - (6 * eased - 6)) < 0.0001)
        #expect(frame.shiftRows(row: 10) == 0 && frame.shiftRows(row: 11) == 0)
        // A fold row shows only inside the gap: with 10 px rows the gap ends 110 + gap px down.
        #expect(abs(frame.clipBottomPx(row: 12, originPx: 0, pitchPx: 10, paneBottom: 1000) - (110 + 60 * eased)) < 0.001)
        #expect(frame.clipBottomPx(row: 17, originPx: 0, pitchPx: 10, paneBottom: 1000) == 1000)
        // A cursor on a fold row stops at the same edge, which sits gap - 10 px below row 12's top at 120 px.
        #expect(abs(try #require(frame.gapBottomBelowRowTopPx(row: 12, pitchPx: 10)) - (60 * eased - 10)) < 0.001)
        #expect(frame.gapBottomBelowRowTopPx(row: 10, pitchPx: 10) == nil && frame.gapBottomBelowRowTopPx(row: 17, pitchPx: 10) == nil)
        #expect(abs(frame.capsuleOpacity - (1 - eased)) < 0.0001)
        #expect(abs(frame.capsuleScale - (0.6 + 0.4 * (1 - eased))) < 0.0001)
        #expect(abs(frame.capsuleWidth - (1 - eased)) < 0.0001)
        #expect(abs(frame.markTurn - eased) < 0.0001)
        #expect(abs(frame.markAngle - eased * .pi / 2) < 0.0001)
        #expect(transition.isFinished(at: 5 + progress * FoldTransition.duration) == (progress == 1))
    }

    @Test("an opening fold starts closed and lands open, and a closing fold the reverse")
    func motionEndsOnTheRestingStates() throws {
        let closedContent = try closed.content(anchorTop: 0)
        let opening = try #require(begin(closedContent, try spliced(closedContent, at: 10, inserting: [openHeader], hidden: [])))
        let start = opening.frame(at: 5), end = opening.frame(at: 5 + FoldTransition.duration)
        #expect(start.capsuleOpacity == 1 && start.capsuleScale == 1 && start.capsuleWidth == 1 && start.markAngle == 0)
        #expect(end.capsuleOpacity == 0 && abs(end.capsuleScale - 0.6) < 0.0001 && end.capsuleWidth == 0)
        #expect(abs(end.markAngle - .pi / 2) < 0.0001)
        let openContent = try open.content(anchorTop: 0)
        let closing = try #require(begin(openContent, try spliced(openContent, at: 10, inserting: [closedHeader], hidden: [(11, 6)])))
        let closingStart = closing.frame(at: 5), closingEnd = closing.frame(at: 5 + FoldTransition.duration)
        #expect(closingStart.capsuleOpacity == 0 && closingStart.capsuleWidth == 0 && abs(closingStart.markAngle - .pi / 2) < 0.0001)
        #expect(closingEnd.capsuleOpacity == 1 && closingEnd.capsuleScale == 1 && closingEnd.capsuleWidth == 1 && closingEnd.markAngle == 0)
    }

    @Test("with Reduce Motion a fold opens and closes at once: no transition, so the committed frame draws")
    func reduceMotionShowsTheFinalState() throws {
        let closedContent = try closed.content(anchorTop: 0)
        #expect(begin(closedContent, try spliced(closedContent, at: 10, inserting: [openHeader], hidden: []), reduceMotion: true) == nil)
        let openContent = try open.content(anchorTop: 0)
        #expect(begin(openContent, try spliced(openContent, at: 10, inserting: [closedHeader], hidden: [(11, 6)]), reduceMotion: true) == nil)
    }

    @Test("a closing fold narrows its gap, grows its capsule back and turns its mark back over 160 ms", arguments: zip([0.0, 0.25, 0.5, 0.75, 1.0], eased))
    func closingFrames(progress: Double, eased: Float) throws {
        let previous = try open.content(anchorTop: 0)
        let transition = try #require(begin(previous, try spliced(previous, at: 10, inserting: [closedHeader], hidden: [(11, 6)])))
        let frame = transition.frame(at: 5 + progress * FoldTransition.duration)
        let openness = 1 - eased
        #expect(abs(frame.gapRows - 6 * openness) < 0.0001)
        #expect(abs(frame.shiftRows(row: 17) - (6 * openness - 6)) < 0.0001)
        #expect(abs(frame.clipBottomPx(row: 12, originPx: 0, pitchPx: 10, paneBottom: 1000) - (110 + 60 * openness)) < 0.001)
        #expect(abs(frame.capsuleOpacity - eased) < 0.0001)
        #expect(abs(frame.capsuleScale - (0.6 + 0.4 * eased)) < 0.0001)
        #expect(abs(frame.capsuleWidth - eased) < 0.0001)
        #expect(abs(frame.markTurn - openness) < 0.0001)
        #expect(abs(frame.markAngle - openness * .pi / 2) < 0.0001)
    }

    @Test("each drawn row maps to its committed place: a closing fold's rows have none, the rows after it keep theirs")
    func committedRows() throws {
        let previous = try open.content(anchorTop: 0)
        let closing = try #require(begin(previous, try spliced(previous, at: 10, inserting: [closedHeader], hidden: [(11, 6)]))).frame(at: 5)
        #expect(closing.committedRow(10) == 10)
        #expect(closing.committedRow(11) == nil)
        #expect(closing.committedRow(17) == 11)
        let reopened = try closed.content(anchorTop: 0)
        let opening = try #require(begin(reopened, try spliced(reopened, at: 10, inserting: [openHeader], hidden: []))).frame(at: 5)
        #expect(opening.committedRow(11) == 11)
        #expect(opening.committedRow(17) == 17)
        // At its start the opening fold draws row 17 where the committed layout puts row 11.
        #expect(opening.committedShiftPx(row: 17, pitchPx: 10) == 60)
    }

    @Test("a hovered fold's range tint ends where the row after its range draws, so an opening fold tints only its open part")
    func rangeTintEndsAtTheGap() throws {
        let previous = try closed.content(anchorTop: 0)
        let transition = try #require(begin(previous, try spliced(previous, at: 10, inserting: [openHeader], hidden: [])))
        let frame = transition.frame(at: 5 + 0.25 * FoldTransition.duration)
        // The frame shows all six fold rows, so the range covers the header and those six.
        let rows = CoreTextMetalRenderer.foldRangeRowCount(
            headerLine: 10, foldEndLine: 16, headerIndex: 10, store: transition.content.rowStore, hiddenRows: transition.content.hiddenRows
        )
        #expect(rows == 7)
        // With 10 px rows, the tint ends at the gap's bottom edge, the edge the fold's last row is cut at, not 70 px below the header.
        let bottom = CoreTextMetalRenderer.foldRangeBottomPx(headerRow: 10, rowsInRange: rows, originPx: 0, cellHeight: 10, scale: 1, motion: frame)
        #expect(abs(bottom - frame.clipBottomPx(row: 16, originPx: 0, pitchPx: 10, paneBottom: 1000)) < 0.001)
        #expect(bottom < 170)
        // A fold above the moving one keeps its tint; without motion a tint covers its rows.
        #expect(CoreTextMetalRenderer.foldRangeBottomPx(headerRow: 2, rowsInRange: 3, originPx: 0, cellHeight: 10, scale: 1, motion: frame) == 50)
        #expect(CoreTextMetalRenderer.foldRangeBottomPx(headerRow: 10, rowsInRange: 7, originPx: 0, cellHeight: 10, scale: 1, motion: nil) == 170)
    }

    @Test("a 10,000-line fold moves only the rows below its header and prepares at most one extra viewport")
    func longFoldIsBounded() throws {
        let long = FoldedResidentFixture(
            plan: Array(repeating: .line, count: 10) + [.fold(10_001)] + Array(repeating: .line, count: 30), viewportRows: 20
        )
        let previous = try long.content(anchorTop: 0)
        let transition = try #require(begin(previous, try spliced(previous, at: 10, inserting: [openHeader], hidden: [])))
        // The header is row 10 of 20, so nine rows can show below it.
        #expect(transition.bodyRows == 9)
        #expect(transition.committedBodyRows == 10_000)
        #expect(transition.content.presentationRowCount == 10 + 1 + 9 + 30)
        let prepared = ResidentRenderPreparation.prepare(
            content: transition.content, fallbackVisibleRows: 20 + transition.bodyRows,
            overscanRows: RendererSignposts.configuredOverscanRows
        )
        #expect(prepared.commands.count <= 20 + 9 + 2 * RendererSignposts.configuredOverscanRows)
        #expect(prepared.counters.rowsVisited <= 64, "visited \(prepared.counters.rowsVisited) rows")
        // At the start the first row after the fold draws right under the header.
        let frame = transition.frame(at: 5)
        let after = try #require(prepared.commands.first { $0.row.bufLine == 10_011 })
        #expect(Float(after.presentationRow) + frame.shiftRows(row: after.presentationRow) == 11)
    }
}

@Suite("A closed fold's capsule, tail and mark as macOS draws them")
struct FoldCapsulePresentationTests {
    private func span(_ start: UInt16, _ end: UInt16, fg: UInt32 = 0, bg: UInt32 = 0) -> GUIHighlightSpan {
        GUIHighlightSpan(startCol: start, endCol: end, fg: fg, bg: bg, attrs: 0, fontWeight: 0, fontId: 0)
    }

    /// `def merge(a) do  ⋯  end`: the line ends at 15, the capsule is 16 to 19 and `end` 20 to 23. A window fold draws no count.
    private var header: GUIVisualRow {
        GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 1, bufLine: 0, contentHash: 1,
                     text: "def merge(a) do  ⋯  end", spans: [span(16, 19, fg: 0xFFFFFF, bg: 0x4E5369), span(20, 23, fg: 0xCA9EE6)])
    }

    @Test("a window fold without a closer ends at its capsule, so nothing follows it as the fold opens")
    func capsuleOnlyTail() throws {
        let row = GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 2, bufLine: 0, contentHash: 2, text: "def merge(a) do  ⋯ ",
                               spans: [span(16, 19, fg: 0xFFFFFF, bg: 0x4E5369)])
        let capsule = try #require(CoreTextMetalRenderer.foldCapsuleSpan(of: row))
        let parts = CoreTextMetalRenderer.foldTailParts(of: row, after: capsule)
        #expect(parts.closer == nil && parts.count == nil)
        let tail = CoreTextMetalRenderer.foldTailMotion(of: row, capsule: capsule, widthFactor: 0.5)
        #expect(tail.tailStart == 19)
        #expect(abs(tail.capsuleLeft - 15.5) < 0.0001 && abs(tail.capsuleWidth - 1.5) < 0.0001)
    }

    @Test("a moving tail keeps its cells at rest and closes up to the line's text when open", arguments: [Float(1), 0.5, 0])
    func tailClosesUp(width: Float) throws {
        let row = header
        let capsule = try #require(CoreTextMetalRenderer.foldCapsuleSpan(of: row))
        let tail = CoreTextMetalRenderer.foldTailMotion(of: row, capsule: capsule, widthFactor: width)
        // The capsule's box starts after the one-cell margin and keeps `width` of its three cells.
        #expect(abs(tail.capsuleLeft - (15 + width)) < 0.0001)
        #expect(abs(tail.capsuleWidth - 3 * width) < 0.0001)
        // The closer leads the tail and moves left by what the margins and the capsule gave up: five cells when open.
        #expect(tail.tailStart == 20)
        #expect(abs(tail.tailShift - 5 * (1 - width)) < 0.0001)
    }

    @Test("a decoration fold's capsule has no left margin, and a tail without a closer starts at the count")
    func decorationTailClosesUpToTheRowStart() throws {
        let row = GUIVisualRow(kind: .foldStart(sourceLines: 7), rowId: 2, bufLine: 5, contentHash: 2, text: " ⋯  6 lines",
                               spans: [span(0, 3, fg: 0xFFFFFF, bg: 0x4E5369), span(4, 11, fg: 0x949CBB)])
        let capsule = try #require(CoreTextMetalRenderer.foldCapsuleSpan(of: row))
        let open = CoreTextMetalRenderer.foldTailMotion(of: row, capsule: capsule, widthFactor: 0)
        #expect(open.capsuleLeft == 0 && open.capsuleWidth == 0)
        #expect(open.tailStart == 4 && open.tailShift == 4)
        let closed = CoreTextMetalRenderer.foldTailMotion(of: row, capsule: capsule, widthFactor: 1)
        #expect(closed.capsuleLeft == 0 && closed.capsuleWidth == 3 && closed.tailShift == 0)
    }

    @Test("a hovered capsule mixes muted text over the background at 48% where its resting tint mixes 30%")
    func hoverFill() {
        // Muted text and a background, and the BEAM's resting tint from them.
        let muted = SIMD3<Float>(0.6, 0.62, 0.74), surface = SIMD3<Float>(0.19, 0.2, 0.27)
        let rest = surface + (muted - surface) * 0.30
        let hover = CoreTextMetalRenderer.foldCapsuleHoverFill(rest, surface: surface)
        let expected = surface + (muted - surface) * 0.48
        #expect(simd_length(hover - expected) < 0.0001)
        // It lightens a dark theme's tint and darkens a light theme's.
        #expect(hover.x > rest.x)
        let light = SIMD3<Float>(0.95, 0.95, 0.97), lightRest = light + (muted - light) * 0.30
        #expect(CoreTextMetalRenderer.foldCapsuleHoverFill(lightRest, surface: light).x < lightRest.x)
    }

    @Test("the capsule under the pointer is the one the frame drew there, and a point beside every capsule hits none")
    func capsuleHit() {
        let first = CGRect(x: 100, y: 20, width: 24, height: 10), second = CGRect(x: 100, y: 60, width: 24, height: 10)
        var geometry = PresentedEditorGeometry(cellSize: CGSize(width: 8, height: 16), caret: nil, ribbonMarks: [])
        geometry.foldCapsules = [first, second]
        #expect(geometry.foldCapsuleHit(at: CGPoint(x: 110, y: 25)) == first)
        #expect(geometry.foldCapsuleHit(at: CGPoint(x: 123, y: 65)) == second)
        #expect(geometry.foldCapsuleHit(at: CGPoint(x: 130, y: 25)) == nil)
        #expect(geometry.foldCapsuleHit(at: CGPoint(x: 110, y: 35)) == nil, "the row around the pill is not the capsule")
    }

    @Test("the fold mark turns about one point: a quarter turn of the resting ▸ is the resting ▾", arguments: [Float(1), 2])
    func markTurnsBetweenTheRestingMarks(scale: Float) {
        let cellW: Float = 7.8, rowH: Float = 18, textH: Float = 15, cellX: Float = 40, rowY: Float = 72
        let inset = CoreTextMetalRenderer.foldTriangleInsetPt
        let long = textH * CoreTextMetalRenderer.foldTriangleHeightRatio, short = long * CoreTextMetalRenderer.foldTriangleAspect
        func centre(_ turn: Float) -> SIMD2<Float> {
            let quad = CoreTextMetalRenderer.foldMarkQuad(turn: turn, cellX: cellX, rowY: rowY, cellW: cellW, rowH: rowH, textH: textH, scale: scale)
            return quad.origin + quad.side / 2
        }
        // The resting ▸ box, centred in the cell and nudged right; its turning point is 0.1 of the short side behind its centre.
        let closedBoxX = (cellX + (cellW * scale - (short + 2 * inset) * scale) / 2 + short * 0.1 * scale).rounded()
        let closedBoxY = (rowY + (rowH * scale - (long + 2 * inset) * scale) / 2).rounded()
        #expect(simd_length(centre(0) - SIMD2(closedBoxX + (inset + 0.4 * short) * scale, closedBoxY + (inset + 0.5 * long) * scale)) < 0.001)
        // The resting ▾ box, nudged down; its turning point is 0.1 of the short side above its centre.
        let openBoxX = (cellX + (cellW * scale - (long + 2 * inset) * scale) / 2).rounded()
        let openBoxY = (rowY + (rowH * scale - (short + 2 * inset) * scale) / 2 + short * 0.1 * scale).rounded()
        #expect(simd_length(centre(1) - SIMD2(openBoxX + (inset + 0.5 * long) * scale, openBoxY + (inset + 0.4 * short) * scale)) < 0.001)
        // The two points differ only by snapping, so the triangle never wanders on its way.
        #expect(simd_length(centre(1) - centre(0)) <= scale)
        // The quad holds the triangle at any angle: its half side is the farthest corner plus the inset.
        let quad = CoreTextMetalRenderer.foldMarkQuad(turn: 0.5, cellX: cellX, rowY: rowY, cellW: cellW, rowH: rowH, textH: textH, scale: scale)
        let farthest = ((0.4 * short) * (0.4 * short) + (0.5 * long) * (0.5 * long)).squareRoot()
        #expect(abs(quad.side - 2 * (farthest + inset) * scale) < 0.001)
    }
}

/// A small seeded generator so the model test is reproducible.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
