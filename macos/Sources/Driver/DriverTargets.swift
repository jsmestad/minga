#if DEBUG
import CoreGraphics
import Foundation
import MingaUI

/// One element of a driven window's accessibility tree, in window points with a top-left origin.
struct DriverNode: Equatable, Sendable {
    var parent: Int?
    var role: String
    var label: String
    var value: String = ""
    var identifier: String = ""
    var frame: CGRect
    /// The surface this element and everything inside it belong to, when the element says so itself: the root element of an alert, sheet or popover window (#4742).
    var surface: String?
}

/// An open overlay that takes every click outside `panel`.
struct DriverModal: Equatable, Sendable {
    let panel: CGRect
    let description: String
}

/// A split divider the editor draws between panes, which a pointer drags to resize the split (#4742).
struct DriverDivider: Equatable, Sendable {
    /// The divider's hit band in window points, top-left origin.
    let frame: CGRect
    let vertical: Bool
}

/// Something on screen that an action can name instead of a position (#4664).
///
/// The name is `surface/role:label`, for example `filetree/row:lib/ledger` or `picker/item:project_search.ex`. It is built from what the element is, never from where it sits, so it stays the same across frames and window sizes. When several targets would share a name, each gets `#n` in visual order, top to bottom, then leading to trailing.
struct DriverTarget: Equatable, Sendable {
    let name: String
    let surface: String
    let role: String
    let label: String
    /// Window points, top-left origin.
    let frame: CGRect
    /// The accessibility node the target is, or nil for an anatomy part that is not an element of its own.
    let node: Int?
    /// The surface whose elements draw this target, so landing on one of them reaches it: a split divider is drawn by the editor between its panes (#4742).
    var host: String?
    /// The key printed next to this which-key action, when the target represents a row.
    var keyHint: String?
    var isAmbiguous = false

    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    var json: [String: Any] {
        var result: [String: Any] = [
            "name": name, "surface": surface, "role": role, "label": label,
            "frame": [frame.minX, frame.minY, frame.width, frame.height].map { (Double($0) * 2).rounded() / 2 },
        ]
        if let keyHint { result["keyHint"] = keyHint }
        return result
    }
}

enum DriverTargetError: Error, Equatable, CustomStringConvertible {
    case unknown(name: String, near: [String])
    case outside(name: String)
    case covered(name: String, by: String)
    case staleReference

    var description: String {
        switch self {
        case .unknown(let name, let near):
            near.isEmpty
                ? "no target named \(name) is on screen; list_targets names every one"
                : "no target named \(name) is on screen; similar: \(near.joined(separator: ", "))"
        case .outside(let name):
            "the centre of \(name) is outside the window"
        case .covered(let name, let by):
            "\(name) is covered at its centre by \(by)"
        case .staleReference:
            "the target reference no longer matches the listed control; no input was sent. Refresh list_targets and use the new targetRef"
        }
    }
}

/// The one resolver behind `list_targets` and every action that takes a `target`, so a name that is listed is a name that can be clicked (#4664).
///
/// Targets come from the facts a capture already exports: the window's accessibility tree and the anatomy parts the chrome tags. An element names its target through its accessibility identifier when a rule below knows it (a file tree row carries its project path), otherwise through its role and label under the nearest surface its ancestors name.
@MainActor
enum DriverTargets {
    /// How an accessibility identifier names a target. `label` nil takes the element's accessibility label; otherwise the identifier's text after the prefix, or the fixed text given.
    struct Rule: Sendable {
        enum Label: Sendable { case accessibility, suffix, fixed(String) }
        let prefix: String
        let surface: String
        let role: String
        var label: Label = .accessibility
        /// Matches only when the identifier also contains this text (act-menu ids carry an offer id before it).
        var contains: String?
    }

    static let rules: [Rule] = [
        Rule(prefix: "filetree-row-", surface: "filetree", role: "row", label: .suffix),
        Rule(prefix: "minga.file-tree.inline-edit", surface: "filetree", role: "field", label: .fixed("name")),
        Rule(prefix: "picker-choice-", surface: "picker", role: "item"),
        Rule(prefix: "minga.picker.query", surface: "picker", role: "field", label: .fixed("query")),
        Rule(prefix: "minga.search.query", surface: "search", role: "field", label: .fixed("query")),
        Rule(prefix: "minga.editor.", surface: "editor", role: "pane"),
        Rule(prefix: "completion-choice-", surface: "completion", role: "item"),
        Rule(prefix: "minibuffer-choice-", surface: "minibuffer", role: "item"),
        Rule(prefix: "act-menu-", surface: "actmenu", role: "item", contains: "-action-"),
        Rule(prefix: "act-menu-", surface: "actmenu", role: "field", label: .fixed("filter"), contains: "-filter"),
        Rule(prefix: "git-file-", surface: "git", role: "file"),
        Rule(prefix: "git-section-", surface: "git", role: "section"),
        Rule(prefix: "workspace-switcher", surface: "workspace", role: "switcher", label: .fixed("switcher")),
        Rule(prefix: "workspace-agent-button", surface: "workspace", role: "button", label: .fixed("agent")),
        Rule(prefix: "workspace-row-", surface: "workspace", role: "row"),
        Rule(prefix: "resync-retry-button", surface: "resync", role: "button", label: .fixed("retry")),
    ]

    /// Container identifiers that name the surface of the elements inside them.
    static let surfaces: [String: String] = [
        "file-tree": "filetree",
        "sidebar": "sidebar",
        "workspace-header": "workspace",
        "workspace-tabbar": "tabbar",
        "editor-hover-details": "hover",
        "protocol-error-overlay": "error",
    ]

    /// Accessibility roles a pointer can act on.
    static let actionableRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXLink", "AXMenuItem",
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXCell", "AXRow", "AXDisclosureTriangle",
        "AXTab", "AXSlider", "AXIncrementor", "AXSegmentedControl",
    ]

    /// Anatomy parts a pointer can act on. A part that is an accessibility element too is listed once, as the element.
    static let actionableParts: Set<String> = [
        "whichKey.entry", "modeline.segment", "notice.action", "hover.openAction", "hover.actions",
        "actMenu.row", "actMenu.decision", "listRow", "emptyState.actionLabel", "drawer.hint",
    ]

    // MARK: - Listing

    /// Every target whose centre is in the window, covered or not, in visual order. `list_targets` shows the ones a pointer reaches (`DriverTargets.listed`); naming the others fails with what covers them.
    static func resolve(nodes: [DriverNode], parts: [AnatomyPartFrame], bounds: CGRect,
                        dividers: [DriverDivider] = []) -> [DriverTarget] {
        let partNames = Set(parts.map(\.name))
        var drafts: [Draft] = []
        for (index, node) in nodes.enumerated() {
            guard visible(node.frame, in: bounds), let draft = draft(for: index, in: nodes, partNames: partNames) else { continue }
            drafts.append(draft)
        }
        for part in parts where actionableParts.contains(part.name) && visible(part.frame, in: bounds) {
            // A part whose centre an element target covers (a which-key entry's button) is that target.
            let center = CGPoint(x: part.frame.midX, y: part.frame.midY)
            if drafts.contains(where: { $0.node != nil && $0.frame.insetBy(dx: -0.5, dy: -0.5).contains(center) }) { continue }
            guard let (surface, role) = partName(part.name), let label = clean(part.text ?? ""), !label.isEmpty else { continue }
            drafts.append(Draft(surface: surface, role: role ?? "part", label: label, frame: part.frame, node: nil))
        }
        for divider in dividers where visible(divider.frame, in: bounds) {
            drafts.append(Draft(surface: "editor", role: "divider", label: divider.vertical ? "vertical" : "horizontal",
                                frame: divider.frame, node: nil, host: "editor"))
        }
        return named(drafts, whichKeys: parts.filter { $0.name == "whichKey.entryKey" })
    }

    /// The target `name` names, or why there is none.
    static func find(_ name: String, in targets: [DriverTarget]) throws -> DriverTarget {
        if let target = targets.first(where: { $0.name == name }) { return target }
        let wanted = name.lowercased()
        let base = wanted.split(separator: "#").first.map(String.init) ?? wanted
        let near = targets.map(\.name).filter { candidate in
            let lower = candidate.lowercased()
            return lower.hasPrefix(base + "#") || lower == base || lower.contains(labelPart(base))
        }
        throw DriverTargetError.unknown(name: name, near: Array(near.prefix(5)))
    }

    /// Fails unless a pointer at the target's centre lands on the target: `hit` is the deepest element the window's accessibility hit test finds there.
    ///
    /// The point passes when the hit element is the target or inside it, or is a container that holds the target, where the hit test stopped short of the target. Anything drawn over the target that is an element of its own is hit instead, so the point fails, naming it. An anatomy part that is not an element passes the same way by frame: the hit element lies within the part, or contains it without being some other target.
    static func checkReachable(_ target: DriverTarget, hit: Int?, nodes: [DriverNode], targets: [DriverTarget],
                               bounds: CGRect, modals: [DriverModal] = []) throws {
        guard bounds.contains(target.center) else { throw DriverTargetError.outside(name: target.name) }
        // A modal overlay's click-catching layer is hidden from accessibility, so the hit test cannot see it; the panel's frame says where it lets clicks through.
        if let modal = modals.first(where: { !$0.panel.insetBy(dx: -0.5, dy: -0.5).contains(target.center) }) {
            throw DriverTargetError.covered(name: target.name, by: modal.description)
        }
        guard let hit else { throw DriverTargetError.covered(name: target.name, by: "nothing that takes a pointer") }
        let hitChain = ancestors(of: hit, in: nodes)
        if let node = target.node {
            if hitChain.contains(node) || ancestors(of: node, in: nodes).contains(hit) { return }
        } else {
            let hitFrame = nodes[hit].frame
            if target.frame.insetBy(dx: -0.5, dy: -0.5).contains(hitFrame) { return }
            let covering = targets.filter { $0.node.map(hitChain.contains) ?? false }
            if hitFrame.insetBy(dx: -0.5, dy: -0.5).contains(target.frame), covering.isEmpty { return }
            // A target its host draws (a divider between editor panes) is reached through the host's own elements, or a container that holds its centre.
            if let host = target.host {
                if !covering.isEmpty, covering.allSatisfy({ $0.surface == host }) { return }
                if covering.isEmpty, hitFrame.insetBy(dx: -0.5, dy: -0.5).contains(target.center) { return }
            }
        }
        throw DriverTargetError.covered(name: target.name, by: describe(hit, nodes: nodes, targets: targets))
    }

    // MARK: - Modal overlays

    /// Overlays that catch every click outside their panel with a layer hidden from accessibility, so the hit test never reports it. `ActMenuOverlay` closes the menu on a click outside it; keep this list in step with such layers.
    static let modalPanels: [(part: String, identifier: @Sendable (String) -> Bool, description: String)] = [
        ("actMenu.panel", { identifier in
            identifier.hasPrefix("act-menu-") && identifier.dropFirst("act-menu-".count).allSatisfy(\.isNumber)
                && identifier.count > "act-menu-".count
        }, "the open act menu, which closes on a click outside its panel"),
    ]

    /// The open modal overlays: their panel frames, from the anatomy part or else the panel's accessibility element.
    static func modals(nodes: [DriverNode], parts: [AnatomyPartFrame]) -> [DriverModal] {
        modalPanels.compactMap { modal in
            let frame = parts.first { $0.name == modal.part }?.frame
                ?? nodes.first { modal.identifier($0.identifier) }?.frame
            return frame.map { DriverModal(panel: $0, description: modal.description) }
        }
    }

    // MARK: - Naming

    private struct Draft {
        let surface: String
        let role: String
        let label: String
        let frame: CGRect
        let node: Int?
        var host: String?
        var base: String { "\(surface)/\(role):\(label)" }
    }

    private static func draft(for index: Int, in nodes: [DriverNode], partNames: Set<String>) -> Draft? {
        let node = nodes[index]
        if let rule = rule(for: node.identifier) {
            let label: String? = switch rule.label {
            case .accessibility: clean(node.label)
            case .suffix: clean(String(node.identifier.dropFirst(rule.prefix.count)))
            case .fixed(let text): text
            }
            guard let label, !label.isEmpty else { return nil }
            return Draft(surface: rule.surface, role: rule.role, label: label, frame: node.frame, node: index)
        }
        guard actionableRoles.contains(node.role), let label = clean(node.label.isEmpty ? node.value : node.label),
              !label.isEmpty else { return nil }
        // Inside a ruled element (a picker item's own button), the outer element is the target.
        if ancestors(of: index, in: nodes).dropFirst().contains(where: { rule(for: nodes[$0].identifier) != nil }) {
            return nil
        }
        // An element the chrome tags as an actionable anatomy part (`notice.action`) takes the part's surface and role.
        if actionableParts.contains(node.identifier), partNames.contains(node.identifier),
           let (surface, role) = partName(node.identifier) {
            return Draft(surface: surface, role: role ?? roleName(node.role), label: label, frame: node.frame, node: index)
        }
        return Draft(surface: surface(of: index, in: nodes, partNames: partNames), role: roleName(node.role),
                     label: label, frame: node.frame, node: index)
    }

    /// `whichKey.entry` reads surface `whichkey`, role `entry`; `modeline` reads surface `modeline` with no role.
    private static func partName(_ name: String) -> (String, String?)? {
        let pieces = name.split(separator: ".", maxSplits: 1).map(String.init)
        guard let first = pieces.first, !first.isEmpty else { return nil }
        return (slug(first), pieces.count > 1 ? pieces[1] : nil)
    }

    private static func rule(for identifier: String) -> Rule? {
        guard !identifier.isEmpty else { return nil }
        return rules.first { rule in
            identifier.hasPrefix(rule.prefix) && (rule.contains.map { identifier.contains($0) } ?? true)
        }
    }

    /// The surface the nearest named container gives the element, or `window`. SwiftUI hands a container's identifier down to the elements inside it, and an image's identifier is its symbol name, so only identifiers this resolver knows name a surface.
    private static func surface(of index: Int, in nodes: [DriverNode], partNames: Set<String>) -> String {
        for ancestor in ancestors(of: index, in: nodes) {
            let identifier = nodes[ancestor].identifier
            if let surface = surfaces[identifier] { return surface }
            if let rule = rule(for: identifier) { return rule.surface }
            if partNames.contains(identifier), let (surface, _) = partName(identifier) { return surface }
            if let surface = nodes[ancestor].surface { return surface }
        }
        return "window"
    }

    /// `AXButton` reads `button`, `AXTextArea` reads `textArea`.
    private static func roleName(_ role: String) -> String {
        let bare = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
        guard let first = bare.first else { return "element" }
        return first.lowercased() + bare.dropFirst()
    }

    /// Gives every name that more than one target shares a `#n` suffix, numbered in visual order.
    private static func named(_ drafts: [Draft], whichKeys: [AnatomyPartFrame]) -> [DriverTarget] {
        let ordered = drafts.enumerated().sorted { lhs, rhs in
            let (a, b) = (lhs.element.frame, rhs.element.frame)
            if abs(a.minY - b.minY) > 0.5 { return a.minY < b.minY }
            if abs(a.minX - b.minX) > 0.5 { return a.minX < b.minX }
            return lhs.offset < rhs.offset
        }.map(\.element)
        let counts = Dictionary(ordered.map { ($0.base, 1) }, uniquingKeysWith: +)
        var seen: [String: Int] = [:]
        return ordered.map { draft in
            var name = draft.base
            let isAmbiguous = counts[draft.base, default: 0] > 1
            if isAmbiguous {
                seen[draft.base, default: 0] += 1
                name += "#\(seen[draft.base]!)"
            }
            // The visible key belongs to this row even when AppKit gives the button only the command label.
            let keyHint = draft.surface == "whichkey" ? whichKeys.first {
                draft.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
            }?.text : nil
            return DriverTarget(name: name, surface: draft.surface, role: draft.role, label: draft.label,
                                frame: draft.frame, node: draft.node, host: draft.host, keyHint: keyHint, isAmbiguous: isAmbiguous)
        }
    }

    // MARK: - Helpers

    /// The node itself, then its parents up to the root.
    static func ancestors(of index: Int, in nodes: [DriverNode]) -> [Int] {
        var chain: [Int] = []
        var current: Int? = index
        while let node = current, chain.count < nodes.count {
            chain.append(node)
            current = nodes[node].parent
        }
        return chain
    }

    private static func describe(_ hit: Int, nodes: [DriverNode], targets: [DriverTarget]) -> String {
        let chain = ancestors(of: hit, in: nodes)
        if let covering = targets.first(where: { $0.node.map(chain.contains) ?? false }) { return covering.name }
        // Anything else in an alert, sheet or popover window (its text, its background) reads as that window.
        if let surface = chain.lazy.compactMap({ nodes[$0].surface }).first { return "the open \(surface)" }
        let node = nodes[hit]
        // A static text says what it is through its value; a long one is cut to its first words.
        let text = clean(node.label) ?? clean(node.value) ?? ""
        let label = text.count > 40 ? String(text.prefix(40)) + "…" : text
        let identifier = node.identifier.isEmpty ? "" : " \(node.identifier)"
        return "\(roleName(node.role))\(identifier)\(label.isEmpty ? "" : " \"\(label)\"")"
    }

    /// Whitespace runs read as one space, so a multi-line label still makes a one-line name.
    private static func clean(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        return words.isEmpty ? nil : words.joined(separator: " ")
    }

    private static func slug(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func labelPart(_ name: String) -> String {
        guard let colon = name.firstIndex(of: ":") else { return name }
        return String(name[name.index(after: colon)...])
    }

    private static func visible(_ frame: CGRect, in bounds: CGRect) -> Bool {
        frame.width >= 1 && frame.height >= 1 && bounds.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

}
#endif
