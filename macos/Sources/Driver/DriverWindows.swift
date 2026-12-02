#if DEBUG
import AppKit

/// What a window over the editor window is, which also names the surface of the targets inside it (#4742).
enum DriverWindowKind: String, Equatable, Sendable {
    /// The editor window itself.
    case editor
    /// An `NSAlert` shown as a sheet, such as the quit prompt.
    case alert
    /// Any other attached sheet, such as a save panel.
    case sheet
    /// A popover's own window (SwiftUI `.popover`).
    case popover
    /// Any other child window.
    case window

    /// Whether the window holds the whole editor window until it closes, as a document-modal sheet does.
    var isModal: Bool { self == .alert || self == .sheet }
}

/// One window a driven instance shows: the editor window, or a window AppKit puts over it.
struct DriverLayer {
    let window: NSWindow
    let kind: DriverWindowKind
}

/// The windows of a driven instance, front to back (#4742).
///
/// The editor window is never the only one on screen. An `NSAlert` shown with `beginSheetModal` sits in an attached sheet window, and a popover opens a child window of its own. Target listing, hit testing, event routing and capture all walk these layers, so a target in an alert is listed, reached and clicked in the alert's own window, and a capture shows the alert.
@MainActor
enum DriverWindows {
    /// The editor window's layers, front to back as the window server stacks them, the editor window last: its attached sheet, its visible child windows, and theirs in turn.
    ///
    /// A sheet on current macOS is a child window, and the child list is not kept in stacking order, so the layers are ordered by the window server's own front-to-back list of on-screen windows.
    static func layers(of editor: NSWindow) -> [DriverLayer] {
        var layers: [DriverLayer] = []
        collect(editor, kind: .editor, into: &layers)
        let overlays = layers.filter { $0.window !== editor }
        guard overlays.count > 1 else { return layers }
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let numbers = listed.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue }
        let order = stackingOrder(overlays.map(\.window.windowNumber), frontToBack: numbers)
        return order.map { overlays[$0] } + [DriverLayer(window: editor, kind: .editor)]
    }

    /// Whether the window is AppKit's own decoration rather than something a user reads or clicks: the glass backdrop a sheet gets on macOS 26 is a child window of its own, larger than the sheet, which renders what lies behind it.
    nonisolated static func isDecoration(className: String) -> Bool {
        className.contains("GlassEffectWindow")
    }

    /// Indices of `windows` sorted by their place in the window server's front-to-back list; a window missing from it goes behind the ones in it, in its original order.
    nonisolated static func stackingOrder(_ windows: [Int], frontToBack: [Int]) -> [Int] {
        let rank = Dictionary(frontToBack.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return windows.indices.sorted { lhs, rhs in
            let (a, b) = (rank[windows[lhs]] ?? Int.max, rank[windows[rhs]] ?? Int.max)
            return a != b ? a < b : lhs < rhs
        }
    }

    private static func collect(_ window: NSWindow, kind: DriverWindowKind, into layers: inout [DriverLayer]) {
        guard layers.count < 16, !layers.contains(where: { $0.window === window }) else { return }
        var over: [DriverLayer] = []
        if let sheet = window.attachedSheet, sheet.isVisible {
            collect(sheet, kind: sheetKind(sheet), into: &over)
        }
        // AppKit keeps child windows in the order they were added, and a newer one opens in front.
        for child in (window.childWindows ?? []).reversed()
        where child.isVisible && child !== window.attachedSheet && !isDecoration(className: NSStringFromClass(type(of: child))) {
            collect(child, kind: childKind(child), into: &over)
        }
        layers.append(contentsOf: over)
        layers.append(DriverLayer(window: window, kind: kind))
    }

    private static func sheetKind(_ sheet: NSWindow) -> DriverWindowKind {
        NSStringFromClass(type(of: sheet)).contains("Alert") ? .alert : .sheet
    }

    private static func childKind(_ child: NSWindow) -> DriverWindowKind {
        if child.isSheet { return sheetKind(child) }
        return NSStringFromClass(type(of: child)).contains("Popover") ? .popover : .window
    }

    /// The window's frame in the editor window's points, top-left origin.
    static func frame(of window: NSWindow, in editor: NSWindow) -> CGRect {
        CGRect(x: window.frame.minX - editor.frame.minX, y: editor.frame.maxY - window.frame.maxY,
               width: window.frame.width, height: window.frame.height)
    }

    /// The layer a pointer at `point` (editor window points, top-left origin) lands in.
    static func layer(at point: CGPoint, in layers: [DriverLayer], editor: NSWindow) -> DriverLayer {
        let index = frontmost(at: point, frames: layers.map { frame(of: $0.window, in: editor) })
        return layers[index]
    }

    /// The first frame, front to back, that holds `point`, or the last frame (the editor window) when none does, so a point outside every window still goes to the editor window, as a drag that leaves it does.
    nonisolated static func frontmost(at point: CGPoint, frames: [CGRect]) -> Int {
        frames.firstIndex { $0.contains(point) } ?? max(frames.count - 1, 0)
    }

    /// The layer whose window would be key: an open sheet takes the keyboard from the window under it, and a popover that can become key takes it from the editor.
    static func keyLayer(_ layers: [DriverLayer]) -> DriverLayer {
        let index = keyIndex(kinds: layers.map(\.kind), canBecomeKey: layers.map(\.window.canBecomeKey))
        return layers[index]
    }

    /// The front-most sheet or alert; else the front-most popover or child window that can become key; else the editor window, which is last.
    nonisolated static func keyIndex(kinds: [DriverWindowKind], canBecomeKey: [Bool]) -> Int {
        if let sheet = kinds.firstIndex(where: \.isModal) { return sheet }
        if let child = kinds.indices.first(where: { kinds[$0] != .editor && canBecomeKey[$0] }) { return child }
        return max(kinds.count - 1, 0)
    }

    /// A point in the editor window (top-left origin) as `window`'s base coordinates (bottom-left origin), through the screen, so it works for any window over the editor.
    static func location(_ point: CGPoint, in window: NSWindow, editor: NSWindow) -> NSPoint {
        let screen = CGPoint(x: editor.frame.minX + point.x, y: editor.frame.maxY - point.y)
        return NSPoint(x: screen.x - window.frame.minX, y: screen.y - window.frame.minY)
    }
}
#endif
