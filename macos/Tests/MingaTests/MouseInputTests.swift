/// Tests for mouse event handling in EditorNSView.
///
/// Verifies that mouse events (click, drag, scroll, right-click, middle-click)
/// are correctly converted to protocol events with the right button, modifiers,
/// event type, click count, and cell coordinates.
///
/// Uses SpyEncoder to capture the protocol events sent by the view.
/// NSEvent.mouseEvent creates synthetic events at known pixel positions;
/// the view's cellPosition divides by cell dimensions to get grid coordinates.

@testable import MingaUI
import Testing
import Foundation
import AppKit
import MingaProtocol

@MainActor
private final class FocusStealingView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@Suite("EditorNSView Mouse Input")
struct MouseInputTests {

    /// Helper to create an EditorNSView with SpyEncoder for mouse testing.
    /// Uses scale=1.0 so cell dimensions are predictable (no Retina scaling
    /// of the coordinate math; cellWidth/cellHeight are in points).
    @MainActor
    private func makeView(spy: SpyEncoder, factories: NativeRenderFactories = .production) -> EditorNSView? {
        let fm = FontManager(name: "Menlo", size: 13.0, scale: 1.0)
        let guiState = GUIState()
        let disp = CommandDispatcher(cols: 80, rows: 24, guiState: guiState)
        guard let ctRenderer = makeOffscreenRenderer(factories: factories, fontManager: fm) else { return nil }
        let view = EditorNSView(encoder: spy, dispatcher: disp,
                                coreTextRenderer: ctRenderer, fontManager: fm)
        view.editorInput = guiState.editorInput
        // Give the view a real frame so cellPosition math works.
        // Without a window, convert(_:from:) returns the point unchanged,
        // so locationInWindow IS the local point.
        view.frame = NSRect(x: 0, y: 0,
                           width: CGFloat(fm.cellWidth) * 80,
                           height: CGFloat(fm.cellHeight) * 24)
        return view
    }

    @MainActor
    private func makeWindowedView(spy: SpyEncoder) -> (view: EditorNSView, window: NSWindow, textField: NSTextField)? {
        guard let view = makeView(spy: spy) else { return nil }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: view.frame.width, height: view.frame.height),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: view.frame)
        let textField = NSTextField(frame: NSRect(x: 16, y: 16, width: 160, height: 24))
        container.addSubview(view)
        container.addSubview(textField)
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        return (view, window, textField)
    }

    @MainActor
    private func installPaneGeometryDivider(view: EditorNSView, dividerCol: UInt16) throws {
        let geometry = GUIPaneGeometry(
            windowId: 1,
            totalRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
            contentRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
            textRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 24),
            clipRect: GUICellRect(row: 0, col: 0, width: 80, height: 24),
            viewport: GUIViewportSummary(top: 0, left: 0, rows: 24, cols: 80, totalLines: 24, visualRowOffset: 0, totalVisualRows: 24),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
            hitRegions: [
                GUIHitRegion(kind: .divider, rect: GUICellRect(row: 0, col: dividerCol, width: 0, height: 24), windowId: 1)
            ]
        )

        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: [], selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            paneGeometry: geometry
        )
        _ = try commitEditorFrame(view, contents: [content])
    }

    /// Required theme slots painted neutral grey so the keyframe theme-completeness
    /// gate passes. Committed `themeColors` freeze from pre-apply defaults, so the
    /// values do not affect hit testing.
    @MainActor
    private func committedThemeSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
        CommandDispatcher.requiredThemeSlots.map { ($0, 0x99, 0x99, 0x99) }
    }

    /// Derives a committed pane geometry from a gutter so the snapshot freeze
    /// accepts the surface. Mirrors the production/preview geometry derivation:
    /// the editor authority now lives only on `CommittedEditorSnapshot` (#2999
    /// AC6), so tests drive a real keyframe rather than mutating removed
    /// `FrameState` fields.
    @MainActor
    private func paneGeometry(
        for gutter: Wire.WindowGutter,
        viewport: GUIViewportSummary? = nil,
        hitRegions: [GUIHitRegion] = []
    ) -> GUIPaneGeometry {
        let gutterWidth = min(UInt16(gutter.lineNumberWidth) + UInt16(gutter.signColWidth), gutter.contentWidth)
        let totalRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol, width: gutter.contentWidth, height: gutter.contentHeight)
        let textRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol + gutterWidth, width: gutter.contentWidth - gutterWidth, height: gutter.contentHeight)
        let gutterRect = GUICellRect(row: gutter.contentRow, col: gutter.contentCol, width: gutterWidth, height: gutter.contentHeight)
        let resolvedViewport = viewport ?? GUIViewportSummary(
            top: 0, left: 0, rows: gutter.contentHeight, cols: textRect.width,
            totalLines: UInt32(gutter.contentHeight), visualRowOffset: 0, totalVisualRows: UInt32(gutter.contentHeight)
        )
        return GUIPaneGeometry(
            windowId: gutter.windowId,
            totalRect: totalRect,
            contentRect: totalRect,
            textRect: textRect,
            gutterRect: gutterRect,
            clipRect: totalRect,
            viewport: resolvedViewport,
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: UInt16(gutter.lineNumberWidth), signColWidth: UInt16(gutter.signColWidth)),
            hitRegions: hitRegions
        )
    }

    /// Builds a complete window surface content matching a gutter's geometry so
    /// the committed keyframe can carry the gutter (every committed gutter needs
    /// a referencing window content with a compatible pane geometry).
    @MainActor
    private func windowContent(
        for gutter: Wire.WindowGutter,
        rows: [GUIVisualRow] = [],
        geometry: GUIPaneGeometry? = nil,
        scrollPresentation: GUIScrollPresentation? = nil,
        accessibilityGeneration: UInt64 = 0
    ) throws -> GUIWindowContent {
        try GUIWindowContent(
            windowId: gutter.windowId, fullRefresh: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: rows, selection: nil,
            searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            paneGeometry: geometry ?? paneGeometry(for: gutter),
            scrollPresentation: scrollPresentation,
            accessibilityGeneration: accessibilityGeneration
        )
    }

    /// Publishes an editor keyframe through the real begin/commit path so the
    /// committed snapshot is the sole editor authority, then (by default) promotes
    /// it to the visible presentation that production hit testing reads via
    /// `dispatcher.visibleEditorPresentation?.snapshot`. Pass `promote: false` to
    /// model a committed-but-unpresented frame whose gutters must stay invisible
    /// to interaction.
    @MainActor
    @discardableResult
    private func commitEditorFrame(
        _ view: EditorNSView,
        frameSeq: UInt32 = 1,
        contents: [GUIWindowContent] = [],
        gutters: [Wire.WindowGutter] = [],
        indentGuides: [IndentGuideData] = [],
        cursorShape: CursorShape? = nil,
        splitSeparators: (borderColor: UInt32, verticals: [Wire.VerticalSeparator], horizontals: [Wire.HorizontalSeparator])? = nil,
        promote: Bool = true,
        localTransform: EditorLocalPresentationTransform? = nil
    ) throws -> CommittedEditorSnapshot {
        let dispatcher = view.dispatcher
        dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: committedThemeSlots()))
        if let cursorShape {
            dispatcher.dispatch(.setCursorShape(cursorShape))
        }
        for content in contents {
            dispatcher.dispatch(.guiWindowContent(data: content))
        }
        for gutter in gutters {
            dispatcher.dispatch(.guiGutter(data: gutter))
        }
        for guides in indentGuides {
            dispatcher.dispatch(.guiIndentGuides(data: guides))
        }
        if let splitSeparators {
            dispatcher.dispatch(.guiSplitSeparators(
                borderColor: splitSeparators.borderColor,
                verticals: splitSeparators.verticals,
                horizontals: splitSeparators.horizontals
            ))
        }
        dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        if promote {
            dispatcher.promoteVisibleEditorPresentation(snapshot: snapshot, localTransform: localTransform)
        }
        return snapshot
    }

    /// Creates a mouse event at the given pixel position.
    private func mouseEvent(
        type: NSEvent.EventType,
        location: NSPoint,
        modifiers: NSEvent.ModifierFlags = [],
        clickCount: Int = 1
    ) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: clickCount,
            pressure: type == .leftMouseUp ? 0.0 : 1.0
        )
    }

    // MARK: - Left click

    @Test("SwiftUI focus reclaim and window updates yield to native text editing")
    @MainActor func automaticFocusReclaimYieldsToNativeTextInput() async throws {
        let spy = SpyEncoder()
        guard let (view, window, textField) = makeWindowedView(spy: spy) else { return }

        #expect(window.makeFirstResponder(textField))
        let fieldEditor = try #require(window.firstResponder as? NSTextView)
        fieldEditor.setSelectedRange(NSRange(location: 0, length: 0))

        view.swiftUIUpdateDidOccur()
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
        await Task.yield()
        await Task.yield()

        #expect(window.firstResponder === fieldEditor)
        #expect(fieldEditor.selectedRange() == NSRange(location: 0, length: 0))
        #expect(spy.mouseEventCalls.isEmpty)
    }

    @Test("window updates reclaim focus while detach and reattach invalidate stale work")
    @MainActor func windowUpdateAndDetachmentLifecycle() async throws {
        let spy = SpyEncoder()
        guard let (view, window, _) = makeWindowedView(spy: spy) else { return }
        let focusStealer = FocusStealingView(frame: NSRect(x: 200, y: 16, width: 100, height: 24))
        window.contentView?.addSubview(focusStealer)
        await Task.yield()

        #expect(window.makeFirstResponder(focusStealer))
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
        await Task.yield()
        #expect(window.firstResponder === view)

        #expect(window.makeFirstResponder(focusStealer))
        view.swiftUIUpdateDidOccur()
        view.removeFromSuperview()
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
        await Task.yield()
        await Task.yield()
        #expect(window.firstResponder === focusStealer)

        window.contentView?.addSubview(view)
        await Task.yield()
        #expect(window.makeFirstResponder(focusStealer))
        NotificationCenter.default.post(name: NSWindow.didUpdateNotification, object: window)
        await Task.yield()
        #expect(window.firstResponder === view)
    }

    @Test("presentation focus yields to active native text editing")
    @MainActor func presentationFocusYieldsToNativeTextInput() throws {
        let spy = SpyEncoder()
        guard let (view, window, textField) = makeWindowedView(spy: spy) else { return }

        #expect(window.makeFirstResponder(textField))
        let fieldEditor = try #require(window.firstResponder as? NSTextView)

        #expect(!view.focusPolicy.requestPresentationFocus())
        #expect(window.firstResponder === fieldEditor)
    }

    @Test("pending presentation focus observation detaches and reattaches with the editor")
    @MainActor func pendingPresentationFocusObservationLifecycle() async throws {
        let spy = SpyEncoder()
        guard let (view, window, textField) = makeWindowedView(spy: spy) else { return }
        let focusStealer = FocusStealingView(frame: NSRect(x: 200, y: 16, width: 100, height: 24))
        window.contentView?.addSubview(focusStealer)

        #expect(window.makeFirstResponder(textField))
        let fieldEditor = try #require(window.firstResponder as? NSTextView)
        #expect(!view.focusPolicy.requestPresentationFocus())
        #expect(window.firstResponder === fieldEditor)

        view.removeFromSuperview()
        #expect(window.makeFirstResponder(focusStealer))
        await Task.yield()
        await Task.yield()
        #expect(window.firstResponder === focusStealer)

        window.contentView?.addSubview(view)
        await Task.yield()
        #expect(window.makeFirstResponder(textField))
        _ = try #require(window.firstResponder as? NSTextView)
        #expect(!view.focusPolicy.requestPresentationFocus())
        #expect(window.makeFirstResponder(focusStealer))
        await Task.yield()
        await Task.yield()
        #expect(window.firstResponder === view)

        #expect(window.makeFirstResponder(focusStealer))
        await Task.yield()
        await Task.yield()
        #expect(window.firstResponder === view)

        #expect(window.makeFirstResponder(textField))
        let restoredFieldEditor = try #require(window.firstResponder as? NSTextView)
        await Task.yield()
        await Task.yield()
        #expect(window.firstResponder === restoredFieldEditor)
    }

    @Test("native modal close restoration is immediate for an attached editor and a no-op while detached")
    @MainActor func nativeModalCloseRestorationLifecycle() throws {
        let spy = SpyEncoder()
        guard let (view, window, _) = makeWindowedView(spy: spy) else { return }
        let focusStealer = FocusStealingView(frame: NSRect(x: 200, y: 16, width: 100, height: 24))
        window.contentView?.addSubview(focusStealer)

        #expect(window.makeFirstResponder(focusStealer))
        view.removeFromSuperview()
        window.orderOut(nil)
        view.focusPolicy.restoreAfterNativeModal()
        #expect(!window.isVisible)
        #expect(window.firstResponder === focusStealer)

        window.contentView?.addSubview(view)
        #expect(window.makeFirstResponder(focusStealer))
        window.orderOut(nil)
        view.focusPolicy.restoreAfterNativeModal()
        #expect(window.isVisible)
        #expect(window.isKeyWindow)
        #expect(window.firstResponder === view)
    }

    @Test("mouseDown sends left button press and reclaims first responder")
    @MainActor func leftMouseDown() throws {
        let spy = SpyEncoder()
        guard let (view, window, textField) = makeWindowedView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        #expect(window.makeFirstResponder(textField))
        #expect(window.firstResponder is NSText)

        // Click at pixel (cw * 10, ch * 5) = cell (row=5, col=10)
        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: cw * 10, y: ch * 5)) else { return }
        view.mouseDown(with: event)

        #expect(window.firstResponder === view)
        #expect(spy.mouseEventCalls.count == 1)
        let call = spy.mouseEventCalls[0]
        #expect(call.button == MOUSE_BUTTON_LEFT)
        #expect(call.eventType == MOUSE_PRESS)
        #expect(call.row == 5)
        #expect(call.col == 10)
        #expect(call.clickCount == 1)
    }

    @Test("mouseDown snaps vertical divider press to separator column")
    @MainActor func leftMouseDownSnapsVerticalDividerPress() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        try commitEditorFrame(view, splitSeparators: (
            borderColor: 0x555555,
            verticals: [Wire.VerticalSeparator(col: 40, startRow: 0, endRow: 23)],
            horizontals: []
        ))

        guard let event = mouseEvent(type: .leftMouseDown, location: NSPoint(x: cw * 40 - 1, y: ch * 5.5)) else { return }
        view.mouseDown(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls[0].row == 5)
        #expect(spy.mouseEventCalls[0].col == 40)
    }

    @Test("mouseDown outside divider pixel tolerance uses normal cell coordinates")
    @MainActor func leftMouseDownOutsideVerticalDividerToleranceDoesNotSnap() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        try commitEditorFrame(view, splitSeparators: (
            borderColor: 0x555555,
            verticals: [Wire.VerticalSeparator(col: 40, startRow: 0, endRow: 23)],
            horizontals: []
        ))

        guard let event = mouseEvent(type: .leftMouseDown, location: NSPoint(x: cw * 40 - cw * 0.75, y: ch * 5.5)) else { return }
        view.mouseDown(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls[0].row == 5)
        #expect(spy.mouseEventCalls[0].col == 39)
    }

    @Test("mouseDown uses paneGeometry divider tolerance without guiSplitSeparators")
    @MainActor func leftMouseDownUsesPaneGeometryDividerTolerance() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight
        try installPaneGeometryDivider(view: view, dividerCol: 40)

        guard let leftEvent = mouseEvent(type: .leftMouseDown, location: NSPoint(x: cw * 40 - 1, y: ch * 5.5)) else { return }
        view.mouseDown(with: leftEvent)
        guard let rightEvent = mouseEvent(type: .leftMouseDown, location: NSPoint(x: cw * 40 + 1, y: ch * 6.5)) else { return }
        view.mouseDown(with: rightEvent)

        #expect(spy.mouseEventCalls.count == 2)
        #expect(spy.mouseEventCalls[0].row == 5)
        #expect(spy.mouseEventCalls[0].col == 40)
        #expect(spy.mouseEventCalls[1].row == 6)
        #expect(spy.mouseEventCalls[1].col == 40)
    }

    @Test("mouseDown maps split pane content with per-window gutter padding")
    @MainActor func leftMouseDownUsesPaneGutter() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        let clickedGutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 12,
            isActive: false, contentWidth: 40, cursorLine: 3, lineNumberStyle: .hybrid,
            lineNumberWidth: 4, signColWidth: 1, entries: []
        )
        let activeWideGutter = Wire.WindowGutter(
            windowId: 2, contentRow: 0, contentCol: 41, contentHeight: 24,
            isActive: true, contentWidth: 39, cursorLine: 3, lineNumberStyle: .hybrid,
            lineNumberWidth: 8, signColWidth: 1, entries: []
        )
        try commitEditorFrame(
            view,
            contents: [try windowContent(for: clickedGutter), try windowContent(for: activeWideGutter)],
            gutters: [clickedGutter, activeWideGutter]
        )

        let firstTextColX = CoreTextMetalRenderer.gutterLeftMarginPt + CGFloat(clickedGutter.lineNumberWidth + clickedGutter.signColWidth) * cw + CoreTextMetalRenderer.gutterRightGapPt + cw * 0.2
        guard let event = mouseEvent(type: .leftMouseDown, location: NSPoint(x: firstTextColX, y: ch * 2.5)) else { return }
        view.mouseDown(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls[0].row == 2)
        #expect(spy.mouseEventCalls[0].col == 5)
    }

    @Test("mouseUp sends left button release")
    @MainActor func leftMouseUp() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = mouseEvent(type: .leftMouseUp,
                                     location: NSPoint(x: 0, y: 0)) else { return }
        view.mouseUp(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls[0].button == MOUSE_BUTTON_LEFT)
        #expect(spy.mouseEventCalls[0].eventType == MOUSE_RELEASE)
    }

    @Test("double-click forwards clickCount=2")
    @MainActor func doubleClick() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: 0, y: 0),
                                     clickCount: 2) else { return }
        view.mouseDown(with: event)

        #expect(spy.mouseEventCalls[0].clickCount == 2)
    }

    @Test("triple-click forwards clickCount=3")
    @MainActor func tripleClick() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: 0, y: 0),
                                     clickCount: 3) else { return }
        view.mouseDown(with: event)

        #expect(spy.mouseEventCalls[0].clickCount == 3)
    }

    // MARK: - Right click

    @Test("rightMouseDown sends right button press")
    @MainActor func rightMouseDown() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = mouseEvent(type: .rightMouseDown,
                                     location: NSPoint(x: 0, y: 0)) else { return }
        view.rightMouseDown(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls[0].button == MOUSE_BUTTON_RIGHT)
        #expect(spy.mouseEventCalls[0].eventType == MOUSE_PRESS)
    }

    @Test("Ctrl-primary click sends a secondary press and release even if Ctrl is lifted first")
    @MainActor func controlClickUsesSecondaryButton() throws {
        let spy = SpyEncoder()
        let view = try #require(makeView(spy: spy, factories: offscreenNativeTestFactories()))
        let point = NSPoint(x: 20, y: 20)
        let press = try #require(mouseEvent(type: .leftMouseDown, location: point, modifiers: .control))
        let release = try #require(mouseEvent(type: .leftMouseUp, location: point))

        view.mouseDown(with: press)
        view.mouseUp(with: release)

        #expect(spy.mouseEventCalls.map(\.button) == [MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_RIGHT])
        #expect(spy.mouseEventCalls.map(\.modifiers) == [0, 0])
        #expect(spy.mouseEventCalls.map(\.eventType) == [MOUSE_PRESS, MOUSE_RELEASE])
    }

    // MARK: - Middle click

    @Test("otherMouseDown sends middle button press")
    @MainActor func middleMouseDown() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = mouseEvent(type: .otherMouseDown,
                                     location: NSPoint(x: 0, y: 0)) else { return }
        view.otherMouseDown(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls[0].button == MOUSE_BUTTON_MIDDLE)
        #expect(spy.mouseEventCalls[0].eventType == MOUSE_PRESS)
    }

    @Test("inactive pane definition and middle-click gestures retain their screen target")
    @MainActor func inactivePaneTargetedGestures() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        let activeGutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 24,
            isActive: true, contentWidth: 40, cursorLine: 0, lineNumberStyle: .none,
            lineNumberWidth: 0, signColWidth: 0, entries: []
        )
        let inactiveGutter = Wire.WindowGutter(
            windowId: 2, contentRow: 0, contentCol: 41, contentHeight: 24,
            isActive: false, contentWidth: 39, cursorLine: 0, lineNumberStyle: .none,
            lineNumberWidth: 0, signColWidth: 0, entries: []
        )
        try commitEditorFrame(
            view,
            contents: [try windowContent(for: activeGutter), try windowContent(for: inactiveGutter)],
            gutters: [activeGutter, inactiveGutter]
        )

        let location = NSPoint(x: cw * 50.5, y: ch * 6.5)
        guard let definition = mouseEvent(type: .leftMouseDown, location: location, modifiers: .command),
              let paste = mouseEvent(type: .otherMouseDown, location: location) else { return }

        view.mouseDown(with: definition)
        view.otherMouseDown(with: paste)

        #expect(spy.mouseEventCalls.count == 2)
        #expect(spy.mouseEventCalls[0].row == 6)
        #expect(spy.mouseEventCalls[0].col == 50)
        #expect(spy.mouseEventCalls[0].button == MOUSE_BUTTON_LEFT)
        #expect(spy.mouseEventCalls[0].modifiers & 0x08 != 0)
        #expect(spy.mouseEventCalls[1].row == 6)
        #expect(spy.mouseEventCalls[1].col == 50)
        #expect(spy.mouseEventCalls[1].button == MOUSE_BUTTON_MIDDLE)
    }

    // MARK: - Drag

    @Test("mouseDragged sends drag event with left button")
    @MainActor func mouseDrag() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        guard let event = mouseEvent(type: .leftMouseDragged,
                                     location: NSPoint(x: cw * 15, y: ch * 3)) else { return }
        view.mouseDragged(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        let call = spy.mouseEventCalls[0]
        #expect(call.button == MOUSE_BUTTON_LEFT)
        #expect(call.eventType == MOUSE_DRAG)
        #expect(call.row == 3)
        #expect(call.col == 15)
    }

    @Test("mouseDown on fold chevron sends fold toggle instead of generic mouse input")
    @MainActor func foldChevronClickUsesSpecialAction() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        let activeGutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 24,
            isActive: true, contentWidth: 80, cursorLine: 11, lineNumberStyle: .hybrid,
            lineNumberWidth: 4, signColWidth: 3,
            entries: [Wire.GutterEntry(bufLine: 11, displayType: .normal, signType: .none)]
        )
        let inactiveGutter = Wire.WindowGutter(
            windowId: 7, contentRow: 0, contentCol: 20, contentHeight: 24,
            isActive: false, contentWidth: 80, cursorLine: 42, lineNumberStyle: .hybrid,
            lineNumberWidth: 4, signColWidth: 3,
            entries: [
                Wire.GutterEntry(bufLine: 41, displayType: .normal, signType: .none),
                Wire.GutterEntry(bufLine: 42, displayType: .foldStart, signType: .none, foldEndLine: 50)
            ]
        )
        let activeContent = try windowContent(for: activeGutter)
        let inactiveContent = try windowContent(
            for: inactiveGutter,
            scrollPresentation: GUIScrollPresentation(
                windowId: 7, resetRequired: false, anchorTop: 42, anchorLeft: 0, anchorVisualRowOffset: 0,
                visibleStartLine: 42, visibleEndLine: 43, overscanStartLine: 41, overscanEndLine: 43,
                contentEpoch: 1, layoutGeneration: 1
            ),
            accessibilityGeneration: 77
        )
        try commitEditorFrame(
            view,
            contents: [activeContent, inactiveContent],
            gutters: [activeGutter, inactiveGutter]
        )

        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: cw * 22.2, y: ch * 0.5)) else { return }
        view.mouseDown(with: event)

        #expect(spy.actions == [.foldToggleAtLine(windowID: 7, generation: 77, bufferLine: 42)])
        #expect(spy.mouseEventCalls.isEmpty)
    }

    @Test("fold chevron hit testing uses payload-local overscan for wrapped rows")
    @MainActor func foldChevronHitTestingUsesPayloadLocalOverscanForWrappedRows() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        let gutter = Wire.WindowGutter(
            windowId: 7, contentRow: 0, contentCol: 0, contentHeight: 2,
            isActive: true, contentWidth: 20, cursorLine: 10, lineNumberStyle: .hybrid,
            lineNumberWidth: 4, signColWidth: 3,
            entries: [
                Wire.GutterEntry(bufLine: 10, displayType: .foldStart, signType: .none, foldEndLine: 12),
                Wire.GutterEntry(bufLine: 11, displayType: .foldStart, signType: .none, foldEndLine: 13)
            ]
        )
        let geometry = GUIPaneGeometry(
            windowId: 7,
            totalRect: GUICellRect(row: 0, col: 0, width: 20, height: 2),
            contentRect: GUICellRect(row: 0, col: 0, width: 20, height: 2),
            textRect: GUICellRect(row: 0, col: 7, width: 13, height: 2),
            gutterRect: GUICellRect(row: 0, col: 0, width: 7, height: 2),
            clipRect: GUICellRect(row: 0, col: 0, width: 20, height: 2),
            viewport: GUIViewportSummary(top: 10, left: 0, rows: 2, cols: 20, totalLines: 20, visualRowOffset: 1, totalVisualRows: 5),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 4, signColWidth: 3),
            hitRegions: []
        )

        let content = try GUIWindowContent(
            windowId: 7, fullRefresh: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: [
                GUIVisualRow(kind: .normal, rowId: 1, bufLine: 10, contentHash: 1, text: "first", spans: []),
                GUIVisualRow(kind: .normal, rowId: 2, bufLine: 10, contentHash: 2, text: "second", spans: []),
                GUIVisualRow(kind: .normal, rowId: 3, bufLine: 11, contentHash: 3, text: "third", spans: [])
            ],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: geometry,
            scrollPresentation: GUIScrollPresentation(
                windowId: 7, resetRequired: false, anchorTop: 10, anchorLeft: 0, anchorVisualRowOffset: 1,
                visibleStartLine: 10, visibleEndLine: 12, overscanStartLine: 10, overscanEndLine: 12,
                contentEpoch: 1, layoutGeneration: 1
            ),
            accessibilityGeneration: 88
        )
        try commitEditorFrame(view, contents: [content], gutters: [gutter])

        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: cw * 6.2, y: ch * 0.5)) else { return }
        view.mouseDown(with: event)

        #expect(spy.actions == [.foldToggleAtLine(windowID: 7, generation: 88, bufferLine: 10)])
        #expect(spy.mouseEventCalls.isEmpty)
    }

    @Test("the fold mark's click target is the last sign-and-fold cell, clear of the line number", arguments: [
        // Line numbers on: number, padding, sign, then the mark in cell 6.
        (UInt8(4), 6, [(6.5, true), (3.5, false), (4.5, false)]),
        // Line numbers off: sign, then the mark in cell 2, with no empty cell before the sign.
        (UInt8(0), 2, [(2.5, true), (0.5, false), (1.5, false)]),
    ])
    @MainActor func foldMarkClickTargetFollowsItsCell(
        lineNumberWidth: UInt8, markCell: Int, presses: [(Double, Bool)]
    ) throws {
        let gutter = Wire.WindowGutter(
            windowId: 7, contentRow: 0, contentCol: 0, contentHeight: 24,
            isActive: true, contentWidth: 80, cursorLine: 0,
            lineNumberStyle: lineNumberWidth == 0 ? .none : .absolute,
            lineNumberWidth: lineNumberWidth, signColWidth: 3,
            entries: [Wire.GutterEntry(bufLine: 0, displayType: .foldStart, signType: .none, foldEndLine: 5)]
        )
        #expect(CoreTextMetalRenderer.foldColumnOffset(gutter) == markCell)

        for (column, toggles) in presses {
            let spy = SpyEncoder()
            let view = try #require(makeView(spy: spy, factories: offscreenNativeTestFactories()))
            let header = GUIVisualRow(kind: .foldStart(sourceLines: 6), rowId: 1, bufLine: 0, contentHash: 1,
                                      text: "def f do  ⋯  5 lines", spans: [])
            let content = try windowContent(
                for: gutter, rows: [header],
                scrollPresentation: GUIScrollPresentation(
                    windowId: 7, resetRequired: false, anchorTop: 0, anchorLeft: 0, anchorVisualRowOffset: 0,
                    visibleStartLine: 0, visibleEndLine: 1, overscanStartLine: 0, overscanEndLine: 1,
                    contentEpoch: 1, layoutGeneration: 1
                ),
                accessibilityGeneration: 9
            )
            try commitEditorFrame(view, contents: [content], gutters: [gutter])
            let x = CoreTextMetalRenderer.gutterLeftMarginPt + view.cellWidth * column
            // Without a window the view flips the event's y, so the first row is at the top of its frame.
            let y = view.frame.height - view.cellHeight * 0.5
            let event = try #require(mouseEvent(type: .leftMouseDown, location: NSPoint(x: x, y: y)))
            view.mouseDown(with: event)

            let toggled = spy.actions.contains(.foldToggleAtLine(windowID: 7, generation: 9, bufferLine: 0))
            #expect(toggled == toggles, "a press at column \(column) toggled \(toggled): \(spy.actions)")
        }
    }

    @Test("mouseDown ignores committed-but-unpresented gutter data")
    @MainActor func staleGutterIgnoredForHitTesting() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        // A gutter that was committed but whose frame never reached the display
        // surface must stay invisible to interaction: production hit testing reads
        // only the promoted `visibleEditorPresentation`, so a committed-but-unpromoted
        // snapshot is a draw input, not an interaction authority.
        let staleGutter = Wire.WindowGutter(
            windowId: 9, contentRow: 0, contentCol: 5, contentHeight: 24,
            isActive: true, contentWidth: 80, cursorLine: 42, lineNumberStyle: .hybrid,
            lineNumberWidth: 4, signColWidth: 3,
            entries: [Wire.GutterEntry(bufLine: 42, displayType: .foldStart, signType: .none, foldEndLine: 50)]
        )
        try commitEditorFrame(
            view,
            contents: [try windowContent(for: staleGutter)],
            gutters: [staleGutter],
            promote: false
        )

        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: cw * 7.2, y: ch * 0.5)) else { return }
        view.mouseDown(with: event)

        #expect(spy.actions.isEmpty)
        #expect(spy.mouseEventCalls.count == 1)
    }

    // MARK: - Mouse move (deduplication)

    @Test("presentation scroll offset suppresses negative horizontal normalization when scrollLeft is zero")
    func presentationScrollOffsetSuppressesNegativeHorizontalNormalization() {
        let suppressed = EditorNSView.presentationScrollOffset(scrollLeft: 0, scrollOffset: CGPoint(x: -8, y: 3))
        #expect(suppressed.x == 0)
        #expect(suppressed.y == 3)

        let preserved = EditorNSView.presentationScrollOffset(scrollLeft: 2, scrollOffset: CGPoint(x: -8, y: 3))
        #expect(preserved.x == -8)
        #expect(preserved.y == 3)
    }

    @Test("elastic-only presentation offsets still count as active for pointer normalization")
    func elasticOnlyPresentationOffsetCountsAsActive() {
        #expect(EditorNSView.hasActivePresentationOffset(scrollPixelOffset: .zero, scrollElasticOffsetY: 4) == true)
        #expect(EditorNSView.hasActivePresentationOffset(scrollPixelOffset: CGPoint(x: 3, y: 0), scrollElasticOffsetY: 0) == true)
        #expect(EditorNSView.hasActivePresentationOffset(scrollPixelOffset: .zero, scrollElasticOffsetY: 0) == false)
    }

    @Test("gesture-end settle uses the presented pane and effective offset")
    func gestureEndSettleNormalizesPresentedRow() throws {
        let presentation = try #require(EditorNSView.localScrollPresentation(
            targetWindowId: nil,
            thumbDragWindowId: nil,
            settleWindowId: 7,
            elasticWindowId: nil,
            scrollPixelOffset: CGPoint(x: 0, y: 12),
            scrollElasticOffsetY: 0
        ))

        let normalized = normalizedPoint(NSPoint(x: 25, y: 25), rawPointWindowId: 7, presentation: presentation)
        #expect(presentation.windowId == 7)
        #expect(normalized.y == 37)
        #expect(Int(normalized.y / 10) == 3)
    }

    @Test("elastic rebound is included in the effective pointer offset")
    func elasticReboundNormalizesPresentedRow() throws {
        let presentation = try #require(EditorNSView.localScrollPresentation(
            targetWindowId: nil,
            thumbDragWindowId: nil,
            settleWindowId: nil,
            elasticWindowId: 7,
            scrollPixelOffset: .zero,
            scrollElasticOffsetY: 8
        ))

        let normalized = normalizedPoint(NSPoint(x: 25, y: 25), rawPointWindowId: 7, presentation: presentation)
        #expect(presentation.offset.y == 8)
        #expect(normalized.y == 33)
    }

    @Test("elastic offset contributes only to its presentation owner")
    func elasticOffsetStaysWithItsOwner() throws {
        let differentOwner = try #require(EditorNSView.localScrollPresentation(
            targetWindowId: nil,
            thumbDragWindowId: nil,
            settleWindowId: 7,
            elasticWindowId: 8,
            scrollPixelOffset: CGPoint(x: 0, y: 6),
            scrollElasticOffsetY: 9
        ))
        let sharedOwner = try #require(EditorNSView.localScrollPresentation(
            targetWindowId: nil,
            thumbDragWindowId: nil,
            settleWindowId: 7,
            elasticWindowId: 7,
            scrollPixelOffset: CGPoint(x: 0, y: 6),
            scrollElasticOffsetY: 9
        ))

        #expect(differentOwner.offset.y == 6)
        #expect(sharedOwner.offset.y == 15)
    }

    @Test("thumb-drag reconciliation uses its presented pane")
    func thumbDragReconciliationNormalizesPresentedRow() throws {
        let presentation = try #require(EditorNSView.localScrollPresentation(
            targetWindowId: nil,
            thumbDragWindowId: 7,
            settleWindowId: 8,
            elasticWindowId: 9,
            scrollPixelOffset: CGPoint(x: 0, y: -10),
            scrollElasticOffsetY: 0
        ))

        let normalized = normalizedPoint(NSPoint(x: 25, y: 35), rawPointWindowId: 7, presentation: presentation)
        #expect(presentation.windowId == 7)
        #expect(normalized.y == 25)
    }

    @Test("authoritative re-anchor removes pointer normalization")
    func authoritativeReanchorRemovesPointerTransform() {
        let presentation = EditorNSView.localScrollPresentation(
            targetWindowId: nil,
            thumbDragWindowId: nil,
            settleWindowId: nil,
            elasticWindowId: nil,
            scrollPixelOffset: CGPoint(x: 0, y: 12),
            scrollElasticOffsetY: 4
        )
        let point = NSPoint(x: 25, y: 25)

        #expect(presentation == nil)
        #expect(normalizedPoint(point, rawPointWindowId: 7, presentation: presentation) == point)
    }

    @Test("pointer normalization classifies the raw pane before translation")
    func rawPaneOwnershipPreventsCrossPaneTranslation() {
        let presentation = EditorNSView.LocalScrollPresentation(windowId: 7, offset: CGPoint(x: 0, y: 12))
        let point = NSPoint(x: 25, y: 25)

        #expect(normalizedPoint(point, rawPointWindowId: 8, presentation: presentation) == point)
    }

    @Test("pointer normalization clamps clicks at visible top and bottom boundaries")
    func boundaryClicksStayInPresentedPane() {
        let down = EditorNSView.LocalScrollPresentation(windowId: 7, offset: CGPoint(x: 0, y: 15))
        let up = EditorNSView.LocalScrollPresentation(windowId: 7, offset: CGPoint(x: 0, y: -15))
        let top = normalizedPoint(NSPoint(x: 25, y: 20.001), rawPointWindowId: 7, presentation: up)
        let bottom = normalizedPoint(NSPoint(x: 25, y: 49.999), rawPointWindowId: 7, presentation: down)

        #expect(Int(top.y / 10) == 2)
        #expect(Int(bottom.y / 10) == 4)
        #expect(top.y >= 20)
        #expect(bottom.y < 50)
    }

    private func normalizedPoint(
        _ point: NSPoint,
        rawPointWindowId: UInt16?,
        presentation: EditorNSView.LocalScrollPresentation?
    ) -> NSPoint {
        EditorNSView.presentationNormalizedPoint(
            point,
            rawPointWindowId: rawPointWindowId,
            presentation: presentation,
            targetContentRect: GUICellRect(row: 2, col: 2, width: 4, height: 3),
            scrollLeft: 0,
            cellWidth: 10,
            cellHeight: 10
        )
    }

    @Test("selection drag active only while the mouse button is down for a plain text drag (#2661)")
    func selectionDragActiveOnlyForPlainTextDrag() {
        // No mouse button down: never a drag.
        #expect(EditorNSView.isSelectionDragActive(hasMouseDownPoint: false, isDividerDragActive: false, isDraggingScrollIndicator: false) == false)

        // Plain left-mouse-down drag with no divider/scrollbar interaction: a selection drag.
        #expect(EditorNSView.isSelectionDragActive(hasMouseDownPoint: true, isDividerDragActive: false, isDraggingScrollIndicator: false) == true)

        // Pane-divider drag also holds the mouse button down but is not a selection drag.
        #expect(EditorNSView.isSelectionDragActive(hasMouseDownPoint: true, isDividerDragActive: true, isDraggingScrollIndicator: false) == false)

        // Scrollbar-thumb drag also holds the mouse button down but is not a selection drag.
        #expect(EditorNSView.isSelectionDragActive(hasMouseDownPoint: true, isDividerDragActive: false, isDraggingScrollIndicator: true) == false)
    }

    @Test("presentation-normalized points stay inside the target pane")
    func presentationNormalizedPointClampsToTargetPane() {
        let rect = GUICellRect(row: 2, col: 4, width: 10, height: 3)
        let point = EditorNSView.clampPresentationPoint(NSPoint(x: 200, y: 200), to: rect, cellWidth: 10, cellHeight: 20)
        #expect(point.x < 140)
        #expect(point.x >= 40)
        #expect(point.y < 100)
        #expect(point.y >= 40)
    }

    @Test("top boundary smooth scroll becomes bounded elastic while content stays clamped")
    func topBoundarySmoothScrollBecomesBoundedElastic() {
        let presentation = GUIScrollPresentation(
            windowId: 1,
            resetRequired: false,
            anchorTop: 10,
            anchorLeft: 0,
            anchorVisualRowOffset: 0,
            visibleStartLine: 10,
            visibleEndLine: 20,
            overscanStartLine: 10,
            overscanEndLine: 21,
            contentEpoch: 1,
            layoutGeneration: 1
        )

        let translation = EditorNSView.presentationScrollTranslation(
            scrollPresentation: presentation,
            scrollOffsetY: 8,
            scrollDeltaY: 120,
            payloadOverscanBefore: 0,
            payloadOverscanAfter: 1,
            boundaryBefore: 0,
            boundaryAfter: 1
        )

        // Pulling past the top: the caller feeds the negative pull into the rubber-band curve.
        #expect(translation == .elastic(pullDelta: -120))
    }

    @Test("bottom boundary smooth scroll becomes bounded elastic while content stays clamped")
    func bottomBoundarySmoothScrollBecomesBoundedElastic() {
        let presentation = GUIScrollPresentation(
            windowId: 1,
            resetRequired: false,
            anchorTop: 10,
            anchorLeft: 0,
            anchorVisualRowOffset: 0,
            visibleStartLine: 10,
            visibleEndLine: 20,
            overscanStartLine: 9,
            overscanEndLine: 20,
            contentEpoch: 1,
            layoutGeneration: 1
        )

        let translation = EditorNSView.presentationScrollTranslation(
            scrollPresentation: presentation,
            scrollOffsetY: 8,
            scrollDeltaY: -120,
            payloadOverscanBefore: 1,
            payloadOverscanAfter: 0,
            boundaryBefore: 1,
            boundaryAfter: 0
        )

        // Pulling past the bottom: the caller feeds the positive pull into the rubber-band curve.
        #expect(translation == .elastic(pullDelta: 120))
    }

    @Test("middle smooth scroll keeps normal content offset")
    func middleSmoothScrollKeepsNormalContentOffset() {
        let presentation = GUIScrollPresentation(
            windowId: 1,
            resetRequired: false,
            anchorTop: 10,
            anchorLeft: 0,
            anchorVisualRowOffset: 0,
            visibleStartLine: 10,
            visibleEndLine: 20,
            overscanStartLine: 9,
            overscanEndLine: 21,
            contentEpoch: 1,
            layoutGeneration: 1
        )

        let translation = EditorNSView.presentationScrollTranslation(
            scrollPresentation: presentation,
            scrollOffsetY: 8,
            scrollDeltaY: 12,
            payloadOverscanBefore: 1,
            payloadOverscanAfter: 1,
            boundaryBefore: 1,
            boundaryAfter: 1
        )

        // Renderable payload exists in the pull direction: present the content offset, no elastic.
        #expect(translation == .content(offsetY: 8))
    }

    @Test("smooth scroll clamps when document has rows but payload cannot render them")
    func smoothScrollClampsWhenPayloadCannotRenderDocumentRows() {
        let presentation = GUIScrollPresentation(
            windowId: 1,
            resetRequired: false,
            anchorTop: 10,
            anchorLeft: 0,
            anchorVisualRowOffset: 5,
            visibleStartLine: 10,
            visibleEndLine: 20,
            overscanStartLine: 10,
            overscanEndLine: 20,
            contentEpoch: 1,
            layoutGeneration: 1
        )

        let translation = EditorNSView.presentationScrollTranslation(
            scrollPresentation: presentation,
            scrollOffsetY: 8,
            scrollDeltaY: 12,
            payloadOverscanBefore: 0,
            payloadOverscanAfter: 0,
            boundaryBefore: 5,
            boundaryAfter: 7
        )

        // No renderable payload but content still exists at the boundary: clamp to grid, no elastic.
        #expect(translation == .content(offsetY: 0))
    }

    @Test("mid-document wrapped scroll with no payload rows before does not bounce at top")
    func midDocumentWrappedScrollWithoutPayloadBeforeDoesNotBounceAtTop() throws {
        let geometry = GUIPaneGeometry(
            windowId: 1,
            totalRect: GUICellRect(row: 0, col: 0, width: 10, height: 5),
            contentRect: GUICellRect(row: 0, col: 0, width: 10, height: 5),
            textRect: GUICellRect(row: 0, col: 0, width: 10, height: 2),
            gutterRect: GUICellRect(row: 0, col: 0, width: 2, height: 5),
            clipRect: GUICellRect(row: 0, col: 0, width: 10, height: 5),
            viewport: GUIViewportSummary(top: 20, left: 0, rows: 2, cols: 10, totalLines: 100, visualRowOffset: 0, totalVisualRows: 300),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 1, signColWidth: 1),
            hitRegions: []
        )
        let presentation = GUIScrollPresentation(
            windowId: 1,
            resetRequired: false,
            anchorTop: 20,
            anchorLeft: 0,
            anchorVisualRowOffset: 0,
            visibleStartLine: 20,
            visibleEndLine: 22,
            overscanStartLine: 20,
            overscanEndLine: 22,
            contentEpoch: 1,
            layoutGeneration: 1
        )
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 1, cursorVisible: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0,
            rows: [
                GUIVisualRow(kind: .normal, rowId: 1, bufLine: 20, contentHash: 1, text: "visible", spans: []),
                GUIVisualRow(kind: .normal, rowId: 2, bufLine: 21, contentHash: 2, text: "visible", spans: [])
            ],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [], paneGeometry: geometry, cursorline: nil,
            scrollPresentation: presentation
        )

        let payload = EditorNSView.presentationScrollPayloadOverscanBounds(for: content, scrollPresentation: presentation)
        let boundary = EditorNSView.presentationScrollBoundaryAvailability(for: content, scrollPresentation: presentation)
        let translation = EditorNSView.presentationScrollTranslation(
            scrollPresentation: presentation,
            scrollOffsetY: 8,
            scrollDeltaY: 120,
            payloadOverscanBefore: payload.before,
            payloadOverscanAfter: payload.after,
            boundaryBefore: boundary.before,
            boundaryAfter: boundary.after
        )

        #expect(payload.before == 0)
        #expect(boundary.before == 1)
        // Content still exists above (boundary.before == 1), so no top rubber band.
        #expect(translation == .content(offsetY: 0))
    }

    @Test("mouseMoved sends motion event")
    @MainActor func mouseMove() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        guard let event = mouseEvent(type: .mouseMoved,
                                     location: NSPoint(x: cw * 5, y: ch * 2)) else { return }
        view.mouseMoved(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls[0].button == MOUSE_BUTTON_NONE)
        #expect(spy.mouseEventCalls[0].eventType == MOUSE_MOTION)
    }

    @Test("font transition updates hit testing to manager metrics")
    @MainActor func fontTransitionUpdatesHitTesting() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let manager = view.fontManager

        let update = manager.setPrimaryFont(FontManager.Configuration(
            family: "Menlo", size: 20, scale: manager.scale, ligatures: false, weight: 5
        ))
        view.coreTextRenderer.setupRenderers(fontManager: manager)
        view.fontConfigurationChanged(metricsChanged: update.metricsChanged)

        guard let event = mouseEvent(
            type: .mouseMoved,
            location: NSPoint(x: view.cellWidth * 5.25, y: view.cellHeight * 2.25)
        ) else { return }
        view.mouseMoved(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls[0].col == 5)
        #expect(spy.mouseEventCalls[0].row == 2)
    }

    @Test("mouseMoved deduplicates same cell position")
    @MainActor func mouseMoveDedup() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        // Two moves to the same cell: only first should send
        let pos = NSPoint(x: cw * 5 + 2, y: ch * 2 + 1)
        guard let e1 = mouseEvent(type: .mouseMoved, location: pos),
              let e2 = mouseEvent(type: .mouseMoved, location: pos) else { return }
        view.mouseMoved(with: e1)
        view.mouseMoved(with: e2)

        #expect(spy.mouseEventCalls.count == 1) // deduplicated
    }

    @Test("mouseMoved sends when cell position changes")
    @MainActor func mouseMoveDifferentCell() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }
        let cw = view.cellWidth
        let ch = view.cellHeight

        guard let e1 = mouseEvent(type: .mouseMoved, location: NSPoint(x: cw * 5, y: ch * 2)),
              let e2 = mouseEvent(type: .mouseMoved, location: NSPoint(x: cw * 6, y: ch * 2)) else { return }
        view.mouseMoved(with: e1)
        view.mouseMoved(with: e2)

        #expect(spy.mouseEventCalls.count == 2) // different cells
    }

    // MARK: - Modifier forwarding

    @Test("shift modifier is forwarded in mouse events")
    @MainActor func shiftModifier() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: 0, y: 0),
                                     modifiers: .shift) else { return }
        view.mouseDown(with: event)

        #expect(spy.mouseEventCalls[0].modifiers & 0x01 != 0) // shift bit
    }

    @Test("command modifier is forwarded in mouse events")
    @MainActor func commandModifier() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: 0, y: 0),
                                     modifiers: .command) else { return }
        view.mouseDown(with: event)

        #expect(spy.mouseEventCalls[0].modifiers & 0x08 != 0) // command bit
    }

    @Test("multiple modifiers are combined correctly")
    @MainActor func combinedModifiers() throws {
        let spy = SpyEncoder()
        guard let view = makeView(spy: spy) else { return }

        guard let event = mouseEvent(type: .leftMouseDown,
                                     location: NSPoint(x: 0, y: 0),
                                     modifiers: [.shift, .control, .option]) else { return }
        view.mouseDown(with: event)

        let mods = spy.mouseEventCalls[0].modifiers
        #expect(mods & 0x01 != 0) // shift
        #expect(mods & 0x02 != 0) // control
        #expect(mods & 0x04 != 0) // option
        #expect(mods & 0x08 == 0) // no command
    }
}
