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
    /// The elements of the editor window and every window over it (`DriverWindows`), front window first, in document order within each window, and the objects they were read from, index for index. Frames are in the editor window's points.
    struct Tree {
        let nodes: [DriverNode]
        let objects: [AnyObject]
        /// The layers the tree was read from, front to back.
        var layers: [DriverLayer] = []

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

    /// Reads every layer's elements. The root element of a window over the editor names its kind as its surface (`alert`, `sheet`, `popover`), so its targets read `alert/button:Cancel`.
    static func tree(of layers: [DriverLayer], editor: NSWindow) -> Tree {
        var nodes: [DriverNode] = []
        var objects: [AnyObject] = []
        for layer in layers {
            guard let host = layer.window.contentView else { continue }
            let root = nodes.count
            walk(host, parent: nil, depth: 0, window: editor, nodes: &nodes, objects: &objects)
            if layer.kind != .editor, root < nodes.count { nodes[root].surface = layer.kind.rawValue }
        }
        return Tree(nodes: nodes, objects: objects, layers: layers)
    }

    /// The deepest element of `tree` under `point` (editor window points, top-left origin) in the window a pointer there lands in, or nil when the point hits nothing the tree holds.
    static func hit(_ point: CGPoint, in editor: NSWindow, tree: Tree) -> Int? {
        let window = tree.layers.isEmpty ? editor : DriverWindows.layer(at: point, in: tree.layers, editor: editor).window
        guard let host = window.contentView else { return nil }
        let screen = CGPoint(x: editor.frame.minX + point.x, y: editor.frame.maxY - point.y)
        var element: AnyObject? = host.accessibilityHitTest(screen) as AnyObject?
        var steps = 0
        while let current = element, steps < 128 {
            if let index = tree.objects.firstIndex(where: { $0 === current }) { return index }
            element = (current.accessibilityParent?() ?? nil) as AnyObject?
            steps += 1
        }
        // An AppKit window over the editor (an alert's buttons) may answer the accessibility hit test with nothing the walk read, so the view the window would deliver a click to stands in, with its nearest superview the tree holds. The editor window keeps the accessibility answer alone, which sees SwiftUI's elements.
        guard window !== editor else { return nil }
        let local = DriverWindows.location(point, in: window, editor: editor)
        var view = host.hitTest(host.superview?.convert(local, from: nil) ?? local)
        while let current = view {
            if let index = tree.objects.firstIndex(where: { $0 === current }) { return index }
            view = current.superview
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

/// Native file panels host their controls out of process. Query the public AX tree off the main actor, because AX may call back into AppKit.
enum DriverNativePanel {
    // AXUIElement is an immutable remote reference. All calls on it still run off the main actor.
    struct Button: @unchecked Sendable {
        let title: String
        let screenFrame: CGRect
        fileprivate let element: AXUIElement

        nonisolated var name: String { "sheet/button:\(title)" }
    }

    enum Failure: Error, CustomStringConvertible {
        case denied
        case missing(String)
        case action(AXError)
        case timeout

        nonisolated var description: String {
            switch self {
            case .denied: "Native panel controls require macOS Accessibility permission."
            case .missing(let name): "No enabled native control named \(name) is available. Refresh list_targets."
            case .timeout: "Native Accessibility did not answer before the deadline."
            case .action(let error): "Native Accessibility activation failed (AXError \(error.rawValue))."
            }
        }
    }

    nonisolated static func activate(_ button: Button) throws {
        guard AXIsProcessTrusted() else { throw Failure.denied }
        let query = Query()
        guard try query.attribute(button.element, kAXEnabledAttribute) as? Bool == true else { throw Failure.missing(button.name) }
        try query.prepare(button.element)
        let error = AXUIElementPerformAction(button.element, kAXPressAction as CFString)
        guard error == .success else { throw Failure.action(error) }
    }

    nonisolated static func buttons(editorFrame: CGRect, panelFrame: CGRect) throws -> [Button] {
        guard AXIsProcessTrusted() else { throw Failure.denied }
        let app = AXUIElementCreateApplication(getpid())
        let query = Query()
        let windows = try query.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let sheets = try windows.filter { window in
            guard let rect = try query.frame(window) else { return false }
            return abs(rect.midX - editorFrame.midX) <= 2 && abs(rect.midY - editorFrame.midY) <= 2
                && abs(rect.width - editorFrame.width) <= 2 && abs(rect.height - editorFrame.height) <= 2
        }.flatMap(query.children).filter { try query.attribute($0, kAXRoleAttribute) as? String == kAXSheetRole }
        guard sheets.count == 1, let sheet = sheets.first else { return [] }

        var found: [Button] = []
        var queue = try query.children(sheet)
        var cursor = 0
        while cursor < min(queue.count, 256) {
            let element = queue[cursor]
            cursor += 1
            switch try query.attribute(element, kAXRoleAttribute) as? String {
            case kAXButtonRole:
                guard let title = try query.attribute(element, kAXTitleAttribute) as? String, !title.isEmpty,
                      try query.attribute(element, kAXEnabledAttribute) as? Bool == true,
                      let frame = try query.frame(element), panelFrame.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
                var actions: CFArray?
                try query.prepare(element)
                let result = AXUIElementCopyActionNames(element, &actions)
                if result == .cannotComplete { throw Failure.timeout }
                guard result == .success, (actions as? [String])?.contains(kAXPressAction) == true else { continue }
                found.append(Button(title: title, screenFrame: frame, element: element))
            case kAXGroupRole, kAXSplitGroupRole, nil:
                queue.append(contentsOf: try query.children(element).prefix(max(0, 256 - queue.count)))
            default:
                break
            }
        }
        // Never guess which control to activate if native buttons share one title.
        let counts = Dictionary(found.map { ($0.name, 1) }, uniquingKeysWith: +)
        return found.filter { counts[$0.name] == 1 }
    }

    private struct Query: Sendable {
        let deadline = DispatchTime.now() + .seconds(4)

        nonisolated func prepare(_ element: AXUIElement) throws {
            let now = DispatchTime.now()
            guard now < deadline else { throw Failure.timeout }
            let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
            let result = AXUIElementSetMessagingTimeout(element, Float(remaining))
            guard result == .success else { throw Failure.action(result) }
        }

        nonisolated func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
            try prepare(element)
            var value: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
            switch result {
            case .success: return value
            case .noValue, .attributeUnsupported: return nil
            case .cannotComplete: throw Failure.timeout
            default: throw Failure.action(result)
            }
        }

        nonisolated func children(_ element: AXUIElement) throws -> [AXUIElement] {
            try attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
        }

        nonisolated func frame(_ element: AXUIElement) throws -> CGRect? {
            guard let position = try attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
                  let bounds = try attribute(element, kAXSizeAttribute), CFGetTypeID(bounds) == AXValueGetTypeID() else { return nil }
            var origin = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
                  AXValueGetValue(bounds as! AXValue, .cgSize, &size),
                  size.width > 0, size.height > 0 else { return nil }
            return CGRect(origin: origin, size: size)
        }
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

    /// What is on screen now in the editor window and every window over it (`DriverWindows`), with frames in the editor window's points.
    static func scan(_ editor: EditorNSView, in window: NSWindow) -> Scan {
        let layers = DriverWindows.layers(of: window)
        for layer in layers { layer.window.contentView?.layoutSubtreeIfNeeded() }
        let tree = DriverAccessibility.tree(of: layers, editor: window)
        let bounds = CGRect(origin: .zero, size: window.frame.size)
        let parts = AnatomyPartRecorder.shared?.frames ?? []
        let dividers = editor.dividerFramesForDriver.map { divider in
            DriverDivider(frame: windowFrame(editor.convert(divider.frame, to: nil), in: window), vertical: divider.vertical)
        }
        let targets = resolve(nodes: tree.nodes, parts: parts, bounds: bounds, dividers: dividers)
        return Scan(targets: targets, tree: tree, bounds: bounds,
                    modals: sheetModals(layers, in: window) + modals(nodes: tree.nodes, parts: parts))
    }

    /// An open alert or sheet holds the whole window under it until it closes, so every target outside it is covered.
    static func sheetModals(_ layers: [DriverLayer], in window: NSWindow) -> [DriverModal] {
        layers.filter(\.kind.isModal).map { layer in
            DriverModal(panel: DriverWindows.frame(of: layer.window, in: window),
                        description: "the open \(layer.kind.rawValue), which takes every click until it closes")
        }
    }

    /// A rect in window base coordinates (bottom-left origin) as window points with a top-left origin.
    static func windowFrame(_ rect: CGRect, in window: NSWindow) -> CGRect {
        CGRect(x: rect.minX, y: window.frame.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The targets a pointer at their centre lands on, so every listed name is one an action can use.
    static func listed(_ scan: Scan, in window: NSWindow) -> [DriverTarget] {
        scan.targets.filter { (try? checkReachable($0, scan: scan, in: window)) != nil }
    }

    /// The target `name` names, once a pointer at its centre is known to land on it.
    static func aim(_ name: String, scan: Scan, in window: NSWindow) throws -> DriverTarget {
        let target = try find(name, in: scan.targets)
        try checkReachable(target, scan: scan, in: window)
        return target
    }

    /// Why a pointer at the target's centre would not land on it, or nil when it would.
    static func problem(_ target: DriverTarget, scan: Scan, in window: NSWindow) -> String? {
        do {
            try checkReachable(target, scan: scan, in: window)
            return nil
        } catch {
            return String(describing: error)
        }
    }

    static func checkReachable(_ target: DriverTarget, scan: Scan, in window: NSWindow) throws {
        let hit = DriverAccessibility.hit(target.center, in: window, tree: scan.tree)
        try checkReachable(target, hit: hit, nodes: scan.tree.nodes, targets: scan.targets, bounds: scan.bounds,
                           modals: scan.modals)
    }
}
#endif
