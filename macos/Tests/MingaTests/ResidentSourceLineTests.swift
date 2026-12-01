import MingaProtocol
import Testing

/// The resident source-line rule (protocol version 64): every row stands for a number of source lines, and a row's current line is the sum of the counts before its group's count-bearing row.
@Suite("Resident source lines")
struct ResidentSourceLineTests {
    struct Shape: Sendable, CustomTestStringConvertible {
        let name: String
        let kinds: [GUIVisualRow.Kind]
        /// Expected current source line of every row, in rank order.
        let lines: [UInt32]
        let modes: [ResidentRowStoreMode]

        var testDescription: String { name }
    }

    // A fold header standing for several lines is a wrapped resident shape: an unwrapped store holds a row for every hidden line, so its header stands for one (protocol version 66).
    static let shapes: [Shape] = [
        Shape(name: "fold at start", kinds: [.foldStart(sourceLines: 3), .normal, .normal],
              lines: [0, 3, 4], modes: [.residentWrapped]),
        Shape(name: "fold at end", kinds: [.normal, .normal, .foldStart(sourceLines: 3)],
              lines: [0, 1, 2], modes: [.residentWrapped]),
        Shape(name: "adjacent folds", kinds: [.normal, .foldStart(sourceLines: 2), .foldStart(sourceLines: 3), .normal],
              lines: [0, 1, 3, 6], modes: [.residentWrapped]),
        Shape(name: "fold of one line", kinds: [.normal, .foldStart(sourceLines: 1), .normal],
              lines: [0, 1, 2], modes: [.resident, .residentWrapped]),
        Shape(name: "leading virtual and block rows", kinds: [.virtualLine, .block, .normal, .virtualLine, .normal],
              lines: [0, 0, 0, 0, 1], modes: [.resident, .residentWrapped]),
        Shape(name: "virtual row after a line", kinds: [.normal, .virtualLine, .normal],
              lines: [0, 0, 1], modes: [.resident, .residentWrapped]),
        Shape(name: "wrapped fold with continuations",
              kinds: [.normal, .wrapContinuation, .foldStart(sourceLines: 3), .wrapContinuation, .wrapContinuation, .normal],
              lines: [0, 0, 1, 1, 1, 4], modes: [.residentWrapped]),
    ]

    @Test("rank to line, line to group ranks, and the total agree with an array oracle", arguments: shapes)
    func shapeLookups(shape: Shape) throws {
        for mode in shape.modes {
            let store = try ResidentRowStore(rows: Self.rows(shape.kinds), mode: mode)
            #expect(store.rows(in: 0..<store.count).rows.map(\.bufLine) == shape.lines, "\(mode)")
            #expect((0..<store.count).map { store.row(at: $0)?.bufLine } == shape.lines, "\(mode)")
            expectLookups(store, matching: Self.rows(shape.kinds))
        }
    }

    @Test("a group whose rows straddle a chunk boundary resolves from either chunk")
    func groupAcrossChunks() throws {
        // 300 rows make three chunks of 100. The fold at rank 99 has continuations at ranks 100 to 102.
        var kinds = [GUIVisualRow.Kind](repeating: .normal, count: 300)
        kinds[99] = .foldStart(sourceLines: 5)
        kinds[100] = .wrapContinuation
        kinds[101] = .wrapContinuation
        kinds[102] = .wrapContinuation
        kinds[200] = .virtualLine
        let rows = Self.rows(kinds)
        let store = try ResidentRowStore(rows: rows, mode: .residentWrapped)
        #expect(store.chunkOccupancies == [100, 100, 100])

        #expect(store.row(at: 100)?.bufLine == 99)
        #expect(store.row(at: 102)?.bufLine == 99)
        #expect(store.row(at: 103)?.bufLine == 104)
        #expect(store.row(at: 200)?.bufLine == 200)
        #expect(store.group(containingSourceLine: 101) == ResidentSourceLineGroup(
            firstRank: 99, countRowRank: 99, firstLine: 99, lineCount: 5
        ))
        #expect(store.rows(in: 101..<104).rows.map(\.bufLine) == [99, 99, 104])
        expectLookups(store, matching: rows)
    }

    @Test("splices that grow, shrink, and open folds keep every lookup exact")
    func splicesAgainstOracle() throws {
        var kinds = [GUIVisualRow.Kind](repeating: .normal, count: 300)
        kinds[0] = .virtualLine
        kinds[98] = .foldStart(sourceLines: 4)
        kinds[150] = .foldStart(sourceLines: 2)
        var oracle = Self.rows(kinds)
        // Multi-line fold headers are a wrapped resident shape since protocol version 66.
        var store = try ResidentRowStore(rows: oracle, mode: .residentWrapped)
        var nextID: UInt64 = 10_000

        func fresh(_ kind: GUIVisualRow.Kind) -> GUIVisualRow {
            nextID += 1
            return Self.row(kind, id: nextID)
        }

        let grown = GUIVisualRow(kind: .foldStart(sourceLines: 9), rowId: oracle[98].rowId, bufLine: 97,
                                 contentHash: 999, text: oracle[98].text, spans: [])
        let edits: [[ResidentRowSplice]] = [
            // The fold hides more lines: same identity, new count and hash, through the in-place path.
            [ResidentRowSplice(startIndex: 98, deleteCount: 1, insertedRows: [grown])],
            // Shrink: the fold swallows the rows after it, across the first chunk boundary.
            [ResidentRowSplice(startIndex: 99, deleteCount: 5, insertedRows: [])],
            // Open the second fold into two normal rows and close a range elsewhere in one batch.
            [
                ResidentRowSplice(startIndex: 10, deleteCount: 3, insertedRows: [fresh(.foldStart(sourceLines: 3))]),
                ResidentRowSplice(startIndex: 145, deleteCount: 1, insertedRows: [fresh(.normal), fresh(.normal)]),
            ],
            // Grow: insert lines and virtual rows at the front.
            [ResidentRowSplice(startIndex: 0, deleteCount: 0, insertedRows: [fresh(.block), fresh(.normal), fresh(.virtualLine)])],
        ]
        for batch in edits {
            var adjustment = 0
            for splice in batch {
                let start = splice.startIndex + adjustment
                oracle.replaceSubrange(start..<(start + splice.deleteCount), with: splice.insertedRows)
                adjustment += splice.insertedRows.count - splice.deleteCount
            }
            try store.applyBatch(batch, baseRowCount: store.count, resultRowCount: oracle.count)
            #expect(store.validateInvariants())
            #expect(store.rows(in: 0..<store.count).rows.map(\.rowId) == oracle.map(\.rowId))
            expectLookups(store, matching: oracle)
        }
    }

    @Test("an unwrapped resident store rejects a wrap continuation")
    func unwrappedRejectsContinuation() throws {
        let continuation = Self.row(.wrapContinuation, id: 9)
        #expect(throws: ResidentRowStoreError.wrapContinuationInUnwrappedStore(rowID: 9)) {
            try ResidentRowStore(rows: [Self.row(.normal, id: 1), continuation], mode: .resident)
        }
        var store = try ResidentRowStore(rows: [Self.row(.normal, id: 1)], mode: .resident)
        #expect(throws: ResidentRowStoreError.wrapContinuationInUnwrappedStore(rowID: 9)) {
            try store.splice(at: 1, removeCount: 0, inserting: [continuation])
        }
        #expect(try ResidentRowStore(rows: [Self.row(.normal, id: 1), continuation], mode: .residentWrapped).count == 2)
    }

    @Test("continuations must follow their line, including across chunks", arguments: [
        (kinds: [GUIVisualRow.Kind.normal, .wrapContinuation, .foldStart(sourceLines: 2), .wrapContinuation], follows: true),
        (kinds: [.virtualLine, .block, .normal, .wrapContinuation], follows: true),
        (kinds: [.wrapContinuation, .normal], follows: false),
        (kinds: [.virtualLine, .wrapContinuation, .normal], follows: false),
        (kinds: [.normal, .block, .wrapContinuation], follows: false),
        (kinds: [.normal, .virtualLine, .wrapContinuation], follows: false),
    ])
    func continuationsFollowTheirLines(kinds: [GUIVisualRow.Kind], follows: Bool) throws {
        let store = try ResidentRowStore(rows: Self.rows(kinds), mode: .residentWrapped)
        #expect(store.continuationsFollowTheirLines == follows)

        // The same shape with the offending boundary on a chunk edge: 200 normal rows split into chunks of 100.
        let padded = Array(repeating: GUIVisualRow.Kind.normal, count: 100 - kinds.count + 1) + kinds
            + Array(repeating: .normal, count: 99)
        let large = try ResidentRowStore(rows: Self.rows(padded), mode: .residentWrapped)
        #expect(large.chunkCount == 2)
        let leadingContinuation = kinds.first == .wrapContinuation
        // Padding in front gives a leading continuation a normal row to follow.
        #expect(large.continuationsFollowTheirLines == (follows || leadingContinuation))
    }

    @Test("an empty store has no lines and no groups")
    func emptyStore() {
        let store = ResidentRowStore(mode: .resident)
        #expect(store.sourceLineCount == 0)
        #expect(store.continuationsFollowTheirLines)
        #expect(store.group(containingSourceLine: 0) == nil)
        #expect(store.lowerBound(bufferLine: 0) == 0)
    }

    // MARK: - Oracle

    /// Checks every rank and line against a direct scan of `rows`.
    private func expectLookups(_ store: ResidentRowStore, matching rows: [GUIVisualRow]) {
        var expectedLines: [UInt32] = []
        var countRanks: [Int] = []  // count-bearing rank of each source line
        var lineCount = 0
        var lastCount = 0
        for (rank, row) in rows.enumerated() {
            let count = row.sourceLineCount
            expectedLines.append(UInt32(count > 0 ? lineCount : lineCount - lastCount))
            if count > 0 {
                countRanks.append(contentsOf: repeatElement(rank, count: count))
                lineCount += count
                lastCount = count
            }
        }
        #expect(store.sourceLineCount == lineCount)
        #expect(store.rows(in: 0..<store.count).rows.map(\.bufLine) == expectedLines)
        for (line, countRank) in countRanks.enumerated() {
            let firstLine = Int(expectedLines[countRank])
            let expected = ResidentSourceLineGroup(
                firstRank: firstLine == 0 ? 0 : countRank, countRowRank: countRank,
                firstLine: firstLine, lineCount: rows[countRank].sourceLineCount
            )
            #expect(store.group(containingSourceLine: line) == expected, "line \(line)")
            #expect(store.lowerBound(bufferLine: UInt32(line)) == expected.firstRank, "line \(line)")
        }
        #expect(store.group(containingSourceLine: lineCount) == nil)
        #expect(store.group(containingSourceLine: -1) == nil)
        #expect(store.lowerBound(bufferLine: UInt32(lineCount)) == store.count)
    }

    private static func rows(_ kinds: [GUIVisualRow.Kind]) -> [GUIVisualRow] {
        kinds.enumerated().map { row($1, id: UInt64($0 + 1)) }
    }

    private static func row(_ kind: GUIVisualRow.Kind, id: UInt64) -> GUIVisualRow {
        // The embedded buffer line is deliberately stale: resident stores project lines from counts.
        GUIVisualRow(kind: kind, rowId: id, bufLine: 9_999, contentHash: UInt32(truncatingIfNeeded: id), text: "row \(id)", spans: [])
    }
}
