import AppKit
import MingaUI

/// The window facts a macOS render exports next to its PNG: the anatomy parts the chrome tagged and the AppKit accessibility tree, with frames in window points, top-left origin, rounded to half a point.
///
/// The storyboard renderer (`PreviewRegistry+Storyboard.swift`) writes them as the macOS baseline. A driven instance's capture (#4656) writes the same parts, and reads its accessibility tree through `DriverAccessibility`, which also sees SwiftUI's own elements once the instance has asked for accessibility; this walk sees AppKit elements only.
@MainActor
enum AnatomyExport {
    /// One entry per tagged part instance. The picker's panel is a container, not a measured part.
    static func parts(_ frames: [AnatomyPartFrame]) -> [[String: Any]] {
        frames.filter { $0.name != "picker.panel" }.map { part in
            var entry: [String: Any] = [
                "part": part.name,
                "frame": [half(part.frame.minX), half(part.frame.minY), half(part.frame.width), half(part.frame.height)],
            ]
            if let text = part.text { entry["text"] = text }
            if let baseline = part.baseline { entry["baseline"] = half(baseline) }
            return entry
        }
    }

    /// The accessibility tree under `host` as a flat list in document order.
    static func elements(of host: NSView, in window: NSWindow) -> [[String: Any]] {
        var elements: [[String: Any]] = []
        walk(host, depth: 0, window: window, into: &elements)
        return elements
    }

    static func half(_ value: CGFloat) -> Double { (Double(value) * 2).rounded() / 2 }

    private static func walk(_ element: Any, depth: Int, window: NSWindow, into elements: inout [[String: Any]]) {
        guard depth < 64, let node = element as? NSAccessibilityProtocol else { return }
        if let entry = describe(node, window: window) {
            elements.append(entry)
        }
        let children = node.accessibilityChildren() ?? []
        for child in children {
            walk(child, depth: depth + 1, window: window, into: &elements)
        }
        // Views that expose no accessibility children still host subviews that do (the Metal editor, AppKit controls).
        if children.isEmpty, let view = node as? NSView {
            for subview in view.subviews {
                walk(subview, depth: depth + 1, window: window, into: &elements)
            }
        }
    }

    /// AppKit elements that say something: the Metal editor's text area and native controls. Identifiers carry per-run presentation ids, so the export keeps the role, label, value and frame.
    private static func describe(_ node: NSAccessibilityProtocol, window: NSWindow) -> [String: Any]? {
        let label = node.accessibilityLabel() ?? ""
        let value = node.accessibilityValue() as? String ?? ""
        let screen = node.accessibilityFrame()
        guard screen.width > 1, screen.height > 1, !(label.isEmpty && value.isEmpty) else { return nil }
        let origin = window.frame.origin
        let x = screen.minX - origin.x
        let y = window.frame.height - (screen.maxY - origin.y)
        var entry: [String: Any] = [
            "role": node.accessibilityRole()?.rawValue ?? "",
            "frame": [half(x), half(y), half(screen.width), half(screen.height)],
        ]
        if !label.isEmpty { entry["label"] = label }
        if !value.isEmpty { entry["value"] = value }
        return entry
    }
}
