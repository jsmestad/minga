/// App-side builders that pull `EditorGeometry` / `WindowChrome` out of the
/// Metal-owning types (`EditorNSView`, `FrameState`, `CoreTextMetalRenderer`,
/// `AppState`) that cannot live in the `MingaUI` framework.

import AppKit
import MingaUI
import SwiftUI

extension EditorGeometry {
    /// Reads current editor metrics off the live `EditorNSView`, falling back to
    /// the same neutral defaults `ContentView` used before this decoupling when
    /// no editor surface exists yet.
    @MainActor
    init(editorNSView: EditorNSView?) {
        if let v = editorNSView {
            let presented = v.presentedActMenuGeometry
            let committed = v.dispatcher.committedEditorSnapshot
            self.init(
                cellWidth: v.cellWidth,
                cellHeight: v.cellHeight,
                viewportWidth: v.bounds.width,
                gutterCol: Int(committed?.gutterCol ?? 0),
                gutterLeftMargin: CoreTextMetalRenderer.gutterLeftMarginPt,
                gutterRightGap: CoreTextMetalRenderer.gutterRightGapPt,
                actMenuGridCellSize: presented?.cellSize,
                presentedCaret: presented?.caret,
                verticalSeparators: committed?.metadata.verticalSeparators
            )
        } else {
            self.init(
                cellWidth: 8,
                cellHeight: 16,
                viewportWidth: 800,
                gutterCol: 0,
                gutterLeftMargin: 0,
                gutterRightGap: 0
            )
        }
    }
}

extension NativeTitleBarGeometry {
    @MainActor
    init?(window: NSWindow) {
        guard let close = window.standardWindowButton(.closeButton) else { return nil }
        let trailing = window.standardWindowButton(.zoomButton) ?? close
        let frame = close.convert(close.bounds, to: nil).union(trailing.convert(trailing.bounds, to: nil))
        let windowTop = window.frame.height
        self.init(
            nativeHeight: windowTop - window.contentLayoutRect.maxY,
            trafficLightFrame: CGRect(x: frame.minX, y: windowTop - frame.maxY, width: frame.width, height: frame.height)
        )
    }
}

extension WindowChrome {
    /// Snapshots the window chrome metrics off the `@Observable` `AppState`.
    @MainActor
    init(appState: AppState) {
        self.init(
            isFullScreen: appState.isFullScreen,
            nativeTitleBar: appState.nativeTitleBar,
            title: appState.windowTitle,
            backgroundIsDark: appState.windowBgIsDark
        )
    }
}
