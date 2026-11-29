/// Semantic window content decoded from the gui_window_content (0x80) opcode.
///
/// Replaces LineBuffer-based rendering for buffer windows. The BEAM sends
/// pre-resolved visual rows with composed text, highlight spans, selection,
/// search matches, and diagnostic ranges. Swift renders this directly via
/// CoreText without interpreting cell-grid draw_text commands.
///
/// Phase 2: stored alongside LineBuffer, not yet used for rendering.
/// Phase 3: replaces LineBuffer for buffer window content.

import Foundation

// MARK: - Display column mapping

/// Maps the BEAM's display-column coordinates to grapheme and UTF-16 boundaries.
///
/// The map follows `Minga.Core.Unicode.grapheme_width/1`. It keeps AppKit text
/// ranges coherent without treating display columns as string offsets.
public struct GUIDisplayColumnMap: Sendable {
    private struct Entry: Sendable {
        let displayRange: Range<Int>
        let utf16Range: Range<Int>
    }

    private let entries: [Entry]
    public let displayWidth: Int
    public let utf16Length: Int
    /// UTF-16 units inspected while constructing this bounded map.
    public let utf16UnitsVisited: Int

    public init(_ text: String, limitedTo requestedDisplayRange: Range<Int>? = nil) {
        var entries: [Entry] = []
        if let requestedDisplayRange {
            entries.reserveCapacity(max(requestedDisplayRange.count, 0))
        }
        var displayColumn = 0
        var utf16Offset = 0
        for character in text {
            let width = Self.width(of: character)
            if let requestedDisplayRange,
               displayColumn > requestedDisplayRange.upperBound
                || (displayColumn == requestedDisplayRange.upperBound && width > 0) { break }
            let utf16Count = String(character).utf16.count
            let nextDisplayColumn = displayColumn + width
            let intersectsRequestedRange = requestedDisplayRange.map {
                if width == 0 {
                    return displayColumn >= $0.lowerBound && displayColumn <= $0.upperBound
                }
                return nextDisplayColumn > $0.lowerBound && displayColumn < $0.upperBound
            } ?? true
            if intersectsRequestedRange {
                entries.append(Entry(
                    displayRange: displayColumn..<nextDisplayColumn,
                    utf16Range: utf16Offset..<(utf16Offset + utf16Count)
                ))
            }
            displayColumn = nextDisplayColumn
            utf16Offset += utf16Count
        }
        self.entries = entries
        displayWidth = displayColumn
        utf16Length = utf16Offset
        utf16UnitsVisited = utf16Offset
    }

    /// Returns the UTF-16 range occupied by graphemes that intersect the display-column range.
    public func utf16Range(intersecting displayRange: Range<Int>) -> Range<Int>? {
        guard !displayRange.isEmpty else {
            let offset = utf16Offset(at: displayRange.lowerBound)
            return offset..<offset
        }
        let matches = entries.filter { entry in
            if entry.displayRange.isEmpty {
                return entry.displayRange.lowerBound >= displayRange.lowerBound
                    && entry.displayRange.lowerBound <= displayRange.upperBound
            }
            return entry.displayRange.overlaps(displayRange)
        }
        guard let first = matches.first, let last = matches.last else { return nil }
        return first.utf16Range.lowerBound..<last.utf16Range.upperBound
    }

    /// Returns a clamped UTF-16 insertion offset for one display-column boundary.
    public func utf16Offset(at displayColumn: Int) -> Int {
        let column = min(max(displayColumn, 0), displayWidth)
        if column == displayWidth { return utf16Length }
        guard let entry = entries.first(where: { $0.displayRange.contains(column) || $0.displayRange.lowerBound >= column }) else {
            return utf16Length
        }
        return entry.utf16Range.lowerBound
    }

    /// Returns the display-column boundary at or before one UTF-16 offset.
    public func displayColumn(atUTF16Offset utf16Offset: Int) -> Int {
        let offset = min(max(utf16Offset, 0), utf16Length)
        if offset == utf16Length { return displayWidth }
        guard let entry = entries.first(where: { $0.utf16Range.contains(offset) || $0.utf16Range.lowerBound >= offset }) else {
            return displayWidth
        }
        return entry.displayRange.lowerBound
    }

    private static func width(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 0 }
        let value = scalar.value
        if value <= 0x001F || value == 0x007F || (value >= 0x0300 && value <= 0x036F)
            || (value >= 0x1AB0 && value <= 0x1AFF) || (value >= 0x1DC0 && value <= 0x1DFF)
            || (value >= 0x20D0 && value <= 0x20FF) || (value >= 0xFE20 && value <= 0xFE2F)
            || value == 0x200B || value == 0x200C || value == 0x200D || value == 0xFEFF
            || (value >= 0xFE00 && value <= 0xFE0F) || (value >= 0xE0100 && value <= 0xE01EF) { return 0 }
        if (value >= 0x4E00 && value <= 0x9FFF) || (value >= 0x3400 && value <= 0x4DBF)
            || (value >= 0x20000 && value <= 0x2EBEF) || (value >= 0x30000 && value <= 0x3134F)
            || (value >= 0xF900 && value <= 0xFAFF) || (value >= 0x2F800 && value <= 0x2FA1F)
            || (value >= 0xAC00 && value <= 0xD7AF) || (value >= 0x2E80 && value <= 0x33FF)
            || (value >= 0xFE30 && value <= 0xFE6F) || (value >= 0xFF01 && value <= 0xFF60)
            || (value >= 0xFFE0 && value <= 0xFFE6) || (value >= 0x1F1E0 && value <= 0x1F1FF)
            || (value >= 0x1F300 && value <= 0x1FAFF) { return 2 }
        return 1
    }
}

// MARK: - Row type

/// What kind of content a visual row represents.
public enum GUIVisualRowType: UInt8, Sendable {
    case normal = 0
    case foldStart = 1
    case virtualLine = 2
    case block = 3
    case wrapContinuation = 4
}

// MARK: - Highlight span

/// A pre-resolved highlight span from the BEAM's syntax highlighter.
///
/// Colors are already resolved to 24-bit RGB. Swift applies them directly
/// when building NSAttributedString; no syntax-token-to-theme mapping.
public struct GUIHighlightSpan: Sendable, Equatable {
    public let startCol: UInt16
    public let endCol: UInt16
    public let fg: UInt32      // 24-bit RGB
    public let bg: UInt32      // 24-bit RGB (0 = transparent)
    public let attrs: UInt8    // bit 0: bold, 1: italic, 2: underline, 3: strikethrough, 4: curl
    public let fontWeight: UInt8
    public let fontId: UInt8

    public init(startCol: UInt16, endCol: UInt16, fg: UInt32, bg: UInt32, attrs: UInt8, fontWeight: UInt8, fontId: UInt8) {
        self.startCol = startCol
        self.endCol = endCol
        self.fg = fg
        self.bg = bg
        self.attrs = attrs
        self.fontWeight = fontWeight
        self.fontId = fontId
    }

    public var isBold: Bool { attrs & 0x01 != 0 }
    public var isItalic: Bool { attrs & 0x02 != 0 }
    public var isUnderline: Bool { attrs & 0x04 != 0 }
    public var isStrikethrough: Bool { attrs & 0x08 != 0 }
    public var isCurl: Bool { attrs & 0x10 != 0 }
}

// MARK: - Visual row

/// A single visual row as the GUI should render it.
///
/// The BEAM has already resolved word wrap, folding, virtual text splicing,
/// and conceal ranges. The `text` field is the final composed UTF-8 string.
public struct GUIVisualRow: Sendable, Equatable {
    /// What a row shows. Only a fold header's source-line count varies, so only it is stored; every other kind implies its count.
    public enum Kind: Sendable, Equatable {
        case normal
        /// A closed fold's header row, standing for its own line plus the lines the fold hides.
        case foldStart(sourceLines: UInt32)
        case virtualLine
        case block
        case wrapContinuation

        /// The kind a wire row stands for, or nil when its source-line count disagrees with its type.
        ///
        /// A normal row stands for exactly 1 line, a fold header for 1 through `maxFoldSourceLines`, and every other row for 0.
        public init?(rowType: GUIVisualRowType, sourceLines: UInt32) {
            switch (rowType, sourceLines) {
            case (.normal, 1): self = .normal
            case (.foldStart, 1...GUIVisualRow.maxFoldSourceLines): self = .foldStart(sourceLines: sourceLines)
            case (.virtualLine, 0): self = .virtualLine
            case (.block, 0): self = .block
            case (.wrapContinuation, 0): self = .wrapContinuation
            case (.normal, _), (.foldStart, _), (.virtualLine, _), (.block, _), (.wrapContinuation, _): return nil
            }
        }
    }

    /// Largest source-line count a fold header may carry on the wire.
    public static let maxFoldSourceLines: UInt32 = 67_108_862

    public let kind: Kind
    public let rowId: UInt64
    public let bufLine: UInt32
    public let contentHash: UInt32
    public let text: String
    public let spans: [GUIHighlightSpan]

    public init(kind: Kind, rowId: UInt64, bufLine: UInt32, contentHash: UInt32, text: String, spans: [GUIHighlightSpan]) {
        self.kind = kind
        self.rowId = rowId
        self.bufLine = bufLine
        self.contentHash = contentHash
        self.text = text
        self.spans = spans
    }

    /// The wire row type, without a fold header's count.
    public var rowType: GUIVisualRowType {
        switch kind {
        case .normal: .normal
        case .foldStart: .foldStart
        case .virtualLine: .virtualLine
        case .block: .block
        case .wrapContinuation: .wrapContinuation
        }
    }

    /// Number of source lines this row stands for in a resident store.
    ///
    /// A normal row stands for one line and a fold header for the lines it covers. Wrap continuations, virtual lines and block rows stand for none and belong to the group of the row before them.
    public var sourceLineCount: Int {
        switch kind {
        case .normal: 1
        case .foldStart(let sourceLines): Int(sourceLines)
        case .virtualLine, .block, .wrapContinuation: 0
        }
    }

    /// Whether the row shows source text: a normal row, a fold header or a wrap continuation. Virtual and block rows show none.
    public var showsSourceText: Bool {
        switch kind {
        case .normal, .foldStart, .wrapContinuation: true
        case .virtualLine, .block: false
        }
    }

    /// Whether the row shows source line `line`. A fold header shows every line its closed fold covers, so a line hidden in the fold resolves to the header.
    public func showsSource(line: UInt32) -> Bool {
        switch kind {
        case .normal, .wrapContinuation: line == bufLine
        case .foldStart(let sourceLines): line >= bufLine && line - bufLine < sourceLines
        case .virtualLine, .block: false
        }
    }

    /// The same row with a different buffer line, used to project a resident row onto its current line.
    public func placed(atBufferLine line: UInt32) -> GUIVisualRow {
        guard line != bufLine else { return self }
        return GUIVisualRow(kind: kind, rowId: rowId, bufLine: line, contentHash: contentHash, text: text, spans: spans)
    }
}

// MARK: - Selection overlay

/// Visual selection in display coordinates, rendered as Metal quads.
public enum GUISelectionType: UInt8, Sendable {
    case char = 1
    case line = 2
    case block = 3
}

public struct GUISelectionOverlay: Sendable, Equatable {
    public let type: GUISelectionType
    public let startRow: UInt16
    public let startCol: UInt16
    public let endRow: UInt16
    public let endCol: UInt16

    public init(type: GUISelectionType, startRow: UInt16, startCol: UInt16, endRow: UInt16, endCol: UInt16) {
        self.type = type
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
    }
}

/// One BEAM-resolved UTF-16 selection range on a presented visual row.
public struct GUIAccessibilityRange: Sendable, Equatable {
    public let row: UInt16
    public let startUTF16: UInt32
    public let endUTF16: UInt32

    public init(row: UInt16, startUTF16: UInt32, endUTF16: UInt32) {
        self.row = row
        self.startUTF16 = startUTF16
        self.endUTF16 = endUTF16
    }
}

/// One BEAM-resolved cursor position on a presented visual row.
public struct GUIAccessibilityCursor: Sendable, Equatable {
    public let row: UInt16
    public let utf16: UInt32

    public init(row: UInt16, utf16: UInt32) {
        self.row = row
        self.utf16 = utf16
    }
}

// MARK: - Search match

/// A search match in display coordinates, rendered as a highlight quad.
public struct GUISearchMatch: Sendable, Equatable {
    public let row: UInt16
    public let startCol: UInt16
    public let endCol: UInt16
    public let isCurrent: Bool

    public init(row: UInt16, startCol: UInt16, endCol: UInt16, isCurrent: Bool) {
        self.row = row
        self.startCol = startCol
        self.endCol = endCol
        self.isCurrent = isCurrent
    }
}

// MARK: - Diagnostic underline

/// Diagnostic severity for underline rendering.
public enum GUIDiagnosticSeverity: UInt8, Sendable {
    case error = 0
    case warning = 1
    case info = 2
    case hint = 3
}

/// A diagnostic range in display coordinates, rendered as an underline.
public struct GUIDiagnosticUnderline: Sendable, Equatable {
    public let startRow: UInt16
    public let startCol: UInt16
    public let endRow: UInt16
    public let endCol: UInt16
    public let severity: GUIDiagnosticSeverity

    public init(startRow: UInt16, startCol: UInt16, endRow: UInt16, endCol: UInt16, severity: GUIDiagnosticSeverity) {
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
        self.severity = severity
    }
}

// MARK: - Document highlight

/// LSP reference values and the editor's transient hover source.
public enum GUIDocumentHighlightKind: UInt8, Sendable {
    case text = 1
    case read = 2
    case write = 3
    case hover = 4
}

/// A document highlight range in display coordinates.
/// Rendered as a subtle background quad behind text, similar to search matches.
public struct GUIDocumentHighlight: Sendable, Equatable {
    public let startRow: UInt16
    public let startCol: UInt16
    public let endRow: UInt16
    public let endCol: UInt16
    public let kind: GUIDocumentHighlightKind

    public init(startRow: UInt16, startCol: UInt16, endRow: UInt16, endCol: UInt16, kind: GUIDocumentHighlightKind) {
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
        self.kind = kind
    }
}

// MARK: - Line annotation

/// The visual kind of a line annotation.
public enum GUILineAnnotationKind: UInt8, Sendable {
    case inlinePill = 0
    case inlineText = 1
    case gutterIcon = 2
}

/// A line annotation in display coordinates.
///
/// Pill badges render as rounded-rect pills after line content.
/// Inline text renders as styled text after line content (no background).
/// Gutter icons render in the sign column.
public struct GUILineAnnotation: Sendable, Equatable {
    public let row: UInt16
    public let kind: GUILineAnnotationKind
    public let fg: UInt32      // 24-bit RGB
    public let bg: UInt32      // 24-bit RGB
    public let text: String

    public init(row: UInt16, kind: GUILineAnnotationKind, fg: UInt32, bg: UInt32, text: String) {
        self.row = row
        self.kind = kind
        self.fg = fg
        self.bg = bg
        self.text = text
    }
}

// MARK: - Pane geometry

public struct GUICellRect: Sendable, Equatable {
    public let row: UInt16
    public let col: UInt16
    public let width: UInt16
    public let height: UInt16

    public init(row: UInt16, col: UInt16, width: UInt16, height: UInt16) {
        self.row = row
        self.col = col
        self.width = width
        self.height = height
    }
}

public struct GUIViewportSummary: Sendable, Equatable {
    public let top: UInt32
    public let left: UInt16
    public let rows: UInt16
    public let cols: UInt16
    public let totalLines: UInt32
    /// Full continuation ordinal, even when a windowed payload omits its prefix.
    public let visualRowOffset: UInt32
    public let totalVisualRows: UInt32

    public init(top: UInt32, left: UInt16, rows: UInt16, cols: UInt16, totalLines: UInt32, visualRowOffset: UInt32, totalVisualRows: UInt32) {
        self.top = top
        self.left = left
        self.rows = rows
        self.cols = cols
        self.totalLines = totalLines
        self.visualRowOffset = visualRowOffset
        self.totalVisualRows = totalVisualRows
    }
}

/// Metadata for client-local presentation scrolling.
///
/// The visible and overscan line ranges are half-open: start is inclusive and end is exclusive.
public struct GUIScrollPresentation: Sendable, Equatable {
    public let windowId: UInt16
    public let resetRequired: Bool
    /// Whether vertical scroll intents step through visual rows rather than source lines.
    public let isWrapped: Bool
    /// Whether the BEAM accepts horizontal pan intent for this pane.
    public let canPanHorizontally: Bool
    public let anchorTop: UInt32
    public let anchorLeft: UInt16
    public let anchorVisualRowOffset: UInt16
    public let visibleStartLine: UInt32
    public let visibleEndLine: UInt32
    public let overscanStartLine: UInt32
    public let overscanEndLine: UInt32
    public let contentEpoch: UInt32
    public let layoutGeneration: UInt32
    /// Monotonic scroll-authority sequence (#2661). Advances only when the BEAM
    /// commits a new anchor for a reason other than an echoed frontend scroll
    /// report, so a frontend can tell a genuine jump apart from its own report
    /// being reflected back even when the jump coincidentally lands on the same
    /// `anchorTop`.
    public let scrollSeq: UInt32
    /// Last horizontal pan input sequence processed for this pane, or zero before any input.
    public let horizontalPanAck: UInt32
    /// Rightmost left column allowed by the BEAM for the committed viewport.
    public let horizontalPanLimit: UInt16

    public init(windowId: UInt16, resetRequired: Bool, anchorTop: UInt32, anchorLeft: UInt16,
                anchorVisualRowOffset: UInt16, visibleStartLine: UInt32, visibleEndLine: UInt32,
                overscanStartLine: UInt32, overscanEndLine: UInt32, contentEpoch: UInt32,
                layoutGeneration: UInt32, scrollSeq: UInt32 = 0, isWrapped: Bool = false,
                canPanHorizontally: Bool = false, horizontalPanAck: UInt32 = 0, horizontalPanLimit: UInt16 = 0) {
        self.windowId = windowId
        self.resetRequired = resetRequired
        self.isWrapped = isWrapped
        self.canPanHorizontally = canPanHorizontally
        self.anchorTop = anchorTop
        self.anchorLeft = anchorLeft
        self.anchorVisualRowOffset = anchorVisualRowOffset
        self.visibleStartLine = visibleStartLine
        self.visibleEndLine = visibleEndLine
        self.overscanStartLine = overscanStartLine
        self.overscanEndLine = overscanEndLine
        self.contentEpoch = contentEpoch
        self.layoutGeneration = layoutGeneration
        self.scrollSeq = scrollSeq
        self.horizontalPanAck = horizontalPanAck
        self.horizontalPanLimit = horizontalPanLimit
    }

    public func isSameAnchorKey(as other: GUIScrollPresentation) -> Bool {
        contentEpoch == other.contentEpoch
            && layoutGeneration == other.layoutGeneration
            && anchorTop == other.anchorTop
            && anchorLeft == other.anchorLeft
            && anchorVisualRowOffset == other.anchorVisualRowOffset
    }

    public func belongsTo(windowId: UInt16, contentEpoch: UInt32) -> Bool {
        self.windowId == windowId && self.contentEpoch == contentEpoch
    }
}

public struct GUIGutterMetrics: Sendable, Equatable {
    public let lineNumberWidth: UInt16
    public let signColWidth: UInt16

    public init(lineNumberWidth: UInt16, signColWidth: UInt16) {
        self.lineNumberWidth = lineNumberWidth
        self.signColWidth = signColWidth
    }
}

public struct GUIHitRegion: Sendable, Equatable {
    public enum Kind: UInt8, Sendable {
        case text = 1
        case gutter = 2
        case foldControl = 3
        case modeline = 4
        case divider = 5
        case statusBar = 6
    }

    public let kind: Kind
    public let rect: GUICellRect
    public let windowId: UInt16

    public init(kind: Kind, rect: GUICellRect, windowId: UInt16) {
        self.kind = kind
        self.rect = rect
        self.windowId = windowId
    }
}

public struct GUICursorline: Sendable, Equatable {
    public let row: UInt16
    public let bg: UInt32

    public init(row: UInt16, bg: UInt32) {
        self.row = row
        self.bg = bg
    }
}

public struct GUIWindowOverlayDelta: Sendable, Equatable {
    public let windowId: UInt16
    public let contentEpoch: UInt32
    public let cursorVisible: Bool
    public let cursorRow: UInt16
    public let cursorCol: UInt16
    public let cursorShape: CursorShape
    public let cursorline: GUICursorline?
    public let accessibilityCursorUTF16: UInt32?
    public let documentHighlights: [GUIDocumentHighlight]

    public init(windowId: UInt16, contentEpoch: UInt32, cursorVisible: Bool, cursorRow: UInt16, cursorCol: UInt16, cursorShape: CursorShape, cursorline: GUICursorline?, accessibilityCursorUTF16: UInt32? = nil, documentHighlights: [GUIDocumentHighlight] = []) {
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.cursorline = cursorline
        self.accessibilityCursorUTF16 = accessibilityCursorUTF16
        self.documentHighlights = documentHighlights
    }
}

/// A retained reference or complete row carried by an A1/A2 update.
public enum GUIWindowRowDeltaEntry: Sendable, Equatable {
    /// Reuses an immutable-base row by durable identity and content hash.
    case reference(rowId: UInt64, contentHash: UInt32)
    /// Carries a complete semantic visual row.
    case full(GUIVisualRow)
}

/// One protocol-v11 A2 splice expressed in immutable-base coordinates.
public struct GUIWindowRowSplice: Sendable, Equatable {
    /// Zero-based start coordinate in the immutable base.
    public let startIndex: UInt32
    /// Number of immutable-base rows deleted.
    public let deleteCount: UInt32
    /// Ref-or-full entries inserted at `startIndex`.
    public let insertEntries: [GUIWindowRowDeltaEntry]

    /// Creates one decoded A2 row splice.
    public init(startIndex: UInt32, deleteCount: UInt32,
                insertEntries: [GUIWindowRowDeltaEntry]) {
        self.startIndex = startIndex
        self.deleteCount = deleteCount
        self.insertEntries = insertEntries
    }
}

/// A decoded A1 complete snapshot, legacy-v10 A2 snapshot, or v11 A2 splice plan.
public struct GUIWindowRowsDelta: Sendable, Equatable {
    public let windowId: UInt16
    public let contentEpoch: UInt32
    public let cursorVisible: Bool
    public let cursorRow: UInt16
    public let cursorCol: UInt16
    public let cursorShape: CursorShape
    public let scrollLeft: UInt16
    /// Complete entries for A1 or legacy-v10 A2; empty for v11 A2.
    public let rows: [GUIWindowRowDeltaEntry]
    /// Immutable base row count for v11 A2.
    public let baseRowCount: UInt32?
    /// Exact result row count for v11 A2.
    public let resultRowCount: UInt32?
    /// V11 A2 row splices; nil for complete snapshots.
    public let rowSplices: [GUIWindowRowSplice]?
    public let selection: GUISelectionOverlay?
    public let searchMatches: [GUISearchMatch]
    public let diagnosticUnderlines: [GUIDiagnosticUnderline]
    public let documentHighlights: [GUIDocumentHighlight]
    public let lineAnnotations: [GUILineAnnotation]
    public let paneGeometry: GUIPaneGeometry?
    public let cursorline: GUICursorline?
    public let scrollPresentation: GUIScrollPresentation?
    public let accessibilityLabel: String
    public let accessibilityGeneration: UInt64
    public let accessibilityCursor: GUIAccessibilityCursor?
    public let accessibilitySelectionRanges: [GUIAccessibilityRange]

    public init(windowId: UInt16, contentEpoch: UInt32, cursorVisible: Bool, cursorRow: UInt16,
         cursorCol: UInt16, cursorShape: CursorShape, scrollLeft: UInt16,
         rows: [GUIWindowRowDeltaEntry], selection: GUISelectionOverlay?,
         searchMatches: [GUISearchMatch], diagnosticUnderlines: [GUIDiagnosticUnderline],
         documentHighlights: [GUIDocumentHighlight], lineAnnotations: [GUILineAnnotation],
         paneGeometry: GUIPaneGeometry?, cursorline: GUICursorline?,
         scrollPresentation: GUIScrollPresentation? = nil,
         accessibilityLabel: String = "",
         accessibilityGeneration: UInt64 = 0,
         accessibilityCursor: GUIAccessibilityCursor? = nil,
         accessibilitySelectionRanges: [GUIAccessibilityRange] = []) {
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.scrollLeft = scrollLeft
        self.rows = rows
        self.baseRowCount = nil
        self.resultRowCount = nil
        self.rowSplices = nil
        self.selection = selection
        self.searchMatches = searchMatches
        self.diagnosticUnderlines = diagnosticUnderlines
        self.documentHighlights = documentHighlights
        self.lineAnnotations = lineAnnotations
        self.paneGeometry = paneGeometry
        self.cursorline = cursorline
        self.scrollPresentation = scrollPresentation
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityGeneration = accessibilityGeneration
        self.accessibilityCursor = accessibilityCursor
        self.accessibilitySelectionRanges = accessibilitySelectionRanges
    }

    /// Creates a protocol-v11 A2 delta containing immutable-base row splices.
    public init(windowId: UInt16, contentEpoch: UInt32, cursorVisible: Bool, cursorRow: UInt16,
         cursorCol: UInt16, cursorShape: CursorShape, scrollLeft: UInt16,
         baseRowCount: UInt32, resultRowCount: UInt32, rowSplices: [GUIWindowRowSplice],
         selection: GUISelectionOverlay?, searchMatches: [GUISearchMatch],
         diagnosticUnderlines: [GUIDiagnosticUnderline],
         documentHighlights: [GUIDocumentHighlight], lineAnnotations: [GUILineAnnotation],
         paneGeometry: GUIPaneGeometry?, cursorline: GUICursorline?,
         scrollPresentation: GUIScrollPresentation? = nil,
         accessibilityLabel: String = "",
         accessibilityGeneration: UInt64 = 0,
         accessibilityCursor: GUIAccessibilityCursor? = nil,
         accessibilitySelectionRanges: [GUIAccessibilityRange] = []) {
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.scrollLeft = scrollLeft
        self.rows = []
        self.baseRowCount = baseRowCount
        self.resultRowCount = resultRowCount
        self.rowSplices = rowSplices
        self.selection = selection
        self.searchMatches = searchMatches
        self.diagnosticUnderlines = diagnosticUnderlines
        self.documentHighlights = documentHighlights
        self.lineAnnotations = lineAnnotations
        self.paneGeometry = paneGeometry
        self.cursorline = cursorline
        self.scrollPresentation = scrollPresentation
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityGeneration = accessibilityGeneration
        self.accessibilityCursor = accessibilityCursor
        self.accessibilitySelectionRanges = accessibilitySelectionRanges
    }
}

public struct GUIPaneGeometry: Sendable, Equatable {
    public let windowId: UInt16
    public let totalRect: GUICellRect
    public let contentRect: GUICellRect
    public let textRect: GUICellRect
    public let gutterRect: GUICellRect
    public let clipRect: GUICellRect
    public let viewport: GUIViewportSummary
    public let gutterMetrics: GUIGutterMetrics
    public let hitRegions: [GUIHitRegion]

    public init(windowId: UInt16, totalRect: GUICellRect, contentRect: GUICellRect, textRect: GUICellRect, gutterRect: GUICellRect, clipRect: GUICellRect, viewport: GUIViewportSummary, gutterMetrics: GUIGutterMetrics, hitRegions: [GUIHitRegion]) {
        self.windowId = windowId
        self.totalRect = totalRect
        self.contentRect = contentRect
        self.textRect = textRect
        self.gutterRect = gutterRect
        self.clipRect = clipRect
        self.viewport = viewport
        self.gutterMetrics = gutterMetrics
        self.hitRegions = hitRegions
    }
}

// MARK: - Retained row key

/// Key for the retained-row lookup used by delta application.
/// Combines row identity with a content hash so the renderer can reuse
/// previously decoded rows when only overlays change.
public struct GUIRetainedRowKey: Hashable, Sendable {
    public let rowId: UInt64
    public let contentHash: UInt32

    public init(rowId: UInt64, contentHash: UInt32) {
        self.rowId = rowId
        self.contentHash = contentHash
    }
}

// MARK: - Window content

/// Complete semantic content for one editor window.
///
/// Decoded from the gui_window_content (0x80) opcode. During Phase 2,
/// this is stored but not yet used for rendering (draw_text still active).
/// Phase 3 will switch rendering to use this data directly.
public final class GUIWindowContent: Sendable {
    /// Stable value identity for this immutable content instance without retaining it elsewhere.
    public let renderIdentity: UUID
    public let windowId: UInt16
    public let fullRefresh: Bool
    public let contentEpoch: UInt32
    /// Whether the BEAM wants the cursor visible in this window.
    /// False when the minibuffer or other overlay has focus.
    public let cursorVisible: Bool
    public let cursorRow: UInt16
    public let cursorCol: UInt16
    public let cursorShape: CursorShape
    /// Horizontal scroll offset in display columns. When > 0, line textures
    /// and overlay quads must be shifted left by `scrollLeft * cellWidth` pixels
    /// so content past the viewport edge becomes visible.
    public let scrollLeft: UInt16
    /// Chunked owner for both resident and explicitly windowed row content.
    public let rowStore: ResidentRowStore
    /// Work performed while producing this immutable content value. Lifetime
    /// totals remain available from `rowStore.counters`.
    public let rowStoreOperationCounters: ResidentRowStoreCounters

    #if DEBUG
    /// Compatibility view for protocol tests and non-rendering diagnostics.
    /// Renderer hot paths must request a bounded slice from `rowStore`; Release builds do not expose full resident-document materialization.
    public var rows: [GUIVisualRow] { rowStore.rows(in: 0..<rowStore.count).rows }
    #endif
    public let selection: GUISelectionOverlay?
    public let searchMatches: [GUISearchMatch]
    public let diagnosticUnderlines: [GUIDiagnosticUnderline]
    public let documentHighlights: [GUIDocumentHighlight]
    public let lineAnnotations: [GUILineAnnotation]
    public let paneGeometry: GUIPaneGeometry?
    public let cursorline: GUICursorline?
    public let scrollPresentation: GUIScrollPresentation?
    /// Rank of the committed anchor in a resident store of either mode. Nil for a windowed store or an invalid anchor.
    ///
    /// Local scrolling in a resident store works in ranks, so this is the origin of every local top.
    public let residentAnchorRank: Int?

    /// The committed anchor's rank in a wrapped resident store. Paths that only wrapped residence takes gate on it.
    public var wrappedResidentAnchor: Int? {
        rowStore.mode == .residentWrapped ? residentAnchorRank : nil
    }

    /// Row-store origin shared by rendering, pointer hits, and accessibility.
    public var presentationRowOrigin: Int {
        if rowStore.mode == .residentWrapped { return wrappedResidentAnchor ?? 0 }
        guard let presentation = scrollPresentation else { return 0 }
        let anchored = rowStore.lowerBound(bufferLine: presentation.anchorTop) + Int(presentation.anchorVisualRowOffset)
        return anchored < rowStore.count ? anchored : rowStore.lowerBound(bufferLine: presentation.visibleStartLine)
    }

    /// Last top rank a local scroll may reach in a resident store.
    ///
    /// An unwrapped store may scroll past its end until its last row is at the top. A wrapped store stops when its last row reaches the bottom.
    public var residentMaxTop: Int? {
        guard let viewport = paneGeometry?.viewport else { return nil }
        let rowCount = Int(viewport.totalVisualRows)
        switch rowStore.mode {
        case .windowed: return nil
        case .resident: return max(rowCount - 1, 0)
        case .residentWrapped: return max(rowCount - Int(viewport.rows), 0)
        }
    }

    /// Rank of a source anchor in this content's resident store, or nil for a windowed store or an anchor the store cannot place.
    ///
    /// Wheel reconciliation resolves both the previous and the new anchor here, so a fold that opens or closes above the viewport is not read as scroll movement.
    public func residentRank(anchorLine line: UInt32, visualRowOffset offset: Int) -> Int? {
        Self.residentRank(in: rowStore, line: line, offset: offset)
    }

    /// The row a presentation row shows, with its rank. `presentationRow` counts from the committed origin and includes any local scroll, so it may leave the committed viewport.
    ///
    /// The row's buffer line is its projected source line, so a fold header reports the fold's first line.
    public func row(atPresentationRow presentationRow: Int) -> (rank: Int, row: GUIVisualRow)? {
        let rank = presentationRowOrigin + presentationRow
        return rowStore.row(at: rank).map { (rank, $0) }
    }

    /// Where a scroll to a source line lands for a top rank in an unwrapped resident store: the first rank of the rank's group and that group's line.
    ///
    /// The BEAM scrolls an unwrapped buffer by line, so a top on a group's later row snaps to the group's first row, which a scroll to its line commits exactly.
    public func residentLineScrollTarget(nearRank rank: Int) -> (rank: Int, line: UInt32)? {
        guard rowStore.mode == .resident, let row = rowStore.row(at: rank) else { return nil }
        return (rowStore.lowerBound(bufferLine: row.bufLine), row.bufLine)
    }

    private static func residentAnchor(in store: ResidentRowStore, presentation: GUIScrollPresentation?) -> Int? {
        guard let presentation else { return nil }
        switch store.mode {
        case .windowed:
            return nil
        case .resident:
            guard !presentation.isWrapped else { return nil }
        case .residentWrapped:
            guard presentation.isWrapped else { return nil }
        }
        return residentRank(in: store, line: presentation.anchorTop, offset: Int(presentation.anchorVisualRowOffset))
    }

    private static func residentRank(in store: ResidentRowStore, line: UInt32, offset: Int) -> Int? {
        guard store.mode.isResident else { return nil }
        if store.isEmpty { return line == 0 && offset == 0 ? 0 : nil }
        return store.anchorRank(sourceLine: Int(line), visualRowOffset: offset)
    }
    /// User-facing buffer identity for the pane's accessibility text area.
    public let accessibilityLabel: String
    /// BEAM-owned identity for the lifetime of the content presented by this pane ID.
    public let accessibilityGeneration: UInt64
    /// BEAM-resolved cursor position as visual row and row-local UTF-16 offset.
    public let accessibilityCursor: GUIAccessibilityCursor?
    /// BEAM-resolved row-local UTF-16 ranges for the visible selection.
    public let accessibilitySelectionRanges: [GUIAccessibilityRange]
    /// Exact immutable ownership retained by this published window.
    public let resourceWeight: FrameResourceWeight

    public init(windowId: UInt16, fullRefresh: Bool, contentEpoch: UInt32 = 0, cursorVisible: Bool = true,
         cursorRow: UInt16, cursorCol: UInt16, cursorShape: CursorShape,
         scrollLeft: UInt16 = 0,
         rowStoreMode: ResidentRowStoreMode = .windowed,
         rows: [GUIVisualRow], selection: GUISelectionOverlay?,
         searchMatches: [GUISearchMatch],
         diagnosticUnderlines: [GUIDiagnosticUnderline],
         documentHighlights: [GUIDocumentHighlight],
         lineAnnotations: [GUILineAnnotation] = [],
         paneGeometry: GUIPaneGeometry? = nil,
         cursorline: GUICursorline? = nil,
         scrollPresentation: GUIScrollPresentation? = nil,
         accessibilityLabel: String = "",
         accessibilityGeneration: UInt64 = 0,
         accessibilityCursor: GUIAccessibilityCursor? = nil,
         accessibilitySelectionRanges: [GUIAccessibilityRange] = [],
         residentLimit: FrameResourceWeight = FrameResourcePolicy.default.resident.weightPerWindow) throws {
        let rowWeight = try ResidentRowStore.weight(of: rows)
        let completeWeight = try Self.resourceWeight(
            rowWeight: rowWeight, selection: selection, searchMatches: searchMatches,
            diagnosticUnderlines: diagnosticUnderlines,
            documentHighlights: documentHighlights, lineAnnotations: lineAnnotations,
            paneGeometry: paneGeometry, accessibilityLabel: accessibilityLabel,
            accessibilitySelectionRanges: accessibilitySelectionRanges
        )
        try Self.validate(completeWeight, limit: residentLimit)
        let store = try ResidentRowStore(
            decodedRows: rows, resourceWeight: rowWeight,
            mode: rowStoreMode, limit: residentLimit
        )
        self.renderIdentity = UUID()
        self.windowId = windowId
        self.fullRefresh = fullRefresh
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.scrollLeft = scrollLeft
        self.rowStore = store
        self.rowStoreOperationCounters = store.counters
        self.selection = selection
        self.searchMatches = searchMatches
        self.diagnosticUnderlines = diagnosticUnderlines
        self.documentHighlights = documentHighlights
        self.lineAnnotations = lineAnnotations
        self.paneGeometry = paneGeometry
        self.cursorline = cursorline
        self.scrollPresentation = scrollPresentation
        self.residentAnchorRank = Self.residentAnchor(in: store, presentation: scrollPresentation)
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityGeneration = accessibilityGeneration
        self.accessibilityCursor = accessibilityCursor
        self.accessibilitySelectionRanges = accessibilitySelectionRanges
        self.resourceWeight = completeWeight
    }

    private init(renderIdentity: UUID = UUID(), windowId: UInt16, fullRefresh: Bool, contentEpoch: UInt32,
         cursorVisible: Bool, cursorRow: UInt16, cursorCol: UInt16, cursorShape: CursorShape,
         scrollLeft: UInt16, rowStore: ResidentRowStore,
         rowStoreOperationCounters: ResidentRowStoreCounters,
         selection: GUISelectionOverlay?, searchMatches: [GUISearchMatch],
         diagnosticUnderlines: [GUIDiagnosticUnderline], documentHighlights: [GUIDocumentHighlight],
         lineAnnotations: [GUILineAnnotation], paneGeometry: GUIPaneGeometry?,
         cursorline: GUICursorline?, scrollPresentation: GUIScrollPresentation?,
         accessibilityLabel: String, accessibilityGeneration: UInt64,
         accessibilityCursor: GUIAccessibilityCursor?,
         accessibilitySelectionRanges: [GUIAccessibilityRange],
         resourceWeight: FrameResourceWeight) {
        self.renderIdentity = renderIdentity
        self.windowId = windowId
        self.fullRefresh = fullRefresh
        self.contentEpoch = contentEpoch
        self.cursorVisible = cursorVisible
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.cursorShape = cursorShape
        self.scrollLeft = scrollLeft
        self.rowStore = rowStore
        self.rowStoreOperationCounters = rowStoreOperationCounters
        self.selection = selection
        self.searchMatches = searchMatches
        self.diagnosticUnderlines = diagnosticUnderlines
        self.documentHighlights = documentHighlights
        self.lineAnnotations = lineAnnotations
        self.paneGeometry = paneGeometry
        self.cursorline = cursorline
        self.scrollPresentation = scrollPresentation
        self.residentAnchorRank = Self.residentAnchor(in: rowStore, presentation: scrollPresentation)
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityGeneration = accessibilityGeneration
        self.accessibilityCursor = accessibilityCursor
        self.accessibilitySelectionRanges = accessibilitySelectionRanges
        self.resourceWeight = resourceWeight
    }

    /// Returns the same immutable content while replacing per-frame operation counters.
    public func reportingOperationCounters(_ counters: ResidentRowStoreCounters) -> GUIWindowContent {
        guard counters != rowStoreOperationCounters else { return self }
        return GUIWindowContent(
            renderIdentity: renderIdentity,
            windowId: windowId, fullRefresh: fullRefresh, contentEpoch: contentEpoch,
            cursorVisible: cursorVisible, cursorRow: cursorRow, cursorCol: cursorCol,
            cursorShape: cursorShape, scrollLeft: scrollLeft, rowStore: rowStore,
            rowStoreOperationCounters: counters, selection: selection,
            searchMatches: searchMatches, diagnosticUnderlines: diagnosticUnderlines,
            documentHighlights: documentHighlights, lineAnnotations: lineAnnotations,
            paneGeometry: paneGeometry, cursorline: cursorline,
            scrollPresentation: scrollPresentation, accessibilityLabel: accessibilityLabel,
            accessibilityGeneration: accessibilityGeneration,
            accessibilityCursor: accessibilityCursor,
            accessibilitySelectionRanges: accessibilitySelectionRanges,
            resourceWeight: resourceWeight
        )
    }

    public func applyingOverlayDelta(_ delta: GUIWindowOverlayDelta) -> GUIWindowContent? {
        guard delta.windowId == windowId, delta.contentEpoch == contentEpoch else {
            return nil
        }

        let highlights = rowStore.mode.isResident ? delta.documentHighlights : documentHighlights
        let difference = highlights.count - documentHighlights.count
        let nextWeight: FrameResourceWeight
        if difference == 0 {
            nextWeight = resourceWeight
        } else {
            let change = FrameResourceWeight(arrayEntries: abs(difference), overlays: abs(difference))
            guard let weight = try? (difference > 0 ? resourceWeight.adding(change) : resourceWeight.subtracting(change)) else {
                return nil
            }
            nextWeight = weight
        }

        return GUIWindowContent(
            windowId: windowId,
            fullRefresh: false,
            contentEpoch: contentEpoch,
            cursorVisible: delta.cursorVisible,
            cursorRow: delta.cursorRow,
            cursorCol: delta.cursorCol,
            cursorShape: delta.cursorShape,
            scrollLeft: scrollLeft,
            rowStore: rowStore,
            rowStoreOperationCounters: .init(),
            selection: selection,
            searchMatches: searchMatches,
            diagnosticUnderlines: diagnosticUnderlines,
            documentHighlights: highlights,
            lineAnnotations: lineAnnotations,
            paneGeometry: paneGeometry,
            cursorline: delta.cursorline,
            scrollPresentation: scrollPresentation,
            accessibilityLabel: accessibilityLabel,
            accessibilityGeneration: accessibilityGeneration,
            accessibilityCursor: delta.accessibilityCursorUTF16.map {
                GUIAccessibilityCursor(row: delta.cursorRow, utf16: $0)
            },
            accessibilitySelectionRanges: accessibilitySelectionRanges,
            resourceWeight: nextWeight
        )
    }

    public func applyingRowsDelta(_ delta: GUIWindowRowsDelta) -> GUIWindowContent? {
        try? applyingRowsDeltaChecked(delta).get()
    }

    /// Exact ownership retained by this immutable window value in O(1).
    public func exactResourceWeight() -> FrameResourceWeight { resourceWeight }

    /// Applies A1/A2 entries directly to a COW store copy. References resolve
    /// through durable IDs; no second full resident-row array is materialized.
    public func applyingRowsDeltaChecked(
        _ delta: GUIWindowRowsDelta,
        residentLimit: FrameResourceWeight? = nil,
        stagingLimit: FrameResourceWeight? = nil
    ) -> Result<GUIWindowContent, ResidentRowStoreError> {
        let effectiveResidentLimit = residentLimit ?? FrameResourcePolicy.default.resident.weightPerWindow
        let effectiveStagingLimit = stagingLimit ?? FrameResourcePolicy.default.staging.weight
        guard delta.windowId == windowId, delta.contentEpoch == contentEpoch else {
            return .failure(.invalidRange(index: 0, removeCount: 0, rowCount: rowStore.count))
        }
        if delta.rowSplices != nil {
            return applyingRowSplices(
                delta, residentLimit: effectiveResidentLimit, stagingLimit: effectiveStagingLimit
            )
        }
        guard rowStore.mode != .residentWrapped else {
            return .failure(.invalidRange(index: 0, removeCount: 0, rowCount: rowStore.count))
        }

        let stagingUsage = FrameResourceUsageBuilder(limit: effectiveStagingLimit)
        var sourceStore = rowStore
        var nextStore = rowStore
        do {
            // Validate the complete result against the immutable base using
            // identity/hash/order metadata only. Keeping metadata here avoids
            // constructing a second document-sized GUIVisualRow array.
            try stagingUsage.reserve(.arrayEntries, delta.rows.count)
            try stagingUsage.reserve(.arrayEntries, delta.rows.count)
            try stagingUsage.reserve(.rows, delta.rows.count)
            var metadata: [ResidentRowMetadata] = []
            metadata.reserveCapacity(delta.rows.count)
            var seenRowIDs = Set<UInt64>()
            seenRowIDs.reserveCapacity(delta.rows.count)
            var previousBufferLine: UInt32?

            for entry in delta.rows {
                sourceStore.recordRowsVisited(1)
                let item: ResidentRowMetadata
                switch entry {
                case .reference(let rowID, let contentHash):
                    item = try sourceStore.inspectReference(rowID: rowID, contentHash: contentHash)
                case .full(let row):
                    item = ResidentRowMetadata(
                        rowID: row.rowId,
                        contentHash: row.contentHash,
                        bufferLine: row.bufLine
                    )
                }

                guard seenRowIDs.insert(item.rowID).inserted else {
                    throw ResidentRowStoreError.duplicateRowID(item.rowID)
                }
                if rowStore.mode == .windowed,
                   let previousBufferLine, previousBufferLine > item.bufferLine {
                    throw ResidentRowStoreError.unsortedBufferLine(
                        previous: previousBufferLine,
                        next: item.bufferLine
                    )
                }
                previousBufferLine = item.bufferLine
                metadata.append(item)
            }

            // Identity plus content hash is the retained-reference wire contract.
            // Full entries remain authoritative for positional metadata such as
            // bufLine, so they are unchanged only when their payload also matches.
            var prefix = 0
            while prefix < min(rowStore.count, metadata.count) {
                sourceStore.recordRowsVisited(1)
                guard let base = rowStore.row(at: prefix),
                      base.rowId == metadata[prefix].rowID,
                      base.contentHash == metadata[prefix].contentHash else { break }
                if case .full(let row) = delta.rows[prefix], row != base { break }
                prefix += 1
            }

            var suffix = 0
            while suffix < rowStore.count - prefix, suffix < metadata.count - prefix {
                let baseIndex = rowStore.count - suffix - 1
                let finalIndex = metadata.count - suffix - 1
                sourceStore.recordRowsVisited(1)
                guard let base = rowStore.row(at: baseIndex),
                      base.rowId == metadata[finalIndex].rowID,
                      base.contentHash == metadata[finalIndex].contentHash else { break }
                if case .full(let row) = delta.rows[finalIndex], row != base { break }
                suffix += 1
            }

            let removedCount = rowStore.count - prefix - suffix
            let insertedEnd = metadata.count - suffix
            if removedCount > 0 || prefix < insertedEnd {
                try stagingUsage.reserve(.arrayEntries, insertedEnd - prefix)
                var insertedRows: [GUIVisualRow] = []
                insertedRows.reserveCapacity(insertedEnd - prefix)
                for entry in delta.rows[prefix..<insertedEnd] {
                    switch entry {
                    case .reference(let rowID, let contentHash):
                        insertedRows.append(try sourceStore.resolve(rowID: rowID, contentHash: contentHash))
                    case .full(let row):
                        insertedRows.append(row)
                    }
                }
                try nextStore.splice(
                    at: prefix, removeCount: removedCount, inserting: insertedRows,
                    limit: effectiveResidentLimit
                )
            }

            nextStore.recordStagingCounters(sourceStore.counters - rowStore.counters)
        } catch let error as ResidentRowStoreError {
            return .failure(error)
        } catch is FrameResourceError {
            return .failure(.resourcePolicy)
        } catch {
            return .failure(.invalidRange(index: 0, removeCount: 0, rowCount: rowStore.count))
        }

        let nextScrollPresentation = delta.scrollPresentation?.belongsTo(
            windowId: windowId, contentEpoch: contentEpoch
        ) == true ? delta.scrollPresentation : nil

        do {
            return .success(try content(
                afterApplying: delta, store: nextStore,
                scrollPresentation: nextScrollPresentation, residentLimit: effectiveResidentLimit
            ))
        } catch {
            return .failure(.resourcePolicy)
        }
    }

    private func applyingRowSplices(
        _ delta: GUIWindowRowsDelta,
        residentLimit: FrameResourceWeight,
        stagingLimit: FrameResourceWeight
    ) -> Result<GUIWindowContent, ResidentRowStoreError> {
        guard let baseRowCount = delta.baseRowCount,
              let resultRowCount = delta.resultRowCount,
              let wireSplices = delta.rowSplices else {
            return .failure(.invalidRange(index: 0, removeCount: 0, rowCount: rowStore.count))
        }

        let stagingUsage = FrameResourceUsageBuilder(limit: stagingLimit)
        var sourceStore = rowStore
        var resolvedSplices: [ResidentRowSplice] = []
        do {
            try stagingUsage.reserve(.arrayEntries, wireSplices.count)
            try stagingUsage.reserve(.spliceEntries, wireSplices.count)
            resolvedSplices.reserveCapacity(wireSplices.count)
            for splice in wireSplices {
                try stagingUsage.reserve(.arrayEntries, splice.insertEntries.count)
                try stagingUsage.reserve(.rows, splice.insertEntries.count)
                try stagingUsage.reserve(.locatorEntries, splice.insertEntries.count)
                var rows: [GUIVisualRow] = []
                rows.reserveCapacity(splice.insertEntries.count)
                for entry in splice.insertEntries {
                    sourceStore.recordRowsVisited(1)
                    switch entry {
                    case .reference(let rowID, let contentHash):
                        rows.append(try sourceStore.resolve(rowID: rowID, contentHash: contentHash))
                    case .full(let row):
                        rows.append(row)
                    }
                }
                resolvedSplices.append(ResidentRowSplice(
                    startIndex: Int(splice.startIndex),
                    deleteCount: Int(splice.deleteCount),
                    insertedRows: rows
                ))
            }

            var nextStore = rowStore
            try nextStore.applyBatch(
                resolvedSplices,
                baseRowCount: Int(baseRowCount),
                resultRowCount: Int(resultRowCount),
                limit: residentLimit
            )
            nextStore.recordStagingCounters(sourceStore.counters - rowStore.counters)
            let nextScroll = delta.scrollPresentation?.belongsTo(
                windowId: windowId, contentEpoch: contentEpoch
            ) == true ? delta.scrollPresentation : nil
            return .success(try content(
                afterApplying: delta, store: nextStore,
                scrollPresentation: nextScroll, residentLimit: residentLimit
            ))
        } catch let error as ResidentRowStoreError {
            return .failure(error)
        } catch is FrameResourceError {
            return .failure(.resourcePolicy)
        } catch {
            return .failure(.invalidRange(index: 0, removeCount: 0, rowCount: rowStore.count))
        }
    }

    private func content(
        afterApplying delta: GUIWindowRowsDelta, store: ResidentRowStore,
        scrollPresentation: GUIScrollPresentation?, residentLimit: FrameResourceWeight
    ) throws -> GUIWindowContent {
        let nextPaneGeometry = delta.paneGeometry ?? paneGeometry
        let resultingWeight = try Self.resourceWeight(
            rowWeight: store.resourceWeight, selection: delta.selection,
            searchMatches: delta.searchMatches,
            diagnosticUnderlines: delta.diagnosticUnderlines,
            documentHighlights: delta.documentHighlights,
            lineAnnotations: delta.lineAnnotations, paneGeometry: nextPaneGeometry,
            accessibilityLabel: delta.accessibilityLabel,
            accessibilitySelectionRanges: delta.accessibilitySelectionRanges
        )
        try Self.validate(resultingWeight, limit: residentLimit)
        return GUIWindowContent(
            windowId: windowId,
            fullRefresh: false,
            contentEpoch: contentEpoch,
            cursorVisible: delta.cursorVisible,
            cursorRow: delta.cursorRow,
            cursorCol: delta.cursorCol,
            cursorShape: delta.cursorShape,
            scrollLeft: delta.scrollLeft,
            rowStore: store,
            rowStoreOperationCounters: store.counters - rowStore.counters,
            selection: delta.selection,
            searchMatches: delta.searchMatches,
            diagnosticUnderlines: delta.diagnosticUnderlines,
            documentHighlights: delta.documentHighlights,
            lineAnnotations: delta.lineAnnotations,
            paneGeometry: nextPaneGeometry,
            cursorline: delta.cursorline,
            scrollPresentation: scrollPresentation,
            accessibilityLabel: delta.accessibilityLabel,
            accessibilityGeneration: delta.accessibilityGeneration,
            accessibilityCursor: delta.accessibilityCursor,
            accessibilitySelectionRanges: delta.accessibilitySelectionRanges,
            resourceWeight: resultingWeight
        )
    }

    private static func resourceWeight(
        rowWeight: FrameResourceWeight, selection: GUISelectionOverlay?,
        searchMatches: [GUISearchMatch],
        diagnosticUnderlines: [GUIDiagnosticUnderline],
        documentHighlights: [GUIDocumentHighlight],
        lineAnnotations: [GUILineAnnotation], paneGeometry: GUIPaneGeometry?,
        accessibilityLabel: String,
        accessibilitySelectionRanges: [GUIAccessibilityRange]
    ) throws -> FrameResourceWeight {
        let overlayCount = try [
            searchMatches.count, diagnosticUnderlines.count, documentHighlights.count,
            lineAnnotations.count, selection == nil ? 0 : 1,
            accessibilitySelectionRanges.count
        ].reduce(into: 0) { total, count in
            let (next, overflow) = total.addingReportingOverflow(count)
            guard !overflow else { throw FrameResourceError.arithmeticOverflow }
            total = next
        }
        let hitRegionCount = paneGeometry?.hitRegions.count ?? 0
        let (arrayEntries, arrayOverflow) = overlayCount.addingReportingOverflow(hitRegionCount)
        guard !arrayOverflow else { throw FrameResourceError.arithmeticOverflow }
        let annotationBytes = try lineAnnotations.reduce(into: accessibilityLabel.utf8.count) { total, annotation in
            let (next, overflow) = total.addingReportingOverflow(annotation.text.utf8.count)
            guard !overflow else { throw FrameResourceError.arithmeticOverflow }
            total = next
        }
        return try rowWeight.adding(FrameResourceWeight(
            ownedUTF8Bytes: annotationBytes,
            arrayEntries: arrayEntries,
            overlays: overlayCount
        ))
    }

    private static func validate(
        _ weight: FrameResourceWeight, limit: FrameResourceWeight
    ) throws {
        guard let dimension = weight.firstExceeded(limit: limit) else { return }
        throw FrameResourceError.limitExceeded(
            dimension: dimension, used: 0, requested: weight.value(dimension),
            limit: limit.value(dimension)
        )
    }
}
