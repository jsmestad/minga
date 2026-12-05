/// Data types decoded from the BEAM's binary protocol.
///
/// All types live inside the `Wire` namespace to distinguish them from
/// SwiftUI view model types that share the same domain names. Protocol
/// types represent the raw wire format; view model types in `*State.swift`
/// files add `Identifiable`, computed properties, and Swift-native types.
///
/// Example: `Wire.ObservatoryNode` is decoded from the binary protocol.
/// `WorkspacePresentationEntry` is the SwiftUI view model.
///
/// These value types live in the MingaProtocol framework (Metal-free,
/// Foundation-only) so the app and the MingaUI preview framework can share
/// them across a module boundary. Every type is `public` and every struct
/// constructed outside this module carries an explicit `public init`.

import Foundation

/// A pending clarification as shown in the committed Agent workspace.
public struct AgentQuestionOffer: Sendable, Equatable {
    public let offer: UInt64
    public let prompt: String

    public init(offer: UInt64, prompt: String) {
        self.offer = offer
        self.prompt = prompt
    }
}

/// One of the focused composer's key hints, as the BEAM authors it (gui_agent_chat section 0x10): the keys as shown and what they do.
public struct AgentComposerHint: Sendable, Equatable {
    public let keys: String
    public let action: String

    public init(keys: String, action: String) {
        self.keys = keys
        self.action = action
    }
}

/// The session and request identity carried by a committed turn control.
public struct AgentStopTarget: Sendable, Equatable {
    public let sessionID: String
    public let requestID: String

    public init(sessionID: String, requestID: String) {
        self.sessionID = sessionID
        self.requestID = requestID
    }
}

/// Queue insertion position of an exact displayed Agent turn.
public struct AgentQueueTarget: Sendable, Equatable {
    public let turn: AgentStopTarget
    public let sequence: UInt64

    public init(turn: AgentStopTarget, sequence: UInt64) {
        self.turn = turn
        self.sequence = sequence
    }
}

/// Config setting value encoded in GUI config actions and state pushes.
public enum SettingValue: Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case string(String)
    case atom(String)
    case float(Double)
}

/// Semantic severity for one editor notification.
public enum NotificationLevel: Sendable, Equatable {
    case info
    case warning
    case error
    case success
    case progress
    case unknown(UInt8)

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .info
        case 1: self = .warning
        case 2: self = .error
        case 3: self = .success
        case 4: self = .progress
        default: self = .unknown(rawValue)
        }
    }

    public var name: String {
        switch self {
        case .info: return "info"
        case .warning: return "warning"
        case .error: return "error"
        case .success: return "success"
        case .progress: return "progress"
        case .unknown(let rawValue): return "unknown \(rawValue)"
        }
    }
}

/// Namespace for all binary protocol data types decoded from the BEAM.
public enum Wire {

    /// The displayed parent's activations and its optional, exact child pane.
    public struct SubagentPeek: Equatable, Sendable {
        public enum Action: UInt8, Sendable {
            case started = 0, sibling, brief, compose, submit, close, inspect, startedKey, insertText
        }

        public struct Rect: Equatable, Sendable {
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

        public struct Step: Equatable, Sendable {
            public let entryID: UInt32
            public let token: String
            public let label: String
            public let report: String

            public init(entryID: UInt32, token: String, label: String, report: String) {
                self.entryID = entryID
                self.token = token
                self.label = label
                self.report = report
            }
        }

        public struct Sibling: Equatable, Sendable, Identifiable {
            public let token: String
            public let title: String
            public let state: UInt8
            public var id: String { token }

            public init(token: String, title: String, state: UInt8) {
                self.token = token
                self.title = title
                self.state = state
            }
        }

        public struct Pane: Equatable, Sendable {
            public let windowID: UInt16
            public let parentRect: Rect
            public let peekRect: Rect
            public let token: String
            public let parent: String
            public let title: String
            public let state: UInt8
            public let elapsed: String
            public let index: UInt16
            public let siblings: [Sibling]
            public let brief: String
            public let result: String
            public let prompt: String
            public let cursorRow: UInt32
            public let cursorColumn: UInt32
            public let flags: UInt8
            public let notice: String

            public init(windowID: UInt16, parentRect: Rect, peekRect: Rect, token: String, parent: String, title: String, state: UInt8, elapsed: String, index: UInt16, siblings: [Sibling], brief: String, result: String, prompt: String, cursorRow: UInt32, cursorColumn: UInt32, flags: UInt8, notice: String) {
                self.windowID = windowID
                self.parentRect = parentRect
                self.peekRect = peekRect
                self.token = token
                self.parent = parent
                self.title = title
                self.state = state
                self.elapsed = elapsed
                self.index = index
                self.siblings = siblings
                self.brief = brief
                self.result = result
                self.prompt = prompt
                self.cursorRow = cursorRow
                self.cursorColumn = cursorColumn
                self.flags = flags
                self.notice = notice
            }

            public var focused: Bool { flags & 1 != 0 }
            public var editing: Bool { flags & 2 != 0 }
            public var briefOpen: Bool { flags & 4 != 0 }
            public var sending: Bool { flags & 8 != 0 }
            public var hasResult: Bool { flags & 16 != 0 }
        }

        public let parentWindowID: UInt16
        public let steps: [Step]
        public let pane: Pane?
        public static let empty = SubagentPeek(parentWindowID: 0, steps: [], pane: nil)

        public init(parentWindowID: UInt16, steps: [Step], pane: Pane?) {
            self.parentWindowID = parentWindowID
            self.steps = steps
            self.pane = pane
        }
    }

    /// A committed projection of the current conversation's queued inputs.
    public struct AgentQueue: Sendable, Equatable {
        public enum Action: UInt8, Sendable {
            case select = 0, remove = 1, pasteAfter = 2, pasteBefore = 3, edit = 4, close = 5, composer = 6
        }

        public struct Origin: Sendable, Equatable, Hashable {
            public let workspaceID: UInt32
            public let recordID: String

            public init(workspaceID: UInt32, recordID: String) {
                self.workspaceID = workspaceID
                self.recordID = recordID
            }
        }

        public struct Hint: Sendable, Equatable {
            public let action: Action
            public let key: String
            public let label: String

            public init(action: Action, key: String, label: String) {
                self.action = action
                self.key = key
                self.label = label
            }
        }

        public struct RowIdentity: Sendable, Equatable {
            public let id: UInt64
            public let revision: UInt64

            public init(id: UInt64, revision: UInt64) {
                self.id = id
                self.revision = revision
            }

            public var isValid: Bool { id != 0 && revision != 0 }
        }

        public struct Row: Sendable, Equatable, Identifiable {
            public enum Kind: UInt8, Sendable {
                case steering = 0, followUp = 1
            }

            public let identity: RowIdentity
            public let kind: Kind
            public let label: String
            public let preview: String
            public let attachmentCount: UInt16
            public var id: UInt64 { identity.id }

            public init(identity: RowIdentity, kind: Kind, label: String, preview: String, attachmentCount: UInt16) {
                self.identity = identity
                self.kind = kind
                self.label = label
                self.preview = preview
                self.attachmentCount = attachmentCount
            }
        }

        public let focused: Bool
        public let origin: Origin
        public let title: String
        public let summary: String
        public let removedNote: String
        public let selectedID: UInt64?
        public let hints: [Hint]
        public let pending: [Row]
        public let removed: [Row]
        public let empty: EmptyList?

        public init(
            focused: Bool, origin: Origin, title: String, summary: String, removedNote: String,
            selectedID: UInt64?, hints: [Hint], pending: [Row], removed: [Row], empty: EmptyList?
        ) {
            self.focused = focused
            self.origin = origin
            self.title = title
            self.summary = summary
            self.removedNote = removedNote
            self.selectedID = selectedID
            self.hints = hints
            self.pending = pending
            self.removed = removed
            self.empty = empty
        }
    }

    /// The action controls the BEAM can offer when there are no reported diagnostics.
    public enum DiagnosticRecovery: String, Equatable, Sendable {
        case check = "lsp_restart"
        case install = "tool_manage"
        case info = "lsp_info"
    }

    /// A row in document order. Its id is the target for pointer activation.
    public struct DiagnosticDrawerRow: Identifiable, Equatable, Sendable {
        public let id: UInt64
        public let severity: UInt8
        public let message: String
        public let location: String
        public let producer: String

        /// A decoded row and its exact activation target.
        public init(id: UInt64, severity: UInt8, message: String, location: String, producer: String) {
            self.id = id
            self.severity = severity
            self.message = message
            self.location = location
            self.producer = producer
        }
    }

    /// One committed Diagnostics update. Metadata-only updates retain rows from the same offer.
    public struct DiagnosticsDrawer: Equatable, Sendable {
        public let offer: UInt64
        public let focused: Bool
        public let selectedID: UInt64
        public let title: String
        public let hints: [TasksDrawer.Hint]
        public let empty: EmptyList?
        public let replaceRows: Bool
        public var rows: [DiagnosticDrawerRow]

        /// Builds the decoded update without applying it to a frontend's resident rows.
        public init(
            offer: UInt64, focused: Bool, selectedID: UInt64, title: String,
            hints: [TasksDrawer.Hint], empty: EmptyList?, replaceRows: Bool, rows: [DiagnosticDrawerRow]
        ) {
            self.offer = offer
            self.focused = focused
            self.selectedID = selectedID
            self.title = title
            self.hints = hints
            self.empty = empty
            self.replaceRows = replaceRows
            self.rows = rows
        }

        /// A cleared Diagnostics drawer that retains no rows.
        public static let hidden = DiagnosticsDrawer(
            offer: 0, focused: false, selectedID: 0, title: "", hints: [], empty: nil,
            replaceRows: true, rows: []
        )
    }

    /// One quickfix row: where it is and what was found there. Its id is its index plus one.
    public struct QuickfixDrawerRow: Identifiable, Equatable, Sendable {
        public let id: UInt32
        public let location: String
        public let text: String

        public init(id: UInt32, location: String, text: String) {
            self.id = id
            self.location = location
            self.text = text
        }
    }

    /// One committed quickfix drawer update. Metadata-only updates retain rows from the same offer.
    public struct QuickfixDrawer: Equatable, Sendable {
        public let offer: UInt64
        public let focused: Bool
        public let selectedID: UInt32
        public let currentID: UInt32
        public let title: String
        public let hints: [TasksDrawer.Hint]
        public let replaceRows: Bool
        public var rows: [QuickfixDrawerRow]

        /// Builds the decoded update without applying it to a frontend's resident rows.
        public init(
            offer: UInt64, focused: Bool, selectedID: UInt32, currentID: UInt32, title: String,
            hints: [TasksDrawer.Hint], replaceRows: Bool, rows: [QuickfixDrawerRow]
        ) {
            self.offer = offer
            self.focused = focused
            self.selectedID = selectedID
            self.currentID = currentID
            self.title = title
            self.hints = hints
            self.replaceRows = replaceRows
            self.rows = rows
        }

        /// A hidden quickfix drawer that retains no rows.
        public static let hidden = QuickfixDrawer(
            offer: 0, focused: false, selectedID: 0, currentID: 0, title: "", hints: [],
            replaceRows: true, rows: []
        )
    }

    /// Rendered log text and row identity; source authority never leaves the editor.
    public struct OutputDrawerRow: Identifiable, Equatable, Sendable {
        public let id: UInt32
        public let level: MessageLevel
        public let subsystem: MessageSubsystem
        public let tsSecs: UInt32
        public let hasSource: Bool
        public let text: String

        public init(id: UInt32, level: MessageLevel, subsystem: MessageSubsystem, tsSecs: UInt32, hasSource: Bool, text: String) {
            self.id = id
            self.level = level
            self.subsystem = subsystem
            self.tsSecs = tsSecs
            self.hasSource = hasSource
            self.text = text
        }
    }

    /// One committed output update. Rows are a replacement or append, never a local filter.
    public struct OutputDrawer: Equatable, Sendable {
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
        public let replaceRows: Bool
        public let firstRetainedID: UInt32
        public let rows: [OutputDrawerRow]
        public let anchorID: UInt32
        public let resumeGeneration: UInt32
        public let scrollSequence: UInt32

        public init(
            offer: UInt64, streamInstance: UInt32, focused: Bool, title: String, levelMask: UInt8,
            subsystemMask: UInt8, query: String, selectedID: UInt32, follow: Bool, heightPercent: UInt8,
            replaceRows: Bool, firstRetainedID: UInt32, rows: [OutputDrawerRow],
            anchorID: UInt32, resumeGeneration: UInt32, scrollSequence: UInt32
        ) {
            self.offer = offer
            self.streamInstance = streamInstance
            self.focused = focused
            self.title = title
            self.levelMask = levelMask
            self.subsystemMask = subsystemMask
            self.query = query
            self.selectedID = selectedID
            self.follow = follow
            self.heightPercent = heightPercent
            self.replaceRows = replaceRows
            self.firstRetainedID = firstRetainedID
            self.rows = rows
            self.anchorID = anchorID
            self.resumeGeneration = resumeGeneration
            self.scrollSequence = scrollSequence
        }
    }

    /// Typed input payload following the exact displayed offer and stream.
    public enum OutputDrawerIntent: Equatable, Sendable {
        case close
        case visit(UInt32)
        case toggleLevel(UInt8)
        case toggleSubsystem(UInt8)
        case query(String)
        case resetFilters
        case scrolledAway(UInt32, sequence: UInt32)
        case latest
        case resize(UInt8)
        case select(UInt32)
        case openQuery
        case openLevels
        case openSubsystems
        case viewport(UInt32, resumeGeneration: UInt32)
    }

    /// The tasks drawer (`*minga-tasks*`): every task Minga is working on, as the BEAM wrote it (gui_tasks_drawer).
    public struct TasksDrawer: Sendable, Equatable {
        /// A key and what it does.
        public struct Hint: Sendable, Equatable {
            public let key: String
            public let label: String
            public init(key: String, label: String) {
                self.key = key
                self.label = label
            }
        }

        /// One task or subagent row. `id` is the row's identity; clicks carry it back.
        public struct Row: Sendable, Equatable, Identifiable {
            public let id: String
            public let depth: UInt8
            public let isLastChild: Bool
            public let isSelected: Bool
            public let state: SpineState?
            public let title: String
            public let words: String
            public let age: String
            public let detail: [String]
            public let actions: [Hint]
            /// Request identity shown by the row, or zero if it offers no approval.
            public let approvalOffer: UInt64

            public init(
                id: String, depth: UInt8, isLastChild: Bool, isSelected: Bool, state: SpineState?,
                title: String, words: String, age: String, detail: [String], actions: [Hint],
                approvalOffer: UInt64 = 0
            ) {
                self.id = id
                self.depth = depth
                self.isLastChild = isLastChild
                self.isSelected = isSelected
                self.state = state
                self.title = title
                self.words = words
                self.age = age
                self.detail = detail
                self.actions = actions
                self.approvalOffer = approvalOffer
            }
        }

        public let visible: Bool
        public let focused: Bool
        public let name: String
        public let title: String
        public let note: String
        public let counts: [(state: SpineState, count: Int)]
        public let hints: [Hint]
        public let rows: [Row]
        /// What the drawer shows: the list, one request's diff, or one task's output.
        public enum View: UInt8, Sendable { case list = 0, diff = 1, output = 2 }
        public let view: View
        public let viewTitle: String
        public let viewLines: [String]
        public let viewOffset: Int
        /// A question the drawer is asking (a stop to confirm), or empty.
        public let prompt: String
        /// The empty-state anatomy when the drawer has no tasks: what happened, why, and the next steps.
        public let empty: EmptyList?
        /// The decision offer for a key while this drawer owns the keyboard.
        public let keyOffer: UInt64

        public init(
            visible: Bool, focused: Bool, name: String, title: String, note: String,
            counts: [(state: SpineState, count: Int)], hints: [Hint], rows: [Row],
            view: View = .list, viewTitle: String = "", viewLines: [String] = [], viewOffset: Int = 0,
            prompt: String = "", empty: EmptyList? = nil, keyOffer: UInt64 = 0
        ) {
            self.visible = visible
            self.focused = focused
            self.name = name
            self.title = title
            self.note = note
            self.counts = counts
            self.hints = hints
            self.rows = rows
            self.view = view
            self.viewTitle = viewTitle
            self.viewLines = viewLines
            self.viewOffset = viewOffset
            self.prompt = prompt
            self.empty = empty
            self.keyOffer = keyOffer
        }

        public static let hidden = TasksDrawer(
            visible: false, focused: false, name: "", title: "", note: "", counts: [], hints: [], rows: []
        )

        public static func == (lhs: TasksDrawer, rhs: TasksDrawer) -> Bool {
            lhs.visible == rhs.visible && lhs.focused == rhs.focused && lhs.name == rhs.name
                && lhs.title == rhs.title && lhs.note == rhs.note && lhs.hints == rhs.hints && lhs.rows == rhs.rows
                && lhs.view == rhs.view && lhs.viewTitle == rhs.viewTitle && lhs.viewLines == rhs.viewLines
                && lhs.viewOffset == rhs.viewOffset && lhs.prompt == rhs.prompt && lhs.empty == rhs.empty
                && lhs.keyOffer == rhs.keyOffer
                && lhs.counts.map(\.state) == rhs.counts.map(\.state) && lhs.counts.map(\.count) == rhs.counts.map(\.count)
        }
    }

    /// Structured presentation of the logical Review buffer. Ranges are UTF-8 byte offsets.
    public struct TaskReview: Sendable, Equatable {
        public enum Kind: UInt8, Sendable {
            case header, actions, task, summary, section, file, change, diff, outcome, emptyAction, hint, space
        }
        public enum Role: UInt8, Sendable {
            case plain, title, meta, section, file, done, blocked, key, primaryKey, keepKey, rejectKey,
                 action, primaryAction, position, current, hunk, added, removed, diffCode, addition, removal, state, connector
        }
        public struct Field: Sendable, Equatable {
            public let role: Role
            public let state: UInt8
            public let action: UInt8
            public let firstByte: UInt32
            public let lastByte: UInt32
            public let text: String
            public init(role: Role, state: UInt8, action: UInt8, firstByte: UInt32, lastByte: UInt32, text: String) {
                self.role = role; self.state = state; self.action = action
                self.firstByte = firstByte; self.lastByte = lastByte; self.text = text
            }
        }
        public struct Node: Sendable, Equatable, Identifiable {
            public let id: String
            public let parentID: String
            public let kind: Kind
            public let line: UInt32
            public let flags: UInt8
            public let fields: [Field]
            public var expandable: Bool { flags & 1 != 0 }
            public var newFile: Bool { flags & 2 != 0 }
            public var pinned: Bool { kind == .header || kind == .actions }
            public init(id: String, parentID: String, kind: Kind, line: UInt32, flags: UInt8, fields: [Field]) {
                self.id = id; self.parentID = parentID; self.kind = kind
                self.line = line; self.flags = flags; self.fields = fields
            }
        }
        public let windowID: UInt16
        public let generation: UInt64
        public let offer: UInt64
        public let selectedLine: UInt32?
        public let closedGroups: Set<UInt32>
        public let replaceNodes: Bool
        public let nodes: [Node]
        public init(windowID: UInt16, generation: UInt64, offer: UInt64, selectedLine: UInt32?,
                    closedGroups: Set<UInt32>, replaceNodes: Bool, nodes: [Node]) {
            self.windowID = windowID; self.generation = generation; self.offer = offer
            self.selectedLine = selectedLine; self.closedGroups = closedGroups
            self.replaceNodes = replaceNodes; self.nodes = nodes
        }
    }

    /// Exact action against a committed Review document, never a replacement row lookup.
    public enum TaskReviewIntent: Sendable, Equatable {
        case field(line: UInt32, index: UInt16)
        case keep, reject, keepAll
        case fit(columns: UInt16, rows: UInt16)
    }

    /// Resident semantic nodes, paired with the window's actual row store at frame commit.
    public struct TaskReviewDocument: Sendable, Equatable {
        public let windowID: UInt16
        public let generation: UInt64
        public let offer: UInt64
        public let selectedLine: UInt32?
        public let closedGroups: Set<UInt32>
        public let nodes: [UInt32: TaskReview.Node]
        public let pinned: [TaskReview.Node]
        public let sectionIDs: Set<String>
        public let selectedFileID: String?
        private let nodeWeight: FrameResourceWeight

        public var resourceWeight: FrameResourceWeight {
            var weight = nodeWeight
            weight.arrayEntries += closedGroups.count
            return weight
        }

        public init?(update: TaskReview, previous: Self?) {
            guard update.generation != 0 else { return nil }
            if update.replaceNodes {
                var nodes: [UInt32: TaskReview.Node] = [:]
                var identities: Set<String> = []
                var tally = FrameOwnedPayloadTally()
                do {
                    try tally.addEntries(update.nodes.count)
                    for node in update.nodes {
                        guard nodes.updateValue(node, forKey: node.line) == nil,
                              identities.insert(node.id).inserted else { return nil }
                        try tally.add(node.id)
                        try tally.add(node.parentID)
                        try tally.addEntries(node.fields.count)
                        for field in node.fields { try tally.add(field.text) }
                    }
                } catch { return nil }
                self.nodes = nodes
                pinned = update.nodes.filter(\.pinned).sorted { $0.line < $1.line }
                sectionIDs = Set(update.nodes.lazy.filter { $0.kind == .section }.map(\.id))
                nodeWeight = tally.weight
            } else {
                guard let previous, previous.generation == update.generation,
                      previous.windowID == update.windowID, update.nodes.isEmpty else { return nil }
                nodes = previous.nodes
                pinned = previous.pinned
                sectionIDs = previous.sectionIDs
                nodeWeight = previous.nodeWeight
            }
            windowID = update.windowID; generation = update.generation; offer = update.offer
            selectedLine = update.selectedLine; closedGroups = update.closedGroups
            if let line = selectedLine, let node = nodes[line] {
                selectedFileID = node.kind == .file ? node.id : node.parentID
            } else {
                selectedFileID = nil
            }
            guard closedGroups.allSatisfy({ nodes[$0]?.expandable == true }),
                  selectedLine.map({ nodes[$0] != nil }) ?? true else { return nil }
        }
    }

    /// The keyboard owner named by a committed BEAM frame.
    public struct FocusOwner: Sendable, Equatable {
        /// Native responder kinds, projected directly from the wire byte.
        public enum Responder: UInt8, CaseIterable, Sendable {
            case editorView = 0, pickerQuery = 1, searchQuery = 2, inlineEdit = 3
        }

        public let responder: UInt8
        public let surface: UInt8
        public let windowID: UInt32
        public let generation: UInt32

        public init(responder: UInt8, surface: UInt8, windowID: UInt32, generation: UInt32) {
            self.responder = responder
            self.surface = surface
            self.windowID = windowID
            self.generation = generation
        }

        /// Typed policy projection; never inferred from GUI state.
        public var responderKind: Responder? { Responder(rawValue: responder) }

        /// Parent Agent conversation and its peek share the editor responder.
        public var ownsAgentConversation: Bool { surface == 2 }

        /// The conversation's queue has its own keymap but uses the editor responder.
        public static let agentQueueSurface: UInt8 = 15
        public var ownsAgentQueue: Bool { surface == Self.agentQueueSurface }
    }

    // MARK: - Sidebars

    /// Semantic sidebar metadata decoded from the BEAM sidebar host payload.
    public struct SidebarMetadata: Sendable, Equatable, Identifiable {
        public let id: String
        public let displayName: String
        public let semanticKind: String
        public let icon: String
        public let order: UInt16
        public let visible: Bool
        public let focused: Bool
        public let preferredWidth: UInt16
        public let badgeCount: UInt16?

        public init(id: String, displayName: String, semanticKind: String, icon: String, order: UInt16, visible: Bool, focused: Bool, preferredWidth: UInt16, badgeCount: UInt16?) {
            self.id = id
            self.displayName = displayName
            self.semanticKind = semanticKind
            self.icon = icon
            self.order = order
            self.visible = visible
            self.focused = focused
            self.preferredWidth = preferredWidth
            self.badgeCount = badgeCount
        }
    }

    // MARK: - Notifications

    /// A BEAM-owned editor notification decoded from gui_notifications.
    public struct EditorNotification: Sendable {
        public let id: String
        public let level: NotificationLevel
        public let flags: UInt8
        public let createdAt: UInt64
        public let updatedAt: UInt64
        public let autoDismissMs: UInt32?
        public let title: String
        public let body: String
        public let source: String
        public let actions: [NotificationAction]

        public var dismissable: Bool { flags & 0x01 != 0 }

        public init(id: String, level: NotificationLevel, flags: UInt8, createdAt: UInt64, updatedAt: UInt64, autoDismissMs: UInt32?, title: String, body: String, source: String, actions: [NotificationAction]) {
            self.id = id
            self.level = level
            self.flags = flags
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.autoDismissMs = autoDismissMs
            self.title = title
            self.body = body
            self.source = source
            self.actions = actions
        }
    }

    /// An inline action decoded from a notification card.
    public struct NotificationAction: Sendable {
        public let id: String
        public let label: String

        public init(id: String, label: String) {
            self.id = id
            self.label = label
        }
    }

    // MARK: - Settings

    /// Complete or incremental settings state from the BEAM.
    public struct ConfigState: Sendable {
        public let options: [String: SettingValue]
        public let themePreviews: [ThemePreview]
        public let keybindings: [KeybindingEntry]

        public init(options: [String: SettingValue], themePreviews: [ThemePreview], keybindings: [KeybindingEntry]) {
            self.options = options
            self.themePreviews = themePreviews
            self.keybindings = keybindings
        }
    }

    /// A compact built-in theme preview for the settings panel.
    public struct ThemePreview: Sendable, Identifiable {
        public let name: String
        public let atom: String
        public let editorBg: UInt32
        public let editorFg: UInt32
        public let accent: UInt32

        public var id: String { atom }

        public init(name: String, atom: String, editorBg: UInt32, editorFg: UInt32, accent: UInt32) {
            self.name = name
            self.atom = atom
            self.editorBg = editorBg
            self.editorFg = editorFg
            self.accent = accent
        }
    }

    /// A read-only keybinding row for the settings panel.
    public struct KeybindingEntry: Sendable, Identifiable {
        public let mode: String
        public let key: String
        public let command: String
        public let description: String

        public var id: String { "\(mode):\(key):\(command):\(description)" }

        public init(mode: String, key: String, command: String, description: String) {
            self.mode = mode
            self.key = key
            self.command = command
            self.description = description
        }
    }

    // MARK: - Project home

    /// The project home header decoded from gui_empty_state (0xA5, #4056): where you are.
    ///
    /// `title` is the project or folder name ("Minga" outside a project), `path` is home-relative,
    /// `status` is one line (branch and change count, or why there is no project), and `note` is an
    /// optional muted second line.
    public struct EmptyStateHeader: Sendable, Equatable {
        public let title: String
        public let path: String
        public let status: String
        public let note: String

        public init(title: String = "", path: String = "", status: String = "", note: String = "") {
            self.title = title
            self.path = path
            self.status = status
            self.note = note
        }
    }

    /// One project home row decoded from gui_empty_state (0xA5).
    ///
    /// `kind`: 1=recent file, 2=action, 4=project, 5=task. `jumpKey` is the number key that opens
    /// the row, `chord` the leader sequence an action runs. `detail` and `meta` are muted text after
    /// the label. `state` is a design-token state name ("needs_you") whose mark a task row draws.
    public struct EmptyStateItem: Sendable, Identifiable {
        public let kind: UInt8
        public let id: String
        public let label: String
        public let detail: String
        public let jumpKey: String
        public let chord: String
        public let icon: String
        public let iconColorRGB: UInt32
        public let meta: String
        public let state: String

        public init(kind: UInt8, id: String, label: String, detail: String, jumpKey: String, chord: String, icon: String, iconColorRGB: UInt32, meta: String = "", state: String = "") {
            self.kind = kind
            self.id = id
            self.label = label
            self.detail = detail
            self.jumpKey = jumpKey
            self.chord = chord
            self.icon = icon
            self.iconColorRGB = iconColorRGB
            self.meta = meta
            self.state = state
        }
    }

    /// A project home section decoded from gui_empty_state (0xA5).
    ///
    /// `sectionId`: 1=recent files, 4=recent projects, 5=Minga tasks, 6=next actions. `empty` is the
    /// muted line shown when the section has no rows.
    public struct EmptyStateSection: Sendable, Identifiable {
        public let sectionId: UInt8
        public let title: String
        public let empty: String
        public let items: [EmptyStateItem]

        public var id: UInt8 { sectionId }

        public init(sectionId: UInt8, title: String, items: [EmptyStateItem], empty: String = "") {
            self.sectionId = sectionId
            self.title = title
            self.empty = empty
            self.items = items
        }
    }

    // MARK: - BEAM Observatory

    /// A single process node decoded from the BEAM Observatory protocol message.
    public struct ObservatoryNode: Sendable {
        public let pid: String
        public let parentPid: String
        public let name: String
        public let processClass: UInt8
        public let depth: UInt8
        public let memory: UInt32
        public let messageQueueLen: UInt16
        public let reductions: UInt32
        public let sparkline: [Float]

        public init(pid: String, parentPid: String, name: String, processClass: UInt8, depth: UInt8, memory: UInt32, messageQueueLen: UInt16, reductions: UInt32, sparkline: [Float]) {
            self.pid = pid
            self.parentPid = parentPid
            self.name = name
            self.processClass = processClass
            self.depth = depth
            self.memory = memory
            self.messageQueueLen = messageQueueLen
            self.reductions = reductions
            self.sparkline = sparkline
        }
    }

    // MARK: - File tree

    /// A single file tree entry decoded from the semantic gui_file_tree protocol message.
    public struct FileTreeEntry: Sendable {
        public let pathHash: UInt32
        public let id: String
        public let path: String
        public let isDir: Bool
        public let isExpanded: Bool
        public let isSelected: Bool
        public let isFocused: Bool
        public let isActive: Bool
        public let isDirty: Bool
        public let isEditing: Bool
        public let isLastChild: Bool
        public let depth: UInt8
        public let gitStatus: UInt8
        public let diagnosticErrorCount: UInt16
        public let diagnosticWarningCount: UInt16
        public let diagnosticInfoCount: UInt16
        public let diagnosticHintCount: UInt16
        public let guides: [Bool]
        public let icon: String
        /// Per-row icon color (R, G, B), resolved from the active theme's icon palette.
        public let iconColorR: UInt8
        public let iconColorG: UInt8
        public let iconColorB: UInt8
        public let name: String
        public let relPath: String
        /// 0=new_file, 1=new_folder, 2=rename, 255=none.
        public let editingType: UInt8
        /// Pre-filled text for the editing field.
        public let editingText: String
        /// BEAM-owned token for the admitted inline edit, or zero when no edit is active.
        public let editingToken: UInt32
        /// Extension-contributed familiarity/heat bucket 0...4, or 255 for none.
        public let heatLevel: UInt8

        public init(pathHash: UInt32, id: String, path: String, isDir: Bool, isExpanded: Bool, isSelected: Bool, isFocused: Bool, isActive: Bool, isDirty: Bool, isEditing: Bool, isLastChild: Bool, depth: UInt8, gitStatus: UInt8, diagnosticErrorCount: UInt16, diagnosticWarningCount: UInt16, diagnosticInfoCount: UInt16, diagnosticHintCount: UInt16, guides: [Bool], icon: String, iconColorR: UInt8, iconColorG: UInt8, iconColorB: UInt8, name: String, relPath: String, editingType: UInt8, editingText: String, editingToken: UInt32 = 0, heatLevel: UInt8 = 255) {
            self.pathHash = pathHash
            self.id = id
            self.path = path
            self.isDir = isDir
            self.isExpanded = isExpanded
            self.isSelected = isSelected
            self.isFocused = isFocused
            self.isActive = isActive
            self.isDirty = isDirty
            self.isEditing = isEditing
            self.isLastChild = isLastChild
            self.depth = depth
            self.gitStatus = gitStatus
            self.diagnosticErrorCount = diagnosticErrorCount
            self.diagnosticWarningCount = diagnosticWarningCount
            self.diagnosticInfoCount = diagnosticInfoCount
            self.diagnosticHintCount = diagnosticHintCount
            self.guides = guides
            self.icon = icon
            self.iconColorR = iconColorR
            self.iconColorG = iconColorG
            self.iconColorB = iconColorB
            self.name = name
            self.relPath = relPath
            self.editingType = editingType
            self.editingText = editingText
            self.editingToken = editingToken
            self.heatLevel = heatLevel
        }
    }

    // MARK: - Completion

    /// A contiguous completion-label match range in Unicode codepoint offsets.
    public struct CompletionMatchRange: Sendable, Equatable {
        public let start: UInt16
        public let length: UInt16

        public init(start: UInt16, length: UInt16) {
            self.start = start
            self.length = length
        }
    }

    /// A completion item from gui_completion.
    public struct CompletionItem: Sendable {
        public let id: String
        public let source: String
        public let kind: CompletionKind
        public let label: String
        public let detail: String
        public let matchRanges: [CompletionMatchRange]

        public init(kind: UInt8, label: String, detail: String, id: String = "", source: String = "", matchRanges: [CompletionMatchRange] = []) {
            self.id = id
            self.source = source
            self.kind = CompletionKind(rawValue: kind)
            self.label = label
            self.detail = detail
            self.matchRanges = matchRanges
        }
    }

    // MARK: - Which key

    /// The colour role a which-key count draws in. The BEAM decides it from the fact it counts; an unknown byte reads as muted.
    public enum WhichKeyCountTone: UInt8, Sendable, Equatable {
        /// A plain count, in the secondary colour.
        case muted = 0
        /// Minga needs you, in the needs-you role.
        case needsYou = 1
        /// Errors, in the failure role.
        case error = 2

        public init(byte: UInt8) { self = WhichKeyCountTone(rawValue: byte) ?? .muted }
    }

    /// One which-key row from gui_which_key (docs/GUI_PROTOCOL.md). `key` is the formatted key and
    /// `codepoint` with `modifiers` the raw key a click presses; `count` and `platformKey` are final
    /// display text, empty when there is none. `countTone` names the count's colour role.
    public struct WhichKeyEntry: Sendable, Equatable {
        public let kind: UInt8  // 0 = command, 1 = group
        public let key: String
        public let codepoint: UInt32
        public let modifiers: UInt8
        public let label: String
        public let section: String
        public let count: String
        public let countTone: WhichKeyCountTone
        public let platformKey: String

        public var isGroup: Bool { kind == 1 }

        public init(kind: UInt8, key: String, codepoint: UInt32 = 0, modifiers: UInt8 = 0, label: String,
                    section: String = "", count: String = "", countTone: WhichKeyCountTone = .muted, platformKey: String = "") {
            self.kind = kind
            self.key = key
            self.codepoint = codepoint
            self.modifiers = modifiers
            self.label = label
            self.section = section
            self.count = count
            self.countTone = countTone
            self.platformKey = platformKey
        }
    }

    /// One breadcrumb part: the key, the group label it opened, and the prefix a click on it returns to.
    public struct WhichKeyCrumb: Sendable, Equatable {
        public let key: String
        public let label: String
        public let path: String

        public init(key: String, label: String = "", path: String) {
            self.key = key
            self.label = label
            self.path = path
        }
    }

    /// A key the which-key panel itself answers, such as `⌫ back`.
    public struct WhichKeyHint: Sendable, Equatable {
        public let key: String
        public let label: String

        public init(key: String, label: String) {
            self.key = key
            self.label = label
        }
    }

    /// One item of the leader keymap the macOS menu bar mirrors (gui_menu_bar). `path` is the formatted sequence
    /// after SPC (`a q f`), which the menu shows dimmed beside the title; `command` is what a click runs (empty for a
    /// group, or for a command the menu cannot name); `platformKey` is its ⌘ equivalent (`⌘S`), or empty.
    public struct MenuBarItem: Sendable, Equatable {
        public let path: String
        public let label: String
        public let section: String
        public let kind: UInt8
        public let command: String
        public let platformKey: String

        public var isGroup: Bool { kind == 1 }
        public var keys: [String] { path.split(separator: " ").map(String.init) }

        public init(path: String, label: String, section: String = "", kind: UInt8, command: String = "", platformKey: String = "") {
            self.path = path
            self.label = label
            self.section = section
            self.kind = kind
            self.command = command
            self.platformKey = platformKey
        }
    }

    /// The which-key panel. The BEAM sends the words, order and sections; the view decides the columns.
    public struct WhichKey: Sendable, Equatable {
        public let visible: Bool
        public let path: String
        public let breadcrumb: [WhichKeyCrumb]
        public let count: String
        public let countTone: WhichKeyCountTone
        public let hints: [WhichKeyHint]
        public let entries: [WhichKeyEntry]

        public static let hidden = WhichKey(visible: false)

        public init(visible: Bool, path: String = "", breadcrumb: [WhichKeyCrumb] = [], count: String = "",
                    countTone: WhichKeyCountTone = .muted, hints: [WhichKeyHint] = [], entries: [WhichKeyEntry] = []) {
            self.visible = visible
            self.path = path
            self.breadcrumb = breadcrumb
            self.count = count
            self.countTone = countTone
            self.hints = hints
            self.entries = entries
        }
    }

    // MARK: - Status bar

    /// A modeline segment from the gui_status_bar modeline section (format 3), in the BEAM's order.
    ///
    /// `drop` is the segment's rank when the window narrows (0 never drops); a segment with a `compact` form collapses to its state mark and that text at its rank instead of dropping. `state` is the design-token state the segment speaks in, `key` the key that does what a click does, and `label` what the segment means, for tooltips and VoiceOver.
    public struct StatusBarSegment: Sendable, Equatable, Identifiable {
        public let id: Int
        public let kind: String
        public let text: String
        public let fgColor: UInt32
        public let bgColor: UInt32
        public let attrs: UInt8
        public let command: String
        public let drop: UInt8
        public let compact: String?
        public let state: SpineState?
        public let key: String
        public let label: String

        public init(id: Int, kind: String = "custom", text: String, fgColor: UInt32, bgColor: UInt32, attrs: UInt8, command: String, drop: UInt8 = 0, compact: String? = nil, state: SpineState? = nil, key: String = "", label: String = "") {
            self.id = id
            self.kind = kind
            self.text = text
            self.fgColor = fgColor
            self.bgColor = bgColor
            self.attrs = attrs
            self.command = command
            self.drop = drop
            self.compact = compact
            self.state = state
            self.key = key
            self.label = label
        }

        public var isBold: Bool { attrs & 0x01 != 0 }
        public var isUnderline: Bool { attrs & 0x02 != 0 }
        public var isItalic: Bool { attrs & 0x04 != 0 }
    }

    // MARK: - Picker

    /// The tone of a picker item's status chip. The BEAM decides it; the frontend maps it to theme colors.
    public enum PickerStatusTone: UInt8, Sendable, Equatable {
        /// The item has no status chip.
        case absent = 0
        case ready = 1
        case warn = 2
        case error = 3
        case checking = 4
        case neutral = 5
    }

    /// A picker item from gui_picker (v2 extended format).
    public struct PickerItem: Sendable {
        public let iconColor: UInt32  // 24-bit RGB
        public let flags: UInt8       // bit 1: marked, bit 3: active (current value); bits 0 and 2 are reserved
        public let label: String
        public let description: String
        public let annotation: String
        public let matchPositions: [UInt16]  // 0-based character indices of matched chars in label
        public let activationID: UInt32
        /// Status chip text, rendered verbatim. Empty when the item has no chip.
        public let status: String
        public let statusTone: PickerStatusTone
        /// The item's section, such as a model's route. Empty when the item has no section. Frontends draw a non-selectable header where the group changes.
        public let group: String
        /// A sub-section inside the group, such as one Minga task's files under Changed. Empty when the item has none.
        public let subgroup: String

        public var isActive: Bool { flags & 0x08 != 0 }

        public init(iconColor: UInt32, flags: UInt8, label: String, description: String, annotation: String, matchPositions: [UInt16], activationID: UInt32 = 0, status: String = "", statusTone: PickerStatusTone = .absent, group: String = "", subgroup: String = "") {
            self.iconColor = iconColor
            self.flags = flags
            self.label = label
            self.description = description
            self.annotation = annotation
            self.matchPositions = matchPositions
            self.activationID = activationID
            self.status = status
            self.statusTone = statusTone
            self.group = group
            self.subgroup = subgroup
        }
    }

    /// One key hint of a picker footer, resolved by the BEAM from the live keymap: the keys as displayed ("j k") and the word they do ("move").
    public struct KeyHint: Sendable, Equatable {
        public let keys: String
        public let word: String

        public init(keys: String, word: String) {
            self.keys = keys
            self.word = word
        }
    }

    /// One next step of an empty list: the id echoed back when it runs, the key that runs it, and its label.
    public struct EmptyListAction: Sendable, Equatable {
        public let id: String
        public let key: String
        public let label: String

        public init(id: String, key: String, label: String) {
            self.id = id
            self.key = key
            self.label = label
        }
    }

    /// The empty-state anatomy of a list surface (docs/design/anatomy.md, "Empty state"): what happened, why, and the next steps.
    /// A picker sends no actions: its next steps are its item rows.
    public struct EmptyList: Sendable, Equatable {
        public let glyph: String
        public let title: String
        public let why: String
        public let selected: UInt8
        public let actions: [EmptyListAction]

        public init(glyph: String = "", title: String, why: String = "", selected: UInt8 = 0, actions: [EmptyListAction] = []) {
            self.glyph = glyph
            self.title = title
            self.why = why
            self.selected = selected
            self.actions = actions
        }
    }

    /// One key bound in the picker's active scope, with its allowed local preview.
    public struct PickerKey: Sendable, Equatable {
        public let codepoint: UInt32
        public let modifiers: UInt8
        /// Rows to preview before the BEAM answers: 1 down, -1 up or 0 for no movement.
        public let delta: Int
        /// The BEAM may replace the native field query when it processes this key.
        public let completesQuery: Bool

        public init(codepoint: UInt32, modifiers: UInt8, delta: Int = 0, completesQuery: Bool = false) {
            self.codepoint = codepoint
            self.modifiers = modifiers
            self.delta = delta
            self.completesQuery = completesQuery
        }
    }

    /// The committed picker presentation. Unrecognized wire values use popup placement.
    public enum PickerPresentation: UInt8, Sendable {
        case popup = 0
        case switcher = 1
    }

    /// Async loading status for picker sources.
    public enum PickerLoadStatus: Sendable, Equatable {
        case ready
        case loading
        case error(String)
    }

    /// A styled text segment for picker preview content.
    public struct PickerPreviewSegment: Sendable {
        public let fgColor: UInt32   // 24-bit RGB
        public let bold: Bool
        public let text: String

        public init(fgColor: UInt32, bold: Bool, text: String) {
            self.fgColor = fgColor
            self.bold = bold
            self.text = text
        }
    }

    /// A line of preview content (array of styled segments).
    public typealias PickerPreviewLine = [PickerPreviewSegment]

    // MARK: - Minibuffer

    public struct MinibufferCandidate: Sendable {
        public var id: String
        public let matchScore: UInt8
        public let label: String
        public let description: String
        public let annotation: String
        public let matchPositions: [UInt16]

        public init(id: String, matchScore: UInt8, label: String, description: String, annotation: String, matchPositions: [UInt16]) {
            self.id = id
            self.matchScore = matchScore
            self.label = label
            self.description = description
            self.annotation = annotation
            self.matchPositions = matchPositions
        }
    }

    // MARK: - Hover popup

    /// Exact semantic actions from one BEAM hover offer. ID zero clears the footer.
    public struct HoverOffer: Sendable, Equatable {
        public let id: UInt64
        public let showsActions: Bool
        public let canFocusDocument: Bool
        /// The Open action's verb, for example "Open conversation". Empty means no Open action.
        public let openLabel: String
        /// The key that runs the Open action, for example "↩". Empty means no key runs it.
        public let openKey: String

        public init(id: UInt64, showsActions: Bool, canFocusDocument: Bool = false, openLabel: String, openKey: String = "") {
            self.id = id
            self.showsActions = showsActions
            self.canFocusDocument = canFocusDocument
            self.openLabel = openLabel
            self.openKey = openKey
        }

        public static let hidden = HoverOffer(id: 0, showsActions: false, openLabel: "")
    }

    /// Markdown style for a hover text segment.
    public enum HoverStyle: UInt8, Sendable {
        case plain = 0
        case bold = 1
        case italic = 2
        case boldItalic = 3
        case code = 4
        case codeBlock = 5
        case codeContent = 6
        case header1 = 7
        case header2 = 8
        case header3 = 9
        case blockquote = 10
        case listBullet = 11
        case rule = 12
        case syntaxHighlighted = 13
        case link = 14
        case selectedLink = 15
    }

    /// Line type for hover content (block context).
    public enum HoverLineType: UInt8, Sendable {
        case text = 0
        case code = 1
        case codeHeader = 2
        case header = 3
        case blockquote = 4
        case listItem = 5
        case rule = 6
        case empty = 7
    }

    /// A styled text segment within a hover line.
    public struct HoverSegment: Sendable {
        public let style: HoverStyle
        public let fgColor: UInt32?
        public let flags: UInt8
        public let linkID: UInt16?
        public let text: String

        public init(style: HoverStyle, fgColor: UInt32?, flags: UInt8, text: String, linkID: UInt16? = nil) {
            self.style = style
            self.fgColor = fgColor
            self.flags = flags
            self.linkID = linkID
            self.text = text
        }
    }

    /// A line of hover content with its block type and styled segments.
    public struct HoverLine: Sendable {
        public let lineType: HoverLineType
        public let segments: [HoverSegment]

        public init(lineType: HoverLineType, segments: [HoverSegment]) {
            self.lineType = lineType
            self.segments = segments
        }
    }

    // MARK: - Signature help

    /// A parameter in a function signature.
    public struct SignatureParameter: Sendable {
        public let label: String
        public let documentation: String

        public init(label: String, documentation: String) {
            self.label = label
            self.documentation = documentation
        }
    }

    /// A function signature with its parameters.
    public struct Signature: Sendable {
        public let label: String
        public let documentation: String
        public let parameters: [SignatureParameter]

        public init(label: String, documentation: String, parameters: [SignatureParameter]) {
            self.label = label
            self.documentation = documentation
            self.parameters = parameters
        }
    }

    // MARK: - Split separators

    /// A vertical split separator line.
    public struct VerticalSeparator: Equatable, Sendable {
        public let col: UInt16
        public let startRow: UInt16
        public let endRow: UInt16

        public init(col: UInt16, startRow: UInt16, endRow: UInt16) {
            self.col = col
            self.startRow = startRow
            self.endRow = endRow
        }
    }

    /// A horizontal split separator line.
    public struct HorizontalSeparator: Sendable {
        public let row: UInt16
        public let col: UInt16
        public let width: UInt16

        public init(row: UInt16, col: UInt16, width: UInt16) {
            self.row = row
            self.col = col
            self.width = width
        }
    }

    // MARK: - Git status

    /// Raw decoded entry from gui_git_status protocol message.
    public struct GitStatusEntry: Sendable {
        public let pathHash: UInt32
        public let section: UInt8
        public let status: UInt8
        public let path: String

        public init(pathHash: UInt32, section: UInt8, status: UInt8, path: String) {
            self.pathHash = pathHash
            self.section = section
            self.status = status
            self.path = path
        }
    }


    // MARK: - Gutter

    /// Line number display style from the BEAM.
    public enum LineNumberStyle: UInt8, Sendable {
        case hybrid = 0
        case absolute = 1
        case relative = 2
        case none = 3
    }

    /// Display type for a gutter row.
    public enum GutterDisplayType: UInt8, Sendable {
        case normal = 0
        case foldStart = 1
        case foldContinuation = 2
        case wrapContinuation = 3
        case foldOpen = 4
        case blank = 5
    }

    /// Sign type for the gutter sign column.
    public enum GutterSignType: UInt8, Sendable {
        case none = 0
        case gitAdded = 1
        case gitModified = 2
        case gitDeleted = 3
        // 4 to 7 and 10 were diagnostic signs, retired in protocol_version 74: diagnostics never take the sign column.
        case annotation = 8
        case gitRemoved = 9
    }

    /// A single gutter entry for one visible line.
    public struct GutterEntry: Sendable {
        public let bufLine: UInt32
        public let displayType: GutterDisplayType
        public let signType: GutterSignType
        /// Annotation icon foreground color (24-bit RGB). Only valid when signType == .annotation.
        public let signFg: UInt32
        /// Inclusive end line for the fold range when this row is foldable.
        public let foldEndLine: UInt32?
        /// Annotation icon text. Only valid when signType == .annotation.
        public let signText: String

        public init(bufLine: UInt32, displayType: GutterDisplayType, signType: GutterSignType,
                    foldEndLine: UInt32? = nil, signFg: UInt32 = 0, signText: String = "") {
            self.bufLine = bufLine
            self.displayType = displayType
            self.signType = signType
            self.foldEndLine = foldEndLine
            self.signFg = signFg
            self.signText = signText
        }
    }

    /// Stable identity for a resident gutter baseline.
    public struct ResidentGutterIdentity: Sendable, Equatable {
        public let contentEpoch: UInt32
        public let lineCount: UInt32

        /// Creates an identity for one complete buffer epoch and line count.
        public init(contentEpoch: UInt32, lineCount: UInt32) {
            self.contentEpoch = contentEpoch
            self.lineCount = lineCount
        }
    }

    /// Immutable gutter entries with O(1) lookup for dense and resident payloads.
    ///
    /// Resident payloads store only semantic exceptions. Every other buffer line resolves to
    /// the protocol baseline of a normal row with no sign, without allocating a document-sized
    /// array on each update.
    public struct GutterEntries: RandomAccessCollection, Sendable {
        /// Integer position used by the collection interface.
        public typealias Index = Int
        /// Gutter entry returned for a dense row or resident buffer line.
        public typealias Element = GutterEntry

        private enum Storage: Sendable {
            case dense([GutterEntry])
            case resident(identity: ResidentGutterIdentity, overrides: [UInt32: GutterEntry])
        }

        private let storage: Storage

        /// Wraps a dense visual-row gutter payload.
        public init(_ entries: [GutterEntry]) {
            storage = .dense(entries)
        }

        /// Creates a sparse resident entry collection when every override names a unique line
        /// inside the declared baseline.
        public static func resident(
            contentEpoch: UInt32,
            lineCount: UInt32,
            overrides: [GutterEntry]
        ) -> GutterEntries? {
            var byLine: [UInt32: GutterEntry] = [:]
            byLine.reserveCapacity(overrides.count)
            for entry in overrides {
                guard entry.bufLine < lineCount, byLine.updateValue(entry, forKey: entry.bufLine) == nil else {
                    return nil
                }
            }
            return GutterEntries(storage: .resident(
                identity: ResidentGutterIdentity(contentEpoch: contentEpoch, lineCount: lineCount),
                overrides: byLine
            ))
        }

        private init(storage: Storage) {
            self.storage = storage
        }

        /// First valid collection position.
        public var startIndex: Int { 0 }

        /// Position after the last dense row or resident buffer line.
        public var endIndex: Int {
            switch storage {
            case .dense(let entries):
                entries.count
            case .resident(let identity, _):
                Int(identity.lineCount)
            }
        }

        /// Returns a dense entry by visual-row index or a resident entry by buffer-line index.
        public subscript(position: Int) -> GutterEntry {
            precondition(indices.contains(position), "gutter entry index out of bounds")
            switch storage {
            case .dense(let entries):
                return entries[position]
            case .resident(_, let overrides):
                let line = UInt32(position)
                return overrides[line] ?? GutterEntry(
                    bufLine: line, displayType: .normal, signType: .none
                )
            }
        }

        /// Resident identity used to validate retained updates. Dense payloads have no identity.
        public var residentIdentity: ResidentGutterIdentity? {
            switch storage {
            case .dense:
                nil
            case .resident(let identity, _):
                identity
            }
        }

        /// Sparse resident overrides in ascending row order. Dense payloads return nil.
        public var residentOverrides: [GutterEntry]? {
            switch storage {
            case .dense:
                nil
            case .resident(_, let overrides):
                overrides.values.sorted { $0.bufLine < $1.bufLine }
            }
        }

        /// Returns the entry for one absolute row-store index without materializing the resident baseline.
        public func entry(rowIndex: Int) -> GutterEntry? {
            switch storage {
            case .dense(let entries):
                guard entries.indices.contains(rowIndex) else { return nil }
                return entries[rowIndex]
            case .resident(let identity, let overrides):
                guard rowIndex >= 0, UInt64(rowIndex) < UInt64(identity.lineCount) else { return nil }
                let line = UInt32(rowIndex)
                return overrides[line] ?? GutterEntry(
                    bufLine: line, displayType: .normal, signType: .none
                )
            }
        }
    }

    public enum AuthoredGutterRole: UInt8, Sendable {
        case pending, deletion, kept, you, shared
    }

    public struct AuthoredGutterRegion: Hashable, Sendable {
        public let role: AuthoredGutterRole
        public let unit: UInt64
        public let firstLine: UInt32
        public let firstColumn: UInt32
        public let lastLine: UInt32

        public init(role: AuthoredGutterRole, unit: UInt64, firstLine: UInt32, firstColumn: UInt32, lastLine: UInt32) {
            self.role = role
            self.unit = unit
            self.firstLine = firstLine
            self.firstColumn = firstColumn
            self.lastLine = lastLine
        }

        fileprivate static func precedes(_ first: Self, _ second: Self) -> Bool {
            (first.firstLine, first.firstColumn, first.role.rawValue, first.unit, first.lastLine) <
                (second.firstLine, second.firstColumn, second.role.rawValue, second.unit, second.lastLine)
        }
    }

    public struct GutterAuthorship: Sendable {
        fileprivate struct IndexedRegion: Sendable {
            let region: AuthoredGutterRegion
            let maxLast: UInt32
        }

        public let revision: UInt64
        fileprivate let index: [IndexedRegion]

        public var isEmpty: Bool { index.isEmpty }

        /// Returns the committed strand on a source line, not the visual row index.
        public func region(at line: UInt32, pin: Bool, continuation: Bool) -> (region: AuthoredGutterRegion, head: Bool, shared: Bool)? {
            var low = 0
            var high = index.count
            while low < high {
                let mid = low + (high - low) / 2
                if index[mid].maxLast < line {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            var best: AuthoredGutterRegion?
            var priority = 0
            var you = false
            for entry in index[low...] {
                let region = entry.region
                if region.firstLine > line { break }
                if region.lastLine < line || (continuation && region.role == .deletion) { continue }
                let rank: Int
                switch region.role {
                case .you:
                    you = true
                    rank = 1
                case .kept:
                    rank = 2
                case .shared:
                    you = true
                    rank = 3
                case .pending, .deletion:
                    if region.firstLine == line && !continuation { rank = 6 }
                    else { rank = pin ? 5 : 4 }
                }
                if rank > priority {
                    best = region
                    priority = rank
                }
            }
            guard let best else { return nil }
            return (best, priority >= 5, you && priority >= 3)
        }
    }

    public enum GutterAuthorshipUpdate: Sendable {
        case snapshot(revision: UInt64, regions: [AuthoredGutterRegion])
        case retain(revision: UInt64)
        case patch(base: UInt64, revision: UInt64, added: [AuthoredGutterRegion], removed: [AuthoredGutterRegion])

        func resolved(reusing previous: GutterAuthorship?, sourceLineCount: UInt32?) -> GutterAuthorship? {
            switch self {
            case .snapshot(let revision, let added):
                return replacing(revision: revision, previous: [], added: added, removed: [], sourceLineCount: sourceLineCount)
            case .retain(let revision):
                guard let previous, previous.revision == revision,
                      Self.fits(previous.index.last?.maxLast, sourceLineCount) else { return nil }
                return previous
            case .patch(let base, let revision, let added, let removed):
                guard let previous, previous.revision == base else { return nil }
                if added.isEmpty && removed.isEmpty {
                    guard Self.fits(previous.index.last?.maxLast, sourceLineCount) else { return nil }
                    return GutterAuthorship(revision: revision, index: previous.index)
                }
                return replacing(revision: revision, previous: previous.index, added: added,
                                 removed: removed, sourceLineCount: sourceLineCount)
            }
        }

        private static func fits(_ lastLine: UInt32?, _ sourceLineCount: UInt32?) -> Bool {
            guard let lastLine, let sourceLineCount else { return true }
            return lastLine < sourceLineCount
        }

        private func replacing(
            revision: UInt64, previous: [GutterAuthorship.IndexedRegion],
            added: [AuthoredGutterRegion], removed: [AuthoredGutterRegion], sourceLineCount: UInt32?
        ) -> GutterAuthorship? {
            guard removed.count <= previous.count else { return nil }
            var removals = Set(removed)
            guard removals.count == removed.count else { return nil }
            let additions = added.sorted(by: AuthoredGutterRegion.precedes)
            var index: [GutterAuthorship.IndexedRegion] = []
            index.reserveCapacity(previous.count - removed.count + added.count)
            var next = 0
            func append(_ region: AuthoredGutterRegion) -> Bool {
                guard Self.fits(region.lastLine, sourceLineCount), index.last?.region != region else { return false }
                let maxLast = max(region.lastLine, index.last?.maxLast ?? 0)
                index.append(.init(region: region, maxLast: maxLast))
                return true
            }
            for entry in previous where removals.remove(entry.region) == nil {
                while next < additions.count && AuthoredGutterRegion.precedes(additions[next], entry.region) {
                    guard append(additions[next]) else { return nil }
                    next += 1
                }
                guard append(entry.region) else { return nil }
            }
            guard removals.isEmpty else { return nil }
            for region in additions[next...] {
                guard append(region) else { return nil }
            }
            return GutterAuthorship(revision: revision, index: index)
        }
    }

    /// One scrollbar overview mark: a source line where a diagnostic starts and the most severe severity there.
    public struct DiagnosticOverviewMark: Sendable, Equatable {
        public let line: UInt32
        public let severity: GUIDiagnosticSeverity

        public init(line: UInt32, severity: GUIDiagnosticSeverity) {
            self.line = line
            self.severity = severity
        }
    }

    /// The whole document's diagnostics for the scrollbar overview, from one publication revision.
    ///
    /// Marks are in strictly ascending line order. The gutter carries them for windowed and resident panes alike,
    /// so the overview never depends on which rows the frontend holds.
    public struct DiagnosticOverview: Sendable, Equatable {
        public let revision: UInt64
        public let marks: [DiagnosticOverviewMark]

        public init(revision: UInt64, marks: [DiagnosticOverviewMark]) {
            self.revision = revision
            self.marks = marks
        }
    }

    /// How one gutter command carries the overview: the whole overview, or the committed one of the same revision.
    public enum DiagnosticOverviewUpdate: Sendable, Equatable {
        case replace(DiagnosticOverview)
        case retain(revision: UInt64)
    }

    /// A signed review row's number-column mark, keyed by exact visual row ID.
    public enum GutterReviewMark: UInt8, Sendable {
        case removed = 1
        case added = 2
    }

    /// Gutter data for one window, including its screen position.
    /// One message per window arrives each frame.
    public struct WindowGutter: Sendable {
        /// Window ID matching the gui_window_content (0x80) windowId.
        public let windowId: UInt16
        /// Screen row where this window's content area begins.
        public let contentRow: UInt16
        /// Screen column where this window's content area begins.
        public let contentCol: UInt16
        /// Height of this window's content area in rows.
        public let contentHeight: UInt16
        /// Whether this is the active (focused) window.
        public let isActive: Bool
        /// Width of this window's content area in columns.
        public let contentWidth: UInt16

        public let cursorLine: UInt32
        public let cursorDiagnostic: String?
        public let lineNumberStyle: LineNumberStyle
        public let lineNumberWidth: UInt8
        public let signColWidth: UInt8
        public let entries: GutterEntries
        public let authorship: GutterAuthorship?
        /// The document's diagnostics for the scrollbar overview, or nil when it has none.
        public let diagnosticOverview: DiagnosticOverview?
        public let reviewMarks: [UInt64: GutterReviewMark]

        /// Creates resolved gutter state from dense visual-row entries.
        public init(windowId: UInt16, contentRow: UInt16, contentCol: UInt16, contentHeight: UInt16, isActive: Bool, contentWidth: UInt16, cursorLine: UInt32, lineNumberStyle: LineNumberStyle, lineNumberWidth: UInt8, signColWidth: UInt8, entries: [GutterEntry]) {
            self.init(
                windowId: windowId, contentRow: contentRow, contentCol: contentCol,
                contentHeight: contentHeight, isActive: isActive, contentWidth: contentWidth,
                cursorLine: cursorLine, lineNumberStyle: lineNumberStyle,
                lineNumberWidth: lineNumberWidth, signColWidth: signColWidth,
                entries: GutterEntries(entries)
            )
        }

        /// Creates resolved gutter state from an immutable entry collection.
        public init(windowId: UInt16, contentRow: UInt16, contentCol: UInt16, contentHeight: UInt16, isActive: Bool, contentWidth: UInt16, cursorLine: UInt32, lineNumberStyle: LineNumberStyle, lineNumberWidth: UInt8, signColWidth: UInt8, entries: GutterEntries, authorship: GutterAuthorship? = nil, cursorDiagnostic: String? = nil, diagnosticOverview: DiagnosticOverview? = nil, reviewMarks: [UInt64: GutterReviewMark] = [:]) {
            self.windowId = windowId
            self.contentRow = contentRow
            self.contentCol = contentCol
            self.contentHeight = contentHeight
            self.isActive = isActive
            self.contentWidth = contentWidth
            self.cursorLine = cursorLine
            self.cursorDiagnostic = cursorDiagnostic
            self.lineNumberStyle = lineNumberStyle
            self.lineNumberWidth = lineNumberWidth
            self.signColWidth = signColWidth
            self.entries = entries
            self.authorship = authorship
            self.diagnosticOverview = diagnosticOverview
            self.reviewMarks = reviewMarks
        }
    }

    /// Entry-state transition carried by one decoded gutter command.
    public enum GutterEntryUpdate: Sendable {
        case replace(GutterEntries)
        case retainResident(ResidentGutterIdentity)
    }

    /// Decoded gutter metadata plus an unresolved replacement or retain transition.
    ///
    /// A retain transition is never committed directly. The frame transaction must resolve it
    /// against a resident gutter with the same window, content epoch, and line count.
    public struct WindowGutterUpdate: Sendable {
        public let windowId: UInt16
        public let contentRow: UInt16
        public let contentCol: UInt16
        public let contentHeight: UInt16
        public let isActive: Bool
        public let contentWidth: UInt16
        public let cursorLine: UInt32
        public let cursorDiagnostic: String?
        public let lineNumberStyle: LineNumberStyle
        public let lineNumberWidth: UInt8
        public let signColWidth: UInt8
        public let entryUpdate: GutterEntryUpdate
        public let authorshipUpdate: GutterAuthorshipUpdate?
        public let diagnosticOverviewUpdate: DiagnosticOverviewUpdate?
        /// Complete visual-mark replacement, independent of resident entry retention.
        public let reviewMarks: [UInt64: GutterReviewMark]

        /// Creates one unresolved gutter transition from decoded wire fields.
        public init(windowId: UInt16, contentRow: UInt16, contentCol: UInt16, contentHeight: UInt16, isActive: Bool, contentWidth: UInt16, cursorLine: UInt32, lineNumberStyle: LineNumberStyle, lineNumberWidth: UInt8, signColWidth: UInt8, entryUpdate: GutterEntryUpdate, authorshipUpdate: GutterAuthorshipUpdate? = nil, cursorDiagnostic: String? = nil, diagnosticOverviewUpdate: DiagnosticOverviewUpdate? = nil, reviewMarks: [UInt64: GutterReviewMark] = [:]) {
            self.windowId = windowId
            self.contentRow = contentRow
            self.contentCol = contentCol
            self.contentHeight = contentHeight
            self.isActive = isActive
            self.contentWidth = contentWidth
            self.cursorLine = cursorLine
            self.cursorDiagnostic = cursorDiagnostic
            self.lineNumberStyle = lineNumberStyle
            self.lineNumberWidth = lineNumberWidth
            self.signColWidth = signColWidth
            self.entryUpdate = entryUpdate
            self.authorshipUpdate = authorshipUpdate
            self.diagnosticOverviewUpdate = diagnosticOverviewUpdate
            self.reviewMarks = reviewMarks
        }

        /// Creates a replacement transition from resolved gutter state.
        public init(replacing gutter: WindowGutter) {
            self.init(
                windowId: gutter.windowId, contentRow: gutter.contentRow,
                contentCol: gutter.contentCol, contentHeight: gutter.contentHeight,
                isActive: gutter.isActive, contentWidth: gutter.contentWidth,
                cursorLine: gutter.cursorLine, lineNumberStyle: gutter.lineNumberStyle,
                lineNumberWidth: gutter.lineNumberWidth, signColWidth: gutter.signColWidth,
                entryUpdate: .replace(gutter.entries),
                authorshipUpdate: gutter.authorship.map { .snapshot(revision: $0.revision, regions: $0.index.map(\.region)) },
                cursorDiagnostic: gutter.cursorDiagnostic,
                diagnosticOverviewUpdate: gutter.diagnosticOverview.map { .replace($0) },
                reviewMarks: gutter.reviewMarks
            )
        }

        /// Returns replacement entries for decoder and compatibility tests.
        public var replacementEntries: GutterEntries? {
            guard case .replace(let entries) = entryUpdate else { return nil }
            return entries
        }

        /// Resolves this wire transition into immutable presentation state.
        public func resolved(reusing previous: WindowGutter?) -> WindowGutter? {
            let entries: GutterEntries
            switch entryUpdate {
            case .replace(let replacement):
                entries = replacement
            case .retainResident(let identity):
                guard previous?.windowId == windowId,
                      previous?.entries.residentIdentity == identity,
                      let previousEntries = previous?.entries else { return nil }
                entries = previousEntries
            }

            let authorship: GutterAuthorship?
            if let authorshipUpdate {
                let identity = entries.residentIdentity
                let sameSource = identity != nil && previous?.windowId == windowId &&
                    identity?.contentEpoch == previous?.entries.residentIdentity?.contentEpoch
                guard let resolved = authorshipUpdate.resolved(
                    reusing: sameSource ? previous?.authorship : nil,
                    sourceLineCount: identity?.lineCount
                ) else { return nil }
                authorship = resolved
            } else {
                authorship = nil
            }

            // A retained overview names the revision this window already committed; anything else rejects the frame.
            let diagnosticOverview: DiagnosticOverview?
            switch diagnosticOverviewUpdate {
            case nil:
                diagnosticOverview = nil
            case .replace(let overview):
                diagnosticOverview = overview
            case .retain(let revision):
                guard previous?.windowId == windowId, let committed = previous?.diagnosticOverview,
                      committed.revision == revision else { return nil }
                diagnosticOverview = committed
            }

            return WindowGutter(
                windowId: windowId, contentRow: contentRow, contentCol: contentCol,
                contentHeight: contentHeight, isActive: isActive, contentWidth: contentWidth,
                cursorLine: cursorLine, lineNumberStyle: lineNumberStyle,
                lineNumberWidth: lineNumberWidth, signColWidth: signColWidth,
                entries: entries, authorship: authorship, cursorDiagnostic: cursorDiagnostic,
                diagnosticOverview: diagnosticOverview, reviewMarks: reviewMarks
            )
        }
    }

    // MARK: - Prompt completion

    /// Inline completion popup for the agent prompt (mention or slash command).
    public struct PromptCompletion: Sendable {
        /// 0 = mention (@file), 1 = slash (/command).
        public let type: UInt8
        public let selected: UInt8
        public let anchorLine: UInt16
        public let anchorCol: UInt16
        public let candidates: [(name: String, description: String)]

        public init(type: UInt8, selected: UInt8, anchorLine: UInt16, anchorCol: UInt16, candidates: [(name: String, description: String)]) {
            self.type = type
            self.selected = selected
            self.anchorLine = anchorLine
            self.anchorCol = anchorCol
            self.candidates = candidates
        }
    }

    // MARK: - Agent chat

    /// A styled text run for GUI rendering. Carries pre-computed colors from the BEAM.
    public struct StyledTextRun: Sendable {
        public let text: String
        public let fgR: UInt8
        public let fgG: UInt8
        public let fgB: UInt8
        public let bgR: UInt8
        public let bgG: UInt8
        public let bgB: UInt8
        public let bold: Bool
        public let italic: Bool
        public let underline: Bool
        public let code: Bool
        public let linkURL: String?

        public init(text: String, fgR: UInt8, fgG: UInt8, fgB: UInt8, bgR: UInt8, bgG: UInt8, bgB: UInt8, bold: Bool, italic: Bool, underline: Bool, code: Bool = false, linkURL: String? = nil) {
            self.text = text
            self.fgR = fgR
            self.fgG = fgG
            self.fgB = fgB
            self.bgR = bgR
            self.bgG = bgG
            self.bgB = bgB
            self.bold = bold
            self.italic = italic
            self.underline = underline
            self.code = code
            self.linkURL = linkURL
        }
    }

    /// A group of independent gui_agent_help keybindings.
    public struct HelpGroup: Sendable {
        public let title: String
        public let bindings: [(key: String, description: String)]

        public init(title: String, bindings: [(key: String, description: String)]) {
            self.title = title
            self.bindings = bindings
        }
    }

    /// Semantic markdown block kind from gui_agent_chat assistant_markdown messages.
    public enum AgentMarkdownBlockKind: UInt8, Sendable {
        case paragraph = 0x01
        case heading = 0x02
        case listItem = 0x03
        case blockquote = 0x04
        case rule = 0x05
        case spacer = 0x06
        case codeBlock = 0x07
    }

    /// BEAM-authored semantic markdown block. Frontends render this structure directly and never infer block semantics from styled-run flags.
    public struct AgentMarkdownBlock: Sendable, Identifiable {
        public let id: UInt32
        public let kind: AgentMarkdownBlockKind
        public let flags: UInt8
        public let lines: [[StyledTextRun]]
        public let level: UInt8
        public let indent: UInt8
        public let ordered: Bool
        public let ordinal: UInt32
        public let height: UInt8
        public let language: String
        public let label: String
        public let targetPath: String
        public let capabilityFlags: UInt8

        public var isComplete: Bool { flags & 0x01 != 0 }

        public init(id: UInt32, kind: AgentMarkdownBlockKind, flags: UInt8, lines: [[StyledTextRun]], level: UInt8, indent: UInt8, ordered: Bool, ordinal: UInt32, height: UInt8, language: String, label: String, targetPath: String, capabilityFlags: UInt8) {
            self.id = id
            self.kind = kind
            self.flags = flags
            self.lines = lines
            self.level = level
            self.indent = indent
            self.ordered = ordered
            self.ordinal = ordinal
            self.height = height
            self.language = language
            self.label = label
            self.targetPath = targetPath
            self.capabilityFlags = capabilityFlags
        }
    }

    public struct RetainedOutputOffer: Equatable, Sendable {
        public let high: UInt64
        public let low: UInt64

        public init(high: UInt64, low: UInt64) {
            self.high = high
            self.low = low
        }
    }

    /// The verified filename and opaque source identity offered for this transcript row.
    public struct TranscriptSourceOffer: Equatable, Sendable {
        public let high: UInt64
        public let low: UInt64
        public let label: String

        public init(high: UInt64, low: UInt64, label: String) {
            self.high = high
            self.low = low
            self.label = label
        }
    }

    /// The action and opaque identity offered by the BEAM for a tool stopped without a working folder.
    public struct FolderRecoveryOffer: Equatable, Sendable {
        public let high: UInt64
        public let low: UInt64
        public let label: String
        public let keyHint: String

        public init(high: UInt64, low: UInt64, label: String, keyHint: String) {
            self.high = high
            self.low = low
            self.label = label
            self.keyHint = keyHint
        }
    }

    /// A tool call's sentence, shared state byte and optional recovery action; frontends render them as sent.
    public struct ToolStep: Equatable, Sendable {
        public let text: String
        public let state: UInt8
        public let folderRecovery: FolderRecoveryOffer?

        public init(text: String = "", state: UInt8 = 0, folderRecovery: FolderRecoveryOffer? = nil) {
            self.text = text
            self.state = state
            self.folderRecovery = folderRecovery
        }
    }

    /// A chat message from gui_agent_transcript, with a stable BEAM-assigned ID.
    public struct ChatMessage: Sendable {
        /// Stable uint32 ID assigned by the BEAM. Persists across streaming updates.
        public let beamId: UInt32
        public let content: ChatMessageContent
        public let retainedOutputOffer: RetainedOutputOffer?
        public let sourceOffer: TranscriptSourceOffer?

        public init(beamId: UInt32, content: ChatMessageContent, retainedOutputOffer: RetainedOutputOffer? = nil, sourceOffer: TranscriptSourceOffer? = nil) {
            self.beamId = beamId
            self.content = content
            self.retainedOutputOffer = retainedOutputOffer
            self.sourceOffer = sourceOffer
        }
    }

    /// The payload of a chat message (type-specific data).
    public enum ChatMessageContent: Sendable {
        case user(text: String)
        case assistant(text: String)
        /// Assistant message with pre-styled text runs from tree-sitter.
        case styledAssistant(lines: [[StyledTextRun]])
        /// Assistant message with BEAM-authored semantic markdown blocks.
        case assistantMarkdown(blocks: [AgentMarkdownBlock])
        case thinking(text: String, collapsed: Bool)
        case toolCall(name: String, summary: String, status: UInt8, isError: Bool, collapsed: Bool, autoApprovedScope: UInt8, durationMs: UInt32, result: String, previewKind: UInt8, previewLines: [String], step: ToolStep = ToolStep())
        /// Tool call with pre-styled result runs from tree-sitter.
        case styledToolCall(name: String, summary: String, status: UInt8, isError: Bool, collapsed: Bool, autoApprovedScope: UInt8, durationMs: UInt32, resultLines: [[StyledTextRun]], previewKind: UInt8, previewLines: [String], step: ToolStep = ToolStep())
        case approvalToolCall(name: String, summary: String, toolCallId: String, sessionId: String, requestId: String, previewKind: UInt8, previewLines: [String])
        case system(text: String, isError: Bool)
        case usage(input: UInt32, output: UInt32, cacheRead: UInt32, cacheWrite: UInt32, costMicros: UInt32)
    }

    // MARK: - Edit timeline

    public struct TimelineEntry: Sendable, Identifiable {
        public var entryID: String
        public let index: UInt8
        public let toolName: String
        public let timestampDelta: UInt32

        public var id: String { entryID }

        public init(entryID: String, index: UInt8, toolName: String, timestampDelta: UInt32) {
            self.entryID = entryID
            self.index = index
            self.toolName = toolName
            self.timestampDelta = timestampDelta
        }
    }

    public struct TimelineFile: Sendable, Identifiable, Equatable {
        public let path: String
        public let entryCount: UInt8
        public let linesAdded: UInt32
        public let linesRemoved: UInt32
        public let reviewStatus: UInt8

        public var id: String { path }

        public init(path: String, entryCount: UInt8, linesAdded: UInt32, linesRemoved: UInt32, reviewStatus: UInt8) {
            self.path = path
            self.entryCount = entryCount
            self.linesAdded = linesAdded
            self.linesRemoved = linesRemoved
            self.reviewStatus = reviewStatus
        }
    }

    // MARK: - Extension overlays

    /// An overlay entry from an extension, decoded from gui_extension_overlay (0x9C).
    public struct ExtensionOverlayEntry: Sendable, Identifiable, Equatable {
        public let extensionName: String
        public let overlayID: String
        public let windowID: UInt16
        public let row: UInt16
        public let col: UInt16
        public let shape: UInt8
        public let colorR: UInt8
        public let colorG: UInt8
        public let colorB: UInt8
        public let opacity: UInt8
        public let content: String

        public var id: String { "\(extensionName):\(overlayID)" }

        public init(extensionName: String, overlayID: String, windowID: UInt16, row: UInt16, col: UInt16, shape: UInt8, colorR: UInt8, colorG: UInt8, colorB: UInt8, opacity: UInt8, content: String) {
            self.extensionName = extensionName
            self.overlayID = overlayID
            self.windowID = windowID
            self.row = row
            self.col = col
            self.shape = shape
            self.colorR = colorR
            self.colorG = colorG
            self.colorB = colorB
            self.opacity = opacity
            self.content = content
        }
    }

    // MARK: - Extension panels

    /// A content block in an extension panel.
    public enum PanelContentBlock: Sendable {
        case text(String)
        case styledText(runs: [(text: String, r: UInt8, g: UInt8, b: UInt8, bold: Bool, italic: Bool)])
        case table(columns: [String], rows: [[String]], selected: UInt16)
        case keyValue(pairs: [(key: String, value: String)])
        case separator
        case progress(label: String, percent: Float)
        case tree(nodes: [PanelTreeNode])
        case unknown
    }

    /// A tree node in an extension panel.
    public struct PanelTreeNode: Sendable {
        public let label: String
        public let expanded: Bool
        public let children: [PanelTreeNode]

        public init(label: String, expanded: Bool, children: [PanelTreeNode]) {
            self.label = label
            self.expanded = expanded
            self.children = children
        }
    }

    /// A panel registered by an extension.
    public struct ExtensionPanelEntry: Sendable, Identifiable {
        public let extensionName: String
        public let panelID: String
        public let title: String
        public let position: UInt8
        public let sizeType: UInt8
        public let sizeValue: UInt8
        public let visible: Bool
        public let blocks: [PanelContentBlock]

        public var id: String { "\(extensionName):\(panelID)" }

        public init(extensionName: String, panelID: String, title: String, position: UInt8, sizeType: UInt8, sizeValue: UInt8, visible: Bool, blocks: [PanelContentBlock]) {
            self.extensionName = extensionName
            self.panelID = panelID
            self.title = title
            self.position = position
            self.sizeType = sizeType
            self.sizeValue = sizeValue
            self.visible = visible
            self.blocks = blocks
        }
    }
}

/// Cursor shape matching the protocol constants.
public enum CursorShape: UInt8, Sendable {
    case block = 0x00
    case beam = 0x01
    case underline = 0x02
}

/// Indent guide data from the BEAM (opcode 0x91).
public struct IndentGuideData: Sendable {
    public let windowId: UInt16
    public let tabWidth: UInt8
    /// Character column of the active guide. 0xFFFF = no active guide.
    public let activeGuideCol: UInt16
    /// Character columns where guides appear (content-relative, not screen-relative).
    public let guideCols: [UInt16]
    /// Per visible line indent level. Empty if the sender omitted per-line data (legacy); renderer falls back to full-height guides.
    public let lineIndentLevels: [UInt8]

    public init(windowId: UInt16, tabWidth: UInt8, activeGuideCol: UInt16, guideCols: [UInt16], lineIndentLevels: [UInt8]) {
        self.windowId = windowId
        self.tabWidth = tabWidth
        self.activeGuideCol = activeGuideCol
        self.guideCols = guideCols
        self.lineIndentLevels = lineIndentLevels
    }
}
