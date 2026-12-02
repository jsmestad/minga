#if DEBUG
import AppKit
import ApplicationServices
import MingaUI
import os

/// Reads a driven window's accessibility tree in process, SwiftUI's own elements included (#4664).
///
/// SwiftUI builds its accessibility elements only once something asks the app for accessibility, and its elements (`AccessibilityNode`) answer the NSAccessibility methods without adopting `NSAccessibilityProtocol` in Swift. So a driven instance asks once at startup (`enable()`), and the walk reads every element through Objective-C dynamic dispatch.
@MainActor
enum DriverAccessibility {
    /// The window's elements in document order, and the objects they were read from, index for index.
    struct Tree {
        let nodes: [DriverNode]
        let objects: [AnyObject]

        /// Why the tree is missing SwiftUI's elements, or nil when it has them or the window has no SwiftUI view. Without them, the chrome has no targets.
        @MainActor var swiftUIProblem: String? {
            let names = objects.map { NSStringFromClass(type(of: $0)) }
            guard names.contains(where: { $0.contains("NSHostingView") }),
                  !names.contains(where: { $0.contains("AccessibilityNode") }) else { return nil }
            return "SwiftUI accessibility unavailable: the window's SwiftUI views expose no accessibility elements, so the chrome has no targets"
                + " (the AXManualAccessibility request returned \(DriverAccessibility.enableResult.map(String.init) ?? "nothing, it was never made"),"
                + " Accessibility trusted: \(AXIsProcessTrusted()))"
        }
    }

    private static let logger = Logger(subsystem: "com.minga.editor", category: "driver")

    /// The AXError code `enable()` got back, or nil before it runs.
    private(set) static var enableResult: Int32?

    /// Asks this process for accessibility the way an assistive app does, so SwiftUI builds its elements. Needs no Accessibility permission: the request never leaves the process, and an untrusted test host gets SwiftUI's elements too. The attribute is the one Chromium and Electron honour; AppKit answers `kAXErrorAttributeUnsupported` (-25205) and SwiftUI builds its tree all the same, so the code is logged, and a tree without SwiftUI's elements is reported where targets are listed (`Tree.swiftUIProblem`).
    static func enable() {
        let result = AXUIElementSetAttributeValue(AXUIElementCreateApplication(getpid()), "AXManualAccessibility" as CFString, kCFBooleanTrue)
        enableResult = result.rawValue
        logger.info("driver accessibility request returned AXError \(result.rawValue), trusted \(AXIsProcessTrusted())")
    }

    static func tree(of window: NSWindow) -> Tree {
        var nodes: [DriverNode] = []
        var objects: [AnyObject] = []
        guard let host = window.contentView else { return Tree(nodes: [], objects: []) }
        walk(host, parent: nil, depth: 0, window: window, nodes: &nodes, objects: &objects)
        return Tree(nodes: nodes, objects: objects)
    }

    /// The deepest element of `tree` under `point` (window points, top-left origin), or nil when the point hits nothing the tree holds.
    static func hit(_ point: CGPoint, in window: NSWindow, tree: Tree) -> Int? {
        guard let host = window.contentView else { return nil }
        let screen = CGPoint(x: window.frame.minX + point.x, y: window.frame.maxY - point.y)
        var element: AnyObject? = host.accessibilityHitTest(screen) as AnyObject?
        var steps = 0
        while let current = element, steps < 128 {
            if let index = tree.objects.firstIndex(where: { $0 === current }) { return index }
            element = (current.accessibilityParent?() ?? nil) as AnyObject?
            steps += 1
        }
        return nil
    }

    private static func walk(_ element: AnyObject, parent: Int?, depth: Int, window: NSWindow,
                             nodes: inout [DriverNode], objects: inout [AnyObject]) {
        guard depth < 64, !objects.contains(where: { $0 === element }) else { return }
        let index = nodes.count
        nodes.append(node(element, parent: parent, window: window))
        objects.append(element)
        let children = (element.accessibilityChildren?() ?? nil) ?? []
        for child in children {
            walk(child as AnyObject, parent: index, depth: depth + 1, window: window, nodes: &nodes, objects: &objects)
        }
        // Views that expose no accessibility children still host subviews that do (the Metal editor, AppKit controls).
        if children.isEmpty, let view = element as? NSView {
            for subview in view.subviews where !subview.isHidden {
                walk(subview, parent: index, depth: depth + 1, window: window, nodes: &nodes, objects: &objects)
            }
        }
    }

    private static func node(_ element: AnyObject, parent: Int?, window: NSWindow) -> DriverNode {
        let screen = element.accessibilityFrame?() ?? .zero
        let frame = CGRect(x: screen.minX - window.frame.minX, y: window.frame.maxY - screen.maxY,
                           width: screen.width, height: screen.height)
        let valueSelector = #selector(NSAccessibilityProtocol.accessibilityValue)
        let value = (element as? NSObject).flatMap { $0.responds(to: valueSelector) ? $0.perform(valueSelector)?.takeUnretainedValue() : nil }
        return DriverNode(
            parent: parent,
            role: (element.accessibilityRole?() ?? nil)?.rawValue ?? "",
            label: (element.accessibilityLabel?() ?? nil) ?? "",
            value: value as? String ?? "",
            identifier: (element.accessibilityIdentifier?() ?? nil) ?? "",
            frame: frame
        )
    }
}
#endif

#if DEBUG
/// The resolver run against the live window: what is on screen now, which targets a pointer reaches, and the point a named target resolves to.
extension DriverTargets {
    struct Scan {
        let targets: [DriverTarget]
        let tree: DriverAccessibility.Tree
        let bounds: CGRect
        let modals: [DriverModal]
    }

    static func scan(_ window: NSWindow) -> Scan {
        window.contentView?.layoutSubtreeIfNeeded()
        let tree = DriverAccessibility.tree(of: window)
        let bounds = CGRect(origin: .zero, size: window.frame.size)
        let parts = AnatomyPartRecorder.shared?.frames ?? []
        let targets = resolve(nodes: tree.nodes, parts: parts, bounds: bounds)
        return Scan(targets: targets, tree: tree, bounds: bounds, modals: modals(nodes: tree.nodes, parts: parts))
    }

    /// The targets a pointer at their centre lands on, so every listed name is one an action can use.
    static func listed(_ scan: Scan, in window: NSWindow) -> [DriverTarget] {
        scan.targets.filter { (try? reachable($0, scan: scan, in: window)) != nil }
    }

    /// The target `name` names, once a pointer at its centre is known to land on it.
    static func aim(_ name: String, scan: Scan, in window: NSWindow) throws -> DriverTarget {
        let target = try find(name, in: scan.targets)
        try reachable(target, scan: scan, in: window)
        return target
    }

    /// Why a pointer at the target's centre would not land on it, or nil when it would.
    static func problem(_ target: DriverTarget, scan: Scan, in window: NSWindow) -> String? {
        do {
            try reachable(target, scan: scan, in: window)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    private static func reachable(_ target: DriverTarget, scan: Scan, in window: NSWindow) throws {
        let hit = DriverAccessibility.hit(target.center, in: window, tree: scan.tree)
        try checkReachable(target, hit: hit, nodes: scan.tree.nodes, targets: scan.targets, bounds: scan.bounds,
                           modals: scan.modals)
    }
}
#endif
