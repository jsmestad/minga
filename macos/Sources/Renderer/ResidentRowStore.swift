import Foundation

public struct GUIResidentCursor: Sendable, Equatable {
    public let eligible: Bool
    public let row: UInt32
    public let col: UInt16

    public init(eligible: Bool, row: UInt32, col: UInt16) {
        self.eligible = eligible
        self.row = row
        self.col = col
    }
}

public struct GUIResidentCursorline: Sendable, Equatable {
    public let row: UInt32
    public let bg: UInt32

    public init(row: UInt32, bg: UInt32) {
        self.row = row
        self.bg = bg
    }
}

public struct GUIResidentSelection: Sendable, Equatable {
    public let type: GUISelectionType
    public let startRow: UInt32
    public let startCol: UInt16
    public let endRow: UInt32
    public let endCol: UInt16

    public init(type: GUISelectionType, startRow: UInt32, startCol: UInt16, endRow: UInt32, endCol: UInt16) {
        self.type = type
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
    }
}

public struct GUIResidentRowSplice: Sendable, Equatable {
    public let start: UInt32
    public let deleteCount: UInt32
    public let insertCount: UInt32

    public init(start: UInt32, deleteCount: UInt32, insertCount: UInt32) {
        self.start = start
        self.deleteCount = deleteCount
        self.insertCount = insertCount
    }
}

public struct GUIResidentGuideRun: Sendable, Equatable {
    public let start: UInt32
    public let end: UInt32
    public let level: UInt16

    public init(start: UInt32, end: UInt32, level: UInt16) {
        self.start = start
        self.end = end
        self.level = level
    }
}

public struct GUIResidentGuideReplacement: Sendable, Equatable {
    public let start: UInt32
    public let end: UInt32
    public let runs: [GUIResidentGuideRun]

    public init(start: UInt32, end: UInt32, runs: [GUIResidentGuideRun]) {
        self.start = start
        self.end = end
        self.runs = runs
    }
}

public struct GUIResidentDiagnostic: Sendable, Equatable {
    public let startRow: UInt32
    public let startCol: UInt16
    public let endRow: UInt32
    public let endCol: UInt16
    public let severity: GUIDiagnosticSeverity

    public init(startRow: UInt32, startCol: UInt16, endRow: UInt32, endCol: UInt16, severity: GUIDiagnosticSeverity) {
        self.startRow = startRow
        self.startCol = startCol
        self.endRow = endRow
        self.endCol = endCol
        self.severity = severity
    }
}

public struct GUIResidentDiagnosticReplacement: Sendable, Equatable {
    public let start: UInt32
    public let end: UInt32
    public let diagnostics: [GUIResidentDiagnostic]

    public init(start: UInt32, end: UInt32, diagnostics: [GUIResidentDiagnostic]) {
        self.start = start
        self.end = end
        self.diagnostics = diagnostics
    }
}

public struct GUIResidentAnnotation: Sendable, Equatable {
    public let row: UInt32
    public let kind: GUILineAnnotationKind
    public let fg: UInt32
    public let bg: UInt32
    public let text: String

    public init(row: UInt32, kind: GUILineAnnotationKind, fg: UInt32, bg: UInt32, text: String) {
        self.row = row
        self.kind = kind
        self.fg = fg
        self.bg = bg
        self.text = text
    }
}

public struct GUIResidentAnnotationReplacement: Sendable, Equatable {
    public let start: UInt32
    public let end: UInt32
    public let annotations: [GUIResidentAnnotation]

    public init(start: UInt32, end: UInt32, annotations: [GUIResidentAnnotation]) {
        self.start = start
        self.end = end
        self.annotations = annotations
    }
}

public enum GUIResidentAnnotationUpdate: Sendable, Equatable {
    case retain
    case replace([GUIResidentAnnotation])
    case replaceRanges([GUIResidentAnnotationReplacement])
}

public enum GUIResidentDiagnosticUpdate: Sendable, Equatable {
    case retain
    case replace([GUIResidentDiagnostic])
    case replaceRanges([GUIResidentDiagnosticReplacement])
}

public struct GUIResidentSemanticsHeader: Sendable, Equatable {
    public let version: UInt8
    public let mode: UInt8
    public let windowId: UInt16
    public let contentEpoch: UInt32
    public let baseRevision: UInt32
    public let revision: UInt32
    public let targetRowRevision: UInt32
    public let rowCount: UInt32
    public let firstRowId: UInt64
    public let lastRowId: UInt64

    public init(
        version: UInt8, mode: UInt8, windowId: UInt16, contentEpoch: UInt32, baseRevision: UInt32, revision: UInt32,
        targetRowRevision: UInt32, rowCount: UInt32, firstRowId: UInt64, lastRowId: UInt64
    ) {
        self.version = version
        self.mode = mode
        self.windowId = windowId
        self.contentEpoch = contentEpoch
        self.baseRevision = baseRevision
        self.revision = revision
        self.targetRowRevision = targetRowRevision
        self.rowCount = rowCount
        self.firstRowId = firstRowId
        self.lastRowId = lastRowId
    }
}

public struct GUIResidentGuideUpdate: Sendable, Equatable {
    public let tabWidth: UInt8
    public let activeGuideCol: UInt16
    public let guideCols: [UInt16]
    public let rowSplices: [GUIResidentRowSplice]
    public let replacements: [GUIResidentGuideReplacement]

    public init(
        tabWidth: UInt8, activeGuideCol: UInt16, guideCols: [UInt16], rowSplices: [GUIResidentRowSplice],
        replacements: [GUIResidentGuideReplacement]
    ) {
        self.tabWidth = tabWidth
        self.activeGuideCol = activeGuideCol
        self.guideCols = guideCols
        self.rowSplices = rowSplices
        self.replacements = replacements
    }
}

public struct GUIResidentSemanticsUpdate: Sendable, Equatable {
    public let header: GUIResidentSemanticsHeader
    public let cursor: GUIResidentCursor
    public let cursorline: GUIResidentCursorline?
    public let selection: GUIResidentSelection?
    public let guides: GUIResidentGuideUpdate
    public let diagnostics: GUIResidentDiagnosticUpdate
    public let annotations: GUIResidentAnnotationUpdate

    public var version: UInt8 { header.version }
    public var mode: UInt8 { header.mode }
    public var windowId: UInt16 { header.windowId }
    public var contentEpoch: UInt32 { header.contentEpoch }
    public var baseRevision: UInt32 { header.baseRevision }
    public var revision: UInt32 { header.revision }
    public var targetRowRevision: UInt32 { header.targetRowRevision }
    public var rowCount: UInt32 { header.rowCount }
    public var firstRowId: UInt64 { header.firstRowId }
    public var lastRowId: UInt64 { header.lastRowId }
    public var tabWidth: UInt8 { guides.tabWidth }
    public var activeGuideCol: UInt16 { guides.activeGuideCol }
    public var guideCols: [UInt16] { guides.guideCols }
    public var rowSplices: [GUIResidentRowSplice] { guides.rowSplices }
    public var guideReplacements: [GUIResidentGuideReplacement] { guides.replacements }

    public init(
        header: GUIResidentSemanticsHeader, cursor: GUIResidentCursor, cursorline: GUIResidentCursorline?,
        selection: GUIResidentSelection?, guides: GUIResidentGuideUpdate, diagnostics: GUIResidentDiagnosticUpdate,
        annotations: GUIResidentAnnotationUpdate
    ) {
        self.header = header
        self.cursor = cursor
        self.cursorline = cursorline
        self.selection = selection
        self.guides = guides
        self.diagnostics = diagnostics
        self.annotations = annotations
    }

    public init(
        version: UInt8, mode: UInt8, windowId: UInt16, contentEpoch: UInt32, baseRevision: UInt32, revision: UInt32,
        targetRowRevision: UInt32, rowCount: UInt32, firstRowId: UInt64, lastRowId: UInt64, cursor: GUIResidentCursor,
        cursorline: GUIResidentCursorline?, selection: GUIResidentSelection?, tabWidth: UInt8, activeGuideCol: UInt16,
        guideCols: [UInt16], rowSplices: [GUIResidentRowSplice], guideReplacements: [GUIResidentGuideReplacement],
        diagnostics: GUIResidentDiagnosticUpdate, annotations: GUIResidentAnnotationUpdate
    ) {
        self.init(
            header: GUIResidentSemanticsHeader(
                version: version, mode: mode, windowId: windowId, contentEpoch: contentEpoch,
                baseRevision: baseRevision, revision: revision, targetRowRevision: targetRowRevision,
                rowCount: rowCount, firstRowId: firstRowId, lastRowId: lastRowId),
            cursor: cursor,
            cursorline: cursorline,
            selection: selection,
            guides: GUIResidentGuideUpdate(
                tabWidth: tabWidth, activeGuideCol: activeGuideCol, guideCols: guideCols, rowSplices: rowSplices,
                replacements: guideReplacements),
            diagnostics: diagnostics,
            annotations: annotations
        )
    }
}

public enum ResidentSemanticStoreError: Error, Sendable, Equatable {
    case invalid
}

private final class ResidentGuideNode: Sendable {
    let start: Int
    let end: Int
    let level: UInt16
    let priority: UInt64
    let left: ResidentGuideNode?
    let right: ResidentGuideNode?
    let lazy: Int
    let covered: Int
    let first: Int
    let last: Int
    init(
        start: Int, end: Int, level: UInt16, left: ResidentGuideNode? = nil, right: ResidentGuideNode? = nil,
        lazy: Int = 0, priority: UInt64? = nil, covered: Int? = nil, first: Int? = nil, last: Int? = nil
    ) {
        self.start = start
        self.end = end
        self.level = level
        self.left = left
        self.right = right
        self.lazy = lazy
        self.priority = priority ?? ResidentSemanticStore.priority(UInt64(start) << 16 | UInt64(level))
        self.covered = covered ?? ((left?.covered ?? 0) + end - start + (right?.covered ?? 0))
        self.first = first ?? (left?.first ?? start)
        self.last = last ?? (right?.last ?? end)
    }
}

private final class ResidentAnnotationNode: Sendable {
    let row: Int
    let values: [GUIResidentAnnotation]
    let priority: UInt64
    let left: ResidentAnnotationNode?
    let right: ResidentAnnotationNode?
    let lazy: Int
    init(
        row: Int, values: [GUIResidentAnnotation], left: ResidentAnnotationNode? = nil,
        right: ResidentAnnotationNode? = nil, lazy: Int = 0, priority: UInt64? = nil
    ) {
        self.row = row
        self.values = values
        self.left = left
        self.right = right
        self.lazy = lazy
        self.priority = priority ?? ResidentSemanticStore.priority(UInt64(row))
    }
}

private final class ResidentDiagnosticNode: Sendable {
    let start: Int
    let values: [GUIResidentDiagnostic]
    let priority: UInt64
    let left: ResidentDiagnosticNode?
    let right: ResidentDiagnosticNode?
    let lazy: Int
    let maxEnd: Int
    init(
        start: Int, values: [GUIResidentDiagnostic], left: ResidentDiagnosticNode? = nil,
        right: ResidentDiagnosticNode? = nil, lazy: Int = 0, priority: UInt64? = nil, maxEnd: Int? = nil
    ) {
        self.start = start
        self.values = values
        self.left = left
        self.right = right
        self.lazy = lazy
        self.priority = priority ?? ResidentSemanticStore.priority(UInt64(start))
        self.maxEnd =
            maxEnd
            ?? max(values.map { Int($0.endRow) }.max() ?? start, max(left?.maxEnd ?? start, right?.maxEnd ?? start))
    }
}

public struct ResidentSemanticSlice: Sendable {
    public let absoluteRange: Range<Int>
    public let cursor: GUIResidentCursor?
    public let cursorline: GUIResidentCursorline?
    public let selection: GUIResidentSelection?
}

public struct ResidentSemanticStore: Sendable {
    public static let maximumRows = 65_536
    public private(set) var contentEpoch: UInt32 = 0
    public private(set) var revision: UInt32 = 0
    public private(set) var rowRevision: UInt32 = 0
    public private(set) var rowCount: UInt32 = 0
    public private(set) var firstRowId: UInt64 = 0
    public private(set) var lastRowId: UInt64 = 0
    public private(set) var cursor = GUIResidentCursor(eligible: false, row: 0, col: 0)
    public private(set) var cursorline: GUIResidentCursorline?
    public private(set) var selection: GUIResidentSelection?
    public private(set) var tabWidth: UInt8 = 1
    public private(set) var activeGuideCol: UInt16 = 0
    public private(set) var guideCols: [UInt16] = []
    private var guides: ResidentGuideNode?
    private var diagnostics: ResidentDiagnosticNode?
    private var annotations: ResidentAnnotationNode?

    public init() {}

    public func applying(_ update: GUIResidentSemanticsUpdate, content: GUIWindowContent) throws
        -> ResidentSemanticStore
    {
        guard update.version == 1, update.mode == 0 || update.mode == 1,
            content.rowStore.mode.isResident, update.contentEpoch == content.contentEpoch,
            update.rowCount <= Self.maximumRows, Int(update.rowCount) == content.rowStore.count,
            update.revision > 0
        else { throw ResidentSemanticStoreError.invalid }
        try Self.validateBoundary(update, store: content.rowStore)
        var next: ResidentSemanticStore
        if update.mode == 0 {
            guard update.baseRevision == 0, update.targetRowRevision > 0, update.rowSplices.isEmpty else {
                throw ResidentSemanticStoreError.invalid
            }
            next = ResidentSemanticStore()
        } else {
            guard revision > 0, contentEpoch == update.contentEpoch, revision == update.baseRevision,
                update.revision > update.baseRevision
            else { throw ResidentSemanticStoreError.invalid }
            let expected = rowRevision.addingReportingOverflow(update.rowSplices.isEmpty ? 0 : 1)
            guard !expected.overflow, update.targetRowRevision == expected.partialValue else {
                throw ResidentSemanticStoreError.invalid
            }
            next = self
        }
        try Self.validateScalars(update)
        let baseCount = update.mode == 0 ? Int(update.rowCount) : Int(next.rowCount)
        var count = baseCount
        var offset = 0
        var previousStart: Int?
        var previousEnd = 0
        for splice in update.rowSplices {
            let start = Int(splice.start)
            let deleted = Int(splice.deleteCount)
            let inserted = Int(splice.insertCount)
            guard start <= baseCount, deleted <= baseCount - start, previousStart.map({ start > $0 }) ?? true,
                start >= previousEnd, deleted > 0 || inserted > 0
            else { throw ResidentSemanticStoreError.invalid }
            previousStart = start
            previousEnd = start + deleted
            let actual = start + offset
            guard actual >= 0, actual <= count, deleted <= count - actual else {
                throw ResidentSemanticStoreError.invalid
            }
            next.guides = Self.deleteGuideRange(
                next.guides, actual..<(actual + deleted), shiftingSuffixBy: inserted - deleted)
            next.diagnostics = Self.spliceDiagnostics(
                next.diagnostics, at: actual, deleting: deleted, inserting: inserted)
            next.annotations = Self.deleteAnnotationRange(
                next.annotations, actual..<(actual + deleted), shiftingSuffixBy: inserted - deleted)
            count = count - deleted + inserted
            offset += inserted - deleted
            guard count <= Self.maximumRows else { throw ResidentSemanticStoreError.invalid }
        }
        guard count == Int(update.rowCount) else { throw ResidentSemanticStoreError.invalid }
        next.guides = try Self.replacingGuides(
            next.guides, with: update.guideReplacements, rowCount: Int(update.rowCount), keyframe: update.mode == 0)
        switch update.diagnostics {
        case .retain:
            if update.mode == 0 { throw ResidentSemanticStoreError.invalid }
        case .replace(let replacement):
            try Self.validateDiagnostics(replacement, rowCount: update.rowCount)
            next.diagnostics = Self.buildDiagnostics(replacement)
        case .replaceRanges(let replacements):
            next.diagnostics = try Self.replaceDiagnosticRanges(
                next.diagnostics, replacements: replacements, rowCount: update.rowCount)
        }
        switch update.annotations {
        case .retain:
            if update.mode == 0 { throw ResidentSemanticStoreError.invalid }
        case .replace(let values):
            try Self.validateAnnotations(values, range: 0..<Int(update.rowCount))
            next.annotations = Self.buildAnnotations(values)
        case .replaceRanges(let replacements):
            var priorEnd = 0
            for replacement in replacements {
                let range = Int(replacement.start)..<Int(replacement.end)
                guard range.lowerBound >= priorEnd, range.lowerBound <= range.upperBound,
                    range.upperBound <= Int(update.rowCount)
                else { throw ResidentSemanticStoreError.invalid }
                try Self.validateAnnotations(replacement.annotations, range: range)
                priorEnd = range.upperBound
                let (left, tail) = Self.splitAnnotations(next.annotations, at: range.lowerBound)
                let (_, right) = Self.splitAnnotations(tail, at: range.upperBound)
                next.annotations = Self.mergeAnnotations(
                    Self.mergeAnnotations(left, Self.buildAnnotations(replacement.annotations)), right)
            }
        }
        next.contentEpoch = update.contentEpoch
        next.revision = update.revision
        next.rowRevision = update.targetRowRevision
        next.rowCount = update.rowCount
        next.firstRowId = update.firstRowId
        next.lastRowId = update.lastRowId
        next.cursor = update.cursor
        next.cursorline = update.cursorline
        next.selection = update.selection
        next.tabWidth = update.tabWidth
        next.activeGuideCol = update.activeGuideCol
        next.guideCols = update.guideCols
        return next
    }

    public func slice(_ range: Range<Int>) -> ResidentSemanticSlice {
        let cursorValue = cursor.eligible && range.contains(Int(cursor.row)) ? cursor : nil
        let cursorlineValue = cursorline.flatMap { range.contains(Int($0.row)) ? $0 : nil }
        return ResidentSemanticSlice(
            absoluteRange: range, cursor: cursorValue, cursorline: cursorlineValue, selection: selection)
    }
    public func guideLevel(at row: Int) -> UInt16? { Self.guideLevel(guides, at: row, ancestorShift: 0) }
    public func annotations(at row: Int) -> [GUIResidentAnnotation] {
        Self.annotationValues(annotations, at: row, ancestorShift: 0)
    }
    public func diagnostics(at row: Int) -> [GUIResidentDiagnostic] {
        var result: [GUIResidentDiagnostic] = []
        Self.collectDiagnostics(diagnostics, row: UInt32(row), into: &result)
        return result
    }

    fileprivate static func priority(_ value: UInt64) -> UInt64 {
        var x = value &+ 0x9e37_79b9_7f4a_7c15
        x = (x ^ (x >> 30)) &* 0xbf58_476d_1ce4_e5b9
        x = (x ^ (x >> 27)) &* 0x94d0_49bb_1331_11eb
        return x ^ (x >> 31)
    }
    private static func validateBoundary(_ update: GUIResidentSemanticsUpdate, store: ResidentRowStore) throws {
        if update.rowCount == 0 {
            guard update.firstRowId == 0, update.lastRowId == 0 else { throw ResidentSemanticStoreError.invalid }
            return
        }
        guard let first = store.row(at: 0), let last = store.row(at: store.count - 1), first.rowId != 0,
            first.rowId == update.firstRowId, last.rowId != 0, last.rowId == update.lastRowId
        else { throw ResidentSemanticStoreError.invalid }
    }
    private static func validateScalars(_ update: GUIResidentSemanticsUpdate) throws {
        guard update.tabWidth > 0, zip(update.guideCols, update.guideCols.dropFirst()).allSatisfy({ $0.0 < $0.1 })
        else { throw ResidentSemanticStoreError.invalid }
        if update.rowCount == 0 {
            guard !update.cursor.eligible, update.cursorline == nil, update.selection == nil else {
                throw ResidentSemanticStoreError.invalid
            }
            return
        }
        guard update.cursor.row < update.rowCount else { throw ResidentSemanticStoreError.invalid }
        if let line = update.cursorline {
            guard line.row < update.rowCount else { throw ResidentSemanticStoreError.invalid }
        }
        if let selection = update.selection {
            guard selection.startRow < update.rowCount, selection.endRow < update.rowCount,
                selection.startRow <= selection.endRow
            else { throw ResidentSemanticStoreError.invalid }
        }
    }
    private static func validateDiagnostics(_ values: [GUIResidentDiagnostic], rowCount: UInt32) throws {
        for value in values {
            guard value.startRow < rowCount, value.endRow < rowCount, value.startRow <= value.endRow,
                value.startRow != value.endRow || value.startCol <= value.endCol
            else { throw ResidentSemanticStoreError.invalid }
        }
    }
    private static func validateAnnotations(_ values: [GUIResidentAnnotation], range: Range<Int>) throws {
        for value in values { guard range.contains(Int(value.row)) else { throw ResidentSemanticStoreError.invalid } }
    }

    private static func shiftedGuide(_ node: ResidentGuideNode?, by delta: Int) -> ResidentGuideNode? {
        guard let node else { return nil }
        guard delta != 0 else { return node }
        return ResidentGuideNode(
            start: node.start + delta, end: node.end + delta, level: node.level, left: node.left, right: node.right,
            lazy: node.lazy + delta, priority: node.priority, covered: node.covered, first: node.first + delta,
            last: node.last + delta)
    }
    private static func pushedGuide(_ node: ResidentGuideNode) -> ResidentGuideNode {
        guard node.lazy != 0 else { return node }
        return ResidentGuideNode(
            start: node.start, end: node.end, level: node.level, left: shiftedGuide(node.left, by: node.lazy),
            right: shiftedGuide(node.right, by: node.lazy), priority: node.priority)
    }
    private static func mergeGuides(_ left: ResidentGuideNode?, _ right: ResidentGuideNode?) -> ResidentGuideNode? {
        guard let left else { return right }
        guard let right else { return left }
        let l = pushedGuide(left)
        let r = pushedGuide(right)
        if l.priority >= r.priority {
            return ResidentGuideNode(
                start: l.start, end: l.end, level: l.level, left: l.left, right: mergeGuides(l.right, r),
                priority: l.priority)
        }
        return ResidentGuideNode(
            start: r.start, end: r.end, level: r.level, left: mergeGuides(l, r.left), right: r.right,
            priority: r.priority)
    }
    private static func splitGuides(_ node: ResidentGuideNode?, at rank: Int) -> (
        ResidentGuideNode?, ResidentGuideNode?
    ) {
        guard let original = node else { return (nil, nil) }
        let node = pushedGuide(original)
        if rank <= node.start {
            let (left, remainder) = splitGuides(node.left, at: rank)
            return (
                left,
                ResidentGuideNode(
                    start: node.start, end: node.end, level: node.level, left: remainder, right: node.right,
                    priority: node.priority)
            )
        }
        if rank >= node.end {
            let (prefix, right) = splitGuides(node.right, at: rank)
            return (
                ResidentGuideNode(
                    start: node.start, end: node.end, level: node.level, left: node.left, right: prefix,
                    priority: node.priority), right
            )
        }
        let left = mergeGuides(node.left, ResidentGuideNode(start: node.start, end: rank, level: node.level))
        let right = mergeGuides(ResidentGuideNode(start: rank, end: node.end, level: node.level), node.right)
        return (left, right)
    }
    private static func deleteGuideRange(_ root: ResidentGuideNode?, _ range: Range<Int>, shiftingSuffixBy delta: Int)
        -> ResidentGuideNode?
    {
        let (left, tail) = splitGuides(root, at: range.lowerBound)
        let (_, right) = splitGuides(tail, at: range.upperBound)
        return mergeGuides(left, shiftedGuide(right, by: delta))
    }
    private static func buildGuides(_ runs: [GUIResidentGuideRun]) -> ResidentGuideNode? {
        runs.reduce(nil) { mergeGuides($0, ResidentGuideNode(start: Int($1.start), end: Int($1.end), level: $1.level)) }
    }
    private static func replacingGuides(
        _ original: ResidentGuideNode?, with replacements: [GUIResidentGuideReplacement], rowCount: Int, keyframe: Bool
    ) throws -> ResidentGuideNode? {
        if keyframe {
            guard replacements.count == 1, replacements[0].start == 0, replacements[0].end == UInt32(rowCount) else {
                throw ResidentSemanticStoreError.invalid
            }
        }
        var root = original
        var previousEnd = 0
        for replacement in replacements {
            let range = Int(replacement.start)..<Int(replacement.end)
            guard range.lowerBound >= previousEnd, range.lowerBound <= range.upperBound, range.upperBound <= rowCount
            else { throw ResidentSemanticStoreError.invalid }
            var cursor = range.lowerBound
            for run in replacement.runs {
                guard Int(run.start) == cursor, run.end > run.start, Int(run.end) <= range.upperBound else {
                    throw ResidentSemanticStoreError.invalid
                }
                cursor = Int(run.end)
            }
            guard cursor == range.upperBound else { throw ResidentSemanticStoreError.invalid }
            previousEnd = range.upperBound
            let (left, tail) = splitGuides(root, at: range.lowerBound)
            let (_, right) = splitGuides(tail, at: range.upperBound)
            root = mergeGuides(mergeGuides(left, buildGuides(replacement.runs)), right)
        }
        if rowCount == 0 {
            guard root == nil else { throw ResidentSemanticStoreError.invalid }
        } else {
            guard let root, root.first == 0, root.last == rowCount, root.covered == rowCount else {
                throw ResidentSemanticStoreError.invalid
            }
        }
        return root
    }
    private static func guideLevel(_ node: ResidentGuideNode?, at row: Int, ancestorShift: Int) -> UInt16? {
        guard let node else { return nil }
        let start = node.start + ancestorShift
        let end = node.end + ancestorShift
        if row < start { return guideLevel(node.left, at: row, ancestorShift: ancestorShift + node.lazy) }
        if row >= end { return guideLevel(node.right, at: row, ancestorShift: ancestorShift + node.lazy) }
        return node.level
    }

    private static func shiftedAnnotation(_ node: ResidentAnnotationNode?, by delta: Int) -> ResidentAnnotationNode? {
        guard let node else { return nil }
        guard delta != 0 else { return node }
        return ResidentAnnotationNode(
            row: node.row + delta, values: node.values, left: node.left, right: node.right, lazy: node.lazy + delta,
            priority: node.priority)
    }
    private static func pushedAnnotation(_ node: ResidentAnnotationNode) -> ResidentAnnotationNode {
        guard node.lazy != 0 else { return node }
        return ResidentAnnotationNode(
            row: node.row, values: node.values, left: shiftedAnnotation(node.left, by: node.lazy),
            right: shiftedAnnotation(node.right, by: node.lazy), priority: node.priority)
    }
    private static func mergeAnnotations(_ left: ResidentAnnotationNode?, _ right: ResidentAnnotationNode?)
        -> ResidentAnnotationNode?
    {
        guard let left else { return right }
        guard let right else { return left }
        let l = pushedAnnotation(left)
        let r = pushedAnnotation(right)
        if l.priority >= r.priority {
            return ResidentAnnotationNode(
                row: l.row, values: l.values, left: l.left, right: mergeAnnotations(l.right, r), priority: l.priority)
        }
        return ResidentAnnotationNode(
            row: r.row, values: r.values, left: mergeAnnotations(l, r.left), right: r.right, priority: r.priority)
    }
    private static func splitAnnotations(_ node: ResidentAnnotationNode?, at row: Int) -> (
        ResidentAnnotationNode?, ResidentAnnotationNode?
    ) {
        guard let original = node else { return (nil, nil) }
        let node = pushedAnnotation(original)
        if row <= node.row {
            let (left, remainder) = splitAnnotations(node.left, at: row)
            return (
                left,
                ResidentAnnotationNode(
                    row: node.row, values: node.values, left: remainder, right: node.right, priority: node.priority)
            )
        }
        let (prefix, right) = splitAnnotations(node.right, at: row)
        return (
            ResidentAnnotationNode(
                row: node.row, values: node.values, left: node.left, right: prefix, priority: node.priority), right
        )
    }
    private static func deleteAnnotationRange(
        _ root: ResidentAnnotationNode?, _ range: Range<Int>, shiftingSuffixBy delta: Int
    ) -> ResidentAnnotationNode? {
        let (left, tail) = splitAnnotations(root, at: range.lowerBound)
        let (_, right) = splitAnnotations(tail, at: range.upperBound)
        return mergeAnnotations(left, shiftedAnnotation(right, by: delta))
    }
    private static func buildAnnotations(_ values: [GUIResidentAnnotation]) -> ResidentAnnotationNode? {
        let groups = Dictionary(grouping: values, by: { Int($0.row) })
        return groups.keys.sorted().reduce(nil) {
            mergeAnnotations($0, ResidentAnnotationNode(row: $1, values: groups[$1] ?? []))
        }
    }
    private static func annotationValues(_ node: ResidentAnnotationNode?, at row: Int, ancestorShift: Int)
        -> [GUIResidentAnnotation]
    {
        guard let node else { return [] }
        let effective = node.row + ancestorShift
        if row < effective { return annotationValues(node.left, at: row, ancestorShift: ancestorShift + node.lazy) }
        if row > effective { return annotationValues(node.right, at: row, ancestorShift: ancestorShift + node.lazy) }
        return node.values.map {
            GUIResidentAnnotation(row: UInt32(row), kind: $0.kind, fg: $0.fg, bg: $0.bg, text: $0.text)
        }
    }

    private static func shiftedDiagnostic(_ node: ResidentDiagnosticNode?, by delta: Int) -> ResidentDiagnosticNode? {
        guard let node else { return nil }
        guard delta != 0 else { return node }
        let values = node.values.map {
            GUIResidentDiagnostic(
                startRow: UInt32(Int($0.startRow) + delta), startCol: $0.startCol,
                endRow: UInt32(Int($0.endRow) + delta), endCol: $0.endCol, severity: $0.severity)
        }
        return ResidentDiagnosticNode(
            start: node.start + delta, values: values, left: node.left, right: node.right, lazy: node.lazy + delta,
            priority: node.priority, maxEnd: node.maxEnd + delta)
    }
    private static func pushedDiagnostic(_ node: ResidentDiagnosticNode) -> ResidentDiagnosticNode {
        guard node.lazy != 0 else { return node }
        return ResidentDiagnosticNode(
            start: node.start, values: node.values, left: shiftedDiagnostic(node.left, by: node.lazy),
            right: shiftedDiagnostic(node.right, by: node.lazy), priority: node.priority)
    }
    private static func mergeDiagnostics(_ left: ResidentDiagnosticNode?, _ right: ResidentDiagnosticNode?)
        -> ResidentDiagnosticNode?
    {
        guard let left else { return right }
        guard let right else { return left }
        let l = pushedDiagnostic(left)
        let r = pushedDiagnostic(right)
        if l.priority >= r.priority {
            return ResidentDiagnosticNode(
                start: l.start, values: l.values, left: l.left, right: mergeDiagnostics(l.right, r),
                priority: l.priority)
        }
        return ResidentDiagnosticNode(
            start: r.start, values: r.values, left: mergeDiagnostics(l, r.left), right: r.right, priority: r.priority)
    }
    private static func splitDiagnostics(_ node: ResidentDiagnosticNode?, at row: Int) -> (
        ResidentDiagnosticNode?, ResidentDiagnosticNode?
    ) {
        guard let original = node else { return (nil, nil) }
        let node = pushedDiagnostic(original)
        if row <= node.start {
            let (left, remainder) = splitDiagnostics(node.left, at: row)
            return (
                left,
                ResidentDiagnosticNode(
                    start: node.start, values: node.values, left: remainder, right: node.right, priority: node.priority)
            )
        }
        let (prefix, right) = splitDiagnostics(node.right, at: row)
        return (
            ResidentDiagnosticNode(
                start: node.start, values: node.values, left: node.left, right: prefix, priority: node.priority), right
        )
    }
    private static func diagnosticValues(_ node: ResidentDiagnosticNode?, at start: Int) -> [GUIResidentDiagnostic] {
        guard let original = node else { return [] }
        let node = pushedDiagnostic(original)
        if start < node.start { return diagnosticValues(node.left, at: start) }
        if start > node.start { return diagnosticValues(node.right, at: start) }
        return node.values
    }
    private static func setDiagnostics(_ root: ResidentDiagnosticNode?, at start: Int, values: [GUIResidentDiagnostic])
        -> ResidentDiagnosticNode?
    {
        let (left, tail) = splitDiagnostics(root, at: start)
        let (_, right) = splitDiagnostics(tail, at: start + 1)
        let middle = values.isEmpty ? nil : ResidentDiagnosticNode(start: start, values: values)
        return mergeDiagnostics(mergeDiagnostics(left, middle), right)
    }
    private static func collectCrossingDiagnosticStarts(
        _ node: ResidentDiagnosticNode?, spliceStart: Int, into result: inout [Int]
    ) {
        guard let original = node, original.maxEnd >= spliceStart else { return }
        let node = pushedDiagnostic(original)
        collectCrossingDiagnosticStarts(node.left, spliceStart: spliceStart, into: &result)
        if node.start < spliceStart {
            if node.values.contains(where: { Int($0.endRow) >= spliceStart }) { result.append(node.start) }
            collectCrossingDiagnosticStarts(node.right, spliceStart: spliceStart, into: &result)
        }
    }
    private static func spliceDiagnostics(
        _ original: ResidentDiagnosticNode?, at start: Int, deleting deleted: Int, inserting inserted: Int
    ) -> ResidentDiagnosticNode? {
        var root = original
        let deleteEnd = start + deleted
        let delta = inserted - deleted
        var crossing: [Int] = []
        collectCrossingDiagnosticStarts(root, spliceStart: start, into: &crossing)
        for diagnosticStart in crossing {
            let transformed = diagnosticValues(root, at: diagnosticStart).map { diagnostic -> GUIResidentDiagnostic in
                let end: Int
                if deleted == 0 || Int(diagnostic.endRow) >= deleteEnd {
                    end = Int(diagnostic.endRow) + delta
                } else if inserted > 0 {
                    end = start + inserted - 1
                } else {
                    end = start - 1
                }
                return GUIResidentDiagnostic(
                    startRow: diagnostic.startRow, startCol: diagnostic.startCol, endRow: UInt32(end),
                    endCol: diagnostic.endCol, severity: diagnostic.severity)
            }
            root = setDiagnostics(root, at: diagnosticStart, values: transformed)
        }
        let (left, tail) = splitDiagnostics(root, at: start)
        let (_, right) = splitDiagnostics(tail, at: deleteEnd)
        return mergeDiagnostics(left, shiftedDiagnostic(right, by: delta))
    }
    private static func replaceDiagnosticRanges(
        _ original: ResidentDiagnosticNode?, replacements: [GUIResidentDiagnosticReplacement], rowCount: UInt32
    ) throws -> ResidentDiagnosticNode? {
        var root = original
        var previousEnd = 0
        for (index, replacement) in replacements.enumerated() {
            let range = Int(replacement.start)..<Int(replacement.end)
            guard range.lowerBound <= range.upperBound, range.upperBound <= Int(rowCount),
                index == 0 || range.lowerBound >= previousEnd
            else { throw ResidentSemanticStoreError.invalid }
            try validateDiagnostics(replacement.diagnostics, rowCount: rowCount)
            guard replacement.diagnostics.allSatisfy({ range.contains(Int($0.startRow)) }) else {
                throw ResidentSemanticStoreError.invalid
            }
            previousEnd = range.upperBound
            let (left, tail) = splitDiagnostics(root, at: range.lowerBound)
            let (_, right) = splitDiagnostics(tail, at: range.upperBound)
            root = mergeDiagnostics(mergeDiagnostics(left, buildDiagnostics(replacement.diagnostics)), right)
        }
        return root
    }
    private static func buildDiagnostics(_ values: [GUIResidentDiagnostic]) -> ResidentDiagnosticNode? {
        let groups = Dictionary(grouping: values, by: { Int($0.startRow) })
        return groups.keys.sorted().reduce(nil) {
            mergeDiagnostics($0, ResidentDiagnosticNode(start: $1, values: groups[$1] ?? []))
        }
    }
    private static func collectDiagnostics(
        _ node: ResidentDiagnosticNode?, row: UInt32, into result: inout [GUIResidentDiagnostic]
    ) {
        guard let original = node, original.maxEnd >= Int(row) else { return }
        let node = pushedDiagnostic(original)
        if let left = node.left, left.maxEnd >= Int(row) { collectDiagnostics(left, row: row, into: &result) }
        if node.start <= Int(row) {
            result.append(contentsOf: node.values.filter { $0.endRow >= row })
            collectDiagnostics(node.right, row: row, into: &result)
        }
    }
}

/// Deterministic work counters for resident-row updates and viewport reads.
public struct ResidentRowStoreCounters: Sendable, Equatable {
    /// Rows read while validating or serving a changed region.
    public var rowsVisited = 0
    /// Sequence chunks read or rebuilt.
    public var chunksTouched = 0
    /// Retained row references resolved.
    public var idsResolved = 0
    /// Row splices applied.
    public var splices = 0
    /// Rows inserted and validated by splice operations.
    public var changedRowsValidated = 0
    /// Locator index nodes and leaves allocated, by persistent path copies or by a bulk index build.
    public var locatorNodesCopied = 0
    /// Complete store resets.
    public var fullResets = 0
    /// Boundary rows inspected while aggregating cached resource weights.
    public var resourceWeightRowsVisited = 0

    /// Creates zeroed counters.
    public init() {}

    /// Adds independently staged operation counters.
    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(
            rowsVisited: lhs.rowsVisited + rhs.rowsVisited,
            chunksTouched: lhs.chunksTouched + rhs.chunksTouched,
            idsResolved: lhs.idsResolved + rhs.idsResolved,
            splices: lhs.splices + rhs.splices,
            changedRowsValidated: lhs.changedRowsValidated + rhs.changedRowsValidated,
            locatorNodesCopied: lhs.locatorNodesCopied + rhs.locatorNodesCopied,
            fullResets: lhs.fullResets + rhs.fullResets,
            resourceWeightRowsVisited: lhs.resourceWeightRowsVisited + rhs.resourceWeightRowsVisited
        )
    }

    /// Computes a nonnegative operation delta between cumulative counters.
    public static func - (lhs: Self, rhs: Self) -> Self {
        Self(
            rowsVisited: max(lhs.rowsVisited - rhs.rowsVisited, 0),
            chunksTouched: max(lhs.chunksTouched - rhs.chunksTouched, 0),
            idsResolved: max(lhs.idsResolved - rhs.idsResolved, 0),
            splices: max(lhs.splices - rhs.splices, 0),
            changedRowsValidated: max(lhs.changedRowsValidated - rhs.changedRowsValidated, 0),
            locatorNodesCopied: max(lhs.locatorNodesCopied - rhs.locatorNodesCopied, 0),
            fullResets: max(lhs.fullResets - rhs.fullResets, 0),
            resourceWeightRowsVisited: max(
                lhs.resourceWeightRowsVisited - rhs.resourceWeightRowsVisited, 0
            )
        )
    }

    private init(rowsVisited: Int, chunksTouched: Int, idsResolved: Int, splices: Int,
                 changedRowsValidated: Int, locatorNodesCopied: Int, fullResets: Int,
                 resourceWeightRowsVisited: Int) {
        self.rowsVisited = rowsVisited
        self.chunksTouched = chunksTouched
        self.idsResolved = idsResolved
        self.splices = splices
        self.changedRowsValidated = changedRowsValidated
        self.locatorNodesCopied = locatorNodesCopied
        self.fullResets = fullResets
        self.resourceWeightRowsVisited = resourceWeightRowsVisited
    }
}

/// Failures produced before a resident-row mutation is published.
public enum ResidentRowStoreError: Error, Sendable, Equatable {
    /// A splice or result count does not fit the immutable base.
    case invalidRange(index: Int, removeCount: Int, rowCount: Int)
    /// The resulting sequence contains a duplicate durable row identity.
    case duplicateRowID(UInt64)
    /// Resulting buffer-line metadata is not nondecreasing.
    case unsortedBufferLine(previous: UInt32, next: UInt32)
    /// A retained row identity is absent from the immutable base.
    case missingRowID(UInt64)
    /// A retained identity exists but its content hash differs.
    case contentHashMismatch(rowID: UInt64, expected: UInt32, actual: UInt32)
    /// The exact resulting resident weight exceeds policy or overflows.
    case resourcePolicy
    /// An unwrapped resident store received a soft-wrap continuation row.
    case wrapContinuationInUnwrappedStore(rowID: UInt64)
    /// An unwrapped resident store received a fold header that stands for more than its own line. Such a store holds a row for every hidden line, so a header stands for exactly one.
    case foldHeaderSpansLinesInUnwrappedStore(rowID: UInt64)
    /// A row update carried a hidden-row section for a store that is not unwrapped resident.
    case hiddenRowsOutsideUnwrappedResidentStore
}

/// The rows that one source line resolves to in a resident store.
///
/// A group is a row that stands for at least one source line plus the rows after it that stand for none. Line 0's group also holds any leading rows that stand for no line, and a line hidden inside a closed fold resolves to that fold's group.
public struct ResidentSourceLineGroup: Sendable, Equatable {
    /// First rank of the group.
    public let firstRank: Int
    /// Rank of the row that carries the group's count. The gutter entry and the cursor-line match belong here.
    public let countRowRank: Int
    /// Current source line of the count-bearing row.
    public let firstLine: Int
    /// Number of source lines the group stands for.
    public let lineCount: Int

    public init(firstRank: Int, countRowRank: Int, firstLine: Int, lineCount: Int) {
        self.firstRank = firstRank
        self.countRowRank = countRowRank
        self.firstLine = firstLine
        self.lineCount = lineCount
    }
}

/// Where the next row stands in a resident store's source-line sequence.
///
/// It holds the sum of the counts before that row and the count of the last count-bearing row before it, which is all a row needs to find its group's line without looking back.
struct SourceLineCursor: Sendable, Equatable {
    /// Sum of the source-line counts of the rows already passed.
    var lineCount = 0
    /// Count of the last count-bearing row already passed, or 0 when there is none.
    var lastGroupLineCount = 0

    /// Current source line of `row` when it is the next row: the line of its group's count-bearing row.
    func line(of row: GUIVisualRow) -> Int {
        row.sourceLineCount > 0 ? lineCount : lineCount - lastGroupLineCount
    }

    mutating func advance(past row: GUIVisualRow) {
        let count = row.sourceLineCount
        guard count > 0 else { return }
        lineCount += count
        lastGroupLineCount = count
    }

    mutating func advance(past summary: SourceLineSummary) {
        lineCount += summary.cursor.lineCount
        if summary.cursor.lastGroupLineCount > 0 { lastGroupLineCount = summary.cursor.lastGroupLineCount }
    }
}

/// Source-line facts of a contiguous run of resident rows, combined up the store's tree.
///
/// The counts let any rank find its line and any line find its rank by descent. The row types at the edges let the final store prove that every wrap continuation follows its line without a row scan.
struct SourceLineSummary: Sendable, Equatable {
    /// The cursor after passing every row of the run, starting from nothing.
    private(set) var cursor = SourceLineCursor()
    /// Type of the run's first row, nil for an empty run.
    private(set) var firstRowType: GUIVisualRowType?
    /// Type of the run's last row, nil for an empty run.
    private(set) var lastRowType: GUIVisualRowType?
    /// Whether a wrap continuation in the run follows a virtual or block row.
    private(set) var hasDetachedContinuation = false

    /// Sum of the run's source-line counts.
    var lineCount: Int { cursor.lineCount }

    init() {}

    init(rows: some Sequence<GUIVisualRow>) {
        for row in rows {
            if let lastRowType, row.rowType == .wrapContinuation, !Self.canPrecedeContinuation(lastRowType) {
                hasDetachedContinuation = true
            }
            if firstRowType == nil { firstRowType = row.rowType }
            lastRowType = row.rowType
            cursor.advance(past: row)
        }
    }

    /// This run followed directly by `next`.
    func followed(by next: SourceLineSummary) -> SourceLineSummary {
        guard let nextFirst = next.firstRowType else { return self }
        guard let last = lastRowType else { return next }
        var combined = self
        combined.cursor.advance(past: next)
        combined.lastRowType = next.lastRowType
        combined.hasDetachedContinuation = hasDetachedContinuation || next.hasDetachedContinuation
            || (nextFirst == .wrapContinuation && !Self.canPrecedeContinuation(last))
        return combined
    }

    /// Whether every wrap continuation follows a normal row, a fold header or another continuation.
    ///
    /// This also means a leading run of rows that stand for no line holds only virtual and block rows.
    var continuationsFollowTheirLines: Bool {
        !hasDetachedContinuation && firstRowType != .wrapContinuation
    }

    private static func canPrecedeContinuation(_ type: GUIVisualRowType) -> Bool {
        switch type {
        case .normal, .foldStart, .wrapContinuation: true
        case .virtualLine, .block: false
        }
    }
}

/// One resolved immutable-base splice for atomic store application.
public struct ResidentRowSplice: Sendable, Equatable {
    /// Zero-based coordinate in the immutable base sequence.
    public let startIndex: Int
    /// Number of immutable-base rows deleted.
    public let deleteCount: Int
    /// Fully prepared rows inserted at the splice coordinate.
    public let insertedRows: [GUIVisualRow]

    /// Creates a resolved resident row splice.
    public init(startIndex: Int, deleteCount: Int, insertedRows: [GUIVisualRow]) {
        self.startIndex = startIndex
        self.deleteCount = deleteCount
        self.insertedRows = insertedRows
    }
}

/// Lightweight identity and ordering fields used while validating a delta.
struct ResidentRowMetadata: Sendable, Equatable {
    let rowID: UInt64
    let contentHash: UInt32
    let bufferLine: UInt32
}

/// Interpretation of `bufLine` metadata stored with resident rows.
public enum ResidentRowStoreMode: Sendable, Equatable {
    /// Rows retain their explicit BEAM-provided buffer-line ordering.
    case windowed
    /// The store is the complete unwrapped document. A row's current line comes from the source-line counts before it.
    case resident
    /// The complete document in a wrapped presentation. Lines resolve by the same counts as `.resident`.
    case residentWrapped

    /// Whether row and semantic deltas address the complete document by visual rank.
    public var isResident: Bool { self != .windowed }
}

/// A value-semantic, copy-on-write sequence optimized for resident editor rows.
///
/// Rows live in fixed-capacity leaves of an immutable order-statistics treap.
/// Structural edits rebuild only leaves intersecting the splice and the O(log n)
/// tree paths above them. Durable row locators contain stable leaf identities, so
/// rows after a splice never need their global indexes rewritten.

public struct ResidentRowStore: Sendable {
    /// Maximum rows stored in one sequence leaf.
    public static let chunkCapacity = 128
    /// Target occupancy for non-edge leaves after structural edits.
    public static let minimumChunkOccupancy = chunkCapacity / 2

    private struct Chunk: Sendable {
        let id: UInt64
        let rows: [GUIVisualRow]
        let minBufferLine: UInt32
        let maxBufferLine: UInt32
        let sourceLines: SourceLineSummary
        let resourceWeight: FrameResourceWeight

        init(id: UInt64, rows: [GUIVisualRow]) {
            self.id = id
            self.rows = rows
            minBufferLine = rows.first?.bufLine ?? 0
            maxBufferLine = rows.last?.bufLine ?? 0
            var weight = FrameResourceWeight()
            for row in rows {
                weight = weight.addingPrevalidated(ResidentRowStore.weight(of: row))
            }
            resourceWeight = weight
            sourceLines = SourceLineSummary(rows: rows)
        }
    }

    private final class Node: Sendable {
        let chunk: Chunk
        let priority: UInt64
        let left: Node?
        let right: Node?
        let rowCount: Int
        let chunkCount: Int
        let sourceLines: SourceLineSummary
        let minBufferLine: UInt32
        let maxBufferLine: UInt32
        let resourceWeight: FrameResourceWeight

        init(chunk: Chunk, left: Node? = nil, right: Node? = nil) {
            self.chunk = chunk
            priority = ResidentRowStore.priority(for: chunk.id)
            self.left = left
            self.right = right
            rowCount = (left?.rowCount ?? 0) + chunk.rows.count + (right?.rowCount ?? 0)
            chunkCount = (left?.chunkCount ?? 0) + 1 + (right?.chunkCount ?? 0)
            sourceLines = (left?.sourceLines ?? SourceLineSummary())
                .followed(by: chunk.sourceLines)
                .followed(by: right?.sourceLines ?? SourceLineSummary())
            minBufferLine = left?.minBufferLine ?? chunk.minBufferLine
            maxBufferLine = right?.maxBufferLine ?? chunk.maxBufferLine
            resourceWeight = (left?.resourceWeight ?? FrameResourceWeight())
                .addingPrevalidated(chunk.resourceWeight)
                .addingPrevalidated(right?.resourceWeight ?? FrameResourceWeight())
        }
    }

    private struct Locator: Sendable, Equatable {
        let chunkID: UInt64
        let offset: Int
        let row: GUIVisualRow
    }

    /// One indexed row identity. Leaves are shared between persistent table versions.
    private final class LocatorLeaf: Sendable {
        let rowID: UInt64
        let locator: Locator

        init(rowID: UInt64, locator: Locator) {
            self.rowID = rowID
            self.locator = locator
        }
    }

    /// A locator table slot: one row identity, or a node over two or more identities.
    private enum LocatorSlot: Sendable {
        case leaf(LocatorLeaf)
        case node(LocatorRadixNode)
    }

    /// Immutable node of a path-compressed radix tree over row IDs. Row IDs are read as thirteen digits: twelve 5-bit digits from the high bits, then the low four bits. A node exists only where at least two IDs below it differ first, at digit `level`; every ID below it shares `prefix`, the digits above `level`. Bit `d` of `occupancy` marks digit `d`, and `children` holds the occupied slots in digit order.
    private final class LocatorRadixNode: Sendable {
        let level: Int
        let prefix: UInt64
        let occupancy: UInt32
        let children: [LocatorSlot]

        init(level: Int, prefix: UInt64, occupancy: UInt32, children: [LocatorSlot]) {
            self.level = level
            self.prefix = prefix
            self.occupancy = occupancy
            self.children = children
        }

        /// Position in `children` of the slot for `digit`, if it is occupied.
        func position(of digit: Int) -> Int? {
            let bit: UInt32 = 1 << UInt32(digit)
            guard occupancy & bit != 0 else { return nil }
            return (occupancy & (bit &- 1)).nonzeroBitCount
        }
    }

    /// One row identity and its chunk position, the input of a bulk index build.
    private struct LocatorEntry {
        let rowID: UInt64
        let chunkIndex: Int
        let offset: Int
    }

    /// Persistent row-ID index. A key set has exactly one tree shape, so a bulk build and any sequence of persistent inserts and removals that reach the same keys produce the same nodes. Each insert or removal copies only the nodes on one path.
    private struct LocatorTable: Sendable {
        private static let lastLevel = 12
        private static let fanout = 32
        private var roots: [LocatorSlot?] = Array(repeating: nil, count: 32)
        private(set) var count = 0

        init() {}

        /// Builds a complete table in one bottom-up pass. Entries are ordered by row ID, so every node covers one contiguous run and is created exactly once. A repeated row ID keeps its last entry, as repeated `set` calls would.
        init(building entries: [LocatorEntry], in chunks: [Chunk], createdNodes: inout Int) {
            let order = Self.distinctRowIDOrder(entries)
            var start = 0
            while start < order.count {
                let slot = Self.branch(for: entries[order[start]].rowID, level: 0)
                let end = Self.runEnd(entries, order, from: start, to: order.count, level: 0, slot: slot)
                roots[slot] = Self.building(
                    entries, order, chunks, range: start..<end, createdNodes: &createdNodes
                )
                start = end
            }
            count = order.count
        }

        subscript(rowID: UInt64) -> Locator? {
            var slot = roots[Self.branch(for: rowID, level: 0)]
            while let current = slot {
                switch current {
                case .leaf(let leaf):
                    return leaf.rowID == rowID ? leaf.locator : nil
                case .node(let node):
                    guard let position = node.position(of: Self.branch(for: rowID, level: node.level)) else {
                        return nil
                    }
                    slot = node.children[position]
                }
            }
            return nil
        }

        mutating func set(_ locator: Locator, for rowID: UInt64, copiedNodes: inout Int) {
            let rootIndex = Self.branch(for: rowID, level: 0)
            copiedNodes += 1
            let leaf = LocatorLeaf(rowID: rowID, locator: locator)
            let result = Self.inserting(roots[rootIndex], leaf: leaf, copiedNodes: &copiedNodes)
            roots[rootIndex] = result.slot
            if result.inserted { count += 1 }
        }

        mutating func remove(_ rowID: UInt64, copiedNodes: inout Int) {
            let rootIndex = Self.branch(for: rowID, level: 0)
            let result = Self.removing(roots[rootIndex], rowID: rowID, copiedNodes: &copiedNodes)
            guard result.removed else { return }
            roots[rootIndex] = result.slot
            count -= 1
        }

        /// Whether both tables have the same nodes in the same slots and equal leaf values.
        func structurallyEquals(_ other: LocatorTable) -> Bool {
            guard count == other.count else { return false }
            for slot in 0..<Self.fanout where !Self.sameShape(roots[slot], other.roots[slot]) {
                return false
            }
            return true
        }

        /// Number of nodes and leaves reachable from the roots.
        func nodeCount() -> Int {
            var total = 0
            for root in roots {
                guard let root else { continue }
                total += Self.nodeCount(root)
            }
            return total
        }

        /// Whether every node branches where its keys first differ and routes each key to the slot of its digit, which makes the shape unique for the key set.
        func hasCanonicalShape() -> Bool {
            var leaves = 0
            for index in 0..<Self.fanout {
                guard let root = roots[index] else { continue }
                guard Self.branch(for: Self.key(of: root), level: 0) == index,
                      Self.canonical(root, parentLevel: 0, leaves: &leaves) else { return false }
            }
            return leaves == count
        }

        private static func branch(for rowID: UInt64, level: Int) -> Int {
            let shift = max(64 - ((level + 1) * 5), 0)
            return Int((rowID >> UInt64(shift)) & (level == lastLevel ? 0x0F : 0x1F))
        }

        /// Bits of the digits above `level`.
        private static func prefixMask(level: Int) -> UInt64 {
            UInt64.max << UInt64(64 - (level * 5))
        }

        /// First digit at which two different row IDs differ.
        private static func divergence(_ left: UInt64, _ right: UInt64) -> Int {
            let bit = 63 - (left ^ right).leadingZeroBitCount
            return bit >= 4 ? (63 - bit) / 5 : lastLevel
        }

        private static func key(of slot: LocatorSlot) -> UInt64 {
            switch slot {
            case .leaf(let leaf): return leaf.rowID
            case .node(let node): return node.prefix
            }
        }

        private static func pair(_ first: LocatorSlot, _ second: LocatorSlot, level: Int) -> LocatorRadixNode {
            let firstDigit = branch(for: key(of: first), level: level)
            let secondDigit = branch(for: key(of: second), level: level)
            let children: [LocatorSlot] = firstDigit < secondDigit ? [first, second] : [second, first]
            return LocatorRadixNode(
                level: level, prefix: key(of: first) & prefixMask(level: level),
                occupancy: (1 << UInt32(firstDigit)) | (1 << UInt32(secondDigit)), children: children
            )
        }

        private static func inserting(_ slot: LocatorSlot?, leaf: LocatorLeaf,
                                      copiedNodes: inout Int) -> (slot: LocatorSlot, inserted: Bool) {
            guard let slot else { return (.leaf(leaf), true) }
            switch slot {
            case .leaf(let existing):
                if existing.rowID == leaf.rowID { return (.leaf(leaf), false) }
                copiedNodes += 1
                let level = divergence(existing.rowID, leaf.rowID)
                return (.node(pair(slot, .leaf(leaf), level: level)), true)
            case .node(let node):
                if (leaf.rowID ^ node.prefix) & prefixMask(level: node.level) != 0 {
                    copiedNodes += 1
                    let level = divergence(node.prefix, leaf.rowID)
                    return (.node(pair(slot, .leaf(leaf), level: level)), true)
                }
                let digit = branch(for: leaf.rowID, level: node.level)
                var children = node.children
                var occupancy = node.occupancy
                let inserted: Bool
                if let position = node.position(of: digit) {
                    let result = inserting(children[position], leaf: leaf, copiedNodes: &copiedNodes)
                    children[position] = result.slot
                    inserted = result.inserted
                } else {
                    let bit: UInt32 = 1 << UInt32(digit)
                    children.insert(.leaf(leaf), at: (occupancy & (bit &- 1)).nonzeroBitCount)
                    occupancy |= bit
                    inserted = true
                }
                copiedNodes += 1
                let copy = LocatorRadixNode(
                    level: node.level, prefix: node.prefix, occupancy: occupancy, children: children
                )
                return (.node(copy), inserted)
            }
        }

        private static func removing(_ slot: LocatorSlot?, rowID: UInt64,
                                     copiedNodes: inout Int) -> (slot: LocatorSlot?, removed: Bool) {
            guard let slot else { return (nil, false) }
            switch slot {
            case .leaf(let leaf):
                return leaf.rowID == rowID ? (nil, true) : (slot, false)
            case .node(let node):
                let digit = branch(for: rowID, level: node.level)
                guard let position = node.position(of: digit) else { return (slot, false) }
                let result = removing(node.children[position], rowID: rowID, copiedNodes: &copiedNodes)
                guard result.removed else { return (slot, false) }
                var children = node.children
                var occupancy = node.occupancy
                if let child = result.slot {
                    children[position] = child
                } else {
                    children.remove(at: position)
                    occupancy &= ~(UInt32(1) << UInt32(digit))
                    if children.count == 1 { return (children[0], true) }
                }
                copiedNodes += 1
                let copy = LocatorRadixNode(
                    level: node.level, prefix: node.prefix, occupancy: occupancy, children: children
                )
                return (.node(copy), true)
            }
        }

        /// Entry indexes in row-ID order, keeping only the last entry of each row ID. Decoded rows usually arrive in row-ID order already, which skips the sort.
        private static func distinctRowIDOrder(_ entries: [LocatorEntry]) -> [Int] {
            var order = Array(entries.indices)
            var ordered = true
            var index = 1
            while index < entries.count {
                if entries[index - 1].rowID >= entries[index].rowID {
                    ordered = false
                    break
                }
                index += 1
            }
            if ordered { return order }
            order.sort { left, right in
                let leftID: UInt64 = entries[left].rowID
                let rightID: UInt64 = entries[right].rowID
                return leftID == rightID ? left < right : leftID < rightID
            }
            var distinct: [Int] = []
            distinct.reserveCapacity(order.count)
            for position in order.indices {
                let next = position + 1
                if next < order.count, entries[order[next]].rowID == entries[order[position]].rowID {
                    continue
                }
                distinct.append(order[position])
            }
            return distinct
        }

        /// End of the run that starts at `start` and shares `slot` at `level`.
        private static func runEnd(_ entries: [LocatorEntry], _ order: [Int], from start: Int,
                                   to upperBound: Int, level: Int, slot: Int) -> Int {
            var end = start + 1
            while end < upperBound, branch(for: entries[order[end]].rowID, level: level) == slot {
                end += 1
            }
            return end
        }

        private static func building(_ entries: [LocatorEntry], _ order: [Int], _ chunks: [Chunk],
                                     range: Range<Int>, createdNodes: inout Int) -> LocatorSlot {
            createdNodes += 1
            let first: LocatorEntry = entries[order[range.lowerBound]]
            if range.count == 1 {
                let chunk = chunks[first.chunkIndex]
                let locator = Locator(chunkID: chunk.id, offset: first.offset, row: chunk.rows[first.offset])
                return .leaf(LocatorLeaf(rowID: first.rowID, locator: locator))
            }
            let level = divergence(first.rowID, entries[order[range.upperBound - 1]].rowID)
            var children: [LocatorSlot] = []
            children.reserveCapacity(min(range.count, fanout))
            var occupancy: UInt32 = 0
            var start = range.lowerBound
            while start < range.upperBound {
                let slot = branch(for: entries[order[start]].rowID, level: level)
                let end = runEnd(entries, order, from: start, to: range.upperBound, level: level, slot: slot)
                children.append(building(entries, order, chunks, range: start..<end, createdNodes: &createdNodes))
                occupancy |= 1 << UInt32(slot)
                start = end
            }
            return .node(LocatorRadixNode(
                level: level, prefix: first.rowID & prefixMask(level: level),
                occupancy: occupancy, children: children
            ))
        }

        private static func nodeCount(_ slot: LocatorSlot) -> Int {
            guard case .node(let node) = slot else { return 1 }
            var total = 1
            for child in node.children { total += nodeCount(child) }
            return total
        }

        private static func sameShape(_ left: LocatorSlot?, _ right: LocatorSlot?) -> Bool {
            switch (left, right) {
            case (nil, nil):
                return true
            case (.leaf(let leftLeaf)?, .leaf(let rightLeaf)?):
                return leftLeaf.rowID == rightLeaf.rowID && leftLeaf.locator == rightLeaf.locator
            case (.node(let leftNode)?, .node(let rightNode)?):
                guard leftNode.level == rightNode.level, leftNode.prefix == rightNode.prefix,
                      leftNode.occupancy == rightNode.occupancy,
                      leftNode.children.count == rightNode.children.count else { return false }
                for position in leftNode.children.indices
                where !sameShape(leftNode.children[position], rightNode.children[position]) {
                    return false
                }
                return true
            default:
                return false
            }
        }

        private static func canonical(_ slot: LocatorSlot, parentLevel: Int, leaves: inout Int) -> Bool {
            guard case .node(let node) = slot else {
                leaves += 1
                return true
            }
            let mask = prefixMask(level: node.level)
            guard node.level > parentLevel, node.level <= lastLevel, node.prefix & mask == node.prefix,
                  node.children.count >= 2, node.children.count == node.occupancy.nonzeroBitCount,
                  let firstChild = node.children.first, let lastChild = node.children.last else { return false }
            var previousDigit = -1
            var occupancy: UInt32 = 0
            for child in node.children {
                let childKey = key(of: child)
                let digit = branch(for: childKey, level: node.level)
                guard childKey & mask == node.prefix, digit > previousDigit,
                      canonical(child, parentLevel: node.level, leaves: &leaves) else { return false }
                previousDigit = digit
                occupancy |= 1 << UInt32(digit)
            }
            return occupancy == node.occupancy && divergence(key(of: firstChild), key(of: lastChild)) == node.level
        }
    }

    private final class Storage: @unchecked Sendable {
        // @unchecked: copy-on-write box with mutable fields; ResidentRowStore writes it only after ensureUniqueStorage() proves sole ownership.
        var root: Node?
        var locators: LocatorTable
        var nextChunkID: UInt64
        var counters: ResidentRowStoreCounters
        var resourceWeight: FrameResourceWeight

        init(root: Node? = nil, locators: LocatorTable = .init(), nextChunkID: UInt64 = 1,
             counters: ResidentRowStoreCounters = .init(),
             resourceWeight: FrameResourceWeight = .init()) {
            self.root = root
            self.locators = locators
            self.nextChunkID = nextChunkID
            self.counters = counters
            self.resourceWeight = resourceWeight
        }

        func copy() -> Storage {
            Storage(root: root, locators: locators, nextChunkID: nextChunkID,
                    counters: counters, resourceWeight: resourceWeight)
        }
    }

    private var storage = Storage()
    /// Row-coordinate contract retained across copy-on-write structural updates.
    public private(set) var mode: ResidentRowStoreMode = .windowed

    /// Creates an empty resident row store.
    public init(mode: ResidentRowStoreMode = .windowed) {
        self.mode = mode
    }

    /// Creates a validated store from a complete row snapshot.
    public init(rows: [GUIVisualRow], mode: ResidentRowStoreMode = .windowed) throws {
        self.mode = mode
        try replaceAll(with: rows)
    }

    /// Builds decoded protocol content from a checked row weight. Identity,
    /// ordering, and policy validation all complete before chunks or indexes exist.
    public init(
        decodedRows rows: [GUIVisualRow],
        resourceWeight: FrameResourceWeight,
        mode: ResidentRowStoreMode = .windowed,
        limit: FrameResourceWeight? = nil
    ) throws {
        do {
            try Self.validateRows(rows, mode: mode)
            try Self.validate(resourceWeight, limit: limit)
        } catch let error as ResidentRowStoreError {
            throw error
        } catch is FrameResourceError {
            throw ResidentRowStoreError.resourcePolicy
        }
        self.mode = mode
        self.storage = Storage(resourceWeight: resourceWeight)
        let chunks = makeChunks(rows)
        storage.root = Self.buildTree(chunks)
        rebuildLocators(chunks)
        storage.counters.rowsVisited = rows.count
        storage.counters.chunksTouched = chunks.count
        storage.counters.fullResets = 1
    }

    /// Number of resident visual rows.
    public var count: Int { storage.root?.rowCount ?? 0 }
    /// Sum of the rows' source-line counts, cached across persistent subtree edits. For a final resident store this is the document's line count.
    ///
    /// Each count is at most 2^26 and the row count is bounded by resource policy, so the sum cannot overflow `Int`.
    public var sourceLineCount: Int { storage.root?.sourceLines.lineCount ?? 0 }
    /// Whether every wrap continuation follows a normal row, a fold header or another continuation.
    ///
    /// When it holds, a leading run of rows that stand for no line contains only virtual and block rows. Splices may pass through broken states; validate the final store.
    public var continuationsFollowTheirLines: Bool {
        storage.root?.sourceLines.continuationsFollowTheirLines ?? true
    }
    /// Whether the store contains no rows.
    public var isEmpty: Bool { count == 0 }
    /// The tree version that holds these rows. Nodes are immutable, so any row change, including a re-wrap that keeps the row count, builds a new root. Two stores with the same version (compared with `===`) hold the same rows, and a holder keeps the version alive, so a later tree can't reuse its identity.
    public var version: AnyObject? { storage.root }
    /// Number of sequence leaf chunks.
    public var chunkCount: Int { storage.root?.chunkCount ?? 0 }
    /// Cumulative deterministic store-operation counters.
    public var counters: ResidentRowStoreCounters { storage.counters }
    /// Exact cached ownership of resident row strings, spans, and locators.
    public var resourceWeight: FrameResourceWeight { storage.resourceWeight }

    #if DEBUG
    /// Test-only identity seam for proving resident COW storage sharing.
    public func sharesStorage(with other: ResidentRowStore) -> Bool {
        storage === other.storage
    }

    /// Test-only copy whose locator index is rebuilt with one persistent insert per row, the reference that a bulk-built index must match.
    public func rebuildingLocatorsIncrementally() -> ResidentRowStore {
        var copy = self
        copy.storage = storage.copy()
        var table = LocatorTable()
        var copiedNodes = 0
        for chunk in Self.flattenChunks(storage.root) {
            for (offset, row) in chunk.rows.enumerated() {
                table.set(Locator(chunkID: chunk.id, offset: offset, row: row), for: row.rowId,
                          copiedNodes: &copiedNodes)
            }
        }
        copy.storage.locators = table
        return copy
    }

    /// Test-only check that both locator indexes have the same nodes in the same slots.
    public func locatorIndexStructurallyEquals(_ other: ResidentRowStore) -> Bool {
        storage.locators.structurallyEquals(other.storage.locators)
    }

    /// Test-only count of locator index nodes and leaves.
    public var locatorNodeCount: Int { storage.locators.nodeCount() }

    /// Test-only check that the locator index has its canonical path-compressed shape. Kept out of
    /// `validateInvariants()`, which runs for every staged window frame.
    public var locatorIndexHasCanonicalShape: Bool { storage.locators.hasCanonicalShape() }
    #endif

    /// Replaces the complete sequence and records one explicit full reset.
    public mutating func replaceAll(
        with rows: [GUIVisualRow], limit: FrameResourceWeight? = nil
    ) throws {
        try Self.validateRows(rows, mode: mode)
        let resultingWeight = try Self.weight(of: rows)
        try Self.validate(resultingWeight, limit: limit)
        ensureUniqueStorage()
        let chunks = makeChunks(rows)
        storage.root = Self.buildTree(chunks)
        rebuildLocators(chunks)
        storage.resourceWeight = resultingWeight
        storage.counters.rowsVisited += rows.count
        storage.counters.chunksTouched += chunks.count
        storage.counters.fullResets += 1
    }

    /// Returns a row by visual index, inspecting at most one chunk. A resident row carries its current source line.
    public func row(at index: Int) -> GUIVisualRow? {
        guard let location = locateRow(at: index) else { return nil }
        let row = location.chunk.rows[location.offset]
        guard mode.isResident else { return row }
        var cursor = location.cursorBeforeChunk
        for earlier in location.chunk.rows[..<location.offset] { cursor.advance(past: earlier) }
        return Self.placed(row, at: cursor)
    }

    /// Returns the immutable wire row for identity checks, without source projection.
    private func rawRow(at index: Int) -> GUIVisualRow? {
        guard let location = locateRow(at: index) else { return nil }
        return location.chunk.rows[location.offset]
    }

    private func locateRow(at index: Int) -> (chunk: Chunk, offset: Int, cursorBeforeChunk: SourceLineCursor)? {
        guard index >= 0, index < count else { return nil }
        var node = storage.root
        var remaining = index
        var cursor = SourceLineCursor()
        while let current = node {
            let leftCount = current.left?.rowCount ?? 0
            if remaining < leftCount {
                node = current.left
            } else {
                if let left = current.left { cursor.advance(past: left.sourceLines) }
                let offset = remaining - leftCount
                if offset < current.chunk.rows.count { return (current.chunk, offset, cursor) }
                cursor.advance(past: current.chunk.sourceLines)
                remaining = offset - current.chunk.rows.count
                node = current.right
            }
        }
        return nil
    }

    /// Finds the group a source line resolves to: one descent by source-line counts and a scan inside one chunk.
    ///
    /// Returns nil for a windowed store or a line at or past `sourceLineCount`.
    public func group(containingSourceLine line: Int) -> ResidentSourceLineGroup? {
        guard mode.isResident, line >= 0, line < sourceLineCount else { return nil }
        var node = storage.root
        var remaining = line
        var rank = 0
        while let current = node {
            let leftLines = current.left?.sourceLines.lineCount ?? 0
            if remaining < leftLines {
                node = current.left
                continue
            }
            remaining -= leftLines
            rank += current.left?.rowCount ?? 0
            guard remaining >= current.chunk.sourceLines.lineCount else {
                return Self.group(containing: remaining, in: current.chunk, line: line, chunkRank: rank)
            }
            remaining -= current.chunk.sourceLines.lineCount
            rank += current.chunk.rows.count
            node = current.right
        }
        return nil
    }

    /// The group in `chunk` whose count-bearing row covers the chunk-local line offset `remaining`.
    private static func group(containing remaining: Int, in chunk: Chunk, line: Int, chunkRank: Int)
        -> ResidentSourceLineGroup?
    {
        var remaining = remaining
        for (offset, row) in chunk.rows.enumerated() {
            let count = row.sourceLineCount
            if remaining < count {
                let firstLine = line - remaining
                let countRowRank = chunkRank + offset
                // Only line 0's group can begin before its count-bearing row: the leading rows that stand for no line.
                return ResidentSourceLineGroup(
                    firstRank: firstLine == 0 ? 0 : countRowRank, countRowRank: countRowRank,
                    firstLine: firstLine, lineCount: count
                )
            }
            remaining -= count
        }
        return nil
    }

    /// The exact wire row's kind, without projecting source positions or copying the store.
    public func kind(forRowID rowID: UInt64) -> GUIVisualRow.Kind? {
        storage.locators[rowID]?.row.kind
    }

    /// Resolves a durable row identity and content hash without scanning rows.
    public mutating func resolve(rowID: UInt64, contentHash: UInt32) throws -> GUIVisualRow {
        ensureUniqueStorage()
        storage.counters.idsResolved += 1
        guard let locator = storage.locators[rowID] else { throw ResidentRowStoreError.missingRowID(rowID) }
        guard locator.row.contentHash == contentHash else {
            throw ResidentRowStoreError.contentHashMismatch(
                rowID: rowID, expected: locator.row.contentHash, actual: contentHash
            )
        }
        return locator.row
    }

    /// Validates one retained identity without copying its complete row payload.
    mutating func inspectReference(rowID: UInt64, contentHash: UInt32) throws -> ResidentRowMetadata {
        ensureUniqueStorage()
        storage.counters.idsResolved += 1
        guard let locator = storage.locators[rowID] else { throw ResidentRowStoreError.missingRowID(rowID) }
        guard locator.row.contentHash == contentHash else {
            throw ResidentRowStoreError.contentHashMismatch(
                rowID: rowID, expected: locator.row.contentHash, actual: contentHash
            )
        }
        return ResidentRowMetadata(
            rowID: rowID,
            contentHash: contentHash,
            bufferLine: locator.row.bufLine
        )
    }

    /// Records validation and identity-comparison work performed outside the tree.
    mutating func recordRowsVisited(_ count: Int) {
        guard count > 0 else { return }
        ensureUniqueStorage()
        storage.counters.rowsVisited += count
    }

    /// Carries validated staging work into the store that will be published.
    mutating func recordStagingCounters(_ counters: ResidentRowStoreCounters) {
        guard counters != ResidentRowStoreCounters() else { return }
        ensureUniqueStorage()
        storage.counters.rowsVisited += counters.rowsVisited
        storage.counters.chunksTouched += counters.chunksTouched
        storage.counters.idsResolved += counters.idsResolved
        storage.counters.splices += counters.splices
        storage.counters.changedRowsValidated += counters.changedRowsValidated
        storage.counters.locatorNodesCopied += counters.locatorNodesCopied
        storage.counters.fullResets += counters.fullResets
    }

    /// Returns the first visual row of `bufferLine`, or `count` when no row has it.
    ///
    /// A windowed store searches its explicit buffer lines. A resident store returns the first index of the line's group. An unwrapped store holds a row for every line, so a line a closed fold hides resolves to its own hidden row; the window's `HiddenRowRanges` tell whether it shows.
    public func lowerBound(bufferLine: UInt32) -> Int {
        guard mode.isResident else {
            return Self.lowerBound(node: storage.root, bufferLine: bufferLine, base: 0) ?? count
        }
        return group(containingSourceLine: Int(bufferLine))?.firstRank ?? count
    }

    /// Resolves a resident scroll anchor to a rank: the first rank of the line's group plus the visual-row offset.
    ///
    /// Returns nil when the line is not below `sourceLineCount` or the offset leaves the line's group.
    public func anchorRank(sourceLine line: Int, visualRowOffset offset: Int) -> Int? {
        guard offset >= 0, let group = group(containingSourceLine: line) else { return nil }
        let rank = group.firstRank + offset
        // Every row of a group carries the group's line, and the next group starts on a later line.
        return row(at: rank)?.bufLine == UInt32(group.firstLine) ? rank : nil
    }

    /// Visits exactly the requested row range plus O(log chunks) index nodes.
    public func rows(in range: Range<Int>) -> (rows: [GUIVisualRow], counters: ResidentRowStoreCounters) {
        let lower = min(max(range.lowerBound, 0), count)
        let upper = min(max(range.upperBound, lower), count)
        var rows: [GUIVisualRow] = []
        rows.reserveCapacity(upper - lower)
        var touched = 0
        collect(storage.root, nodeStart: 0, cursorBeforeNode: SourceLineCursor(), range: lower..<upper, rows: &rows, touched: &touched)
        var counters = ResidentRowStoreCounters()
        counters.rowsVisited = rows.count
        counters.chunksTouched = touched
        return (rows, counters)
    }

    /// Replaces one row without changing global indexes.
    public mutating func replace(at index: Int, with row: GUIVisualRow) throws {
        try splice(at: index, removeCount: 1, inserting: [row])
    }

    /// Applies disjoint immutable-base splices as one value-semantic batch.
    ///
    /// Every range and result count is validated before the receiver is replaced.
    public mutating func applyBatch(
        _ splices: [ResidentRowSplice], baseRowCount: Int,
        resultRowCount: Int, limit: FrameResourceWeight? = nil
    ) throws {
        guard baseRowCount == count, resultRowCount >= 0 else {
            throw ResidentRowStoreError.invalidRange(index: 0, removeCount: 0, rowCount: count)
        }
        var previousStart: Int?
        var previousEnd = 0
        var computed = baseRowCount
        for splice in splices {
            guard splice.startIndex >= 0, splice.deleteCount >= 0,
                  splice.startIndex <= baseRowCount,
                  splice.startIndex + splice.deleteCount <= baseRowCount,
                  previousStart.map({ splice.startIndex > $0 }) ?? true,
                  splice.startIndex >= previousEnd,
                  splice.deleteCount > 0 || !splice.insertedRows.isEmpty else {
                throw ResidentRowStoreError.invalidRange(
                    index: splice.startIndex, removeCount: splice.deleteCount, rowCount: baseRowCount
                )
            }
            try Self.validateRows(splice.insertedRows, mode: mode)
            previousStart = splice.startIndex
            previousEnd = splice.startIndex + splice.deleteCount
            computed = computed - splice.deleteCount + splice.insertedRows.count
        }
        guard computed == resultRowCount else {
            throw ResidentRowStoreError.invalidRange(index: computed, removeCount: 0, rowCount: resultRowCount)
        }

        let removedWeight: FrameResourceWeight
        let insertedWeight: FrameResourceWeight
        let resourceWeightRowsVisited: Int
        do {
            var removed = FrameResourceWeight()
            var inserted = FrameResourceWeight()
            var rowsVisited = 0
            for splice in splices {
                let removedRange = try weight(
                    in: splice.startIndex..<(splice.startIndex + splice.deleteCount)
                )
                removed = try removed.adding(removedRange.weight)
                rowsVisited += removedRange.rowsVisited
                inserted = try inserted.adding(try Self.weight(of: splice.insertedRows))
            }
            let resulting = try storage.resourceWeight.subtracting(removed).adding(inserted)
            try Self.validate(resulting, limit: limit)
            removedWeight = removed
            insertedWeight = inserted
            resourceWeightRowsVisited = rowsVisited
        } catch is FrameResourceError {
            throw ResidentRowStoreError.resourcePolicy
        }
        guard !splices.isEmpty else { return }

        if let replacements = try inPlaceReplacements(for: splices) {
            var staged = self
            staged.applyInPlaceReplacements(replacements)
            staged.storage.resourceWeight = try staged.storage.resourceWeight
                .subtracting(removedWeight).adding(insertedWeight)
            staged.storage.counters.resourceWeightRowsVisited += resourceWeightRowsVisited
            self = staged
            return
        }

        var staged = self
        staged.ensureUniqueStorage()
        staged.storage.counters.resourceWeightRowsVisited += resourceWeightRowsVisited
        var coordinateAdjustment = 0
        for splice in splices {
            try staged.splice(
                at: splice.startIndex + coordinateAdjustment,
                removeCount: splice.deleteCount,
                inserting: splice.insertedRows,
                limit: nil
            )
            coordinateAdjustment += splice.insertedRows.count - splice.deleteCount
        }
        guard staged.count == resultRowCount else {
            throw ResidentRowStoreError.invalidRange(index: staged.count, removeCount: 0, rowCount: resultRowCount)
        }
        self = staged
    }

    /// Applies a validated structural edit while preserving unaffected chunk IDs.
    public mutating func splice(
        at index: Int, removeCount: Int, inserting insertedRows: [GUIVisualRow],
        limit: FrameResourceWeight? = nil
    ) throws {
        guard index >= 0, removeCount >= 0, index <= count, index + removeCount <= count else {
            throw ResidentRowStoreError.invalidRange(index: index, removeCount: removeCount, rowCount: count)
        }
        guard removeCount > 0 || !insertedRows.isEmpty else { return }

        let removedResourceWeight: FrameResourceWeight
        let insertedResourceWeight: FrameResourceWeight
        let resourceWeightRowsVisited: Int
        do {
            let removedRange = try weight(in: index..<(index + removeCount))
            removedResourceWeight = removedRange.weight
            insertedResourceWeight = try Self.weight(of: insertedRows)
            resourceWeightRowsVisited = removedRange.rowsVisited
            let resulting = try storage.resourceWeight
                .subtracting(removedResourceWeight).adding(insertedResourceWeight)
            try Self.validate(resulting, limit: limit)
        } catch is FrameResourceError {
            throw ResidentRowStoreError.resourcePolicy
        }

        let removedIDs = Set((index..<(index + removeCount)).compactMap { rawRow(at: $0)?.rowId })
        for row in insertedRows where storage.locators[row.rowId] != nil && !removedIDs.contains(row.rowId) {
            throw ResidentRowStoreError.duplicateRowID(row.rowId)
        }
        try Self.validateRows(insertedRows, mode: mode)
        if mode == .windowed, let first = insertedRows.first, index > 0, let previous = row(at: index - 1), previous.bufLine > first.bufLine {
            throw ResidentRowStoreError.unsortedBufferLine(previous: previous.bufLine, next: first.bufLine)
        }
        let followingIndex = index + removeCount
        if mode == .windowed, let last = insertedRows.last, followingIndex < count, let following = row(at: followingIndex), last.bufLine > following.bufLine {
            throw ResidentRowStoreError.unsortedBufferLine(previous: last.bufLine, next: following.bufLine)
        }
        if mode == .windowed, insertedRows.isEmpty, index > 0, followingIndex < count,
           let previous = row(at: index - 1), let following = row(at: followingIndex),
           previous.bufLine > following.bufLine {
            throw ResidentRowStoreError.unsortedBufferLine(previous: previous.bufLine, next: following.bufLine)
        }

        ensureUniqueStorage()
        if storage.root == nil {
            let chunks = makeChunks(insertedRows)
            storage.root = Self.buildTree(chunks)
            rebuildLocators(chunks)
            storage.resourceWeight = insertedResourceWeight
            storage.counters.resourceWeightRowsVisited += resourceWeightRowsVisited
            recordSplice(oldRows: 0, newRows: insertedRows.count, changedRows: insertedRows.count,
                         oldChunks: 0, newChunks: chunks.count)
            return
        }

        guard let startLocation = chunkLocation(
            forRowIndex: min(index, max(count - 1, 0))
        ) else {
            throw ResidentRowStoreError.invalidRange(
                index: index, removeCount: removeCount, rowCount: count
            )
        }
        let endLocation: (rank: Int, offset: Int)
        if removeCount == 0 {
            endLocation = startLocation
        } else {
            guard let resolvedEnd = chunkLocation(forRowIndex: index + removeCount - 1) else {
                throw ResidentRowStoreError.invalidRange(
                    index: index, removeCount: removeCount, rowCount: count
                )
            }
            endLocation = resolvedEnd
        }
        var firstChunk = max(startLocation.rank - 1, 0)
        var lastChunk = min(endLocation.rank + 1, chunkCount - 1)
        var firstRow = rowPrefix(beforeChunk: firstChunk)
        var selectedRows = rowsForChunks(firstChunk...lastChunk)
        var localIndex = index - firstRow
        selectedRows.replaceSubrange(localIndex..<(localIndex + removeCount), with: insertedRows)

        while selectedRows.count < Self.minimumChunkOccupancy && (firstChunk > 0 || lastChunk + 1 < chunkCount) {
            if firstChunk > 0 {
                firstChunk -= 1
                let prefix = rowsForChunks(firstChunk...firstChunk)
                selectedRows.insert(contentsOf: prefix, at: 0)
                firstRow -= prefix.count
                localIndex += prefix.count
            }
            if selectedRows.count < Self.minimumChunkOccupancy, lastChunk + 1 < chunkCount {
                lastChunk += 1
                selectedRows.append(contentsOf: rowsForChunks(lastChunk...lastChunk))
            }
        }

        let oldChunkCount = lastChunk - firstChunk + 1
        let (left, remainder) = Self.splitByChunk(storage.root, count: firstChunk)
        let (removedTree, right) = Self.splitByChunk(remainder, count: oldChunkCount)
        let removedChunks = Self.flattenChunks(removedTree)
        for chunk in removedChunks {
            for row in chunk.rows {
                storage.locators.remove(row.rowId, copiedNodes: &storage.counters.locatorNodesCopied)
            }
        }

        let newChunks = makeChunks(selectedRows)
        indexChunks(newChunks)
        storage.root = Self.merge(Self.merge(left, Self.buildTree(newChunks)), right)
        storage.resourceWeight = try storage.resourceWeight
            .subtracting(removedResourceWeight).adding(insertedResourceWeight)
        storage.counters.resourceWeightRowsVisited += resourceWeightRowsVisited
        recordSplice(
            oldRows: removedChunks.reduce(0) { $0 + $1.rows.count },
            newRows: selectedRows.count,
            changedRows: insertedRows.count,
            oldChunks: removedChunks.count,
            newChunks: newChunks.count
        )
    }

    /// Debug invariant seam used by deterministic and randomized tests.
    public func validateInvariants() -> Bool {
        let chunks = Self.flattenChunks(storage.root)
        guard chunks.allSatisfy({
            !$0.rows.isEmpty && $0.rows.count <= Self.chunkCapacity &&
                (try? Self.weight(of: $0.rows)) == $0.resourceWeight &&
                SourceLineSummary(rows: $0.rows) == $0.sourceLines
        }) else { return false }
        guard (storage.root?.resourceWeight ?? FrameResourceWeight()) == storage.resourceWeight else {
            return false
        }
        if chunks.count > 2 {
            guard chunks.dropFirst().dropLast().allSatisfy({ $0.rows.count >= Self.minimumChunkOccupancy }) else { return false }
        }
        var ids = Set<UInt64>()
        var previousBufferLine: UInt32?
        for chunk in chunks {
            for (offset, row) in chunk.rows.enumerated() {
                guard (mode.isResident || previousBufferLine.map({ $0 <= row.bufLine }) ?? true),
                      ids.insert(row.rowId).inserted,
                      let locator = storage.locators[row.rowId],
                      locator.chunkID == chunk.id,
                      locator.offset == offset,
                      locator.row == row else { return false }
                previousBufferLine = row.bufLine
            }
        }
        return ids.count == count && storage.locators.count == count
    }

    /// Chunk occupancies exposed for structural invariant tests.
    public var chunkOccupancies: [Int] { Self.flattenChunks(storage.root).map { $0.rows.count } }

    private struct InPlaceReplacement {
        let index: Int
        let oldRow: GUIVisualRow
        let newRow: GUIVisualRow
        let chunkID: UInt64
        let offset: Int
    }

    /// Recognizes identity-preserving one-for-one edits and validates their final
    /// ordering against the immutable base before any path is copied.
    private func inPlaceReplacements(
        for splices: [ResidentRowSplice]
    ) throws -> [InPlaceReplacement]? {
        guard splices.allSatisfy({ $0.deleteCount == 1 && $0.insertedRows.count == 1 }) else {
            return nil
        }

        var finalRows: [Int: GUIVisualRow] = [:]
        finalRows.reserveCapacity(splices.count)
        var replacements: [InPlaceReplacement] = []
        replacements.reserveCapacity(splices.count)

        for splice in splices {
            let newRow = splice.insertedRows[0]
            guard let oldRow = rawRow(at: splice.startIndex), oldRow.rowId == newRow.rowId,
                  let locator = storage.locators[oldRow.rowId], locator.row == oldRow else {
                return nil
            }
            finalRows[splice.startIndex] = newRow
            replacements.append(InPlaceReplacement(
                index: splice.startIndex,
                oldRow: oldRow,
                newRow: newRow,
                chunkID: locator.chunkID,
                offset: locator.offset
            ))
        }

        for replacement in replacements where mode == .windowed && replacement.newRow.bufLine != replacement.oldRow.bufLine {
            if replacement.index > 0,
               let previous = finalRows[replacement.index - 1] ?? row(at: replacement.index - 1),
               previous.bufLine > replacement.newRow.bufLine {
                throw ResidentRowStoreError.unsortedBufferLine(
                    previous: previous.bufLine, next: replacement.newRow.bufLine
                )
            }
            if replacement.index + 1 < count,
               let following = finalRows[replacement.index + 1] ?? row(at: replacement.index + 1),
               replacement.newRow.bufLine > following.bufLine {
                throw ResidentRowStoreError.unsortedBufferLine(
                    previous: replacement.newRow.bufLine, next: following.bufLine
                )
            }
        }
        return replacements
    }

    /// Publishes only immutable path copies. Chunk IDs remain stable, so each
    /// durable locator needs one radix update and no neighboring row is reindexed.
    private mutating func applyInPlaceReplacements(_ replacements: [InPlaceReplacement]) {
        ensureUniqueStorage()
        for replacement in replacements {
            storage.root = Self.replacingRow(
                storage.root, at: replacement.index, with: replacement.newRow
            )
            storage.locators.set(
                Locator(
                    chunkID: replacement.chunkID,
                    offset: replacement.offset,
                    row: replacement.newRow
                ),
                for: replacement.newRow.rowId,
                copiedNodes: &storage.counters.locatorNodesCopied
            )
        }
        storage.counters.rowsVisited += replacements.count * 2
        storage.counters.chunksTouched += replacements.count
        storage.counters.splices += replacements.count
        storage.counters.changedRowsValidated += replacements.count
    }

    private mutating func ensureUniqueStorage() {
        if !isKnownUniquelyReferenced(&storage) { storage = storage.copy() }
    }

    private mutating func makeChunks(_ rows: [GUIVisualRow]) -> [Chunk] {
        guard !rows.isEmpty else { return [] }
        let chunkTotal = (rows.count + Self.chunkCapacity - 1) / Self.chunkCapacity
        let base = rows.count / chunkTotal
        let extra = rows.count % chunkTotal
        var chunks: [Chunk] = []
        chunks.reserveCapacity(chunkTotal)
        var offset = 0
        for chunkIndex in 0..<chunkTotal {
            let size = base + (chunkIndex < extra ? 1 : 0)
            let id = storage.nextChunkID
            storage.nextChunkID &+= 1
            chunks.append(Chunk(id: id, rows: Array(rows[offset..<(offset + size)])))
            offset += size
        }
        return chunks
    }

    /// Replaces the locator index for a complete store in one bulk pass that creates each radix node once, instead of one persistent path copy per row.
    private mutating func rebuildLocators(_ chunks: [Chunk]) {
        var rowTotal = 0
        for chunk in chunks { rowTotal += chunk.rows.count }
        var entries: [LocatorEntry] = []
        entries.reserveCapacity(rowTotal)
        for (chunkIndex, chunk) in chunks.enumerated() {
            for (offset, row) in chunk.rows.enumerated() {
                entries.append(LocatorEntry(rowID: row.rowId, chunkIndex: chunkIndex, offset: offset))
            }
        }
        var createdNodes = 0
        storage.locators = LocatorTable(building: entries, in: chunks, createdNodes: &createdNodes)
        storage.counters.locatorNodesCopied += createdNodes
    }

    private mutating func indexChunks(_ chunks: [Chunk]) {
        for chunk in chunks {
            for (offset, row) in chunk.rows.enumerated() {
                storage.locators.set(
                    Locator(chunkID: chunk.id, offset: offset, row: row),
                    for: row.rowId,
                    copiedNodes: &storage.counters.locatorNodesCopied
                )
            }
        }
    }

    private mutating func recordSplice(oldRows: Int, newRows: Int, changedRows: Int,
                                       oldChunks: Int, newChunks: Int) {
        storage.counters.rowsVisited += oldRows + newRows
        storage.counters.changedRowsValidated += changedRows
        storage.counters.chunksTouched += max(oldChunks, newChunks)
        storage.counters.splices += 1
    }

    private func chunkLocation(forRowIndex index: Int) -> (rank: Int, offset: Int)? {
        guard index >= 0, index < count else { return nil }
        var node = storage.root
        var remaining = index
        var rankBase = 0
        while let current = node {
            let leftRows = current.left?.rowCount ?? 0
            let leftChunks = current.left?.chunkCount ?? 0
            if remaining < leftRows {
                node = current.left
            } else if remaining < leftRows + current.chunk.rows.count {
                return (rankBase + leftChunks, remaining - leftRows)
            } else {
                remaining -= leftRows + current.chunk.rows.count
                rankBase += leftChunks + 1
                node = current.right
            }
        }
        return nil
    }

    private func rowPrefix(beforeChunk rank: Int) -> Int {
        let (left, _) = Self.splitByChunk(storage.root, count: rank)
        return left?.rowCount ?? 0
    }

    private func rowsForChunks(_ ranks: ClosedRange<Int>) -> [GUIVisualRow] {
        let (_, remainder) = Self.splitByChunk(storage.root, count: ranks.lowerBound)
        let (selected, _) = Self.splitByChunk(remainder, count: ranks.count)
        return Self.flattenChunks(selected).flatMap(\.rows)
    }

    private func weight(
        in range: Range<Int>
    ) throws -> (weight: FrameResourceWeight, rowsVisited: Int) {
        guard range.lowerBound >= 0, range.upperBound <= count else {
            throw ResidentRowStoreError.invalidRange(
                index: range.lowerBound, removeCount: range.count, rowCount: count
            )
        }
        var rowsVisited = 0
        let result = try Self.weight(
            in: storage.root, nodeStart: 0, range: range, rowsVisited: &rowsVisited
        )
        return (result, rowsVisited)
    }

    private static func weight(
        in node: Node?, nodeStart: Int, range: Range<Int>, rowsVisited: inout Int
    ) throws -> FrameResourceWeight {
        guard let node, !range.isEmpty else { return FrameResourceWeight() }
        let nodeEnd = nodeStart + node.rowCount
        if range.lowerBound <= nodeStart, range.upperBound >= nodeEnd {
            return node.resourceWeight
        }

        let leftCount = node.left?.rowCount ?? 0
        let chunkStart = nodeStart + leftCount
        let chunkEnd = chunkStart + node.chunk.rows.count
        var result = FrameResourceWeight()

        if range.lowerBound < chunkStart {
            result = try result.adding(try weight(
                in: node.left, nodeStart: nodeStart,
                range: range, rowsVisited: &rowsVisited
            ))
        }

        let overlapStart = max(range.lowerBound, chunkStart)
        let overlapEnd = min(range.upperBound, chunkEnd)
        if overlapStart < overlapEnd {
            rowsVisited += overlapEnd - overlapStart
            for row in node.chunk.rows[(overlapStart - chunkStart)..<(overlapEnd - chunkStart)] {
                result = try result.adding(weight(of: row))
            }
        }

        if range.upperBound > chunkEnd {
            result = try result.adding(try weight(
                in: node.right, nodeStart: chunkEnd,
                range: range, rowsVisited: &rowsVisited
            ))
        }
        return result
    }

    static func weight(of row: GUIVisualRow) -> FrameResourceWeight {
        FrameResourceWeight(
            ownedUTF8Bytes: row.text.utf8.count,
            arrayEntries: row.spans.count,
            rows: 1,
            spans: row.spans.count,
            locatorEntries: 1
        )
    }

    static func weight(of rows: [GUIVisualRow]) throws -> FrameResourceWeight {
        try rows.reduce(into: FrameResourceWeight()) { result, row in
            result = try result.adding(weight(of: row))
        }
    }

    private static func validate(
        _ weight: FrameResourceWeight, limit: FrameResourceWeight?
    ) throws {
        guard let limit, let dimension = weight.firstExceeded(limit: limit) else { return }
        throw FrameResourceError.limitExceeded(
            dimension: dimension, used: 0, requested: weight.value(dimension),
            limit: limit.value(dimension)
        )
    }

    private static func rowIDsStrictlyAscending(_ rows: [GUIVisualRow]) -> Bool {
        var index = 1
        while index < rows.count {
            if rows[index - 1].rowId >= rows[index].rowId { return false }
            index += 1
        }
        return true
    }

    private static func validateRows(
        _ rows: [GUIVisualRow], mode: ResidentRowStoreMode
    ) throws {
        // Strictly ascending row IDs cannot repeat, so a decoded keyframe in ID order skips hashing.
        let idsAscending = rowIDsStrictlyAscending(rows)
        var ids = Set<UInt64>()
        var previousBufferLine: UInt32?
        for row in rows {
            if !idsAscending, !ids.insert(row.rowId).inserted {
                throw ResidentRowStoreError.duplicateRowID(row.rowId)
            }
            if mode == .resident, row.rowType == .wrapContinuation {
                throw ResidentRowStoreError.wrapContinuationInUnwrappedStore(rowID: row.rowId)
            }
            if mode == .resident, case .foldStart(let sourceLines) = row.kind, sourceLines != 1 {
                throw ResidentRowStoreError.foldHeaderSpansLinesInUnwrappedStore(rowID: row.rowId)
            }
            if mode == .windowed, let previousBufferLine, previousBufferLine > row.bufLine {
                throw ResidentRowStoreError.unsortedBufferLine(previous: previousBufferLine, next: row.bufLine)
            }
            previousBufferLine = row.bufLine
        }
    }

    /// The row carrying its current source line, given the cursor just before it. An invalid frame may sum past `UInt32.max`; it clamps here and final validation rejects it.
    private static func placed(_ row: GUIVisualRow, at cursor: SourceLineCursor) -> GUIVisualRow {
        row.placed(atBufferLine: UInt32(clamping: cursor.line(of: row)))
    }

    private static func priority(for id: UInt64) -> UInt64 {
        var value = id &+ 0x9E37_79B9_7F4A_7C15
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    private static func merge(_ left: Node?, _ right: Node?) -> Node? {
        guard let left else { return right }
        guard let right else { return left }
        if left.priority >= right.priority {
            return Node(chunk: left.chunk, left: left.left, right: merge(left.right, right))
        }
        return Node(chunk: right.chunk, left: merge(left, right.left), right: right.right)
    }

    private static func splitByChunk(_ node: Node?, count: Int) -> (Node?, Node?) {
        guard let node else { return (nil, nil) }
        let leftCount = node.left?.chunkCount ?? 0
        if count <= leftCount {
            let (left, middle) = splitByChunk(node.left, count: count)
            return (left, Node(chunk: node.chunk, left: middle, right: node.right))
        }
        let (middle, right) = splitByChunk(node.right, count: count - leftCount - 1)
        return (Node(chunk: node.chunk, left: node.left, right: middle), right)
    }

    private static func buildTree(_ chunks: [Chunk]) -> Node? {
        chunks.reduce(nil as Node?) { merge($0, Node(chunk: $1)) }
    }

    private static func replacingRow(_ node: Node?, at index: Int, with row: GUIVisualRow) -> Node? {
        guard let node else { return nil }
        let leftCount = node.left?.rowCount ?? 0
        if index < leftCount {
            return Node(
                chunk: node.chunk,
                left: replacingRow(node.left, at: index, with: row),
                right: node.right
            )
        }
        let localIndex = index - leftCount
        if localIndex < node.chunk.rows.count {
            var rows = node.chunk.rows
            rows[localIndex] = row
            return Node(
                chunk: Chunk(id: node.chunk.id, rows: rows),
                left: node.left,
                right: node.right
            )
        }
        return Node(
            chunk: node.chunk,
            left: node.left,
            right: replacingRow(
                node.right, at: localIndex - node.chunk.rows.count, with: row
            )
        )
    }

    private static func flattenChunks(_ node: Node?) -> [Chunk] {
        guard let node else { return [] }
        return flattenChunks(node.left) + [node.chunk] + flattenChunks(node.right)
    }

    private static func lowerBound(node: Node?, bufferLine: UInt32, base: Int) -> Int? {
        guard let node, node.maxBufferLine >= bufferLine else { return nil }
        if let left = node.left, left.maxBufferLine >= bufferLine {
            return lowerBound(node: left, bufferLine: bufferLine, base: base)
        }
        let chunkBase = base + (node.left?.rowCount ?? 0)
        if node.chunk.maxBufferLine >= bufferLine {
            var low = 0
            var high = node.chunk.rows.count
            while low < high {
                let middle = (low + high) / 2
                if node.chunk.rows[middle].bufLine < bufferLine { low = middle + 1 } else { high = middle }
            }
            if low < node.chunk.rows.count { return chunkBase + low }
        }
        return lowerBound(
            node: node.right,
            bufferLine: bufferLine,
            base: chunkBase + node.chunk.rows.count
        )
    }

    private func collect(_ node: Node?, nodeStart: Int, cursorBeforeNode: SourceLineCursor, range: Range<Int>,
                         rows: inout [GUIVisualRow], touched: inout Int) {
        guard let node, !range.isEmpty else { return }
        let leftCount = node.left?.rowCount ?? 0
        let chunkStart = nodeStart + leftCount
        let chunkEnd = chunkStart + node.chunk.rows.count
        var cursorBeforeChunk = cursorBeforeNode
        if let left = node.left { cursorBeforeChunk.advance(past: left.sourceLines) }
        if range.lowerBound < chunkStart {
            collect(node.left, nodeStart: nodeStart, cursorBeforeNode: cursorBeforeNode, range: range, rows: &rows, touched: &touched)
        }
        let overlapStart = max(range.lowerBound, chunkStart)
        let overlapEnd = min(range.upperBound, chunkEnd)
        if overlapStart < overlapEnd {
            touched += 1
            let offsets = (overlapStart - chunkStart)..<(overlapEnd - chunkStart)
            if mode.isResident {
                var cursor = cursorBeforeChunk
                for row in node.chunk.rows[..<offsets.lowerBound] { cursor.advance(past: row) }
                for row in node.chunk.rows[offsets] {
                    rows.append(Self.placed(row, at: cursor))
                    cursor.advance(past: row)
                }
            } else {
                rows.append(contentsOf: node.chunk.rows[offsets])
            }
        }
        if range.upperBound > chunkEnd {
            var cursorAfterChunk = cursorBeforeChunk
            cursorAfterChunk.advance(past: node.chunk.sourceLines)
            collect(node.right, nodeStart: chunkEnd, cursorBeforeNode: cursorAfterChunk, range: range, rows: &rows, touched: &touched)
        }
    }
}
