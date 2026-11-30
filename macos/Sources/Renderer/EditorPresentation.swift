import Foundation
import MingaProtocol
import MingaUI

/// Frontend-local transform captured with the Metal draw that produced a visible editor frame.
struct EditorLocalPresentationTransform: Sendable, Equatable {
    let windowId: UInt16
    let offset: CGPoint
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

    /// A closed fold's capsule and hidden-line count as drawn, in view points. Nothing hit-tests them (the BEAM decides
    /// a capsule click from the row it sent); the storyboard's layout audit measures them (docs/design/anatomy.md, Folds).
    struct FoldSummary: Sendable, Equatable {
        /// The capsule's pill, clipped to the pane.
        let capsule: CGRect
        /// The count's cells over the full row height, clipped to the pane.
        let count: CGRect
        /// The header row's text and the display columns of its capsule and count, read only when a text is asked for.
        let rowText: String
        let capsuleColumns: Range<Int>
        let countColumns: Range<Int>

        var capsuleText: String { text(capsuleColumns) }
        var countText: String { text(countColumns) }

        private func text(_ columns: Range<Int>) -> String {
            let map = GUIDisplayColumnMap(rowText)
            let utf16 = Array(rowText.utf16)
            let range = map.utf16Offset(at: columns.lowerBound)..<map.utf16Offset(at: columns.upperBound)
            return String(decoding: utf16[range], as: UTF16.self).trimmingCharacters(in: .whitespaces)
        }
    }

    let cellSize: CGSize
    let caret: CGRect?
    let ribbonMarks: [RibbonMark]
    var foldSummaries: [FoldSummary] = []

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

/// One complete editor pane surface captured at transaction publication.
struct PresentedWindowSurface: Sendable {
    let content: GUIWindowContent
    let residentSemantics: ResidentSemanticStore?
    let gutter: GutterPresentation
    let paneGeometry: GUIPaneGeometry
    let indentGuides: IndentGuideData?

    init(content: GUIWindowContent, residentSemantics: ResidentSemanticStore? = nil, gutter: GutterPresentation, paneGeometry: GUIPaneGeometry, indentGuides: IndentGuideData?) {
        self.content = content; self.residentSemantics = residentSemantics; self.gutter = gutter; self.paneGeometry = paneGeometry; self.indentGuides = indentGuides
    }

    var windowId: UInt16 { content.windowId }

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
        let cursorVisibleSurfaces = surfaces.filter(\.content.cursorVisible)
        if cursorVisibleSurfaces.count == 1 { return cursorVisibleSurfaces[0] }
        return surfaces.first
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
