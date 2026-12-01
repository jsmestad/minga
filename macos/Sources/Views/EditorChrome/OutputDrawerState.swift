import MingaProtocol
import Observation

/// The committed output offer and its matching resident rows. The BEAM owns filtering and selection.
@Observable
public final class OutputDrawerState {
    /// Presentation metadata is separate from row storage so a focus or selection update never copies rows.
    public struct Presentation: Equatable {
        public let offer: UInt64
        public let streamInstance: UInt32
        public let focused: Bool
        public let title: String
        public let levelMask: UInt8
        public let subsystemMask: UInt8
        public let query: String
        public let selectedID: UInt32
        public let follow: Bool
        public let heightPercent: UInt8
        public let anchorID: UInt32
        public let resumeGeneration: UInt32
        public let scrollSequence: UInt32

        fileprivate init(_ update: Wire.OutputDrawer) {
            offer = update.offer
            streamInstance = update.streamInstance
            focused = update.focused
            title = update.title
            levelMask = update.levelMask
            subsystemMask = update.subsystemMask
            query = update.query
            selectedID = update.selectedID
            follow = update.follow
            heightPercent = update.heightPercent
            anchorID = update.anchorID
            resumeGeneration = update.resumeGeneration
            scrollSequence = update.scrollSequence
        }

        func hasSameFilter(as other: Self) -> Bool {
            levelMask == other.levelMask && subsystemMask == other.subsystemMask && query == other.query
        }
    }

    public private(set) var presentation: Presentation?
    public private(set) var rows: ArraySlice<Wire.OutputDrawerRow> = []

    public init() {}

    /// Installs a replacement or prunes and appends a delta against the displayed offer and stream.
    public func update(_ update: Wire.OutputDrawer) {
        guard update.offer != 0, update.streamInstance != 0 else { hide(); return }
        let next = Presentation(update)
        if update.replaceRows {
            rows = update.rows[...]
        } else {
            guard let current = presentation,
                  current.offer == next.offer, current.streamInstance == next.streamInstance,
                  current.hasSameFilter(as: next) else { hide(); return }
            let retained = lowerBound(update.firstRetainedID)
            if retained != rows.startIndex {
                rows = rows[retained...]
                // Avoid shifting all retained rows on each eviction. Reclaim the dead prefix in bulk.
                if rows.isEmpty {
                    rows = []
                } else if rows.startIndex >= rows.count {
                    rows = Array(rows)[...]
                }
            }
            let lastID = rows.last?.id ?? 0
            if let newest = update.rows.last, newest.id > lastID {
                rows.append(contentsOf: update.rows.drop(while: { $0.id <= lastID }))
            }
        }
        if presentation != next { presentation = next }
    }

    /// A hidden drawer keeps neither its offer nor its rendered output.
    public func hide() {
        if presentation != nil { presentation = nil }
        if !rows.isEmpty { rows = [] }
    }

    /// Finds a row in the exact committed, already filtered list.
    public func row(id: UInt32) -> Wire.OutputDrawerRow? {
        let index = lowerBound(id)
        guard index != rows.endIndex, rows[index].id == id else { return nil }
        return rows[index]
    }

    /// Returns the next matching identity, or the last row if the anchor was beyond the new end.
    func clampedAnchor(_ id: UInt32) -> UInt32? {
        let index = lowerBound(id)
        return index == rows.endIndex ? rows.last?.id : rows[index].id
    }

    private func lowerBound(_ id: UInt32) -> Int {
        var low = rows.startIndex
        var high = rows.endIndex
        while low < high {
            let mid = low + (high - low) / 2
            if rows[mid].id < id { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
