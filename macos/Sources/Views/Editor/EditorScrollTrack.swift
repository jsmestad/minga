import CoreGraphics
import MingaProtocol

/// Pure geometry for the main editor's custom scroll track.
///
/// Shared by the renderer and pointer handling so the thumb travels in the same
/// coordinate space that a click or drag targets.
enum EditorScrollTrack {
    /// What a track position counts and how a drag reaches the BEAM.
    enum Coordinate: Equatable {
        /// Source lines of a windowed pane, sent as a scroll to that line.
        case logicalLine
        /// Visible ranks of an unwrapped resident store, sent as a scroll to the line of the row at that rank. A closed fold is one row: the rows it hides take no track.
        case residentRow
        /// Ranks of a wrapped resident store, sent as a scroll to that rank.
        case visualRank
    }

    /// The document extent, scrollable top range, and displayed position of one pane.
    struct Metrics: Equatable {
        let coordinate: Coordinate
        let totalRows: UInt32
        let visibleRows: UInt32
        let displayedTop: CGFloat
        let maxTop: UInt32
        let presentsLocally: Bool

        init(coordinate: Coordinate, totalRows: UInt32, visibleRows: UInt32, top: CGFloat,
             maxTop: UInt32, presentsLocally: Bool) {
            self.coordinate = coordinate
            self.totalRows = totalRows
            self.visibleRows = visibleRows
            self.displayedTop = min(max(top, 0), CGFloat(maxTop))
            self.maxTop = maxTop
            self.presentsLocally = presentsLocally
        }

        var canScroll: Bool { maxTop > 0 && totalRows > visibleRows }
    }

    /// Geometry of the rendered scrollbar thumb within the editor track.
    struct Thumb {
        /// Top-down Y position of the thumb within the track.
        let y: CGFloat

        /// Height of the thumb.
        let height: CGFloat

        /// Distance the thumb can travel from top to bottom.
        let travelHeight: CGFloat
    }

    /// Width of the scroll-indicator hit region along the view's right edge.
    /// Wider than the drawn indicator so it is easy to grab.
    static let hitWidth: CGFloat = 20.0

    /// Minimum thumb height in view points.
    static let minThumbHeight: CGFloat = 20.0

    /// Resolves scroll metrics from the active pane and the local transform used for this draw.
    static func metrics(
        surface: PresentedWindowSurface,
        localTransform: EditorLocalPresentationTransform?,
        rowPitch: CGFloat
    ) -> Metrics? {
        let viewport = surface.paneGeometry.viewport
        guard viewport.totalLines > 0, viewport.rows > 0, rowPitch > 0 else { return nil }
        let visibleRows = UInt32(viewport.rows)
        let localRows = localTransform.flatMap { transform in
            transform.windowId == surface.windowId ? transform.offset.y / rowPitch : nil
        } ?? 0
        let content = surface.content
        if let anchor = content.wrappedResidentAnchor, let maxTop = content.residentMaxTop {
            return Metrics(
                coordinate: .visualRank, totalRows: viewport.totalVisualRows, visibleRows: visibleRows,
                top: CGFloat(anchor) + localRows, maxTop: UInt32(maxTop), presentsLocally: true
            )
        }

        // A wrapped windowed payload has no absolute rank. A logical thumb would
        // claim a position and travel range that do not describe the displayed rows.
        let scroll = content.scrollPresentation
        guard scroll?.isWrapped != true, viewport.top != UInt32.max else { return nil }
        let resident = isUnwrappedResident(scroll, totalLines: viewport.totalLines)
        // An unwrapped resident store counts visible ranks, so a closed fold takes one row of the track.
        if content.rowStore.mode == .resident, let anchor = content.residentAnchorRank {
            let totalRows = UInt32(clamping: content.presentationRowCount)
            let maxTop = totalRows > visibleRows ? totalRows - (resident ? 1 : visibleRows) : 0
            return Metrics(
                coordinate: .residentRow, totalRows: totalRows, visibleRows: visibleRows,
                top: CGFloat(anchor) + localRows, maxTop: maxTop, presentsLocally: resident
            )
        }
        let maxTop = viewport.totalLines > visibleRows ? viewport.totalLines - (resident ? 1 : visibleRows) : 0
        return Metrics(
            coordinate: .logicalLine, totalRows: viewport.totalLines, visibleRows: visibleRows,
            top: CGFloat(viewport.top) + localRows, maxTop: maxTop, presentsLocally: resident
        )
    }

    /// Unwrapped resident panes cover the whole document, including the last logical line.
    static func isUnwrappedResident(_ scroll: GUIScrollPresentation?, totalLines: UInt32) -> Bool {
        guard let scroll, !scroll.isWrapped, totalLines > 0 else { return false }
        return scroll.overscanStartLine == 0 && scroll.overscanEndLine >= totalLines
    }

    /// One severity mark on the track: its top in view points and the most severe diagnostic it stands for.
    struct OverviewMark: Equatable {
        let y: CGFloat
        let severity: GUIDiagnosticSeverity
    }

    /// Everything placed overview marks depend on: the publication, the track's coordinate and size, the closed folds, and
    /// the exact rows that place a line. The rows are compared by tree version, because an edit that re-wraps lines can
    /// keep the row count, the content epoch and the layout generation while moving every rank after it.
    struct OverviewPlacementKey: Equatable {
        let windowId: UInt16
        let revision: UInt64
        let coordinate: Coordinate
        let totalRows: UInt32
        let viewHeight: CGFloat
        let hiddenRows: HiddenRowRanges
        let rowsVersion: AnyObject?

        init(windowId: UInt16, revision: UInt64, metrics: Metrics, viewHeight: CGFloat, content: GUIWindowContent) {
            self.windowId = windowId
            self.revision = revision
            coordinate = metrics.coordinate
            totalRows = metrics.totalRows
            self.viewHeight = viewHeight
            hiddenRows = content.hiddenRows
            rowsVersion = content.rowStore.version
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.windowId == rhs.windowId && lhs.revision == rhs.revision && lhs.coordinate == rhs.coordinate
                && lhs.totalRows == rhs.totalRows && lhs.viewHeight == rhs.viewHeight && lhs.hiddenRows == rhs.hiddenRows
                && lhs.rowsVersion === rhs.rowsVersion
        }
    }

    /// Height of one overview mark in view points. Marks closer than this share one mark, which keeps the most severe.
    static let overviewMarkHeight: CGFloat = 2.0

    /// The track position of a source line in the same coordinate as the thumb: the line itself for a windowed pane,
    /// the visible rank of the row that shows it in an unwrapped resident store (a closed fold's header for a line it
    /// hides), or the rank of its first row in a wrapped resident store. A line past the document's end, from a
    /// publication that predates an edit, takes the last line.
    static func trackPosition(ofSourceLine line: UInt32, in content: GUIWindowContent, metrics: Metrics) -> Int? {
        let lastLine = content.rowStore.mode.isResident ? max(content.rowStore.sourceLineCount - 1, 0) : Int.max
        let clamped = min(Int(line), lastLine)
        switch metrics.coordinate {
        case .logicalLine:
            return min(clamped, Int(metrics.totalRows) - 1)
        case .residentRow:
            guard let shown = content.shownCountRow(ofSourceLine: clamped) else { return nil }
            return content.hiddenRows.visibleRank(ofStoreIndex: shown.storeIndex)
        case .visualRank:
            return content.rowStore.group(containingSourceLine: clamped)?.firstRank
        }
    }

    /// Places the document's diagnostics on a track `viewHeight` tall, merging marks that would overlap.
    ///
    /// The whole document maps onto the whole track, so a mark sits where the thumb's top would be to show its line
    /// at the top of the window. `position` gives a source line's track position (see `trackPosition`).
    static func overviewMarks(
        _ overview: Wire.DiagnosticOverview,
        viewHeight: CGFloat,
        metrics: Metrics,
        position: (UInt32) -> Int?
    ) -> [OverviewMark] {
        guard metrics.totalRows > 0, viewHeight > overviewMarkHeight else { return [] }
        let buckets = Int(viewHeight / overviewMarkHeight)
        var severest = [UInt8](repeating: UInt8.max, count: buckets)
        for mark in overview.marks {
            guard let rank = position(mark.line) else { continue }
            let fraction = min(max(CGFloat(rank) / CGFloat(metrics.totalRows), 0), 1)
            let bucket = min(Int(fraction * CGFloat(buckets)), buckets - 1)
            severest[bucket] = min(severest[bucket], mark.severity.rawValue)
        }
        return severest.enumerated().compactMap { bucket, raw in
            GUIDiagnosticSeverity(rawValue: raw).map {
                OverviewMark(y: CGFloat(bucket) * overviewMarkHeight, severity: $0)
            }
        }
    }

    /// Returns true when the editor should intercept a right-edge click for these metrics.
    static func shouldCaptureTrackClick(
        metrics: Metrics,
        scrollIndicatorAlpha: Float,
        alwaysShowScrollbar: Bool
    ) -> Bool {
        guard metrics.canScroll else { return false }
        return alwaysShowScrollbar || scrollIndicatorAlpha > 0
    }

    /// Computes thumb geometry from the same metrics used by renderer and pointer handling.
    static func thumb(
        viewHeight: CGFloat,
        metrics: Metrics
    ) -> Thumb? {
        guard metrics.canScroll, viewHeight > 0 else { return nil }
        let proportion = CGFloat(metrics.visibleRows) / CGFloat(metrics.totalRows)
        let thumbHeight = min(viewHeight, max(proportion * viewHeight, minThumbHeight))
        let travelHeight = viewHeight - thumbHeight
        let y = metrics.displayedTop / CGFloat(metrics.maxTop) * travelHeight
        return Thumb(y: y, height: thumbHeight, travelHeight: travelHeight)
    }

    /// Whether a point falls within the scroll-track hit region of a view whose
    /// width is `viewWidth`.
    static func isInTrack(x: CGFloat, viewWidth: CGFloat) -> Bool {
        let trackX = viewWidth - hitWidth
        return x >= trackX && x <= viewWidth
    }

    /// Returns the pointer offset inside the current thumb when the pointer is grabbing the thumb.
    static func dragOffset(forY y: CGFloat, thumb: Thumb) -> CGFloat? {
        guard y >= thumb.y, y <= thumb.y + thumb.height else { return nil }
        return y - thumb.y
    }

    /// Maps a grabbed thumb's pointer position back to its absolute line or visual rank.
    static func target(forDraggedY y: CGFloat, dragOffset: CGFloat, viewHeight: CGFloat, metrics: Metrics) -> UInt32 {
        guard let thumb = thumb(viewHeight: viewHeight, metrics: metrics), thumb.travelHeight > 0 else { return 0 }
        let fraction = min(max((y - dragOffset) / thumb.travelHeight, 0), 1)
        let position = fraction * CGFloat(metrics.maxTop)
        // Invert the displayed visual rank even if floating-point arithmetic leaves
        // the result infinitesimally below an integer.
        return UInt32(metrics.coordinate == .visualRank ? position.rounded() : position)
    }

    /// Maps a top-down track click to the absolute line or rank in the same scroll range.
    static func target(forY y: CGFloat, viewHeight: CGFloat, metrics: Metrics) -> UInt32 {
        guard metrics.canScroll, viewHeight > 0 else { return 0 }
        let position = min(max(y / viewHeight, 0), 1) * CGFloat(metrics.maxTop)
        return UInt32(metrics.coordinate == .visualRank ? position.rounded() : position)
    }
}
