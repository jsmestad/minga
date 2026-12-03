import AppKit
import Foundation
@testable import MingaUI
import Testing

/// Named targets for `minga-drive` (#4664): the resolver that `list_targets` and every target action share.
///
/// The resolver is pure over the accessibility nodes and anatomy parts a driven window exposes, so these tests build the nodes by hand: a file tree row and a picker item named by their identifiers, buttons named by role and label, and the hit element a pointer at a target's centre would land on.
@Suite("minga-drive named targets")
@MainActor
struct DriverTargetsTests {
    private static let bounds = CGRect(x: 0, y: 0, width: 1000, height: 700)

    /// 0 window root, 1 sidebar, 2 its Refresh button, 3 a file tree row, 4 a picker item, 5 and 6 two buttons with one label, 7 a panel covering the row's centre, 8 the picker item's inner label.
    private func nodes() -> [DriverNode] {
        [
            DriverNode(parent: nil, role: "AXGroup", label: "", frame: Self.bounds),
            DriverNode(parent: 0, role: "AXGroup", label: "", identifier: "sidebar", frame: CGRect(x: 0, y: 40, width: 32, height: 600)),
            DriverNode(parent: 1, role: "AXButton", label: "Refresh", identifier: "refresh", frame: CGRect(x: 2, y: 44, width: 28, height: 28)),
            DriverNode(parent: 0, role: "AXButton", label: "Folder: ledger", identifier: "filetree-row-lib/ledger",
                       frame: CGRect(x: 32, y: 62, width: 240, height: 22)),
            DriverNode(parent: 0, role: "AXButton", label: "project_search.ex", identifier: "picker-choice-23-2",
                       frame: CGRect(x: 300, y: 100, width: 600, height: 24)),
            DriverNode(parent: 0, role: "AXButton", label: "Open", frame: CGRect(x: 400, y: 600, width: 60, height: 20)),
            DriverNode(parent: 0, role: "AXButton", label: "Open", frame: CGRect(x: 400, y: 500, width: 60, height: 20)),
            DriverNode(parent: 0, role: "AXScrollArea", label: "Selected result preview", frame: CGRect(x: 100, y: 60, width: 400, height: 30)),
            DriverNode(parent: 4, role: "AXButton", label: "project_search.ex", frame: CGRect(x: 310, y: 104, width: 200, height: 16)),
        ]
    }

    private func targets(parts: [AnatomyPartFrame] = []) -> [DriverTarget] {
        DriverTargets.resolve(nodes: nodes(), parts: parts, bounds: Self.bounds)
    }

    private func target(_ name: String, in targets: [DriverTarget]) throws -> DriverTarget {
        try DriverTargets.find(name, in: targets)
    }

    @Test("a target's name says what it is: a file tree row by its path, a picker item by its label, a button by its surface")
    func names() throws {
        let listed = targets()
        #expect(try target("filetree/row:lib/ledger", in: listed).frame == CGRect(x: 32, y: 62, width: 240, height: 22))
        #expect(try target("picker/item:project_search.ex", in: listed).node == 4)
        #expect(try target("sidebar/button:Refresh", in: listed).node == 2)
        // The picker item's own inner button is part of the item, not a second target.
        #expect(listed.filter { $0.label == "project_search.ex" }.count == 1)
    }

    @Test("which-key targets retain their names and report the visible key in their own row and column")
    func whichKeyHints() throws {
        let panel = CGRect(x: 10, y: 400, width: 960, height: 220)
        let left = CGRect(x: 20, y: 440, width: 110, height: 15)
        let right = CGRect(x: 240, y: 440, width: 110, height: 15)
        let back = CGRect(x: 20, y: 416, width: 60, height: 14)
        let nodes = [
            DriverNode(parent: nil, role: "AXGroup", label: "", frame: Self.bounds),
            DriverNode(parent: 0, role: "AXButton", label: "Back to SPC", identifier: "whichKey.panel", frame: back),
            DriverNode(parent: 0, role: "AXButton", label: "Vertical split", identifier: "whichKey.panel", frame: left),
            DriverNode(parent: 0, role: "AXButton", label: "Horizontal split", identifier: "whichKey.panel", frame: right),
        ]
        let recorder = AnatomyPartRecorder()
        let leftKey = UUID()
        recorder.record(UUID(), AnatomyPartFrame(name: "whichKey.panel", frame: panel, text: nil, baseline: nil))
        recorder.record(UUID(), AnatomyPartFrame(name: "whichKey.entryKey", frame: CGRect(x: 240, y: 441, width: 7, height: 14), text: "s", baseline: nil))
        recorder.record(leftKey, AnatomyPartFrame(name: "whichKey.entryKey", frame: CGRect(x: 20, y: 441, width: 7, height: 14), text: "v", baseline: nil))
        let listed = DriverTargets.resolve(nodes: nodes, parts: recorder.frames, bounds: Self.bounds)
        #expect(try target("whichkey/button:Vertical split", in: listed).json["keyHint"] as? String == "v")
        #expect(try target("whichkey/button:Horizontal split", in: listed).json["keyHint"] as? String == "s")
        #expect(try target("whichkey/button:Back to SPC", in: listed).json["keyHint"] == nil)

        // A new submenu can reuse the exact same row geometry with a different key.
        recorder.recordText(leftKey, "x")
        let changed = DriverTargets.resolve(nodes: nodes, parts: recorder.frames, bounds: Self.bounds)
        #expect(try target("whichkey/button:Vertical split", in: changed).json["keyHint"] as? String == "x")
        #expect(try target("whichkey/button:Horizontal split", in: changed).json["keyHint"] as? String == "s")
    }

    @Test("targets that share a name are numbered in visual order, top to bottom")
    func duplicates() throws {
        let listed = targets()
        #expect(listed.contains { $0.name == "window/button:Open" } == false)
        #expect(try target("window/button:Open#1", in: listed).frame.minY == 500)
        #expect(try target("window/button:Open#2", in: listed).frame.minY == 600)
    }

    @Test("a name that matches nothing fails with the names that come close")
    func missing() {
        #expect(throws: DriverTargetError.unknown(name: "window/button:Open", near: ["window/button:Open#1", "window/button:Open#2"])) {
            try DriverTargets.find("window/button:Open", in: targets())
        }
        #expect(throws: DriverTargetError.unknown(name: "filetree/row:lib/missing", near: [])) {
            try DriverTargets.find("filetree/row:lib/missing", in: targets())
        }
    }

    @Test("a pointer at the centre reaches the target, something inside it, or a container that holds it")
    func reachable() throws {
        let nodes = nodes()
        let listed = targets()
        let item = try target("picker/item:project_search.ex", in: listed)
        for hit in [4, 8, 0] {
            try DriverTargets.checkReachable(item, hit: hit, nodes: nodes, targets: listed, bounds: Self.bounds)
        }
    }

    @Test("a target whose centre something else covers fails, naming what covers it")
    func covered() throws {
        let nodes = nodes()
        let listed = targets()
        let row = try target("filetree/row:lib/ledger", in: listed)
        #expect(throws: DriverTargetError.covered(name: "filetree/row:lib/ledger", by: "scrollArea \"Selected result preview\"")) {
            try DriverTargets.checkReachable(row, hit: 7, nodes: nodes, targets: listed, bounds: Self.bounds)
        }
        let open = try target("window/button:Open#1", in: listed)
        #expect(throws: DriverTargetError.covered(name: "window/button:Open#1", by: "picker/item:project_search.ex")) {
            try DriverTargets.checkReachable(open, hit: 8, nodes: nodes, targets: listed, bounds: Self.bounds)
        }
        #expect(throws: DriverTargetError.covered(name: "window/button:Open#1", by: "nothing that takes a pointer")) {
            try DriverTargets.checkReachable(open, hit: nil, nodes: nodes, targets: listed, bounds: Self.bounds)
        }
    }

    @Test("an open act menu covers every target outside its panel, though its click-catching layer is hidden from accessibility")
    func modalCover() throws {
        let nodes = nodes()
        let panel = AnatomyPartFrame(name: "actMenu.panel", frame: CGRect(x: 280, y: 90, width: 640, height: 60), text: nil, baseline: nil)
        let modals = DriverTargets.modals(nodes: nodes, parts: [panel])
        #expect(modals.count == 1)
        let listed = targets(parts: [panel])
        // The hit test lands on the row itself, because the full-window layer that catches the click is no element.
        let row = try target("filetree/row:lib/ledger", in: listed)
        #expect(throws: DriverTargetError.covered(name: "filetree/row:lib/ledger",
                                                   by: "the open act menu, which closes on a click outside its panel")) {
            try DriverTargets.checkReachable(row, hit: 3, nodes: nodes, targets: listed, bounds: Self.bounds, modals: modals)
        }
        // A target inside the panel stays reachable.
        let item = try target("picker/item:project_search.ex", in: listed)
        try DriverTargets.checkReachable(item, hit: 4, nodes: nodes, targets: listed, bounds: Self.bounds, modals: modals)
        // The panel's accessibility element marks the menu open when the anatomy recorder has no frame for it.
        var withElement = nodes
        withElement.append(DriverNode(parent: 0, role: "AXGroup", label: "Actions", identifier: "act-menu-42",
                                      frame: CGRect(x: 280, y: 90, width: 640, height: 60)))
        #expect(DriverTargets.modals(nodes: withElement, parts: []).map(\.panel) == [CGRect(x: 280, y: 90, width: 640, height: 60)])
        #expect(DriverTargets.modals(nodes: nodes, parts: []).isEmpty)
    }

    @Test("an actionable anatomy part that is no element of its own is a target, unless an element target covers it")
    func parts() throws {
        let segment = AnatomyPartFrame(name: "modeline.segment", frame: CGRect(x: 900, y: 676, width: 40, height: 24),
                                       text: "position: 1:1", baseline: nil)
        let entry = AnatomyPartFrame(name: "whichKey.entry", frame: CGRect(x: 390, y: 596, width: 80, height: 28),
                                     text: "o Open ›", baseline: nil)
        let label = AnatomyPartFrame(name: "breadcrumb.segment", frame: CGRect(x: 600, y: 40, width: 40, height: 15),
                                     text: "lib", baseline: nil)
        let listed = targets(parts: [segment, entry, label])
        let part = try target("modeline/segment:position: 1:1", in: listed)
        #expect(part.node == nil)
        // The which-key entry's centre is on the second Open button, which is the target; a breadcrumb is not clickable.
        #expect(!listed.contains { $0.surface == "whichkey" || $0.surface == "breadcrumb" })
        try DriverTargets.checkReachable(part, hit: 0, nodes: nodes(), targets: listed, bounds: Self.bounds)
        #expect(throws: DriverTargetError.self) {
            try DriverTargets.checkReachable(part, hit: 8, nodes: nodes(), targets: listed, bounds: Self.bounds)
        }
    }

    @Test("a button in an alert or popover window names that window as its surface, and an open alert covers the window under it (#4742)")
    func overlayWindows() throws {
        var nodes = nodes()
        // The alert's window root names its kind, as `DriverAccessibility.tree` sets it for a window over the editor.
        let alertFrame = CGRect(x: 400, y: 250, width: 260, height: 220)
        nodes.append(DriverNode(parent: nil, role: "AXGroup", label: "", frame: alertFrame, surface: "alert"))
        let alertRoot = nodes.count - 1
        nodes.append(DriverNode(parent: alertRoot, role: "AXButton", label: "Cancel", frame: CGRect(x: 415, y: 430, width: 230, height: 30)))
        nodes.append(DriverNode(parent: nil, role: "AXGroup", label: "", frame: CGRect(x: 40, y: 40, width: 200, height: 100), surface: "popover"))
        nodes.append(DriverNode(parent: nodes.count - 1, role: "AXButton", label: "Star", frame: CGRect(x: 50, y: 50, width: 30, height: 30)))
        let listed = DriverTargets.resolve(nodes: nodes, parts: [], bounds: Self.bounds)
        let cancel = try target("alert/button:Cancel", in: listed)
        #expect(try target("popover/button:Star", in: listed).label == "Star")

        let modals = [DriverModal(panel: alertFrame, description: "the open alert, which takes every click until it closes")]
        try DriverTargets.checkReachable(cancel, hit: cancel.node, nodes: nodes, targets: listed, bounds: Self.bounds, modals: modals)
        // A target under the alert's own background is covered by the alert.
        let open = try target("window/button:Open#1", in: listed)
        #expect(throws: DriverTargetError.covered(name: "window/button:Open#1", by: "the open alert")) {
            try DriverTargets.checkReachable(open, hit: alertRoot, nodes: nodes, targets: listed, bounds: Self.bounds)
        }
        let row = try target("filetree/row:lib/ledger", in: listed)
        #expect(throws: DriverTargetError.covered(name: "filetree/row:lib/ledger", by: "the open alert, which takes every click until it closes")) {
            try DriverTargets.checkReachable(row, hit: 3, nodes: nodes, targets: listed, bounds: Self.bounds, modals: modals)
        }
    }

    @Test("a split divider is a target the editor draws, reached through the editor's own pane elements (#4742)")
    func dividers() throws {
        var nodes = nodes()
        nodes.append(DriverNode(parent: 0, role: "AXGroup", label: "report.ex, pane 1", identifier: "minga.editor.1",
                                frame: CGRect(x: 600, y: 200, width: 150, height: 300)))
        let pane = nodes.count - 1
        let divider = DriverDivider(frame: CGRect(x: 748.75, y: 200, width: 2.5, height: 300), vertical: true)
        let flat = DriverDivider(frame: CGRect(x: 600, y: 520, width: 300, height: 2.5), vertical: false)
        let listed = DriverTargets.resolve(nodes: nodes, parts: [], bounds: Self.bounds, dividers: [divider, flat])
        let vertical = try target("editor/divider:vertical", in: listed)
        #expect(vertical.frame == divider.frame && vertical.node == nil)
        #expect(try target("editor/divider:horizontal", in: listed).frame == flat.frame)
        // The pane element under the divider's centre is the editor's own, so it does not cover the divider.
        try DriverTargets.checkReachable(vertical, hit: pane, nodes: nodes, targets: listed, bounds: Self.bounds)
        // Another surface's element over the divider does.
        #expect(throws: DriverTargetError.covered(name: "editor/divider:vertical", by: "picker/item:project_search.ex")) {
            try DriverTargets.checkReachable(vertical, hit: 4, nodes: nodes, targets: listed, bounds: Self.bounds)
        }
    }

    @Test("pointer actions take a target in place of a position, and hover and targets parse")
    func parsing() throws {
        #expect(try DriverCommand.parse(line: #"{"action":"click","target":"filetree/row:lib/ledger"}"#)
            == .click(DriverClick(at: .target("filetree/row:lib/ledger"))))
        #expect(try DriverCommand.parse(line: #"{"action":"hover","target":"picker/item:a.ex"}"#) == .hover(.target("picker/item:a.ex")))
        #expect(try DriverCommand.parse(line: #"{"action":"scroll","lines":3,"target":"editor/pane:a"}"#)
            == .scroll(DriverScrollGesture(lines: 3, at: .target("editor/pane:a"))))
        #expect(try DriverCommand.parse(line: #"{"action":"targets"}"#) == .targets(all: false))
        #expect(try DriverCommand.parse(line: #"{"action":"targets","all":true}"#) == .targets(all: true))
        #expect(throws: DriverParseError.invalid("click: give target, or a position, not both")) {
            try DriverCommand.parse(line: #"{"action":"click","target":"a/b:c","x":1,"y":2}"#)
        }
        #expect(throws: DriverParseError.invalid("hover: give target, x and y (window points), or row and col (editor cells)")) {
            try DriverCommand.parse(line: #"{"action":"hover"}"#)
        }
    }
}
