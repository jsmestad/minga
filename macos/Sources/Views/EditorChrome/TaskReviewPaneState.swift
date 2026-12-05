import AppKit
import MingaProtocol
import Observation

/// The rich projection and the immutable logical row store from the same frame.
public struct TaskReviewPane: Identifiable, Equatable {
    public let document: Wire.TaskReviewDocument
    public let content: GUIWindowContent
    private let residentCursor: GUIResidentCursor?
    /// Resolve the actual committed cursor against the same ranks as the body rows.
    var cursorViewportRow: Int? {
        if let cursor = residentCursor {
            guard cursor.eligible,
                  let rank = content.hiddenRows.visibleRank(ofStoreIndex: Int(cursor.row)),
                  rank >= content.presentationRowOrigin else { return nil }
            return rank - content.presentationRowOrigin
        }
        return content.cursorVisible ? Int(content.cursorRow) : nil
    }
    var cursorColumn: Int { Int(residentCursor?.col ?? content.cursorCol) }
    public var id: UInt16 { document.windowID }
    public var selectedFileID: String? {
        if let selected = document.selectedFileID { return selected }
        guard let cursorRow = cursorViewportRow,
              let row = content.row(atPresentationRow: cursorRow)?.row,
              let node = document.nodes[row.bufLine], node.kind == .file else { return nil }
        return node.id
    }

    public init(document: Wire.TaskReviewDocument, content: GUIWindowContent,
                residentCursor: GUIResidentCursor? = nil) {
        self.document = document
        self.content = content
        self.residentCursor = residentCursor
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.content.renderIdentity == rhs.content.renderIdentity && lhs.document == rhs.document &&
            lhs.residentCursor == rhs.residentCursor
    }

    /// Use the window store's visible ranks, including its committed folds and anchor.
    public func bodyRows(capacity: Int) -> [TaskReviewBodyRow] {
        let start = content.presentationRowOrigin
        let presented = content.presentedRows(visibleRanks: start..<(start + max(capacity, 0)))
        return presented.rows.enumerated().compactMap { offset, row in
            guard let node = document.nodes[row.bufLine], !node.pinned, row.sourceLineCount > 0 else { return nil }
            return TaskReviewBodyRow(node: node, logicalText: row.text, viewportRow: offset)
        }
    }
}

public struct TaskReviewBodyRow: Identifiable {
    public let node: Wire.TaskReview.Node
    public let logicalText: String
    public let viewportRow: Int
    public var id: String { node.id }

    /// Convert the BEAM's display columns through the same logical row used by editor input.
    public func byteRange(columns: Range<Int>) -> Range<Int> {
        let map = GUIDisplayColumnMap(logicalText)
        let string = logicalText as NSString
        let first = map.utf16Offset(at: columns.lowerBound)
        let last = map.utf16Offset(at: columns.upperBound)
        return string.substring(to: first).utf8.count..<string.substring(to: last).utf8.count
    }
}

/// A bulk offer is witnessed by the toolbar; a single decision must show its target row.
struct ReviewDrawWitness {
    let header = ApprovalKeyboardPresentation()
    let selection = ApprovalKeyboardPresentation()

    func reset() {
        header.reset()
        selection.reset()
    }
}

extension Wire.TaskReview.Field {
    /// The wire marks commands that require the selected change's presentation.
    var requiresReviewSelection: Bool { action == 4 }

    /// The bulk command has no selected row; its own toolbar control is the witness.
    var isReviewBulkDecision: Bool { action == 3 && role == .key && text == "Y" }
}

/// Review is published only at the editor transaction boundary. No local list selection or folds.
@Observable
public final class TaskReviewPaneState {
    public private(set) var panes: [TaskReviewPane] = []
    @ObservationIgnored private var presentations: [UInt16: ReviewDrawWitness] = [:]

    public init() {}

    public func publish(_ panes: [TaskReviewPane]) {
        for (id, presentation) in presentations {
            let old = self.panes.first { $0.id == id }
            let next = panes.first { $0.id == id }
            if old?.document.generation != next?.document.generation ||
                old?.document.offer != next?.document.offer || next == nil {
                presentation.reset()
            }
        }
        presentations = presentations.filter { id, _ in panes.contains { $0.id == id } }
        for pane in panes where presentations[pane.id] == nil {
            presentations[pane.id] = ReviewDrawWitness()
        }
        if self.panes != panes { self.panes = panes }
    }

    func presentation(for windowID: UInt16) -> ReviewDrawWitness? { presentations[windowID] }

    /// Pointer closures carry the document from the control that received the press.
    /// Revalidate that identity and the actual draw receipt, not a fresh selection.
    func admitsPointer(document: Wire.TaskReviewDocument, field: Wire.TaskReview.Field) -> Bool {
        guard let current = panes.first(where: { $0.id == document.windowID })?.document,
              current.generation == document.generation, current.offer == document.offer else { return false }
        if field.requiresReviewSelection {
            return document.offer != 0 && document.selectedLine != nil &&
                presentation(for: document.windowID)?.selection.visibleOffer == document.offer
        }
        if field.isReviewBulkDecision {
            return document.offer != 0 &&
                presentation(for: document.windowID)?.header.visibleOffer == document.offer
        }
        return true
    }

    /// Consume a decision only under the committed editor focus owner with a matching draw witness.
    /// Nil means no authority; the caller must not fall back to a raw Review decision key.
    public func presentedDecision(windowID: UInt16, intent: Wire.TaskReviewIntent,
                                  in window: NSWindow?, receivedAt: TimeInterval) -> Wire.TaskReviewDocument? {
        guard let pane = panes.first(where: { $0.id == windowID }), pane.document.offer != 0,
              let presentation = presentations[windowID] else { return nil }
        let witness: ApprovalKeyboardPresentation
        switch intent {
        case .keep, .reject:
            guard pane.document.selectedLine != nil else { return nil }
            witness = presentation.selection
        case .keepAll:
            witness = presentation.header
        default: return nil
        }
        guard witness.paintedKeyOffer(in: window, receivedAt: receivedAt) == pane.document.offer else { return nil }
        return pane.document
    }
}

/// Native list pitch and fit, measured once against the allocated pane rather than the editor's cell pitch.
public struct TaskReviewFit: Equatable, Sendable {
    public static let rowPitch: CGFloat = 24
    public let columns: UInt16
    public let rows: UInt16

    public init(size: CGSize, headerRows: Int, columnWidth: CGFloat) {
        let bodyHeight = size.height - CGFloat(headerRows) * Self.rowPitch
        rows = UInt16(clamping: Int(floor(max(0, bodyHeight) / Self.rowPitch)))
        columns = UInt16(clamping: Int(floor(max(0, size.width - 2 * Spacing.lg) / max(columnWidth, 1))))
    }
}
