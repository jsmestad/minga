import AppKit
import Foundation
import MingaProtocol
@testable import MingaUI
import Testing

/// A trackpad sample delivered to a mounted editor view.
private final class StoryboardScrollEvent: NSEvent {
    private let mountedLocation: NSPoint
    private let mountedDeltaY: CGFloat
    private let mountedPhase: NSEvent.Phase

    init(locationInWindow: NSPoint, deltaY: CGFloat, phase: NSEvent.Phase) {
        mountedLocation = locationInWindow
        mountedDeltaY = deltaY
        mountedPhase = phase
        super.init()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var type: NSEvent.EventType { .scrollWheel }
    override var locationInWindow: NSPoint { mountedLocation }
    override var windowNumber: Int { 0 }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
    override var scrollingDeltaX: CGFloat { 0 }
    override var scrollingDeltaY: CGFloat { mountedDeltaY }
    override var hasPreciseScrollingDeltas: Bool { true }
    override var phase: NSEvent.Phase { mountedPhase }
    override var momentumPhase: NSEvent.Phase { [] }
}

/// Scrolling the storyboard's realistic file on macOS (test/fixtures/storyboard/project).
///
/// The BEAM commits the scroll position; the editor view moves a local presentation offset for a trackpad gesture,
/// reports whole lines as `scrollBatch` intents, and keeps its view when the BEAM's echo of those lines arrives.
/// `test/storyboard/scroll_test.exs` checks the BEAM half of the same contracts, and
/// `go/tui/internal/ui/storyboard_scroll_test.go` the TUI's.
@Suite("Storyboard scrolling on the realistic file", .serialized)
@MainActor
struct StoryboardScrollTests {
    /// The editor window the storyboard renders: 35 rows, the start file open with line 264 at the top.
    private static let rows: UInt16 = 35
    private static let cols: UInt16 = 100
    private static let startTop: UInt32 = 264

    private static let lines: [String] = {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("test/fixtures/storyboard/project/lib/ledger/search/project_search.ex")
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.components(separatedBy: "\n")
    }()

    /// The BEAM's last scroll top for the file: like Neovim, Zed and VS Code, the last line of text may scroll up to the
    /// top row. The file ends with a newline, and the empty line after it is not a line of text (#4687).
    private static var beamBottom: UInt32 { UInt32(lines.count - 2) }

    private func makeEditor(dispatcher: CommandDispatcher, gui: GUIState, encoder: OutboundActionEncoding) throws -> EditorNSView {
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        let renderer = try #require(CoreTextMetalRenderer(factories: factories))
        renderer.setupRenderers(fontManager: fontManager)
        let view = EditorNSView(
            encoder: encoder,
            dispatcher: dispatcher,
            coreTextRenderer: renderer,
            fontManager: fontManager,
            reduceMotionEnabled: false
        )
        view.editorInput = gui.editorInput
        view.frame = NSRect(x: 0, y: 0, width: view.cellWidth * CGFloat(Self.cols), height: view.cellHeight * CGFloat(Self.rows))
        return view
    }

    /// The resident store for the file, one row per line, with the viewport the BEAM committed.
    private func content(anchorTop: UInt32, scrollSeq: UInt32, fullRefresh: Bool = true) throws -> GUIWindowContent {
        let rows = Self.lines.enumerated().map { index, text in
            GUIVisualRow(
                kind: .normal, rowId: UInt64(index + 1), bufLine: UInt32(index),
                contentHash: UInt32(index + 1), text: text, spans: []
            )
        }
        let pane = GUICellRect(row: 0, col: 0, width: Self.cols, height: Self.rows)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: pane, contentRect: pane, textRect: pane,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: Self.rows), clipRect: pane,
            viewport: GUIViewportSummary(
                top: anchorTop, left: 0, rows: Self.rows, cols: Self.cols,
                totalLines: UInt32(Self.lines.count), visualRowOffset: 0, totalVisualRows: UInt32(Self.lines.count)
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
            hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: anchorTop, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: anchorTop, visibleEndLine: anchorTop + UInt32(Self.rows) - 1,
            overscanStartLine: 0, overscanEndLine: UInt32(Self.lines.count),
            contentEpoch: 1, layoutGeneration: 1, scrollSeq: scrollSeq,
            canPanHorizontally: false, horizontalPanAck: 0, horizontalPanLimit: 0
        )
        return try GUIWindowContent(
            windowId: 1, fullRefresh: fullRefresh, contentEpoch: 1, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0, rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: geometry, scrollPresentation: scroll
        )
    }

    /// Commits the BEAM's frame for the window: the full store, or only the committed viewport.
    private func commit(_ dispatcher: CommandDispatcher, frame: UInt32, anchorTop: UInt32, scrollSeq: UInt32) throws -> CommittedEditorSnapshot {
        dispatcher.dispatch(.beginFrame(frameSeq: frame, baseFrameSeq: frame - 1, generation: 1))
        if frame == 1 {
            dispatcher.dispatch(.guiTheme(slots: CommandDispatcher.requiredThemeSlots.map { ($0, $0, $0, $0) }))
            dispatcher.dispatch(.guiWindowContent(data: try content(anchorTop: anchorTop, scrollSeq: scrollSeq)))
        } else {
            let echoed = try content(anchorTop: anchorTop, scrollSeq: scrollSeq, fullRefresh: false)
            dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
                windowId: 1, contentEpoch: 1, cursorVisible: true,
                cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
                baseRowCount: UInt32(Self.lines.count), resultRowCount: UInt32(Self.lines.count), rowSplices: [],
                selection: nil, searchMatches: [], diagnosticUnderlines: [],
                documentHighlights: [], lineAnnotations: [],
                paneGeometry: echoed.paneGeometry, cursorline: nil,
                scrollPresentation: echoed.scrollPresentation
            )))
        }
        dispatcher.dispatch(.commitFrame(frameSeq: frame, seq: 0))
        return try #require(dispatcher.committedEditorSnapshot)
    }

    /// Moves a trackpad gesture of `lines` lines over the editor, downward for positive lines.
    private func scroll(_ editor: EditorNSView, lines: Int) {
        let point = editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight * 6), to: nil)
        editor.scrollWheel(with: StoryboardScrollEvent(locationInWindow: point, deltaY: 0, phase: .began))
        for _ in 0..<abs(lines) {
            let step = lines > 0 ? -editor.cellHeight : editor.cellHeight
            editor.scrollWheel(with: StoryboardScrollEvent(locationInWindow: point, deltaY: step, phase: .changed))
        }
        editor.scrollWheel(with: StoryboardScrollEvent(locationInWindow: point, deltaY: 0, phase: .ended))
    }

    /// Draws `snapshot` as the visible frame and returns the line the editor shows on its top row: the committed
    /// anchor plus the local offset the draw applied.
    private func presentedTop(_ editor: EditorNSView, _ dispatcher: CommandDispatcher, snapshot: CommittedEditorSnapshot) -> Double {
        dispatcher.promoteVisibleEditorPresentation(snapshot: snapshot, localTransform: nil)
        editor.draw(editor.bounds)
        let anchor = Double(snapshot.content(for: 1)?.scrollPresentation?.anchorTop ?? 0)
        return anchor + Double(editor.interactionSnapshot.scrollOffset.y / editor.cellHeight)
    }

    private func scrolledLines(_ spy: SpyEncoder) -> Int {
        spy.actions.reduce(0) { total, action in
            guard case .scrollBatch(_, let deltaLines, _) = action else { return total }
            return total + Int(deltaLines)
        }
    }

    private func setUp() throws -> (CommandDispatcher, EditorNSView, SpyEncoder, CommittedEditorSnapshot) {
        let gui = GUIState()
        var resetHandler: ((UInt16) -> Void)?
        let dispatcher = CommandDispatcher(
            cols: Self.cols, rows: Self.rows, guiState: gui,
            applicationEffectSink: { effect in
                guard case .scrollPresentationReset(let windowID) = effect else { return }
                resetHandler?(windowID)
            }
        )
        let spy = SpyEncoder()
        let editor = try makeEditor(dispatcher: dispatcher, gui: gui, encoder: spy)
        resetHandler = { [weak editor] windowID in editor?.resetScrollPresentation(windowId: windowID) }
        let initial = try commit(dispatcher, frame: 1, anchorTop: Self.startTop, scrollSeq: 5)
        dispatcher.promoteVisibleEditorPresentation(snapshot: initial, localTransform: nil)
        editor.draw(editor.bounds)
        return (dispatcher, editor, spy, initial)
    }

    @Test("the fixture is the storyboard's 408-line start file")
    func fixtureIsTheStartFile() {
        #expect(Self.lines.count == 408)
    }

    @Test("a trackpad scroll reports its lines and keeps its view through the BEAM's echo")
    func scrollSurvivesTheEcho() throws {
        let (dispatcher, editor, spy, initial) = try setUp()
        scroll(editor, lines: 10)
        #expect(scrolledLines(spy) == 10)
        let shown = presentedTop(editor, dispatcher, snapshot: initial)
        #expect(abs(shown - Double(Self.startTop + 10)) < 0.01)

        // The BEAM commits the reported lines with the same scroll sequence: an echo, not a jump.
        let echoed = try commit(dispatcher, frame: 2, anchorTop: Self.startTop + 10, scrollSeq: 5)
        #expect(abs(presentedTop(editor, dispatcher, snapshot: echoed) - shown) < 0.01)
    }

    @Test("a trackpad scroll to the end stops where the BEAM stops, so the echo does not move the view")
    func scrollStopsAtTheBeamBottom() throws {
        let (dispatcher, editor, spy, initial) = try setUp()
        scroll(editor, lines: 300)
        let shown = presentedTop(editor, dispatcher, snapshot: initial)
        #expect(shown <= Double(Self.beamBottom) + 0.01, "the editor shows line \(shown) at the top, past the BEAM's bottom window at line \(Self.beamBottom)")

        let reported = Self.startTop + UInt32(max(scrolledLines(spy), 0))
        let echoed = try commit(dispatcher, frame: 2, anchorTop: min(reported, Self.beamBottom), scrollSeq: 5)
        let after = presentedTop(editor, dispatcher, snapshot: echoed)
        #expect(abs(after - shown) < 0.01, "the editor reported \(scrolledLines(spy)) lines; the BEAM's echo at line \(Self.beamBottom) moved the view from line \(shown) to \(after)")
    }
}
