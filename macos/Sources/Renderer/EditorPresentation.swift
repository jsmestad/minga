import Foundation
import MingaProtocol
import MingaUI

/// Frontend-local transform captured with the Metal draw that produced a visible editor frame.
struct EditorLocalPresentationTransform: Sendable, Equatable {
    let windowId: UInt16
    let offset: CGPoint
}

// MARK: - Fold motion

/// One frame of a fold opening or closing, as the renderer places one window's rows.
///
/// The renderer draws `content`: the committed content with the moving fold's first `bodyRows` rows shown. Rows above the fold and its header stay put. The fold's rows sit under the header at their open places and show only inside the gap, the open part of the fold. The rows after them follow the gap's bottom edge.
struct FoldMotionFrame: Sendable {
    let windowId: UInt16
    /// The rows to draw: the committed content with the moving fold's first `bodyRows` rows shown.
    let content: GUIWindowContent
    /// Presentation row of the fold header in `content`.
    let headerRow: Int
    /// Fold rows `content` shows below the header: the fold's rows, at most the rows below the header in the viewport.
    let bodyRows: Int
    /// Fold rows the committed content shows below the header: all of them when the fold opened, none when it closed.
    let committedBodyRows: Int
    /// Height of the gap in rows, from 0 (closed) to `bodyRows` (open).
    let gapRows: Float
    /// The closed fold's header row, whose capsule and closing word fade.
    let closedHeader: GUIVisualRow
    /// Opacity of the capsule, its ellipsis, the closer and the count: 1 closed, 0 open.
    let capsuleOpacity: Float
    /// Size of the capsule and its ellipsis against their full size: 1 closed, 0.6 open.
    let capsuleScale: Float
    /// Share of its cells the capsule and the unpainted cell on each side of it still take: 1 closed, 0 open.
    /// The closer and the count follow the capsule's right edge, so the tail closes up toward the line's text.
    let capsuleWidth: Float
    /// How far the gutter mark has turned from ▸ (0) to ▾ (1).
    let markTurn: Float

    /// The gutter mark's turn in radians, clockwise from ▸: 0 closed, a quarter turn open.
    var markAngle: Float { Self.markAngle(turn: markTurn) }

    /// The mark's angle in radians for `turn`, its share of the quarter turn from ▸ (0) to ▾ (1). The resting marks use it
    /// too, so a mark at rest and a mark at either end of a motion draw the same angle.
    static func markAngle(turn: Float) -> Float { turn * .pi / 2 }

    /// Whether `row` is one of the fold's rows, which show only inside the gap.
    func isBodyRow(_ row: Int) -> Bool {
        row > headerRow && row <= headerRow + bodyRows
    }

    /// Rows that `row` moves from its place in `content`: the rows after the fold's rows follow the gap's bottom edge.
    func shiftRows(row: Int) -> Float {
        row > headerRow + bodyRows ? gapRows - Float(bodyRows) : 0
    }

    /// Pixels that `row` moves from its place in `content`.
    func shiftPx(row: Int, pitchPx: Float) -> Float {
        shiftRows(row: row) * pitchPx
    }

    /// The lowest y a part of `row` may reach: the gap's bottom for a fold row, otherwise `paneBottom`.
    func clipBottomPx(row: Int, originPx: Float, pitchPx: Float, paneBottom: Float) -> Float {
        guard isBodyRow(row) else { return paneBottom }
        return min(paneBottom, originPx + (Float(headerRow + 1) + gapRows) * pitchPx)
    }

    /// Pixels from the top of `row` to the gap's bottom edge, or nil when `row` is not one of the fold's rows. Anything drawn on a fold row stops there.
    func gapBottomBelowRowTopPx(row: Int, pitchPx: Float) -> Float? {
        guard isBodyRow(row) else { return nil }
        return (Float(headerRow + 1) + gapRows - Float(row)) * pitchPx
    }

    /// The row of the committed content that `row` of `content` is, or nil for a fold row the committed content hides.
    func committedRow(_ row: Int) -> Int? {
        if row <= headerRow { return row }
        if isBodyRow(row) { return committedBodyRows > 0 ? row : nil }
        return row - bodyRows + committedBodyRows
    }

    /// Pixels from where `row` draws now to where the committed layout places it, or nil for a fold row the committed layout hides.
    func committedShiftPx(row: Int, pitchPx: Float) -> Float? {
        committedRow(row).map { Float($0 - row) * pitchPx - shiftPx(row: row, pitchPx: pitchPx) }
    }
}

/// A cubic Bézier timing curve from (0, 0) to (1, 1), as CSS `cubic-bezier(x1, y1, x2, y2)` defines it.
struct CubicBezierEasing: Sendable, Equatable {
    let x1: Double, y1: Double, x2: Double, y2: Double

    /// CSS `ease-out`: `cubic-bezier(0, 0, 0.58, 1)`.
    static let cssEaseOut = CubicBezierEasing(x1: 0, y1: 0, x2: 0.58, y2: 1)

    /// The curve's height where its x is `t`, for `t` from 0 to 1; values outside clamp to the ends.
    ///
    /// The curve is a function of its parameter, not of x, so this first finds the parameter whose x is `t`. Both control x values lie in [0, 1], so x rises with the parameter and bisection always converges. Newton's method would not: `cssEaseOut`'s slope in x is 0 at the start.
    func value(at t: Double) -> Double {
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        var low = 0.0, high = 1.0
        // 40 halvings place the parameter within 1e-12, far below one frame's step.
        for _ in 0..<40 {
            let mid = (low + high) / 2
            if Self.coordinate(mid, x1, x2) < t { low = mid } else { high = mid }
        }
        return Self.coordinate((low + high) / 2, y1, y2)
    }

    /// One coordinate of the curve at parameter `s`, from its two control values; the end points are 0 and 1.
    private static func coordinate(_ s: Double, _ c1: Double, _ c2: Double) -> Double {
        let r = 1 - s
        return 3 * r * r * s * c1 + 3 * r * s * s * c2 + s * s * s
    }
}

/// A fold opening or closing in one window: 160 ms on CSS `ease-out`, the curve of the approved mock-up.
///
/// A frontend-local presentation: the committed content is already final, this only decides where its rows draw for a moment. Any newer content for the window, scroll or resize ends it at its final state; a pointer press ends it after acting on the row the frame on screen drew under it. `frame(at:)` is a pure function of time.
struct FoldTransition: Sendable {
    /// How long a fold takes to open or close.
    static let duration: CFTimeInterval = 0.160
    /// Capsule size when the fold is open, against its closed size.
    static let openCapsuleScale: Float = 0.6

    let windowId: UInt16
    let startTime: CFTimeInterval
    /// Whether the fold opens; false when it closes.
    let opens: Bool
    /// Identity of the committed content the transition ends on.
    let targetIdentity: UUID
    /// The committed content with the moving fold's first `bodyRows` rows shown.
    let content: GUIWindowContent
    let headerRow: Int
    let bodyRows: Int
    let committedBodyRows: Int
    let closedHeader: GUIVisualRow

    /// Elapsed share of the duration at `now`, from 0 to 1.
    func progress(at now: CFTimeInterval) -> Double {
        min(max((now - startTime) / Self.duration, 0), 1)
    }

    /// Whether the transition has reached its final state at `now`.
    func isFinished(at now: CFTimeInterval) -> Bool {
        progress(at: now) >= 1
    }

    /// Whether `content` is still the content the transition ends on.
    func continues(with content: GUIWindowContent?) -> Bool {
        content?.renderIdentity == targetIdentity
    }

    /// The one curve the slide, the fades, the capsule's shrink and the mark's turn share.
    static let easing = CubicBezierEasing.cssEaseOut

    /// The frame to draw at `now`.
    func frame(at now: CFTimeInterval) -> FoldMotionFrame {
        let eased = Self.easing.value(at: progress(at: now))
        let openness = Float(opens ? eased : 1 - eased)
        return FoldMotionFrame(
            windowId: windowId, content: content, headerRow: headerRow, bodyRows: bodyRows,
            committedBodyRows: committedBodyRows, gapRows: Float(bodyRows) * openness, closedHeader: closedHeader,
            capsuleOpacity: 1 - openness,
            capsuleScale: Self.openCapsuleScale + (1 - Self.openCapsuleScale) * (1 - openness),
            capsuleWidth: 1 - openness,
            markTurn: openness
        )
    }

    /// The transition from `previous` to `next`, or nil when the change must show at once.
    ///
    /// It animates only when exactly one fold opened or closed in an A2 row splice that kept the epoch, the layout and the scroll position, with the fold's header in the viewport, no local scroll in the window, and Reduce Motion off.
    static func begin(
        from previous: GUIWindowContent, to next: GUIWindowContent, at now: CFTimeInterval,
        localMotion: Bool, reduceMotion: Bool
    ) -> FoldTransition? {
        guard !reduceMotion, !localMotion, sameScrollPosition(previous, next),
              let change = changedFold(from: previous, to: next) else { return nil }
        let header = change.range.lowerBound - 1
        guard sameAnchorRow(previous, next, header: header),
              let viewportRows = next.paneGeometry.map({ Int($0.textRect.height) }),
              let headerRank = next.hiddenRows.visibleRank(ofStoreIndex: header) else { return nil }
        let headerRow = headerRank - next.presentationRowOrigin
        guard (0..<viewportRows).contains(headerRow),
              let closedHeader = (change.opens ? previous : next).rowStore.row(at: header),
              closedHeader.rowType == .foldStart else { return nil }
        let bodyRows = min(change.range.count, viewportRows - headerRow - 1)
        // Only the fold's first rows can show; the rest stay hidden, so a long fold costs what a short one does.
        let presented = next.hiddenRows.replacing(
            change.range, with: (change.range.lowerBound + bodyRows)..<change.range.upperBound
        )
        return FoldTransition(
            windowId: next.windowId, startTime: now, opens: change.opens, targetIdentity: next.renderIdentity,
            content: next.presenting(hiddenRows: presented), headerRow: headerRow, bodyRows: bodyRows,
            committedBodyRows: change.opens ? change.range.count : 0, closedHeader: closedHeader
        )
    }

    /// Whether `next` is an A2 row splice of `previous` that kept the epoch, the layout, the horizontal scroll and the scroll sequence.
    private static func sameScrollPosition(_ previous: GUIWindowContent, _ next: GUIWindowContent) -> Bool {
        guard next.windowId == previous.windowId, next.rowsUpdate == .splices,
              previous.rowStore.mode == .resident, next.rowStore.mode == .resident,
              next.contentEpoch == previous.contentEpoch, next.scrollLeft == 0, previous.scrollLeft == 0,
              let before = previous.scrollPresentation, let after = next.scrollPresentation else { return false }
        return before.layoutGeneration == after.layoutGeneration && before.scrollSeq == after.scrollSeq
    }

    /// The one fold that opened or closed between the two contents, with its store rows, or nil when none or several did.
    ///
    /// A fold is known by its first hidden row's identity and its size, so an edit above a fold, which only moves its store indices, changes nothing. The fold's rows must sit at the same store indices in both stores.
    static func changedFold(from previous: GUIWindowContent, to next: GUIWindowContent) -> (range: Range<Int>, opens: Bool)? {
        let before = previous.hiddenRows.storeRanges, after = next.hiddenRows.storeRanges
        guard abs(before.count - after.count) == 1 else { return nil }
        let beforeFolds = foldKeys(before, in: previous), afterFolds = foldKeys(after, in: next)
        let opened = beforeFolds.filter { afterFolds[$0.key] == nil }
        let closed = afterFolds.filter { beforeFolds[$0.key] == nil }
        let change: (range: Range<Int>, opens: Bool)
        if opened.count == 1, closed.isEmpty, let fold = opened.first {
            change = (fold.value, true)
        } else if closed.count == 1, opened.isEmpty, let fold = closed.first {
            change = (fold.value, false)
        } else {
            return nil
        }
        let firstRow = change.range.lowerBound
        guard let beforeRow = previous.rowStore.row(at: firstRow), let afterRow = next.rowStore.row(at: firstRow),
              beforeRow.rowId == afterRow.rowId else { return nil }
        return change
    }

    /// A fold's identity: its first hidden row and how many rows it hides.
    private struct FoldKey: Hashable {
        let firstRowId: UInt64
        let rowCount: Int
    }

    /// Each hidden range of `content` by its fold identity.
    private static func foldKeys(_ ranges: [Range<Int>], in content: GUIWindowContent) -> [FoldKey: Range<Int>] {
        var keys: [FoldKey: Range<Int>] = [:]
        for range in ranges {
            guard let row = content.rowStore.row(at: range.lowerBound) else { continue }
            keys[FoldKey(firstRowId: row.rowId, rowCount: range.count)] = range
        }
        return keys
    }

    /// Whether both contents anchor their top on the same row. The fold header's row is replaced when a fold opens or closes, so an anchor on the header counts as the same row.
    private static func sameAnchorRow(_ previous: GUIWindowContent, _ next: GUIWindowContent, header: Int) -> Bool {
        guard let before = previous.scrollPresentation, let after = next.scrollPresentation,
              let beforeIndex = previous.residentStoreIndex(anchorLine: before.anchorTop, visualRowOffset: Int(before.anchorVisualRowOffset)),
              let afterIndex = next.residentStoreIndex(anchorLine: after.anchorTop, visualRowOffset: Int(after.anchorVisualRowOffset)) else {
            return false
        }
        if beforeIndex == header && afterIndex == header { return true }
        guard let beforeRow = previous.rowStore.row(at: beforeIndex), let afterRow = next.rowStore.row(at: afterIndex) else { return false }
        return beforeRow.rowId == afterRow.rowId
    }
}

/// One editor presentation known to have reached the display surface.
struct VisibleEditorPresentation: Sendable {
    let snapshot: CommittedEditorSnapshot
    let localTransform: EditorLocalPresentationTransform?
    var textLayout: PresentedTextLayout? = nil
    var geometry: PresentedEditorGeometry? = nil
}

/// Pointer geometry captured from the same draw as the visible text layout.
struct PresentedEditorGeometry: Sendable {
    struct ReviewHead: Sendable {
        let windowID: UInt16
        let gutterRevision: UInt64
        let kind: ReviewRibbonKind
        let unit: UInt64
        let sourceLine: UInt32
        let byteColumn: UInt32
    }

    struct RibbonMark: Sendable {
        let rect: CGRect
        let head: ReviewHead?
    }

    enum RibbonHit: Equatable {
        case mark
        case head(OutboundAction)
    }

    /// A closed fold's capsule, closing word and hidden-line count as the committed frame draws them, in view points, even while a fold is
    /// in motion. A header keeps its fold's closing word when the fold has one, and only a decoration fold, whose row has no line text, has a count.
    /// No click hit-tests them (the BEAM decides a capsule click from the row it sent); the storyboard's layout audit measures them
    /// (docs/design/anatomy.md, Folds).
    struct FoldSummary: Sendable, Equatable {
        /// The capsule's pill, clipped to the pane.
        let capsule: CGRect
        /// Whether this is a decoration fold's row, which starts with its capsule and is the only fold with a count.
        let decoration: Bool
        /// The closing word's cells over the full row height, clipped to the pane, or nil when the header has none.
        let closer: CGRect?
        /// The count's cells over the full row height, clipped to the pane, or nil when the header has none: only a
        /// decoration fold has a count.
        let count: CGRect?
        /// The header row's text and the display columns of its tail's parts, read only when a text is asked for.
        let rowText: String
        let capsuleColumns: Range<Int>
        let closerColumns: Range<Int>?
        let countColumns: Range<Int>?

        var capsuleText: String { CoreTextMetalRenderer.columnText(rowText, capsuleColumns) }
        var closerText: String? { closerColumns.map { CoreTextMetalRenderer.columnText(rowText, $0) } }
        var countText: String? { countColumns.map { CoreTextMetalRenderer.columnText(rowText, $0) } }
    }

    let cellSize: CGSize
    let caret: CGRect?
    let ribbonMarks: [RibbonMark]
    var foldSummaries: [FoldSummary] = []
    /// Every closed fold capsule this frame drew at rest, in view points. A capsule in motion is left out, because hover ends with the slide.
    var foldCapsules: [CGRect] = []

    /// The capsule under `point`, which takes the hover tint and the pointing hand, or nil.
    func foldCapsuleHit(at point: CGPoint) -> CGRect? {
        foldCapsules.last { $0.contains(point) }
    }

    func ribbonHit(at point: CGPoint) -> RibbonHit? {
        guard let mark = ribbonMarks.last(where: { $0.rect.contains(point) }) else { return nil }
        guard let head = mark.head else { return .mark }
        return .head(.reviewRibbonAct(
            windowID: head.windowID, gutterRevision: head.gutterRevision, kind: head.kind,
            unit: head.unit, sourceLine: head.sourceLine, byteColumn: head.byteColumn,
            screenRow: UInt16(clamping: Int(point.y / cellSize.height)),
            screenColumn: UInt16(clamping: Int(point.x / cellSize.width))
        ))
    }
}

/// Discardable app-layer allocation in the continuously mounted editor's coordinates.
struct AgentPromptPlacement: Equatable, Sendable {
    let rect: CGRect
    let maximumHeight: CGFloat

    func fit(cellWidth: CGFloat, rowPitch: CGFloat, generation: UInt64) -> OutboundAction? {
        guard cellWidth > 0, rowPitch > 0, rect.width.isFinite, maximumHeight.isFinite,
              rect.width >= cellWidth, maximumHeight >= rowPitch else { return nil }
        return .agentPromptFit(
            windowID: 65534, generation: generation,
            columns: UInt16(clamping: Int(floor(rect.width / cellWidth))),
            maxRows: UInt16(clamping: Int(floor(maximumHeight / rowPitch)))
        )
    }
}

/// One translation and clip captured for every draw pass and every geometry consumer.
struct AgentPromptPresentationTransform: Equatable, Sendable {
    let offset: CGPoint
    let clip: CGRect

    init(placement: AgentPromptPlacement, surface: PresentedWindowSurface, cellWidth: CGFloat, rowPitch: CGFloat) {
        offset = CGPoint(
            x: placement.rect.minX - CGFloat(surface.paneGeometry.textRect.col) * cellWidth,
            y: placement.rect.minY - CGFloat(surface.paneGeometry.textRect.row) * rowPitch
        )
        clip = placement.rect
    }
    /// The aperture expressed in committed source coordinates, before the GPU translation.
    /// A committed source origin can lie beyond a resized drawable while its
    /// frame is retained. Clip in source space before translating into the slot.
    var sourceClip: CGRect {
        clip.offsetBy(dx: -offset.x, dy: -offset.y)
    }

    func rect(_ source: CGRect) -> CGRect {
        source.offsetBy(dx: offset.x, dy: offset.y).intersection(clip)
    }
}

/// Immutable gutter state owned by one committed editor surface.
enum GutterPresentation: Sendable {
    case none
    case present(Wire.WindowGutter)

    var gutter: Wire.WindowGutter? {
        switch self {
        case .none: nil
        case .present(let gutter): gutter
        }
    }

    var isActive: Bool {
        switch self {
        case .none: false
        case .present(let gutter): gutter.isActive
        }
    }
}

/// Focused editor render metadata that no single window surface owns.
///
/// After AC6 (#2999) removed the editor-global cursor shape, active gutter
/// column, and split-separator geometry from mutable `FrameState`, this value is
/// their committed home inside `CommittedEditorSnapshot`. Production draw and
/// input read these only through the committed or visible snapshot; the next
/// transaction seeds from this value rather than a live `FrameState` mirror.
struct EditorSnapshotMetadata: Sendable {
    /// Editor-global cursor shape from `set_cursor_shape` (0x05).
    var cursorShape: CursorShape = .block
    /// Active window gutter column count (line-number + sign columns) used for
    /// gutter chrome padding and viewport-width derivation.
    var gutterCol: UInt16 = 0
    /// Split separator geometry from `gui_split_separators` (0x84).
    var splitBorderColor: UInt32 = 0
    var verticalSeparators: [Wire.VerticalSeparator] = []
    var horizontalSeparators: [Wire.HorizontalSeparator] = []
    /// Core-scoped identity and semantic revision for the exact active editor target in this frame.
    var presentationTarget: PresentationTarget?
    var textPresentations: [UInt16: UInt64] = [:]

    static let empty = EditorSnapshotMetadata()
}

/// Fixed editor chrome whose cell coordinates are independent of document scroll.
struct PresentedFileLabel {
    let identity: GUIFileIdentity
    let cells: GUICellRect

    func rect(cellWidth: CGFloat, rowPitch: CGFloat) -> CGRect {
        CGRect(x: CGFloat(cells.col) * cellWidth, y: CGFloat(cells.row) * rowPitch,
               width: CGFloat(cells.width) * cellWidth, height: CGFloat(cells.height) * rowPitch)
    }
}

/// One complete editor pane surface captured at transaction publication.
struct PresentedWindowSurface: Sendable {
    let review: Wire.TaskReviewDocument?
    let content: GUIWindowContent
    let residentSemantics: ResidentSemanticStore?
    let gutter: GutterPresentation
    let paneGeometry: GUIPaneGeometry
    let indentGuides: IndentGuideData?

    init(content: GUIWindowContent, review: Wire.TaskReviewDocument? = nil, residentSemantics: ResidentSemanticStore? = nil, gutter: GutterPresentation, paneGeometry: GUIPaneGeometry, indentGuides: IndentGuideData?) {
        self.content = content; self.review = review; self.residentSemantics = residentSemantics; self.gutter = gutter; self.paneGeometry = paneGeometry; self.indentGuides = indentGuides
    }

    var windowId: UInt16 { content.windowId }

    var fileLabel: PresentedFileLabel? { Self.fileLabel(in: content, geometry: paneGeometry) }

    static func fileLabel(in content: GUIWindowContent, geometry: GUIPaneGeometry) -> PresentedFileLabel? {
        guard let identity = content.fileIdentity, identity.showsLabel,
              let region = geometry.hitRegions.first(where: {
                  $0.kind == .fileLabel && $0.windowId == content.windowId && $0.rect.height == 1 && $0.rect.width > 0
              }) else { return nil }
        return PresentedFileLabel(identity: identity, cells: region.rect)
    }

    /// Renderer compatibility projection for code that needs a concrete gutter geometry value.
    /// `.none` stays semantic in the snapshot; this value is derived only after freeze accepted explicit zero-width gutter geometry.
    var renderGutter: Wire.WindowGutter {
        switch gutter {
        case .present(let gutter):
            gutter
        case .none:
            Wire.WindowGutter(
                windowId: windowId,
                contentRow: paneGeometry.contentRect.row,
                contentCol: paneGeometry.contentRect.col,
                contentHeight: paneGeometry.contentRect.height,
                isActive: false,
                contentWidth: paneGeometry.contentRect.width,
                cursorLine: UInt32(content.cursorRow),
                lineNumberStyle: .absolute,
                lineNumberWidth: 0,
                signColWidth: 0,
                entries: []
            )
        }
    }

    /// Visible ranks of the committed viewport's rows. Read them with `content.presentedRows(visibleRanks:)`, which skips the rows closed folds hide.
    var visibleRanks: Range<Int> {
        let start = content.presentationRowOrigin
        let end = start + Int(paneGeometry.viewport.rows)
        return start..<max(min(end, content.presentationRowCount), start)
    }

    /// Resolves a gutter entry at a row-store index, including rows outside the committed viewport.
    func gutterEntry(atRowIndex rowIndex: Int) -> Wire.GutterEntry? {
        guard case .present(let gutter) = gutter else { return nil }
        guard let row = content.rowStore.row(at: rowIndex) else { return nil }
        return gutter.entries.entry(visualRow: row, rowIndex: rowIndex)
    }

    var cursorLineOffset: Int {
        Int(content.cursorRow) * Int(paneGeometry.viewport.cols) + Int(content.cursorCol)
    }
}

extension Wire.GutterEntries {
    /// Dense gutters follow their payload's visual rows. A resident gutter draws a line's entry only on the row that carries the line's count, never on continuations, virtual rows or block rows.
    func entry(visualRow row: GUIVisualRow, rowIndex: Int) -> Wire.GutterEntry? {
        guard residentIdentity != nil else { return entry(rowIndex: rowIndex) }
        guard row.sourceLineCount > 0 else { return nil }
        return entry(rowIndex: Int(row.bufLine))
    }
}

/// Complete semantic editor presentation captured once by Metal and input geometry consumers.
struct CommittedEditorSnapshot {
    let generation: UInt32
    let frameSeq: UInt32
    let frameState: FrameState
    let themeColors: ThemeColors?
    let surfaces: [PresentedWindowSurface]
    let activeWindowId: UInt16?
    /// Editor render metadata that no single window surface owns.
    let metadata: EditorSnapshotMetadata

    /// Active gutter column count. Derived from the active window's committed
    /// gutter, matching the value AC6 removed from mutable `FrameState`.
    var gutterCol: UInt16 { metadata.gutterCol }

    var activeSurface: PresentedWindowSurface? {
        if let activeWindowId, let surface = surface(for: activeWindowId) { return surface }
        if let active = surfaces.first(where: { $0.gutter.isActive }) { return active }
        if let focusedFileSurface { return focusedFileSurface }
        let cursorVisibleSurfaces = surfaces.filter(\.content.cursorVisible)
        if cursorVisibleSurfaces.count == 1 { return cursorVisibleSurfaces[0] }
        return surfaces.first
    }

    private var focusedFileSurface: PresentedWindowSurface? {
        surfaces.first { $0.content.fileIdentity?.isFocused == true }
    }

    var focusedFileIdentity: GUIFileIdentity? { focusedFileSurface?.content.fileIdentity }

    var windowReviews: [UInt16: Wire.TaskReviewDocument] {
        Dictionary(uniqueKeysWithValues: surfaces.compactMap { surface in surface.review.map { (surface.windowId, $0) } })
    }

    var windowContents: [UInt16: GUIWindowContent] {
        Dictionary(uniqueKeysWithValues: surfaces.map { ($0.windowId, $0.content) })
    }

    var windowGutters: [UInt16: Wire.WindowGutter] {
        Dictionary(uniqueKeysWithValues: surfaces.compactMap { surface in
            surface.gutter.gutter.map { (surface.windowId, $0) }
        })
    }

    var windowIndentGuides: [UInt16: IndentGuideData] {
        Dictionary(uniqueKeysWithValues: surfaces.compactMap { surface in
            surface.indentGuides.map { (surface.windowId, $0) }
        })
    }

    var windowResidentSemantics: [UInt16: ResidentSemanticStore] {
        Dictionary(uniqueKeysWithValues: surfaces.compactMap { surface in surface.residentSemantics.map { (surface.windowId, $0) } })
    }

    var windowIds: Set<UInt16> { Set(surfaces.map(\.windowId)) }

    func content(for windowId: UInt16) -> GUIWindowContent? {
        surfaces.first { $0.windowId == windowId }?.content
    }

    func surface(for windowId: UInt16) -> PresentedWindowSurface? {
        surfaces.first { $0.windowId == windowId }
    }

    static func make(
        generation: UInt32,
        frameSeq: UInt32,
        frameState: FrameState,
        themeColors: ThemeColors?,
        windowContents: [UInt16: GUIWindowContent],
        windowReviews: [UInt16: Wire.TaskReviewDocument] = [:],
        windowResidentSemantics: [UInt16: ResidentSemanticStore] = [:],
        windowGutters: [UInt16: Wire.WindowGutter],
        windowIndentGuides: [UInt16: IndentGuideData],
        metadata: EditorSnapshotMetadata = .empty
    ) -> Result<CommittedEditorSnapshot, PreparedFrameRejection> {
        let liveWindowIds = Set(windowContents.keys)
        if let orphanGutter = Set(windowGutters.keys).subtracting(liveWindowIds).min() {
            return .failure(.missingWindowReference(windowId: orphanGutter))
        }
        if let orphanGuides = Set(windowIndentGuides.keys).subtracting(liveWindowIds).min() {
            return .failure(.missingWindowReference(windowId: orphanGuides))
        }
        if let orphanSemantics = Set(windowResidentSemantics.keys).subtracting(liveWindowIds).min() { return .failure(.missingWindowReference(windowId: orphanSemantics)) }

        var surfaces: [PresentedWindowSurface] = []
        surfaces.reserveCapacity(windowContents.count)

        for content in windowContents.values.sorted(by: { $0.windowId < $1.windowId }) {
            guard let paneGeometry = content.paneGeometry else {
                return .failure(.missingWindowGeometry(windowId: content.windowId))
            }

            let gutterPresentation: GutterPresentation
            if let gutter = windowGutters[content.windowId] {
                guard gutter.contentRow == paneGeometry.contentRect.row,
                      gutter.contentCol == paneGeometry.contentRect.col,
                      gutter.contentHeight == paneGeometry.contentRect.height,
                      gutter.contentWidth == paneGeometry.contentRect.width,
                      gutter.lineNumberWidth == paneGeometry.gutterMetrics.lineNumberWidth,
                      gutter.signColWidth == paneGeometry.gutterMetrics.signColWidth else {
                    return .failure(.incompatibleWindowGeometry(windowId: content.windowId))
                }
                gutterPresentation = .present(gutter)
            } else if paneGeometry.gutterMetrics.lineNumberWidth == 0,
                      paneGeometry.gutterMetrics.signColWidth == 0,
                      !paneGeometry.hitRegions.contains(where: { $0.kind == .gutter || $0.kind == .foldControl }) {
                gutterPresentation = .none
            } else {
                return .failure(.missingWindowGutter(windowId: content.windowId))
            }

            surfaces.append(PresentedWindowSurface(
                content: content,
                review: windowReviews[content.windowId],
                residentSemantics: windowResidentSemantics[content.windowId],
                gutter: gutterPresentation,
                paneGeometry: paneGeometry,
                indentGuides: windowIndentGuides[content.windowId]
            ))
        }

        let activeGutters = windowGutters.values.filter(\.isActive)
        if activeGutters.count > 1 {
            return .failure(.invalidActiveWindow(windowId: activeGutters.sorted(by: { $0.windowId < $1.windowId })[1].windowId))
        }
        let activeWindowId = activeGutters.first?.windowId
        if let activeWindowId, !windowContents.keys.contains(activeWindowId) {
            return .failure(.invalidActiveWindow(windowId: activeWindowId))
        }

        return .success(CommittedEditorSnapshot(
            generation: generation,
            frameSeq: frameSeq,
            frameState: frameState,
            themeColors: themeColors,
            surfaces: surfaces,
            activeWindowId: activeWindowId,
            metadata: metadata
        ))
    }
}
