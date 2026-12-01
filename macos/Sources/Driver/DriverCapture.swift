#if DEBUG
import AppKit
import MingaProtocol
import MingaUI
import ScreenCaptureKit

/// Writes what a driven instance's window shows (#4656): `<path>.png` and `<path>.json`.
///
/// The PNG is the window as the compositor draws it, Metal editor included, captured from this process's own window
/// with ScreenCaptureKit, so it works while other windows cover it and needs no Screen Recording permission. The JSON
/// carries the anatomy parts and accessibility tree the storyboard export carries (`AnatomyExport`), plus the editor
/// panes as the last presented frame drew them: the committed scroll anchor, the local scroll offset, and the text of
/// every visible row with its buffer line.
@MainActor
enum DriverCapture {
    static func write(editor: EditorNSView, window: NSWindow, to path: String) async throws -> [String: Any] {
        guard let host = window.contentView else { throw DriverSession.Failure.noWindow }
        let scale = window.backingScaleFactor
        let png = try await pngOfWindow(window, scale: scale)
        let editorState = editorPanes(editor: editor)
        var object: [String: Any] = [
            "version": 1,
            "frontend": "macos",
            "window": ["width": window.frame.width, "height": window.frame.height],
            "content": ["width": host.bounds.width, "height": host.bounds.height],
            "backing_scale": scale,
            "parts": AnatomyExport.parts(AnatomyPartRecorder.shared?.frames ?? []),
            "elements": AnatomyExport.elements(of: host, in: window),
            "editor": editorState,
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

    // MARK: - Editor panes

    /// Every editor pane in the last presented frame, as the user sees it.
    static func editorPanes(editor: EditorNSView) -> [String: Any] {
        guard let visible = editor.dispatcher.visibleEditorPresentation else { return ["presented": false] }
        let snapshot = visible.snapshot
        let rowHeight = editor.scrollRowHeightForDriver
        let activeID = snapshot.activeSurface?.windowId
        let panes: [[String: Any]] = snapshot.surfaces.filter { $0.windowId != 65534 }.map { surface in
            let offset = visible.localTransform?.windowId == surface.windowId ? visible.localTransform?.offset.y ?? 0 : 0
            return pane(surface, localOffsetRows: rowHeight > 0 ? Double(offset / rowHeight) : 0,
                        active: surface.windowId == activeID)
        }
        var state: [String: Any] = ["presented": true, "frameSeq": Int(snapshot.frameSeq), "panes": panes]
        if let active = panes.first(where: { $0["active"] as? Bool == true }) { state["active"] = active }
        return state
    }

    /// One pane: where it is scrolled and the rows it shows.
    ///
    /// `topRank` is the visible rank on the top row, counting the local scroll offset, so it is fractional mid-gesture.
    /// `rows` starts at the first row any part of which shows, one entry per text-area row.
    static func pane(_ surface: PresentedWindowSurface, localOffsetRows: Double, active: Bool) -> [String: Any] {
        let content = surface.content
        let viewport = surface.paneGeometry.viewport
        let origin = content.presentationRowOrigin
        let firstRow = Int((localOffsetRows + 0.001).rounded(.down))
        var rows: [[String: Any]] = []
        for index in 0..<Int(viewport.rows) {
            guard let (_, row) = content.row(atPresentationRow: firstRow + index) else { break }
            var entry: [String: Any] = ["line": Int(row.bufLine), "text": row.text]
            if row.kind != .normal { entry["kind"] = kindName(row.kind) }
            rows.append(entry)
        }
        var pane: [String: Any] = [
            "windowId": Int(surface.windowId),
            "active": active,
            "store": storeName(content.rowStore.mode),
            "viewport": [
                "rows": Int(viewport.rows), "cols": Int(viewport.cols),
                "totalLines": Int(viewport.totalLines), "totalVisualRows": Int(viewport.totalVisualRows),
            ],
            "originRank": origin,
            "localOffsetRows": (localOffsetRows * 1000).rounded() / 1000,
            "topRank": (Double(origin) * 1000 + localOffsetRows * 1000).rounded() / 1000,
            "rows": rows,
            "cursor": ["row": Int(content.cursorRow), "col": Int(content.cursorCol), "visible": content.cursorVisible],
        ]
        if let top = rows.first?["line"] { pane["topLine"] = top }
        if let bottom = rows.last?["line"] {
            pane["bottomLine"] = bottom
            pane["bottomRank"] = origin + firstRow + rows.count - 1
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

    private static func pngOfWindow(_ window: NSWindow, scale: CGFloat) async throws -> Data {
        let image = try await captureWindow(
            windowID: CGWindowID(window.windowNumber),
            width: Int(window.frame.width * scale), height: Int(window.frame.height * scale)
        )
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw DriverSession.Failure.capture("PNG encoding failed")
        }
        return png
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
