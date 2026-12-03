#if DEBUG
import AppKit
import MingaProtocol
import MingaUI
import ScreenCaptureKit

/// Writes what a driven instance's window shows (#4656): `<path>.png` and `<path>.json`.
///
/// The PNG is the window as the compositor draws it, Metal editor included, captured from this process's own window with ScreenCaptureKit, so it works while other windows cover it and needs no Screen Recording permission. An alert, sheet or popover over the editor window is captured from its own window and drawn over it where it sits (#4742), so the PNG shows what a user sees; a part of a popover outside the editor window is cut off. The JSON carries the anatomy parts and accessibility tree the storyboard export carries (`AnatomyExport`), plus the editor panes as the last presented frame drew them: the committed scroll anchor, the local scroll offset, and the text of every visible row with its buffer line.
@MainActor
enum DriverCapture {
    static func write(editor: EditorNSView, window: NSWindow, to path: String) async throws -> [String: Any] {
        guard let host = window.contentView else { throw DriverSession.Failure.noWindow }
        let scale = window.backingScaleFactor
        let scan = DriverTargets.scan(editor, in: window)
        let png = try await png(scan.tree.layers, editor: window, scale: scale)
        let editorState = editorPanes(editor: editor)
        var object: [String: Any] = [
            "version": 1,
            "frontend": "macos",
            "window": ["width": window.frame.width, "height": window.frame.height],
            "content": ["width": host.bounds.width, "height": host.bounds.height],
            "backing_scale": scale,
            "parts": AnatomyExport.parts(AnatomyPartRecorder.shared?.frames ?? []),
            "elements": elements(scan.tree.nodes),
            "targets": DriverTargets.listed(scan, in: window).map(\.json),
            "warnings": scan.tree.swiftUIProblem.map { [$0] } ?? [],
            "editor": editorState,
            "windows": windows(scan.tree.layers, editor: window),
        ]
        object["grid"] = ["cols": Int(editor.reportedGrid.cols), "rows": Int(editor.reportedGrid.rows)]
        let json = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        let base = URL(fileURLWithPath: path)
        do {
            try FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: base.appendingPathExtension("png"), options: .atomic)
            try json.write(to: base.appendingPathExtension("json"), options: .atomic)
        } catch {
            throw DriverSession.Failure.capture("capture could not write \(path): \(error.localizedDescription)")
        }
        return ["png": base.appendingPathExtension("png").path, "json": base.appendingPathExtension("json").path,
                "editor": editorState]
    }

    static func summary(editor: EditorNSView, window: NSWindow) -> [String: Any] {
        let layers = DriverWindows.layers(of: window)
        let key = DriverWindows.keyLayer(layers)
        var focus: [String: Any] = ["window": key.kind.rawValue]
        if key.kind == .editor,
           let owner = editor.dispatcher.guiState.focusOwnerState.decodedOwner,
           let responder = owner.responderKind {
            focus["committedResponder"] = String(describing: responder)
        }
        if let view = key.window.firstResponder as? NSView {
            let control = (view as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil } ?? view
            var identity: [String: String] = [:]
            if let label = control.accessibilityLabel(), !label.isEmpty { identity["label"] = label }
            let identifier = control.accessibilityIdentifier()
            if !identifier.isEmpty { identity["identifier"] = identifier }
            if !identity.isEmpty { focus["control"] = identity }
        }
        return [
            "format": "summary",
            "editor": editorPanes(editor: editor, includingRows: false),
            "windows": windows(layers, editor: window),
            "focus": focus,
        ]
    }

    /// The windows over the editor window, front to back, each with its kind, AppKit class and frame in the editor window's points.
    static func windows(_ layers: [DriverLayer], editor: NSWindow) -> [[String: Any]] {
        layers.filter { $0.kind != .editor }.map { layer in
            let frame = DriverWindows.frame(of: layer.window, in: editor)
            return ["kind": layer.kind.rawValue, "class": NSStringFromClass(type(of: layer.window)),
                    "frame": [frame.minX, frame.minY, frame.width, frame.height].map { AnatomyExport.half($0) }]
        }
    }

    // MARK: - Accessibility

    /// The elements that say something, in document order, as `AnatomyExport.elements` writes them, plus the identifier and the index of the parent element listed here. SwiftUI's own elements are included (`DriverAccessibility`).
    static func elements(_ nodes: [DriverNode]) -> [[String: Any]] {
        var listed: [Int: Int] = [:]
        var elements: [[String: Any]] = []
        for (index, node) in nodes.enumerated() {
            guard node.frame.width > 1, node.frame.height > 1, !(node.label.isEmpty && node.value.isEmpty) else { continue }
            var entry: [String: Any] = [
                "role": node.role,
                "frame": [AnatomyExport.half(node.frame.minX), AnatomyExport.half(node.frame.minY),
                          AnatomyExport.half(node.frame.width), AnatomyExport.half(node.frame.height)],
            ]
            if !node.label.isEmpty { entry["label"] = node.label }
            if !node.value.isEmpty { entry["value"] = node.value }
            if !node.identifier.isEmpty { entry["identifier"] = node.identifier }
            if let parent = DriverTargets.ancestors(of: index, in: nodes).dropFirst().first(where: { listed[$0] != nil }) {
                entry["parent"] = listed[parent]
            }
            listed[index] = elements.count
            elements.append(entry)
        }
        return elements
    }

    // MARK: - Editor panes

    /// Every editor pane in the last presented frame, as the user sees it.
    static func editorPanes(editor: EditorNSView, includingRows: Bool = true) -> [String: Any] {
        guard let visible = editor.dispatcher.visibleEditorPresentation else { return ["presented": false] }
        let snapshot = visible.snapshot
        let rowHeight = editor.scrollRowHeightForDriver
        let activeID = snapshot.activeSurface?.windowId
        let panes: [[String: Any]] = snapshot.surfaces.filter { $0.windowId != 65534 }.map { surface in
            let offset = visible.localTransform?.windowId == surface.windowId ? visible.localTransform?.offset.y ?? 0 : 0
            return pane(surface, localOffsetRows: rowHeight > 0 ? Double(offset / rowHeight) : 0,
                        active: surface.windowId == activeID, includingRows: includingRows)
        }
        var state: [String: Any] = ["presented": true, "frameSeq": Int(snapshot.frameSeq), "panes": panes]
        if let active = panes.first(where: { $0["active"] as? Bool == true }) { state["active"] = active }
        return state
    }

    /// One pane: the buffer it shows (by the name the editor reads aloud), where it is scrolled and the rows it shows.
    ///
    /// `topRank` is the visible rank on the top row, counting the local scroll offset, so it is fractional mid-gesture. `rows` starts at the first row any part of which shows, one entry per text-area row.
    static func pane(_ surface: PresentedWindowSurface, localOffsetRows: Double, active: Bool, includingRows: Bool = true) -> [String: Any] {
        let content = surface.content
        let viewport = surface.paneGeometry.viewport
        let origin = content.presentationRowOrigin
        var pane: [String: Any] = [
            "windowId": Int(surface.windowId),
            "active": active,
            "buffer": content.accessibilityLabel,
            "store": storeName(content.rowStore.mode),
            "viewport": [
                "rows": Int(viewport.rows), "cols": Int(viewport.cols),
                "totalLines": Int(viewport.totalLines), "totalVisualRows": Int(viewport.totalVisualRows),
            ],
            "originRank": origin,
            "localOffsetRows": (localOffsetRows * 1000).rounded() / 1000,
            "topRank": (Double(origin) * 1000 + localOffsetRows * 1000).rounded() / 1000,
            "cursor": ["row": Int(content.cursorRow), "col": Int(content.cursorCol), "visible": content.cursorVisible],
        ]
        if includingRows {
            let firstRow = Int((localOffsetRows + 0.001).rounded(.down))
            var rows: [[String: Any]] = []
            for index in 0..<Int(viewport.rows) {
                guard let (_, row) = content.row(atPresentationRow: firstRow + index) else { break }
                var entry: [String: Any] = ["line": Int(row.bufLine), "text": row.text]
                if row.kind != .normal { entry["kind"] = kindName(row.kind) }
                rows.append(entry)
            }
            pane["rows"] = rows
            if let top = rows.first?["line"] { pane["topLine"] = top }
            if let bottom = rows.last?["line"] {
                pane["bottomLine"] = bottom
                pane["bottomRank"] = origin + firstRow + rows.count - 1
            }
        }
        if let maxTop = content.residentMaxTop { pane["maxTopRank"] = maxTop }
        if let scroll = content.scrollPresentation {
            pane["committed"] = [
                "anchorTop": Int(scroll.anchorTop), "anchorVisualRowOffset": Int(scroll.anchorVisualRowOffset),
                "scrollSeq": Int(scroll.scrollSeq),
            ]
        }
        return pane
    }

    private static func storeName(_ mode: ResidentRowStoreMode) -> String {
        switch mode {
        case .windowed: "windowed"
        case .resident: "resident"
        case .residentWrapped: "residentWrapped"
        }
    }

    private static func kindName(_ kind: GUIVisualRow.Kind) -> String {
        switch kind {
        case .normal: "normal"
        case .foldStart: "foldStart"
        case .virtualLine: "virtualLine"
        case .block: "block"
        case .wrapContinuation: "wrapContinuation"
        }
    }

    // MARK: - PNG

    /// The editor window's image with every window over it drawn in place, back to front.
    private static func png(_ layers: [DriverLayer], editor: NSWindow, scale: CGFloat) async throws -> Data {
        var images: [(image: CGImage, frame: CGRect)] = []
        for layer in layers.reversed() {
            let window = layer.window
            let image = try await captureWindow(
                windowID: CGWindowID(window.windowNumber),
                width: Int(window.frame.width * scale), height: Int(window.frame.height * scale)
            )
            images.append((image, DriverWindows.frame(of: window, in: editor)))
        }
        guard let composed = compose(images, size: editor.frame.size, scale: scale),
              let png = NSBitmapImageRep(cgImage: composed).representation(using: .png, properties: [:]) else {
            throw DriverSession.Failure.capture("PNG encoding failed")
        }
        return png
    }

    /// Draws images back to front at their frames (editor window points, top-left origin) onto a canvas the editor window's size. The editor window alone comes back as captured.
    static func compose(_ images: [(image: CGImage, frame: CGRect)], size: CGSize, scale: CGFloat) -> CGImage? {
        if images.count == 1, let only = images.first { return only.image }
        let width = Int(size.width * scale), height = Int(size.height * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for (image, frame) in images {
            // Core Graphics puts the origin at the bottom left.
            let rect = CGRect(x: frame.minX * scale, y: (size.height - frame.maxY) * scale,
                              width: frame.width * scale, height: frame.height * scale)
            context.draw(image, in: rect)
        }
        return context.makeImage()
    }

    private nonisolated static func captureWindow(windowID: CGWindowID, width: Int, height: Int) async throws -> CGImage {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.currentProcess
        } catch {
            throw DriverSession.Failure.capture("ScreenCaptureKit could not list this process's windows: \(error.localizedDescription)")
        }
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            throw DriverSession.Failure.capture("the editor window is not shareable with ScreenCaptureKit")
        }
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.colorSpaceName = CGColorSpace.sRGB
        do {
            return try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
        } catch {
            throw DriverSession.Failure.capture("ScreenCaptureKit capture failed: \(error.localizedDescription)")
        }
    }
}
#endif
