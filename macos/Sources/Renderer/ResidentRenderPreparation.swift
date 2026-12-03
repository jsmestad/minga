import Foundation

/// Rasterization-independent command for one row consumed by the CoreText renderer.
/// It contains the viewport-clipped text/styles and the gutter source line needed
/// before any atlas lookup or Metal buffer allocation occurs.
public struct ResidentPreparedRowCommand: Sendable, Equatable {
    /// Store index of the row: the coordinate of wire row references, semantics lookups and pointer hits.
    public let rowIndex: UInt32
    public let composedUTF16Start: Int
    public let composedUTF16End: Int
    /// Display-column origin of the first retained glyph, which may straddle the slice start.
    public let composedStartColumn: Int
    public let displayRow: UInt16
    /// Visible rows from the committed origin to this row, negative above it. The row's y position follows from it.
    public let presentationRow: Int
    public let gutterBufferLine: UInt32
    public let row: GUIVisualRow
}

/// Production visible-range and CoreText command preparation shared by the
/// shipping renderer and optimized release harness.
public struct ResidentRenderPreparationResult: Sendable {
    /// Visible ranks of the selected rows. Rows a closed fold hides are not selected, so the rows' store indices may skip.
    public let visibleRanks: Range<Int>
    /// The selected rows in visible order; `commands` holds one command per row, in the same order.
    public let rows: [GUIVisualRow]
    public let commands: [ResidentPreparedRowCommand]
    /// Visible rank of the committed origin; local scrolling changes the selected ranks, not this origin.
    public let originRank: Int
    /// Signed distance from the selected ranks' start to the committed origin, negative when the selection starts below it.
    public let overscanBeforeRows: Int
    public let counters: ResidentRowStoreCounters
    public let decorationsVisited: Int

    /// Store indices from the first selected row through the last. Hidden rows inside it are not drawn.
    public var storeSpan: Range<Int> {
        guard let first = commands.first, let last = commands.last else { return 0..<0 }
        return Int(first.rowIndex)..<(Int(last.rowIndex) + 1)
    }
}

/// Metal-free portion of the shipping CoreText command-preparation path.
public enum ResidentRenderPreparation {
    public static func decorationCount(content: GUIWindowContent) -> Int {
        (content.selection == nil ? 0 : 1) + content.searchMatches.count +
            content.diagnosticUnderlines.count + content.documentHighlights.count +
            content.lineAnnotations.count
    }

    public static func prepare(
        content: GUIWindowContent,
        fallbackVisibleRows: Int,
        overscanRows: Int,
        localOffsetRows: Double = 0,
        scrollLeft: Int = 0,
        viewportCols: Int = Int(UInt16.max)
    ) -> ResidentRenderPreparationResult {
        let origin = content.presentationRowOrigin

        let overscan = max(overscanRows, 0)
        // Select the local viewport in visible ranks, but keep row coordinates relative to the committed origin.
        // Fractional scrolling exposes one extra row. Work stays bounded regardless of travel distance or fold size.
        let localStart = Double(origin) + localOffsetRows
        let lower = Int(floor(localStart)) - overscan
        let upper = max(Int(ceil(localStart + Double(fallbackVisibleRows))) + overscan, lower)
        let selected = content.presentedRows(visibleRanks: lower..<upper)
        let first = selected.visibleRanks.lowerBound
        let clipStart = max(scrollLeft, 0)
        let clipWidth = max(viewportCols, 0)
        let commands = zip(selected.rows, selected.storeIndices).enumerated().map { index, entry in
            let (row, storeIndex) = entry
            let slice = clipped(row: row, scrollLeft: clipStart, viewportCols: clipWidth, alignToGlyphStart: true)
            return ResidentPreparedRowCommand(
                rowIndex: UInt32(storeIndex),
                composedUTF16Start: slice.startUTF16,
                composedUTF16End: slice.startUTF16 + slice.row.text.utf16.count,
                composedStartColumn: slice.startColumn,
                displayRow: UInt16(clamping: index),
                presentationRow: first + index - origin,
                gutterBufferLine: row.bufLine,
                row: slice.row
            )
        }

        return ResidentRenderPreparationResult(
            visibleRanks: selected.visibleRanks,
            rows: selected.rows,
            commands: commands,
            originRank: origin,
            overscanBeforeRows: origin - first,
            counters: selected.counters,
            decorationsVisited: decorationCount(content: content)
        )
    }

    /// Shipping viewport clipping for CoreText rows and their style spans.
    public static func clip(row: GUIVisualRow, scrollLeft: Int, viewportCols: Int) -> GUIVisualRow {
        clipped(row: row, scrollLeft: scrollLeft, viewportCols: viewportCols).row
    }

    private static func clipped(
        row: GUIVisualRow, scrollLeft: Int, viewportCols: Int, alignToGlyphStart: Bool = false
    ) -> (row: GUIVisualRow, startUTF16: Int, startColumn: Int) {
        let text = row.text
        guard !text.isEmpty else { return (row, 0, 0) }
        let clipStart = max(scrollLeft, 0)
        let clipWidth = max(viewportCols, 0)
        // UTF-8 byte count bounds display width for an unstyled row.
        // Retain a fitting unscrolled row without walking its graphemes.
        if clipStart == 0, row.spans.isEmpty, text.utf8.count <= clipWidth { return (row, 0, 0) }
        let clipLimit = clipStart + clipWidth
        var column = 0
        var index = text.startIndex
        var start = text.endIndex
        var firstGlyphColumn = clipStart
        var end = text.endIndex
        // Walk only as far as the viewport edge; retain the existing wide-character clipping semantics.
        while index < text.endIndex {
            if column >= clipLimit {
                end = index
                break
            }
            let nextColumn = column + displayColumnWidth(text[index])
            if column <= clipStart && clipStart < nextColumn {
                start = index
                firstGlyphColumn = column
            }
            if clipLimit < nextColumn {
                end = index
                column = clipLimit
                break
            }
            column = nextColumn
            index = text.index(after: index)
        }
        let clipEnd = min(clipLimit, column)
        guard clipStart < clipEnd else {
            return (rebuilt(row, text: "", spans: [], startColumn: clipStart, endColumn: clipStart,
                            startUTF16: text.utf16.count), text.utf16.count, clipStart)
        }
        // Reuse a whole unscrolled row only when every span survives normalization.
        if clipStart == 0, start == text.startIndex, end == text.endIndex,
           row.spans.allSatisfy({ $0.startCol < $0.endCol && Int($0.endCol) <= clipEnd }) {
            return (row, 0, 0)
        }
        let clippedText = String(text[start..<end])
        let startColumn = alignToGlyphStart ? firstGlyphColumn : clipStart
        let clippedSpans = row.spans.compactMap { span -> GUIHighlightSpan? in
            let start = Int(span.startCol)
            let end = Int(span.endCol)
            guard end > startColumn, start < clipEnd else { return nil }
            let newStart = UInt16(clamping: max(start - startColumn, 0))
            let newEnd = UInt16(clamping: min(end - startColumn, clipEnd - startColumn))
            guard newStart < newEnd else { return nil }
            return GUIHighlightSpan(startCol: newStart, endCol: newEnd, fg: span.fg, bg: span.bg,
                                    attrs: span.attrs, fontWeight: span.fontWeight, fontId: span.fontId)
        }
        let startUTF16 = start.utf16Offset(in: text)
        return (rebuilt(row, text: clippedText, spans: clippedSpans,
                        startColumn: startColumn, endColumn: clipEnd, startUTF16: startUTF16),
                startUTF16, startColumn)
    }

    /// A rebuilt row is a slice of its source, so its hash covers the slice's extent as well as the source content.
    /// Text layouts and atlas textures are retained by row identity and hash; a row clipped at a narrower pane width
    /// must not hash like the same row clipped wider, or a widened pane keeps drawing the narrow slice (#4791).
    private static func rebuilt(_ row: GUIVisualRow, text: String,
                                spans: [GUIHighlightSpan], startColumn: Int, endColumn: Int,
                                startUTF16: Int) -> GUIVisualRow {
        var hasher = Hasher()
        hasher.combine(row.contentHash)
        hasher.combine(startColumn)
        hasher.combine(endColumn)
        hasher.combine(startUTF16)
        hasher.combine(text.utf16.count)
        return GUIVisualRow(kind: row.kind, rowId: row.rowId, bufLine: row.bufLine,
                            contentHash: UInt32(truncatingIfNeeded: hasher.finalize()), text: text, spans: spans)
    }

    private static func displayColumnWidth(_ character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 1 }
        let value = scalar.value
        if (value >= 0x1100 && value <= 0x115F) || (value >= 0x2E80 && value <= 0x303E)
            || (value >= 0x3040 && value <= 0x33BF) || (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0x4E00 && value <= 0xA4CF) || (value >= 0xAC00 && value <= 0xD7AF)
            || (value >= 0xF900 && value <= 0xFAFF) || (value >= 0xFE30 && value <= 0xFE6F)
            || (value >= 0xFF01 && value <= 0xFF60) || (value >= 0xFFE0 && value <= 0xFFE6)
            || (value >= 0x20000 && value <= 0x2FA1F) { return 2 }
        return 1
    }
}
