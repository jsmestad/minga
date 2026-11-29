import AppKit
import Darwin
import Foundation
import Metal
import MingaProtocol
import MingaUI
import QuartzCore

private let residentRowCount = 65_536
private let viewportRows: UInt16 = 80
private let viewportCols: UInt16 = 160
private let warmupFrameCount = 9
private let measuredFrameCount = 240
private let transcriptWarmupFrameCount = 12
private let transcriptMeasuredFrameCount = 120
private let accessibilityWarmupCount = 200
private let accessibilityMeasuredCount = 1_000
private let capacityRecoveryCycleCount = 30

private struct AccessibilityPerformanceFixture: Codable {
    let caseName: String
    let paneCount: Int
    let residentRows: Int
    let sourceUTF8Bytes: Int
    let rowsVisitedPerQuery: Int
    let utf16UnitsVisitedPerQuery: Int
    let p50Ms: Double
    let p95Ms: Double
}

private struct AccessibilityPerformanceMeasurement: Codable {
    let fixture: String
    let warmupCount: Int
    let measuredCount: Int
    let environment: String
    let results: [AccessibilityPerformanceFixture]
}

private final class BenchmarkDrawable: NSObject, CAMetalDrawable {
    let texture: MTLTexture
    let layer = CAMetalLayer()
    let drawableID: Int = 1
    private(set) var presentedTime: CFTimeInterval = 0
    private var presentedHandler: MTLDrawablePresentedHandler?
    #if !MINGA_LEGACY_DRAWABLE_SCHEDULER
    @MainActor private var displayReceipt: NativeDisplayReceipt?

    @MainActor func observeDisplay(_ receive: @escaping NativeDisplayReceipt) { displayReceipt = receive }

    @MainActor func show() {
        presentedTime = CACurrentMediaTime()
        let receive = displayReceipt
        displayReceipt = nil
        receive?(presentedTime)
    }
    #endif

    init(texture: MTLTexture) { self.texture = texture }
    func present() {
        presentedTime = CACurrentMediaTime()
        let handler = presentedHandler
        presentedHandler = nil
        handler?(self)
    }
    func present(at presentationTime: CFTimeInterval) { present() }
    func present(afterMinimumDuration duration: CFTimeInterval) { present() }
    func addPresentedHandler(_ block: @escaping MTLDrawablePresentedHandler) { presentedHandler = block }
}

#if !MINGA_LEGACY_DRAWABLE_SCHEDULER
private func benchmarkDrawable(_ drawable: CAMetalDrawable) -> BenchmarkDrawable {
    guard let drawable = drawable as? BenchmarkDrawable else {
        preconditionFailure("expected a benchmark drawable")
    }
    return drawable
}

@MainActor
private func observeBenchmarkDisplay(_ drawable: CAMetalDrawable, _ receive: @escaping NativeDisplayReceipt) {
    benchmarkDrawable(drawable).observeDisplay(receive)
}
#endif

private struct CompletedFrame {
    let drawCPUMs: Double
    let gpuMs: Double
    let completionWallMs: Double
    let allocatedBytes: Int
    let allocationCount: Int
    let presented: Bool
}

@MainActor
private final class NativeBenchmarkProbe {
    private enum Phase {
        case idle
        case measuring(CheckedContinuation<CompletedFrame, Never>)
        case terminal(CheckedContinuation<CompletedFrame, Never>, presented: Bool)
    }

    private var phase = Phase.idle
    private var startedAt: ContinuousClock.Instant = .now
    private var drawCPUMs = 0.0
    private var gpuMs = 0.0
    private var completedGPUCommands = 0
    private var copyWallMs: Double?
    private var allocatedBytes = 0
    private var allocationCount = 0
    private(set) var inFlight = 0
    private(set) var maximumInFlight = 0

    func measure(_ submit: () -> Double) async -> CompletedFrame {
        await withCheckedContinuation { continuation in
            guard case .idle = phase else {
                preconditionFailure("cannot start a benchmark frame while another frame is pending")
            }
            startedAt = .now
            drawCPUMs = 0
            gpuMs = 0
            completedGPUCommands = 0
            copyWallMs = nil
            allocatedBytes = 0
            allocationCount = 0
            inFlight += 1
            maximumInFlight = max(maximumInFlight, inFlight)
            phase = .measuring(continuation)
            let submissionCPU = submit()
            drawCPUMs += submissionCPU
            finishSampleIfTerminal()
        }
    }

    func observeCopyPathGPU(_ milliseconds: Double) {
        gpuMs += milliseconds
        completedGPUCommands += 1
        // The serial fixture observes exactly the offscreen render, then the drawable copy.
        precondition(completedGPUCommands <= 2, "unexpected GPU command in the native copy path")
        if completedGPUCommands == 2 { copyWallMs = elapsedWallMs() }
    }

    func measureCompletion(_ callback: () -> Void) {
        let start = threadCPUTimeNanoseconds()
        callback()
        drawCPUMs += Double(threadCPUTimeNanoseconds() - start) / 1_000_000
        finishSampleIfTerminal()
    }

    func recordBufferAllocation(bytes: Int) {
        allocationCount += 1
        allocatedBytes += bytes
    }

    func recordTextureAllocation(_ descriptor: MTLTextureDescriptor) {
        allocationCount += 1
        allocatedBytes += descriptor.width * descriptor.height * 4
    }

    func finishPresented() { finish(presented: true) }

    func finishFailed() { finish(presented: false) }

    func requireSettledDisplayReceipt() {
        guard case .terminal = phase else {
            preconditionFailure("renderer did not settle the synthetic benchmark display receipt")
        }
    }

    private func finish(presented: Bool) {
        guard case .measuring(let continuation) = phase else { return }
        phase = .terminal(continuation, presented: presented)
    }

    private func elapsedWallMs() -> Double {
        let duration = startedAt.duration(to: .now)
        return Double(duration.components.seconds) * 1_000
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000
    }

    private func finishSampleIfTerminal() {
        guard case .terminal(let continuation, let presented) = phase else { return }
        precondition(!presented || copyWallMs != nil, "native interaction was accepted without a measured copy")
        phase = .idle
        inFlight -= 1
        let completionWallMs = copyWallMs ?? elapsedWallMs()
        continuation.resume(returning: CompletedFrame(
            drawCPUMs: drawCPUMs,
            gpuMs: gpuMs,
            completionWallMs: completionWallMs,
            allocatedBytes: allocatedBytes,
            allocationCount: allocationCount,
            presented: presented
        ))
    }
}

@MainActor
private final class ControlledCompletionQueue {
    typealias Completion = @MainActor @Sendable (Bool, Int) -> Void

    private var completions: [Completion] = []

    var count: Int { completions.count }

    func append(_ completion: @escaping Completion) { completions.append(completion) }

    func releaseOldestGeneration() {
        precondition(!completions.isEmpty, "controlled completion queue is empty")
        completions.removeFirst()(true, Int(MTLCommandBufferStatus.completed.rawValue))
        precondition(!completions.isEmpty, "render completion did not enqueue presentation completion")
        completions.removeLast()(true, Int(MTLCommandBufferStatus.completed.rawValue))
    }
}

private func threadCPUTimeNanoseconds() -> UInt64 {
    clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
}

private func percentile(_ samples: [Double], _ ratio: Double) -> Double {
    let sorted = samples.sorted()
    let index = min(max(Int((Double(sorted.count) * ratio).rounded(.up)) - 1, 0), sorted.count - 1)
    return sorted[index]
}

@MainActor
private func completeThemeSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
    CommandDispatcher.requiredThemeSlots.map { slot in (slot, slot, slot, slot) }
}

private func paneGeometry() -> GUIPaneGeometry {
    let gutterWidth: UInt16 = 6
    return GUIPaneGeometry(
        windowId: 1,
        totalRect: GUICellRect(row: 0, col: 0, width: viewportCols, height: viewportRows),
        contentRect: GUICellRect(row: 0, col: 0, width: viewportCols, height: viewportRows),
        textRect: GUICellRect(row: 0, col: gutterWidth, width: viewportCols - gutterWidth, height: viewportRows),
        gutterRect: GUICellRect(row: 0, col: 0, width: gutterWidth, height: viewportRows),
        clipRect: GUICellRect(row: 0, col: 0, width: viewportCols, height: viewportRows),
        viewport: GUIViewportSummary(
            top: 0, left: 0, rows: viewportRows, cols: viewportCols - gutterWidth,
            totalLines: UInt32(residentRowCount), visualRowOffset: 0,
            totalVisualRows: UInt32(residentRowCount)
        ),
        gutterMetrics: GUIGutterMetrics(lineNumberWidth: 5, signColWidth: 1),
        hitRegions: [GUIHitRegion(
            kind: .gutter,
            rect: GUICellRect(row: 0, col: 0, width: gutterWidth, height: viewportRows),
            windowId: 1
        )]
    )
}

private func residentContent(geometry: GUIPaneGeometry, rowCount: Int = residentRowCount) throws -> GUIWindowContent {
    var rows: [GUIVisualRow] = []
    rows.reserveCapacity(rowCount)
    for index in 0..<rowCount {
        rows.append(GUIVisualRow(
            kind: .normal,
            rowId: UInt64(index + 1),
            bufLine: UInt32(index),
            contentHash: UInt32(index + 1),
            text: "row \(index) let value = \(index)",
            spans: []
        ))
    }
    return try GUIWindowContent(
        windowId: 1,
        fullRefresh: true,
        contentEpoch: 1,
        cursorVisible: true,
        cursorRow: 20,
        cursorCol: 8,
        cursorShape: .block,
        rows: rows,
        selection: nil,
        searchMatches: [],
        diagnosticUnderlines: [],
        documentHighlights: [],
        paneGeometry: geometry,
        scrollPresentation: GUIScrollPresentation(
            windowId: 1,
            resetRequired: false,
            anchorTop: 0,
            anchorLeft: 0,
            anchorVisualRowOffset: 0,
            visibleStartLine: 0,
            visibleEndLine: UInt32(viewportRows),
            overscanStartLine: 0,
            overscanEndLine: UInt32(rowCount),
            contentEpoch: 1,
            layoutGeneration: 1,
            scrollSeq: 1
        ),
        accessibilityGeneration: 1,
        accessibilityCursor: GUIAccessibilityCursor(row: 20, utf16: 8)
    )
}

private func legalPayloadLongLineContent(geometry: GUIPaneGeometry) throws -> GUIWindowContent {
    let text = String(repeating: "x", count: FrameResourcePolicy.default.wire.payloadBytes - 4_096)
    return try GUIWindowContent(
        windowId: 1,
        fullRefresh: true,
        contentEpoch: 1,
        cursorVisible: true,
        cursorRow: 0,
        cursorCol: 0,
        cursorShape: .block,
        rows: [GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 1, text: text, spans: [])],
        selection: nil,
        searchMatches: [],
        diagnosticUnderlines: [],
        documentHighlights: [],
        paneGeometry: geometry,
        accessibilityCursor: GUIAccessibilityCursor(row: 0, utf16: 0)
    )
}

private func measureAccessibility(
    caseName: String,
    content: GUIWindowContent,
    geometry: GUIPaneGeometry,
    paneCount: Int,
    sourceUTF8Bytes: Int
) -> AccessibilityPerformanceFixture {
    let surface = PresentedWindowSurface(content: content, gutter: .none, paneGeometry: geometry, indentGuides: nil)
    var checksum = 0
    for _ in 0..<accessibilityWarmupCount {
        for paneIndex in 0..<paneCount {
            let projection = EditorAccessibilityProjection.build(surface: surface, connectionID: 1, isActivePane: paneIndex == 0, localTransform: nil, cellWidth: 8, cellHeight: 16)
            checksum &+= projection.value.utf16.count
            checksum &+= projection.insertionRange?.location ?? 0
        }
    }
    var samples: [Double] = []
    samples.reserveCapacity(accessibilityMeasuredCount)
    var rowsVisited = 0
    var utf16UnitsVisited = 0
    for _ in 0..<accessibilityMeasuredCount {
        let started = threadCPUTimeNanoseconds()
        for paneIndex in 0..<paneCount {
            let projection = EditorAccessibilityProjection.build(surface: surface, connectionID: 1, isActivePane: paneIndex == 0, localTransform: nil, cellWidth: 8, cellHeight: 16)
            checksum &+= projection.value.utf16.count
            checksum &+= projection.insertionRange?.location ?? 0
            checksum &+= Int(projection.localRect(for: projection.insertionRange ?? NSRange(location: 0, length: 0))?.width ?? 0)
            rowsVisited = projection.rowsVisited * paneCount
            utf16UnitsVisited = projection.utf16UnitsVisited * paneCount
        }
        samples.append(Double(threadCPUTimeNanoseconds() - started) / 1_000_000)
    }
    precondition(checksum > 0)
    return AccessibilityPerformanceFixture(
        caseName: caseName,
        paneCount: paneCount,
        residentRows: content.rowStore.count,
        sourceUTF8Bytes: sourceUTF8Bytes,
        rowsVisitedPerQuery: rowsVisited,
        utf16UnitsVisitedPerQuery: utf16UnitsVisited,
        p50Ms: percentile(samples, 0.50),
        p95Ms: percentile(samples, 0.95)
    )
}

private func accessibilityMeasurement() throws -> AccessibilityPerformanceMeasurement {
    let geometry = paneGeometry()
    let small = try residentContent(geometry: geometry, rowCount: 5_000)
    let large = try residentContent(geometry: geometry)
    let longLine = try legalPayloadLongLineContent(geometry: geometry)
    return AccessibilityPerformanceMeasurement(
        fixture: "accessibility-visible-pane-v1",
        warmupCount: accessibilityWarmupCount,
        measuredCount: accessibilityMeasuredCount,
        environment: "\(ProcessInfo.processInfo.operatingSystemVersionString); \(ProcessInfo.processInfo.processorCount) logical CPUs",
        results: [
            measureAccessibility(caseName: "resident-5000", content: small, geometry: geometry, paneCount: 1, sourceUTF8Bytes: 0),
            measureAccessibility(caseName: "resident-5000", content: small, geometry: geometry, paneCount: 4, sourceUTF8Bytes: 0),
            measureAccessibility(caseName: "resident-65536", content: large, geometry: geometry, paneCount: 1, sourceUTF8Bytes: 0),
            measureAccessibility(caseName: "resident-65536", content: large, geometry: geometry, paneCount: 4, sourceUTF8Bytes: 0),
            measureAccessibility(
                caseName: "legal-payload-long-line",
                content: longLine,
                geometry: geometry,
                paneCount: 1,
                sourceUTF8Bytes: FrameResourcePolicy.default.wire.payloadBytes - 4_096
            ),
        ]
    )
}

private func gutter(geometry: GUIPaneGeometry) -> Wire.WindowGutter {
    Wire.WindowGutter(
        windowId: 1,
        contentRow: geometry.contentRect.row,
        contentCol: geometry.contentRect.col,
        contentHeight: geometry.contentRect.height,
        isActive: true,
        contentWidth: geometry.contentRect.width,
        cursorLine: 20,
        lineNumberStyle: .hybrid,
        lineNumberWidth: 5,
        signColWidth: 1,
        entries: (0..<Int(viewportRows)).map { index in
            Wire.GutterEntry(
                bufLine: UInt32(index), displayType: .normal, signType: .none,
                foldEndLine: 0xFFFF_FFFF, signFg: 0, signText: ""
            )
        }
    )
}

@MainActor
private func commitKeyframe(
    dispatcher: CommandDispatcher,
    content: GUIWindowContent,
    gutter: Wire.WindowGutter
) {
    dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
    dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
    dispatcher.dispatch(.guiWindowContent(data: content))
    dispatcher.dispatch(.guiGutter(data: gutter))
    dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
}

@MainActor
private func measureFreezePublication(dispatcher: CommandDispatcher) -> [Double] {
    var samples: [Double] = []
    samples.reserveCapacity(measuredFrameCount)
    var priorFrameSeq: UInt32 = 1
    for index in 0..<measuredFrameCount {
        let frameSeq = priorFrameSeq + 1
        let start = threadCPUTimeNanoseconds()
        dispatcher.dispatch(.beginFrame(frameSeq: frameSeq, baseFrameSeq: priorFrameSeq, generation: 1))
        dispatcher.dispatch(.setCursorShape(index.isMultiple(of: 2) ? .block : .beam))
        dispatcher.dispatch(.commitFrame(frameSeq: frameSeq, seq: 0))
        samples.append(Double(threadCPUTimeNanoseconds() - start) / 1_000_000)
        priorFrameSeq = frameSeq
    }
    return samples
}

private struct TranscriptFixture {
    let name: String
    let messageCount: Int
    let textBytesPerMessage: Int
}

private func transcriptMessages(for fixture: TranscriptFixture) -> [Wire.ChatMessage] {
    guard fixture.messageCount > 0 else { return [] }
    let text = String(repeating: "x", count: fixture.textBytesPerMessage)
    let run = Wire.StyledTextRun(
        text: text, fgR: 1, fgG: 2, fgB: 3, bgR: 0, bgG: 0, bgB: 0,
        bold: false, italic: false, underline: false, code: true, linkURL: ""
    )
    let block = Wire.AgentMarkdownBlock(
        id: 1, kind: .paragraph, flags: 0, lines: [[run]], level: 0, indent: 0,
        ordered: false, ordinal: 0, height: 1, language: "swift", label: "",
        targetPath: "", capabilityFlags: 0
    )
    return (0..<fixture.messageCount).map { index in
        let id = UInt32(index + 1)
        switch index % 1_000 {
        case 0:
            return Wire.ChatMessage(beamId: id, content: .assistantMarkdown(blocks: [block]))
        case 1:
            return Wire.ChatMessage(beamId: id, content: .toolCall(
                name: "read_file", summary: "fixture", status: 1, isError: false,
                collapsed: false, autoApprovedScope: 0, durationMs: 1, result: text,
                previewKind: 1, previewLines: ["fixture.swift"]
            ))
        default:
            return Wire.ChatMessage(beamId: id, content: .user(text: text))
        }
    }
}

@MainActor
private func measureTranscriptAccounting(
    fixture: TranscriptFixture
) throws -> NativeTranscriptAccountingMeasurement {
    let guiState = GUIState()
    let dispatcher = CommandDispatcher(
        cols: viewportCols, rows: viewportRows, guiState: guiState,
        applicationEffectSink: { _ in }
    )
    dispatcher.dispatch(.beginFrame(frameSeq: 1, baseFrameSeq: 0, generation: 1))
    dispatcher.dispatch(.guiTheme(slots: completeThemeSlots()))
    dispatcher.dispatch(.guiAgentTranscript(
        mode: 0, epoch: 1, truncated: false, trimFront: 0, baseCount: 0,
        messages: transcriptMessages(for: fixture)
    ))
    dispatcher.dispatch(.commitFrame(frameSeq: 1, seq: 0))
    precondition(dispatcher.publicationCount == 1, "transcript benchmark seed must publish")

    let residentWeight = guiState.agentChatState.transcriptSnapshot.resourceWeight

    var samples: [Double] = []
    samples.reserveCapacity(transcriptMeasuredFrameCount)
    var frameSeq: UInt32 = 1
    var changedEntriesMeasured = 0
    var unchangedEntriesVisited = 0
    var retainedEntriesCopied = 0
    let retainedUTF8BytesCopied = 0
    var sequenceNodeAllocations = 0
    let totalFrames = transcriptWarmupFrameCount + transcriptMeasuredFrameCount
    for index in 0..<totalFrames {
        let nextFrameSeq = frameSeq + 1
        let start = threadCPUTimeNanoseconds()
        dispatcher.dispatch(.beginFrame(
            frameSeq: nextFrameSeq, baseFrameSeq: frameSeq, generation: 1
        ))
        if index.isMultiple(of: 2) {
            dispatcher.dispatch(.setCursorShape(index.isMultiple(of: 4) ? .block : .beam))
        } else {
            dispatcher.dispatch(.setTitle("transcript-accounting-\(index)"))
        }
        dispatcher.dispatch(.commitFrame(frameSeq: nextFrameSeq, seq: 0))
        let elapsed = Double(threadCPUTimeNanoseconds() - start) / 1_000_000
        frameSeq = nextFrameSeq

        #if MINGA_TRANSCRIPT_ACCOUNTING
        guard let counters = dispatcher.lastTranscriptAccountingCounters else {
            preconditionFailure("transcript benchmark frame did not publish accounting counters")
        }
        changedEntriesMeasured += counters.changedEntriesMeasured
        unchangedEntriesVisited += counters.unchangedEntriesVisited
        retainedEntriesCopied += counters.retainedEntriesCopied
        sequenceNodeAllocations += counters.sequenceNodesCreated
        #endif

        if index >= transcriptWarmupFrameCount { samples.append(elapsed) }
    }

    #if MINGA_TRANSCRIPT_ACCOUNTING
    let measuredChangedEntries: Int? = changedEntriesMeasured
    let measuredUnchangedVisits: Int? = unchangedEntriesVisited
    let measuredRetainedCopies: Int? = retainedEntriesCopied
    let measuredRetainedBytesCopied: Int? = retainedUTF8BytesCopied
    let measuredSequenceAllocations: Int? = sequenceNodeAllocations
    let compilerFlags = ["-O", "-DMINGA_SNAPSHOT_RENDERER", "-DMINGA_TRANSCRIPT_ACCOUNTING"]
    #else
    let measuredChangedEntries: Int? = nil
    let measuredUnchangedVisits: Int? = nil
    let measuredRetainedCopies: Int? = nil
    let measuredRetainedBytesCopied: Int? = nil
    let measuredSequenceAllocations: Int? = nil
    let compilerFlags = ["-O", "-DMINGA_SNAPSHOT_RENDERER"]
    #endif

    return NativeTranscriptAccountingMeasurement(
        fixture: fixture.name,
        messageCount: fixture.messageCount,
        ownedUTF8Bytes: residentWeight.ownedUTF8Bytes,
        stageCPUP50Ms: percentile(samples, 0.50),
        stageCPUP95Ms: percentile(samples, 0.95),
        stageCPUP99Ms: percentile(samples, 0.99),
        changedEntriesMeasured: measuredChangedEntries,
        unchangedEntriesVisited: measuredUnchangedVisits,
        retainedEntriesCopied: measuredRetainedCopies,
        retainedUTF8BytesCopied: measuredRetainedBytesCopied,
        sequenceNodeAllocations: measuredSequenceAllocations,
        measuredFrameCount: samples.count,
        compilerFlags: compilerFlags,
        revision: ProcessInfo.processInfo.environment["MINGA_BENCHMARK_REVISION"] ?? "unknown"
    )
}

@MainActor
private func makeFactories(probe: NativeBenchmarkProbe) -> NativeRenderFactories {
    var factories = NativeRenderFactories.production
    factories.makeBuffer = { device, length, options in
        probe.recordBufferAllocation(bytes: length)
        return device.makeBuffer(length: length, options: options)
    }
    factories.makeTexture = { device, descriptor in
        probe.recordTextureAllocation(descriptor)
        return device.makeTexture(descriptor: descriptor)
    }
    factories.observeCompletion = { commandBuffer, completion in
        commandBuffer.addCompletedHandler { @Sendable completed in
            let succeeded = completed.status == .completed
            let status = Int(completed.status.rawValue)
            let gpuMs = max(completed.gpuEndTime - completed.gpuStartTime, 0) * 1_000
            Task { @MainActor in
                probe.observeCopyPathGPU(gpuMs)
                probe.measureCompletion { completion(succeeded, status) }
            }
        }
    }
    #if MINGA_LEGACY_DRAWABLE_SCHEDULER
    factories.present = { drawable in
        drawable.present()
        #if !MINGA_SNAPSHOT_RENDERER
        probe.finishPresented()
        #endif
        probe.requireSettledDisplayReceipt()
    }
    #else
    factories.observeDisplay = observeBenchmarkDisplay
    factories.schedulePresentation = { command, drawable, completion in
        let drawable = benchmarkDrawable(drawable)
        let observe: @MainActor @Sendable (Bool, Int) -> Void = { success, status in
            probe.measureCompletion {
                completion(success, status)
                if success { drawable.show() }
                probe.requireSettledDisplayReceipt()
            }
        }
        command.addCompletedHandler { @Sendable finished in
            let success = finished.status == .completed
            let status = Int(finished.status.rawValue)
            Task { @MainActor in observe(success, status) }
        }
        command.commit()
    }
    #endif
    factories.reportFailure = { _ in
        probe.finishFailed()
    }
    return factories
}

@MainActor
@discardableResult
private func renderBenchmarkFixture(
    _ renderer: CoreTextMetalRenderer, snapshot: CommittedEditorSnapshot,
    fontManager: FontManager, drawable: BenchmarkDrawable, inputSeq: UInt32,
    cursorBlinkVisible: Bool = true, scrollOffset: SIMD2<Float> = .zero,
    probe: NativeBenchmarkProbe? = nil
) -> NativeRenderSubmissionOutcome {
    let size = CGSize(width: 1_920, height: 1_200)
    #if MINGA_LEGACY_DRAWABLE_SCHEDULER
    return renderer.render(snapshot: snapshot, fontManager: fontManager, cursorBlinkVisible: cursorBlinkVisible,
                           drawableProvider: { drawable }, viewportSize: size, contentScale: 1,
                           scrollOffset: scrollOffset, presentationWindowId: 1, presentationInputSeq: inputSeq,
                           onAttemptFinished: { probe?.finishFailed() },
                           onInteractionPresented: { _, _, _ in probe?.finishPresented() })
    #else
    return renderer.render(snapshot: snapshot, fontManager: fontManager, cursorBlinkVisible: cursorBlinkVisible,
                           acquireDrawable: { $0(drawable) }, viewportSize: size, contentScale: 1,
                           scrollOffset: scrollOffset, presentationWindowId: 1, presentationInputSeq: inputSeq,
                           onAttemptFinished: { _ in probe?.finishFailed() },
                           onInteractionPresented: { _, _, _ in probe?.finishPresented() })
    #endif
}

@MainActor
private func measureCapacityRecovery(
    refreshRateHz: Int,
    snapshot: CommittedEditorSnapshot,
    fontManager: FontManager,
    drawable: BenchmarkDrawable
) async -> NativeCapacityRecoveryMeasurement {
    let completionQueue = ControlledCompletionQueue()
    var factories = NativeRenderFactories.production
    factories.observeCompletion = { _, completion in completionQueue.append(completion) }
    #if MINGA_LEGACY_DRAWABLE_SCHEDULER
    factories.present = { _ in }
    #else
    factories.observeDisplay = observeBenchmarkDisplay
    var scheduledDrawable: BenchmarkDrawable?
    factories.schedulePresentation = { _, drawable, completion in
        precondition(scheduledDrawable == nil, "controlled capacity drawable already scheduled")
        scheduledDrawable = benchmarkDrawable(drawable)
        completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
    }
    #endif
    factories.reportFailure = { failure in
        preconditionFailure("controlled capacity recovery failed: \(failure)")
    }
    guard let renderer = CoreTextMetalRenderer(factories: factories) else {
        preconditionFailure("unable to initialize controlled capacity renderer")
    }
    renderer.setupRenderers(fontManager: fontManager)

    var pendingStartedAt: ContinuousClock.Instant?
    var waitSamples: [Double] = []
    var deferredCPUSamples: [Double] = []
    var retryScheduleCount = 0
    var submittedRetryCount = 0
    var capacityAvailable = false
    var maximumPendingRedrawCount = 0
    renderer.onPresentationCapacityAvailable = {
        guard let startedAt = pendingStartedAt else { return }
        let duration = startedAt.duration(to: .now)
        waitSamples.append(
            Double(duration.components.seconds) * 1_000
                + Double(duration.components.attoseconds) / 1_000_000_000_000_000
        )
        retryScheduleCount += 1
        capacityAvailable = true
    }

    func retireOldest() {
        #if !MINGA_LEGACY_DRAWABLE_SCHEDULER
        let attempts = renderer.inFlightPresentationCount
        let retries = retryScheduleCount
        #endif
        completionQueue.releaseOldestGeneration()
        #if !MINGA_LEGACY_DRAWABLE_SCHEDULER
        precondition(renderer.inFlightPresentationCount == attempts && retryScheduleCount == retries,
                     "scheduling freed a slot or retried before a display receipt")
        guard let drawable = scheduledDrawable else {
            preconditionFailure("successful copy did not schedule its drawable")
        }
        scheduledDrawable = nil
        drawable.show()
        precondition(renderer.inFlightPresentationCount == attempts - 1,
                     "display receipt did not release exactly one attempt")
        #endif
    }

    for sequence in 1...CoreTextMetalRenderer.nativeFrameSlotCount {
        let outcome = renderBenchmarkFixture(renderer, snapshot: snapshot, fontManager: fontManager,
                                             drawable: drawable, inputSeq: UInt32(sequence))
        precondition(outcome == .submitted, "controlled capacity setup did not fill a slot")
    }

    let completionDelay = Duration.nanoseconds(1_000_000_000 / Int64(refreshRateHz))
    for index in 0..<capacityRecoveryCycleCount {
        let cpuStart = threadCPUTimeNanoseconds()
        let outcome = renderBenchmarkFixture(renderer, snapshot: snapshot, fontManager: fontManager,
                                             drawable: drawable, inputSeq: UInt32(10_000 + index))
        deferredCPUSamples.append(Double(threadCPUTimeNanoseconds() - cpuStart) / 1_000_000)
        precondition(outcome == .deferredCapacity, "controlled capacity attempt did not defer")
        pendingStartedAt = .now
        maximumPendingRedrawCount = max(maximumPendingRedrawCount, 1)

        try? await Task.sleep(for: completionDelay)
        let retries = retryScheduleCount
        retireOldest()
        precondition(capacityAvailable && retryScheduleCount == retries + 1,
                     "capacity release did not schedule exactly one retry")
        await Task.yield()
        capacityAvailable = false

        let retryOutcome = renderBenchmarkFixture(renderer, snapshot: snapshot, fontManager: fontManager,
                                                  drawable: drawable, inputSeq: UInt32(20_000 + index))
        precondition(retryOutcome == .submitted, "scheduled capacity retry did not submit")
        submittedRetryCount += 1
        pendingStartedAt = nil
    }

    renderer.onPresentationCapacityAvailable = nil
    while renderer.inFlightPresentationCount > 0 {
        retireOldest()
    }
    precondition(completionQueue.count == 0, "controlled capacity completions did not drain")

    return NativeCapacityRecoveryMeasurement(
        refreshRateHz: refreshRateHz,
        slotMissCount: renderer.capacityDeferralCount,
        maximumPendingRedrawCount: maximumPendingRedrawCount,
        deferredAttemptCount: deferredCPUSamples.count,
        retryScheduleCount: retryScheduleCount,
        submittedRetryCount: submittedRetryCount,
        deferredAttemptCPUP50Ms: percentile(deferredCPUSamples, 0.50),
        deferredAttemptCPUP95Ms: percentile(deferredCPUSamples, 0.95),
        deferredAttemptCPUP99Ms: percentile(deferredCPUSamples, 0.99),
        mainActorWaitP50Ms: percentile(waitSamples, 0.50),
        mainActorWaitP95Ms: percentile(waitSamples, 0.95),
        mainActorWaitP99Ms: percentile(waitSamples, 0.99),
        revision: ProcessInfo.processInfo.environment["MINGA_BENCHMARK_REVISION"] ?? "unknown"
    )
}

@MainActor
private func renderFrame(
    renderer: CoreTextMetalRenderer,
    dispatcher: CommandDispatcher,
    guiState: GUIState,
    fontManager: FontManager,
    drawable: BenchmarkDrawable,
    probe: NativeBenchmarkProbe,
    index: Int
) async -> CompletedFrame {
    await probe.measure {
        let cpuStart = threadCPUTimeNanoseconds()
        #if MINGA_SNAPSHOT_RENDERER
        guard let snapshot = dispatcher.committedEditorSnapshot else {
            probe.finishFailed()
            return Double(threadCPUTimeNanoseconds() - cpuStart) / 1_000_000
        }
        renderBenchmarkFixture(renderer, snapshot: snapshot, fontManager: fontManager,
                               drawable: drawable, inputSeq: UInt32(index + 1),
                               cursorBlinkVisible: index.isMultiple(of: 2),
                               scrollOffset: SIMD2<Float>(0, Float(index % 4) * -0.25),
                               probe: probe)
        #else
        renderer.render(
            frameState: dispatcher.frameState,
            fontManager: fontManager,
            cursorBlinkVisible: index.isMultiple(of: 2),
            windowContents: guiState.windowContents,
            themeColors: guiState.themeColors,
            drawableProvider: { drawable },
            viewportSize: CGSize(width: 1_920, height: 1_200),
            contentScale: 1,
            scrollOffset: SIMD2<Float>(0, Float(index % 4) * -0.25),
            presentationWindowId: 1,
            presentationInputSeq: UInt32(index + 1)
        )
        #endif
        return Double(threadCPUTimeNanoseconds() - cpuStart) / 1_000_000
    }
}

@main
private struct NativeRenderPerformanceMain {
    @MainActor
    static func main() async throws {
        if CommandLine.arguments.count == 3,
           CommandLine.arguments[1] == "--resource-investigation-output" {
            try await runNativeResourceInvestigation(
                outputURL: URL(fileURLWithPath: CommandLine.arguments[2])
            )
            return
        }
        if CommandLine.arguments.count == 5,
           CommandLine.arguments[1] == "--frame-staging-replay" {
            try runFrameStagingReplay(
                capturePath: CommandLine.arguments[2],
                manifestPath: CommandLine.arguments[3],
                outputURL: URL(fileURLWithPath: CommandLine.arguments[4])
            )
            return
        }
        if CommandLine.arguments.count == 6,
           CommandLine.arguments[1] == "--protocol-decode-replay",
           let keyframeRepeats = Int(CommandLine.arguments[5]) {
            try runProtocolDecodeReplay(
                capturePath: CommandLine.arguments[2],
                manifestPath: CommandLine.arguments[3],
                outputURL: URL(fileURLWithPath: CommandLine.arguments[4]),
                keyframeRepeats: keyframeRepeats
            )
            return
        }
        if CommandLine.arguments.count == 6,
           CommandLine.arguments[1] == "--protocol-decode-loop",
           let seconds = Int(CommandLine.arguments[5]) {
            try runProtocolDecodeLoop(
                capturePath: CommandLine.arguments[2],
                manifestPath: CommandLine.arguments[3],
                category: CommandLine.arguments[4],
                seconds: seconds
            )
            return
        }
        if CommandLine.arguments.count == 8,
           CommandLine.arguments[1] == "--agent-transcript-view-replay",
           let residentMessages = Int(CommandLine.arguments[3]),
           let measuredFrames = Int(CommandLine.arguments[6]),
           let warmupFrames = Int(CommandLine.arguments[7]) {
            try runAgentTranscriptViewReplay(
                outputURL: URL(fileURLWithPath: CommandLine.arguments[2]),
                residentMessages: residentMessages,
                geometry: CommandLine.arguments[4],
                scenario: CommandLine.arguments[5],
                measuredFrames: measuredFrames,
                warmupFrames: warmupFrames
            )
            return
        }
        if CommandLine.arguments.count == 3,
           CommandLine.arguments[1] == "--accessibility-measurement-output" {
            let measurement = try accessibilityMeasurement()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(measurement)
            try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)
            print(String(decoding: data, as: UTF8.self))
            return
        }
        guard CommandLine.arguments.count == 3,
              CommandLine.arguments[1] == "--measurement-output" else {
            FileHandle.standardError.write(Data("usage: minga-native-render-performance (--measurement-output | --accessibility-measurement-output | --resource-investigation-output) OUTPUT.json | --frame-staging-replay CAPTURE.packets MANIFEST.json OUTPUT.json | --protocol-decode-replay CAPTURE.packets MANIFEST.json OUTPUT.json KEYFRAME_REPEATS | --protocol-decode-loop CAPTURE.packets MANIFEST.json CATEGORY SECONDS | --agent-transcript-view-replay OUTPUT.json MESSAGES (default|narrow) (file_change|stream) FRAMES WARMUP\n".utf8))
            exit(2)
        }
        guard MTLCreateSystemDefaultDevice() != nil else {
            FileHandle.standardError.write(Data("error: native render benchmark requires a Metal device\n".utf8))
            exit(2)
        }

        let geometry = paneGeometry()
        let content = try residentContent(geometry: geometry)
        let guiState = GUIState()
        let dispatcher = CommandDispatcher(
            cols: viewportCols, rows: viewportRows, guiState: guiState,
            applicationEffectSink: { _ in }
        )
        commitKeyframe(dispatcher: dispatcher, content: content, gutter: gutter(geometry: geometry))
        let freezeSamples = measureFreezePublication(dispatcher: dispatcher)
        let transcriptFixtures = [
            TranscriptFixture(name: "empty", messageCount: 0, textBytesPerMessage: 0),
            TranscriptFixture(name: "short-100", messageCount: 100, textBytesPerMessage: 200),
            TranscriptFixture(name: "medium-1000", messageCount: 1_000, textBytesPerMessage: 200),
            TranscriptFixture(name: "long-10000", messageCount: 10_000, textBytesPerMessage: 200),
            TranscriptFixture(name: "near-8mib-cap", messageCount: 8_192, textBytesPerMessage: 1_000),
        ]
        var transcriptAccounting: [NativeTranscriptAccountingMeasurement] = []
        for fixture in transcriptFixtures {
            transcriptAccounting.append(try measureTranscriptAccounting(fixture: fixture))
        }

        let probe = NativeBenchmarkProbe()
        guard let renderer = CoreTextMetalRenderer(factories: makeFactories(probe: probe)) else {
            FileHandle.standardError.write(Data("error: unable to initialize native renderer\n".utf8))
            exit(2)
        }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 1_920, height: 1_200, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let texture = renderer.device.makeTexture(descriptor: descriptor) else {
            FileHandle.standardError.write(Data("error: unable to allocate benchmark drawable\n".utf8))
            exit(2)
        }
        let drawable = BenchmarkDrawable(texture: texture)

        for index in 0..<warmupFrameCount {
            _ = await renderFrame(
                renderer: renderer, dispatcher: dispatcher, guiState: guiState,
                fontManager: fontManager, drawable: drawable, probe: probe, index: index
            )
        }

        var frames: [CompletedFrame] = []
        frames.reserveCapacity(measuredFrameCount)
        for index in 0..<measuredFrameCount {
            frames.append(await renderFrame(
                renderer: renderer, dispatcher: dispatcher, guiState: guiState,
                fontManager: fontManager, drawable: drawable, probe: probe,
                index: warmupFrameCount + index
            ))
        }

        let drawSamples = frames.map(\.drawCPUMs)
        let gpuSamples = frames.map(\.gpuMs)
        let completionWallSamples = frames.map(\.completionWallMs)
        guard let committedSnapshot = dispatcher.committedEditorSnapshot else {
            preconditionFailure("capacity recovery benchmark requires a committed snapshot")
        }
        var capacityRecovery: [NativeCapacityRecoveryMeasurement] = []
        for refreshRateHz in [60, 120] {
            capacityRecovery.append(await measureCapacityRecovery(
                refreshRateHz: refreshRateHz,
                snapshot: committedSnapshot,
                fontManager: fontManager,
                drawable: drawable
            ))
        }
        let measurement = NativeRenderPerformanceMeasurement(
            freezePublicationP50Ms: percentile(freezeSamples, 0.50),
            freezePublicationP95Ms: percentile(freezeSamples, 0.95),
            drawCPUP50Ms: percentile(drawSamples, 0.50),
            drawCPUP95Ms: percentile(drawSamples, 0.95),
            drawCPUP99Ms: percentile(drawSamples, 0.99),
            gpuP50Ms: percentile(gpuSamples, 0.50),
            gpuP95Ms: percentile(gpuSamples, 0.95),
            completionWallP50Ms: percentile(completionWallSamples, 0.50),
            completionWallP95Ms: percentile(completionWallSamples, 0.95),
            maximumAllocatedBytesPerFrame: frames.map(\.allocatedBytes).max() ?? 0,
            allocationCountAfterWarmup: frames.reduce(0) { $0 + $1.allocationCount },
            attemptedFrameCount: frames.count,
            copyCompletedFrameCount: frames.filter(\.presented).count,
            failedOrDiscardedFrameCount: frames.filter { !$0.presented }.count,
            maximumInFlightGenerations: probe.maximumInFlight,
            transcriptAccounting: transcriptAccounting,
            capacityRecovery: capacityRecovery
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(measurement)
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[2]), options: .atomic)
        print(String(decoding: data, as: UTF8.self))
        #if MINGA_SNAPSHOT_RENDERER
        let rendererPath = "snapshot"
        #else
        let rendererPath = "legacy-fragmented"
        #endif
        print("fixture=native-resident-cursor-local-scroll-v1 path=\(rendererPath) device=\(renderer.device.name) os=\(ProcessInfo.processInfo.operatingSystemVersionString) rows=\(residentRowCount) viewport=\(viewportCols)x\(viewportRows) warmup=\(warmupFrameCount) measured=\(measuredFrameCount)")

        let failures = NativeRenderPerformanceGate.absoluteFailures(measurement)
        for failure in failures {
            FileHandle.standardError.write(Data("error: \(failure)\n".utf8))
        }
        if !failures.isEmpty { exit(1) }
    }
}
