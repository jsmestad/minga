import MingaProtocol
import Testing

/// Differential parity between shipping viewport clipping and a reference that always rebuilds the clipped row, so retained-row reuse cannot change output.
@Suite("Resident clip reuse parity")
struct ResidentClipParityTests {
    private static let texts: [String] = [
        "", "a", "abcdef", "a界b", "界界abc", "é🙂z", "e\u{301}e\u{301}x", "👩‍👩‍👧z",
        "a\r\nb", "\r\n", "🇺🇸🇨🇦", "\tx y", "ｱ全角Ａ", "한글", "𠀀b", "x\u{20DD}y",
    ]

    private static let graphemes: [String] = [
        "a", "Z", " ", "\t", "é", "e\u{301}", "界", "한", "🙂", "👩‍👩‍👧", "🇺🇸", "\r\n", "ｱ", "𠀀", "x\u{20DD}",
    ]

    @Test("clip matches the rebuilding reference across offsets, widths, and span boundaries")
    func clipMatchesReferenceCorpus() {
        var mismatches: [String] = []
        for text in Self.texts {
            let width = GUIDisplayColumnMap(text).displayWidth
            for spans in Self.spanSets(displayWidth: width) {
                let row = Self.row(text: text, spans: spans)
                for scrollLeft in Self.scrollOffsets(displayWidth: width) {
                    for viewportCols in Self.viewportWidths(text: text, displayWidth: width) {
                        let expected = Self.referenceClip(row: row, scrollLeft: scrollLeft, viewportCols: viewportCols).row
                        let actual = ResidentRenderPreparation.clip(row: row, scrollLeft: scrollLeft, viewportCols: viewportCols)
                        if actual != expected, mismatches.count < 8 {
                            mismatches.append("\(text.debugDescription) spans=\(spans.map { ($0.startCol, $0.endCol) }) left=\(scrollLeft) cols=\(viewportCols)")
                        }
                    }
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
    }

    @Test("prepared commands match reference text, styles, glyph origin, and composed UTF-16 bounds")
    func prepareMatchesReferenceCommands() throws {
        var mismatches: [String] = []
        for spanCase in 0..<Self.spanSets(displayWidth: 1).count {
            let rows = Self.texts.enumerated().map { line, text in
                Self.row(text: text, spans: Self.spanSets(displayWidth: GUIDisplayColumnMap(text).displayWidth)[spanCase], line: line)
            }
            let content = try GUIWindowContent(
                windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
                rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: []
            )
            for scrollLeft in [-3, 0, 1, 2, 5] {
                for viewportCols in [-1, 0, 1, 2, 3, 4, 7, 80] {
                    let prepared = ResidentRenderPreparation.prepare(
                        content: content, fallbackVisibleRows: rows.count, overscanRows: 0,
                        scrollLeft: scrollLeft, viewportCols: viewportCols
                    )
                    #expect(prepared.commands.count == rows.count)
                    for (command, source) in zip(prepared.commands, rows) {
                        let expected = Self.referenceClip(
                            row: source, scrollLeft: scrollLeft, viewportCols: viewportCols, glyphAligned: true
                        )
                        let matches = command.row == expected.row
                            && command.composedUTF16Start == expected.startUTF16
                            && command.composedUTF16End == expected.startUTF16 + expected.row.text.utf16.count
                            && command.composedStartColumn == expected.startColumn
                            && command.gutterBufferLine == source.bufLine
                        if !matches, mismatches.count < 8 {
                            mismatches.append("\(source.text.debugDescription) span=\(spanCase) left=\(scrollLeft) cols=\(viewportCols)")
                        }
                    }
                }
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
    }

    @Test("a slice starting in an emoji places the following character at the resident cursor column")
    func clippedEmojiKeepsFollowingCharacterAtCursor() throws {
        let row = Self.row(text: "a😀b", spans: [Self.span(3, 4)])
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 3, cursorShape: .block,
            scrollLeft: 3, rowStoreMode: .resident, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: []
        )
        // The renderer keeps one column of left overscan, so the clip starts at 2.
        let command = try #require(ResidentRenderPreparation.prepare(
            content: content, fallbackVisibleRows: 1, overscanRows: 0, scrollLeft: 2, viewportCols: 16
        ).commands.first)
        #expect(command.row.text == "😀b")
        #expect(command.composedStartColumn == 1)
        #expect(command.composedUTF16Start == 1)
        #expect(command.composedUTF16End == 4)
        #expect(command.row.spans == [Self.span(2, 3)])
        let bColumnInSlice = GUIDisplayColumnMap(command.row.text)
            .displayColumn(atUTF16Offset: 3 - command.composedUTF16Start)
        let bColumnInPane = command.composedStartColumn + bColumnInSlice - Int(content.scrollLeft)
        #expect(bColumnInPane == Int(content.cursorCol) - Int(content.scrollLeft))
    }

    @Test("a right-clipped emoji leaves no highlight beyond the retained text")
    func rightClippedEmojiDropsItsSpan() throws {
        let row = Self.row(text: "a😀b", spans: [Self.span(1, 3)])
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: .resident, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: []
        )
        let command = try #require(ResidentRenderPreparation.prepare(
            content: content, fallbackVisibleRows: 1, overscanRows: 0, viewportCols: 2
        ).commands.first)
        #expect(command.row.text == "a")
        #expect(command.row.spans.isEmpty)
    }

    @Test("random rows clip identically to the rebuilding reference")
    func randomRowsMatchReference() {
        var random = SplitMix64(seed: 0x5EED_C11F)
        var mismatches: [String] = []
        for _ in 0..<4_000 {
            let text = (0..<random.next(below: 14)).map { _ in Self.graphemes[random.next(below: Self.graphemes.count)] }.joined()
            let width = GUIDisplayColumnMap(text).displayWidth
            let spans = (0..<random.next(below: 5)).map { _ in
                Self.span(UInt16(random.next(below: width + 4)), UInt16(random.next(below: width + 4)))
            }
            let row = Self.row(text: text, spans: spans)
            let scrollLeft = random.next(below: width + 6) - 3
            // Bias widths toward the UTF-8 fit bound where reuse and rebuild meet.
            let viewportCols = random.next(below: 2) == 0
                ? random.next(below: width + 6) - 2
                : text.utf8.count + random.next(below: 3) - 1
            let expected = Self.referenceClip(row: row, scrollLeft: scrollLeft, viewportCols: viewportCols).row
            if ResidentRenderPreparation.clip(row: row, scrollLeft: scrollLeft, viewportCols: viewportCols) != expected,
               mismatches.count < 8 {
                mismatches.append("\(text.debugDescription) spans=\(spans.map { ($0.startCol, $0.endCol) }) left=\(scrollLeft) cols=\(viewportCols)")
            }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
    }

    @Test("retained rows keep content while dropped, overflowing, and scrolled spans are normalized")
    func retainedAndNormalizedRows() {
        let plain = Self.row(text: "a界👩‍👩‍👧\r\n", spans: [])
        #expect(ResidentRenderPreparation.clip(row: plain, scrollLeft: 0, viewportCols: plain.text.utf8.count) == plain)
        #expect(ResidentRenderPreparation.clip(row: plain, scrollLeft: -4, viewportCols: 5) == plain)
        #expect(ResidentRenderPreparation.clip(row: plain, scrollLeft: 0, viewportCols: 2).text == "a")

        let styled = Self.row(text: "let x", spans: [Self.span(0, 3), Self.span(4, 5)])
        #expect(ResidentRenderPreparation.clip(row: styled, scrollLeft: 0, viewportCols: 5) == styled)

        let overflowing = ResidentRenderPreparation.clip(
            row: Self.row(text: "let x", spans: [Self.span(0, 3), Self.span(4, 9), Self.span(2, 2), Self.span(4, 1)]),
            scrollLeft: 0, viewportCols: 80
        )
        #expect(overflowing.text == "let x")
        #expect(overflowing.spans.map { [$0.startCol, $0.endCol] } == [[0, 3], [4, 5]])

        let scrolled = ResidentRenderPreparation.clip(row: styled, scrollLeft: 1, viewportCols: 80)
        #expect(scrolled.text == "et x")
        #expect(scrolled == Self.referenceClip(row: styled, scrollLeft: 1, viewportCols: 80).row)
        #expect(scrolled.spans.map { [$0.startCol, $0.endCol] } == [[0, 2], [3, 4]])
    }

    // MARK: - Reference

    /// Rebuilding clip semantics: every non-empty row is re-sliced, re-spanned, and re-hashed.
    private static func referenceClip(
        row: GUIVisualRow, scrollLeft: Int, viewportCols: Int, glyphAligned: Bool = false
    ) -> (row: GUIVisualRow, startUTF16: Int, startColumn: Int) {
        let text = row.text
        guard !text.isEmpty else { return (row, 0, 0) }
        let columns = GUIDisplayColumnMap(text)
        let clipStart = max(scrollLeft, 0)
        let clipLimit = clipStart + max(viewportCols, 0)
        var column = 0
        var start = text.endIndex
        var end = text.endIndex
        if viewportCols > 0 {
            for index in text.indices {
                let nextIndex = text.index(after: index)
                let nextColumn = columns.displayColumn(atUTF16Offset: nextIndex.utf16Offset(in: text))
                if nextColumn > clipLimit {
                    end = index
                    break
                }
                if start == text.endIndex, column <= clipStart,
                   clipStart < nextColumn || clipStart == column { start = index }
                column = nextColumn
            }
        }
        let clipEnd = column
        guard start < end else {
            return (referenceRebuilt(row, text: "", spans: [], startColumn: clipStart, endColumn: clipStart,
                                     startUTF16: text.utf16.count), text.utf16.count, clipStart)
        }
        // Prepared commands position text and styles at the retained glyph's origin,
        // while the standalone clip API rebases styles to the requested viewport column.
        let startUTF16 = start.utf16Offset(in: text)
        let startColumn = glyphAligned ? columns.displayColumn(atUTF16Offset: startUTF16) : clipStart
        let spans = row.spans.compactMap { span -> GUIHighlightSpan? in
            let start = Int(span.startCol)
            let end = Int(span.endCol)
            guard end > startColumn, start < clipEnd else { return nil }
            let newStart = UInt16(clamping: max(start - startColumn, 0))
            let newEnd = UInt16(clamping: min(end, clipEnd) - startColumn)
            guard newStart < newEnd else { return nil }
            return GUIHighlightSpan(startCol: newStart, endCol: newEnd, fg: span.fg, bg: span.bg,
                                    attrs: span.attrs, fontWeight: span.fontWeight, fontId: span.fontId)
        }
        // A slice that keeps the whole row and every span unchanged is the source row, hash included.
        if clipStart == 0, start == text.startIndex, end == text.endIndex, spans == row.spans {
            return (row, 0, 0)
        }
        return (referenceRebuilt(row, text: String(text[start..<end]), spans: spans,
                                 startColumn: startColumn, endColumn: clipEnd, startUTF16: startUTF16),
                startUTF16, startColumn)
    }

    /// Any other slice hashes its extent, so the same row clipped at two widths never shares a cached texture.
    private static func referenceRebuilt(
        _ row: GUIVisualRow, text: String, spans: [GUIHighlightSpan], startColumn: Int, endColumn: Int, startUTF16: Int
    ) -> GUIVisualRow {
        var hasher = Hasher()
        hasher.combine(row.contentHash)
        hasher.combine(startColumn)
        hasher.combine(endColumn)
        hasher.combine(startUTF16)
        hasher.combine(text.utf16.count)
        return GUIVisualRow(kind: row.kind, rowId: row.rowId, bufLine: row.bufLine,
                            contentHash: UInt32(truncatingIfNeeded: hasher.finalize()), text: text, spans: spans)
    }

    // MARK: - Fixtures

    private static func spanSets(displayWidth width: Int) -> [[GUIHighlightSpan]] {
        let end = UInt16(width)
        return [
            [],
            [span(0, end)],
            [span(0, 1), span(1, end)],
            [span(1, 2)],
            [span(0, end + 1)],
            [span(0, UInt16.max)],
            [span(end, end + 2)],
            [span(1, 1)],
            [span(3, 1)],
            [span(0, end), span(2, 2)],
        ]
    }

    private static func scrollOffsets(displayWidth width: Int) -> [Int] {
        [-5, -1, 0, 1, 2, 3, width - 1, width, width + 1, 100]
    }

    private static func viewportWidths(text: String, displayWidth width: Int) -> [Int] {
        let bytes = text.utf8.count
        return [-2, 0, 1, 2, 3, width - 1, width, width + 1, bytes - 1, bytes, bytes + 1, 80, Int(UInt16.max)]
    }

    private static func row(text: String, spans: [GUIHighlightSpan], line: Int = 3) -> GUIVisualRow {
        GUIVisualRow(kind: .normal, rowId: UInt64(line + 1), bufLine: UInt32(line),
                     contentHash: 0xC0FFEE &+ UInt32(line), text: text, spans: spans)
    }

    private static func span(_ start: UInt16, _ end: UInt16) -> GUIHighlightSpan {
        GUIHighlightSpan(startCol: start, endCol: end, fg: 0x112233, bg: 0x445566, attrs: 0x05, fontWeight: 3, fontId: 1)
    }
}

/// Deterministic generator so random parity failures reproduce.
private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next(below bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        value ^= value >> 31
        return Int(value % UInt64(max(bound, 1)))
    }
}
