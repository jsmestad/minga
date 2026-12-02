import AppKit
import Foundation
import MingaProtocol
@testable import MingaUI
import SwiftUI
import Testing
import ViewInspector

private final class MountedPreciseScrollEvent: NSEvent {
    var preciseDeltas = true
    private let mountedLocation: NSPoint
    private let mountedWindowNumber: Int
    private let mountedDeltaX: CGFloat
    private let mountedDeltaY: CGFloat
    private let mountedPhase: NSEvent.Phase
    private let mountedMomentumPhase: NSEvent.Phase

    init(
        locationInWindow: NSPoint,
        windowNumber: Int,
        deltaX: CGFloat = 0,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase = []
    ) {
        mountedLocation = locationInWindow
        mountedWindowNumber = windowNumber
        mountedDeltaX = deltaX
        mountedDeltaY = deltaY
        mountedPhase = phase
        mountedMomentumPhase = momentumPhase
        super.init()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var type: NSEvent.EventType { .scrollWheel }
    override var locationInWindow: NSPoint { mountedLocation }
    override var windowNumber: Int { mountedWindowNumber }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
    override var scrollingDeltaX: CGFloat { mountedDeltaX }
    override var scrollingDeltaY: CGFloat { mountedDeltaY }
    override var hasPreciseScrollingDeltas: Bool { preciseDeltas }
    override var phase: NSEvent.Phase { mountedPhase }
    override var momentumPhase: NSEvent.Phase { mountedMomentumPhase }
}

@MainActor
private final class MountedEditorRecorder {
    weak var view: MountedEditorNSView?

    private let updates: AsyncStream<Void>
    private let updateContinuation: AsyncStream<Void>.Continuation

    init() {
        let updateStream = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        updates = updateStream.stream
        updateContinuation = updateStream.continuation
    }

    func record(_ view: MountedEditorNSView) {
        self.view = view
        updateContinuation.yield()
    }

    func waitForPublishedValue(_ value: String) async {
        if view?.publishedValue == value {
            return
        }

        for await _ in updates where view?.publishedValue == value {
            return
        }
    }
}

@MainActor
private final class MountedEditorNSView: NSView {
    var publishedValue = ""
    var swiftUILocalState = UUID()
    var editorLocalState = ""

    override var acceptsFirstResponder: Bool { true }
}

private struct MountedEditorRepresentable: NSViewRepresentable {
    let publishedValue: String
    let swiftUILocalState: UUID
    let recorder: MountedEditorRecorder

    func makeNSView(context: Context) -> MountedEditorNSView {
        let view = MountedEditorNSView(frame: .zero)
        view.publishedValue = publishedValue
        view.swiftUILocalState = swiftUILocalState
        recorder.record(view)
        return view
    }

    func updateNSView(_ nsView: MountedEditorNSView, context: Context) {
        nsView.publishedValue = publishedValue
        nsView.swiftUILocalState = swiftUILocalState
        recorder.record(nsView)
    }
}

private struct MountedEditorSurface: View {
    let publishedValue: String
    let recorder: MountedEditorRecorder
    @State private var localState = UUID()

    var body: some View {
        MountedEditorRepresentable(
            publishedValue: publishedValue,
            swiftUILocalState: localState,
            recorder: recorder
        )
    }
}

@MainActor
private final class ControlledPresentationWindow: NSWindow {
    var controlledOcclusionState: NSWindow.OcclusionState = .visible
    override var occlusionState: NSWindow.OcclusionState { controlledOcclusionState }
    override var isVisible: Bool { true }
}

@MainActor
private final class NativeCompletionQueue {
    typealias Completion = @MainActor @Sendable (Bool, Int) -> Void

    private(set) var completions: [Completion] = []
    private(set) var presentationCount = 0

    func append(_ completion: @escaping Completion) {
        completions.append(completion)
    }

    func complete(_ index: Int) {
        completions[index](true, Int(MTLCommandBufferStatus.completed.rawValue))
    }

    func fail(_ index: Int) {
        completions[index](false, Int(MTLCommandBufferStatus.error.rawValue))
    }

    func present(_ drawable: CAMetalDrawable) {
        presentationCount += 1
        drawable.present()
    }
}

@MainActor
private struct NativeSaturationFixture {
    let dispatcher: CommandDispatcher
    let view: EditorNSView
    let window: ControlledPresentationWindow
    let completions: NativeCompletionQueue
}

private enum ContentViewInjectedFailure: Error {
    case submission
}

enum NativeSurfaceCancellation: CaseIterable {
    case hidden
    case teardown
}

@Suite("Content view", .serialized)
@MainActor
struct ContentViewTests {
    private func makeEditorNSView(
        gui: GUIState,
        dispatcher: CommandDispatcher,
        encoder: OutboundActionEncoding,
        reduceMotionEnabled: Bool = false,
        factories overrideFactories: NativeRenderFactories? = nil
    ) throws -> EditorNSView {
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        var factories = overrideFactories ?? NativeRenderFactories.production
        if overrideFactories == nil {
            factories.makeLibrary = { device in
                Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
            }
        }
        let renderer = try #require(CoreTextMetalRenderer(factories: factories))
        renderer.setupRenderers(fontManager: fontManager)
        let view = EditorNSView(
            encoder: encoder,
            dispatcher: dispatcher,
            coreTextRenderer: renderer,
            fontManager: fontManager,
            reduceMotionEnabled: reduceMotionEnabled
        )
        view.editorInput = gui.editorInput
        return view
    }

    private func nativeInteractionContent(
        anchorTop: UInt32 = 10, contentEpoch: UInt32 = 1, fullRefresh: Bool = true,
        scrollSeq: UInt32 = 0, resident: Bool = true, extraRows: Int = 0,
        windowID: UInt16 = 1, paneCol: UInt16 = 0, paneCols: UInt16 = 80, anchorLeft: UInt16 = 0,
        layoutGeneration: UInt32 = 1, canPanHorizontally: Bool = true, horizontalPanAck: UInt32 = 0,
        horizontalPanLimit: UInt16 = 24, cursorCol: UInt16 = 0
    ) throws -> GUIWindowContent {
        var rows: [GUIVisualRow] = []
        rows.reserveCapacity(100)
        let range = resident ? 0..<100 : Int(anchorTop)..<(Int(anchorTop) + 24 + extraRows)
        for index in range {
            let rowID = UInt64(index + 1)
            let bufferLine = UInt32(index)
            let contentHash = UInt32(index + 1)
            let text = "line \(index)"
            rows.append(GUIVisualRow(
                kind: .normal,
                rowId: rowID,
                bufLine: bufferLine,
                contentHash: contentHash,
                text: text,
                spans: []
            ))
        }
        let pane = GUICellRect(row: 0, col: paneCol, width: paneCols, height: 24)
        let geometry = GUIPaneGeometry(
            windowId: windowID,
            totalRect: pane,
            contentRect: pane,
            textRect: pane,
            gutterRect: GUICellRect(row: 0, col: paneCol, width: 0, height: 24),
            clipRect: pane,
            viewport: GUIViewportSummary(
                top: anchorTop,
                left: anchorLeft,
                rows: 24,
                cols: paneCols,
                totalLines: 100,
                visualRowOffset: 0,
                totalVisualRows: 100
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
            hitRegions: []
        )
        let scroll = GUIScrollPresentation(
            windowId: windowID,
            resetRequired: false,
            anchorTop: anchorTop,
            anchorLeft: anchorLeft,
            anchorVisualRowOffset: 0,
            visibleStartLine: anchorTop,
            visibleEndLine: anchorTop + 23,
            overscanStartLine: UInt32(range.lowerBound),
            overscanEndLine: UInt32(range.upperBound),
            contentEpoch: contentEpoch,
            layoutGeneration: layoutGeneration,
            scrollSeq: scrollSeq,
            canPanHorizontally: canPanHorizontally,
            horizontalPanAck: horizontalPanAck,
            horizontalPanLimit: horizontalPanLimit
        )
        return try GUIWindowContent(
            windowId: windowID,
            fullRefresh: fullRefresh,
            contentEpoch: contentEpoch,
            cursorRow: 0,
            cursorCol: cursorCol,
            cursorShape: .block,
            scrollLeft: anchorLeft,
            rows: rows,
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: [],
            paneGeometry: geometry,
            scrollPresentation: scroll
        )
    }

    @Test("precise horizontal samples conserve signed motion and retain the original split through momentum")
    func horizontalMomentumKeepsPaneAndAxis() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy, reduceMotionEnabled: true)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(paneCols: 40, anchorLeft: 5)))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(windowID: 2, paneCol: 40, paneCols: 40)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(snapshot)
        let width = editor.cellWidth
        let leftPoint = editor.convert(NSPoint(x: width * 8, y: editor.cellHeight * 6), to: nil)
        let rightPoint = editor.convert(NSPoint(x: width * 48, y: editor.cellHeight * 6), to: nil)
        func wheel(_ x: CGFloat, _ point: NSPoint, phase: NSEvent.Phase = [], momentum: NSEvent.Phase = [], y: CGFloat = 0) {
            editor.scrollWheel(with: MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaX: x, deltaY: y, phase: phase, momentumPhase: momentum
            ))
        }
        func batches() -> [OutboundAction] {
            spy.actions.filter { action in
                switch action {
                case .scrollBatch, .horizontalPan: true
                default: false
                }
            }
        }

        wheel(2, leftPoint, phase: .began)
        #expect(editor.interactionSnapshot.scrollOffset.x == 0)
        wheel(-3, leftPoint, phase: .changed)
        #expect(editor.interactionSnapshot.scrollOffset.x == 1)
        #expect(batches().isEmpty)
        wheel(-(2 * width + 1), rightPoint, phase: .changed)
        #expect(batches() == [.horizontalPan(windowID: 1, deltaColumns: 2, inputSeq: 1)])
        #expect(abs(editor.interactionSnapshot.scrollOffset.x - (2 * width + 2)) < 0.001)

        editor.mouseMoved(with: try #require(mouseEvent(type: .mouseMoved, locationInWindow: rightPoint, windowNumber: 0)))
        #expect(abs(editor.interactionSnapshot.scrollOffset.x - (2 * width + 2)) < 0.001)
        wheel(0, rightPoint, phase: .ended)
        wheel(2.25 * width + 2, rightPoint, momentum: .began, y: -4 * editor.cellHeight)
        #expect(batches() == [
            .horizontalPan(windowID: 1, deltaColumns: 2, inputSeq: 1),
            .horizontalPan(windowID: 1, deltaColumns: -2, inputSeq: 2)
        ])
        #expect(editor.interactionSnapshot.scrollWindowId == 1)
        #expect(abs(editor.interactionSnapshot.scrollOffset.x + width / 4) < 0.001)
        #expect(editor.interactionSnapshot.scrollOffset.y == 0)
        wheel(0, rightPoint, momentum: .ended)
        wheel(-1.25 * width, rightPoint, phase: .began)
        #expect(batches().last == .horizontalPan(windowID: 2, deltaColumns: 1, inputSeq: 3))

        // Even if the axis hasn't locked at finger lift, the winning axis receives the first sample.
        wheel(0, rightPoint, phase: .began, y: -2)
        wheel(0, leftPoint, phase: .ended)
        wheel(0, leftPoint, momentum: .began, y: -(1.125 * editor.cellHeight - 2))
        #expect(batches().last == .scrollBatch(windowID: 2, deltaLines: 1, direction: 0))
    }

    @Test("returning to another split still clamps against its unacknowledged horizontal endpoint")
    func horizontalPanSurvivesSplitSwitch() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy, reduceMotionEnabled: true)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        func commit(_ frame: UInt32, leftA: UInt16, ackA: UInt32, leftB: UInt16, ackB: UInt32) throws -> CommittedEditorSnapshot {
            dispatcher.dispatch(.beginFrame(frameSeq: frame, baseFrameSeq: frame - 1, generation: 1))
            if frame == 1 { dispatcher.dispatch(.guiTheme(slots: completeThemeSlots())) }
            dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(
                paneCols: 40, anchorLeft: leftA, horizontalPanAck: ackA
            )))
            dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(
                windowID: 2, paneCol: 40, paneCols: 40, anchorLeft: leftB, horizontalPanAck: ackB
            )))
            dispatcher.dispatch(.commitFrame(frameSeq: frame, seq: 0))
            let snapshot = try #require(dispatcher.committedEditorSnapshot)
            #expect(snapshot.frameSeq == frame)
            return snapshot
        }
        let initial = try commit(1, leftA: 0, ackA: 0, leftB: 0, ackB: 0)
        dispatcher.promoteVisibleEditorSnapshot(initial)
        let width = editor.cellWidth
        func pan(_ columns: CGFloat, at column: CGFloat) {
            let point = editor.convert(NSPoint(x: width * column, y: editor.cellHeight * 6), to: nil)
            editor.scrollWheel(with: MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaX: -columns * width, deltaY: 0, phase: .began
            ))
            editor.scrollWheel(with: MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaX: 0, deltaY: 0, phase: .ended
            ))
        }
        let startupActions = spy.actions.count
        pan(1, at: 8)
        pan(1, at: 48)
        let secondPane = try #require(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: initial).presentation)
        #expect(secondPane.windowId == 2)
        #expect(abs(secondPane.offset.x - width) < 0.001)
        pan(-1, at: 8)
        #expect(Array(spy.actions.dropFirst(startupActions)) == [
            .horizontalPan(windowID: 1, deltaColumns: 1, inputSeq: 1),
            .horizontalPan(windowID: 2, deltaColumns: 1, inputSeq: 2),
            .horizontalPan(windowID: 1, deltaColumns: -1, inputSeq: 3),
        ])

        let partial = try commit(2, leftA: 1, ackA: 1, leftB: 1, ackB: 2)
        let reconciled = try #require(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: partial).presentation)
        #expect(reconciled.windowId == 1)
        #expect(abs(reconciled.offset.x + width) < 0.001)
        let final = try commit(3, leftA: 0, ackA: 3, leftB: 1, ackB: 2)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: final).presentation == nil)
    }

    @Test("an intermediate horizontal echo that matches the endpoint cannot retire prediction", arguments: [true, false])
    func horizontalCommitReconciliation(coalesced: Bool) throws {
        let gui = GUIState()
        var resetHandler: ((UInt16) -> Void)?
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            applicationEffectSink: { effect in
                if case .scrollPresentationReset(let windowID) = effect { resetHandler?(windowID) }
            }
        )
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy, reduceMotionEnabled: true)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        resetHandler = { [weak editor] in editor?.resetScrollPresentation(windowId: $0) }
        func commit(_ seq: UInt32, left: UInt16, ack: UInt32, scrollSeq: UInt32 = 0, layoutGeneration: UInt32 = 1) throws -> CommittedEditorSnapshot {
            dispatcher.dispatch(.beginFrame(frameSeq: seq, baseFrameSeq: seq - 1, generation: 1))
            if seq == 1 { dispatcher.dispatch(.guiTheme(slots: completeThemeSlots())) }
            dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(
                anchorTop: seq == 1 ? 10 : 11, scrollSeq: scrollSeq, anchorLeft: left,
                layoutGeneration: layoutGeneration, horizontalPanAck: ack
            )))
            dispatcher.dispatch(.commitFrame(frameSeq: seq, seq: 0))
            let snapshot = try #require(dispatcher.committedEditorSnapshot)
            #expect(snapshot.frameSeq == seq)
            #expect(snapshot.content(for: 1)?.scrollLeft == left)
            return snapshot
        }
        let initial = try commit(1, left: 0, ack: 40)
        dispatcher.promoteVisibleEditorSnapshot(initial)
        let width = editor.cellWidth
        let point = editor.convert(NSPoint(x: width * 8, y: editor.cellHeight * 6), to: nil)
        func wheel(_ x: CGFloat, phase: NSEvent.Phase = [], momentum: NSEvent.Phase = []) {
            editor.scrollWheel(with: MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaX: x, deltaY: 0, phase: phase, momentumPhase: momentum
            ))
        }
        func assertOffset(_ columns: CGFloat, snapshot: CommittedEditorSnapshot) throws {
            let presentation = try #require(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: snapshot).presentation)
            #expect(abs(presentation.offset.x - columns * width) < 0.001)
            #expect(presentation.offset.y == 0)
        }

        wheel(-width, phase: .began)
        #expect(spy.actions.last == .horizontalPan(windowID: 1, deltaColumns: 1, inputSeq: 41))
        wheel(-width, phase: .changed)
        #expect(spy.actions.last == .horizontalPan(windowID: 1, deltaColumns: 1, inputSeq: 42))
        wheel(width, phase: .changed)
        #expect(spy.actions.last == .horizontalPan(windowID: 1, deltaColumns: -1, inputSeq: 43))
        wheel(0, phase: .ended)
        try assertOffset(1, snapshot: initial)

        var frame: UInt32 = 2
        if !coalesced {
            try assertOffset(0, snapshot: commit(frame, left: 1, ack: 41))
            frame += 1
            try assertOffset(-1, snapshot: commit(frame, left: 2, ack: 42))
            frame += 1
        }
        let echo = try commit(frame, left: 1, ack: 43)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: echo).presentation == nil)

        wheel(-1.5 * width, phase: .began)
        #expect(spy.actions.last == .horizontalPan(windowID: 1, deltaColumns: 1, inputSeq: 44))
        wheel(0, phase: .ended)
        let actions = spy.actions
        let reset = try commit(frame + 1, left: 7, ack: 43, scrollSeq: coalesced ? 1 : 0, layoutGeneration: coalesced ? 1 : 2)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: reset).presentation == nil)
        wheel(-2 * width, momentum: .began)
        #expect(spy.actions == actions)
    }

    @Test("precise horizontal clamp drops outward motion before an immediate reversal in a paged pane", arguments: [false, true])
    func horizontalEdgeDoesNotLeaveClampDebt(alreadyBeyondLimit: Bool) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        let limit: UInt16 = 12
        let left = alreadyBeyondLimit ? limit + 4 : limit - 1
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(
            resident: false, anchorLeft: left, horizontalPanLimit: limit
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.content(for: 1)?.rowStore.mode.isResident == false)
        dispatcher.promoteVisibleEditorSnapshot(snapshot)
        let width = editor.cellWidth
        let point = editor.convert(NSPoint(x: width * 8, y: editor.cellHeight * 6), to: nil)
        func wheel(_ columns: CGFloat, phase: NSEvent.Phase = .changed) {
            editor.scrollWheel(with: MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaX: -columns * width, deltaY: 0, phase: phase
            ))
        }
        let startupActions = spy.actions.count
        wheel(15.5, phase: .began)
        wheel(0.75)
        wheel(20)
        let outward: [OutboundAction] = alreadyBeyondLimit ? [] : [.horizontalPan(windowID: 1, deltaColumns: 1, inputSeq: 1)]
        let outwardOffset = alreadyBeyondLimit ? 0 : width
        #expect(Array(spy.actions.dropFirst(startupActions)) == outward)
        #expect(editor.interactionSnapshot.scrollOffset.x == outwardOffset)
        wheel(-1.25)
        let reverse = OutboundAction.horizontalPan(windowID: 1, deltaColumns: -1, inputSeq: UInt32(outward.count + 1))
        #expect(Array(spy.actions.dropFirst(startupActions)) == outward + [reverse])
        #expect(abs(editor.interactionSnapshot.scrollOffset.x - (outwardOffset - 1.25 * width)) < 0.001)
    }

    @Test("rightward wheel input sends and predicts nothing when the pane's text fits", arguments: [true, false])
    func horizontalRightWhenTextFits(precise: Bool) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(horizontalPanLimit: 0)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(snapshot)
        #expect(snapshot.content(for: 1)?.scrollPresentation?.canPanHorizontally == true)

        let point = editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight * 6), to: nil)
        let event = MountedPreciseScrollEvent(
            locationInWindow: point, windowNumber: 0, deltaX: -1.25 * editor.cellWidth,
            deltaY: 0, phase: precise ? .began : []
        )
        event.preciseDeltas = precise
        let startupActions = spy.actions
        editor.scrollWheel(with: event)
        #expect(spy.actions == startupActions)
        #expect(editor.interactionSnapshot.scrollOffset == .zero)
    }

    @Test("wrapped panes ignore horizontal wheel motion while untargeted chrome retains mouse routing", arguments: [true, false])
    func wrappedAndUntargetedHorizontalRouting(precise: Bool) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 3, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        let fixture = WrappedScrollFixture()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 1, continuation: 0)))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        func wheel(row: CGFloat) {
            let point = editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight * row), to: nil)
            let event = MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaX: -1.25 * editor.cellWidth, deltaY: 0, phase: precise ? .began : []
            )
            event.preciseDeltas = precise
            editor.scrollWheel(with: event)
        }
        let startupActions = spy.actions
        wheel(row: 1)
        #expect(spy.actions == startupActions)
        #expect(editor.interactionSnapshot.scrollWindowId == nil)
        wheel(row: 6)
        #expect(spy.mouseEventCalls.count == 1)
        #expect(spy.mouseEventCalls.first?.row == 6)
        #expect(spy.mouseEventCalls.first?.button == MOUSE_SCROLL_RIGHT)
        #expect(editor.interactionSnapshot.scrollOffset == .zero)
    }

    @Test("Review's unwrapped viewport does not opt in to horizontal wheel input", arguments: [true, false])
    func reviewHorizontalRouting(precise: Bool) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(canPanHorizontally: false)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(snapshot)
        #expect(snapshot.content(for: 1)?.scrollPresentation?.isWrapped == false)
        #expect(snapshot.content(for: 1)?.scrollPresentation?.canPanHorizontally == false)

        let point = editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight * 6), to: nil)
        let event = MountedPreciseScrollEvent(locationInWindow: point, windowNumber: 0,
            deltaX: -editor.cellWidth, deltaY: 0, phase: precise ? .began : [])
        event.preciseDeltas = precise
        let startupActions = spy.actions
        editor.scrollWheel(with: event)
        #expect(spy.actions == startupActions)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: snapshot).presentation == nil)
    }

    @Test("a selection drag sends and retains horizontal wheel intent without painting the prediction", arguments: [true, false])
    func horizontalWheelDuringSelectionDrag(precise: Bool) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy, reduceMotionEnabled: true)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        func commit(_ frame: UInt32, left: UInt16, ack: UInt32) throws -> CommittedEditorSnapshot {
            dispatcher.dispatch(.beginFrame(frameSeq: frame, baseFrameSeq: frame - 1, generation: 1))
            if frame == 1 { dispatcher.dispatch(.guiTheme(slots: completeThemeSlots())) }
            dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(anchorLeft: left, horizontalPanAck: ack)))
            dispatcher.dispatch(.commitFrame(frameSeq: frame, seq: 0))
            let snapshot = try #require(dispatcher.committedEditorSnapshot)
            #expect(snapshot.frameSeq == frame)
            return snapshot
        }
        let initial = try commit(1, left: 0, ack: 0)
        dispatcher.promoteVisibleEditorSnapshot(initial)
        let width = editor.cellWidth
        let point = editor.convert(NSPoint(x: width * 8, y: editor.cellHeight * 6), to: nil)
        editor.mouseDown(with: try #require(mouseEvent(type: .leftMouseDown, locationInWindow: point, windowNumber: 0)))
        #expect(editor.interactionSnapshot.selectionDragActive)
        for (index, phase) in [NSEvent.Phase.began, .changed].enumerated() {
            let event = MountedPreciseScrollEvent(locationInWindow: point, windowNumber: 0,
                deltaX: -width, deltaY: 0, phase: precise ? phase : [])
            event.preciseDeltas = precise
            editor.scrollWheel(with: event)
            #expect(spy.actions.last == .horizontalPan(windowID: 1, deltaColumns: 1, inputSeq: UInt32(index + 1)))
            #expect(editor.interactionSnapshot.scrollOffset == .zero)
        }
        if precise {
            editor.scrollWheel(with: MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaX: 0, deltaY: 0, phase: .ended
            ))
        }
        let firstEcho = try commit(2, left: 1, ack: 1)
        let duringDrag = try #require(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: firstEcho).presentation)
        #expect(duringDrag.offset == .zero)
        dispatcher.promoteVisibleEditorPresentation(snapshot: firstEcho, localTransform: duringDrag)
        let dragPoint = editor.convert(NSPoint(x: width * 10.5, y: editor.cellHeight * 6), to: nil)
        editor.mouseDragged(with: try #require(mouseEvent(type: .leftMouseDragged, locationInWindow: dragPoint, windowNumber: 0)))
        #expect(spy.mouseEventCalls.last?.eventType == MOUSE_DRAG)
        #expect(spy.mouseEventCalls.last?.col == 10)
        editor.mouseUp(with: try #require(mouseEvent(type: .leftMouseUp, locationInWindow: point, windowNumber: 0)))
        #expect(!editor.interactionSnapshot.selectionDragActive)
        let resumed = try #require(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: firstEcho).presentation)
        #expect(abs(resumed.offset.x - width) < 0.001)
        let finalEcho = try commit(3, left: 2, ack: 2)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: finalEcho).presentation == nil)
    }

    @Test("ordinary scroll echoes preserve wheel easing and trackpad presentation", arguments: [false, true])
    func scrollEchoPreservesPresentation(precise: Bool) throws {
        let gui = GUIState()
        var resetHandler: ((UInt16) -> Void)?
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            applicationEffectSink: { effect in
                guard case .scrollPresentationReset(let windowID) = effect else { return }
                resetHandler?(windowID)
            }
        )
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let initial = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(snapshot: initial, localTransform: nil)

        var resetRequests = 0
        resetHandler = { [weak editor] windowId in
            resetRequests += 1
            guard let editor else { return }
            editor.resetScrollPresentation(windowId: windowId)
        }
        let event = MountedPreciseScrollEvent(
            locationInWindow: editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight * 6), to: nil),
            windowNumber: 0,
            deltaY: -editor.cellHeight,
            phase: precise ? .began : []
        )
        event.preciseDeltas = precise
        editor.scrollWheel(with: event)
        let before = editor.interactionSnapshot
        #expect(spy.mouseEventCalls.last?.row == 6 || precise)
        try #require(before.scrollWindowId == 1)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        let echoedContent = try nativeInteractionContent(anchorTop: 11, fullRefresh: false)
        dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 1, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 100, resultRowCount: 100, rowSplices: [],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [],
            paneGeometry: echoedContent.paneGeometry, cursorline: nil,
            scrollPresentation: echoedContent.scrollPresentation
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        let committed = try #require(dispatcher.committedEditorSnapshot)
        let previousScroll = try #require(initial.content(for: 1)?.scrollPresentation)
        let nextScroll = try #require(committed.content(for: 1)?.scrollPresentation)
        #expect(committed.frameSeq == 2)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(nextScroll.anchorTop == previousScroll.anchorTop + 1)
        #expect(nextScroll.scrollSeq == previousScroll.scrollSeq)
        #expect(nextScroll.resetRequired == false)
        #expect(nextScroll.contentEpoch == previousScroll.contentEpoch)
        #expect(nextScroll.layoutGeneration == previousScroll.layoutGeneration)
        #expect(resetRequests == 0)
        let after = editor.interactionSnapshot
        #expect(after.scrollWindowId == 1)
        if precise {
            editor.draw(editor.bounds)
            #expect(editor.interactionSnapshot.scrollOffset.y == 0)
        }

        editor.resetScrollPresentation(windowId: 2)
        #expect(editor.interactionSnapshot.scrollWindowId == 1)
        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(anchorTop: 40, scrollSeq: 1)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        #expect(resetRequests == 1)
        #expect(editor.interactionSnapshot.scrollWindowId == nil)
        #expect(editor.interactionSnapshot.scrollOffset == .zero)

        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        editor.scrollWheel(with: event)
        #expect(editor.interactionSnapshot.scrollWindowId == 1)
        dispatcher.dispatch(.beginFrame(frameSeq: 4, baseFrameSeq: 3, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(anchorTop: 30, scrollSeq: 0)))
        dispatcher.dispatch(.commitFrame(frameSeq: 4, seq: 0))
        #expect(resetRequests == 2)
        #expect(editor.interactionSnapshot.scrollWindowId == nil)
        #expect(editor.interactionSnapshot.scrollOffset == .zero)
    }

    @Test("wrapped resident wheel reverses before EOF echoes without accumulating clamp debt", arguments: [false, true], [false, true])
    func wrappedWheelReversesAtEOF(precise: Bool, returnsToCommittedRank: Bool) throws {
        let gui = GUIState()
        var resetHandler: ((UInt16) -> Void)?
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 3, guiState: gui,
            applicationEffectSink: { effect in
                if case .scrollPresentationReset(let windowId) = effect { resetHandler?(windowId) }
            }
        )
        let fixture = WrappedScrollFixture()
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        var resets = 0
        resetHandler = { [weak editor] windowId in
            resets += 1
            editor?.resetScrollPresentation(windowId: windowId)
        }
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        // Rank 7, line 2's last row, is the last top: the view may scroll past the end until it is the top row.
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 2, continuation: returnsToCommittedRank ? 2 : 1)))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let start = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(start)

        let point = editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight), to: nil)
        func wheel(_ rows: CGFloat, phase: NSEvent.Phase = []) {
            let event = MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaY: -rows * editor.cellHeight, phase: phase
            )
            event.preciseDeltas = precise
            editor.scrollWheel(with: event)
        }
        wheel(1, phase: precise ? .began : [])
        wheel(1, phase: precise ? .changed : [])
        wheel(1, phase: precise ? .changed : [])
        wheel(1, phase: precise ? .changed : [])
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: start).unconfirmedLines == (returnsToCommittedRank ? 1 : 2))
        wheel(-1, phase: precise ? .changed : [])
        let reversing = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: start)
        #expect(reversing.unconfirmedLines == (returnsToCommittedRank ? 0 : 1))
        if precise {
            #expect(reversing.presentation?.offset.y == (returnsToCommittedRank ? 0 : reversing.cellHeight))
            #expect(spy.actions.last == .scrollBatch(windowID: 1, deltaLines: -1, direction: 1))
            wheel(0, phase: .ended)
        } else {
            #expect(spy.mouseEventCalls.last?.button == MOUSE_SCROLL_UP)
        }

        func echo(_ frameSeq: UInt32, continuation: UInt16, scrollSeq: UInt32 = 0) throws -> CommittedEditorSnapshot {
            dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: frameSeq - 1, generation: 1))
            dispatcher.dispatch(.guiWindowRowsDelta(data: fixture.delta(
                top: 2, continuation: continuation, scrollSeq: scrollSeq
            )))
            dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))
            return try #require(dispatcher.committedEditorSnapshot)
        }
        // The first echo can reach the clamp before the reversal arrives. Keep
        // the display targeting rank 6 rather than jumping to rank 7 and back.
        let eof = try echo(2, continuation: 3)
        #expect(eof.content(for: 1)?.wrappedResidentAnchor == 7)
        let atEOF = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: eof)
        #expect(atEOF.unconfirmedLines == -1)
        #expect(atEOF.lastConfirmedAnchorTop == 7)
        if precise { #expect(atEOF.presentation?.offset.y == -atEOF.cellHeight) }

        let reversed = try echo(3, continuation: 2)
        #expect(reversed.content(for: 1)?.scrollPresentation?.anchorTop == 2)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: reversed).unconfirmedLines == 0)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: reversed).unconfirmedLines == 0)
        #expect(resets == 0)
        dispatcher.promoteVisibleEditorSnapshot(reversed)
        wheel(1, phase: precise ? .began : [])
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: reversed).unconfirmedLines == 1)
        let authoritative = try echo(4, continuation: 0, scrollSeq: 1)
        #expect(resets == 1)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: authoritative).presentation == nil)

        dispatcher.promoteVisibleEditorSnapshot(authoritative)
        wheel(1, phase: precise ? .began : [])
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: authoritative).unconfirmedLines == 1)
        let insert = GUIVisualRow(kind: .wrapContinuation, rowId: 20, bufLine: 0, contentHash: 20, text: "added", spans: [])
        let grown = WrappedScrollFixture(groups: [4, 1, 4])
        var rows = fixture.rows
        rows.insert(insert, at: 3)
        dispatcher.dispatch(.beginFrame(frameSeq: 5, baseFrameSeq: 4, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: grown.delta(
            top: 2, continuation: 0, scrollSeq: 1, baseRowCount: 8,
            rowSplices: [GUIWindowRowSplice(startIndex: 3, deleteCount: 0, insertEntries: [.full(insert)])]
        )))
        dispatcher.dispatch(.guiResidentSemantics(data: grown.semantics(
            rows: rows, splices: [GUIResidentRowSplice(start: 3, deleteCount: 0, insertCount: 1)]
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 5, seq: 0))
        let edited = try #require(dispatcher.committedEditorSnapshot)
        #expect(edited.content(for: 1)?.wrappedResidentAnchor == 5)
        #expect(resets == 2)
        #expect(editor.prepareLocalScrollPresentationForTesting(committedSnapshot: edited).presentation == nil)
    }

    @Test("a wrapped trackpad scroll goes past the end to the last row, and the BEAM's echo keeps the view")
    func wrappedTrackpadScrollsPastTheEnd() throws {
        let gui = GUIState()
        var resetHandler: ((UInt16) -> Void)?
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 3, guiState: gui,
            applicationEffectSink: { effect in
                if case .scrollPresentationReset(let windowId) = effect { resetHandler?(windowId) }
            }
        )
        let fixture = WrappedScrollFixture() // Eight visual rows in a three-row pane: rank 5 is the last full page.
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        var resets = 0
        resetHandler = { [weak editor] windowId in
            resets += 1
            editor?.resetScrollPresentation(windowId: windowId)
        }
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 0, continuation: 0)))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let start = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(start)
        #expect(start.content(for: 1)?.residentMaxTop == 7)

        let point = editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight), to: nil)
        func wheel(_ rows: CGFloat, phase: NSEvent.Phase) {
            let event = MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: 0, deltaY: -rows * editor.cellHeight, phase: phase
            )
            event.preciseDeltas = true
            editor.scrollWheel(with: event)
        }
        wheel(1, phase: .began)
        for _ in 0..<11 { wheel(1, phase: .changed) }
        wheel(0, phase: .ended)

        // Like Neovim, Zed and VS Code, the gesture stops with the last row, rank 7, at the top. Input past it only
        // stretches the elastic edge.
        let pending = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: start)
        #expect(pending.unconfirmedLines == 7)
        let elastic = (pending.presentation?.offset.y ?? 0) - 7 * pending.cellHeight
        #expect(elastic >= 0)
        #expect(spy.actions.contains { if case .scrollBatch = $0 { true } else { false } })

        // The BEAM stops at the same row, so its echo leaves nothing pending and does not move the view.
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: fixture.delta(top: 2, continuation: 3)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        let echo = try #require(dispatcher.committedEditorSnapshot)
        #expect(echo.frameSeq == 2)
        #expect(echo.content(for: 1)?.wrappedResidentAnchor == 7)
        let settled = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: echo)
        #expect(settled.unconfirmedLines == 0)
        // Only the elastic edge remains, easing back on its own clock; a moved view would differ by whole rows.
        #expect(abs((settled.presentation?.offset.y ?? 0) - elastic) < settled.cellHeight / 4)
        #expect(resets == 0)
    }

    @Test("consecutive wrapped trackpad gestures survive one coalesced echo")
    func consecutiveWrappedTrackpadGesturesKeepPendingMotion() throws {
        let gui = GUIState()
        var resetHandler: ((UInt16) -> Void)?
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 3, guiState: gui,
            applicationEffectSink: { effect in
                if case .scrollPresentationReset(let windowId) = effect { resetHandler?(windowId) }
            }
        )
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy, reduceMotionEnabled: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = editor
        defer { window.contentView = nil }
        try #require(editor.window === window)
        resetHandler = { [weak editor] windowId in editor?.resetScrollPresentation(windowId: windowId) }

        let fixture = WrappedScrollFixture()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 0, continuation: 0)))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let initial = try #require(dispatcher.committedEditorSnapshot)
        #expect(initial.content(for: 1)?.wrappedResidentAnchor == 0)
        dispatcher.promoteVisibleEditorSnapshot(initial)

        let point = editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight), to: nil)
        func wheel(_ phase: NSEvent.Phase, deltaY: CGFloat) {
            editor.scrollWheel(with: MountedPreciseScrollEvent(
                locationInWindow: point, windowNumber: window.windowNumber, deltaY: deltaY, phase: phase
            ))
        }
        for expectedRank in 1...2 {
            wheel(.began, deltaY: -editor.cellHeight)
            wheel(.ended, deltaY: 0)
            let pending = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: initial)
            #expect(pending.unconfirmedLines == expectedRank)
            #expect(pending.presentation?.offset.y == CGFloat(expectedRank) * pending.cellHeight)
            dispatcher.promoteVisibleEditorPresentation(snapshot: initial, localTransform: pending.presentation)
        }
        let batch = OutboundAction.scrollBatch(windowID: 1, deltaLines: 1, direction: 0)
        #expect(spy.actions.filter { $0 == batch }.count == 2)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: fixture.delta(top: 0, continuation: 2)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        let echo = try #require(dispatcher.committedEditorSnapshot)
        #expect(echo.frameSeq == 2)
        #expect(echo.content(for: 1)?.wrappedResidentAnchor == 2)

        let reconciled = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: echo)
        #expect(reconciled.unconfirmedLines == 0)
        #expect((reconciled.presentation?.offset.y ?? 0) == 0)
    }

    @Test("mounted wrapped thumb draws and drags between continuations", .timeLimit(.minutes(1)))
    func mountedWrappedThumbTracksVisualRank() async throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 3, guiState: gui)
        let spy = SpyEncoder()
        let completions = QueuedCompletionCoordinator()
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        factories.observeCompletion = { completions.observeCompletion($0, $1) }
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy, factories: factories)
        let frame = NSRect(x: 0, y: 0, width: 640, height: 300)
        let window = ControlledPresentationWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        editor.enableSetNeedsDisplay = false
        editor.autoResizeDrawable = false
        editor.frame = frame
        window.contentView = editor
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        try #require(editor.window === window)

        let device = try #require(editor.device)
        let queue = try #require(device.makeCommandQueue())
        let scale = window.backingScaleFactor
        let width = Int(editor.bounds.width * scale)
        let height = Int(editor.bounds.height * scale)
        editor.drawableSize = CGSize(width: width, height: height)

        let fixture = WrappedScrollFixture() // Three logical lines fit, but their eight visual rows do not.
        func commit(_ sequence: UInt32, continuation: UInt16, lease: UInt64) throws -> CommittedEditorSnapshot {
            dispatcher.dispatch(.beginFrame(frameSeq: sequence, baseFrameSeq: sequence - 1, generation: 1))
            if sequence == 1 {
                dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
                dispatcher.dispatch(.setWindowBg(r: 0x10, g: 0x10, b: 0x10))
                dispatcher.dispatch(.guiGutterSeparator(col: 0, r: 0xEE, g: 0xEE, b: 0xEE))
                dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 0, continuation: continuation)))
                dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: fixture.rows)))
            } else {
                dispatcher.dispatch(.guiWindowRowsDelta(data: fixture.delta(top: 0, continuation: continuation)))
            }
            dispatcher.dispatch(.guiTextPresentation(windowID: 1, presentationID: lease))
            dispatcher.dispatch(.commitFrame(frameSeq: sequence, seq: 0))
            let snapshot = try #require(dispatcher.committedEditorSnapshot)
            try #require(snapshot.frameSeq == sequence)
            return snapshot
        }

        func draw(_ sequence: UInt32) async throws -> ReadbackImage {
            let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
            let drawable = ReadbackDrawable(texture: texture)
            editor.drawableProvider = { drawable }
            editor.draw(editor.bounds)
            try #require(editor.inFlightNativePresentationCountForTesting == 1)
            await completions.waitForPending(1)
            completions.flushFirst()
            try #require(editor.inFlightNativePresentationCountForTesting == 1)
            await completions.waitForPending(1)
            completions.flushFirst()
            try #require(dispatcher.visibleEditorSnapshot?.frameSeq == sequence)
            return try #require(await OffscreenReadback.read(texture: texture, queue: queue))
        }

        _ = try commit(1, continuation: 0, lease: 80)
        let first = try await draw(1)
        _ = try commit(2, continuation: 1, lease: 81)
        let next = try await draw(2)

        // The thumb is 3/8 of the track. At rank 1 its top moves by 1/8 of
        // the track despite the top logical line remaining 0.
        let x = width - Int(5 * scale)
        let nearTop = height / 16
        let belowInitialThumb = height * 7 / 16
        let thumbColor = first.pixel(x: x, y: nearTop)
        let trackColor = first.pixel(x: x, y: belowInitialThumb)
        #expect(thumbColor.rgbDistanceSquared(to: trackColor) > 0.001)
        #expect(next.pixel(x: x, y: nearTop) == trackColor)
        #expect(next.pixel(x: x, y: belowInitialThumb) == thumbColor)
        #expect(dispatcher.visibleEditorSnapshot?.content(for: 1)?.wrappedResidentAnchor == 1)

        func mouse(_ type: NSEvent.EventType, at trackFraction: CGFloat) throws -> NSEvent {
            let point = NSPoint(x: editor.bounds.width - 5, y: editor.bounds.height * trackFraction)
            return try #require(mouseEvent(
                type: type, locationInWindow: editor.convert(point, to: nil), windowNumber: window.windowNumber
            ))
        }
        editor.mouseDown(with: try mouse(.leftMouseDown, at: 3.0 / 16))
        #expect(spy.actions.last == .scrollToVisualRank(windowID: 1, presentationID: 81, rank: 1))

        // Refresh the displayed lease during the gesture, then leave a newer
        // commit unpresented. Neither the press lease nor the latest commit wins.
        let displayed = try commit(3, continuation: 1, lease: 82)
        dispatcher.promoteVisibleEditorSnapshot(displayed)
        _ = try commit(4, continuation: 1, lease: 83)
        editor.mouseDragged(with: try mouse(.leftMouseDragged, at: 5.0 / 16))
        #expect(editor.interactionSnapshot.scrollWindowId == 1)
        #expect(editor.interactionSnapshot.scrollOffset.y == editor.cellHeight)
        editor.mouseUp(with: try mouse(.leftMouseUp, at: 5.0 / 16))
        #expect(spy.actions.last == .scrollToVisualRank(windowID: 1, presentationID: 82, rank: 2))
    }

    @Test("wrapped fold clicks resolve visible resident rows at either gutter edge", arguments: [-1, 1])
    func wrappedGutterHitUsesDisplayedResidentRank(direction: Int) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 2, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 300)

        let fixture = WrappedScrollFixture(groups: [2, 1, 1, 1, 1], fittedRows: 2)
        let rows = fixture.rows
        let scroll = fixture.scroll(top: 2, continuation: 0)
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: 2)
        let gutterRect = GUICellRect(row: 0, col: 0, width: 7, height: 2)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect,
            textRect: GUICellRect(row: 0, col: 7, width: 73, height: 2), gutterRect: gutterRect, clipRect: rect,
            viewport: GUIViewportSummary(
                top: 2, left: 0, rows: 2, cols: 73, totalLines: UInt32(fixture.groups.count),
                visualRowOffset: 0, totalVisualRows: UInt32(rows.count)
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 4, signColWidth: 3),
            hitRegions: [GUIHitRegion(kind: .gutter, rect: gutterRect, windowId: 1)]
        )
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: scroll.contentEpoch, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rowStoreMode: .residentWrapped, rows: rows, selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], paneGeometry: geometry,
            scrollPresentation: scroll, accessibilityGeneration: 77
        )
        let entries = try #require(Wire.GutterEntries.resident(
            contentEpoch: scroll.contentEpoch, lineCount: UInt32(fixture.groups.count),
            overrides: (UInt32(1)...4).map { Wire.GutterEntry(bufLine: $0, displayType: .foldStart, signType: .none) }
        ))
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 2, isActive: true, contentWidth: 80,
            cursorLine: 2, lineNumberStyle: .hybrid, lineNumberWidth: 4, signColWidth: 3, entries: entries
        )
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: content))
        dispatcher.dispatch(.guiResidentSemantics(data: fixture.semantics(rows: rows)))
        dispatcher.dispatch(.guiGutter(data: gutter))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let snapshot = try #require(dispatcher.committedEditorSnapshot)
        #expect(snapshot.surface(for: 1)?.visibleRanks == 3..<5)
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: snapshot,
            localTransform: EditorLocalPresentationTransform(
                windowId: 1, offset: CGPoint(x: editor.cellWidth * 2, y: CGFloat(direction) * editor.cellHeight)
            )
        )

        func click(row: CGFloat) throws {
            let point = NSPoint(x: foldMarkCenterX(gutter, cellWidth: editor.cellWidth), y: row * editor.cellHeight)
            editor.mouseDown(with: try #require(mouseEvent(
                type: .leftMouseDown, locationInWindow: editor.convert(point, to: nil), windowNumber: 0
            )))
        }
        try click(row: direction < 0 ? 0.5 : 1.5)
        #expect(spy.actions.last == .foldToggleAtLine(windowID: 1, generation: 77, bufferLine: direction < 0 ? 1 : 4))
        #expect(spy.mouseEventCalls.isEmpty)

        // The inverse transform maps this outside point to a fold inside the old viewport.
        try click(row: direction < 0 ? 2.5 : -0.5)
        let toggles = spy.actions.filter { action in
            if case .foldToggleAtLine = action { return true }
            return false
        }
        #expect(toggles.count == 1)
    }

    @Test("windowed wrapped wheel sends intent and waits for committed visual motion", arguments: [false, true])
    func windowedWrappedWheelIsCommitted(precise: Bool) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 3, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 300)
        let fixture = WrappedScrollFixture()
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 2, continuation: 0, resident: false)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let start = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(start)
        let event = MountedPreciseScrollEvent(
            locationInWindow: editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight), to: nil),
            windowNumber: 0, deltaY: -editor.cellHeight, phase: precise ? .began : []
        )
        event.preciseDeltas = precise
        editor.scrollWheel(with: event)
        let pending = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: start)
        #expect(pending.unconfirmedLines == 0)
        #expect((pending.presentation?.offset.y ?? 0) == 0)
        if precise {
            #expect(spy.actions.last == .scrollBatch(windowID: 1, deltaLines: 1, direction: 0))
        } else {
            #expect(spy.mouseEventCalls.last?.button == MOUSE_SCROLL_DOWN)
        }

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try fixture.content(top: 2, continuation: 1, resident: false)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        let eof = try #require(dispatcher.committedEditorSnapshot)
        let surface = try #require(eof.surface(for: 1))
        #expect(surface.visibleRanks == 0..<3)
        #expect(surface.content.rowStore.row(at: 0)?.rowId == 6)
        #expect((editor.prepareLocalScrollPresentationForTesting(committedSnapshot: eof).presentation?.offset.y ?? 0) == 0)
    }

    @Test("wheel ticks around an undisplayed echo keep moving forward", arguments: [-1, 1])
    func wheelReconciliationUsesRenderedAnchor(direction: Int) throws {
        let gui = GUIState()
        var resetHandler: ((UInt16) -> Void)?
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 24, guiState: gui,
            applicationEffectSink: { effect in
                guard case .scrollPresentationReset(let windowID) = effect else { return }
                resetHandler?(windowID)
            }
        )
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let initial = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(snapshot: initial, localTransform: nil)
        let event = MountedPreciseScrollEvent(
            locationInWindow: editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight * 6), to: nil),
            windowNumber: 0, deltaY: -CGFloat(direction) * editor.cellHeight, phase: []
        )
        event.preciseDeltas = false
        editor.scrollWheel(with: event)

        resetHandler = { [weak editor] windowId in
            guard let editor else { return }
            editor.resetScrollPresentation(windowId: windowId)
        }
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        let echoedContent = try nativeInteractionContent(anchorTop: UInt32(10 + direction), fullRefresh: false)
        dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 1, cursorVisible: true,
            cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
            baseRowCount: 100, resultRowCount: 100, rowSplices: [],
            selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [],
            paneGeometry: echoedContent.paneGeometry, cursorline: nil,
            scrollPresentation: echoedContent.scrollPresentation
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        let next = try #require(dispatcher.committedEditorSnapshot)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)

        #expect(editor.interactionSnapshot.scrollWindowId == 1)
        // A second tick arrives after the first echo commits but before it is displayed.
        editor.scrollWheel(with: event)
        try #require(editor.interactionSnapshot.scrollWindowId == 1)
        editor.draw(editor.bounds)
        let firstOffset = editor.interactionSnapshot.scrollOffset.y
        let firstVisualTop = CGFloat(10 + direction) * editor.cellHeight + firstOffset
        dispatcher.promoteVisibleEditorPresentation(snapshot: next, localTransform: nil)
        editor.draw(editor.bounds)
        let secondOffset = editor.interactionSnapshot.scrollOffset.y
        let secondVisualTop = CGFloat(10 + direction) * editor.cellHeight + secondOffset
        #expect((firstVisualTop - CGFloat(10) * editor.cellHeight) * CGFloat(direction) >= 0)
        #expect((secondVisualTop - CGFloat(10) * editor.cellHeight) * CGFloat(direction) <= 2 * editor.cellHeight)
        #expect((secondVisualTop - firstVisualTop) * CGFloat(direction) >= 0)
    }

    @Test("Reduce Motion sends discrete wheel input without local presentation")
    func reduceMotionSuppressesDiscreteWheelPresentation() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy, reduceMotionEnabled: true)
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let initial = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(snapshot: initial, localTransform: nil)
        let event = MountedPreciseScrollEvent(
            locationInWindow: editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight * 6), to: nil),
            windowNumber: 0, deltaY: -editor.cellHeight, phase: []
        )
        event.preciseDeltas = false

        editor.scrollWheel(with: event)

        #expect(spy.mouseEventCalls.count == 1)
        #expect(editor.interactionSnapshot.scrollWindowId == nil)
        #expect(editor.interactionSnapshot.scrollOffset == .zero)
    }

    @Test("windowed scrolling keeps unavailable rows hidden during live and settling frames", arguments: [false, true], [0, 2])
    func windowedScrollRespectsPayload(precise: Bool, extraRows: Int) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: SpyEncoder())
        editor.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(resident: false, extraRows: extraRows)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        let point = editor.convert(NSPoint(x: editor.cellWidth * 8, y: editor.cellHeight * 6), to: nil)
        let event = MountedPreciseScrollEvent(locationInWindow: point, windowNumber: 0, deltaY: -editor.cellHeight * (precise ? 10 : 1), phase: precise ? .began : [])
        event.preciseDeltas = precise
        editor.scrollWheel(with: event)
        editor.draw(editor.bounds)
        #expect(editor.interactionSnapshot.scrollOffset.y <= CGFloat(extraRows) * editor.cellHeight)
        if precise {
            editor.scrollWheel(with: MountedPreciseScrollEvent(locationInWindow: point, windowNumber: 0, deltaY: 0, phase: .ended))
            editor.draw(editor.bounds)
            #expect(editor.interactionSnapshot.scrollOffset.y <= CGFloat(extraRows) * editor.cellHeight)
        }
    }

    private func nativeFoldInteractionContent(
        prefix: String,
        foldLine: UInt32,
        contentEpoch: UInt32,
        totalLines: UInt32 = 4,
        windowId: UInt16 = 1,
        paneCol: UInt16 = 0,
        paneWidth: UInt16 = 80,
        cursorRow: UInt16 = 1,
        cursorCol: UInt16 = 2
    ) throws -> GUIWindowContent {
        let rows = (0..<4).map { index in
            GUIVisualRow(
                kind: .normal,
                rowId: UInt64(contentEpoch) * 10 + UInt64(index),
                bufLine: UInt32(index),
                contentHash: UInt32(contentEpoch) * 10 + UInt32(index),
                text: "\(prefix) row \(index)",
                spans: []
            )
        }
        let textCol = paneCol + 7
        let textWidth = paneWidth - 7
        let geometry = GUIPaneGeometry(
            windowId: windowId,
            totalRect: GUICellRect(row: 0, col: paneCol, width: paneWidth, height: 24),
            contentRect: GUICellRect(row: 0, col: paneCol, width: paneWidth, height: 24),
            textRect: GUICellRect(row: 0, col: textCol, width: textWidth, height: 24),
            gutterRect: GUICellRect(row: 0, col: paneCol, width: 7, height: 24),
            clipRect: GUICellRect(row: 0, col: textCol, width: textWidth, height: 24),
            viewport: GUIViewportSummary(
                top: 0,
                left: 0,
                rows: 4,
                cols: textWidth,
                totalLines: totalLines,
                visualRowOffset: 0,
                totalVisualRows: 4
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 4, signColWidth: 3),
            hitRegions: [GUIHitRegion(kind: .gutter, rect: GUICellRect(row: 0, col: paneCol, width: 7, height: 24), windowId: windowId)]
        )
        return try GUIWindowContent(
            windowId: windowId,
            fullRefresh: true,
            contentEpoch: contentEpoch,
            cursorRow: cursorRow,
            cursorCol: cursorCol,
            cursorShape: .block,
            rows: rows,
            selection: nil,
            searchMatches: [],
            diagnosticUnderlines: [],
            documentHighlights: [],
            paneGeometry: geometry,
            scrollPresentation: GUIScrollPresentation(
                windowId: windowId,
                resetRequired: false,
                anchorTop: 0,
                anchorLeft: 0,
                anchorVisualRowOffset: 0,
                visibleStartLine: 0,
                visibleEndLine: 4,
                overscanStartLine: 0,
                overscanEndLine: totalLines,
                contentEpoch: contentEpoch,
                layoutGeneration: 1
            ),
            accessibilityGeneration: UInt64(contentEpoch),
            accessibilityCursor: GUIAccessibilityCursor(row: cursorRow, utf16: UInt32(cursorCol))
        )
    }

    /// The centre x of a gutter's fold-mark cell, placed as `foldChevronEntry` places it, so a press lands on the mark.
    private func foldMarkCenterX(_ gutter: Wire.WindowGutter, cellWidth: CGFloat) -> CGFloat {
        let foldCell = CGFloat(CoreTextMetalRenderer.foldColumnOffset(gutter)) + 0.5
        return CGFloat(gutter.contentCol) * cellWidth + CoreTextMetalRenderer.gutterLeftMarginPt + foldCell * cellWidth
    }

    private func nativeFoldGutter(
        foldLine: UInt32,
        windowId: UInt16 = 1,
        paneCol: UInt16 = 0,
        paneWidth: UInt16 = 80,
        isActive: Bool = true
    ) -> Wire.WindowGutter {
        Wire.WindowGutter(
            windowId: windowId,
            contentRow: 0,
            contentCol: paneCol,
            contentHeight: 24,
            isActive: isActive,
            contentWidth: paneWidth,
            cursorLine: foldLine,
            lineNumberStyle: .hybrid,
            lineNumberWidth: 4,
            signColWidth: 3,
            entries: [
                Wire.GutterEntry(bufLine: foldLine, displayType: .foldStart, signType: .none, foldEndLine: foldLine + 5),
                Wire.GutterEntry(bufLine: foldLine + 1, displayType: .normal, signType: .none),
                Wire.GutterEntry(bufLine: foldLine + 2, displayType: .normal, signType: .none),
                Wire.GutterEntry(bufLine: foldLine + 3, displayType: .normal, signType: .none)
            ]
        )
    }

    private func mouseEvent(
        type: NSEvent.EventType,
        locationInWindow: NSPoint,
        windowNumber: Int
    ) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type,
            location: locationInWindow,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        )
    }

    private func completeThemeSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
        CommandDispatcher.requiredThemeSlots.map { slot in
            (slot, slot, slot, slot)
        }
    }

    private func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func framedKeyframe(generation: UInt32, frameSeq: UInt32) -> Data {
        var payload = Data([OP_BEGIN_FRAME])
        appendUInt32(frameSeq, to: &payload)
        appendUInt32(0, to: &payload)
        appendUInt32(generation, to: &payload)
        payload.append(OP_GUI_THEME)
        payload.append(UInt8(CommandDispatcher.requiredThemeSlots.count))
        for slot in CommandDispatcher.requiredThemeSlots {
            payload.append(contentsOf: [slot, slot, slot, slot])
        }
        payload.append(OP_COMMIT_FRAME)
        appendUInt32(frameSeq, to: &payload)
        appendUInt32(0, to: &payload)

        var framed = Data()
        appendUInt32(UInt32(payload.count), to: &framed)
        framed.append(payload)
        return framed
    }

    private func preciseScrollEvent(
        window: NSWindow,
        locationInWindow: NSPoint,
        deltaY: CGFloat,
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase = []
    ) -> NSEvent {
        MountedPreciseScrollEvent(
            locationInWindow: locationInWindow,
            windowNumber: window.windowNumber,
            deltaY: deltaY,
            phase: phase,
            momentumPhase: momentumPhase
        )
    }

    private func commitScrollFrame(
        _ dispatcher: CommandDispatcher,
        frameSeq: UInt32,
        anchorTop: UInt32,
        inputSeq: UInt32 = 0,
        cursorCol: UInt16 = 0
    ) throws -> CommittedEditorSnapshot {
        dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: frameSeq - 1, generation: 1))
        if frameSeq == 1 {
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        }
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent(anchorTop: anchorTop, cursorCol: cursorCol)))
        dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: inputSeq))
        return try #require(dispatcher.committedEditorSnapshot)
    }

    /// Pass `mountedInWindow: false` when the test awaits yields: AppKit never draws an unmounted view on its own, so the test owns every draw.
    private func makeNativeSaturationFixture(
        mountedInWindow: Bool = true,
        encoder: OutboundActionEncoding = ClosureOutboundActionEncoder { _ in .accepted },
        configure: (inout NativeRenderFactories) -> Void = { _ in }
    ) throws -> NativeSaturationFixture {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let size = CGSize(width: 640, height: 480)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: Int(size.width),
            height: Int(size.height),
            mipmapped: false
        )
        descriptor.usage = .renderTarget
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let drawable = ReadbackDrawable(texture: texture)
        let completions = NativeCompletionQueue()
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.present = { completions.present($0) }
        configure(&factories)

        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let view = try makeEditorNSView(
            gui: gui,
            dispatcher: dispatcher,
            encoder: encoder,
            factories: factories
        )
        view.drawableProvider = { drawable }
        view.autoResizeDrawable = false
        view.frame = NSRect(origin: .zero, size: size)
        let window = ControlledPresentationWindow(
            contentRect: view.frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        if mountedInWindow {
            window.contentView = view
            window.makeKeyAndOrderFront(nil)
        }
        view.drawableSize = size
        return NativeSaturationFixture(
            dispatcher: dispatcher,
            view: view,
            window: window,
            completions: completions
        )
    }

    private func saturateNativePresentation(_ fixture: NativeSaturationFixture) throws {
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        for _ in 0..<3 { fixture.view.draw(fixture.view.bounds) }
        #expect(fixture.completions.completions.count == 3)
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 3)

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        fixture.view.draw(fixture.view.bounds)
        #expect(fixture.view.hasPendingCapacityRedraw)
        #expect(fixture.completions.completions.count == 3)
    }

    private func establishVisibleFrameAndQueueSecondPresentationStage(
        _ fixture: NativeSaturationFixture
    ) {
        fixture.completions.complete(0)
        #expect(fixture.completions.completions.count == 4)
        guard fixture.completions.completions.count == 4 else { return }
        fixture.completions.complete(3)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(fixture.completions.presentationCount == 1)
        #expect(fixture.view.hasCapacityRetryTaskForTesting)

        fixture.completions.complete(1)
        #expect(fixture.completions.completions.count == 5)
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 2)
    }

    @Test("duplicate Agent dismissal cannot invalidate an in-flight replacement editor frame")
    func duplicateAgentDismissalPreservesReplacementPresentation() throws {
        let fixture = try makeNativeSaturationFixture()
        defer {
            fixture.window.orderOut(nil)
            fixture.window.contentView = nil
        }
        fixture.view.needsDisplay = false
        fixture.view.setAgentChatVisible(true)
        #expect(fixture.view.needsDisplay)
        fixture.view.setAgentChatVisible(true)

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        fixture.view.draw(fixture.view.bounds)
        try #require(fixture.completions.completions.count == 1)

        fixture.view.needsDisplay = false
        fixture.view.setAgentChatVisible(false)
        #expect(fixture.view.needsDisplay, "A genuine availability transition must schedule its replacement")
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 11)
        fixture.view.draw(fixture.view.bounds)
        try #require(fixture.completions.completions.count == 2)

        // AppKit owns redraw flags; duplicate dismissal must preserve both replacement completion stages.
        fixture.view.setAgentChatVisible(false)
        fixture.completions.complete(1)
        try #require(fixture.completions.completions.count == 3, "Duplicate dismissal must not discard the replacement before its drawable copy")
        fixture.view.setAgentChatVisible(false)
        fixture.completions.complete(2)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        #expect(fixture.completions.presentationCount == 1)

        fixture.completions.complete(0)
        #expect(fixture.completions.completions.count == 3, "The superseded Agent attempt must remain invalidated")
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 0)
    }


    @Test("native saturation coalesces the newest committed snapshot and retries after complete slot release")
    func saturatedNativePresentationRetriesLatestCommit() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            Issue.record("Metal device is required for deferred redraw coverage")
            return
        }
        let size = CGSize(width: 640, height: 480)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: Int(size.width),
            height: Int(size.height),
            mipmapped: false
        )
        descriptor.usage = .renderTarget
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let drawable = ReadbackDrawable(texture: texture)
        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.present = { $0.present() }

        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let view = try makeEditorNSView(
            gui: gui,
            dispatcher: dispatcher,
            encoder: ClosureOutboundActionEncoder { _ in .accepted },
            factories: factories
        )
        view.drawableProvider = { drawable }
        view.frame = NSRect(origin: .zero, size: size)
        view.drawableSize = size

        let firstInput = dispatcher.latency.stamp()
        _ = try commitScrollFrame(dispatcher, frameSeq: 1, anchorTop: 10, inputSeq: firstInput)
        for _ in 0..<3 { view.draw(view.bounds) }
        #expect(completions.count == 3)
        #expect(dispatcher.capturePresentationInputSeq() == 0)

        let deferredInput = dispatcher.latency.stamp()
        _ = try commitScrollFrame(dispatcher, frameSeq: 2, anchorTop: 11, inputSeq: deferredInput)
        view.draw(view.bounds)
        #expect(view.hasPendingCapacityRedraw)
        #expect(dispatcher.capturePresentationInputSeq() == deferredInput)
        #expect(completions.count == 3)

        let latestInput = dispatcher.latency.stamp()
        _ = try commitScrollFrame(dispatcher, frameSeq: 3, anchorTop: 12, inputSeq: latestInput)
        #expect(view.hasPendingCapacityRedraw)
        #expect(dispatcher.capturePresentationInputSeq() == latestInput)

        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(completions.count == 4)
        completions[3](true, Int(MTLCommandBufferStatus.completed.rawValue))
        for _ in 0..<20 where view.capacityRetryScheduleCount == 0 {
            await Task.yield()
        }
        #expect(view.capacityRetryScheduleCount == 1)

        view.draw(view.bounds)
        #expect(completions.count == 5)
        #expect(!view.hasPendingCapacityRedraw)
        #expect(dispatcher.capturePresentationInputSeq() == 0)

        completions[4](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(completions.count == 6)
        completions[5](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 3)

        completions[1](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(completions.count == 7)
        completions[6](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 3)
    }

    @Test("connection replacement cancels a deferred native redraw and old completions only release slots")
    func reconnectCancelsDeferredNativeRedraw() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let size = CGSize(width: 640, height: 480)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: Int(size.width),
            height: Int(size.height),
            mipmapped: false
        )
        descriptor.usage = .renderTarget
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let drawable = ReadbackDrawable(texture: texture)
        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var factories = NativeRenderFactories.production
        factories.makeLibrary = { device in
            Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
        }
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.present = { $0.present() }

        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        dispatcher.replaceConnection(with: 1)
        let view = try makeEditorNSView(
            gui: gui,
            dispatcher: dispatcher,
            encoder: ClosureOutboundActionEncoder { _ in .accepted },
            factories: factories
        )
        view.drawableProvider = { drawable }
        view.frame = NSRect(origin: .zero, size: size)
        view.drawableSize = size

        _ = try commitScrollFrame(dispatcher, frameSeq: 1, anchorTop: 10)
        for _ in 0..<4 { view.draw(view.bounds) }
        #expect(view.hasPendingCapacityRedraw)
        #expect(completions.count == 3)

        view.invalidateConnection()
        dispatcher.replaceConnection(with: 2)
        #expect(!view.hasPendingCapacityRedraw)
        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
        await Task.yield()
        await Task.yield()

        #expect(view.capacityRetryScheduleCount == 0)
        #expect(completions.count == 3)
        #expect(dispatcher.visibleEditorSnapshot == nil)
    }

    @Test("occlusion retains one saturated redraw without a retry loop or late promotion")
    func occlusionRetainsOneDeferredNativeRedraw() async throws {
        let fixture = try makeNativeSaturationFixture()
        defer { fixture.window.contentView = nil }
        try saturateNativePresentation(fixture)
        establishVisibleFrameAndQueueSecondPresentationStage(fixture)

        fixture.window.controlledOcclusionState = []
        NotificationCenter.default.post(
            name: NSWindow.didChangeOcclusionStateNotification,
            object: fixture.window
        )
        fixture.completions.complete(4)
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 1)
        fixture.completions.complete(2)
        #expect(fixture.completions.completions.count == 5)
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 0)

        for _ in 0..<10 { await Task.yield() }
        #expect(fixture.view.hasPendingCapacityRedraw)
        #expect(!fixture.view.hasCapacityRetryTaskForTesting)
        #expect(fixture.view.capacityRetryScheduleCount == 0)
        #expect(fixture.completions.presentationCount == 1)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
    }

    @Test(
        "hidden state and teardown cancel a saturated redraw task and reject late promotion",
        arguments: NativeSurfaceCancellation.allCases
    )
    func unavailableSurfaceCancelsDeferredNativeRedraw(
        transition: NativeSurfaceCancellation
    ) async throws {
        let fixture = try makeNativeSaturationFixture()
        try saturateNativePresentation(fixture)
        establishVisibleFrameAndQueueSecondPresentationStage(fixture)

        switch transition {
        case .hidden:
            fixture.view.isHidden = true
        case .teardown:
            fixture.window.contentView = nil
        }
        #expect(!fixture.view.hasPendingCapacityRedraw)
        #expect(!fixture.view.hasCapacityRetryTaskForTesting)

        fixture.completions.complete(4)
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 1)
        fixture.completions.complete(2)
        #expect(fixture.completions.completions.count == 5)
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 0)

        for _ in 0..<10 { await Task.yield() }
        #expect(fixture.view.capacityRetryScheduleCount == 0)
        #expect(fixture.completions.presentationCount == 1)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        if transition == .hidden {
            fixture.window.contentView = nil
        }
    }

    /// Saturates all three native slots with frame 1, defers frame 2, then commits frame 3. Returns the stamped input sequence of frame 3, which the deferred redraw must still own.
    private func saturateWithNewestCommitPending(_ fixture: NativeSaturationFixture) throws -> UInt32 {
        let firstInput = fixture.dispatcher.latency.stamp()
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10, inputSeq: firstInput)
        for _ in 0..<3 { fixture.view.draw(fixture.view.bounds) }
        #expect(fixture.completions.completions.count == 3)
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 3)
        #expect(fixture.dispatcher.capturePresentationInputSeq() == 0)

        let deferredInput = fixture.dispatcher.latency.stamp()
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 10, inputSeq: deferredInput)
        fixture.view.draw(fixture.view.bounds)
        #expect(fixture.view.hasPendingCapacityRedraw)
        #expect(fixture.completions.completions.count == 3)
        #expect(fixture.dispatcher.capturePresentationInputSeq() == deferredInput)

        let latestInput = fixture.dispatcher.latency.stamp()
        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 3, anchorTop: 10, inputSeq: latestInput)
        #expect(fixture.view.hasPendingCapacityRedraw)
        #expect(fixture.dispatcher.capturePresentationInputSeq() == latestInput)
        return latestInput
    }

    private func awaitCapacityRetry(_ fixture: NativeSaturationFixture) async {
        for _ in 0..<20 where fixture.view.capacityRetryScheduleCount == 0 {
            await Task.yield()
        }
    }

    @Test("a failed first-stage completion during saturation retries once and presents the newest commit")
    func failedCompletionDuringSaturationRetriesNewestCommit() async throws {
        let fixture = try makeNativeSaturationFixture(mountedInWindow: false)
        let latestInput = try saturateWithNewestCommitPending(fixture)

        fixture.completions.fail(0)
        #expect(fixture.completions.completions.count == 3, "A failed render must not queue its drawable copy")
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 2)
        await awaitCapacityRetry(fixture)
        #expect(fixture.view.capacityRetryScheduleCount == 1)
        #expect(fixture.dispatcher.capturePresentationInputSeq() == latestInput)
        #expect(fixture.dispatcher.visibleEditorSnapshot == nil)

        fixture.view.draw(fixture.view.bounds)
        #expect(fixture.completions.completions.count == 4)
        #expect(!fixture.view.hasPendingCapacityRedraw)
        #expect(fixture.dispatcher.capturePresentationInputSeq() == 0)

        fixture.completions.complete(3)
        #expect(fixture.completions.completions.count == 5)
        fixture.completions.complete(4)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 3)
        #expect(fixture.completions.presentationCount == 1)

        // Releasing the remaining slots must not start a second retry.
        fixture.completions.fail(1)
        fixture.completions.fail(2)
        for _ in 0..<10 { await Task.yield() }
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 0)
        #expect(fixture.view.capacityRetryScheduleCount == 1)
        #expect(!fixture.view.hasPendingCapacityRedraw)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 3)
    }

    @Test("a retry that fails before submission keeps the newest commit pending and schedules no further retry")
    func failedRetryKeepsNewestCommitPendingWithoutLoop() async throws {
        var refuseSubmission = false
        let fixture = try makeNativeSaturationFixture(mountedInWindow: false) { factories in
            factories.preSubmit = { _ in
                if refuseSubmission { throw ContentViewInjectedFailure.submission }
            }
        }
        let latestInput = try saturateWithNewestCommitPending(fixture)

        fixture.completions.fail(0)
        await awaitCapacityRetry(fixture)
        try #require(fixture.view.capacityRetryScheduleCount == 1)

        refuseSubmission = true
        fixture.view.draw(fixture.view.bounds)
        #expect(fixture.completions.completions.count == 3, "The refused retry must not reach Metal completion")
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 2)
        #expect(!fixture.view.hasPendingCapacityRedraw)
        #expect(!fixture.view.hasCapacityRetryTaskForTesting)
        #expect(fixture.view.cursorAnimationRedrawRequestCount == 0)
        #expect(fixture.dispatcher.capturePresentationInputSeq() == latestInput)
        #expect(fixture.dispatcher.pendingPresentationFrame()?.frameSeq == 3)

        // An older attempt still presents, and every slot release stays quiet.
        fixture.completions.complete(1)
        #expect(fixture.completions.completions.count == 4)
        fixture.completions.complete(3)
        #expect(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        fixture.completions.fail(2)
        for _ in 0..<10 { await Task.yield() }
        #expect(fixture.view.inFlightNativePresentationCountForTesting == 0)
        #expect(fixture.view.capacityRetryScheduleCount == 1)
        #expect(!fixture.view.hasCapacityRetryTaskForTesting)
        #expect(fixture.completions.presentationCount == 1)
        #expect(fixture.dispatcher.capturePresentationInputSeq() == latestInput)
        #expect(fixture.dispatcher.pendingPresentationFrame()?.frameSeq == 3)
    }

    @Test("an atlas failure during a cursor animation does not request another draw")
    func atlasFailureDuringCursorAnimationRequestsNoRedraw() throws {
        var refuseAtlasGrowth = false
        var reports: [NativePresentationFailure] = []
        let fixture = try makeNativeSaturationFixture(mountedInWindow: false) { factories in
            let makeTexture = factories.makeTexture
            factories.makeTexture = { device, descriptor in
                if refuseAtlasGrowth, descriptor.usage == .shaderRead { return nil }
                return makeTexture(device, descriptor)
            }
            factories.reportFailure = { reports.append($0) }
        }
        let renderer = fixture.view.coreTextRenderer

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 1, anchorTop: 10)
        fixture.view.draw(fixture.view.bounds)
        try #require(fixture.completions.completions.count == 1)
        #expect(!renderer.cursorAnimating)
        #expect(fixture.view.cursorAnimationRedrawRequestCount == 0)

        _ = try commitScrollFrame(fixture.dispatcher, frameSeq: 2, anchorTop: 10, cursorCol: 4)
        fixture.view.draw(fixture.view.bounds)
        try #require(fixture.completions.completions.count == 2)
        try #require(renderer.cursorAnimating)
        #expect(fixture.view.cursorAnimationRedrawRequestCount == 1, "A submitted animation frame requests the next step")

        // The held completions keep slots 0 and 1, so this attempt takes slot 2. That slot has no atlas texture yet, so its candidate must grow and the refusal fails it.
        refuseAtlasGrowth = true
        fixture.view.draw(fixture.view.bounds)

        #expect(reports.count == 1)
        #expect(reports.first?.phase == .atlas)
        #expect(reports.first?.dimension == .texture)
        #expect(fixture.completions.completions.count == 2)
        #expect(renderer.cursorAnimating, "The failure exits before the animation advances")
        #expect(!fixture.view.hasPendingCapacityRedraw)
        #expect(fixture.view.cursorAnimationRedrawRequestCount == 1, "A failed attempt must not re-run every vsync")
    }

    /// Commits a window with a closed fold over lines 10 to 16, then the A2 the BEAM sends for `zo` on line 10, and draws both, so the fold is opening.
    private func openFoldInMotion(_ fixture: NativeSaturationFixture) throws -> FoldTransition {
        let closed = FoldedResidentFixture(
            plan: Array(repeating: .line, count: 10) + [.fold(7)] + Array(repeating: .line, count: 13), viewportRows: 20
        )
        let previous = try closed.content(anchorTop: 0)
        fixture.dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        fixture.dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        fixture.dispatcher.dispatch(.guiWindowContent(data: previous))
        fixture.dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        fixture.view.draw(fixture.view.bounds)
        #expect(fixture.view.foldTransition == nil)

        // The A2 the BEAM sends for `zo` on line 10: the header row replaced and no hidden rows.
        let header = GUIVisualRow(kind: .normal, rowId: 900_000, bufLine: 10, contentHash: 9000, text: "line 10", spans: [])
        let count = UInt32(previous.rowStore.count)
        fixture.dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        fixture.dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 3, cursorVisible: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0, baseRowCount: count, resultRowCount: count,
            rowSplices: [GUIWindowRowSplice(startIndex: 10, deleteCount: 1, insertEntries: [.full(header)])],
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
            paneGeometry: nil, cursorline: nil, scrollPresentation: previous.scrollPresentation
        )))
        fixture.dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        fixture.view.draw(fixture.view.bounds)
        return try #require(fixture.view.foldTransition)
    }

    @Test("a fold that opens in a row splice animates on the next draw, and newer content for its window ends it")
    func foldTransitionStartsAndEnds() throws {
        let fixture = try makeNativeSaturationFixture(mountedInWindow: false)
        let transition = try openFoldInMotion(fixture)
        #expect(transition.opens)
        #expect(transition.bodyRows == 6)

        // A cursor move in the same window ends the motion: the next draw shows the committed frame.
        fixture.dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 2, generation: 1))
        fixture.dispatcher.dispatch(.guiWindowOverlayDelta(data: GUIWindowOverlayDelta(
            windowId: 1, contentEpoch: 3, cursorVisible: true, cursorRow: 1, cursorCol: 0, cursorShape: .block, cursorline: nil
        )))
        fixture.dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        fixture.view.draw(fixture.view.bounds)
        #expect(fixture.view.foldTransition == nil)
    }

    /// A pointer, key or window event that ends a fold in motion: a press after acting on the row the frame on screen drew under it, the others at once.
    enum FoldInterruption: String, CaseIterable, CustomTestStringConvertible {
        case press, rightPress, middlePress, wheel, resize, key

        var testDescription: String { rawValue }
    }

    /// Sends `interruption` to `view` at a point inside its text.
    private func interrupt(_ view: EditorNSView, with interruption: FoldInterruption) throws {
        let point = NSPoint(x: view.cellWidth * 20, y: view.bounds.height - view.cellHeight * 4)
        switch interruption {
        case .press:
            view.mouseDown(with: try #require(mouseEvent(type: .leftMouseDown, locationInWindow: point, windowNumber: 0)))
        case .rightPress:
            view.rightMouseDown(with: try #require(mouseEvent(type: .rightMouseDown, locationInWindow: point, windowNumber: 0)))
        case .middlePress:
            view.otherMouseDown(with: try #require(mouseEvent(type: .otherMouseDown, locationInWindow: point, windowNumber: 0)))
        case .wheel:
            view.scrollWheel(with: MountedPreciseScrollEvent(locationInWindow: point, windowNumber: 0, deltaY: -12, phase: .began))
        case .resize:
            view.setFrameSize(NSSize(width: view.frame.width - 40, height: view.frame.height - 30))
        case .key:
            view.keyDown(with: try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: "j", charactersIgnoringModifiers: "j", isARepeat: false, keyCode: 38
            )))
        }
    }

    @Test("a press, a key, a wheel or trackpad scroll and a resize end a fold in motion at its final state", arguments: FoldInterruption.allCases)
    func foldTransitionEndsOnInterruption(_ interruption: FoldInterruption) throws {
        let fixture = try makeNativeSaturationFixture(mountedInWindow: false)
        _ = try openFoldInMotion(fixture)

        try interrupt(fixture.view, with: interruption)
        #expect(fixture.view.foldTransition == nil, "\(interruption) ends the motion")
        // The committed content is the content the window drew last, so the next draw shows it without starting the motion again.
        fixture.view.draw(fixture.view.bounds)
        #expect(fixture.view.foldTransition == nil, "\(interruption) leaves the committed frame")
    }

    /// Where a press during a fold's slide lands: on a row's text or on its fold mark.
    enum SlidePress: String, CaseIterable, CustomTestStringConvertible {
        case text, foldMark

        var testDescription: String { rawValue }
    }

    /// Commits `folds` with gutter and text presentation, then the A2 the BEAM sends for `zo` on the fold whose header is store row 10, leaving `stillHidden` hidden, and puts the slide's first frame on screen, so a press is hit-tested against it.
    private func putFoldSlideOnScreen(_ fixture: NativeSaturationFixture, folds: FoldedResidentFixture, stillHidden: HiddenRowRanges) throws {
        let previous = try folds.content(anchorTop: 0)
        fixture.dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        fixture.dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        fixture.dispatcher.dispatch(.guiWindowContent(data: previous))
        fixture.dispatcher.dispatch(.guiGutter(data: try folds.gutter()))
        // Each frame names the text presentation it draws, so the draw publishes the rows a press is hit-tested against.
        fixture.dispatcher.dispatch(.guiTextPresentation(windowID: 1, presentationID: 1))
        fixture.dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        fixture.view.draw(fixture.view.bounds)

        let header = GUIVisualRow(kind: .normal, rowId: 900_000, bufLine: 10, contentHash: 9000, text: "line 10", spans: [])
        let count = UInt32(previous.rowStore.count)
        fixture.dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        fixture.dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 3, cursorVisible: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0, baseRowCount: count, resultRowCount: count,
            rowSplices: [GUIWindowRowSplice(startIndex: 10, deleteCount: 1, insertEntries: [.full(header)])],
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
            paneGeometry: nil, cursorline: nil, scrollPresentation: previous.scrollPresentation,
            hiddenRows: stillHidden
        )))
        fixture.dispatcher.dispatch(.guiGutter(data: try folds.gutter(openHeaders: [10])))
        fixture.dispatcher.dispatch(.guiTextPresentation(windowID: 1, presentationID: 1))
        fixture.dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        fixture.view.draw(fixture.view.bounds)
        try #require(fixture.view.foldTransition != nil)
        // Finish the slide's first render, then its copy to the drawable.
        try #require(fixture.completions.completions.count == 2)
        fixture.completions.complete(1)
        try #require(fixture.completions.completions.count == 3)
        fixture.completions.complete(2)
        try #require(fixture.dispatcher.visibleEditorSnapshot?.frameSeq == 2)
    }

    /// Sends a left press to `fixture`'s view at `x` and the middle of drawn row `row`, counted from the top.
    private func pressDuringSlide(_ fixture: NativeSaturationFixture, x: CGFloat, row: CGFloat) throws {
        let view = fixture.view
        let point = view.convert(NSPoint(x: x, y: row * view.cellHeight), to: nil)
        view.mouseDown(with: try #require(mouseEvent(type: .leftMouseDown, locationInWindow: point, windowNumber: fixture.window.windowNumber)))
    }

    /// The text press targets `spy` saw.
    private func textPressTargets(_ spy: SpyEncoder) -> [EditorTextTarget] {
        spy.actions.compactMap { action -> EditorTextTarget? in
            guard case .editorText(let target, _, _, MOUSE_PRESS, _, _, _, _, _) = action else { return nil }
            return target
        }
    }

    @Test("Split labels focus their committed pane without dismissing Diagnostics or becoming text rows")
    func splitFileLabelFocusAndCollapse() throws {
        let spy = SpyEncoder()
        let fixture = try makeNativeSaturationFixture(encoder: spy)
        let dispatcher = fixture.dispatcher
        let view = fixture.view
        defer {
            fixture.window.orderOut(nil)
            fixture.window.contentView = nil
        }

        func identity(_ directory: String, focused: Bool, split: Bool = true) -> GUIFileIdentity {
            GUIFileIdentity(basename: "config.ex", directory: "services/\(directory)/src", qualifier: "\(directory)/src",
                           isFocused: focused, isModified: directory == "web", showsLabel: split)
        }
        func pane(_ id: UInt16, col: UInt16, file: GUIFileIdentity) throws -> GUIWindowContent {
            let width: UInt16 = file.showsLabel ? 24 : 49
            let firstRow: UInt16 = file.showsLabel ? 1 : 0
            let total = GUICellRect(row: 0, col: col, width: width, height: 8)
            let text = GUICellRect(row: firstRow, col: col, width: width, height: 8 - firstRow)
            var regions = [GUIHitRegion(kind: .text, rect: text, windowId: id)]
            if file.showsLabel {
                regions.append(GUIHitRegion(kind: .fileLabel, rect: GUICellRect(row: 0, col: col, width: width, height: 1), windowId: id))
            }
            let geometry = GUIPaneGeometry(
                windowId: id, totalRect: total, contentRect: text, textRect: text,
                gutterRect: GUICellRect(row: firstRow, col: col, width: 0, height: text.height),
                clipRect: text,
                viewport: GUIViewportSummary(top: 0, left: 0, rows: text.height, cols: width, totalLines: 1, visualRowOffset: 0, totalVisualRows: 1),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: regions
            )
            return try GUIWindowContent(
                windowId: id, fullRefresh: true, contentEpoch: 1, cursorVisible: false,
                cursorRow: 0, cursorCol: 0, cursorShape: .block,
                rows: [GUIVisualRow(kind: .normal, rowId: UInt64(id) * 10, bufLine: 0, contentHash: 1, text: "real text", spans: [])],
                selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
                paneGeometry: geometry, accessibilityGeneration: UInt64(id) + 100, fileIdentity: file
            )
        }
        func displayFrame(_ frame: UInt32) throws {
            let offset = fixture.completions.completions.count
            view.draw(view.bounds)
            try #require(fixture.completions.completions.count == offset + 1)
            fixture.completions.complete(offset)
            try #require(fixture.completions.completions.count == offset + 2)
            fixture.completions.complete(offset + 1)
            try #require(dispatcher.visibleEditorSnapshot?.frameSeq == frame)
        }
        func keyframe(_ frame: UInt32, panes: [GUIWindowContent], diagnostics: Wire.DiagnosticsDrawer = .hidden) {
            dispatcher.dispatch(.beginFrame(frameSeq: frame, baseFrameSeq: 0, generation: 1))
            dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
            for pane in panes {
                dispatcher.dispatch(.guiWindowContent(data: pane))
                dispatcher.dispatch(.guiTextPresentation(windowID: pane.windowId, presentationID: UInt64(frame)))
            }
            dispatcher.dispatch(.guiDiagnosticsDrawer(diagnostics))
            dispatcher.dispatch(.commitFrame(frameSeq: frame, seq: 0))
        }
        func click(_ point: NSPoint) throws {
            for kind: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(mouseEvent(type: kind, locationInWindow: view.convert(point, to: nil),
                                                    windowNumber: fixture.window.windowNumber))
                if kind == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
            }
        }
        func titleIsVisible() throws {
            let root = ContentView(gui: dispatcher.guiState, encoder: { nil }, editorGeometry: { .preview },
                                   chrome: .preview, onAgentChatVisibleChange: { _ in }) { Color.clear }
            _ = try root.inspect().find(viewWithAccessibilityIdentifier: "workspace-focused-file")
        }

        let api = identity("api", focused: true)
        let web = identity("web", focused: false)
        let diagnostics = Wire.DiagnosticsDrawer(
            offer: 71, focused: true, selectedID: 1, title: "Diagnostics",
            hints: [], empty: nil, replaceRows: true,
            rows: [.init(id: 1, severity: 1, message: "Unused variable", location: "1:1", producer: "test")]
        )
        keyframe(1, panes: [try pane(1, col: 0, file: api), try pane(2, col: 25, file: web)], diagnostics: diagnostics)
        try displayFrame(1)
        #expect(dispatcher.guiState.focusedFileIdentity == api)
        #expect(dispatcher.guiState.diagnosticsDrawerState.drawer == diagnostics)
        try titleIsVisible()

        let labelPoint = NSPoint(x: view.cellWidth * 27, y: view.cellHeight / 2)
        let documentPoint = NSPoint(x: labelPoint.x, y: labelPoint.y + view.cellHeight)
        let label = try #require(view.accessibilityHitTest(view.accessibilityScreenRect(
            for: CGRect(origin: labelPoint, size: .zero)
        ).origin) as? EditorFileLabelAccessibilityElement)
        #expect(label.accessibilityRole() == .button)
        #expect(label.accessibilityLabel() == "config.ex, services/web/src, unsaved changes")
        #expect(label.accessibilityValue() == nil)

        let move = try #require(mouseEvent(type: .mouseMoved, locationInWindow: view.convert(labelPoint, to: nil),
                                          windowNumber: fixture.window.windowNumber))
        view.mouseMoved(with: move)
        view.scrollWheel(with: preciseScrollEvent(window: fixture.window, locationInWindow: view.convert(labelPoint, to: nil),
                                                  deltaY: -2 * view.cellHeight, phase: .began))
        let beforeLabelClick = spy.actions.count
        try click(labelPoint)
        #expect(Array(spy.actions.dropFirst(beforeLabelClick)) == [.focusWindow(windowID: 2, generation: 102)])
        #expect(spy.mouseEventCalls.isEmpty)
        #expect(textPressTargets(spy).isEmpty)
        #expect(!spy.actions.contains { if case .scrollBatch = $0 { return true }; return false })

        // Focus-only A2 updates change the title and label state without replacing either document.
        let focusedWeb = identity("web", focused: true)
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        for (id, file) in [(UInt16(1), identity("api", focused: false)), (UInt16(2), focusedWeb)] {
            dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
                windowId: id, contentEpoch: 1, cursorVisible: false, cursorRow: 0, cursorCol: 0,
                cursorShape: .block, scrollLeft: 0, baseRowCount: 1, resultRowCount: 1, rowSplices: [],
                selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
                paneGeometry: nil, cursorline: nil, accessibilityGeneration: UInt64(id) + 100,
                fileIdentityUpdate: .set(file)
            )))
            dispatcher.dispatch(.guiTextPresentation(windowID: id, presentationID: 1))
        }
        dispatcher.dispatch(.guiDiagnosticsDrawer(Wire.DiagnosticsDrawer(
            offer: diagnostics.offer, focused: false, selectedID: diagnostics.selectedID,
            title: diagnostics.title, hints: [], empty: nil, replaceRows: false, rows: []
        )))
        #expect(dispatcher.guiState.focusedFileIdentity == api)
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(dispatcher.guiState.focusedFileIdentity == focusedWeb)
        #expect(label.accessibilityValue() == nil)
        try displayFrame(2)
        #expect(label.accessibilityValue() as? String == "Active pane")
        #expect(dispatcher.guiState.diagnosticsDrawerState.drawer.offer == diagnostics.offer)
        #expect(dispatcher.guiState.diagnosticsDrawerState.drawer.rows == diagnostics.rows)
        #expect(!dispatcher.guiState.diagnosticsDrawerState.drawer.focused)
        try click(documentPoint)
        #expect(textPressTargets(spy).map(\.rowID) == [20])

        let remaining = identity("web", focused: true, split: false)
        keyframe(3, panes: [try pane(2, col: 0, file: remaining)])
        try displayFrame(3)
        #expect(dispatcher.guiState.focusedFileIdentity == remaining)
        #expect(view.accessibilityChildren()?.contains { $0 is EditorFileLabelAccessibilityElement } == false)
        #expect(!label.accessibilityPerformPress())
        // The same physical point now addresses document row zero.
        view.mouseMoved(with: move)
        try click(labelPoint)
        #expect(textPressTargets(spy).map(\.rowID) == [20, 20])
        #expect(textPressTargets(spy).map(\.rowIndex) == [0, 0])
        #expect(spy.actions.filter { $0 == .focusWindow(windowID: 2, generation: 102) }.count == 1)

        keyframe(4, panes: [])
        #expect(dispatcher.guiState.focusedFileIdentity == nil)
        for semanticTitle in ["Home — Minga", "Agent — Minga"] {
            let chrome = WindowChrome(isFullScreen: false, trafficLightMidY: 20, title: semanticTitle,
                                      backgroundIsDark: true)
            let root = ContentView(gui: dispatcher.guiState, encoder: { nil }, editorGeometry: { .preview },
                                   chrome: chrome, onAgentChatVisibleChange: { _ in }) { Color.clear }
            _ = try root.inspect().find(text: semanticTitle)
            #expect((try? root.inspect().find(viewWithAccessibilityIdentifier: "workspace-focused-file")) == nil)
        }
    }

    @Test("The signature card wins native hit testing only over the part of a pane label it covers")
    func signatureCardOccludesOnlyCoveredPaneLabel() async throws {
        let gui = GUIState()
        let spy = SpyEncoder()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)
        let label = GUICellRect(row: 5, col: 0, width: 80, height: 1)
        let text = GUICellRect(row: 6, col: 0, width: 80, height: 7)
        let pane = GUIPaneGeometry(
            windowId: 2, totalRect: GUICellRect(row: label.row, col: 0, width: 80, height: 8),
            contentRect: text, textRect: text, gutterRect: GUICellRect(row: text.row, col: 0, width: 0, height: 7),
            clipRect: text,
            viewport: GUIViewportSummary(top: 0, left: 0, rows: 7, cols: 80, totalLines: 1, visualRowOffset: 0, totalVisualRows: 1),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
            hitRegions: [.init(kind: .fileLabel, rect: label, windowId: 2), .init(kind: .text, rect: text, windowId: 2)]
        )
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try GUIWindowContent(
            windowId: 2, fullRefresh: true, cursorVisible: false, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: [.init(kind: .normal, rowId: 20, bufLine: 0, contentHash: 1, text: "call(arg)", spans: [])],
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: pane, accessibilityGeneration: 102,
            fileIdentity: .init(basename: "config.ex", directory: "web", isFocused: false, showsLabel: true)
        )))
        dispatcher.dispatch(.guiTextPresentation(windowID: 2, presentationID: 1))
        dispatcher.dispatch(.guiSignatureHelp(
            visible: true, anchorRow: 3, anchorCol: 26, activeSignature: 0, activeParameter: 0,
            signatures: [.init(label: "call(arg)", documentation: "", parameters: [])]
        ))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let committed = try #require(dispatcher.committedEditorSnapshot)
        let root = ContentView(gui: gui, encoder: { spy }, editorGeometry: { EditorGeometry(editorNSView: editor) },
                               chrome: .preview, onAgentChatVisibleChange: { _ in }) {
            EditorView(editorNSView: editor)
        }
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        func shield(in root: NSView) -> SignatureCardPointerShield.PointerShield? {
            if let shield = root as? SignatureCardPointerShield.PointerShield { return shield }
            return root.subviews.lazy.compactMap { shield(in: $0) }.first
        }
        let presentedLabel = try #require(committed.surfaces.first?.fileLabel)
        let labelBounds = presentedLabel.rect(cellWidth: editor.cellWidth,
                                              rowPitch: editor.cellHeight * CGFloat(committed.frameState.lineSpacing))
        var shieldView: SignatureCardPointerShield.PointerShield?
        var cardInEditor = CGRect.null
        // Above/below placement is re-evaluated after the card reports its natural size.
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            if let current = shield(in: host) {
                shieldView = current
                cardInEditor = editor.convert(current.bounds, from: current)
                if !cardInEditor.intersection(labelBounds).isEmpty { break }
            }
            await Task.yield()
        }
        let card = try #require(shieldView)
        let visibleLabel = labelBounds.intersection(editor.bounds)
        let overlap = visibleLabel.intersection(cardInEditor)
        try #require(!overlap.isEmpty, "Signature card \(cardInEditor) must cover part of \(visibleLabel)")
        try #require(overlap.maxX < visibleLabel.maxX)
        dispatcher.promoteVisibleEditorSnapshot(committed)
        func hit(_ point: NSPoint) -> NSView? {
            host.hitTest(host.superview?.convert(point, from: nil) ?? point)
        }
        func click(_ point: NSPoint) throws {
            let recipient = try #require(hit(point))
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try #require(mouseEvent(type: type, locationInWindow: point, windowNumber: window.windowNumber))
                if type == .leftMouseDown { recipient.mouseDown(with: event) } else { recipient.mouseUp(with: event) }
            }
        }

        let covered = editor.convert(CGPoint(x: overlap.midX, y: overlap.midY), to: nil)
        let exposed = editor.convert(CGPoint(x: (overlap.maxX + visibleLabel.maxX) / 2, y: overlap.midY), to: nil)
        try #require(hit(covered) === card)
        try #require(hit(exposed) === editor)
        try #require(window.makeFirstResponder(editor))
        let beforeCovered = spy.actions.count
        try click(covered)
        #expect(window.firstResponder === editor)
        #expect(spy.actions.count == beforeCovered)

        try click(exposed)
        #expect(Array(spy.actions.dropFirst(beforeCovered)) == [.focusWindow(windowID: 2, generation: 102)])
    }

    @Test("a press during a fold's slide acts on the row the frame on screen drew under the pointer, then ends the slide", arguments: SlidePress.allCases)
    func pressDuringSlideActsOnTheDrawnRow(_ press: SlidePress) throws {
        let spy = SpyEncoder()
        let fixture = try makeNativeSaturationFixture(encoder: spy)
        defer {
            fixture.window.orderOut(nil)
            fixture.window.contentView = nil
        }
        // Lines 0 to 9, a fold over lines 10 to 16 that opens, lines 17 to 19, a closed fold over lines 20 to 24, then lines 25 to 34.
        let folds = FoldedResidentFixture(
            plan: Array(repeating: .line, count: 10) + [.fold(7)] + Array(repeating: .line, count: 3) + [.fold(5)]
                + Array(repeating: .line, count: 10),
            viewportRows: 20, gutterCols: 7
        )
        try putFoldSlideOnScreen(fixture, folds: folds, stillHidden: try #require(HiddenRowRanges(ranges: [(startRow: 21, rowCount: 4)])))

        // The slide's first frame still shows the fold closed: line 17 right under the header and the closed fold on line 20 at row 14,
        // where the committed layout has lines 11 and 14.
        let gutter = try folds.gutter(openHeaders: [10])
        let view = fixture.view
        switch press {
        case .text:
            try pressDuringSlide(fixture, x: view.cellWidth * 20, row: 11.5)
            let targets = textPressTargets(spy)
            #expect(targets.map(\.rowIndex) == [17], "the press hit \(targets)")
        case .foldMark:
            try pressDuringSlide(fixture, x: foldMarkCenterX(gutter, cellWidth: view.cellWidth), row: 14.5)
            let generation = fixture.dispatcher.visibleEditorSnapshot?.content(for: 1)?.accessibilityGeneration ?? 0
            #expect(spy.actions.contains(.foldToggleAtLine(windowID: 1, generation: generation, bufferLine: 20)), "\(spy.actions)")
        }
        #expect(view.foldTransition == nil, "the press ends the slide")
    }

    /// Where a gutter press during a fold's slide lands: a line number or a sign beside a row that has a line start, or a line number beside a virtual row.
    enum SlideGutterPress: String, CaseIterable, CustomTestStringConvertible {
        case lineNumber, sign, lineNumberOnVirtualRow

        var testDescription: String { rawValue }
    }

    @Test("a line number or sign press during a fold's slide lands at the start of the row drawn beside it, and on a virtual row sends nothing", arguments: SlideGutterPress.allCases)
    func gutterPressDuringSlideActsOnTheDrawnRow(_ press: SlideGutterPress) throws {
        let spy = SpyEncoder()
        let fixture = try makeNativeSaturationFixture(encoder: spy)
        defer {
            fixture.window.orderOut(nil)
            fixture.window.contentView = nil
        }
        // Lines 0 to 9, a fold over lines 10 to 16 that opens, line 17 with a virtual row after it, lines 18 and 19, a closed fold over lines 20 to 24 (store rows 21 to 25), then lines 25 to 34.
        let folds = FoldedResidentFixture(
            plan: Array(repeating: .line, count: 10) + [.fold(7), .line, .virtual, .line, .line, .fold(5)]
                + Array(repeating: .line, count: 10),
            viewportRows: 20, gutterCols: 7
        )
        try putFoldSlideOnScreen(fixture, folds: folds, stillHidden: try #require(HiddenRowRanges(ranges: [(startRow: 22, rowCount: 4)])))

        // The slide's first frame draws store rows 17, 18 (the virtual row) and 19 at rows 11 to 13, where the committed layout has lines 11 to 13.
        let view = fixture.view
        let gutterLeft = CoreTextMetalRenderer.gutterLeftMarginPt
        let lineNumberX = gutterLeft + view.cellWidth * 1.5
        let signX = gutterLeft + view.cellWidth * 4.5
        switch press {
        case .lineNumber:
            try pressDuringSlide(fixture, x: lineNumberX, row: 11.5)
            #expect(textPressTargets(spy) == [EditorTextTarget(windowID: 1, presentationID: 1, rowIndex: 17, rowID: 18, utf16Offset: 0)])
        case .sign:
            try pressDuringSlide(fixture, x: signX, row: 13.5)
            #expect(textPressTargets(spy) == [EditorTextTarget(windowID: 1, presentationID: 1, rowIndex: 19, rowID: 20, utf16Offset: 0)])
        case .lineNumberOnVirtualRow:
            try pressDuringSlide(fixture, x: lineNumberX, row: 12.5)
            #expect(textPressTargets(spy).isEmpty)
        }
        #expect(spy.mouseEventCalls.isEmpty, "a raw gutter press would land on the committed layout's row")
        #expect(view.foldTransition == nil, "the press ends the slide")
    }

    @Test("a fold header's capsule is the tinted span with its last ellipsis; a window fold's closer or a decoration fold's count follows it")
    func foldTailPartsReadTheCloserOrTheDecorationCount() throws {
        func span(_ start: UInt16, _ end: UInt16, fg: UInt32 = 0, bg: UInt32 = 0) -> GUIHighlightSpan {
            GUIHighlightSpan(startCol: start, endCol: end, fg: fg, bg: bg, attrs: 0, fontWeight: 0, fontId: 0)
        }
        // The line's own text holds an ellipsis on a tint; the capsule is the last one.
        let header = GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 1, bufLine: 0, contentHash: 1,
                                  text: "a = [\" ⋯ \"  ⋯  ]",
                                  spans: [span(6, 9, bg: 0x444444), span(11, 14, fg: 0xFFFFFF, bg: 0x333333), span(15, 16)])
        let capsule = try #require(CoreTextMetalRenderer.foldCapsuleSpan(of: header))
        #expect(capsule.startCol == 11)
        let tail = CoreTextMetalRenderer.foldTailParts(of: header, after: capsule)
        #expect(tail.closer == 15..<16)
        #expect(tail.count == nil, "a window fold draws no count")

        // A decoration fold's row starts with its capsule and ends with its count.
        let decoration = GUIVisualRow(kind: .foldStart(sourceLines: 7), rowId: 2, bufLine: 0, contentHash: 2,
                                      text: " ⋯  6 lines", spans: [span(0, 3, fg: 0xFFFFFF, bg: 0x333333), span(4, 11, fg: 0x999999)])
        let counted = CoreTextMetalRenderer.foldTailParts(of: decoration, after: try #require(CoreTextMetalRenderer.foldCapsuleSpan(of: decoration)))
        #expect(counted.closer == nil)
        #expect(counted.count == 4..<11)
    }

    @Test("a press at a row's start only places the cursor on a line's row or a fold header whose capsule follows its text")
    func rowStartPressPlacesCursorOnlyWhereALineStarts() {
        func row(_ kind: GUIVisualRow.Kind, capsuleStart: UInt16? = nil) -> GUIVisualRow {
            let spans = capsuleStart.map { start in
                // A decoration fold's row starts with its capsule and keeps a count; a window fold's row ends with its capsule.
                [GUIHighlightSpan(startCol: start, endCol: start + 3, fg: 0xFFFFFF, bg: 0x333333, attrs: 0, fontWeight: 0, fontId: 0)]
                    + (start == 0 ? [GUIHighlightSpan(startCol: 4, endCol: 11, fg: 0x999999, bg: 0, attrs: 0, fontWeight: 0, fontId: 0)] : [])
            } ?? []
            let text = capsuleStart == 0 ? " ⋯  6 lines" : "def f  ⋯ "
            return GUIVisualRow(kind: kind, rowId: 1, bufLine: 0, contentHash: 1, text: text, spans: spans)
        }
        #expect(EditorNSView.rowStartPressPlacesCursor(row(.normal)))
        #expect(EditorNSView.rowStartPressPlacesCursor(row(.foldStart(sourceLines: 1), capsuleStart: 6)))
        #expect(!EditorNSView.rowStartPressPlacesCursor(row(.foldStart(sourceLines: 1), capsuleStart: 0)), "the capsule would open the fold")
        #expect(!EditorNSView.rowStartPressPlacesCursor(row(.virtualLine)))
        #expect(!EditorNSView.rowStartPressPlacesCursor(row(.block)))
        #expect(!EditorNSView.rowStartPressPlacesCursor(row(.wrapContinuation)))
        #expect(!EditorNSView.rowStartPressPlacesCursor(nil))
    }

    @Test("draw reconciles a live trackpad prediction against its captured committed snapshot exactly once")
    @MainActor func liveTrackpadDrawUsesCapturedCommit() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: ClosureOutboundActionEncoder { _ in .accepted })
        let visible = try commitScrollFrame(dispatcher, frameSeq: 1, anchorTop: 10)
        dispatcher.promoteVisibleEditorSnapshot(visible)
        editorView.seedTrackpadReconciliationForTesting(windowId: 1, unconfirmedLines: 2, confirmedAnchorTop: 10, settling: false)

        let firstCommitted = try commitScrollFrame(dispatcher, frameSeq: 2, anchorTop: 11)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        let firstDraw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: firstCommitted)
        #expect(firstDraw.unconfirmedLines == 1)
        #expect(firstDraw.lastConfirmedAnchorTop == 11)
        #expect(firstDraw.presentation?.offset.y == firstDraw.cellHeight)

        let repeatedDraw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: firstCommitted)
        #expect(repeatedDraw.unconfirmedLines == 1)
        #expect(repeatedDraw.presentation?.offset.y == repeatedDraw.cellHeight)

        let secondCommitted = try commitScrollFrame(dispatcher, frameSeq: 3, anchorTop: 12)
        let secondDraw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: secondCommitted)
        #expect(secondDraw.unconfirmedLines == 0)
        #expect(secondDraw.presentation?.offset.y == 0)
    }

    @Test("draw reconciles gesture settle against the captured commit before deriving its offset")
    @MainActor func settleDrawUsesCapturedCommit() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: ClosureOutboundActionEncoder { _ in .accepted })
        let visible = try commitScrollFrame(dispatcher, frameSeq: 1, anchorTop: 10)
        dispatcher.promoteVisibleEditorSnapshot(visible)
        editorView.seedTrackpadReconciliationForTesting(windowId: 1, unconfirmedLines: 2, confirmedAnchorTop: 10, settling: true)

        let committed = try commitScrollFrame(dispatcher, frameSeq: 2, anchorTop: 11)
        let draw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: committed)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(draw.unconfirmedLines == 1)
        #expect(draw.presentation?.offset.y == draw.cellHeight)
    }

    @Test("an unwrapped resident offset survives folds spliced above its anchor and retires rows, not lines, on an echo")
    @MainActor func unwrappedResidentOffsetRebasesAcrossFolds() throws {
        let gui = GUIState()
        var resets = 0
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 10, guiState: gui,
            applicationEffectSink: { effect in
                if case .scrollPresentationReset = effect { resets += 1 }
            }
        )
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: ClosureOutboundActionEncoder { _ in .accepted })
        let plain = FoldedResidentFixture.plain
        let folded = FoldedResidentFixture(plan: Array(repeating: .line, count: 5) + [.fold(10)] + Array(repeating: .line, count: 35))
        func begin(_ frameSeq: UInt32) {
            dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: frameSeq - 1, generation: 1))
        }
        func commit(_ frameSeq: UInt32) throws -> CommittedEditorSnapshot {
            dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))
            let snapshot = try #require(dispatcher.committedEditorSnapshot)
            #expect(snapshot.frameSeq == frameSeq)
            return snapshot
        }
        /// An A2 delta from a store of `base` rows to `target`'s shape and hidden rows, anchored at `anchorTop`.
        func splice(_ frameSeq: UInt32, base: FoldedResidentFixture, to target: FoldedResidentFixture, anchorTop: UInt32,
                    _ splices: [GUIWindowRowSplice]) throws -> CommittedEditorSnapshot {
            let shape = try target.content(anchorTop: anchorTop)
            begin(frameSeq)
            dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
                windowId: 1, contentEpoch: 3, cursorVisible: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
                scrollLeft: 0, baseRowCount: UInt32(base.rows.count), resultRowCount: UInt32(target.rows.count),
                rowSplices: splices, selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
                lineAnnotations: [], paneGeometry: shape.paneGeometry, cursorline: nil, scrollPresentation: shape.scrollPresentation,
                hiddenRows: target.hiddenRows.isEmpty ? nil : target.hiddenRows
            )))
            return try commit(frameSeq)
        }
        /// The buffer line at the top the pending offset shows.
        func shownTopLine(_ snapshot: CommittedEditorSnapshot) -> UInt32? {
            let draw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: snapshot)
            guard let content = snapshot.content(for: 1) else { return nil }
            let rows = Int(((draw.presentation?.offset.y ?? 0) / draw.cellHeight).rounded())
            return content.row(atPresentationRow: rows)?.row.bufLine
        }

        begin(1)
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try plain.content(anchorTop: 30)))
        let start = try commit(1)
        dispatcher.promoteVisibleEditorSnapshot(start)
        editorView.seedTrackpadReconciliationForTesting(windowId: 1, unconfirmedLines: 3, confirmedAnchorTop: 30, settling: false)
        #expect(shownTopLine(start) == 33)

        // Lines 5 to 14 fold above the anchor: one row becomes the header, nine rows hide, the anchor moves from rank 30 to rank 21 and line 33 stays on top.
        let foldRow = GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 1_001, bufLine: 5, contentHash: 1_001, text: "fold 5", spans: [])
        let closed = try splice(2, base: plain, to: folded, anchorTop: 30, [
            GUIWindowRowSplice(startIndex: 5, deleteCount: 1, insertEntries: [.full(foldRow)])
        ])
        #expect(closed.content(for: 1)?.rowStore.count == 50)
        #expect(closed.content(for: 1)?.residentAnchorRank == 21)
        #expect(editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: closed).unconfirmedLines == 3)
        #expect(shownTopLine(closed) == 33)

        // A partial echo of two rows lands on line 32.
        let partial = try splice(3, base: folded, to: folded, anchorTop: 32, [])
        #expect(editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: partial).unconfirmedLines == 1)
        #expect(shownTopLine(partial) == 33)

        // The fold opens again above the anchor: line 33 stays on top.
        // Each step is typed on its own line: one nested expression here is too much for the type checker.
        // The header row becomes line 5's row again; the hidden rows were never removed.
        let lineRow = GUIVisualRow(kind: .normal, rowId: 2_005, bufLine: 5, contentHash: 2_005, text: "line 5", spans: [])
        let reopen = GUIWindowRowSplice(startIndex: 5, deleteCount: 1, insertEntries: [.full(lineRow)])
        let opened = try splice(4, base: folded, to: plain, anchorTop: 32, [reopen])
        #expect(opened.content(for: 1)?.residentAnchorRank == 32)
        #expect(editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: opened).unconfirmedLines == 1)
        #expect(shownTopLine(opened) == 33)
        #expect(resets == 0)
    }

    @Test("an unwrapped resident echo across a closed fold retires rows, not lines")
    @MainActor func unwrappedResidentEchoAcrossFoldRetiresRows() throws {
        let gui = GUIState()
        var resets = 0
        let dispatcher = CommandDispatcher(
            cols: 80, rows: 10, guiState: gui,
            applicationEffectSink: { effect in
                if case .scrollPresentationReset = effect { resets += 1 }
            }
        )
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: ClosureOutboundActionEncoder { _ in .accepted })
        func commit(_ frameSeq: UInt32, anchorTop: UInt32) throws -> CommittedEditorSnapshot {
            dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: frameSeq - 1, generation: 1))
            if frameSeq == 1 { dispatcher.dispatch(.guiTheme(slots: completeThemeSlots())) }
            dispatcher.dispatch(.guiWindowContent(data: try FoldedResidentFixture.middle.content(anchorTop: anchorTop)))
            dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))
            return try #require(dispatcher.committedEditorSnapshot)
        }
        let start = try commit(1, anchorTop: 8)
        dispatcher.promoteVisibleEditorSnapshot(start)
        editorView.seedTrackpadReconciliationForTesting(windowId: 1, unconfirmedLines: 5, confirmedAnchorTop: 8, settling: false)

        // A partial echo of three rows lands on line 31, rank 11: three rows, twenty-three lines.
        let partial = try commit(2, anchorTop: 31)
        #expect(partial.content(for: 1)?.residentAnchorRank == 11)
        let pending = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: partial)
        #expect(pending.unconfirmedLines == 2)
        #expect(pending.presentation?.offset.y == 2 * pending.cellHeight)

        // The rest of the echo lands on line 33, rank 13.
        let echoed = try commit(3, anchorTop: 33)
        let reconciled = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: echoed)
        #expect(reconciled.unconfirmedLines == 0)
        #expect((reconciled.presentation?.offset.y ?? 0) == 0)
        #expect(resets == 0)
    }

    @Test("a pending wheel offset is discarded when a fold closing in the same commit hides its anchor")
    @MainActor func unwrappedResidentEchoHiddenByFoldDiscardsPrediction() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 10, guiState: gui)
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: ClosureOutboundActionEncoder { _ in .accepted })
        let plain = FoldedResidentFixture.plain
        let folded = FoldedResidentFixture(plan: Array(repeating: .line, count: 18) + [.fold(13)] + Array(repeating: .line, count: 19))
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try plain.content(anchorTop: 20)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        let start = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorSnapshot(start)
        editorView.seedTrackpadReconciliationForTesting(windowId: 1, unconfirmedLines: 3, confirmedAnchorTop: 20, settling: false)

        // The BEAM applies the three rows (top line 23) and closes a fold over lines 18 to 30 in the same commit.
        // Line 23 is hidden then, so the committed anchor is the fold header's line.
        let shape = try folded.content(anchorTop: 18)
        let foldRow = GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 1_001, bufLine: 18, contentHash: 1_001, text: "fold 18", spans: [])
        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowRowsDelta(data: GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 3, cursorVisible: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0, baseRowCount: 50, resultRowCount: 50,
            rowSplices: [GUIWindowRowSplice(startIndex: 18, deleteCount: 1, insertEntries: [.full(foldRow)])],
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            lineAnnotations: [], paneGeometry: shape.paneGeometry, cursorline: nil, scrollPresentation: shape.scrollPresentation,
            hiddenRows: folded.hiddenRows
        )))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        let closed = try #require(dispatcher.committedEditorSnapshot)
        #expect(closed.frameSeq == 2)
        #expect(closed.content(for: 1)?.residentAnchorRank == 18)

        let draw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: closed)
        #expect(draw.unconfirmedLines == 0)
        #expect((draw.presentation?.offset.y ?? 0) == 0)
    }

    @Test("a plain resident echo still retires the rows it scrolled")
    @MainActor func plainResidentEchoRetiresRows() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 10, guiState: gui)
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: ClosureOutboundActionEncoder { _ in .accepted })
        func commit(_ frameSeq: UInt32, anchorTop: UInt32) throws -> CommittedEditorSnapshot {
            dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: frameSeq - 1, generation: 1))
            if frameSeq == 1 { dispatcher.dispatch(.guiTheme(slots: completeThemeSlots())) }
            dispatcher.dispatch(.guiWindowContent(data: try FoldedResidentFixture.plain.content(anchorTop: anchorTop)))
            dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))
            return try #require(dispatcher.committedEditorSnapshot)
        }
        let start = try commit(1, anchorTop: 20)
        dispatcher.promoteVisibleEditorSnapshot(start)
        editorView.seedTrackpadReconciliationForTesting(windowId: 1, unconfirmedLines: 3, confirmedAnchorTop: 20, settling: false)

        let partial = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: try commit(2, anchorTop: 22))
        #expect(partial.unconfirmedLines == 1)
        #expect(partial.presentation?.offset.y == partial.cellHeight)
        let echoed = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: try commit(3, anchorTop: 23))
        #expect(echoed.unconfirmedLines == 0)
        #expect((echoed.presentation?.offset.y ?? 0) == 0)
    }

    @Test("conformance geometry uses spaced rows in the production IME and hit-test path", arguments: [Float(1), Float(1.2), Float(2)])
    func conformanceSpacedInputGeometry(spacing: Float) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher,
                                          encoder: ClosureOutboundActionEncoder { _ in .accepted })
        let base = try nativeInteractionContent(anchorTop: 0)
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 1,
            cursorRow: 4, cursorCol: 3, cursorShape: .block,
            rows: base.rows, selection: nil, searchMatches: [],
            diagnosticUnderlines: [], documentHighlights: [], paneGeometry: base.paneGeometry)
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiLineSpacing(spacing: spacing))
        dispatcher.dispatch(.guiWindowContent(data: content))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))

        // No window is needed for the production NSTextInputClient cursor rect.
        let rect = editor.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let spacedHeight = editor.cellHeight * CGFloat(spacing)
        // CI mutation evidence accepts only these behavioral assertions, never renderer/setup failures.
        #expect(abs(rect.minY - 4 * spacedHeight) < 0.001, "[pixels3520.spacing.ime-row]")
        #expect(abs(rect.height - spacedHeight) < 0.001, "[pixels3520.spacing.ime-height]")

        // An unshown window supplies the screen conversion used by characterIndex;
        // it is neither ordered front nor granted Accessibility trust.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = editor
        let point = NSPoint(x: editor.cellWidth * 3.5, y: spacedHeight * 4.5)
        let screenPoint = window.convertPoint(toScreen: editor.convert(point, to: nil))
        #expect(editor.characterIndex(for: screenPoint) == 4 * 80 + 3, "[pixels3520.spacing.hit-test]")
        window.contentView = nil
    }

    /// #2816: a BEAM reconnect announces the grid an unchanged normal resize reports for the same
    /// geometry, line spacing, and gutter, and later resizes keep the configured spacing.
    @Test(
        "BEAM reconnect reports the same grid as a normal resize",
        arguments: [Float(1), Float(1.5)], [CGFloat(600), CGFloat(613.7)]
    )
    func reconnectReportsNormalResizeGrid(spacing: Float, height: CGFloat) throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        dispatcher.replaceConnection(with: 1)
        let firstConnection = SpyEncoder()
        let view = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: firstConnection)
        try commitSpacedGutterFrame(dispatcher, spacing: spacing)
        #expect(dispatcher.committedEditorSnapshot?.gutterCol == 5)

        // Fractional width: the gutter padding changes the column count at this width.
        let width: CGFloat = 803.5
        view.setFrameSize(NSSize(width: width + 40, height: height + 40))
        view.setFrameSize(NSSize(width: width, height: height))
        let normal = try #require(firstConnection.resizeCalls.last)
        let paddedCols = GridFit.colsThatFit(
            width: width, cellWidth: view.cellWidth, gutterPadding: CoreTextMetalRenderer.gutterPixelPaddingPt)
        #expect(normal.rows == GridFit.rowsThatFit(height: height, cellHeight: view.cellHeight, lineSpacing: spacing))
        #expect(normal.cols == paddedCols)
        #expect(paddedCols != GridFit.colsThatFit(width: width, cellWidth: view.cellWidth))

        // Production reconnect order from MingaApp's invalidate closure, then the new encoder's ready.
        dispatcher.replaceConnection(with: 2)
        view.invalidateConnection()
        let secondConnection = SpyEncoder()
        view.installConnectionEncoder(secondConnection)
        view.announceReadyIfLaidOut()

        let ready = try #require(secondConnection.readyCalls.first)
        #expect(secondConnection.readyCalls.count == 1)
        #expect(ready.cols == normal.cols)
        #expect(ready.rows == normal.rows)

        // A new BEAM that repeats the configured spacing does not re-fit the grid.
        try commitSpacedGutterFrame(dispatcher, spacing: spacing)
        view.lineSpacingChanged(spacing)
        #expect(secondConnection.resizeCalls.isEmpty)

        // A resize after reconnect still fits rows with the configured spacing.
        let resizedHeight = height + 97.3
        view.setFrameSize(NSSize(width: width, height: resizedHeight))
        let resized = try #require(secondConnection.resizeCalls.last)
        #expect(resized.rows == GridFit.rowsThatFit(
            height: resizedHeight, cellHeight: view.cellHeight, lineSpacing: spacing))
        #expect(resized.cols == paddedCols)
    }

    private func commitSpacedGutterFrame(_ dispatcher: CommandDispatcher, spacing: Float) throws {
        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiLineSpacing(spacing: spacing))
        dispatcher.dispatch(.guiGutterSeparator(col: 5, r: 0x33, g: 0x33, b: 0x33))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent()))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
    }

    @Test("conformance scroll publication consumes only the newly drawn echo")
    func conformanceScrollPublicationUsesCapturedCommit() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editor = try makeEditorNSView(gui: gui, dispatcher: dispatcher,
                                          encoder: ClosureOutboundActionEncoder { _ in .accepted })
        let initial = try commitScrollFrame(dispatcher, frameSeq: 1, anchorTop: 10)
        dispatcher.promoteVisibleEditorSnapshot(initial)
        editor.seedTrackpadReconciliationForTesting(
            windowId: 1, unconfirmedLines: 2, confirmedAnchorTop: 10, settling: false)
        let echo = try commitScrollFrame(dispatcher, frameSeq: 2, anchorTop: 11)
        // CI mutation evidence requires a marked captured-commit assertion and its evaluated expression.
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == initial.frameSeq, "[pixels3520.scroll.unpresented]")
        let draw = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: echo)
        #expect(draw.unconfirmedLines == 1, "[pixels3520.scroll.acknowledged-lines]")
        #expect(draw.lastConfirmedAnchorTop == 11, "[pixels3520.scroll.confirmed-anchor]")
        #expect(draw.presentation?.offset.y == draw.cellHeight, "[pixels3520.scroll.draw-offset]")
        dispatcher.promoteVisibleEditorPresentation(snapshot: echo, localTransform: draw.presentation)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == echo.frameSeq, "[pixels3520.scroll.published-echo]")
        let repeated = editor.prepareLocalScrollPresentationForTesting(committedSnapshot: echo)
        #expect(repeated.unconfirmedLines == 1, "[pixels3520.scroll.repeated-lines]")
        #expect(repeated.presentation?.offset.y == draw.cellHeight, "[pixels3520.scroll.repeated-offset]")
    }

    @Test("draw reconciles upward batched commits against the latest captured snapshot exactly once")
    @MainActor func upwardBatchedCommitsUseLatestCapturedCommit() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: ClosureOutboundActionEncoder { _ in .accepted })
        let visible = try commitScrollFrame(dispatcher, frameSeq: 1, anchorTop: 10)
        dispatcher.promoteVisibleEditorSnapshot(visible)
        editorView.seedTrackpadReconciliationForTesting(windowId: 1, unconfirmedLines: -3, confirmedAnchorTop: 10, settling: false)

        _ = try commitScrollFrame(dispatcher, frameSeq: 2, anchorTop: 9)
        let latestCommitted = try commitScrollFrame(dispatcher, frameSeq: 3, anchorTop: 8)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        let firstDraw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: latestCommitted)
        #expect(firstDraw.unconfirmedLines == -1)
        #expect(firstDraw.lastConfirmedAnchorTop == 8)
        #expect(firstDraw.presentation?.offset.y == -firstDraw.cellHeight)

        let repeatedDraw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: latestCommitted)
        #expect(repeatedDraw.unconfirmedLines == -1)
        #expect(repeatedDraw.presentation?.offset.y == -repeatedDraw.cellHeight)
    }

    @Test("draw advances thumb-drag reconciliation from its captured commit")
    @MainActor func thumbDragDrawUsesCapturedCommit() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: ClosureOutboundActionEncoder { _ in .accepted })
        let visible = try commitScrollFrame(dispatcher, frameSeq: 1, anchorTop: 10)
        dispatcher.promoteVisibleEditorSnapshot(visible)
        editorView.seedThumbDragReconciliationForTesting(windowId: 1, targetLine: 12, committedAnchorTop: 10)

        let firstCommitted = try commitScrollFrame(dispatcher, frameSeq: 2, anchorTop: 11)
        let firstDraw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: firstCommitted)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(firstDraw.presentation?.offset.y == firstDraw.cellHeight)
        let repeatedDraw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: firstCommitted)
        #expect(repeatedDraw.presentation?.offset.y == repeatedDraw.cellHeight)

        let secondCommitted = try commitScrollFrame(dispatcher, frameSeq: 3, anchorTop: 12)
        let secondDraw = editorView.prepareLocalScrollPresentationForTesting(committedSnapshot: secondCommitted)
        #expect(secondDraw.presentation == nil)
    }

    @Test("resolves the current encoder instead of retaining the startup value")
    func currentEncoder() {
        let first = ClosureOutboundActionEncoder { _ in .accepted }
        let second = ClosureOutboundActionEncoder { _ in .accepted }
        var current: OutboundActionEncoding? = first

        let view = ContentView(
            gui: GUIState(),
            encoder: { current },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            Color.clear
        }

        #expect(view.encoder === first)
        current = second
        #expect(view.encoder === second)
    }

    @Test("toolbar mounting and rendering use canonical display tabs over legacy tabs")
    func canonicalDisplayTabsMountToolbar() throws {
        let gui = GUIState()
        gui.tabBarState.update(activeIndex: 0, entries: [
            Wire.TabEntry(
                id: 1,
                groupId: 0,
                isActive: true,
                isDirty: false,
                isAgent: false,
                hasAttention: false,
                agentStatus: 0,
                isPinned: false,
                tintColorRGB: 0,
                icon: "",
                label: "legacy.ex"
            )
        ])
        gui.tabBarState.install(WorkspacePresentationSnapshot(
            version: 1,
            activeWorkspaceId: 7,
            mode: .agent,
            flags: [],
            workspaces: [Wire.WorkspaceEntry(
                id: 7,
                kind: 1,
                status: 0,
                flags: 0,
                colorR: 0x11,
                colorG: 0x22,
                colorB: 0x33,
                tabCount: 1,
                draftCount: 0,
                conflictCount: 0,
                runningBackgroundCount: 0,
                label: "Review",
                icon: "cpu"
            )],
            visibleTabs: [Wire.WorkspaceTabEntry(
                id: 42,
                workspaceId: 7,
                kind: 0,
                flags: 0,
                pathHash: 42,
                tintColorRGB: 0,
                icon: "",
                label: "canonical.ex",
                path: "/tmp/canonical.ex"
            )]
        ))
        gui.presentFocusedFile(GUIFileIdentity(basename: "canonical.ex", directory: "lib/minga", isFocused: true))
        let root = ContentView(
            gui: gui,
            encoder: { nil },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            Color.clear
        }

        let strings = try root.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        #expect(strings.contains("canonical.ex"))
        #expect(!strings.contains("legacy.ex"))
        #expect((try? root.inspect().find(viewWithAccessibilityIdentifier: "workspace-tabbar")) != nil)
        _ = try root.inspect().find(viewWithAccessibilityIdentifier: "workspace-focused-file")

        gui.tabBarState.install(WorkspacePresentationSnapshot(
            version: 1,
            activeWorkspaceId: 7,
            mode: .agent,
            flags: [],
            workspaces: [],
            visibleTabs: []
        ))
        let canonicalEmptyRoot = ContentView(
            gui: gui,
            encoder: { nil },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            Color.clear
        }
        let canonicalEmptyStrings = try canonicalEmptyRoot.inspect()
            .findAll(ViewType.Text.self)
            .compactMap { try? $0.string() }

        #expect(!canonicalEmptyStrings.contains("legacy.ex"))
        #expect((try? canonicalEmptyRoot.inspect().find(viewWithAccessibilityIdentifier: "workspace-tabbar")) == nil)

        let legacyOnlyGUI = GUIState()
        legacyOnlyGUI.tabBarState.update(activeIndex: 0, entries: [
            Wire.TabEntry(
                id: 9,
                groupId: 0,
                isActive: true,
                isDirty: false,
                isAgent: false,
                hasAttention: false,
                agentStatus: 0,
                isPinned: false,
                tintColorRGB: 0,
                icon: "",
                label: "fallback.ex"
            )
        ])
        let legacyOnlyRoot = ContentView(
            gui: legacyOnlyGUI,
            encoder: { nil },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            Color.clear
        }
        let legacyOnlyStrings = try legacyOnlyRoot.inspect()
            .findAll(ViewType.Text.self)
            .compactMap { try? $0.string() }

        #expect(legacyOnlyStrings.contains("fallback.ex"))
        #expect((try? legacyOnlyRoot.inspect().find(viewWithAccessibilityIdentifier: "workspace-tabbar")) != nil)
    }

    @Test(
        "mounted editor interactions use visible snapshot while newer commit is unpresented",
        .timeLimit(.minutes(1))
    )
    func mountedEditorInteractionsUseVisibleSnapshotWhileNewerCommitIsUnpresented() async throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "visible", foldLine: 101, contentEpoch: 1, totalLines: 100)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 101)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let root = ContentView(
            gui: gui,
            encoder: { spy },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            EditorView(editorNSView: editorView)
        }
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = frame
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        hostingView.layoutSubtreeIfNeeded()
        await Task.yield()

        let visibleSnapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: visibleSnapshot,
            localTransform: EditorLocalPresentationTransform(windowId: 1, offset: CGPoint(x: 0, y: editorView.cellHeight))
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "committed", foldLine: 201, contentEpoch: 2, totalLines: 300)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 201)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(dispatcher.committedEditorSnapshot?.frameSeq == 2)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)

        let visiblePane = try #require(editorView.accessibilityChildren()?.first as? EditorPaneAccessibilityElement)
        #expect((visiblePane.accessibilityValue() as? String)?.contains("visible row 1") == true)
        #expect((visiblePane.accessibilityValue() as? String)?.contains("committed row") == false)
        #expect(visiblePane.accessibilityInsertionPointLineNumber() == 0)
        let scrollY = editorView.bounds.height * 0.75
        // The resident logical range is 0...99 for the visible frame, not
        // 0...299 from the unpresented commit.
        #expect(editorView.scrollTrackTargetForTesting(y: scrollY) == 74)

        let textPoint = NSPoint(x: editorView.cellWidth * 12.2, y: editorView.cellHeight * 0.5)
        let textEvent = try #require(mouseEvent(
            type: .leftMouseDown,
            locationInWindow: editorView.convert(textPoint, to: nil),
            windowNumber: window.windowNumber
        ))
        editorView.mouseDown(with: textEvent)
        #expect(spy.mouseEventCalls.last?.row == 1)
        #expect(spy.mouseEventCalls.last?.col == 9)

        let dragPoint = NSPoint(x: editorView.cellWidth * 14.2, y: editorView.cellHeight * 2.5)
        let dragEvent = try #require(mouseEvent(
            type: .leftMouseDragged,
            locationInWindow: editorView.convert(dragPoint, to: nil),
            windowNumber: window.windowNumber
        ))
        editorView.mouseDragged(with: dragEvent)
        #expect(spy.mouseEventCalls.last?.eventType == MOUSE_DRAG)
        #expect(spy.mouseEventCalls.last?.row == 3)
        #expect(spy.mouseEventCalls.last?.col == 11)

        dispatcher.promoteVisibleEditorPresentation(snapshot: visibleSnapshot, localTransform: nil)
        let foldPoint = NSPoint(
            x: foldMarkCenterX(nativeFoldGutter(foldLine: 101), cellWidth: editorView.cellWidth),
            y: editorView.cellHeight * 0.5
        )
        let foldEvent = try #require(mouseEvent(
            type: .leftMouseDown,
            locationInWindow: editorView.convert(foldPoint, to: nil),
            windowNumber: window.windowNumber
        ))
        editorView.mouseDown(with: foldEvent)
        #expect(spy.actions.last == .foldToggleAtLine(windowID: 1, generation: visibleSnapshot.content(for: 1)?.accessibilityGeneration ?? 0, bufferLine: 101))

        let committedSnapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(snapshot: committedSnapshot, localTransform: nil)
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 2)
        let committedPane = try #require(editorView.accessibilityChildren()?.first as? EditorPaneAccessibilityElement)
        #expect((committedPane.accessibilityValue() as? String)?.contains("committed row 1") == true)
        editorView.mouseDown(with: textEvent)
        #expect(spy.mouseEventCalls.last?.row == 0)
        #expect(spy.mouseEventCalls.last?.col == 9)
    }

    @Test(
        "active-pane input IME and accessibility move only after visible promotion",
        .timeLimit(.minutes(1))
    )
    func activePaneGeometryMovesAtomicallyAtVisiblePromotion() async throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "pane A", foldLine: 10, contentEpoch: 1, windowId: 1, paneCol: 0, paneWidth: 40, cursorRow: 0)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 10, windowId: 1, paneCol: 0, paneWidth: 40)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))

        let root = ContentView(gui: gui, encoder: { spy }, editorGeometry: { .preview }, chrome: .preview, onAgentChatVisibleChange: { _ in }) {
            EditorView(editorNSView: editorView)
        }
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        hostingView.layoutSubtreeIfNeeded()
        await Task.yield()

        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        let localPoint = NSPoint(x: editorView.cellWidth * 45.2, y: editorView.cellHeight * 1.5)
        let windowPoint = editorView.convert(localPoint, to: nil)
        let screenPoint = window.convertPoint(toScreen: windowPoint)
        let imeA = editorView.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let characterA = editorView.characterIndex(for: screenPoint)
        let paneA = try #require(editorView.accessibilityChildren()?.first as? EditorPaneAccessibilityElement)
        let rangeA = paneA.accessibilitySelectedTextRange()
        #expect((paneA.accessibilityValue() as? String)?.contains("pane A row 0") == true)
        #expect(paneA.accessibilityInsertionPointLineNumber() == 0)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "pane B successor", foldLine: 20, contentEpoch: 2, windowId: 2, paneCol: 40, paneWidth: 40, cursorRow: 2, cursorCol: 4)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 20, windowId: 2, paneCol: 40, paneWidth: 40)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)
        #expect(editorView.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil) == imeA)
        #expect(editorView.characterIndex(for: screenPoint) == characterA)
        let stillPaneA = try #require(editorView.accessibilityChildren()?.first as? EditorPaneAccessibilityElement)
        #expect(stillPaneA === paneA)
        #expect(stillPaneA.accessibilitySelectedTextRange() == rangeA)
        #expect(stillPaneA.accessibilityInsertionPointLineNumber() == 0)
        #expect((stillPaneA.accessibilityValue() as? String)?.contains("pane A row 0") == true)

        let click = try #require(mouseEvent(type: .leftMouseDown, locationInWindow: windowPoint, windowNumber: window.windowNumber))
        editorView.mouseDown(with: click)
        let visibleClick = try #require(spy.mouseEventCalls.last)

        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))
        let imeB = editorView.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        #expect(imeB.minX > imeA.minX)
        #expect(editorView.characterIndex(for: screenPoint) != characterA)
        let paneB = try #require(editorView.accessibilityChildren()?.first as? EditorPaneAccessibilityElement)
        #expect(paneB !== paneA)
        #expect(paneA.accessibilityValue() == nil)
        #expect(paneB.accessibilitySelectedTextRange() != rangeA)
        #expect(paneB.accessibilityInsertionPointLineNumber() == 2)
        #expect((paneB.accessibilityValue() as? String)?.contains("pane B successor row 0") == true)
        editorView.mouseDown(with: click)
        let promotedClick = try #require(spy.mouseEventCalls.last)
        #expect(promotedClick.row != visibleClick.row || promotedClick.col != visibleClick.col)
    }

    @Test("composition commit is rejected after the active editor target changes")
    func compositionCommitCannotCrossEditorTargets() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(
            prefix: "original", foldLine: 10, contentEpoch: 1, windowId: 1
        )))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 10, windowId: 1)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        editorView.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(
            prefix: "replacement", foldLine: 20, contentEpoch: 2, windowId: 2
        )))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 20, windowId: 2)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))

        editorView.insertText(
            "仮名",
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        #expect(spy.keyPressCalls.isEmpty)
        #expect(editorView.hasMarkedText() == false)
    }

    @Test("editor group exposes stable pane text areas and preserves native focus semantics")
    @MainActor
    func editorPaneAccessibilityElements() async throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "left", foldLine: 10, contentEpoch: 1, windowId: 1, paneCol: 0, paneWidth: 40)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 10, windowId: 1, paneCol: 0, paneWidth: 40, isActive: true)))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "right", foldLine: 20, contentEpoch: 2, windowId: 2, paneCol: 40, paneWidth: 40)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 20, windowId: 2, paneCol: 40, paneWidth: 40, isActive: false)))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))

        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        editorView.frame = frame
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = editorView
        window.makeKeyAndOrderFront(nil)
        #expect(window.makeFirstResponder(nil))
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        #expect(editorView.accessibilityRole() == .group)
        #expect(editorView.accessibilityValue() == nil)
        let initialChildren = try #require(editorView.accessibilityChildren() as? [EditorPaneAccessibilityElement])
        #expect(initialChildren.count == 2)
        #expect(initialChildren.map { $0.accessibilityRole() } == [.textArea, .textArea])
        #expect(initialChildren.allSatisfy { $0.isAccessibilityEnabled() })
        #expect(initialChildren[0].accessibilityIdentifier() == "minga.editor.\(dispatcher.connectionID).1.1")
        #expect(initialChildren[1].accessibilityIdentifier() == "minga.editor.\(dispatcher.connectionID).2.2")
        #expect(initialChildren.compactMap { $0.accessibilityLabel() } == ["Editor pane 1", "Editor pane 2"])
        #expect(initialChildren[0].accessibilityFrame().maxX <= initialChildren[1].accessibilityFrame().minX)
        #expect((initialChildren[0].accessibilityValue() as? String)?.contains("left row 0") == true)
        #expect((initialChildren[1].accessibilityValue() as? String)?.contains("right row 0") == true)
        #expect(!initialChildren[0].isAccessibilityFocused())
        #expect(editorView.accessibilityFocusedUIElement == nil)
        let focusedElementSelector = NSSelectorFromString("accessibilityFocusedUIElement")
        #expect(editorView.responds(to: focusedElementSelector))
        #expect(editorView.perform(focusedElementSelector) == nil)

        #expect(window.makeFirstResponder(editorView))
        #expect(initialChildren[0].isAccessibilityFocused() == (NSApp.isActive && window.isKeyWindow))
        #expect(!initialChildren[1].isAccessibilityFocused())
        if NSApp.isActive && window.isKeyWindow {
            #expect(editorView.accessibilityFocusedUIElement as? EditorPaneAccessibilityElement === initialChildren[0])
            let selectorFocusedElement = editorView.perform(focusedElementSelector)?.takeUnretainedValue()
            #expect(selectorFocusedElement as? EditorPaneAccessibilityElement === initialChildren[0])

            let nativeTextField = NSTextField(frame: NSRect(x: 16, y: 16, width: 160, height: 24))
            editorView.addSubview(nativeTextField)
            #expect(window.makeFirstResponder(nativeTextField))
            _ = try #require(window.firstResponder as? NSTextView)
            #expect(editorView.accessibilityFocusedUIElement == nil)
            #expect(editorView.perform(focusedElementSelector) == nil)
            #expect(window.makeFirstResponder(editorView))
            nativeTextField.removeFromSuperview()
        } else {
            #expect(editorView.accessibilityFocusedUIElement == nil)
        }
        window.orderOut(nil)
        #expect(!initialChildren[0].isAccessibilityFocused())
        #expect(editorView.accessibilityFocusedUIElement == nil)
        let focusActionCount = spy.actions.count
        initialChildren[1].setAccessibilityFocused(true)
        await Task.yield()
        await Task.yield()
        #expect(window.isVisible)
        #expect(window.firstResponder === editorView)
        if NSApp.isActive && window.isKeyWindow {
            #expect(spy.actions.last == .focusWindow(windowID: 2, generation: 2))
        } else {
            #expect(spy.actions.count == focusActionCount)
        }
        #expect(!initialChildren[1].isAccessibilityFocused())

        let sameFrameChildren = try #require(editorView.accessibilityChildren() as? [EditorPaneAccessibilityElement])
        #expect(sameFrameChildren[0] === initialChildren[0])
        #expect(sameFrameChildren[1] === initialChildren[1])

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "left", foldLine: 10, contentEpoch: 1, windowId: 1, paneCol: 0, paneWidth: 40)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 10, windowId: 1, paneCol: 0, paneWidth: 40, isActive: false)))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "right", foldLine: 20, contentEpoch: 2, windowId: 2, paneCol: 40, paneWidth: 40)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 20, windowId: 2, paneCol: 40, paneWidth: 40, isActive: true)))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))

        let switchedChildren = try #require(editorView.accessibilityChildren() as? [EditorPaneAccessibilityElement])
        #expect(switchedChildren[0] === initialChildren[0])
        #expect(switchedChildren[1] === initialChildren[1])
        if NSApp.isActive && window.isKeyWindow {
            #expect(editorView.accessibilityFocusedUIElement as? EditorPaneAccessibilityElement === initialChildren[1])
        } else {
            #expect(editorView.accessibilityFocusedUIElement == nil)
        }

        dispatcher.dispatch(.beginFrame(frameSeq: 3, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeFoldInteractionContent(prefix: "replacement", foldLine: 30, contentEpoch: 3, windowId: 2, paneCol: 0, paneWidth: 80)))
        dispatcher.dispatch(.guiGutter(data: nativeFoldGutter(foldLine: 30, windowId: 2, paneCol: 0, paneWidth: 80, isActive: true)))
        dispatcher.dispatch(.commitFrame(frameSeq: 3, seq: 0))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))

        let replacement = try #require(editorView.accessibilityChildren()?.first as? EditorPaneAccessibilityElement)
        #expect(replacement !== initialChildren[1])
        #expect(replacement.isAccessibilityEnabled())
        #expect(replacement.accessibilityRole() == .textArea)
        #expect(replacement.accessibilityIdentifier() == "minga.editor.\(dispatcher.connectionID).2.3")
        #expect(!initialChildren[0].isAccessibilityEnabled())
        #expect(!initialChildren[1].isAccessibilityEnabled())
        #expect(initialChildren[1].accessibilityRole() == .textArea)
        #expect(initialChildren[1].accessibilityIdentifier() == "minga.editor.\(dispatcher.connectionID).2.2")
        #expect(initialChildren[1].accessibilityValue() == nil)
        if NSApp.isActive && window.isKeyWindow {
            #expect(editorView.accessibilityFocusedUIElement as? EditorPaneAccessibilityElement === replacement)
        } else {
            #expect(editorView.accessibilityFocusedUIElement == nil)
        }
        let actionCount = spy.actions.count
        initialChildren[1].setAccessibilityFocused(true)
        #expect(spy.actions.count == actionCount)

        editorView.invalidateConnection()
        #expect(!replacement.isAccessibilityEnabled())
        #expect(replacement.accessibilityValue() == nil)
        #expect(replacement.accessibilityIdentifier() == "minga.editor.\(dispatcher.connectionID).2.3")
        #expect(editorView.accessibilityFocusedUIElement == nil)
        window.contentView = nil
        #expect(editorView.accessibilityFocusedUIElement == nil)
    }

    @Test(
        "shell-only commit preserves mounted EditorNSView interaction ownership",
        .timeLimit(.minutes(1))
    )
    func focusedMountedPublicationPreservesEditorIdentity() async throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let spy = SpyEncoder()
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: spy)

        dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.guiWindowContent(data: try nativeInteractionContent()))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [Wire.TabEntry(
            id: 1,
            groupId: 0,
            isActive: true,
            isDirty: false,
            isAgent: false,
            hasAttention: false,
            agentStatus: 0,
            isPinned: false,
            tintColorRGB: 0,
            icon: "",
            label: "before.ex"
        )]))
        dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
        dispatcher.promoteVisibleEditorSnapshot(try #require(dispatcher.committedEditorSnapshot))

        let root = ContentView(
            gui: gui,
            encoder: { spy },
            editorGeometry: { .preview },
            chrome: .preview,
            onAgentChatVisibleChange: { _ in }
        ) {
            EditorView(editorNSView: editorView)
        }
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = frame
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        hostingView.layoutSubtreeIfNeeded()
        await Task.yield()

        #expect(editorView.window === window)
        #expect(editorView.bounds.width > 0)
        #expect(editorView.bounds.height > 0)
        #expect(window.makeFirstResponder(editorView))

        let localPoint = NSPoint(
            x: min(max(editorView.cellWidth * 8, 1), editorView.bounds.maxX - 1),
            y: min(max(editorView.cellHeight * 6, 1), editorView.bounds.maxY - 1)
        )
        let locationInWindow = editorView.convert(localPoint, to: nil)
        let hover = try #require(mouseEvent(
            type: .mouseMoved,
            locationInWindow: locationInWindow,
            windowNumber: window.windowNumber
        ))
        editorView.mouseMoved(with: hover)
        editorView.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        let scrollBegan = preciseScrollEvent(
            window: window,
            locationInWindow: locationInWindow,
            deltaY: -7,
            phase: .began
        )
        let scrollChanged = preciseScrollEvent(
            window: window,
            locationInWindow: locationInWindow,
            deltaY: -7,
            phase: .changed
        )
        #expect(scrollBegan.hasPreciseScrollingDeltas)
        #expect(scrollChanged.hasPreciseScrollingDeltas)
        #expect(scrollBegan.windowNumber == window.windowNumber)
        #expect(scrollBegan.locationInWindow == locationInWindow)
        editorView.scrollWheel(with: scrollBegan)
        editorView.scrollWheel(with: scrollChanged)

        let visibleContent = try #require(dispatcher.visibleEditorSnapshot?.surfaces.first?.content)
        let momentumEvents = [
            preciseScrollEvent(window: window, locationInWindow: locationInWindow, deltaY: -6, phase: [], momentumPhase: .began),
            preciseScrollEvent(window: window, locationInWindow: locationInWindow, deltaY: -5, phase: [], momentumPhase: .changed),
            preciseScrollEvent(window: window, locationInWindow: locationInWindow, deltaY: 0, phase: [], momentumPhase: .ended),
            preciseScrollEvent(window: window, locationInWindow: locationInWindow, deltaY: -4, phase: [], momentumPhase: .began),
            preciseScrollEvent(window: window, locationInWindow: locationInWindow, deltaY: -3, phase: [], momentumPhase: .changed),
            preciseScrollEvent(window: window, locationInWindow: locationInWindow, deltaY: -2, phase: .began),
        ]
        for event in momentumEvents { editorView.scrollWheel(with: event) }
        #expect(dispatcher.visibleEditorSnapshot?.surfaces.first?.content === visibleContent)

        let mouseDown = try #require(mouseEvent(
            type: .leftMouseDown,
            locationInWindow: locationInWindow,
            windowNumber: window.windowNumber
        ))
        let dragLocation = NSPoint(x: locationInWindow.x + 12, y: locationInWindow.y + 8)
        let mouseDrag = try #require(mouseEvent(
            type: .leftMouseDragged,
            locationInWindow: dragLocation,
            windowNumber: window.windowNumber
        ))
        editorView.mouseDown(with: mouseDown)
        editorView.mouseDragged(with: mouseDrag)

        let before = editorView.interactionSnapshot
        #expect(before.hasMarkedText)
        #expect(before.markedRange.location == 0)
        #expect(before.markedRange.length == 2)
        #expect(before.hoverRow >= 0)
        #expect(before.hoverCol >= 0)
        #expect(before.selectionDragActive)
        #expect(before.selectionDragStarted)
        #expect(before.scrollWindowId != nil)

        dispatcher.dispatch(.beginFrame(frameSeq: 2, baseFrameSeq: 1, generation: 1))
        dispatcher.dispatch(.guiTabBar(activeIndex: 0, tabs: [Wire.TabEntry(
            id: 2,
            groupId: 0,
            isActive: true,
            isDirty: false,
            isAgent: false,
            hasAttention: false,
            agentStatus: 0,
            isPinned: false,
            tintColorRGB: 0,
            icon: "",
            label: "after.ex"
        )]))
        dispatcher.dispatch(.commitFrame(frameSeq: 2, seq: 0))
        hostingView.layoutSubtreeIfNeeded()
        await Task.yield()

        let after = editorView.interactionSnapshot
        #expect(editorView.window === window)
        #expect(window.firstResponder === editorView)
        #expect(after.hasMarkedText == before.hasMarkedText)
        #expect(after.markedRange.location == before.markedRange.location)
        #expect(after.markedRange.length == before.markedRange.length)
        #expect(after.hoverRow == before.hoverRow)
        #expect(after.hoverCol == before.hoverCol)
        #expect(after.selectionDragActive == before.selectionDragActive)
        #expect(after.selectionDragStarted == before.selectionDragStarted)
        #expect(after.scrollWindowId == before.scrollWindowId)
        #expect(after.scrollOffset == before.scrollOffset)

        editorView.replaceConnection(encoder: SpyEncoder())
        let replaced = editorView.interactionSnapshot
        #expect(replaced.hasMarkedText == false)
        #expect(replaced.markedRange.location == NSNotFound)
        #expect(replaced.markedRange.length == 0)
        #expect(replaced.hoverRow == -1)
        #expect(replaced.hoverCol == -1)
        #expect(replaced.selectionDragActive == false)
        #expect(replaced.selectionDragStarted == false)
        #expect(replaced.scrollWindowId == nil)
        #expect(replaced.scrollOffset == .zero)
    }

    @Test("connection replacement consumes old mouse gesture tails and admits fresh gestures")
    func connectionReplacementGatesMouseGestureTails() throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let oldEncoder = SpyEncoder()
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: oldEncoder)
        editorView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let point = NSPoint(x: 20, y: 20)
        let leftDown = try #require(mouseEvent(type: .leftMouseDown, locationInWindow: point, windowNumber: 0))
        let leftDrag = try #require(mouseEvent(type: .leftMouseDragged, locationInWindow: point, windowNumber: 0))
        let leftUp = try #require(mouseEvent(type: .leftMouseUp, locationInWindow: point, windowNumber: 0))
        let middleDown = try #require(mouseEvent(type: .otherMouseDown, locationInWindow: point, windowNumber: 0))
        let middleUp = try #require(mouseEvent(type: .otherMouseUp, locationInWindow: point, windowNumber: 0))
        let rightDown = try #require(mouseEvent(type: .rightMouseDown, locationInWindow: point, windowNumber: 0))
        let rightUp = try #require(mouseEvent(type: .rightMouseUp, locationInWindow: point, windowNumber: 0))

        editorView.mouseDown(with: leftDown)
        editorView.otherMouseDown(with: middleDown)
        editorView.rightMouseDown(with: rightDown)

        let intermediateEncoder = SpyEncoder()
        editorView.replaceConnection(encoder: intermediateEncoder)
        #expect(editorView.interactionSnapshot.consumesLeftGestureTail)
        #expect(editorView.interactionSnapshot.consumesRightGestureTail)
        #expect(editorView.interactionSnapshot.consumesMiddleGestureTail)

        let replacementEncoder = SpyEncoder()
        editorView.replaceConnection(encoder: replacementEncoder)
        #expect(editorView.interactionSnapshot.consumesLeftGestureTail)
        #expect(editorView.interactionSnapshot.consumesRightGestureTail)
        #expect(editorView.interactionSnapshot.consumesMiddleGestureTail)

        editorView.mouseDragged(with: leftDrag)
        editorView.mouseUp(with: leftUp)
        editorView.rightMouseUp(with: rightUp)
        editorView.otherMouseUp(with: middleUp)
        #expect(intermediateEncoder.mouseEventCalls.isEmpty)
        #expect(intermediateEncoder.actions.isEmpty)
        #expect(replacementEncoder.mouseEventCalls.isEmpty)
        #expect(replacementEncoder.actions.isEmpty)

        editorView.mouseDown(with: leftDown)
        editorView.mouseUp(with: leftUp)
        editorView.otherMouseDown(with: middleDown)
        editorView.otherMouseUp(with: middleUp)
        editorView.rightMouseDown(with: rightDown)
        editorView.rightMouseUp(with: rightUp)

        #expect(replacementEncoder.mouseEventCalls.map(\.eventType) == [MOUSE_PRESS, MOUSE_RELEASE, MOUSE_PRESS, MOUSE_RELEASE, MOUSE_PRESS, MOUSE_RELEASE])
        #expect(replacementEncoder.mouseEventCalls.map(\.button) == [
            MOUSE_BUTTON_LEFT, MOUSE_BUTTON_LEFT, MOUSE_BUTTON_MIDDLE, MOUSE_BUTTON_MIDDLE,
            MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_RIGHT
        ])
        #expect(replacementEncoder.actions.count == 6)
    }

    @Test("replacement protocol connection accepts a lower keyframe from controlled pipes", .timeLimit(.minutes(1)))
    func productionReconnectAcceptsControlledPipeKeyframe() async throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        dispatcher.replaceConnection(with: 1)
        dispatcher.dispatch(.beginFrame(frameSeq: 90, baseFrameSeq: 0, generation: 40))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 90, seq: 0))
        #expect(dispatcher.lastCommittedFrameSeq == 90)

        let oldOutput = Pipe()
        let oldEncoder = try ProtocolEncoder(output: oldOutput.fileHandleForWriting)
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: oldEncoder)
        let replacementInput = Pipe()
        let replacementOutput = Pipe()
        var currentConnectionID: UInt64 = 1
        let results = AsyncStream.makeStream(of: FrameTransactionResult.self, bufferingPolicy: .bufferingNewest(1))
        dispatcher.onTransactionResult = { results.continuation.yield($0) }
        let rejections = AsyncStream.makeStream(of: OutboundInputRejection.self, bufferingPolicy: .bufferingNewest(1))
        defer { rejections.continuation.finish() }

        oldEncoder.disconnect(reason: .expectedTeardown)
        currentConnectionID = 2
        dispatcher.replaceConnection(with: 2)
        editorView.invalidateConnection()
        let connection = try ProtocolConnection(
            connectionID: 2,
            readHandle: replacementInput.fileHandleForReading,
            writeHandle: replacementOutput.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { $0 == currentConnectionID },
            consume: { event, deliveredConnectionID in
                switch event {
                case .frame(let frame):
                    dispatcher.dispatch(frame, connectionID: deliveredConnectionID)
                case .failure(let failure):
                    dispatcher.decodedFrameFailed(failure, connectionID: deliveredConnectionID)
                }
            },
            onTransportFailure: { _ in },
            onInputRejection: { rejections.continuation.yield($0) },
            onReaderDisconnect: { encoder, _ in
                encoder.disconnect(reason: .unexpectedPeerClosure)
            }
        )
        editorView.installConnectionEncoder(connection.encoder)
        connection.start()
        #expect(editorView.interactionSnapshot.inputEnabled)

        connection.encoder.send(.paste(String(repeating: "x", count: 65_536)))
        var rejectionIterator = rejections.stream.makeAsyncIterator()
        let rejection = await rejectionIterator.next()
        #expect(rejection == .pasteTooLarge(limitBytes: 65_535, attemptedBytes: 65_536))
        #expect(editorView.interactionSnapshot.inputEnabled)

        try replacementInput.fileHandleForWriting.write(contentsOf: framedKeyframe(generation: 1, frameSeq: 1))
        var iterator = results.stream.makeAsyncIterator()
        let result = await iterator.next()

        #expect(result == .applied(generation: 1, frameSeq: 1))
        #expect(dispatcher.lastCommittedGeneration == 1)
        #expect(dispatcher.lastCommittedFrameSeq == 1)
        #expect(dispatcher.pendingPresentationFrame()?.connectionID == 2)
        let replacementSnapshot = try #require(dispatcher.committedEditorSnapshot)
        dispatcher.promoteVisibleEditorPresentation(
            snapshot: replacementSnapshot,
            localTransform: nil,
            connectionID: 2
        )
        #expect(dispatcher.visibleEditorSnapshot?.frameSeq == 1)

        connection.stop()
        replacementInput.fileHandleForWriting.closeFile()
        replacementOutput.fileHandleForReading.closeFile()
    }

    @Test("failed replacement construction leaves retired delivery and application input disabled", .timeLimit(.minutes(1)))
    func failedReplacementConstructionStaysRetired() async throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        dispatcher.replaceConnection(with: 1)
        dispatcher.dispatch(.beginFrame(frameSeq: 90, baseFrameSeq: 0, generation: 40))
        dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
        dispatcher.dispatch(.commitFrame(frameSeq: 90, seq: 0))
        let oldSnapshot = try #require(dispatcher.committedEditorSnapshot)

        let oldInput = Pipe()
        let oldOutput = Pipe()
        let replacementInput = Pipe()
        let replacementOutput = Pipe()
        var currentConnectionID: UInt64 = 1
        var oldDeliveries = 0
        let oldConnection = try ProtocolConnection(
            connectionID: 1,
            readHandle: oldInput.fileHandleForReading,
            writeHandle: oldOutput.fileHandleForWriting,
            resourcePolicy: .default,
            isCurrent: { $0 == currentConnectionID },
            consume: { _, _ in oldDeliveries += 1 },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _ in }
        )
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: oldConnection.encoder)
        var activeEncoder: OutboundActionEncoding? = oldConnection.encoder
        var replacementDeliveries = 0
        var recoveryFailure: OutboundTransportInitializationError?
        oldConnection.start()
        try oldInput.fileHandleForWriting.write(contentsOf: framedKeyframe(generation: 40, frameSeq: 91))
        oldConnection.waitForBlockedReaderAdmissionForTesting()

        let replacement = ProtocolConnection.replacing(
            oldConnection,
            connectionID: 2,
            readHandle: replacementInput.fileHandleForReading,
            writeHandle: replacementOutput.fileHandleForWriting,
            resourcePolicy: .default,
            invalidate: {
                currentConnectionID = 2
                dispatcher.replaceConnection(with: 2)
                editorView.invalidateConnection()
                activeEncoder = nil
            },
            isCurrent: { $0 == currentConnectionID },
            consume: { _, _ in replacementDeliveries += 1 },
            onTransportFailure: { _ in },
            onInputRejection: { _ in },
            onReaderDisconnect: { _, _ in },
            onInitializationFailure: { recoveryFailure = $0 },
            encoderFactory: { _ in
                throw OutboundTransportInitializationError.nonBlockingSetupFailed(errorCode: EIO)
            }
        )

        #expect(replacement == nil)
        #expect(recoveryFailure == .nonBlockingSetupFailed(errorCode: EIO))
        #expect(oldConnection.isStoppedForTesting)
        #expect(oldConnection.acquireReaderAdmissionForTesting() == false)
        #expect(activeEncoder == nil)
        #expect(editorView.interactionSnapshot.inputEnabled == false)
        #expect(dispatcher.connectionID == 2)
        #expect(dispatcher.committedEditorSnapshot == nil)
        #expect(dispatcher.visibleEditorSnapshot == nil)
        dispatcher.promoteVisibleEditorPresentation(snapshot: oldSnapshot, localTransform: nil, connectionID: 1)
        #expect(dispatcher.visibleEditorSnapshot == nil)
        await Task.yield()
        #expect(oldDeliveries == 0)
        #expect(replacementDeliveries == 0)

        oldInput.fileHandleForWriting.closeFile()
        replacementInput.fileHandleForWriting.closeFile()
        oldOutput.fileHandleForReading.closeFile()
        replacementOutput.fileHandleForReading.closeFile()
    }

    @Test("SwiftUI editor updates preserve sidebar field-editor selection and IME composition")
    func swiftUIUpdatePreservesNativeSidebarEditing() async throws {
        let gui = GUIState()
        let dispatcher = CommandDispatcher(cols: 80, rows: 24, guiState: gui)
        let editorView = try makeEditorNSView(gui: gui, dispatcher: dispatcher, encoder: SpyEncoder())
        let root = VStack {
            Text(gui.tabBarState.tabs.first?.label ?? "no tab")
            EditorView(editorNSView: editorView)
        }
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let hostingView = NSHostingView(rootView: root)
        hostingView.frame = frame
        let sidebarField = NSTextField(frame: NSRect(x: 12, y: 20, width: 180, height: 24))
        let container = NSView(frame: frame)
        container.addSubview(hostingView)
        container.addSubview(sidebarField)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        hostingView.layoutSubtreeIfNeeded()
        await Task.yield()

        sidebarField.stringValue = "compose here"
        #expect(window.makeFirstResponder(sidebarField))
        let fieldEditor = try #require(window.firstResponder as? NSTextView)
        fieldEditor.setSelectedRange(NSRange(location: 2, length: 4))
        fieldEditor.setMarkedText(
            "かな",
            selectedRange: NSRange(location: 1, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let selectedRange = fieldEditor.selectedRange()
        let markedRange = fieldEditor.markedRange()

        gui.tabBarState.update(activeIndex: 0, entries: [Wire.TabEntry(
            id: 1,
            groupId: 0,
            isActive: true,
            isDirty: false,
            isAgent: false,
            hasAttention: false,
            agentStatus: 0,
            isPinned: false,
            tintColorRGB: 0,
            icon: "",
            label: "updated.ex"
        )])
        hostingView.layoutSubtreeIfNeeded()
        await Task.yield()
        await Task.yield()

        #expect(window.firstResponder === fieldEditor)
        #expect(fieldEditor.hasMarkedText())
        #expect(fieldEditor.selectedRange() == selectedRange)
        #expect(fieldEditor.markedRange() == markedRange)
    }

}
