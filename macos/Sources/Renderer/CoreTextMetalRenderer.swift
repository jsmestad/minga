/// CoreText-based Metal renderer.
///
/// Renders the editor screen from FrameState metadata + WindowContentRenderer, replacing
/// the cell-grid instanced drawing. Each visible line is a pre-rendered
/// texture composited as a textured quad over background color fills.
///
/// Passes:
/// 1. Background fill: one colored quad per line (using run bg colors)
/// 2. Block cursor background (drawn before text so text shows on top)
/// 3. Line texture blit: one textured quad per line (CoreText-rendered text)
/// 4. Gutter gap fill: colored rect to cover gutter padding gap
/// 5. Gutter separator line
/// 6. Beam/underline cursor overlay (drawn after text)

import MingaUI
import Dispatch
import Metal
import QuartzCore
import AppKit
import os.log
import os.signpost
import MingaProtocol

private let rendererLog = Logger(subsystem: PortLogger.subsystem, category: "Renderer")

/// GPU quad instance for background fills and cursor (must match QuadInstance in CoreTextShaders.metal).
struct QuadGPU {
    var position: SIMD2<Float> = .zero
    var size: SIMD2<Float> = .zero
    var color: SIMD3<Float> = .zero
    var alpha: Float = 1.0
    var paint: UInt32 = QuadPaint.solid.rawValue
    var paintOffset: SIMD2<Float> = .zero
}

// Shared with QuadPaint in CoreTextShaders.metal.
private enum QuadPaint: UInt32 {
    case solid, wave, dots, errorSign, warningSign
}

/// GPU line instance for texture blitting (must match LineInstance in CoreTextShaders.metal).
struct LineGPU {
    var position: SIMD2<Float> = .zero
    var size: SIMD2<Float> = .zero
    var uvOrigin: SIMD2<Float> = .zero
    var uvSize: SIMD2<Float> = SIMD2<Float>(1, 1)
}

/// Uniforms for the CoreText renderer (must match CTUniforms in CoreTextShaders.metal).
struct CTUniformsGPU {
    var viewportSize: SIMD2<Float> = .zero
    var scrollOffset: SIMD2<Float> = .zero
}

/// Per-draw-call parameters for bg/cursor passes (must match BgParams in CoreTextShaders.metal).
struct BgParamsGPU {
    var cornerRadius: Float = 0.0
    var scale: Float = 1.0
}

/// Cursor geometry in device pixels for the current render frame.
struct RenderCursor: Equatable {
    let x: Float
    let y: Float
    let shape: CursorShape
    let windowId: UInt16?

    init(x: Float, y: Float, shape: CursorShape, windowId: UInt16? = nil) {
        self.x = x
        self.y = y
        self.shape = shape
        self.windowId = windowId
    }
}

/// One presented editor surface bundled with the bounded row preparation the
/// renderer computed for it in this frame.
///
/// This keeps the complete `PresentedWindowSurface` (content, gutter,
/// pane geometry, indent guides) travelling with its `prepared`/`slice`
/// products through metrics, atlas demand, content, gutter, indent-guide,
/// cursor, and scroll-indicator passes. No pass rejoins per-window state from
/// separate keyed collections after the transaction freeze.
struct PreparedPresentedSurface {
    let surface: PresentedWindowSurface
    let prepared: ResidentRenderPreparationResult
    let slice: RendererRowSlice
    let residentSemanticSlice: ResidentSemanticSlice?
    let residentSemanticRows: [PreparedResidentSemanticRow]

    init(surface: PresentedWindowSurface, prepared: ResidentRenderPreparationResult) {
        self.surface = surface
        self.prepared = prepared
        self.slice = RendererSignposts.rowSlice(for: prepared)
        self.residentSemanticSlice = surface.residentSemantics?.slice(prepared.range)
        self.residentSemanticRows = surface.residentSemantics.map { semantics in
            prepared.commands.map { command in
                PreparedResidentSemanticRow(
                    absoluteRow: command.rowIndex,
                    presentationRow: command.presentationRow,
                    guideLevel: semantics.guideLevel(at: Int(command.rowIndex)),
                    annotations: semantics.annotations(at: Int(command.rowIndex)),
                    diagnostics: semantics.diagnostics(at: Int(command.rowIndex))
                )
            }
        } ?? []
    }

    var content: GUIWindowContent { surface.content }
    var renderGutter: Wire.WindowGutter { surface.renderGutter }
    var paneGeometry: GUIPaneGeometry { surface.paneGeometry }
    var indentGuides: IndentGuideData? { surface.residentSemantics == nil ? surface.indentGuides : nil }
    var windowId: UInt16 { surface.windowId }
}

struct PreparedResidentSemanticRow: Sendable {
    let absoluteRow: UInt32
    let presentationRow: Int
    let guideLevel: UInt16?
    let annotations: [GUIResidentAnnotation]
    let diagnostics: [GUIResidentDiagnostic]
}

/// Selection ranges indexed by presentation row once per prepared surface and frame.
struct AccessibilitySelectionOverlay {
    /// Shares the decoded array when its ranges already follow presentation-row order.
    private let ranges: [GUIAccessibilityRange]
    /// Characterwise rows above this row extend to the right clip edge to show the selected newline.
    private let newlineEndRow: Int?
    private let color: SIMD3<Float>

    /// Linewise selection ranges are painted by the cell-geometry pass, not this overlay.
    /// A nil selection still paints its ranges.
    init(ranges: [GUIAccessibilityRange], selection: GUISelectionOverlay?, color: SIMD3<Float>) {
        if selection?.type == .line {
            self.ranges = []
        } else if zip(ranges, ranges.dropFirst()).allSatisfy({ $0.row <= $1.row }) {
            self.ranges = ranges
        } else {
            self.ranges = ranges.enumerated()
                .sorted { ($0.element.row, $0.offset) < ($1.element.row, $1.offset) }
                .map(\.element)
        }
        newlineEndRow = selection.flatMap { $0.type == .char ? Int($0.endRow) : nil }
        self.color = color
    }

    /// Appends one quad per range on `textRow`, in input order, clipped to the content rect.
    func appendQuads(
        for textRow: PresentedTextLayout.Row,
        y: Float, height: Float, scale: Float,
        clipLeft: Float, clipRight: Float, clipTop: Float, clipBottom: Float,
        to quads: inout [QuadGPU]
    ) {
        let row = textRow.presentationRow
        var index = firstIndex(atOrAfter: row)
        guard index < ranges.count, Int(ranges[index].row) == row,
              let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: y, height: height, top: clipTop, bottom: clipBottom) else { return }
        let includesNewline = newlineEndRow.map { row < $0 } ?? false
        while index < ranges.count, Int(ranges[index].row) == row {
            let range = ranges[index]
            index += 1
            let x = max(Float(textRow.x(at: range.startUTF16)) * scale, clipLeft)
            let right = includesNewline ? clipRight : min(Float(textRow.x(at: range.endUTF16)) * scale, clipRight)
            guard right > x else { continue }
            var quad = QuadGPU()
            quad.position = SIMD2<Float>(x, clipped.y)
            quad.size = SIMD2<Float>(right - x, clipped.height)
            quad.color = color
            quad.alpha = 1
            quads.append(quad)
        }
    }

    private func firstIndex(atOrAfter row: Int) -> Int {
        var low = 0
        var high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if Int(ranges[mid].row) < row {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }
}

private struct PreparedResidentGuideRow {
    let presentationRow: Int
    let level: UInt16
}

private struct PreparedIndentGuidePresentation {
    let windowId: UInt16
    let tabWidth: UInt8
    let activeGuideCol: UInt16
    let guideCols: [UInt16]
    /// `nil` preserves the legacy full-height guide form. Resident semantics always provides bounded rows.
    let rows: [PreparedResidentGuideRow]?
}

private extension PreparedPresentedSurface {
    var presentedIndentGuides: PreparedIndentGuidePresentation? {
        if let semantics = surface.residentSemantics {
            guard !semantics.guideCols.isEmpty else { return nil }
            return PreparedIndentGuidePresentation(
                windowId: windowId,
                tabWidth: semantics.tabWidth,
                activeGuideCol: semantics.activeGuideCol,
                guideCols: semantics.guideCols,
                rows: residentSemanticRows.compactMap { row in
                    row.guideLevel.map {
                        PreparedResidentGuideRow(presentationRow: row.presentationRow, level: $0)
                    }
                }
            )
        }
        guard let guides = surface.indentGuides, !guides.guideCols.isEmpty else { return nil }
        return PreparedIndentGuidePresentation(
            windowId: windowId,
            tabWidth: guides.tabWidth,
            activeGuideCol: guides.activeGuideCol,
            guideCols: guides.guideCols,
            rows: guides.lineIndentLevels.isEmpty ? nil : guides.lineIndentLevels.enumerated().map {
                PreparedResidentGuideRow(presentationRow: $0.offset, level: UInt16($0.element))
            }
        )
    }
}

/// Default background clear color (dark gray matching the default bg).
/// Linear equivalents of sRGB (0.12, 0.12, 0.14).
private let ctBgClearColorDefault = MTLClearColor(red: 0.01298, green: 0.01298, blue: 0.01681, alpha: 1.0)

struct NativeActiveResourceSnapshot: Equatable {
    let atlas: ObjectIdentifier?
    let allocator: SlotAllocator?
    let texture: ObjectIdentifier?
    let windowRenderer: ObjectIdentifier?
    let rasterizer: ObjectIdentifier?
    let lineBuffer: ObjectIdentifier?
    let quadBuffers: [ObjectIdentifier]
    let completedGeneration: UInt64
}

typealias NativeDrawableReply = @MainActor @Sendable (CAMetalDrawable?) -> Void
typealias NativeDrawableRequest = @MainActor @Sendable (@escaping NativeDrawableReply) -> Void

/// Only the Metal drawable pool's acquisition operation crosses the queue boundary.
private struct NativeDrawablePool: @unchecked Sendable {
    private let layer: CAMetalLayer

    init(_ layer: CAMetalLayer) { self.layer = layer }

    func nextDrawable() -> CAMetalDrawable? { layer.nextDrawable() }
}

/// Renders the editor using CoreText line textures instead of cell-grid instanced drawing.
///
/// `@MainActor` because it accesses `FontManager` (main-actor-isolated)
/// in the render path, and all callers are on the main thread already.
@MainActor
final class CoreTextMetalRenderer {
    /// Left margin before the gutter (breathing room from the window edge).
    static let gutterLeftMarginPt: CGFloat = 6.0
    /// Right gap between gutter and content (separator breathing room).
    static let gutterRightGapPt: CGFloat = 14.0
    /// Total gutter pixel padding in points (left margin + right separator gap).
    /// Subtracted from the view width when computing cols for the BEAM so
    /// `content_w` accurately reflects the visible content area.
    static let gutterPixelPaddingPt: CGFloat = gutterLeftMarginPt + gutterRightGapPt

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let drawableQueue = DispatchQueue(label: "minga.native-drawable", qos: .userInteractive)
    private let resourcePolicy: FrameResourcePolicy.NativeRendererLimits
    private let factories: NativeRenderFactories
    private var presentationGeneration = NativePresentationGeneration()
    /// Advances whenever font/scale-dependent renderer resources are rebuilt.
    private var configurationEpoch: UInt64 = 0
    /// Most recent renderer-local presentation failure. Semantic publication is unaffected.
    private(set) var lastNativePresentationFailure: NativePresentationFailure?
    /// Domain-frame presentation telemetry owned by the GUI state.
    weak var presentationMetrics: GUIFramePresentationMetrics?
    /// Correctness callback for an exact committed frame that failed before the Metal completion boundary.
    var onNativePresentationFailure: ((GUICommittedFrame, NativeOperationResult.Outcome) -> Void)?
    /// Notifies the view asynchronously when saturation clears and a deferred redraw may retry.
    var onPresentationCapacityAvailable: (@MainActor () -> Void)?
    /// Number of nonblocking submissions deferred because all native slots were occupied.
    private(set) var capacityDeferralCount = 0
    /// Generation of the last GPU-completed presentation whose candidate resources were promoted.
    private(set) var lastCompletedPresentationGeneration: UInt64 = 0
    private var lastDisplayedInteractionGeneration: UInt64 = 0
    private enum DisplayReceipt {
        case reported(CFTimeInterval)
        case expired
        case invalidated
    }

    private struct DisplayReceiptWait {
        enum State {
            case scheduling(CFTimeInterval?)
            case waiting(DispatchTime)
        }

        var state: State = .scheduling(nil)
        let settle: @MainActor (DisplayReceipt) -> Void
    }

    // Match Metal's bounded drawable acquisition wait. This deadline retires an attempt, never accepts a display.
    private static let displayReceiptTimeout: DispatchTimeInterval = .seconds(1)
    private var displayReceipts: [UInt64: DisplayReceiptWait] = [:]
    private var nextDisplayReceiptDeadline: DispatchTime?
    static var diagnosticDisplayWaiting: ((UInt64) -> Void)?
    private lazy var displayReceiptTimer: any DispatchSourceTimer = {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.expireDisplayReceipts(at: .now())
            }
        }
        timer.activate()
        return timer
    }()
    private let bgPipeline: MTLRenderPipelineState
    private let linePipeline: MTLRenderPipelineState

    /// Dynamic clear color, updated when the theme's default bg changes.
    private var clearColor: MTLClearColor
    /// Cached defaultBg value to detect changes.
    private var cachedDefaultBg: UInt32 = 0

    /// Cursor color derived from the system accent color (sRGB components).
    /// Updated when the system appearance changes (user picks a new accent
    /// in System Settings). Note: these are sRGB values, not linear. The
    /// `.bgra8Unorm_srgb` framebuffer handles the sRGB→linear conversion
    /// for blending, so passing sRGB here is correct for visual accuracy.
    private(set) var cursorColor: SIMD3<Float>

    /// Whether the cursor is currently gliding toward a new renderer-side target.
    private(set) var cursorAnimating: Bool = false

    /// Incremented each time a new cursor animation starts so the view can keep blink visible during movement.
    private(set) var cursorAnimationGeneration: UInt64 = 0

    /// Effective cursor animation setting after combining user config and Reduce Motion.
    private(set) var cursorAnimateEnabled: Bool = true

    /// User-configured cursor animation preference received from the BEAM.
    private var cursorAnimateConfigEnabled: Bool = true

    /// System accessibility Reduce Motion state, which always disables cursor animation.
    private var cursorAnimationReduceMotionDisabled: Bool = false

    private var hasCursorAnimationPosition: Bool = false
    private var currentCursorX: Float = 0
    private var currentCursorY: Float = 0
    private var startCursorX: Float = 0
    private var startCursorY: Float = 0
    private var targetCursorX: Float = 0
    private var cursorAnimationScrollX: Float = 0
    private var targetCursorY: Float = 0
    private var targetCursorShape: CursorShape = .block
    private var targetCursorWindowId: UInt16?
    private var cursorAnimationStartTime: CFTimeInterval = 0
    private let cursorAnimationDuration: CFTimeInterval = 0.035

    /// Scroll indicator opacity (0.0 = hidden, 1.0 = fully visible).
    /// Set by EditorNSView based on scroll activity and fade timer.
    var scrollIndicatorAlpha: Float = 0.0

    /// Notification observer for system color changes. Stored so we can
    /// remove it in deinit if needed (though the renderer lives for the
    /// app's entire lifetime in practice).
    private var colorChangeObserver: NSObjectProtocol?

    /// System selection color from NSColor.selectedTextBackgroundColor.
    /// Used as fallback when no theme override is set. Computed once at
    /// class load time (macOS caches the system color).
    private static let systemSelectionColor: SIMD3<Float> = {
        let nsColor = NSColor.selectedTextBackgroundColor.usingColorSpace(.sRGB)
            ?? NSColor.selectedTextBackgroundColor
        return SIMD3<Float>(
            Float(nsColor.redComponent),
            Float(nsColor.greenComponent),
            Float(nsColor.blueComponent)
        )
    }()

    /// Current theme colors reference, set at the start of each render call.
    /// Used by helper methods (appendSelectionQuads, etc.) to read theme-driven
    /// colors without threading the parameter through every call.
    private var currentThemeColors: ThemeColors?

    init?(device: MTLDevice? = MTLCreateSystemDefaultDevice(),
          resourcePolicy: FrameResourcePolicy.NativeRendererLimits = .default,
          factories: NativeRenderFactories = .production) {
        guard let device else { return nil }
        self.device = device
        self.resourcePolicy = resourcePolicy
        self.factories = factories
        guard let queue = device.makeCommandQueue() else { return nil }
        self.commandQueue = queue
        self.clearColor = ctBgClearColorDefault

        // Read the system accent color for the cursor.
        self.cursorColor = CoreTextMetalRenderer.readAccentColor()

        // Load the compiled Metal shader library through the renderer-owned
        // resource seam. Production preserves the app/executable lookup.
        guard let library = factories.makeLibrary(device) else {
            PortLogger.report(.error, "Failed to load Metal library", to: rendererLog)
            return nil
        }

        // Background fill pipeline (also used for cursor overlay).
        let bgDesc = MTLRenderPipelineDescriptor()
        bgDesc.vertexFunction = library.makeFunction(name: "ct_bg_vertex")
        bgDesc.fragmentFunction = library.makeFunction(name: "ct_bg_fragment")
        bgDesc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        // Premultiplied alpha blending for cursor overlay transparency.
        bgDesc.colorAttachments[0].isBlendingEnabled = true
        bgDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        bgDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        bgDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        bgDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        // Line texture blit pipeline.
        let lineDesc = MTLRenderPipelineDescriptor()
        lineDesc.vertexFunction = library.makeFunction(name: "ct_line_vertex")
        lineDesc.fragmentFunction = library.makeFunction(name: "ct_line_fragment")
        lineDesc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
        lineDesc.colorAttachments[0].isBlendingEnabled = true
        lineDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        lineDesc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        lineDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        lineDesc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        // Try loading cached pipeline states first, fall back to runtime compilation.
        let pipelineStart = CFAbsoluteTimeGetCurrent()

        if let cached = PipelineCache.loadCachedPipelines(
            device: device, library: library,
            bgDescriptor: bgDesc, lineDescriptor: lineDesc
        ) {
            self.bgPipeline = cached.bg
            self.linePipeline = cached.line
            let elapsed = (CFAbsoluteTimeGetCurrent() - pipelineStart) * 1000
            PortLogger.report(.info, "Metal pipelines loaded from cache in \(String(format: "%.1f", elapsed))ms", to: rendererLog)
        } else {
            do {
                self.bgPipeline = try device.makeRenderPipelineState(descriptor: bgDesc)
                self.linePipeline = try device.makeRenderPipelineState(descriptor: lineDesc)
                let elapsed = (CFAbsoluteTimeGetCurrent() - pipelineStart) * 1000
                PortLogger.report(.info, "Metal pipelines compiled from shaders in \(String(format: "%.1f", elapsed))ms", to: rendererLog)

                // Cache the compiled pipelines for next launch.
                PipelineCache.savePipelineCache(
                    device: device, library: library,
                    bgDescriptor: bgDesc, lineDescriptor: lineDesc
                )
            } catch {
                PortLogger.report(.error, "Failed to create CoreText Metal pipeline", to: rendererLog, privateDetail: error.localizedDescription)
                return nil
            }
        }

        // Watch for system accent color changes so the cursor color stays
        // in sync with System Settings.
        colorChangeObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleColorPreferencesChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.cursorColor = CoreTextMetalRenderer.readAccentColor()
            }
        }
    }

    /// Read `NSColor.controlAccentColor` as an sRGB SIMD3 for Metal.
    ///
    /// Returns sRGB components (not linear). This is correct because the
    /// `.bgra8Unorm_srgb` framebuffer applies sRGB↔linear conversion
    /// during blending, so sRGB input produces accurate output.
    static func readAccentColor() -> SIMD3<Float> {
        guard let rgb = NSColor.controlAccentColor.usingColorSpace(.sRGB) else {
            return SIMD3<Float>(0.8, 0.8, 0.8)
        }
        return SIMD3<Float>(Float(rgb.redComponent),
                            Float(rgb.greenComponent),
                            Float(rgb.blueComponent))
    }

    /// Semantic window content renderer (from 0x80 opcode).
    private(set) var windowContentRenderer: WindowContentRenderer?

    /// Set up the line renderer. Called once the FontManager is available.
    /// Shared pooled bitmap rasterizer for both line renderers.
    private var bitmapRasterizer: BitmapRasterizer?

    /// Line texture atlas for batched instanced drawing.
    private(set) var atlas: LineTextureAtlas?

    /// Per-frame render metrics emitted through os_signpost.
    private var frameMetrics = FrameMetrics()
    /// Last immutable content value whose staging counters were reported.
    private var residentMetricContentIdentities: [UInt16: ObjectIdentifier] = [:]
    /// Last successfully presented full-refresh value invalidated in each window's atlas namespace.
    private var atlasFullRefreshIdentities: [UInt16: UUID] = [:]

    /// Metal buffer most recently promoted for line GPU instances (one instanced draw call).
    private var instanceBuffer: MTLBuffer?
    private var maxInstanceSlots: Int = 0

    /// Number of renderer-owned reusable slots, matching the maximum allowed native generations in flight.
    static let nativeFrameSlotCount = LineTextureAtlas.textureGenerationCount
    private static let quadBufferFrameCount = nativeFrameSlotCount

    /// Reusable line-instance buffers, one per native frame slot. Slots grow on demand and are reused after warm-up.
    private var lineBufferSlots: [MTLBuffer?] = Array(repeating: nil, count: CoreTextMetalRenderer.nativeFrameSlotCount)
    private var lineBufferSlotBytes: [Int] = Array(repeating: 0, count: CoreTextMetalRenderer.nativeFrameSlotCount)

    /// Reusable offscreen render targets, one per native frame slot. Slots grow on size changes and are reused after warm-up.
    private var renderTargetSlots: [MTLTexture?] = Array(repeating: nil, count: CoreTextMetalRenderer.nativeFrameSlotCount)
    private var renderTargetSlotSizes: [(width: Int, height: Int)] = Array(repeating: (0, 0), count: CoreTextMetalRenderer.nativeFrameSlotCount)

    /// Triple-buffered quad instance buffers for bg/overlay/diagnostic passes.
    ///
    /// `setVertexBytes` silently truncates above Metal's 4 KB inline limit, so
    /// multi-window splits plus overlays could exceed it and drop quads without
    /// any error. These reusable buffers replace that path. One buffer per
    /// in-flight frame (rotated each frame) avoids CPU/GPU contention: the CPU
    /// writes the next frame's buffer while the GPU reads the previous one.
    private var quadBuffers: [MTLBuffer] = []

    /// Reusable quad buffer sets, one set per native frame slot. Each slot owns the buffers needed for all in-flight-safe uploads for that generation.
    private var quadBufferSlots: [[MTLBuffer]] = Array(repeating: [], count: CoreTextMetalRenderer.nativeFrameSlotCount)
    private var quadBufferSlotBytes: [Int] = Array(repeating: 0, count: CoreTextMetalRenderer.nativeFrameSlotCount)

    /// Capacity (in quads) of each entry in `quadBuffers`. Grows on demand.
    private var quadBufferCapacity: Int = 0

    /// Alignment for per-pass offsets into a quad buffer. 256 bytes satisfies
    /// `setVertexBuffer(offset:)` constant-address-space alignment on all macOS GPUs.
    private static let quadBufferOffsetAlignment = 256

    /// Set up the window content renderer and texture atlas. Called once the FontManager is available.
    func setupRenderers(fontManager: FontManager) {
        configurationEpoch &+= 1
        cancelPendingDisplayReceipts()
        let rasterizer = factories.makeRasterizer()
        self.bitmapRasterizer = rasterizer
        self.windowContentRenderer = WindowContentRenderer(
            device: device, fontManager: fontManager, rasterizer: rasterizer,
            resourcePolicy: resourcePolicy, makeTexture: factories.makeTexture
        )

        let linePixelHeight = Int(ceil(CGFloat(fontManager.cellHeight) * fontManager.scale))
        self.atlas = LineTextureAtlas(device: device, slotHeight: linePixelHeight,
                                      policy: resourcePolicy, makeTexture: factories.makeTexture,
                                      observeTextureCopy: factories.observeAtlasCopy)
    }

    func drawableRequest(for layer: CAMetalLayer?) -> NativeDrawableRequest {
        guard let layer else { return { $0(nil) } }
        let pool = NativeDrawablePool(layer)
        return { [drawableQueue] reply in
            drawableQueue.async {
                let drawable = autoreleasepool { pool.nextDrawable() }
                DispatchQueue.main.async { reply(drawable) }
            }
        }
    }

    /// Render the editor from one complete committed snapshot.
    ///
    /// Buffer windows with semantic content are rendered via their already-paired snapshot surfaces. The renderer must not accept independently read `FrameState` and window-content dictionaries from production call sites.
    @discardableResult
    func render(snapshot: CommittedEditorSnapshot, fontManager: FontManager,
                cursorBlinkVisible: Bool = true,
                isMouseInGutter: Bool = false,
                gutterHoverWindowId: UInt16? = nil,
                gutterHoverRowIndex: Int? = nil,
                acquireDrawable: @escaping NativeDrawableRequest, viewportSize: CGSize,
                contentScale: Float, scrollOffset: SIMD2<Float> = .zero,
                presentationWindowId: UInt16? = nil,
                promptPlacement: AgentPromptPlacement? = nil,
                agentPromptVisible: Bool = false,
                presentationInputSeq: UInt32 = 0,
                latencyRecorder: LatencyRecorder? = nil,
                connectionID: UInt64 = 0,
                presentationDiscardReason: @escaping @MainActor () -> LatencyRecorder.DiscardReason? = { nil },
                onAttemptFinished: @escaping @MainActor (NativeDrawAttemptOutcome) -> Void = { _ in },
                onPresented: @escaping @MainActor (CommittedEditorSnapshot) -> Void = { _ in },
                onInteractionPresented: @escaping @MainActor (CommittedEditorSnapshot, PresentedTextLayout, PresentedEditorGeometry) -> Void = { _, _, _ in }) -> NativeRenderSubmissionOutcome {
        guard let reservation = presentationGeneration.issue(slotCount: Self.nativeFrameSlotCount) else {
            capacityDeferralCount += 1
            os_signpost(.event, log: renderLog, name: "NativeSlotMiss",
                        "input=%{public}u pending_redraw_count=1", presentationInputSeq)
            onAttemptFinished(.retired)
            return .deferredCapacity
        }
        let generation = reservation.generation
        let nativeFrameSlot = reservation.slot
        var submitted = false
        defer {
            if !submitted {
                retirePresentationGeneration(generation)
                onAttemptFinished(.retired)
            }
        }

        let frameState = snapshot.frameState
        let metadata = snapshot.metadata
        let themeColors = snapshot.themeColors
        let renderingPrompt = agentPromptVisible || promptPlacement != nil
        // Until app composition supplies an aperture there is no prompt allocation to draw.
        let surfaces = renderingPrompt
            ? snapshot.surfaces.filter { promptPlacement != nil && $0.windowId == 65534 }
            : snapshot.surfaces
        let presentationFrame = GUICommittedFrame(connectionID: connectionID, generation: snapshot.generation, frameSeq: snapshot.frameSeq)
        let presentedSnapshot = snapshot
        let renderSignpostID = OSSignpostID(log: renderLog)
        os_signpost(.begin, log: renderLog, name: "Frame", signpostID: renderSignpostID)
        defer {
            os_signpost(.end, log: renderLog, name: "Frame", signpostID: renderSignpostID,
                        "buffer_rows_rasterized=%{public}d buffer_rows_reused=%{public}d other_textures_rasterized=%{public}d other_textures_reused=%{public}d texture_uploads=%{public}d texture_upload_bytes=%{public}d atlas_new_keys=%{public}d atlas_hash_changes=%{public}d atlas_evictions=%{public}d editor_rows_visited=%{public}d decorations_visited=%{public}d resident_rows_visited=%{public}d resident_chunks_touched=%{public}d resident_ids_resolved=%{public}d resident_splices=%{public}d resident_changed_rows=%{public}d resident_locator_nodes_copied=%{public}d resident_full_resets=%{public}d",
                        frameMetrics.bufferRowsRasterized, frameMetrics.bufferRowsReused,
                        frameMetrics.otherTexturesRasterized, frameMetrics.otherTexturesReused,
                        frameMetrics.textureUploads, frameMetrics.textureUploadBytes,
                        frameMetrics.atlasNewKeys, frameMetrics.atlasHashChanges, frameMetrics.atlasEvictions,
                        frameMetrics.editorRowsVisited, frameMetrics.decorationsVisited,
                        frameMetrics.residentRowsVisited, frameMetrics.residentChunksTouched,
                        frameMetrics.residentIDsResolved, frameMetrics.residentSplices,
                        frameMetrics.residentChangedRowsValidated,
                        frameMetrics.residentLocatorNodesCopied, frameMetrics.residentFullResets)
        }

        // The window that owns the current presentation scroll offset. During a live gesture this
        // is the gesture target; during a settle / spring-back / discrete ease the gesture target
        // is already nil, so the view resolves this from the settle/elastic window instead. The
        // gate below is unchanged: the offset applies only to this one pane.
        let scrollTargetWindowId = presentationWindowId

        frameMetrics.reset()
        // Store theme colors reference for helper methods.
        self.currentThemeColors = themeColors

        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let scale = contentScale
        // Display cell height includes line spacing. Use for all row Y positioning
        // and quad heights. The original cellH is used for text texture sizing only.
        let displayCellH = cellH * frameState.lineSpacing
        let smoothScrollOffsetPx = SIMD2<Float>(scrollOffset.x * scale, scrollOffset.y * scale)

        // Gutter spacing is also needed to derive the exact clipped command
        // viewport. Prepare each resident window once, then reuse that result
        // for metrics, atlas demand, gutters, and CoreText rendering.
        let hasGutterChrome = (!renderingPrompt && metadata.gutterCol > 0) || surfaces.contains { surface in
            let gutter = surface.renderGutter
            return gutter.lineNumberWidth > 0 || gutter.signColWidth > 0 || !gutter.entries.isEmpty
        }
        let promptTransform = promptPlacement.flatMap { placement in
            surfaces.first.map {
                AgentPromptPresentationTransform(
                    placement: placement, surface: $0,
                    cellWidth: CGFloat(cellW), rowPitch: CGFloat(displayCellH)
                )
            }
        }
        // Geometry is still in committed source coordinates here. Clip against
        // the inverse aperture, not the physical drawable, until the shared GPU
        // translation below. Resource sizing and shader NDC retain drawable pixels.
        let sourceClipExtentPx = promptTransform.map {
            CGSize(width: $0.sourceClip.maxX * CGFloat(scale), height: $0.sourceClip.maxY * CGFloat(scale))
        } ?? viewportSize
        let gutterLeftMarginPt: Float = hasGutterChrome ? round(Float(Self.gutterLeftMarginPt) * scale) / scale : 0
        let gutterLeftMarginPx = gutterLeftMarginPt * scale
        let gutterPaddingPt: Float = hasGutterChrome ? round(Float(Self.gutterRightGapPt) * scale) / scale : 0
        let gutterPaddingPx = gutterPaddingPt * scale

        // Each surface stays whole: its content, gutter, pane geometry, and
        // indent guides ride alongside the bounded preparation/slice this frame
        // computed for it. Every downstream pass reads this ordered array; no
        // per-window state is rejoined from a separate keyed collection.
        var preparedSurfaces: [PreparedPresentedSurface] = []
        preparedSurfaces.reserveCapacity(surfaces.count)
        for surface in surfaces {
            let content = surface.content
            let gutter = surface.renderGutter
            let fallbackRows = Int(surface.paneGeometry.textRect.height)
            let contentCols = CoreTextMetalRenderer.visibleTextCols(
                geometry: surface.paneGeometry,
                gutter: gutter,
                frameCols: frameState.cols,
                cellW: cellW,
                scale: scale,
                gutterLeftMarginPx: gutterLeftMarginPx,
                gutterPaddingPx: gutterPaddingPx
            )
            let localOffset = Self.presentationScrollOffset(
                scrollLeft: content.scrollLeft,
                scrollOffsetPx: Self.smoothScrollOffset(for: content.windowId, targetWindowId: scrollTargetWindowId, scrollOffsetPx: smoothScrollOffsetPx)
            )
            // Slice around the locally presented left edge, not the lagging committed anchor.
            let clipLeft = max(Int(content.scrollLeft) + Int(floor(localOffset.x / (cellW * scale))) - 1, 0)
            let prepared = ResidentRenderPreparation.prepare(
                content: content,
                fallbackVisibleRows: fallbackRows,
                overscanRows: RendererSignposts.configuredOverscanRows,
                localOffsetRows: Double(localOffset.y / (displayCellH * scale)),
                scrollLeft: clipLeft,
                viewportCols: contentCols + 2
            )
            let preparedSurface = PreparedPresentedSurface(surface: surface, prepared: prepared)
            preparedSurfaces.append(preparedSurface)
            // This is the sole production resident traversal counter update.
            RendererSignposts.recordVisibleSlice(preparedSurface.slice, in: &frameMetrics)
            frameMetrics.decorationsVisited += prepared.decorationsVisited
            RendererSignposts.recordOperation(
                RendererSignposts.operationCounters(
                    for: content,
                    lastContentIdentities: &residentMetricContentIdentities
                ),
                in: &frameMetrics
            )
        }

        // Every attempt receives a private logical generation, including reuse-only
        // frames. Allocator/cache writes are value copies and atlas writes COW the
        // texture, so no preparation failure can mutate active resources.
        guard let activeAtlas = self.atlas,
              let activeWindowRenderer = self.windowContentRenderer else {
            recordNativeFailure(NativePresentationFailure(
                phase: .atlas, dimension: .texture,
                frameSequence: presentationInputSeq, reason: .unavailable
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        let candidateConfigurationEpoch = configurationEpoch
        let candidateRasterizer = factories.makeRasterizer()
        let candidateWindowRenderer = activeWindowRenderer.makeCandidate(rasterizer: candidateRasterizer)
        let candidateAtlas = activeAtlas.makeCandidate(texturePoolSlot: nativeFrameSlot)
        factories.observeCandidateObjects(3)
        let neededSlots = CoreTextMetalRenderer.atlasSlotDemand(
            frameState: frameState, metadata: metadata, preparedSurfaces: preparedSurfaces
        )
        let atlasPixelWidth = Int(ceil(CGFloat(frameState.cols) * CGFloat(cellW) * CGFloat(scale)))
        switch candidateAtlas.ensureCapacity(maxSlots: neededSlots, width: atlasPixelWidth,
                                             frameSequence: presentationInputSeq) {
        case .success:
            break
        case .failure(let failure):
            recordNativeFailure(failure, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // Local shadowing guarantees all preparation below targets only candidates.
        let atlas: LineTextureAtlas? = candidateAtlas
        let windowContentRenderer: WindowContentRenderer? = candidateWindowRenderer
        candidateWindowRenderer.beginFrame()
        candidateWindowRenderer.updateViewportWidth(cols: frameState.cols)
        if let tc = themeColors { candidateWindowRenderer.defaultFgRGB = tc.editorFgRGB }
        candidateAtlas.beginFrame()
        let presentedWindowIDs = Set(surfaces.map(\.windowId))
        var candidateFullRefreshIdentities = atlasFullRefreshIdentities.filter {
            presentedWindowIDs.contains($0.key)
        }
        Self.invalidateFullRefreshWindows(
            in: candidateAtlas,
            surfaces: surfaces,
            lastIdentities: &candidateFullRefreshIdentities
        )

        // Default background color.
        let defaultBg = frameState.defaultBg != 0
            ? colorFromU24(frameState.defaultBg, default: SIMD3<Float>(0.12, 0.12, 0.14))
            : SIMD3<Float>(0.12, 0.12, 0.14)

        // Update clear color dynamically when the theme's default bg changes.
        if frameState.defaultBg != cachedDefaultBg {
            cachedDefaultBg = frameState.defaultBg
            if frameState.defaultBg != 0 {
                // Convert sRGB [0,1] to linear for MTLClearColor.
                let r = Double(defaultBg.x)
                let g = Double(defaultBg.y)
                let b = Double(defaultBg.z)
                func srgbToLinear(_ c: Double) -> Double {
                    c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
                }
                clearColor = MTLClearColor(red: srgbToLinear(r), green: srgbToLinear(g), blue: srgbToLinear(b), alpha: 1.0)
            } else {
                clearColor = ctBgClearColorDefault
            }
        }

        var resolvedCursor = CoreTextMetalRenderer.resolveCursor(
            preparedSurfaces: preparedSurfaces,
            activeWindowId: renderingPrompt ? surfaces.first?.windowId : snapshot.activeSurface?.windowId,
            cellW: cellW,
            displayCellH: displayCellH,
            scale: scale,
            gutterLeftMarginPx: gutterLeftMarginPx,
            gutterPaddingPx: gutterPaddingPx
        )
        var textPanes: [PresentedTextLayout.Pane] = []
        let activeSurface = renderingPrompt ? surfaces.first : snapshot.activeSurface

        // Build background quads and line texture instances.
        var bgQuads: [QuadGPU] = []
        var lineInstances: [LineGPU] = []
        var gutterMarkInstances: [LineGPU] = []
        var gutterMarkQuads: [QuadGPU] = []
        var ribbonMarks: [PresentedEditorGeometry.RibbonMark] = []

        // Semantic window content rendering (from 0x80 opcode).
        // Buffer windows with semantic content rendered via WindowContentRenderer;
        // their line textures come from WindowContentRenderer instead.
        // Selection, search, and diagnostic overlays are drawn as Metal quads.
        var semanticOverlayQuads: [QuadGPU] = []
        var textMarkQuads: [QuadGPU] = []

        if let wcr = windowContentRenderer {
            for preparedSurface in preparedSurfaces {
                let surface = preparedSurface.surface
                let content = surface.content
                // A panning pane retains the caret position even when its committed slice hides it.
                let panningCaret = surface.windowId == activeSurface?.windowId && surface.residentSemantics == nil
                    && content.scrollPresentation?.canPanHorizontally == true ? content.accessibilityCursor : nil
                if panningCaret != nil { resolvedCursor = nil }
                let gutter = surface.renderGutter
                let paneGeometry = surface.paneGeometry
                let windowScrollOffsetPx = CoreTextMetalRenderer.smoothScrollOffset(
                    for: content.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
                let windowRowOffset = Float(paneGeometry.textRect.row) * displayCellH * scale
                let presentationScrollOffsetPx = CoreTextMetalRenderer.presentationScrollOffset(
                    scrollLeft: content.scrollLeft,
                    scrollOffsetPx: windowScrollOffsetPx
                )
                let scrollableWindowRowOffset = windowRowOffset - presentationScrollOffsetPx.y
                let scrollableWindowColOffset = presentationScrollOffsetPx.x
                let textCol = Float(paneGeometry.textRect.col)
                let contentColOffset = textCol * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
                let windowBounds = CoreTextMetalRenderer.windowHorizontalBounds(
                    geometry: paneGeometry,
                    gutter: gutter,
                    frameCols: frameState.cols,
                    cellW: cellW,
                    scale: scale,
                    viewportWidth: Float(sourceClipExtentPx.width)
                )
                let textBounds = CoreTextMetalRenderer.textHorizontalBounds(
                    geometry: paneGeometry,
                    gutter: gutter,
                    frameCols: frameState.cols,
                    cellW: cellW,
                    scale: scale,
                    gutterLeftMarginPx: gutterLeftMarginPx,
                    gutterPaddingPx: gutterPaddingPx,
                    viewportWidth: Float(sourceClipExtentPx.width)
                )
                let contentRightPx = windowBounds.x + windowBounds.width
                let contentTopPx = Float(paneGeometry.textRect.row) * displayCellH * scale
                let visibleSlice = preparedSurface.slice
                let overscanBeforeRows = visibleSlice.overscanBeforeRows
                let committedVisibleRows = CoreTextMetalRenderer.committedVisibleRows(
                    paneGeometry: paneGeometry,
                    gutter: gutter,
                    fallback: max(visibleSlice.rows.count - overscanBeforeRows, 0)
                )
                let contentBottomPx = min(contentTopPx + Float(committedVisibleRows) * displayCellH * scale, Float(sourceClipExtentPx.height))

                // Editor background fill for the pane. The semantic content path
                // rasterizes rows into text-width, transparent-background textures,
                // so every pixel that is not covered by text, gutter, or an overlay
                // shows through to whatever is behind it. Relying on the Metal clear
                // color alone leaves the remainder below the last row painted by an
                // implicit global color; here we paint it explicitly in the editor
                // background so the fill always reaches the status bar edge.
                //
                // The bottom-most pane extends to the full drawable height so both
                // remainder classes are covered: the raw-cell remainder (view height
                // not a multiple of the cell height) and the effective-rows remainder
                // (spaced rows * displayCellH < view height). Interior panes stop at
                // their neighbor's top so horizontal split separators and stacked
                // panes (including the agent panel edge) have no band above them.
                if windowBounds.width > 0,
                   let fill = CoreTextMetalRenderer.windowBackgroundFillBounds(
                       paneTopRow: Int(paneGeometry.textRect.row),
                       paneRows: committedVisibleRows,
                       totalRows: Int(frameState.rows),
                       displayCellH: displayCellH,
                       scale: scale,
                       viewportHeight: Float(sourceClipExtentPx.height)
                   ) {
                    var bgFill = QuadGPU()
                    bgFill.position = SIMD2<Float>(windowBounds.x, fill.top)
                    bgFill.size = SIMD2<Float>(windowBounds.width, fill.bottom - fill.top)
                    bgFill.color = defaultBg
                    bgFill.alpha = 1.0
                    bgQuads.append(bgFill)
                }

                let residentCursorline = preparedSurface.residentSemanticSlice?.cursorline
                let cursorlineRow = residentCursorline.map { Int($0.row) - visibleSlice.visibleStartIndex }
                    ?? content.cursorline.map { Int($0.row) }
                let cursorlineBG = residentCursorline?.bg ?? content.cursorline?.bg ?? 0
                if let cursorlineRow, cursorlineBG != 0 {
                    let yPos = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: cursorlineRow, origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale
                    )
                    if let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: yPos, height: displayCellH * scale, top: contentTopPx, bottom: contentBottomPx) {
                        var clQuad = QuadGPU()
                        clQuad.position = SIMD2<Float>(textBounds.x, clipped.y)
                        clQuad.size = SIMD2<Float>(textBounds.width, clipped.height)
                        clQuad.color = colorFromU24(cursorlineBG, default: defaultBg)
                        clQuad.alpha = 1.0
                        bgQuads.append(clQuad)
                    }
                }

                // Horizontal scroll: shift line textures and overlays left by scrollLeft columns.
                // The gutter stays fixed; only content past the gutter edge scrolls.
                let scrollLeftInt = Int(content.scrollLeft)
                let hScrollPx = Float(scrollLeftInt) * cellW * scale

                // Selection overlay quads (drawn before text).
                let integralLocalRowOffset = Int(floor(presentationScrollOffsetPx.y / (displayCellH * scale)))
                let residentSelection = preparedSurface.surface.residentSemantics.flatMap {
                    CoreTextMetalRenderer.projectedSelection($0.selection, visibleStart: visibleSlice.visibleStartIndex + integralLocalRowOffset, visibleRows: committedVisibleRows)
                }
                if let selection = residentSelection ?? content.selection.map(SelectionSlice.init),
                   preparedSurface.surface.residentSemantics != nil || content.accessibilitySelectionRanges.isEmpty || selection.type == .line {
                    let selectionRowOffset = residentSelection == nil ? scrollableWindowRowOffset : windowRowOffset - (presentationScrollOffsetPx.y - Float(integralLocalRowOffset) * displayCellH * scale)
                    appendSelectionQuads(
                        selection: selection,
                        rowOffset: selectionRowOffset,
                        colOffset: contentColOffset - scrollableWindowColOffset,
                        scrollLeft: scrollLeftInt,
                        visibleRows: committedVisibleRows,
                        cellW: cellW, cellH: displayCellH, scale: scale,
                        clipRight: contentRightPx,
                        clipLeft: contentColOffset,
                        clipTop: contentTopPx,
                        clipBottom: contentBottomPx,
                        quads: &semanticOverlayQuads
                    )
                }

                // Document highlight overlay quads (drawn before search matches,
                // so search matches paint over them when they overlap).
                let highlights = content.documentHighlights
                let hoverStart = highlights.last?.kind == .hover
                    ? (highlights.lastIndex { $0.kind != .hover }.map { $0 + 1 } ?? highlights.startIndex)
                    : highlights.endIndex
                let referenceEnd = preparedSurface.surface.residentSemantics == nil ? hoverStart : highlights.startIndex
                for highlight in highlights[..<referenceEnd] {
                    guard highlight.endCol > highlight.startCol else { continue }
                    // Document highlights are typically single-line (one identifier).
                    // Draw on startRow only; multi-row highlights are rare for this feature.
                    let hlY = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: Int(highlight.startRow), origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale
                    )
                    let rawHlX = contentColOffset + Float(highlight.startCol) * cellW * scale - hScrollPx - scrollableWindowColOffset
                    let rawHlRight = rawHlX + Float(highlight.endCol - highlight.startCol) * cellW * scale
                    let hlX = max(rawHlX, contentColOffset)
                    let hlRight = min(rawHlRight, contentRightPx)
                    guard hlRight > hlX,
                          let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: hlY, height: displayCellH * scale, top: contentTopPx, bottom: contentBottomPx) else { continue }

                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(hlX, clipped.y)
                    quad.size = SIMD2<Float>(hlRight - hlX, clipped.height)
                    // Write references get a warmer amber tint; read/text get a subtle blue-gray.
                    // Colors are driven by the theme via ThemeColors slots 0x59/0x5A.
                    quad.color = highlight.kind == .write
                        ? (currentThemeColors?.highlightWriteBgSIMD ?? SIMD3<Float>(0.29, 0.25, 0.17))
                        : (currentThemeColors?.highlightReadBgSIMD ?? SIMD3<Float>(0.23, 0.25, 0.29))
                    quad.alpha = 1.0
                    semanticOverlayQuads.append(quad)
                }

                // Search match overlay quads (drawn before text).
                for match in preparedSurface.surface.residentSemantics == nil ? content.searchMatches : [] {
                    guard match.endCol > match.startCol else { continue }
                    let matchY = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: Int(match.row), origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale
                    )
                    let rawMatchX = contentColOffset + Float(match.startCol) * cellW * scale - hScrollPx - scrollableWindowColOffset
                    let rawMatchRight = rawMatchX + Float(match.endCol - match.startCol) * cellW * scale
                    let matchX = max(rawMatchX, contentColOffset)
                    let matchRight = min(rawMatchRight, contentRightPx)
                    guard matchRight > matchX,
                          let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: matchY, height: displayCellH * scale, top: contentTopPx, bottom: contentBottomPx) else { continue }

                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(matchX, clipped.y)
                    quad.size = SIMD2<Float>(matchRight - matchX, clipped.height)
                    quad.color = match.isCurrent
                        ? SIMD3<Float>(0.95, 0.75, 0.0)    // current match: gold
                        : SIMD3<Float>(0.35, 0.35, 0.15)   // other matches: dim gold
                    quad.alpha = 1.0
                    semanticOverlayQuads.append(quad)
                }

                // Reuse the shared Metal-free CoreText commands prepared once
                // at the start of this frame.
                let preparedRows = preparedSurface.prepared
                let accessibilitySelection = AccessibilitySelectionOverlay(
                    ranges: content.accessibilitySelectionRanges,
                    selection: content.selection,
                    color: currentThemeColors?.selectionBgSIMD ?? Self.systemSelectionColor
                )
                var visibleRowEnds: [Int: Float] = [:]
                var textRows: [PresentedTextLayout.Row] = []
                var hoverIndex = hoverStart
                let textYOffset = (displayCellH - cellH) * scale * 0.5
                for command in preparedRows.commands {
                    let displayRow = command.displayRow
                    let presentationRow = command.presentationRow
                    let yPos = scrollableWindowRowOffset + Float(presentationRow) * displayCellH * scale

                    // Span backgrounds cover their whole column range, including columns past the
                    // row text (a Diff Review line tint), so read the unclipped resident row. The
                    // prompt composites over SwiftUI chrome on a transparent target and keeps it.
                    let sourceRowIndex = Int(command.rowIndex) - preparedRows.range.lowerBound
                    if !renderingPrompt, preparedRows.rows.indices.contains(sourceRowIndex),
                       let clippedRow = CoreTextMetalRenderer.clipVerticalQuad(y: yPos, height: displayCellH * scale, top: contentTopPx, bottom: contentBottomPx) {
                        let rowOriginX = contentColOffset - Float(scrollLeftInt) * cellW * scale - scrollableWindowColOffset
                        for span in preparedRows.rows[sourceRowIndex].spans where span.bg != 0 && span.endCol > span.startCol {
                            let left = max(rowOriginX + Float(span.startCol) * cellW * scale, contentColOffset)
                            let right = min(rowOriginX + Float(span.endCol) * cellW * scale, contentRightPx)
                            guard right > left else { continue }
                            var quad = QuadGPU()
                            quad.position = SIMD2<Float>(left, clippedRow.y)
                            quad.size = SIMD2<Float>(right - left, clippedRow.height)
                            quad.color = colorFromU24(span.bg, default: defaultBg)
                            quad.alpha = 1.0
                            bgQuads.append(quad)
                        }
                    }
                    let rawLineY = yPos + textYOffset
                    guard CoreTextMetalRenderer.clipVerticalQuad(y: rawLineY, height: Float(wcr.linePixelHeight), top: contentTopPx, bottom: contentBottomPx) != nil else { continue }
                    let rawLineX = contentColOffset + Float(command.composedStartColumn - scrollLeftInt) * cellW * scale - scrollableWindowColOffset

                    let ctLine = wcr.textLayout(row: command.row, windowId: content.windowId, contentEpoch: content.contentEpoch)
                    let textRow = PresentedTextLayout.Row(
                        rowIndex: command.rowIndex, rowID: command.row.rowId,
                        presentationRow: presentationRow,
                        composedUTF16Start: command.composedUTF16Start,
                        composedUTF16End: command.composedUTF16End,
                        line: ctLine,
                        origin: CGPoint(x: CGFloat(rawLineX / scale), y: CGFloat(yPos / scale)),
                        rect: CGRect(x: CGFloat(contentColOffset / scale), y: CGFloat(yPos / scale), width: CGFloat((contentRightPx - contentColOffset) / scale), height: CGFloat(displayCellH))
                    )
                    textRows.append(textRow)
                    while hoverIndex < highlights.endIndex && Int(highlights[hoverIndex].startRow) < presentationRow {
                        hoverIndex += 1
                    }
                    if hoverIndex < highlights.endIndex, Int(highlights[hoverIndex].startRow) == presentationRow,
                       let mark = CoreTextMetalRenderer.clipVerticalQuad(y: yPos, height: max(scale, 1), top: contentTopPx, bottom: contentBottomPx) {
                        let columns = GUIDisplayColumnMap(command.row.text)
                        let ink = colorFromU24(wcr.defaultFgRGB, default: SIMD3<Float>(0.8, 0.8, 0.8))
                        while hoverIndex < highlights.endIndex && Int(highlights[hoverIndex].startRow) == presentationRow {
                            let highlight = highlights[hoverIndex]
                            hoverIndex += 1
                            guard highlight.startCol < highlight.endCol,
                                  let x = textRow.xRange(columns: Int(highlight.startCol)..<Int(highlight.endCol), columnMap: columns, startColumn: command.composedStartColumn) else { continue }
                            let left = max(Float(x.lowerBound) * scale, contentColOffset)
                            let right = min(Float(x.upperBound) * scale, contentRightPx)
                            guard left < right else { continue }
                            var quad = QuadGPU()
                            quad.position = SIMD2<Float>(left, mark.y)
                            quad.size = SIMD2<Float>(right - left, mark.height)
                            quad.color = ink
                            quad.alpha = 1.0
                            textMarkQuads.append(quad)
                        }
                    }
                    if let cursor = panningCaret, Int(cursor.row) == presentationRow,
                       (command.composedUTF16Start...command.composedUTF16End).contains(Int(cursor.utf16)) {
                        // Animate in committed coordinates; the draw pass applies the presentation offset and clips.
                        resolvedCursor = RenderCursor(
                            x: Float(textRow.x(at: cursor.utf16)) * scale + presentationScrollOffsetPx.x,
                            y: yPos + presentationScrollOffsetPx.y, shape: content.cursorShape, windowId: content.windowId
                        )
                    }
                    accessibilitySelection.appendQuads(
                        for: textRow, y: yPos, height: displayCellH * scale, scale: scale,
                        clipLeft: contentColOffset, clipRight: contentRightPx,
                        clipTop: contentTopPx, clipBottom: contentBottomPx,
                        to: &semanticOverlayQuads
                    )

                    if let atlas, let entry = wcr.renderRowToAtlas(displayRow: displayRow, row: command.row, windowId: content.windowId, contentEpoch: content.contentEpoch, atlas: atlas, metrics: &frameMetrics) {
                        visibleRowEnds[presentationRow] = rawLineX + Float(entry.pixelWidth)

                        let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
                        let clippedLeftPx = max(contentColOffset - rawLineX, 0)
                        let lineX = max(rawLineX, contentColOffset)
                        let visiblePixelWidth = min(Float(entry.pixelWidth) - clippedLeftPx, contentRightPx - lineX)
                        let clippedTopPx = max(contentTopPx - rawLineY, 0)
                        let lineY = max(rawLineY, contentTopPx)
                        let visiblePixelHeight = min(Float(entry.pixelHeight) - clippedTopPx, contentBottomPx - lineY)
                        guard visiblePixelWidth > 0, visiblePixelHeight > 0 else { continue }
                        let visibleUVX = uvOrigin.x + uvSize.x * clippedLeftPx / Float(entry.pixelWidth)
                        let visibleUVWidth = uvSize.x * visiblePixelWidth / Float(entry.pixelWidth)
                        let visibleUVY = uvOrigin.y + uvSize.y * clippedTopPx / Float(entry.pixelHeight)
                        let visibleUVHeight = uvSize.y * visiblePixelHeight / Float(entry.pixelHeight)
                        var lineGPU = LineGPU()
                        lineGPU.position = SIMD2<Float>(lineX, lineY)
                        lineGPU.size = SIMD2<Float>(visiblePixelWidth, visiblePixelHeight)
                        lineGPU.uvOrigin = SIMD2<Float>(visibleUVX, visibleUVY)
                        lineGPU.uvSize = SIMD2<Float>(visibleUVWidth, visibleUVHeight)
                        lineInstances.append(lineGPU)
                    }
                }

                if let presentationID = metadata.textPresentations[content.windowId] {
                    textPanes.append(PresentedTextLayout.Pane(
                        windowID: content.windowId, presentationID: presentationID,
                        rect: CGRect(x: CGFloat(contentColOffset / scale), y: CGFloat(contentTopPx / scale), width: CGFloat((contentRightPx - contentColOffset) / scale), height: CGFloat((contentBottomPx - contentTopPx) / scale)),
                        scrollOffset: CGPoint(x: CGFloat(presentationScrollOffsetPx.x / scale), y: CGFloat(presentationScrollOffsetPx.y / scale)),
                        rows: textRows
                    ))
                }

                var diagnosticEnd: (row: Int, x: Float)?
                if gutter.isActive, let message = gutter.cursorDiagnostic, let atlas {
                    let slice = preparedSurface.slice
                    if let offset = Self.cursorDiagnosticRowOffset(in: slice.rows, cursorLine: gutter.cursorLine) {
                        let next = offset + 1 < slice.rows.count
                            ? slice.rows[offset + 1]
                            : content.rowStore.row(at: slice.range.lowerBound + offset + 1)
                        let continues = next?.rowType == .wrapContinuation && next?.bufLine == slice.rows[offset].bufLine
                        let row = offset - slice.overscanBeforeRows
                        let emptyLineIsVisible = slice.rows[offset].text.isEmpty && scrollLeftInt == 0 && scrollableWindowColOffset == 0
                        let end = visibleRowEnds[row] ?? (emptyLineIsVisible ? contentColOffset : -.infinity)
                        let x = end + Float(wcr.annotationGap) * scale
                        let y = Self.viewportLocalRowY(localRow: row, origin: scrollableWindowRowOffset, cellHeight: displayCellH, scale: scale) + textYOffset
                        if !continues, end >= contentColOffset, x < contentRightPx, y < contentBottomPx, y + Float(wcr.linePixelHeight) > contentTopPx {
                            let fg = wcr.defaultFgRGB
                            let key = AtlasKey(namespace: .cursorDiagnostic, windowId: content.windowId, row: 0, subIndex: 0)
                            if let entry = wcr.renderSimpleText(
                                message, fg: fg, italic: true, key: key,
                                contentHash: gutterContentHash(text: message, fg: fg), atlas: atlas, metrics: &frameMetrics
                            ) {
                                let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
                                let width = min(Float(entry.pixelWidth), contentRightPx - x)
                                let visibleUV = SIMD2<Float>(uvSize.x * width / Float(entry.pixelWidth), uvSize.y)
                                appendClippedGutterLine(
                                    x: x, y: y, width: width, height: Float(entry.pixelHeight),
                                    uvOrigin: uvOrigin, uvSize: visibleUV, clipTop: contentTopPx,
                                    clipBottom: contentBottomPx, lineInstances: &lineInstances
                                )
                                diagnosticEnd = (row, x + width + Float(wcr.annotationSpacing) * scale)
                            }
                        }
                    }
                }

                // Line annotation pills/text (drawn after line content).
                let residentAnnotations = preparedSurface.surface.residentSemantics
                if (residentAnnotations != nil || !content.lineAnnotations.isEmpty), let atlas {
                    var annotationsByRow: [Int: [GUILineAnnotation]] = [:]
                    if residentAnnotations != nil {
                        for row in preparedSurface.residentSemanticRows {
                            for ann in row.annotations {
                                annotationsByRow[row.presentationRow, default: []].append(GUILineAnnotation(row: UInt16(row.absoluteRow), kind: ann.kind, fg: ann.fg, bg: ann.bg, text: ann.text))
                            }
                        }
                    } else {
                        for ann in content.lineAnnotations where Int(ann.row) < committedVisibleRows { annotationsByRow[Int(ann.row), default: []].append(ann) }
                    }

                    for (rowIndex, rowAnnotations) in annotationsByRow {
                        let rowEndX = visibleRowEnds[rowIndex] ?? contentColOffset
                        let rowY = CoreTextMetalRenderer.viewportLocalRowY(
                            localRow: Int(rowIndex), origin: scrollableWindowRowOffset,
                            cellHeight: displayCellH, scale: scale
                        )
                        guard let clippedRow = CoreTextMetalRenderer.clipVerticalQuad(y: rowY, height: displayCellH * scale, top: contentTopPx, bottom: contentBottomPx) else { continue }
                        var cursorX = max(contentColOffset, rowEndX + Float(wcr.annotationGap) * scale)
                        if let diagnosticEnd, diagnosticEnd.row == rowIndex {
                            cursorX = max(cursorX, diagnosticEnd.x)
                        }

                        for (annIdx, ann) in rowAnnotations.enumerated() {
                            let annKey = AtlasKey.lineAnnotation(windowId: content.windowId, row: ann.row, subIndex: UInt16(min(annIdx, Int(UInt16.max))))

                            guard let annEntry = wcr.renderAnnotationToAtlas(
                                annotation: ann, key: annKey, atlas: atlas, metrics: &frameMetrics
                            ) else { continue }

                            let (uvOrigin, uvSize) = atlas.uvForSlot(annEntry.slotIndex, pixelWidth: annEntry.pixelWidth)
                            let visiblePixelWidth = min(Float(annEntry.pixelWidth), contentRightPx - cursorX)
                            guard visiblePixelWidth > 0 else { continue }
                            let rawLineY = rowY
                        let clippedTopPx = max(contentTopPx - rawLineY, 0)
                            let visiblePixelHeight = min(Float(annEntry.pixelHeight) - clippedTopPx, contentBottomPx - rawLineY)
                            guard visiblePixelHeight > 0 else { continue }
                            let visibleUVX = uvOrigin.x
                            let visibleUVWidth = uvSize.x * visiblePixelWidth / Float(annEntry.pixelWidth)
                            let visibleUVY = uvOrigin.y + uvSize.y * clippedTopPx / Float(annEntry.pixelHeight)
                            let visibleUVHeight = uvSize.y * visiblePixelHeight / Float(annEntry.pixelHeight)

                            var lineGPU = LineGPU()
                            lineGPU.position = SIMD2<Float>(cursorX, clippedRow.y)
                            lineGPU.size = SIMD2<Float>(visiblePixelWidth, visiblePixelHeight)
                            lineGPU.uvOrigin = SIMD2<Float>(visibleUVX, visibleUVY)
                            lineGPU.uvSize = SIMD2<Float>(visibleUVWidth, visibleUVHeight)
                            lineInstances.append(lineGPU)

                            cursorX += Float(annEntry.pixelWidth) + Float(wcr.annotationSpacing) * scale
                        }
                    }
                }

                // Diagnostic underline quads (drawn after text).
                let residentDiagnostics: [(row: Int, underline: GUIDiagnosticUnderline)]
                if preparedSurface.surface.residentSemantics != nil {
                    residentDiagnostics = preparedSurface.residentSemanticRows.flatMap { row in
                        row.diagnostics.map { diagnostic in
                            let underline = GUIDiagnosticUnderline(startRow: 0, startCol: diagnostic.startRow < row.absoluteRow ? 0 : diagnostic.startCol, endRow: 0, endCol: diagnostic.endRow > row.absoluteRow ? UInt16.max : diagnostic.endCol, severity: diagnostic.severity)
                            return (row.presentationRow, underline)
                        }
                    }
                } else { residentDiagnostics = content.diagnosticUnderlines.map { (Int($0.startRow), $0) } }
                for residentDiagnostic in residentDiagnostics {
                    let diag = residentDiagnostic.underline
                    guard diag.endCol > diag.startCol else { continue }
                    let colors = frameState.gutterColors
                    let (tone, alpha): (UInt32, Float) = switch diag.severity {
                    case .error: (colors.errorFg, 1)
                    case .warning: (colors.warningFg, 0.7)
                    case .info, .hint: (colors.hintFg, 0.55)
                    }

                    let diagY = CoreTextMetalRenderer.viewportLocalRowY(
                        localRow: residentDiagnostic.row, origin: scrollableWindowRowOffset,
                        cellHeight: displayCellH, scale: scale
                    ) + displayCellH * scale - 3.0 * scale
                    let rawDiagX = contentColOffset + Float(diag.startCol) * cellW * scale - hScrollPx - scrollableWindowColOffset
                    let rawDiagRight = rawDiagX + Float(diag.endCol - diag.startCol) * cellW * scale
                    let diagX = max(rawDiagX, contentColOffset)
                    let diagRight = min(rawDiagRight, contentRightPx)
                    guard diagRight > diagX,
                          let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: diagY, height: 3.0 * scale, top: contentTopPx, bottom: contentBottomPx) else { continue }

                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(diagX, clipped.y)
                    quad.size = SIMD2<Float>(diagRight - diagX, clipped.height)
                    quad.color = colorFromU24(tone, default: .zero)
                    quad.alpha = alpha
                    quad.paint = (diag.severity == .error ? QuadPaint.wave : .dots).rawValue
                    quad.paintOffset = SIMD2<Float>(diagX - rawDiagX, clipped.y - diagY)
                    textMarkQuads.append(quad)
                }
            }
        }

        // Native gutter rendering from structured data.
        // One presented surface per editor window (split pane); its gutter and
        // slice travel together, so no per-window state is rejoined here.
        for preparedSurface in preparedSurfaces {
            let windowGutter = preparedSurface.renderGutter
            guard windowGutter.lineNumberWidth > 0 || windowGutter.signColWidth > 0 || !windowGutter.entries.isEmpty else { continue }
            let slice = preparedSurface.slice
            renderGutterEntries(
                gutter: windowGutter,
                cellW: cellW, cellH: displayCellH, scale: scale,
                frameState: frameState,
                gutterLeftMarginPx: gutterLeftMarginPx,
                gutterPaddingPx: gutterPaddingPx,
                viewportWidthPx: Float(sourceClipExtentPx.width),
                isMouseInGutter: isMouseInGutter,
                gutterHoverWindowId: gutterHoverWindowId,
                gutterHoverRowIndex: gutterHoverRowIndex,
                scrollOffsetY: CoreTextMetalRenderer.smoothScrollOffset(
                    for: windowGutter.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                ).y,
                slice: slice,
                rowStore: preparedSurface.surface.content.rowStore,
                atlas: candidateAtlas,
                windowRenderer: candidateWindowRenderer,
                bgQuads: &bgQuads,
                lineInstances: &lineInstances,
                gutterMarkInstances: &gutterMarkInstances,
                gutterMarkQuads: &gutterMarkQuads,
                ribbonMarks: &ribbonMarks
            )
        }

        if let failure = windowContentRenderer?.nativePresentationFailure ?? candidateAtlas.nativePresentationFailure {
            recordNativeFailure(failure, frameSequence: presentationInputSeq,
                                latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // Derive one exact aggregate buffer request before command creation. No
        // buffer is replaced or grown while a pass is being encoded.
        let gutterChromeQuads = CoreTextMetalRenderer.gutterChromeQuads(
            frameState: frameState, metadata: metadata, surfaces: surfaces,
            cellW: cellW, cellH: displayCellH, scale: scale,
            gutterLeftMarginPx: gutterLeftMarginPx, gutterPaddingPx: gutterPaddingPx,
            viewportHeight: Float(sourceClipExtentPx.height), defaultBg: defaultBg,
            separatorColor: colorFromU24(frameState.gutterSeparatorColor,
                                         default: SIMD3<Float>(0.3, 0.3, 0.3))
        )
        let guidePassCounts = indentGuideQuadCounts(
            frameState: frameState, preparedSurfaces: preparedSurfaces,
            cellW: cellW, displayCellH: displayCellH, scale: scale,
            gutterLeftMarginPx: gutterLeftMarginPx, gutterPaddingPx: gutterPaddingPx,
            viewportSize: sourceClipExtentPx, scrollTargetWindowId: scrollTargetWindowId,
            smoothScrollOffsetPx: smoothScrollOffsetPx
        )
        let quadPassCounts = [bgQuads.count] + guidePassCounts
            + [semanticOverlayQuads.count, textMarkQuads.count, gutterChromeQuads.count]
            + [gutterMarkQuads.count]
        let bufferDemand: NativeDrawBufferDemand
        do {
            bufferDemand = try NativeDrawBufferDemand.checked(
                lineCount: lineInstances.count + gutterMarkInstances.count, lineStride: MemoryLayout<LineGPU>.stride,
                quadPassCounts: quadPassCounts, quadStride: MemoryLayout<QuadGPU>.stride,
                quadBufferCount: Self.quadBufferFrameCount,
                alignment: Self.quadBufferOffsetAlignment,
                limit: resourcePolicy.aggregateDrawBufferBytes,
                deviceLimit: device.maxBufferLength,
                frameSequence: presentationInputSeq
            )
        } catch let failure as NativePresentationFailure {
            recordNativeFailure(failure, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        } catch {
            recordNativeFailure(NativePresentationFailure(
                phase: .buffers, dimension: .arithmetic,
                frameSequence: presentationInputSeq, reason: .overflow
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        let candidateInstanceBuffer: MTLBuffer?
        if bufferDemand.lineBytes > 0 {
            if lineBufferSlotBytes[nativeFrameSlot] < bufferDemand.lineBytes || lineBufferSlots[nativeFrameSlot] == nil {
                guard let buffer = factories.makeBuffer(device, bufferDemand.lineBytes, .storageModeShared) else {
                    recordNativeFailure(NativePresentationFailure(
                        phase: .buffers, dimension: .lineBuffer,
                        requested: bufferDemand.lineBytes,
                        frameSequence: presentationInputSeq, reason: .allocation
                    ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                    return .failed
                }
                lineBufferSlots[nativeFrameSlot] = buffer
                lineBufferSlotBytes[nativeFrameSlot] = bufferDemand.lineBytes
            }
            candidateInstanceBuffer = lineBufferSlots[nativeFrameSlot]
        } else {
            candidateInstanceBuffer = nil
        }
        var candidateQuadBuffers: [MTLBuffer] = []
        if bufferDemand.quadBytesPerBuffer > 0 {
            if quadBufferSlotBytes[nativeFrameSlot] < bufferDemand.quadBytesPerBuffer || quadBufferSlots[nativeFrameSlot].count != Self.quadBufferFrameCount {
                var allocatedBuffers: [MTLBuffer] = []
                let dimensions: [NativeRenderResourceDimension] = [.quadBuffer0, .quadBuffer1, .quadBuffer2]
                for index in 0..<Self.quadBufferFrameCount {
                    guard let buffer = factories.makeBuffer(device, bufferDemand.quadBytesPerBuffer,
                                                            .storageModeShared) else {
                        recordNativeFailure(NativePresentationFailure(
                            phase: .buffers, dimension: dimensions[index],
                            requested: bufferDemand.quadBytesPerBuffer,
                            frameSequence: presentationInputSeq, reason: .allocation
                        ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                        return .failed
                    }
                    allocatedBuffers.append(buffer)
                }
                quadBufferSlots[nativeFrameSlot] = allocatedBuffers
                quadBufferSlotBytes[nativeFrameSlot] = bufferDemand.quadBytesPerBuffer
            }
            candidateQuadBuffers = quadBufferSlots[nativeFrameSlot]
        }

        // Render into a private candidate image. The drawable remains untouched
        // until this command has completed successfully.
        guard viewportSize.width.isFinite, viewportSize.height.isFinite,
              viewportSize.width > 0, viewportSize.height > 0 else {
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .renderTarget,
                frameSequence: presentationInputSeq, reason: .overflow
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        let deviceDimensionLimit = nativeDeviceTextureDimensionLimit(device)
        let targetWidthLimit = min(resourcePolicy.textureWidth, deviceDimensionLimit)
        let targetHeightLimit = min(resourcePolicy.textureHeight, deviceDimensionLimit)
        guard viewportSize.width <= CGFloat(targetWidthLimit) else {
            let requested = viewportSize.width <= CGFloat(Int32.max)
                ? Int(viewportSize.width.rounded(.up)) : nil
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .textureWidth,
                requested: requested, limit: targetWidthLimit,
                frameSequence: presentationInputSeq, reason: .limit
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        guard viewportSize.height <= CGFloat(targetHeightLimit) else {
            let requested = viewportSize.height <= CGFloat(Int32.max)
                ? Int(viewportSize.height.rounded(.up)) : nil
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .textureHeight,
                requested: requested, limit: targetHeightLimit,
                frameSequence: presentationInputSeq, reason: .limit
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        let targetWidth = Int(viewportSize.width.rounded(.up))
        let targetHeight = Int(viewportSize.height.rounded(.up))
        let targetDemand: NativeRenderTargetDemand
        do {
            targetDemand = try NativeRenderTargetDemand.checked(
                width: targetWidth, height: targetHeight,
                policy: resourcePolicy,
                deviceTextureDimension: nativeDeviceTextureDimensionLimit(device),
                frameSequence: presentationInputSeq
            )
        } catch let failure as NativePresentationFailure {
            recordNativeFailure(failure, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        } catch {
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .arithmetic,
                frameSequence: presentationInputSeq, reason: .overflow
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        if renderTargetSlots[nativeFrameSlot] == nil || renderTargetSlotSizes[nativeFrameSlot].width != targetDemand.width || renderTargetSlotSizes[nativeFrameSlot].height != targetDemand.height {
            let targetDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm_srgb,
                width: targetDemand.width,
                height: targetDemand.height,
                mipmapped: false
            )
            targetDescriptor.usage = .renderTarget
            targetDescriptor.storageMode = .private
            guard let renderTarget = factories.makeTexture(device, targetDescriptor) else {
                recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .renderTarget,
                    requested: targetDemand.byteCount, limit: resourcePolicy.renderTargetBytes,
                    frameSequence: presentationInputSeq, reason: .allocation
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return .failed
            }
            renderTargetSlots[nativeFrameSlot] = renderTarget
            renderTargetSlotSizes[nativeFrameSlot] = (targetDemand.width, targetDemand.height)
        }
        guard let candidateRenderTarget = renderTargetSlots[nativeFrameSlot] else {
            recordNativeFailure(NativePresentationFailure(
                phase: .drawable, dimension: .renderTarget,
                requested: targetDemand.byteCount, limit: resourcePolicy.renderTargetBytes,
                frameSequence: presentationInputSeq, reason: .allocation
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // Set up the offscreen render pass.
        let renderDesc = MTLRenderPassDescriptor()
        renderDesc.colorAttachments[0].texture = candidateRenderTarget
        renderDesc.colorAttachments[0].loadAction = .clear
        renderDesc.colorAttachments[0].storeAction = .store
        renderDesc.colorAttachments[0].clearColor = renderingPrompt
            ? MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            : clearColor

        guard let cmdBuf = factories.makeCommandBuffer(commandQueue) else {
            recordNativeFailure(NativePresentationFailure(
                phase: .command, dimension: .commandBuffer,
                frameSequence: presentationInputSeq, reason: .unavailable
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }
        guard let encoder = factories.makeEncoder(cmdBuf, renderDesc) else {
            recordNativeFailure(NativePresentationFailure(
                phase: .command, dimension: .encoder,
                frameSequence: presentationInputSeq, reason: .unavailable
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        // The reservation selected one free frame slot without blocking AppKit.
        // Every early return above releases that exact reservation.
        var candidateQuadWriteOffset = 0
        let candidateQuadBuffer = candidateQuadBuffers.first

        // Scroll prediction is baked into pane content. The one app-layer prompt
        // translation applies uniformly to every pass, with one aperture scissor.
        var uniforms = CTUniformsGPU(
            viewportSize: SIMD2<Float>(Float(viewportSize.width), Float(viewportSize.height)),
            scrollOffset: SIMD2<Float>(
                -Float(promptTransform?.offset.x ?? 0) * scale,
                -Float(promptTransform?.offset.y ?? 0) * scale
            )
        )
        if let clip = promptTransform?.clip.intersection(
            CGRect(x: 0, y: 0, width: viewportSize.width / CGFloat(scale), height: viewportSize.height / CGFloat(scale))
        ), !clip.isNull, !clip.isEmpty {
            encoder.setScissorRect(MTLScissorRect(
                x: Int(ceil(clip.minX * CGFloat(scale))), y: Int(ceil(clip.minY * CGFloat(scale))),
                width: max(1, Int(floor(clip.maxX * CGFloat(scale))) - Int(ceil(clip.minX * CGFloat(scale)))),
                height: max(1, Int(floor(clip.maxY * CGFloat(scale))) - Int(ceil(clip.minY * CGFloat(scale))))
            ))
        }

        // Default fragment params: no corner radius (sharp rectangles).
        // The cursor draw call overrides this with a nonzero radius.
        var defaultBgParams = BgParamsGPU(scale: scale)
        encoder.setFragmentBytes(&defaultBgParams, length: MemoryLayout<BgParamsGPU>.size, index: 0)

        // Pass 1: Background fills.
        if !bgQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(bgQuads, buffer: candidateQuadBuffer,
                                            writeOffset: &candidateQuadWriteOffset,
                                            encoder: encoder, uniforms: &uniforms)
        }

        // Pass 1.25: Indent guides (vertical lines at indentation levels).
        // Drawn after bg fills but before text, cursor, and selection overlays.
        // When per-line indent levels are available, draw segments only in
        // leading whitespace so guides don't bleed through text content.
        for preparedSurface in preparedSurfaces {
            let surface = preparedSurface.surface
            guard let guideData = preparedSurface.presentedIndentGuides else { continue }

            let gutter = surface.renderGutter
            let paneGeometry = surface.paneGeometry
            let windowContentColOffset = Float(paneGeometry.textRect.col) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
            let windowBounds = CoreTextMetalRenderer.windowHorizontalBounds(
                geometry: paneGeometry,
                gutter: gutter,
                frameCols: frameState.cols,
                cellW: cellW,
                scale: scale,
                viewportWidth: Float(sourceClipExtentPx.width)
            )
            let contentRightPx = windowBounds.x + windowBounds.width
            let lineCellH = displayCellH * scale
            let inactiveFg = colorFromU24(frameState.gutterColors.fg, default: SIMD3<Float>(0.33, 0.33, 0.33))
            let tabW = max(UInt16(guideData.tabWidth), 1)
            let guideScrollLeft = surface.content.scrollLeft
            let guideScrollOffset = CoreTextMetalRenderer.presentationScrollOffset(
                scrollLeft: guideScrollLeft,
                scrollOffsetPx: CoreTextMetalRenderer.smoothScrollOffset(
                    for: guideData.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
            )
            let guideScrollOffsetY = guideScrollOffset.y
            let guideScrollOffsetX = guideScrollOffset.x
            let guideTopY = Float(paneGeometry.textRect.row) * displayCellH * scale
            let guideHeightPx = Float(max(Int(paneGeometry.textRect.height), 0)) * lineCellH
            let guideBottomY = min(guideTopY + guideHeightPx, Float(sourceClipExtentPx.height))
            let textRightPx = contentRightPx

            var guideQuads: [QuadGPU] = []

            if guideData.rows == nil {
                guideQuads.reserveCapacity(guideData.guideCols.count)
                let baseY = guideTopY - guideScrollOffsetY
                for col in guideData.guideCols {
                    let guideX = windowContentColOffset - guideScrollOffsetX + Float(col) * cellW * scale
                    guard let vertical = CoreTextMetalRenderer.clipVerticalQuad(y: baseY, height: guideHeightPx, top: guideTopY, bottom: guideBottomY),
                          let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: guideX, width: 1.0 * scale, left: windowContentColOffset, right: textRightPx) else { continue }
                    let isActive = col == guideData.activeGuideCol
                    var quad = QuadGPU()
                    quad.position = SIMD2<Float>(horizontal.x, vertical.y)
                    quad.size = SIMD2<Float>(horizontal.width, vertical.height)
                    quad.color = inactiveFg
                    quad.alpha = isActive ? 0.4 : 0.15
                    guideQuads.append(quad)
                }
            } else if let guideRows = guideData.rows {
                guideQuads.reserveCapacity(guideData.guideCols.count * guideRows.count)
                for guideRow in guideRows {
                    let lineY = guideTopY + Float(guideRow.presentationRow) * lineCellH - guideScrollOffsetY
                    for col in guideData.guideCols {
                        let guideLevel = col / tabW
                        // Strict < so guides appear only in whitespace, not at the text-start column.
                        guard guideLevel < guideRow.level else { continue }
                        let guideX = windowContentColOffset - guideScrollOffsetX + Float(col) * cellW * scale
                        guard let vertical = CoreTextMetalRenderer.clipVerticalQuad(y: lineY, height: lineCellH, top: guideTopY, bottom: guideBottomY),
                              let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: guideX, width: 1.0 * scale, left: windowContentColOffset, right: textRightPx) else { continue }
                        let isActive = col == guideData.activeGuideCol
                        var quad = QuadGPU()
                        quad.position = SIMD2<Float>(horizontal.x, vertical.y)
                        quad.size = SIMD2<Float>(horizontal.width, vertical.height)
                        quad.color = inactiveFg
                        quad.alpha = isActive ? 0.4 : 0.15
                        guideQuads.append(quad)
                    }
                }
            }

            if !guideQuads.isEmpty {
                encoder.setRenderPipelineState(bgPipeline)
                drawQuadBatches(guideQuads, buffer: candidateQuadBuffer,
                                                writeOffset: &candidateQuadWriteOffset,
                                                encoder: encoder, uniforms: &uniforms)
            }
        }

        // Pass 1.5: Semantic overlay quads (search matches, selection).
        // Drawn after bg fills but before cursor and text so they appear
        // behind text content. Selection and search highlights render as
        // Metal quads instead of being baked into line textures.
        if !semanticOverlayQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(semanticOverlayQuads, buffer: candidateQuadBuffer,
                                            writeOffset: &candidateQuadWriteOffset,
                                            encoder: encoder, uniforms: &uniforms)
        }

        // Pass 2: Cursor background (drawn BEFORE text so text is visible on top).
        // For block cursors, draw the cursor bg here so the text pass composites over it.
        // Beam and underline cursors are drawn AFTER text (pass 5).
        let candidateTextLayout = PresentedTextLayout(panes: textPanes, renderedWindowIDs: Set(surfaces.map(\.windowId)))
        if let surface = activeSurface, surface.residentSemantics == nil, let cursor = surface.content.accessibilityCursor,
           surface.content.scrollPresentation?.canPanHorizontally != true,
           let point = candidateTextLayout.cursor(windowID: surface.windowId, row: cursor.row, utf16: cursor.utf16),
           surface.content.cursorVisible {
            // The layout returns committed coordinates. The cursor passes subtract local offset after animation.
            resolvedCursor = RenderCursor(x: Float(point.x) * scale, y: Float(point.y) * scale, shape: surface.content.cursorShape, windowId: surface.windowId)
        }
        let cursorSurface = resolvedCursor?.windowId.flatMap { id in surfaces.first { $0.windowId == id } }
        rebaseCursorAnimation(scrollX: Float(cursorSurface?.content.scrollLeft ?? 0) * cellW * scale, windowId: resolvedCursor?.windowId)
        let presentedCellSize = CGSize(width: CGFloat(cellW), height: CGFloat(displayCellH))
        let presentedCaret = resolvedCursor.flatMap { cursor -> CGRect? in
            let offset = Self.presentationScrollOffset(
                scrollLeft: cursorSurface?.content.scrollLeft ?? 0,
                scrollOffsetPx: Self.smoothScrollOffset(for: cursor.windowId, targetWindowId: scrollTargetWindowId, scrollOffsetPx: smoothScrollOffsetPx)
            )
            let rect = CGRect(x: CGFloat((cursor.x - offset.x) / scale), y: CGFloat((cursor.y - offset.y) / scale),
                              width: presentedCellSize.width, height: presentedCellSize.height)
            let drawableBounds = CGRect(origin: .zero, size: CGSize(width: viewportSize.width / CGFloat(scale), height: viewportSize.height / CGFloat(scale)))
            let visible = (promptTransform?.rect(rect) ?? rect).intersection(drawableBounds)
            return visible.isNull || visible.isEmpty ? nil : visible
        }
        let candidateGeometry = PresentedEditorGeometry(
            cellSize: presentedCellSize, caret: presentedCaret, ribbonMarks: renderingPrompt ? [] : ribbonMarks
        )
        let renderCursor = animatedCursor(for: resolvedCursor, teleportLineThresholdPx: displayCellH * scale * 50.0)
        if let renderCursor, cursorBlinkVisible, renderCursor.shape == .block {
            let cursorScrollLeft = cursorSurface?.content.scrollLeft ?? 0
            let cursorScrollOffsetPx = CoreTextMetalRenderer.presentationScrollOffset(
                scrollLeft: cursorScrollLeft,
                scrollOffsetPx: CoreTextMetalRenderer.smoothScrollOffset(
                    for: renderCursor.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
            )
            let cursorX = renderCursor.x - cursorScrollOffsetPx.x
            let cursorY = renderCursor.y - cursorScrollOffsetPx.y
            var cursorQuad = QuadGPU()
            let cursorWidth = CoreTextMetalRenderer.snapToPixel(cellW * scale)
            let cursorHeight = CoreTextMetalRenderer.snapToPixel(displayCellH * scale)
            let cursorWindowBounds = cursorSurface.map { surface in
                CoreTextMetalRenderer.textHorizontalBounds(
                    geometry: surface.paneGeometry,
                    gutter: surface.renderGutter,
                    frameCols: frameState.cols,
                    cellW: cellW,
                    scale: scale,
                    gutterLeftMarginPx: gutterLeftMarginPx,
                    gutterPaddingPx: gutterPaddingPx,
                    viewportWidth: Float(sourceClipExtentPx.width)
                )
            }
            let cursorBounds = cursorSurface.flatMap { surface in
                CoreTextMetalRenderer.paneVerticalBounds(
                    geometry: surface.paneGeometry,
                    displayCellH: displayCellH,
                    scale: scale,
                    viewportHeight: Float(sourceClipExtentPx.height)
                )
            }
            var shouldDrawCursor = true
            if let cursorWindowBounds, let cursorBounds {
                if let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: cursorX, width: cursorWidth, left: cursorWindowBounds.x, right: cursorWindowBounds.x + cursorWindowBounds.width), let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: cursorY, height: cursorHeight, top: cursorBounds.top, bottom: cursorBounds.bottom) {
                    cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.x), CoreTextMetalRenderer.snapToPixel(clipped.y))
                    cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.width), CoreTextMetalRenderer.snapToPixel(clipped.height))
                } else {
                    shouldDrawCursor = false
                }
            } else {
                cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(cursorX), CoreTextMetalRenderer.snapToPixel(cursorY))
                cursorQuad.size = SIMD2<Float>(cursorWidth, cursorHeight)
            }
            cursorQuad.color = cursorColor
            cursorQuad.alpha = 1.0

            if shouldDrawCursor {
                var cursorBgParams = BgParamsGPU(cornerRadius: 0.0)
                encoder.setRenderPipelineState(bgPipeline)
                encoder.setVertexBytes(&cursorQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                encoder.setFragmentBytes(&cursorBgParams, length: MemoryLayout<BgParamsGPU>.size, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            }

            // Restore default (no rounding) for subsequent draws.
            encoder.setFragmentBytes(&defaultBgParams, length: MemoryLayout<BgParamsGPU>.size, index: 0)
        }

        // Pass 3: Line textures — one instanced draw call with the atlas texture.
        if let atlasTexture = candidateAtlas.texture, let buffer = candidateInstanceBuffer {
            drawLineTextures(lineInstances, in: buffer, byteOffset: 0,
                             texture: atlasTexture, encoder: encoder, uniforms: &uniforms)
        }

        // Pass 3.5: Text marks drawn after the block caret and glyphs.
        // Diagnostics stay below the glyphs; the exact hover source marks their top edge.
        if !textMarkQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(textMarkQuads, buffer: candidateQuadBuffer,
                                            writeOffset: &candidateQuadWriteOffset,
                                            encoder: encoder, uniforms: &uniforms)
        }

        // Pass 4/5: Gutter gap fills and separator lines.
        if !gutterChromeQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(gutterChromeQuads, buffer: candidateQuadBuffer,
                                            writeOffset: &candidateQuadWriteOffset,
                                            encoder: encoder, uniforms: &uniforms)
        }

        // Paint marks over the opaque gutter gap, which intentionally still masks text overflow.
        if !gutterMarkQuads.isEmpty {
            encoder.setRenderPipelineState(bgPipeline)
            drawQuadBatches(gutterMarkQuads, buffer: candidateQuadBuffer,
                            writeOffset: &candidateQuadWriteOffset, encoder: encoder, uniforms: &uniforms)
        }
        if let atlasTexture = candidateAtlas.texture, let buffer = candidateInstanceBuffer {
            drawLineTextures(gutterMarkInstances, in: buffer,
                             byteOffset: lineInstances.count * MemoryLayout<LineGPU>.stride,
                             texture: atlasTexture, encoder: encoder, uniforms: &uniforms)
        }

        // Pass 5.5: Split separators (vertical lines between split panes,
        // horizontal bars with centered filenames for horizontal splits).
        if !renderingPrompt, metadata.splitBorderColor != 0 {
            let sepColor = colorFromU24(metadata.splitBorderColor, default: SIMD3<Float>(0.3, 0.3, 0.3))

            // Vertical separators: 1px-wide lines spanning startRow..endRow
            for vert in metadata.verticalSeparators {
                let sepX = Float(vert.col) * cellW * scale
                let sepY = Float(vert.startRow) * displayCellH * scale
                let sepH = Float(vert.endRow &- vert.startRow &+ 1) * displayCellH * scale

                var vertQuad = QuadGPU()
                vertQuad.position = SIMD2<Float>(sepX, sepY)
                vertQuad.size = SIMD2<Float>(1.0, sepH)
                vertQuad.color = sepColor
                vertQuad.alpha = 1.0

                encoder.setRenderPipelineState(bgPipeline)
                encoder.setVertexBytes(&vertQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            }

            // Horizontal separators: 1px-high line + centered filename label
            for (separatorIndex, horiz) in metadata.horizontalSeparators.enumerated() {
                let hY = Float(horiz.row) * displayCellH * scale + (displayCellH * scale * 0.5) - 0.5
                let hX = Float(horiz.col) * cellW * scale
                let hW = Float(horiz.width) * cellW * scale

                // Background line spanning the full width
                var horizQuad = QuadGPU()
                horizQuad.position = SIMD2<Float>(hX, hY)
                horizQuad.size = SIMD2<Float>(hW, 1.0)
                horizQuad.color = sepColor
                horizQuad.alpha = 1.0

                encoder.setRenderPipelineState(bgPipeline)
                encoder.setVertexBytes(&horizQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)

                // Centered filename label rendered as a CoreText texture
                if !horiz.filename.isEmpty, let atlas = atlas, let wcr = windowContentRenderer {
                    let labelHash = horiz.filename.hashValue ^ Int(metadata.splitBorderColor)
                    let labelKey = AtlasKey.splitLabel(row: horiz.row, subIndex: UInt16(min(separatorIndex, Int(UInt16.max))))
                    if let entry = wcr.renderSimpleText(horiz.filename, fg: metadata.splitBorderColor,
                                                         key: labelKey, contentHash: labelHash, atlas: atlas, metrics: &frameMetrics) {
                        // Center the label text within the separator width
                        let labelW = Float(entry.pixelWidth)
                        let centerX = hX + (hW - labelW) * 0.5
                        let labelY = Float(horiz.row) * displayCellH * scale

                        // Small bg fill behind label so it "breaks" the horizontal line.
                        // Clip it to the separator rect so labels in narrow horizontal splits never erase neighboring panes.
                        let padPx: Float = 4.0 * scale
                        if let labelBgBounds = CoreTextMetalRenderer.clipHorizontalRect(x: centerX - padPx, width: labelW + padPx * 2, left: hX, right: hX + hW) {
                            var labelBg = QuadGPU()
                            labelBg.position = SIMD2<Float>(labelBgBounds.x, hY - 1)
                            labelBg.size = SIMD2<Float>(labelBgBounds.width, 3.0)
                            labelBg.color = defaultBg
                            labelBg.alpha = 1.0
                            encoder.setRenderPipelineState(bgPipeline)
                            encoder.setVertexBytes(&labelBg, length: MemoryLayout<QuadGPU>.stride, index: 0)
                            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
                        }

                        // Render the label texture immediately. The main line texture pass has already run by the time split separators are drawn, so queuing this into lineInstances would leave only the background gap visible.
                        let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
                        if var lineGPU = CoreTextMetalRenderer.clippedHorizontalLineGPU(x: centerX, y: labelY, width: Float(entry.pixelWidth), height: Float(entry.pixelHeight), uvOrigin: uvOrigin, uvSize: uvSize, clipLeft: hX, clipRight: hX + hW), let atlasTexture = atlas.texture {
                            encoder.setRenderPipelineState(linePipeline)
                            encoder.setVertexBytes(&lineGPU, length: MemoryLayout<LineGPU>.stride, index: 0)
                            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                            encoder.setFragmentTexture(atlasTexture, index: 0)
                            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
                        }
                    }
                }
            }
        }

        // Pass 6: Cursor overlay for beam and underline shapes.
        // Block cursor is drawn in pass 2 (before text) so text shows on top.
        // Beam and underline are drawn AFTER text so they overlay it.
        if let renderCursor, cursorBlinkVisible, renderCursor.shape != .block {
            let cursorScrollLeft = cursorSurface?.content.scrollLeft ?? 0
            let cursorScrollOffsetPx = CoreTextMetalRenderer.presentationScrollOffset(
                scrollLeft: cursorScrollLeft,
                scrollOffsetPx: CoreTextMetalRenderer.smoothScrollOffset(
                    for: renderCursor.windowId,
                    targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
            )
            let cursorX = renderCursor.x - cursorScrollOffsetPx.x
            let cursorY = renderCursor.y - cursorScrollOffsetPx.y
            let cursorWindowBounds = cursorSurface.map { surface in
                CoreTextMetalRenderer.textHorizontalBounds(
                    geometry: surface.paneGeometry,
                    gutter: surface.renderGutter,
                    frameCols: frameState.cols,
                    cellW: cellW,
                    scale: scale,
                    gutterLeftMarginPx: gutterLeftMarginPx,
                    gutterPaddingPx: gutterPaddingPx,
                    viewportWidth: Float(sourceClipExtentPx.width)
                )
            }
            var cursorQuad = QuadGPU()
            cursorQuad.color = cursorColor
            cursorQuad.alpha = 1.0
            var shouldDrawCursor = true

            let cursorBounds = cursorSurface.flatMap { surface in
                CoreTextMetalRenderer.paneVerticalBounds(
                    geometry: surface.paneGeometry,
                    displayCellH: displayCellH,
                    scale: scale,
                    viewportHeight: Float(sourceClipExtentPx.height)
                )
            }

            switch renderCursor.shape {
            case .block:
                break  // Handled in pass 2.

            case .beam:
                let beamWidth: Float = 2.0 * scale
                let beamHeight = CoreTextMetalRenderer.snapToPixel(displayCellH * scale)
                if let cursorWindowBounds, let cursorBounds {
                    if let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: cursorX, width: beamWidth, left: cursorWindowBounds.x, right: cursorWindowBounds.x + cursorWindowBounds.width), let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: cursorY, height: beamHeight, top: cursorBounds.top, bottom: cursorBounds.bottom) {
                        cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.x), CoreTextMetalRenderer.snapToPixel(clipped.y))
                        cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.width), CoreTextMetalRenderer.snapToPixel(clipped.height))
                    } else {
                        shouldDrawCursor = false
                    }
                } else {
                    cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(cursorX), CoreTextMetalRenderer.snapToPixel(cursorY))
                    cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(beamWidth), beamHeight)
                }

            case .underline:
                let ulHeight: Float = 2.0 * scale
                let cellBottom = cursorY + displayCellH * scale
                if let cursorWindowBounds, let cursorBounds {
                    if let horizontal = CoreTextMetalRenderer.clipHorizontalRect(x: cursorX, width: cellW * scale, left: cursorWindowBounds.x, right: cursorWindowBounds.x + cursorWindowBounds.width), let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: cellBottom - ulHeight, height: ulHeight, top: cursorBounds.top, bottom: cursorBounds.bottom) {
                        cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.x), CoreTextMetalRenderer.snapToPixel(clipped.y))
                        cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(horizontal.width), CoreTextMetalRenderer.snapToPixel(clipped.height))
                    } else {
                        shouldDrawCursor = false
                    }
                } else {
                    cursorQuad.position = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(cursorX), CoreTextMetalRenderer.snapToPixel(cellBottom - ulHeight))
                    cursorQuad.size = SIMD2<Float>(CoreTextMetalRenderer.snapToPixel(cellW * scale), CoreTextMetalRenderer.snapToPixel(ulHeight))
                }
            }

            if shouldDrawCursor {
                encoder.setRenderPipelineState(bgPipeline)
                encoder.setVertexBytes(&cursorQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            }
        }

        // Pass 7: Scroll indicator (overlay scrollbar).
        // A thin rect on the right edge showing viewport position within the document.
        // Only shown when the document is taller than the viewport.
        let localTransform = presentationWindowId.map {
            EditorLocalPresentationTransform(
                windowId: $0,
                offset: CGPoint(x: CGFloat(scrollOffset.x), y: CGFloat(scrollOffset.y))
            )
        }
        let scrollMetrics = (renderingPrompt ? nil : activeSurface).flatMap {
            EditorScrollTrack.metrics(
                surface: $0, localTransform: localTransform,
                rowPitch: CGFloat(displayCellH)
            )
        }

        if let scrollMetrics,
           let thumb = EditorScrollTrack.thumb(
               viewHeight: viewportSize.height / CGFloat(scale),
               metrics: scrollMetrics
           ),
           scrollIndicatorAlpha > 0 {
            let viewportH = Float(viewportSize.height)
            let indicatorWidth: Float = 6.0 * scale
            let indicatorMargin: Float = 2.0 * scale
            let trackHeight = viewportH

            let thumbHeight = Float(thumb.height) * scale
            let thumbY = Float(thumb.y) * scale

            let thumbX = Float(viewportSize.width) - indicatorWidth - indicatorMargin

            var trackQuad = QuadGPU()
            trackQuad.position = SIMD2<Float>(thumbX - indicatorMargin, 0)
            trackQuad.size = SIMD2<Float>(indicatorWidth + indicatorMargin * 2, trackHeight)
            trackQuad.color = defaultBg
            trackQuad.alpha = scrollIndicatorAlpha

            encoder.setRenderPipelineState(bgPipeline)
            encoder.setVertexBytes(&trackQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)

            var scrollQuad = QuadGPU()
            scrollQuad.position = SIMD2<Float>(thumbX, thumbY)
            scrollQuad.size = SIMD2<Float>(indicatorWidth, thumbHeight)
            // Use gutter fg color at reduced alpha for the indicator.
            scrollQuad.color = colorFromU24(frameState.scrollIndicatorColor, default: SIMD3<Float>(0.4, 0.4, 0.4))
            scrollQuad.alpha = 0.4 * scrollIndicatorAlpha

            encoder.setVertexBytes(&scrollQuad, length: MemoryLayout<QuadGPU>.stride, index: 0)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
        }

        if let atlas {
            frameMetrics.textureUploads = atlas.frameTextureUploads
            frameMetrics.textureUploadBytes = atlas.frameTextureUploadBytes
        }
        factories.observeFrameMetrics(frameMetrics)

        if let failure = windowContentRenderer?.nativePresentationFailure ?? candidateAtlas.nativePresentationFailure {
            encoder.endEncoding()
            recordNativeFailure(failure, frameSequence: presentationInputSeq,
                                latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        if let aperture = promptTransform?.clip {
            encodeNativeDisplayProbeMark(generation: generation, aperture: aperture, viewport: uniforms.viewportSize,
                                         scale: scale, encoder: encoder, pipeline: bgPipeline)
        }

        // Submit only the offscreen render. The drawable is neither written nor
        // registered for presentation until this command completes successfully.
        encoder.endEncoding()
        do {
            try factories.preSubmit(cmdBuf)
        } catch {
            recordNativeFailure(NativePresentationFailure(
                phase: .submission, dimension: .submission,
                frameSequence: presentationInputSeq, reason: .submission
            ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
            return .failed
        }

        let commitTime = CACurrentMediaTime()
        let candidateInstanceSlots = lineInstances.count
        let candidateQuadCapacity = bufferDemand.quadBytesPerBuffer / MemoryLayout<QuadGPU>.stride
        let surfaceIsCurrent: @MainActor @Sendable () -> Bool = {
            guard let reason = presentationDiscardReason() else { return true }
            latencyRecorder?.discard(seq: presentationInputSeq, reason: reason)
            return false
        }
        let finish: @MainActor @Sendable (NativeDrawAttemptOutcome) -> Void = { [weak self] outcome in
            self?.retirePresentationGeneration(generation)
            onAttemptFinished(outcome)
        }
        let discardSuperseded: @MainActor @Sendable (CoreTextMetalRenderer) -> Void = { renderer in
            latencyRecorder?.discard(seq: presentationInputSeq, reason: .superseded)
            renderer.presentationMetrics?.discard(
                domain: .editor, outcome: .superseded, frame: presentationFrame
            )
        }
        let receiveDrawable: NativeDrawableReply = { [weak self] drawable in
            var presentationSubmitted = false
            defer { if !presentationSubmitted { finish(.retired) } }
            guard let self else { return }
            guard surfaceIsCurrent() else { return }
            guard self.configurationEpoch == candidateConfigurationEpoch,
                  generation > self.presentationGeneration.scheduled else {
                discardSuperseded(self)
                return
            }
            guard let drawable else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .drawable,
                    frameSequence: presentationInputSeq, reason: .unavailable
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard drawable.texture.width == candidateRenderTarget.width else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .textureWidth,
                    requested: drawable.texture.width, limit: candidateRenderTarget.width,
                    frameSequence: presentationInputSeq, reason: .mismatch
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard drawable.texture.height == candidateRenderTarget.height else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .textureHeight,
                    requested: drawable.texture.height, limit: candidateRenderTarget.height,
                    frameSequence: presentationInputSeq, reason: .mismatch
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard drawable.texture.pixelFormat == candidateRenderTarget.pixelFormat else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .drawable, dimension: .renderTarget,
                    frameSequence: presentationInputSeq, reason: .mismatch
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard let presentationBuffer = self.factories.makeCommandBuffer(self.commandQueue) else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .command, dimension: .presentationCommandBuffer,
                    frameSequence: presentationInputSeq, reason: .unavailable
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            guard let blit = self.factories.makeBlitEncoder(presentationBuffer) else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .command, dimension: .presentationEncoder,
                    frameSequence: presentationInputSeq, reason: .unavailable
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }
            blit.copy(
                from: candidateRenderTarget,
                sourceSlice: 0, sourceLevel: 0,
                sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                sourceSize: MTLSize(width: candidateRenderTarget.width,
                                    height: candidateRenderTarget.height, depth: 1),
                to: drawable.texture,
                destinationSlice: 0, destinationLevel: 0,
                destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
            )
            blit.endEncoding()
            do {
                try self.factories.prePresentationSubmit(presentationBuffer)
            } catch {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .submission, dimension: .presentationCopy,
                    frameSequence: presentationInputSeq, reason: .submission
                ), latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                return
            }

            self.factories.observeCompletion(presentationBuffer) { [weak self] copied, _ in
                var displayScheduled = false
                var attemptOutcome = NativeDrawAttemptOutcome.retired
                defer { if !displayScheduled { finish(attemptOutcome) } }
                guard let self, surfaceIsCurrent() else { return }
                guard copied else {
                    self.recordNativeFailure(NativePresentationFailure(
                        phase: .completion, dimension: .presentationCopy,
                        frameSequence: presentationInputSeq, reason: .completion
                    ), discardLatency: false, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                    latencyRecorder?.discard(seq: presentationInputSeq, reason: .gpuFailure)
                    return
                }
                guard self.configurationEpoch == candidateConfigurationEpoch,
                      generation > self.presentationGeneration.scheduled else {
                    discardSuperseded(self)
                    return
                }
                guard let scheduleBuffer = self.factories.makeCommandBuffer(self.commandQueue) else {
                    self.recordNativeFailure(NativePresentationFailure(
                        phase: .command, dimension: .presentationSchedule,
                        frameSequence: presentationInputSeq, reason: .unavailable
                    ), resolveReceipt: false, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                    attemptOutcome = .displayFailed
                    return
                }
                guard self.presentationGeneration.schedule(generation) else {
                    discardSuperseded(self)
                    return
                }

                let presentedTextLayout = if let promptTransform {
                    PresentedTextLayout(
                        panes: candidateTextLayout.panes, promptTransform: promptTransform,
                        renderedWindowIDs: candidateTextLayout.renderedWindowIDs
                    )
                } else {
                    candidateTextLayout
                }
                self.displayReceipts[generation] = DisplayReceiptWait { [weak self] receipt in
                    guard let self, surfaceIsCurrent(), self.configurationEpoch == candidateConfigurationEpoch,
                          generation > self.lastDisplayedInteractionGeneration else {
                        finish(.retired)
                        return
                    }
                    switch receipt {
                    case .reported(let timestamp) where timestamp > 0:
                        self.lastDisplayedInteractionGeneration = generation
                        if ProcessInfo.processInfo.environment["MINGA_STARTUP_TIMER"] == "1" {
                            recordStartupPhase("drawable_presented", frameSequence: presentationFrame.frameSeq,
                                               presentedTime: timestamp)
                        }
                        onInteractionPresented(presentedSnapshot, presentedTextLayout, candidateGeometry)
                        finish(.retired)
                        self.retireDisplayWaits(olderThan: generation)
                    case .reported:
                        finish(.displayFailed)
                    case .expired:
                        traceNativeActivation("expired generation=\(generation)")
                        os_signpost(.event, log: renderLog, name: "DisplayReceiptExpired",
                                    signpostID: renderSignpostID, "frame=%{public}u generation=%{public}llu",
                                    presentationFrame.frameSeq, generation)
                        finish(.displayFailed)
                    case .invalidated:
                        finish(.retired)
                    }
                }
                traceNativeActivation("register generation=\(generation) drawable=\(drawable.drawableID) frame=\(presentationFrame.frameSeq)")
                recordNativeDisplayProbeDrawable(drawable, generation: generation, frame: presentationFrame.frameSeq,
                                                 connection: connectionID, epoch: candidateConfigurationEpoch)
                self.factories.observeDisplay(drawable) { [weak self] timestamp in
                    recordNativeDisplayProbe("actor_receipt generation=\(generation) presented_time=\(timestamp)")
                    self?.receiveDisplayReceipt(timestamp, generation: generation)
                }

                displayScheduled = true
                self.factories.schedulePresentation(scheduleBuffer, drawable) { [weak self] completed, status in
                    guard let self, surfaceIsCurrent() else {
                        finish(.retired)
                        return
                    }
                    guard self.configurationEpoch == candidateConfigurationEpoch else {
                        discardSuperseded(self)
                        finish(.retired)
                        return
                    }
                    guard completed else {
                        self.recordNativeFailure(NativePresentationFailure(
                            phase: .completion, dimension: .presentationSchedule,
                            frameSequence: presentationInputSeq, reason: .completion
                        ), discardLatency: false, resolveReceipt: false,
                           latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                        latencyRecorder?.discard(seq: presentationInputSeq, reason: .gpuFailure)
                        os_signpost(.event, log: renderLog, name: "PresentationScheduleFailed",
                                    signpostID: renderSignpostID, "status=%{public}d", status)
                        finish(.displayFailed)
                        return
                    }
                    if self.presentationGeneration.complete(generation) {
                        self.atlas = candidateAtlas
                        self.bitmapRasterizer = candidateRasterizer
                        self.windowContentRenderer = candidateWindowRenderer
                        self.atlasFullRefreshIdentities = candidateFullRefreshIdentities
                        self.instanceBuffer = candidateInstanceBuffer
                        self.maxInstanceSlots = candidateInstanceSlots
                        self.quadBuffers = candidateQuadBuffers
                        self.quadBufferCapacity = candidateQuadCapacity
                        self.lastCompletedPresentationGeneration = generation
                        latencyRecorder?.markPresented(seq: presentationInputSeq)
                        self.presentationMetrics?.recordMetalPresented(presentationFrame: presentationFrame)
                        onPresented(presentedSnapshot)
                        os_signpost(.event, log: renderLog, name: "PresentationComplete",
                                    signpostID: renderSignpostID, "input=%{public}u", presentationInputSeq)
                    } else {
                        discardSuperseded(self)
                    }
                    if surfaceIsCurrent(), self.configurationEpoch == candidateConfigurationEpoch {
                        self.waitForDisplayReceipt(generation)
                    } else {
                        finish(.retired)
                    }
                }
            }
            presentationSubmitted = true
            presentationBuffer.commit()
            self.presentationMetrics?.recordMetalSubmission(presentationFrame: presentationFrame)
            os_signpost(.event, log: renderLog, name: "MetalPresentationSubmit", signpostID: renderSignpostID,
                        "input=%{public}u frame=%{public}u", presentationInputSeq,
                        presentationFrame.frameSeq)
        }
        factories.observeCompletion(cmdBuf) { [weak self] completed, status in
            var requestedDrawable = false
            defer { if !requestedDrawable { finish(.retired) } }
            guard let self, surfaceIsCurrent() else { return }
            let completionLatencyMs = (CACurrentMediaTime() - commitTime) * 1000.0
            os_signpost(.event, log: renderLog, name: "GPU Timing", signpostID: renderSignpostID,
                        "commit_to_complete_ms=%{public}.3f", completionLatencyMs)
            guard completed else {
                self.recordNativeFailure(NativePresentationFailure(
                    phase: .completion, dimension: .completion,
                    frameSequence: presentationInputSeq, reason: .completion
                ), discardLatency: false, latencyRecorder: latencyRecorder, presentationFrame: presentationFrame)
                latencyRecorder?.discard(seq: presentationInputSeq, reason: .gpuFailure)
                os_signpost(.event, log: renderLog, name: "PresentationDropped", signpostID: renderSignpostID,
                            "input=%{public}u status=%{public}d", presentationInputSeq, status)
                return
            }
            guard self.configurationEpoch == candidateConfigurationEpoch,
                  generation > self.presentationGeneration.scheduled else {
                discardSuperseded(self)
                return
            }
            // Keep the native slot and text attempt reserved across the layer-pool wait.
            requestedDrawable = true
            acquireDrawable(receiveDrawable)
        }
        submitted = true
        cmdBuf.commit()
        latencyRecorder?.markSubmitted(seq: presentationInputSeq)
        os_signpost(.event, log: renderLog, name: "MetalSubmit", signpostID: renderSignpostID,
                    "input=%{public}u", presentationInputSeq)
        return .submitted
    }

    func activeResourceSnapshot() -> NativeActiveResourceSnapshot {
        NativeActiveResourceSnapshot(
            atlas: atlas.map(ObjectIdentifier.init), allocator: atlas?.allocator,
            texture: atlas?.texture.map(ObjectIdentifier.init),
            windowRenderer: windowContentRenderer.map(ObjectIdentifier.init),
            rasterizer: bitmapRasterizer.map(ObjectIdentifier.init),
            lineBuffer: instanceBuffer.map(ObjectIdentifier.init),
            quadBuffers: quadBuffers.map(ObjectIdentifier.init),
            completedGeneration: lastCompletedPresentationGeneration
        )
    }

    var inFlightPresentationCount: Int { presentationGeneration.inFlightCount }

    private func receiveDisplayReceipt(_ timestamp: CFTimeInterval, generation: UInt64) {
        traceNativeActivation("actor_callback generation=\(generation) presented_time=\(timestamp)")
        switch displayReceipts[generation]?.state {
        case .scheduling(nil):
            displayReceipts[generation]?.state = .scheduling(timestamp)
        case .waiting(let deadline):
            settleDisplayReceipt(generation, as: .now() < deadline ? .reported(timestamp) : .expired)
        case .scheduling, nil:
            break
        }
    }

    private func waitForDisplayReceipt(_ generation: UInt64) {
        guard case .scheduling(let alreadyReported) = displayReceipts[generation]?.state else { return }
        traceNativeActivation("gpu_terminal generation=\(generation) early_receipt=\(String(describing: alreadyReported))")
        guard generation > lastDisplayedInteractionGeneration else {
            settleDisplayReceipt(generation, as: .invalidated)
            return
        }
        if let alreadyReported {
            settleDisplayReceipt(generation, as: .reported(alreadyReported))
        } else {
            // Only GPU-terminal work can expire and release its reusable slot.
            displayReceipts[generation]?.state = .waiting(.now() + Self.displayReceiptTimeout)
            scheduleDisplayReceiptDeadline()
            Self.diagnosticDisplayWaiting?(generation)
        }
    }

    private func scheduleDisplayReceiptDeadline() {
        var next: DispatchTime?
        for receipt in displayReceipts.values {
            guard case .waiting(let deadline) = receipt.state else { continue }
            if next.map({ deadline < $0 }) ?? true { next = deadline }
        }
        guard next != nextDisplayReceiptDeadline else { return }
        nextDisplayReceiptDeadline = next
        displayReceiptTimer.schedule(deadline: next ?? .distantFuture)
    }

    func expireDisplayReceipts(at now: DispatchTime) {
        // A one-shot dispatch timer can fire early. Keep the same deadline armed until it is due.
        if let deadline = nextDisplayReceiptDeadline, now < deadline {
            displayReceiptTimer.schedule(deadline: deadline)
            return
        }
        while let generation = displayReceipts.first(where: {
            guard case .waiting(let deadline) = $0.value.state else { return false }
            return deadline <= now
        })?.key {
            settleDisplayReceipt(generation, as: .expired)
        }
    }

    func cancelPendingDisplayReceipts() { retireDisplayWaits() }

    private func retireDisplayWaits(olderThan generation: UInt64? = nil) {
        while let waitingGeneration = displayReceipts.first(where: { entry in
            guard case .waiting = entry.value.state else { return false }
            return generation.map { entry.key < $0 } ?? true
        })?.key {
            settleDisplayReceipt(waitingGeneration, as: .invalidated)
        }
    }

    private func takeDisplayReceipt(_ generation: UInt64) -> DisplayReceiptWait? {
        let receipt = displayReceipts.removeValue(forKey: generation)
        if let receipt, case .waiting = receipt.state { scheduleDisplayReceiptDeadline() }
        return receipt
    }

    private func settleDisplayReceipt(_ generation: UInt64, as receipt: DisplayReceipt) {
        takeDisplayReceipt(generation)?.settle(receipt)
    }

    private func retirePresentationGeneration(_ generation: UInt64) {
        _ = takeDisplayReceipt(generation)
        let priorCount = presentationGeneration.inFlightCount
        presentationGeneration.retire(generation)
        notifyCapacityAvailableIfNeeded(priorCount: priorCount)
    }

    private func notifyCapacityAvailableIfNeeded(priorCount: Int) {
        guard priorCount == Self.nativeFrameSlotCount,
              presentationGeneration.inFlightCount < priorCount else { return }
        onPresentationCapacityAvailable?()
    }
    private func recordNativeFailure(
        _ failure: NativePresentationFailure,
        frameSequence: UInt32? = nil,
        discardLatency: Bool = true,
        resolveReceipt: Bool = true,
        latencyRecorder: LatencyRecorder?,
        presentationFrame: GUICommittedFrame? = nil
    ) {
        let recorded = NativePresentationFailure(
            phase: failure.phase,
            dimension: failure.dimension,
            requested: failure.requested,
            limit: failure.limit,
            frameSequence: frameSequence ?? failure.frameSequence,
            reason: failure.reason
        )
        lastNativePresentationFailure = recorded
        factories.reportFailure(recorded)
        if discardLatency {
            latencyRecorder?.discard(seq: recorded.frameSequence, reason: .nativeResourceFailure)
        }
        if let presentationFrame {
            let outcome: GUIFramePresentationMetrics.Outcome =
                recorded.reason == .unavailable ? .unavailable : .failed
            presentationMetrics?.discard(
                domain: .editor, outcome: outcome, frame: presentationFrame
            )
            guard resolveReceipt else { return }
            let receiptOutcome: NativeOperationResult.Outcome =
                recorded.reason == .unavailable ? .unavailable : .presentationFailed
            onNativePresentationFailure?(presentationFrame, receiptOutcome)
        }
    }

    // MARK: - Native Gutter Rendering

    /// Renders line numbers and signs natively from structured gutter data.
    ///
    /// Line numbers are rendered as CTLine textures through the existing
    /// WindowContentRenderer. Git signs are drawn as colored Metal quads.
    /// Diagnostic signs are rendered as CTLine textures.
    private func renderGutterEntries(
        gutter: Wire.WindowGutter,
        cellW: Float, cellH: Float, scale: Float,
        frameState: FrameState,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportWidthPx: Float,
        isMouseInGutter: Bool,
        gutterHoverWindowId: UInt16?,
        gutterHoverRowIndex: Int?,
        scrollOffsetY: Float,
        slice: RendererRowSlice,
        rowStore: ResidentRowStore,
        atlas: LineTextureAtlas,
        windowRenderer: WindowContentRenderer,
        bgQuads: inout [QuadGPU],
        lineInstances: inout [LineGPU],
        gutterMarkInstances: inout [LineGPU],
        gutterMarkQuads: inout [QuadGPU],
        ribbonMarks: inout [PresentedEditorGeometry.RibbonMark]
    ) {
        let signColWidth = Int(gutter.signColWidth)
        let baseRow = gutter.contentRow
        let baseCol = gutter.contentCol

        let clipTop = Float(gutter.contentRow) * cellH * scale
        let clipBottom = Float(gutter.contentRow + gutter.contentHeight) * cellH * scale
        var firstVisibleSourceRow = true
        var twistClipTop = clipTop

        for (offset, row) in slice.rows.enumerated() {
            let rowIndex = slice.range.lowerBound + offset
            let presentationRow = offset - slice.overscanBeforeRows
            let atlasRow = UInt16(clamping: offset)
            let rowY = (Float(baseRow) + Float(presentationRow)) * cellH * scale - scrollOffsetY
            guard CoreTextMetalRenderer.clipVerticalQuad(y: rowY, height: cellH * scale, top: clipTop, bottom: clipBottom) != nil else { continue }
            let yPos = rowY
            let xOffset = Float(baseCol) * cellW * scale + gutterLeftMarginPx
            let foldX = xOffset + Float(Self.foldColumnOffset(lineNumberWidth: gutter.lineNumberWidth)) * cellW * scale

            // Use the code-facing point gap without moving the sign, line number or text rectangles.
            if let authorship = gutter.authorship, row.showsSourceText {
                let continuation = row.rowType == .wrapContinuation
                let pin = firstVisibleSourceRow
                firstVisibleSourceRow = false
                if let mark = authorship.region(at: row.bufLine, pin: pin, continuation: continuation) {
                    let pinned = pin && mark.head && (continuation || mark.region.firstLine < row.bufLine)
                    let markWidth = max(Int((10 * scale).rounded(.down)), 1)
                    let prefix = Float(signColWidth + Int(gutter.lineNumberWidth)) * cellW * scale
                    let x = xOffset + prefix + (gutterPaddingPx - Float(markWidth)) / 2
                    if pinned && yPos > clipTop,
                       let body = renderGutterTwist(
                           mark: (mark.region, false, mark.shared), line: row.bufLine, pinned: false,
                           windowId: gutter.windowId, background: frameState.defaultBg,
                           x: x, y: yPos, width: markWidth, height: cellH * scale,
                           clipTop: clipTop + cellH * scale, clipBottom: clipBottom, atlas: atlas,
                           windowRenderer: windowRenderer, bgQuads: &gutterMarkQuads, lineInstances: &gutterMarkInstances
                       ) {
                        ribbonMarks.append(.init(
                            rect: CGRect(x: CGFloat(x / scale), y: CGFloat(body.y / scale),
                                         width: CGFloat(Float(markWidth) / scale), height: CGFloat(body.height / scale)),
                            head: nil
                        ))
                    }
                    if let painted = renderGutterTwist(
                        mark: mark, line: row.bufLine, pinned: pinned, windowId: gutter.windowId,
                        background: frameState.defaultBg,
                        x: x, y: pinned ? clipTop : yPos, width: markWidth, height: cellH * scale,
                        clipTop: twistClipTop, clipBottom: clipBottom, atlas: atlas,
                        windowRenderer: windowRenderer, bgQuads: &gutterMarkQuads, lineInstances: &gutterMarkInstances
                    ) {
                        let head: PresentedEditorGeometry.ReviewHead? = if mark.head,
                            mark.region.role == .pending || mark.region.role == .deletion {
                            .init(windowID: gutter.windowId, gutterRevision: authorship.revision,
                                  kind: mark.region.role == .pending ? .pending : .deletion,
                                  unit: mark.region.unit, sourceLine: mark.region.firstLine, byteColumn: mark.region.firstColumn)
                        } else {
                            nil
                        }
                        ribbonMarks.append(.init(
                            rect: CGRect(x: CGFloat(x / scale), y: CGFloat(painted.y / scale),
                                         width: CGFloat(Float(markWidth) / scale), height: CGFloat(painted.height / scale)),
                            head: head
                        ))
                        // Following scrolled rows may reach into the sticky row. They
                        // must not paint over the head or its physical input target.
                        if pinned { twistClipTop = clipTop + cellH * scale }
                    }
                }
            }

            guard let entry = gutter.entries.entry(visualRow: row, rowIndex: rowIndex) else { continue }

            // Keep signs to the right of the digits and dedicated fold control.
            if signColWidth > 0 {
                renderGutterSign(
                    entry: entry, windowId: gutter.windowId, atlasRow: atlasRow, yPos: yPos,
                    xOffset: foldX + (signColWidth >= 3 ? cellW * scale : 0),
                    cellW: cellW, cellH: cellH, scale: scale,
                    frameState: frameState,
                    clipTop: clipTop, clipBottom: clipBottom,
                    atlas: atlas, windowRenderer: windowRenderer,
                    bgQuads: &bgQuads, lineInstances: &lineInstances
                )
            }

            // The fold control has its own cell and never displaces a sign.
            if signColWidth >= 3 {
                appendFoldRangeHighlight(
                    entry: entry, rowIndex: rowIndex, store: rowStore, yPos: yPos,
                    gutter: gutter, xOffset: xOffset,
                    signColWidth: signColWidth,
                    cellW: cellW, cellH: cellH, scale: scale,
                    frameState: frameState,
                    gutterPaddingPx: gutterPaddingPx,
                    viewportWidthPx: viewportWidthPx,
                    gutterHoverWindowId: gutterHoverWindowId,
                    gutterHoverRowIndex: gutterHoverRowIndex,
                            clipTop: clipTop, clipBottom: clipBottom,
                    bgQuads: &bgQuads,
                )

                renderGutterFoldIndicator(
                    entry: entry, yPos: yPos, foldX: foldX,
                    cellW: cellW, cellH: cellH, scale: scale,
                    frameState: frameState,
                    isMouseInGutter: isMouseInGutter,
                    gutterHoverWindowId: gutterHoverWindowId,
                    gutter: gutter,
                            clipTop: clipTop, clipBottom: clipBottom,
                    bgQuads: &bgQuads,
                )
            }

            // Line numbers occupy the first cells of the gutter.
            if gutter.lineNumberStyle != .none && gutter.lineNumberWidth > 0 && shouldRenderLineNumber(for: entry) {
                // A cursor line hidden in a closed fold makes the fold header the cursor line.
                let hidesCursor = row.rowType == .foldStart && row.showsSource(line: gutter.cursorLine)
                renderGutterLineNumber(
                    entry: entry, gutter: gutter,
                    cursorLine: hidesCursor ? entry.bufLine : gutter.cursorLine,
                    atlasRow: atlasRow, yPos: yPos, xOffset: xOffset,
                            cellW: cellW, cellH: cellH, scale: scale,
                            frameState: frameState,
                            clipTop: clipTop, clipBottom: clipBottom,
                    atlas: atlas, windowRenderer: windowRenderer,
                    lineInstances: &lineInstances,
                )
            }
        }
    }

    private func renderGutterTwist(
        mark: (region: Wire.AuthoredGutterRegion, head: Bool, shared: Bool), line: UInt32, pinned: Bool,
        windowId: UInt16, background: UInt32, x: Float, y: Float, width: Int, height: Float,
        clipTop: Float, clipBottom: Float, atlas: LineTextureAtlas, windowRenderer: WindowContentRenderer,
        bgQuads: inout [QuadGPU], lineInstances: inout [LineGPU]
    ) -> (y: Float, height: Float)? {
        let theme = currentThemeColors
        if mark.region.role == .you {
            let humanColor = theme?.roleColorRGB(.you) ?? windowRenderer.defaultFgRGB
            let strandWidth = max(1, Float(width) * 0.15)
            let color = colorFromU24(humanColor, default: .zero)
            let quad = appendClippedGutterQuad(x: x + (Float(width) - strandWidth) / 2, y: y,
                                              width: strandWidth, height: height, color: color, alpha: 1,
                                              clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)
            return quad.map { (y: $0.position.y, height: $0.size.y) }
        }
        let variant: TwistVariant
        if mark.region.role == .kept {
            variant = .kept
        } else if mark.head {
            variant = .head
        } else {
            variant = line == mark.region.lastLine ? .last : .body
        }
        let single = variant == .head && mark.region.firstLine == mark.region.lastLine
        let strand = theme?.roleColorRGB(variant.strand) ?? windowRenderer.defaultFgRGB
        let shadeRole = mark.shared ? TwistVariant.shared.shade : variant.shade
        let shade = shadeRole.flatMap { theme?.roleColorRGB($0) } ?? strand
        guard let entry = windowRenderer.renderGutterTwist(
            variant, singleLine: single, shared: mark.shared, strand: strand, shade: shade, background: background,
            width: width, windowId: windowId, atlas: atlas, metrics: &frameMetrics
        ) else { return nil }
        let (origin, size) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
        let published = appendClippedGutterLine(x: x, y: y, width: Float(entry.pixelWidth), height: height,
                                                uvOrigin: origin, uvSize: size, clipTop: clipTop,
                                                clipBottom: clipBottom, lineInstances: &lineInstances)
        if pinned {
            appendClippedGutterQuad(x: x, y: y + height - 1, width: Float(width), height: 1,
                                    color: .zero, alpha: 0.26, clipTop: clipTop,
                                    clipBottom: clipBottom, quads: &bgQuads)
        }
        return published.map { (y: $0.position.y, height: $0.size.y) }
    }

    private func drawLineTextures(
        _ instances: [LineGPU], in buffer: MTLBuffer, byteOffset: Int, texture: MTLTexture,
        encoder: MTLRenderCommandEncoder, uniforms: inout CTUniformsGPU
    ) {
        guard !instances.isEmpty else { return }
        _ = instances.withUnsafeBytes { bytes in
            memcpy(buffer.contents() + byteOffset, bytes.baseAddress!, bytes.count)
        }
        encoder.setRenderPipelineState(linePipeline)
        encoder.setVertexBuffer(buffer, offset: byteOffset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: instances.count)
    }

    @discardableResult
    private func appendClippedGutterQuad(
        x: Float, y: Float, width: Float, height: Float,
        color: SIMD3<Float>, alpha: Float,
        clipTop: Float, clipBottom: Float,
        quads: inout [QuadGPU]
    ) -> QuadGPU? {
        guard let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: y, height: height, top: clipTop, bottom: clipBottom) else { return nil }
        var quad = QuadGPU()
        quad.position = SIMD2<Float>(x, clipped.y)
        quad.size = SIMD2<Float>(width, clipped.height)
        quad.color = color
        quad.alpha = alpha
        quads.append(quad)
        return quad
    }

    @discardableResult
    private func appendClippedGutterLine(
        x: Float, y: Float, width: Float, height: Float,
        uvOrigin: SIMD2<Float>, uvSize: SIMD2<Float>,
        clipTop: Float, clipBottom: Float,
        lineInstances: inout [LineGPU]
    ) -> LineGPU? {
        guard let clipped = CoreTextMetalRenderer.clipVerticalQuad(y: y, height: height, top: clipTop, bottom: clipBottom) else { return nil }
        let topRatio = height > 0 ? (clipped.y - y) / height : 0
        let visibleRatio = height > 0 ? clipped.height / height : 0
        var lineGPU = LineGPU()
        lineGPU.position = SIMD2<Float>(x, clipped.y)
        lineGPU.size = SIMD2<Float>(width, clipped.height)
        lineGPU.uvOrigin = SIMD2<Float>(uvOrigin.x, uvOrigin.y + uvSize.y * topRatio)
        lineGPU.uvSize = SIMD2<Float>(uvSize.x, uvSize.y * visibleRatio)
        lineInstances.append(lineGPU)
        return lineGPU
    }

    /// Draws themed diagnostic marks and Git bars as quads, and text signs through the atlas.
    private func renderGutterSign(
        entry: Wire.GutterEntry, windowId: UInt16, atlasRow: UInt16, yPos: Float, xOffset: Float,
        cellW: Float, cellH: Float, scale: Float,
        frameState: FrameState,
        clipTop: Float, clipBottom: Float,
        atlas: LineTextureAtlas,
        windowRenderer: WindowContentRenderer,
        bgQuads: inout [QuadGPU],
        lineInstances: inout [LineGPU]
    ) {
        switch entry.signType {
        case .gitAdded:
            let gitBarWidth = round(3.0 * scale)
            appendClippedGutterQuad(x: xOffset, y: yPos, width: gitBarWidth, height: cellH * scale, color: gutterSignColor(entry.signType, frameState: frameState), alpha: 1.0, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)

        case .gitModified:
            let gitBarWidth = round(3.0 * scale)
            appendClippedGutterQuad(x: xOffset, y: yPos, width: gitBarWidth, height: cellH * scale, color: gutterSignColor(entry.signType, frameState: frameState), alpha: 1.0, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)

        case .gitDeleted:
            let barHeight = round(2.0 * scale)
            appendClippedGutterQuad(x: xOffset, y: yPos + cellH * scale - barHeight, width: cellW * 2 * scale, height: barHeight, color: gutterSignColor(entry.signType, frameState: frameState), alpha: 1.0, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)

        case .diagError, .diagWarning:
            let isError = entry.signType == .diagError
            // A 1.5 pt outline needs more than the error bar's 3 pt width.
            let width = (isError ? 3.0 : 4.5) * scale
            let height = 12.0 * scale
            let y = yPos + (cellH * scale - height) / 2
            let top = max(yPos, clipTop)
            let bottom = min(yPos + cellH * scale, clipBottom)
            guard let clipped = Self.clipVerticalQuad(y: y, height: height, top: top, bottom: bottom) else { return }
            var sign = QuadGPU()
            sign.position = SIMD2<Float>(xOffset + (8.0 * scale - width) / 2, clipped.y)
            sign.size = SIMD2<Float>(width, clipped.height)
            sign.color = gutterSignColor(entry.signType, frameState: frameState)
            sign.paint = (isError ? QuadPaint.errorSign : .warningSign).rawValue
            sign.paintOffset.y = clipped.y - y
            bgQuads.append(sign)

        case .gitRemoved, .diagInfo, .diagHint, .diagAdvisory:
            let (text, fg) = gutterTextSignAndColor(entry.signType, frameState: frameState)
            let cacheKey = AtlasKey.diagnosticSign(windowId: windowId, row: atlasRow)
            let contentHash = gutterContentHash(text: text, fg: fg)
            if let entry = windowRenderer.renderSimpleText(text, fg: fg, bold: true,
                                                 key: cacheKey, contentHash: contentHash, atlas: atlas, metrics: &frameMetrics) {
                let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
                appendClippedGutterLine(x: xOffset, y: yPos, width: Float(entry.pixelWidth), height: Float(entry.pixelHeight), uvOrigin: uvOrigin, uvSize: uvSize, clipTop: clipTop, clipBottom: clipBottom, lineInstances: &lineInstances)
            }

        case .annotation:
            // Render annotation icon text with the annotation's custom fg color.
            let text = entry.signText.isEmpty ? "●" : entry.signText
            let fg = entry.signFg
            let cacheKey = AtlasKey.annotationIcon(windowId: windowId, row: atlasRow)
            let contentHash = gutterContentHash(text: text, fg: fg)
            if let atlasEntry = windowRenderer.renderSimpleText(text, fg: fg, bold: false,
                                                      key: cacheKey, contentHash: contentHash, atlas: atlas, metrics: &frameMetrics) {
                let (uvOrigin, uvSize) = atlas.uvForSlot(atlasEntry.slotIndex, pixelWidth: atlasEntry.pixelWidth)
                appendClippedGutterLine(x: xOffset, y: yPos, width: Float(atlasEntry.pixelWidth), height: Float(atlasEntry.pixelHeight), uvOrigin: uvOrigin, uvSize: uvSize, clipTop: clipTop, clipBottom: clipBottom, lineInstances: &lineInstances)
            }

        case .none:
            break
        }
    }

    /// Draws a subtle range highlight while hovering an unfolded fold chevron.
    private func appendFoldRangeHighlight(
        entry: Wire.GutterEntry, rowIndex: Int, store: ResidentRowStore, yPos: Float,
        gutter: Wire.WindowGutter, xOffset: Float,
        signColWidth: Int,
        cellW: Float, cellH: Float, scale: Float,
        frameState: FrameState,
        gutterPaddingPx: Float,
        viewportWidthPx: Float,
        gutterHoverWindowId: UInt16?,
        gutterHoverRowIndex: Int?,
        clipTop: Float, clipBottom: Float,
        bgQuads: inout [QuadGPU],
    ) {
        guard gutterHoverWindowId == gutter.windowId else { return }
        guard gutterHoverRowIndex == rowIndex else { return }
        guard entry.displayType == .foldOpen else { return }
        guard let foldEndLine = entry.foldEndLine, foldEndLine > entry.bufLine else { return }

        let rowsInRange = Self.foldRangeRowCount(
            headerLine: entry.bufLine, foldEndLine: foldEndLine, headerRank: rowIndex, store: store
        )
        guard rowsInRange > 0 else { return }

        let gutterWidth = Float(gutter.lineNumberWidth) + Float(signColWidth)
        let contentX = xOffset + gutterWidth * cellW * scale + gutterPaddingPx
        let windowRightX = (Float(gutter.contentCol) + Float(gutter.contentWidth)) * cellW * scale
        let width = max(0, min(windowRightX, viewportWidthPx) - contentX)
        guard width > 0 else { return }

        appendClippedGutterQuad(x: contentX, y: yPos, width: width, height: Float(rowsInRange) * cellH * scale, color: colorFromU24(frameState.gutterColors.foldFg, default: SIMD3<Float>(0.33, 0.33, 0.33)), alpha: 0.10, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)
    }

    /// Offset of the row the cursor diagnostic follows: the last row of the cursor line, or of the fold header that hides it.
    ///
    /// A hidden cursor line first resolves to its header's line, so the header's wrap continuations count as that line.
    nonisolated static func cursorDiagnosticRowOffset(in rows: [GUIVisualRow], cursorLine: UInt32) -> Int? {
        guard let line = rows.first(where: { $0.showsSource(line: cursorLine) })?.bufLine else { return nil }
        return rows.lastIndex { $0.showsSourceText && $0.bufLine == line }
    }

    /// Rows an open fold's range highlight covers, from its header at `headerRank` through the last row of `foldEndLine`.
    ///
    /// A resident store counts ranks, so a nested closed fold, a wrap continuation or a virtual row inside the range is measured as drawn. A windowed store counts lines.
    nonisolated static func foldRangeRowCount(
        headerLine: UInt32, foldEndLine: UInt32, headerRank: Int, store: ResidentRowStore
    ) -> Int {
        guard store.mode.isResident else { return Int(foldEndLine) - Int(headerLine) + 1 }
        let endRank = store.lowerBound(bufferLine: UInt32(clamping: Int(foldEndLine) + 1))
        return endRank - headerRank
    }

    static func foldColumnOffset(lineNumberWidth: UInt8) -> Int {
        max(Int(lineNumberWidth) - 1, 0)
    }

    /// Renders the fold indicator for one gutter row as a path-style chevron.
    private func renderGutterFoldIndicator(
        entry: Wire.GutterEntry, yPos: Float, foldX: Float,
        cellW: Float, cellH: Float, scale: Float,
        frameState: FrameState,
        isMouseInGutter: Bool,
        gutterHoverWindowId: UInt16?,
        gutter: Wire.WindowGutter,
        clipTop: Float, clipBottom: Float,
        bgQuads: inout [QuadGPU],
    ) {
        let collapsed: Bool
        switch entry.displayType {
        case .foldStart:
            collapsed = true
        case .foldOpen:
            guard isMouseInGutter && gutterHoverWindowId == gutter.windowId else { return }
            collapsed = false
        case .normal, .foldContinuation, .wrapContinuation, .blank:
            return
        }

        let centerX = foldX + cellW * scale * 0.5
        let centerY = yPos + cellH * scale * 0.5
        let size = cellH * scale * 0.42
        let half = size * 0.5
        let color = colorFromU24(frameState.gutterColors.foldFg, default: SIMD3<Float>(0.33, 0.33, 0.33))
        let lineWidth = max(1.0, round(1.5 * scale))

        if collapsed {
            appendChevronSegment(from: SIMD2<Float>(centerX - half * 0.35, centerY - half), to: SIMD2<Float>(centerX + half * 0.35, centerY), lineWidth: lineWidth, color: color, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)
            appendChevronSegment(from: SIMD2<Float>(centerX + half * 0.35, centerY), to: SIMD2<Float>(centerX - half * 0.35, centerY + half), lineWidth: lineWidth, color: color, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)
        } else {
            appendChevronSegment(from: SIMD2<Float>(centerX - half, centerY - half * 0.25), to: SIMD2<Float>(centerX, centerY + half * 0.45), lineWidth: lineWidth, color: color, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)
            appendChevronSegment(from: SIMD2<Float>(centerX, centerY + half * 0.45), to: SIMD2<Float>(centerX + half, centerY - half * 0.25), lineWidth: lineWidth, color: color, clipTop: clipTop, clipBottom: clipBottom, quads: &bgQuads)
        }
    }

    /// Approximates a diagonal chevron stroke with overlapping square Metal quads.
    private func appendChevronSegment(
        from start: SIMD2<Float>, to end: SIMD2<Float>, lineWidth: Float,
        color: SIMD3<Float>, clipTop: Float, clipBottom: Float, quads: inout [QuadGPU]
    ) {
        let delta = end - start
        let length = max(1.0, sqrt(delta.x * delta.x + delta.y * delta.y))
        let steps = max(2, Int(ceil(length / max(1.0, lineWidth * 0.55))))

        for index in 0...steps {
            let t = Float(index) / Float(steps)
            let point = start + delta * t
            appendClippedGutterQuad(x: CoreTextMetalRenderer.snapToPixel(point.x - lineWidth * 0.5), y: CoreTextMetalRenderer.snapToPixel(point.y - lineWidth * 0.5), width: lineWidth, height: lineWidth, color: color, alpha: 1.0, clipTop: clipTop, clipBottom: clipBottom, quads: &quads)
        }
    }

    private func indentGuideQuadCounts(
        frameState: FrameState, preparedSurfaces: [PreparedPresentedSurface],
        cellW: Float, displayCellH: Float, scale: Float,
        gutterLeftMarginPx: Float, gutterPaddingPx: Float,
        viewportSize: CGSize, scrollTargetWindowId: UInt16?,
        smoothScrollOffsetPx: SIMD2<Float>
    ) -> [Int] {
        var counts: [Int] = []
        for preparedSurface in preparedSurfaces {
            let surface = preparedSurface.surface
            guard let guideData = preparedSurface.presentedIndentGuides else { continue }
            let gutter = surface.renderGutter
            let paneGeometry = surface.paneGeometry
            let contentLeft = Float(paneGeometry.textRect.col) * cellW * scale
                + gutterLeftMarginPx + gutterPaddingPx
            let bounds = Self.windowHorizontalBounds(
                geometry: paneGeometry, gutter: gutter, frameCols: frameState.cols,
                cellW: cellW, scale: scale, viewportWidth: Float(viewportSize.width)
            )
            let contentRight = bounds.x + bounds.width
            let lineCellH = displayCellH * scale
            let scroll = Self.presentationScrollOffset(
                scrollLeft: surface.content.scrollLeft,
                scrollOffsetPx: Self.smoothScrollOffset(
                    for: surface.windowId, targetWindowId: scrollTargetWindowId,
                    scrollOffsetPx: smoothScrollOffsetPx
                )
            )
            let top = Float(paneGeometry.textRect.row) * displayCellH * scale
            let height = Float(max(Int(paneGeometry.textRect.height), 0)) * lineCellH
            let bottom = min(top + height, Float(viewportSize.height))
            let tabWidth = max(UInt16(guideData.tabWidth), 1)
            var count = 0
            if guideData.rows == nil {
                let baseY = top - scroll.y
                for col in guideData.guideCols {
                    let x = contentLeft - scroll.x + Float(col) * cellW * scale
                    if Self.clipVerticalQuad(y: baseY, height: height, top: top, bottom: bottom) != nil,
                       Self.clipHorizontalRect(x: x, width: scale, left: contentLeft,
                                               right: contentRight) != nil { count += 1 }
                }
            } else if let guideRows = guideData.rows {
                for guideRow in guideRows {
                    let y = top + Float(guideRow.presentationRow) * lineCellH - scroll.y
                    for col in guideData.guideCols where col / tabWidth < guideRow.level {
                        let x = contentLeft - scroll.x + Float(col) * cellW * scale
                        if Self.clipVerticalQuad(y: y, height: lineCellH, top: top, bottom: bottom) != nil,
                           Self.clipHorizontalRect(x: x, width: scale, left: contentLeft,
                                                   right: contentRight) != nil { count += 1 }
                    }
                }
            }
            if count > 0 { counts.append(count) }
        }
        return counts
    }

    /// Draws all `quads` in a single instanced draw call backed by the
    /// current frame's reusable quad buffer.
    ///
    /// This replaces the old `setVertexBytes` path, which Metal silently
    /// truncates above 4 KB of inline data (multi-window splits plus overlays
    /// can exceed that and drop quads with no error). The quad data is copied
    /// into the frame's `MTLBuffer` at a 256-byte-aligned offset and bound with
    /// `setVertexBuffer(_:offset:index:)` at the same index 0 the shader reads.
    ///
    /// Callers may invoke this multiple times per frame (bg, semantic overlay,
    /// diagnostic passes); each call advances `quadBufferWriteOffset` so the
    /// passes occupy distinct regions of the buffer and do not clobber each
    /// other when the command buffer executes on the GPU.
    private func drawQuadBatches(_ quads: [QuadGPU], buffer: MTLBuffer?,
                                 writeOffset: inout Int,
                                 encoder: MTLRenderCommandEncoder,
                                 uniforms: inout CTUniformsGPU) {
        guard !quads.isEmpty, let buffer else { return }

        let stride = MemoryLayout<QuadGPU>.stride
        let alignment = Self.quadBufferOffsetAlignment
        let offset = (writeOffset + alignment - 1) / alignment * alignment
        let byteCount = quads.count * stride

        // The aggregate candidate was checked and allocated before encoding.
        // A mismatch is a programming error, never a reason to grow mid-pass.
        precondition(offset + byteCount <= buffer.length)
        _ = quads.withUnsafeBytes { src in
            memcpy(buffer.contents() + offset, src.baseAddress!, byteCount)
        }
        writeOffset = offset + byteCount

        encoder.setVertexBuffer(buffer, offset: offset, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: quads.count)
    }

    /// Renders a line number for one gutter row.
    private func renderGutterLineNumber(
        entry: Wire.GutterEntry, gutter: Wire.WindowGutter, cursorLine: UInt32,
        atlasRow: UInt16, yPos: Float, xOffset: Float,
        cellW: Float, cellH: Float, scale: Float,
        frameState: FrameState,
        clipTop: Float, clipBottom: Float,
        atlas: LineTextureAtlas,
        windowRenderer: WindowContentRenderer,
        lineInstances: inout [LineGPU],
    ) {
        let (numberStr, isCurrent) = gutterNumberString(
            bufLine: entry.bufLine,
            cursorLine: cursorLine,
            style: gutter.lineNumberStyle
        )

        guard !numberStr.isEmpty else { return }

        let fg = isCurrent ? frameState.gutterColors.currentFg : frameState.gutterColors.fg
        let lnWidth = Int(gutter.lineNumberWidth)

        // Right-align the number within the line number column space.
        let padCols = max(lnWidth - numberStr.count - 1, 0)

        let cacheKey = AtlasKey.gutterLineNumber(windowId: gutter.windowId, row: atlasRow)
        let contentHash = gutterContentHash(text: numberStr, fg: fg)
        if let entry = windowRenderer.renderSimpleText(numberStr, fg: fg,
                                             key: cacheKey, contentHash: contentHash, atlas: atlas, metrics: &frameMetrics) {
            let (uvOrigin, uvSize) = atlas.uvForSlot(entry.slotIndex, pixelWidth: entry.pixelWidth)
            let xPos = xOffset + Float(padCols) * cellW * scale
            appendClippedGutterLine(x: xPos, y: yPos, width: Float(entry.pixelWidth), height: Float(entry.pixelHeight), uvOrigin: uvOrigin, uvSize: uvSize, clipTop: clipTop, clipBottom: clipBottom, lineInstances: &lineInstances)
        }
    }

    /// Computes the display string and current-line flag for a gutter line number.
    private func gutterNumberString(
        bufLine: UInt32, cursorLine: UInt32, style: Wire.LineNumberStyle
    ) -> (String, Bool) {
        let isCursor = bufLine == cursorLine
        switch style {
        case .absolute:
            return (String(bufLine + 1), isCursor)
        case .relative:
            let rel = abs(Int64(bufLine) - Int64(cursorLine))
            return (String(rel), isCursor)
        case .hybrid:
            if isCursor {
                return (String(bufLine + 1), true)
            } else {
                let rel = abs(Int64(bufLine) - Int64(cursorLine))
                return (String(rel), false)
            }
        case .none:
            return ("", false)
        }
    }

    /// Returns the color for a git/diagnostic gutter sign from the line buffer's theme colors.
    private func gutterSignColor(_ signType: Wire.GutterSignType, frameState: FrameState) -> SIMD3<Float> {
        switch signType {
        case .gitAdded: return colorFromU24(frameState.gutterColors.gitAddedFg, default: .zero)
        case .gitModified: return colorFromU24(frameState.gutterColors.gitModifiedFg, default: .zero)
        case .gitDeleted: return colorFromU24(frameState.gutterColors.gitDeletedFg, default: .zero)
        case .gitRemoved: return colorFromU24(frameState.gutterColors.gitDeletedFg, default: .zero)
        case .diagError: return colorFromU24(frameState.gutterColors.errorFg, default: .zero)
        case .diagWarning: return colorFromU24(frameState.gutterColors.warningFg, default: .zero)
        case .diagInfo: return colorFromU24(frameState.gutterColors.infoFg, default: .zero)
        case .diagHint: return colorFromU24(frameState.gutterColors.hintFg, default: .zero)
        // Advisory amber, derived from this theme's warning + error colors
        // (mirrors the TUI renderer) so it suits every palette without a
        // dedicated wire color slot.
        case .diagAdvisory:
            return colorFromU24(blendU24(frameState.gutterColors.warningFg, frameState.gutterColors.errorFg), default: .zero)
        case .annotation: return .zero  // Annotation color is per-entry, not from theme
        case .none: return .zero
        }
    }

    /// Midpoint blend of two 24-bit RGB colors. Matches the BEAM TUI renderer's
    /// `blend_rgb/2` so advisory amber looks identical across clients.
    private func blendU24(_ a: UInt32, _ b: UInt32) -> UInt32 {
        let ar = (a >> 16) & 0xFF, ag = (a >> 8) & 0xFF, ab = a & 0xFF
        let br = (b >> 16) & 0xFF, bg = (b >> 8) & 0xFF, bb = b & 0xFF
        return (((ar + br) / 2) << 16) | (((ag + bg) / 2) << 8) | ((ab + bb) / 2)
    }

    /// Returns the sign character and fg color (as U24) for a text-rendered gutter sign.
    private func gutterTextSignAndColor(_ signType: Wire.GutterSignType, frameState: FrameState) -> (String, UInt32) {
        switch signType {
        case .gitRemoved: return ("-", frameState.gutterColors.gitDeletedFg)
        case .diagInfo: return ("I", frameState.gutterColors.infoFg)
        case .diagHint: return ("H", frameState.gutterColors.hintFg)
        case .diagAdvisory:
            return ("?", blendU24(frameState.gutterColors.warningFg, frameState.gutterColors.errorFg))
        default: return ("", 0)
        }
    }

    /// Simple content hash for gutter entries.
    private func gutterContentHash(text: String, fg: UInt32) -> Int {
        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(fg)
        return hasher.finalize()
    }

    /// Invalidates one newly presented full-refresh value once, not on every local redraw of the same immutable content.
    @MainActor
    static func invalidateFullRefreshWindows(
        in atlas: LineTextureAtlas,
        surfaces: [PresentedWindowSurface],
        lastIdentities: inout [UInt16: UUID]
    ) {
        for surface in surfaces where surface.content.fullRefresh {
            let identity = surface.content.renderIdentity
            guard lastIdentities[surface.windowId] != identity else { continue }
            atlas.invalidateWindow(surface.windowId)
            lastIdentities[surface.windowId] = identity
        }
    }

    nonisolated static func atlasSlotDemand(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        preparedSurfaces: [PreparedPresentedSurface]
    ) -> Int {
        let bufferRows = preparedSurfaces.reduce(0) { $0 + $1.slice.rows.count }

        let lineAnnotations = preparedSurfaces.reduce(0) { total, preparedSurface in
            if preparedSurface.surface.residentSemantics != nil {
                return total + preparedSurface.residentSemanticRows.reduce(0) {
                    $0 + $1.annotations.count
                }
            }
            let content = preparedSurface.surface.content
            let slice = preparedSurface.slice
            let fallback = max(slice.rows.count - slice.overscanBeforeRows, 0)
            let paneRows = Int(preparedSurface.surface.paneGeometry.textRect.height)
            let visibleRows = paneRows > 0 ? paneRows : fallback
            return total + content.lineAnnotations.filter {
                $0.kind != .gutterIcon && Int($0.row) < visibleRows
            }.count
        }

        let gutterTextures = preparedSurfaces.reduce(0) { total, preparedSurface in
            let gutter = preparedSurface.surface.renderGutter
            return total + gutterTextureDemand(gutter, slice: preparedSurface.slice)
        }

        let splitLabels = metadata.horizontalSeparators.reduce(0) { total, separator in
            total + (separator.filename.isEmpty ? 0 : 1)
        }

        let demand = bufferRows + lineAnnotations + gutterTextures + splitLabels
        let slack = max(Int(frameState.rows), 32)
        return max(demand + slack, 1)
    }

    #if MINGA_SNAPSHOT_RENDERER
    nonisolated static func atlasSlotDemand(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        preparedRows: [UInt16: ResidentRenderPreparationResult]
    ) -> Int {
        let slices = Dictionary(uniqueKeysWithValues: preparedRows.map { windowID, prepared in
            (windowID, RendererSignposts.rowSlice(for: prepared))
        })
        return atlasSlotDemand(frameState: frameState, metadata: metadata, windowContents: windowContents, gutters: gutters, visibleSlices: slices)
    }

    nonisolated static func atlasSlotDemand(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        visibleSlices: [UInt16: RendererRowSlice]
    ) -> Int {
        let bufferRows = visibleSlices.values.reduce(0) { $0 + $1.rows.count }

        let lineAnnotations = windowContents.values.reduce(0 as Int) { total, content in
            guard let slice = visibleSlices[content.windowId] else { return total }
            let fallback = max(slice.rows.count - slice.overscanBeforeRows, 0)
            let paneRows = Int(content.paneGeometry?.textRect.height ?? 0)
            let visibleRows = paneRows > 0 ? paneRows : fallback
            return total + content.lineAnnotations.filter {
                $0.kind != .gutterIcon && Int($0.row) < visibleRows
            }.count
        }

        let gutterTextures = gutters.values.reduce(0 as Int) { total, gutter in
            guard let slice = visibleSlices[gutter.windowId] else { return total }
            return total + gutterTextureDemand(gutter, slice: slice)
        }

        let splitLabels = metadata.horizontalSeparators.reduce(0 as Int) { total, separator in
            total + (separator.filename.isEmpty ? 0 : 1)
        }

        let demand = bufferRows + lineAnnotations + gutterTextures + splitLabels
        let slack = max(Int(frameState.rows), 32)
        return max(demand + slack, 1)
    }

    #endif

    private nonisolated static func gutterTextureDemand(
        _ gutter: Wire.WindowGutter,
        slice: RendererRowSlice
    ) -> Int {
        // Six texture keys per pane: single/multiline head, body, last, kept, and shared.
        var demand = if gutter.authorship?.isEmpty == false { min(slice.rows.count, 6) } else { 0 }
        if gutter.isActive && gutter.cursorDiagnostic != nil && !slice.rows.isEmpty { demand += 1 }
        for (offset, row) in slice.rows.enumerated() {
            let rowIndex = slice.range.lowerBound + offset
            guard let entry = gutter.entries.entry(visualRow: row, rowIndex: rowIndex) else { continue }
            demand += lineNumberTextureDemand(gutter) + signTextureDemand(entry.signType)
        }
        return demand
    }

    private nonisolated static func lineNumberTextureDemand(_ gutter: Wire.WindowGutter) -> Int {
        if gutter.lineNumberStyle != .none && gutter.lineNumberWidth > 0 {
            return 1
        }

        return 0
    }

    private nonisolated static func signTextureDemand(_ signType: Wire.GutterSignType) -> Int {
        switch signType {
        case .gitRemoved, .diagInfo, .diagHint, .diagAdvisory, .annotation:
            return 1
        case .gitAdded, .gitModified, .gitDeleted, .diagError, .diagWarning, .none:
            return 0
        }
    }

    private func shouldRenderLineNumber(for entry: Wire.GutterEntry) -> Bool {
        switch entry.displayType {
        case .wrapContinuation, .blank:
            return false
        case .normal, .foldStart, .foldContinuation, .foldOpen:
            return true
        }
    }

    // MARK: - Private

    /// Updates the user-configured cursor animation preference.
    func setCursorAnimateConfigEnabled(_ enabled: Bool) {
        cursorAnimateConfigEnabled = enabled
        refreshCursorAnimateEnabled()
    }

    /// Updates the Reduce Motion override for cursor animation.
    func setCursorAnimationReduceMotionDisabled(_ disabled: Bool) {
        cursorAnimationReduceMotionDisabled = disabled
        refreshCursorAnimateEnabled()
    }

    private func refreshCursorAnimateEnabled() {
        cursorAnimateEnabled = cursorAnimateConfigEnabled && !cursorAnimationReduceMotionDisabled
        guard !cursorAnimateEnabled else { return }
        snapCursorAnimationToTarget()
    }

    /// A new committed left edge changes the coordinate origin, not the caret target.
    private func rebaseCursorAnimation(scrollX: Float, windowId: UInt16?) {
        if hasCursorAnimationPosition, targetCursorWindowId == windowId {
            let delta = scrollX - cursorAnimationScrollX
            currentCursorX -= delta
            startCursorX -= delta
            targetCursorX -= delta
        }
        cursorAnimationScrollX = scrollX
    }

    func animatedCursor(for resolvedCursor: RenderCursor?, teleportLineThresholdPx: Float) -> RenderCursor? {
        guard let resolvedCursor else {
            cursorAnimating = false
            hasCursorAnimationPosition = false
            return nil
        }

        guard cursorAnimateEnabled else {
            snapCursorAnimation(to: resolvedCursor)
            return resolvedCursor
        }

        if !hasCursorAnimationPosition {
            snapCursorAnimation(to: resolvedCursor)
            return resolvedCursor
        }

        if cursorTargetChanged(resolvedCursor) {
            updateCursorAnimation()
            startCursorAnimation(to: resolvedCursor, teleportLineThresholdPx: teleportLineThresholdPx)
        }

        return updateCursorAnimation() ?? resolvedCursor
    }

    private func cursorTargetChanged(_ cursor: RenderCursor) -> Bool {
        abs(targetCursorX - cursor.x) > 0.001 || abs(targetCursorY - cursor.y) > 0.001 || targetCursorShape != cursor.shape || targetCursorWindowId != cursor.windowId || !hasCursorAnimationPosition
    }

    private func startCursorAnimation(to cursor: RenderCursor, teleportLineThresholdPx: Float) {
        let distanceY = abs(cursor.y - currentCursorY)
        guard distanceY <= teleportLineThresholdPx else {
            snapCursorAnimation(to: cursor)
            return
        }

        startCursorX = currentCursorX
        startCursorY = currentCursorY
        targetCursorX = cursor.x
        targetCursorY = cursor.y
        targetCursorShape = cursor.shape
        targetCursorWindowId = cursor.windowId
        cursorAnimationStartTime = CACurrentMediaTime()
        cursorAnimating = true
        cursorAnimationGeneration &+= 1
    }

    @discardableResult
    func updateCursorAnimation(now: CFTimeInterval = CACurrentMediaTime()) -> RenderCursor? {
        guard hasCursorAnimationPosition else { return nil }
        guard cursorAnimating else {
            currentCursorX = targetCursorX
            currentCursorY = targetCursorY
            return RenderCursor(x: currentCursorX, y: currentCursorY, shape: targetCursorShape, windowId: targetCursorWindowId)
        }

        let progress = CoreTextMetalRenderer.cursorAnimationProgress(now: now, startTime: cursorAnimationStartTime, duration: cursorAnimationDuration)
        currentCursorX = CoreTextMetalRenderer.lerp(startCursorX, targetCursorX, progress)
        currentCursorY = CoreTextMetalRenderer.lerp(startCursorY, targetCursorY, progress)

        if progress >= 1.0 {
            cursorAnimating = false
            currentCursorX = targetCursorX
            currentCursorY = targetCursorY
        }

        return RenderCursor(x: currentCursorX, y: currentCursorY, shape: targetCursorShape, windowId: targetCursorWindowId)
    }

    nonisolated static func cursorAnimationProgress(now: CFTimeInterval, startTime: CFTimeInterval, duration: CFTimeInterval) -> Float {
        guard duration > 0 else { return 1.0 }
        return min(max(Float((now - startTime) / duration), 0.0), 1.0)
    }

    nonisolated static func lerp(_ start: Float, _ end: Float, _ progress: Float) -> Float {
        start + (end - start) * progress
    }

    nonisolated static func smoothScrollOffset(for windowId: UInt16?, targetWindowId: UInt16?, scrollOffsetPx: SIMD2<Float>) -> SIMD2<Float> {
        guard let windowId, let targetWindowId, windowId == targetWindowId else { return .zero }
        return scrollOffsetPx
    }

    nonisolated static func presentationScrollOffset(scrollLeft: UInt16, scrollOffsetPx: SIMD2<Float>) -> SIMD2<Float> {
        let x = scrollLeft == 0 && scrollOffsetPx.x < 0 ? 0 : scrollOffsetPx.x
        return SIMD2<Float>(x, scrollOffsetPx.y)
    }

    nonisolated static func scrollOverscanBefore(_ presentation: GUIScrollPresentation?) -> Int {
        guard let presentation, presentation.visibleStartLine > presentation.overscanStartLine else { return 0 }
        return Int(presentation.visibleStartLine - presentation.overscanStartLine)
    }

    nonisolated static func presentationOverscanBeforeRows(_ content: GUIWindowContent) -> Int {
        content.presentationRowOrigin
    }

    nonisolated static func presentationPayloadOverscanBeforeRows(rows: [GUIVisualRow], scrollPresentation: GUIScrollPresentation?) -> Int {
        guard let scrollPresentation else { return 0 }
        let anchor = lowerBound(rows: rows, bufferLine: scrollPresentation.anchorTop)
        let anchoredVisualOrigin = min(anchor + Int(scrollPresentation.anchorVisualRowOffset), rows.count)
        if anchoredVisualOrigin < rows.count { return anchoredVisualOrigin }
        let visible = lowerBound(rows: rows, bufferLine: scrollPresentation.visibleStartLine)
        return visible < rows.count ? visible : scrollOverscanBefore(scrollPresentation)
    }

    private nonisolated static func lowerBound(rows: [GUIVisualRow], bufferLine: UInt32) -> Int {
        var low = 0
        var high = rows.count
        while low < high {
            let middle = (low + high) / 2
            if rows[middle].bufLine < bufferLine { low = middle + 1 } else { high = middle }
        }
        return low
    }

    #if MINGA_SNAPSHOT_RENDERER
    nonisolated static func gutterChromeRects(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        gutters: [UInt16: Wire.WindowGutter],
        cellW: Float,
        cellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportHeight: Float
    ) -> (leftFills: [(x: Float, y: Float, width: Float, height: Float)], rightFills: [(x: Float, y: Float, width: Float, height: Float)], separators: [(x: Float, y: Float, width: Float, height: Float)]) {
        guard gutterLeftMarginPx > 0 || gutterPaddingPx > 0 || frameState.gutterSeparatorColor != 0 else { return ([], [], []) }
        var leftFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var rightFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var separators: [(x: Float, y: Float, width: Float, height: Float)] = []

        if !gutters.isEmpty {
            for gutter in gutters.values.sorted(by: { $0.windowId < $1.windowId }) {
                let gutterWidthCols = Int(gutter.lineNumberWidth) + Int(gutter.signColWidth)
                guard gutterWidthCols > 0 else { continue }
                let top = Float(gutter.contentRow) * cellH * scale
                let height = Float(gutter.contentHeight) * cellH * scale
                guard let vertical = clipVerticalQuad(y: top, height: height, top: 0, bottom: viewportHeight) else { continue }
                let gutterLeftX = Float(gutter.contentCol) * cellW * scale
                if gutterLeftMarginPx > 0 {
                    leftFills.append((x: gutterLeftX, y: vertical.y, width: gutterLeftMarginPx, height: vertical.height))
                }
                let gutterRightX = Float(Int(gutter.contentCol) + gutterWidthCols) * cellW * scale + gutterLeftMarginPx
                if gutterPaddingPx > 0 {
                    rightFills.append((x: gutterRightX, y: vertical.y, width: gutterPaddingPx, height: vertical.height))
                }
                if frameState.gutterSeparatorColor != 0 {
                    separators.append((x: gutterRightX + gutterPaddingPx * 0.5, y: vertical.y, width: 1.0, height: vertical.height))
                }
            }
            return (leftFills, rightFills, separators)
        }

        guard metadata.gutterCol > 0 else { return ([], [], []) }
        if gutterLeftMarginPx > 0 {
            leftFills.append((x: 0, y: 0, width: gutterLeftMarginPx, height: viewportHeight))
        }
        if gutterPaddingPx > 0 {
            rightFills.append((x: Float(metadata.gutterCol) * cellW * scale + gutterLeftMarginPx, y: 0, width: gutterPaddingPx, height: viewportHeight))
        }
        if frameState.gutterSeparatorColor != 0 {
            let gutterRightX = Float(metadata.gutterCol) * cellW * scale + gutterLeftMarginPx
            separators.append((x: gutterRightX + gutterPaddingPx * 0.5, y: 0, width: 1.0, height: viewportHeight))
        }
        return (leftFills, rightFills, separators)
    }

    #endif

    nonisolated static func gutterChromeRects(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        surfaces: [PresentedWindowSurface],
        cellW: Float,
        cellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportHeight: Float
    ) -> (leftFills: [(x: Float, y: Float, width: Float, height: Float)], rightFills: [(x: Float, y: Float, width: Float, height: Float)], separators: [(x: Float, y: Float, width: Float, height: Float)]) {
        guard gutterLeftMarginPx > 0 || gutterPaddingPx > 0 || frameState.gutterSeparatorColor != 0 else { return ([], [], []) }
        var leftFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var rightFills: [(x: Float, y: Float, width: Float, height: Float)] = []
        var separators: [(x: Float, y: Float, width: Float, height: Float)] = []

        if !surfaces.isEmpty {
            for surface in surfaces.sorted(by: { $0.windowId < $1.windowId }) {
                let gutter = surface.renderGutter
                let gutterWidthCols = Int(gutter.lineNumberWidth) + Int(gutter.signColWidth)
                guard gutterWidthCols > 0 else { continue }
                let top = Float(gutter.contentRow) * cellH * scale
                let height = Float(gutter.contentHeight) * cellH * scale
                guard let vertical = clipVerticalQuad(y: top, height: height, top: 0, bottom: viewportHeight) else { continue }
                let gutterLeftX = Float(gutter.contentCol) * cellW * scale
                if gutterLeftMarginPx > 0 {
                    leftFills.append((x: gutterLeftX, y: vertical.y, width: gutterLeftMarginPx, height: vertical.height))
                }
                let gutterRightX = Float(Int(gutter.contentCol) + gutterWidthCols) * cellW * scale + gutterLeftMarginPx
                if gutterPaddingPx > 0 {
                    rightFills.append((x: gutterRightX, y: vertical.y, width: gutterPaddingPx, height: vertical.height))
                }
                if frameState.gutterSeparatorColor != 0 {
                    separators.append((x: gutterRightX + gutterPaddingPx * 0.5, y: vertical.y, width: 1.0, height: vertical.height))
                }
            }
            return (leftFills, rightFills, separators)
        }

        guard metadata.gutterCol > 0 else { return ([], [], []) }
        if gutterLeftMarginPx > 0 {
            leftFills.append((x: 0, y: 0, width: gutterLeftMarginPx, height: viewportHeight))
        }
        if gutterPaddingPx > 0 {
            rightFills.append((x: Float(metadata.gutterCol) * cellW * scale + gutterLeftMarginPx, y: 0, width: gutterPaddingPx, height: viewportHeight))
        }
        if frameState.gutterSeparatorColor != 0 {
            let gutterRightX = Float(metadata.gutterCol) * cellW * scale + gutterLeftMarginPx
            separators.append((x: gutterRightX + gutterPaddingPx * 0.5, y: 0, width: 1.0, height: viewportHeight))
        }
        return (leftFills, rightFills, separators)
    }

    nonisolated static func gutterChromeQuads(
        frameState: FrameState,
        metadata: EditorSnapshotMetadata = .empty,
        surfaces: [PresentedWindowSurface],
        cellW: Float,
        cellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportHeight: Float,
        defaultBg: SIMD3<Float>,
        separatorColor: SIMD3<Float>
    ) -> [QuadGPU] {
        let rects = gutterChromeRects(
            frameState: frameState,
            metadata: metadata,
            surfaces: surfaces,
            cellW: cellW,
            cellH: cellH,
            scale: scale,
            gutterLeftMarginPx: gutterLeftMarginPx,
            gutterPaddingPx: gutterPaddingPx,
            viewportHeight: viewportHeight
        )
        var quads: [QuadGPU] = []
        for rect in rects.leftFills + rects.rightFills {
            var quad = QuadGPU()
            quad.position = SIMD2<Float>(rect.x, rect.y)
            quad.size = SIMD2<Float>(rect.width, rect.height)
            quad.color = defaultBg
            quad.alpha = 1.0
            quads.append(quad)
        }
        for rect in rects.separators {
            var quad = QuadGPU()
            quad.position = SIMD2<Float>(rect.x, rect.y)
            quad.size = SIMD2<Float>(rect.width, rect.height)
            quad.color = separatorColor
            quad.alpha = 1.0
            quads.append(quad)
        }
        return quads
    }

    /// Converts a wire-contract viewport-local display row to its draw origin.
    nonisolated static func viewportLocalRowY(
        localRow: Int,
        origin: Float,
        cellHeight: Float,
        scale: Float
    ) -> Float {
        origin + Float(localRow) * cellHeight * scale
    }

    nonisolated static func committedVisibleRows(paneGeometry: GUIPaneGeometry?, gutter: Wire.WindowGutter, fallback: Int) -> Int {
        if let paneGeometry {
            let rows = Int(paneGeometry.textRect.height)
            if rows > 0 { return rows }
        }
        if gutter.contentHeight > 0 {
            return Int(gutter.contentHeight)
        }
        return fallback
    }

    nonisolated static func paneVerticalBounds(
        geometry: GUIPaneGeometry,
        displayCellH: Float,
        scale: Float,
        viewportHeight: Float
    ) -> (top: Float, bottom: Float)? {
        let top = Float(geometry.textRect.row) * displayCellH * scale
        let rows = max(Int(geometry.textRect.height), 0)
        let bottom = min(top + Float(rows) * displayCellH * scale, viewportHeight)
        return bottom > top ? (top, bottom) : nil
    }

    #if MINGA_SNAPSHOT_RENDERER
    nonisolated static func paneVerticalBounds(
        for windowId: UInt16?,
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        displayCellH: Float,
        scale: Float,
        viewportHeight: Float
    ) -> (top: Float, bottom: Float)? {
        guard let windowId else { return nil }
        if let geometry = windowContents[windowId]?.paneGeometry {
            return paneVerticalBounds(
                geometry: geometry,
                displayCellH: displayCellH,
                scale: scale,
                viewportHeight: viewportHeight
            )
        }
        if let gutter = gutters[windowId] {
            let top = Float(gutter.contentRow) * displayCellH * scale
            let rows = max(Int(gutter.contentHeight), 0)
            let bottom = min(top + Float(rows) * displayCellH * scale, viewportHeight)
            return bottom > top ? (top, bottom) : nil
        }
        return nil
    }

    #endif

    /// Vertical span (in device pixels) of a window's editor-background fill.
    ///
    /// Fills from the pane's top row down to its bottom. A pane whose bottom row
    /// reaches (or passes) the grid bottom owns the leftover strip down to the
    /// drawable edge, so the remainder below the last text row is painted the
    /// editor background instead of exposing the clear color. This covers both
    /// the raw-cell remainder (view height not a multiple of the cell height) and
    /// the effective-rows remainder (spaced rows * displayCellH < view height).
    /// Interior panes stop at their neighbor's top so split separators and the
    /// agent-panel edge have no band above them.
    ///
    /// - Parameters:
    ///   - paneTopRow: The pane's top text row in grid rows.
    ///   - paneRows: The pane's committed visible rows (spaced grid rows).
    ///   - totalRows: The editor grid's total spaced rows (`frameState.rows`).
    ///   - displayCellH: Spaced cell height in points (`cellH * lineSpacing`).
    ///   - scale: Backing scale factor.
    ///   - viewportHeight: Drawable height in device pixels.
    /// - Returns: The fill's `(top, bottom)` in device pixels, or nil when empty.
    nonisolated static func windowBackgroundFillBounds(
        paneTopRow: Int,
        paneRows: Int,
        totalRows: Int,
        displayCellH: Float,
        scale: Float,
        viewportHeight: Float
    ) -> (top: Float, bottom: Float)? {
        let top = min(Float(max(paneTopRow, 0)) * displayCellH * scale, viewportHeight)
        let paneBottomRow = max(paneTopRow, 0) + max(paneRows, 0)
        let bottom: Float
        if paneBottomRow >= totalRows {
            // Bottom-most pane: absorb the remainder down to the drawable edge.
            bottom = viewportHeight
        } else {
            bottom = min(Float(paneBottomRow) * displayCellH * scale, viewportHeight)
        }
        guard bottom > top else { return nil }
        return (top, bottom)
    }

    nonisolated static func windowWidthCols(gutter: Wire.WindowGutter, frameCols: UInt16) -> Int {
        if gutter.contentWidth > 0 {
            return Int(gutter.contentWidth)
        }

        return max(Int(frameCols) - Int(gutter.contentCol), 1)
    }

    nonisolated static func visibleTextCols(
        geometry: GUIPaneGeometry?,
        gutter: Wire.WindowGutter,
        frameCols: UInt16,
        cellW: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float
    ) -> Int {
        if let geometry {
            let cellWidthPx = max(cellW * scale, 1)
            let paddingCols = Int(ceil((gutterLeftMarginPx + gutterPaddingPx) / cellWidthPx))
            return max(Int(geometry.textRect.width) - paddingCols, 1)
        }

        let gutterCols = Int(gutter.lineNumberWidth) + Int(gutter.signColWidth)
        let availableCols = max(windowWidthCols(gutter: gutter, frameCols: frameCols) - gutterCols, 1)
        let cellWidthPx = max(cellW * scale, 1)
        let paddingCols = Int(ceil((gutterLeftMarginPx + gutterPaddingPx) / cellWidthPx))
        return max(availableCols - paddingCols, 1)
    }

    nonisolated static func windowHorizontalBounds(
        geometry: GUIPaneGeometry?,
        gutter: Wire.WindowGutter,
        frameCols: UInt16,
        cellW: Float,
        scale: Float,
        viewportWidth: Float
    ) -> (x: Float, width: Float) {
        if let geometry {
            let left = Float(geometry.clipRect.col) * cellW * scale
            let right = min(left + Float(geometry.clipRect.width) * cellW * scale, viewportWidth)
            return (x: left, width: max(right - left, 0))
        }

        let left = Float(gutter.contentCol) * cellW * scale
        let right = min(left + Float(windowWidthCols(gutter: gutter, frameCols: frameCols)) * cellW * scale, viewportWidth)
        return (x: left, width: max(right - left, 0))
    }

    nonisolated static func textHorizontalBounds(
        geometry: GUIPaneGeometry?,
        gutter: Wire.WindowGutter,
        frameCols: UInt16,
        cellW: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float,
        viewportWidth: Float
    ) -> (x: Float, width: Float) {
        let windowBounds = windowHorizontalBounds(
            geometry: geometry,
            gutter: gutter,
            frameCols: frameCols,
            cellW: cellW,
            scale: scale,
            viewportWidth: viewportWidth
        )
        let fallbackTextCol = UInt16(Int(gutter.contentCol) + Int(gutter.lineNumberWidth) + Int(gutter.signColWidth))
        let textCol = Float(geometry?.textRect.col ?? fallbackTextCol)
        let left = max(windowBounds.x, textCol * cellW * scale + gutterLeftMarginPx + gutterPaddingPx)
        let right = windowBounds.x + windowBounds.width
        return (x: left, width: max(right - left, 0))
    }

    nonisolated static func clipVerticalQuad(y: Float, height: Float, top: Float, bottom: Float) -> (y: Float, height: Float)? {
        let clippedTop = max(y, top)
        let clippedBottom = min(y + height, bottom)
        guard clippedBottom > clippedTop else { return nil }
        return (clippedTop, clippedBottom - clippedTop)
    }

    nonisolated static func clipHorizontalRect(x: Float, width: Float, left: Float, right: Float) -> (x: Float, width: Float)? {
        let clippedLeft = max(x, left)
        let clippedRight = min(x + width, right)
        guard clippedRight > clippedLeft else { return nil }
        return (clippedLeft, clippedRight - clippedLeft)
    }

    nonisolated static func clippedHorizontalLineGPU(
        x: Float,
        y: Float,
        width: Float,
        height: Float,
        uvOrigin: SIMD2<Float>,
        uvSize: SIMD2<Float>,
        clipLeft: Float,
        clipRight: Float
    ) -> LineGPU? {
        guard width > 0, let clipped = clipHorizontalRect(x: x, width: width, left: clipLeft, right: clipRight) else { return nil }
        let clippedLeftPx = clipped.x - x
        let visibleRatio = clipped.width / width
        let leftRatio = clippedLeftPx / width
        var lineGPU = LineGPU()
        lineGPU.position = SIMD2<Float>(clipped.x, y)
        lineGPU.size = SIMD2<Float>(clipped.width, height)
        lineGPU.uvOrigin = SIMD2<Float>(uvOrigin.x + uvSize.x * leftRatio, uvOrigin.y)
        lineGPU.uvSize = SIMD2<Float>(uvSize.x * visibleRatio, uvSize.y)
        return lineGPU
    }

    nonisolated static func interpolateCursor(start: RenderCursor, target: RenderCursor, progress: Float) -> RenderCursor {
        let clamped = min(max(progress, 0.0), 1.0)
        return RenderCursor(x: lerp(start.x, target.x, clamped), y: lerp(start.y, target.y, clamped), shape: target.shape, windowId: target.windowId)
    }

    private func snapCursorAnimationToTarget() {
        guard hasCursorAnimationPosition else { return }
        currentCursorX = targetCursorX
        currentCursorY = targetCursorY
        cursorAnimating = false
    }

    private func snapCursorAnimation(to cursor: RenderCursor) {
        hasCursorAnimationPosition = true
        currentCursorX = cursor.x
        currentCursorY = cursor.y
        startCursorX = cursor.x
        startCursorY = cursor.y
        targetCursorX = cursor.x
        targetCursorY = cursor.y
        targetCursorShape = cursor.shape
        targetCursorWindowId = cursor.windowId
        cursorAnimating = false
    }

    /// Resolve the cursor position in the same coordinate system as the text renderer.
    /// Cursor authority lives in the active presented window surface. There is no legacy `FrameState` fallback because drawing a cursor from a different semantic source would recreate the #2999 split-brain presentation bug.
    nonisolated static func resolveCursor(
        preparedSurfaces: [PreparedPresentedSurface],
        activeWindowId: UInt16? = nil,
        cellW: Float,
        displayCellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float
    ) -> RenderCursor? {
        let surfaces = preparedSurfaces.map(\.surface)
        let orderedSurfaces: [PresentedWindowSurface]
        if let activeWindowId,
           let activeSurface = surfaces.first(where: { $0.windowId == activeWindowId }) {
            orderedSurfaces = [activeSurface]
        } else {
            let activeSurfaces = surfaces.filter(\.renderGutter.isActive).sorted {
                let leftPriority = semanticCursorPriority(windowId: $0.windowId)
                let rightPriority = semanticCursorPriority(windowId: $1.windowId)
                return leftPriority == rightPriority ? $0.windowId < $1.windowId : leftPriority < rightPriority
            }
            orderedSurfaces = activeSurfaces.isEmpty ? surfaces.sorted { $0.windowId < $1.windowId } : activeSurfaces
        }

        for surface in orderedSurfaces {
            guard let prepared = preparedSurfaces.first(where: { $0.windowId == surface.windowId }) else { continue }
            if let semantics = surface.residentSemantics {
                let cursor = semantics.cursor
                let presentationRow = Int(cursor.row) - prepared.slice.visibleStartIndex
                let localCol = Int(cursor.col) - Int(surface.content.scrollLeft)
                guard cursor.eligible, prepared.prepared.range.contains(Int(cursor.row)) else { continue }
                let contentColOffset = Float(surface.paneGeometry.textRect.col) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
                let x = contentColOffset + Float(localCol) * cellW * scale
                let y = viewportLocalRowY(
                    localRow: presentationRow,
                    origin: Float(surface.paneGeometry.textRect.row) * displayCellH * scale,
                    cellHeight: displayCellH,
                    scale: scale
                )
                return RenderCursor(x: x, y: y, shape: surface.content.cursorShape, windowId: surface.windowId)
            }
            guard surface.content.cursorVisible else { continue }
            let content = surface.content
            let contentColOffset = Float(surface.paneGeometry.textRect.col) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
            let x = contentColOffset + Float(resolvedSemanticCursorCol(content)) * cellW * scale - Float(content.scrollLeft) * cellW * scale
            let y = viewportLocalRowY(localRow: Int(content.cursorRow), origin: Float(surface.paneGeometry.textRect.row) * displayCellH * scale, cellHeight: displayCellH, scale: scale)
            return RenderCursor(x: x, y: y, shape: content.cursorShape, windowId: surface.windowId)
        }
        return nil
    }

    nonisolated static func resolveCursor(
        surfaces: [PresentedWindowSurface],
        activeWindowId: UInt16? = nil,
        cellW: Float,
        displayCellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float
    ) -> RenderCursor? {
        let orderedSurfaces: [PresentedWindowSurface]
        if let activeWindowId,
           let activeSurface = surfaces.first(where: { $0.windowId == activeWindowId }) {
            orderedSurfaces = [activeSurface]
        } else {
            let activeSurfaces = surfaces.filter(\.renderGutter.isActive).sorted {
                let leftPriority = semanticCursorPriority(windowId: $0.windowId)
                let rightPriority = semanticCursorPriority(windowId: $1.windowId)
                return leftPriority == rightPriority ? $0.windowId < $1.windowId : leftPriority < rightPriority
            }
            orderedSurfaces = activeSurfaces.isEmpty ? surfaces.sorted { $0.windowId < $1.windowId } : activeSurfaces
        }

        for surface in orderedSurfaces where surface.content.cursorVisible {
            let content = surface.content
            let textCol = surface.paneGeometry.textRect.col
            let contentColOffset = Float(textCol) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
            let hScrollPx = Float(content.scrollLeft) * cellW * scale
            let cursorCol = resolvedSemanticCursorCol(content)
            let x = contentColOffset + Float(cursorCol) * cellW * scale - hScrollPx
            let y = viewportLocalRowY(
                localRow: Int(content.cursorRow),
                origin: Float(surface.paneGeometry.textRect.row) * displayCellH * scale,
                cellHeight: displayCellH,
                scale: scale
            )
            return RenderCursor(x: x, y: y, shape: content.cursorShape, windowId: surface.windowId)
        }
        return nil
    }

    #if MINGA_SNAPSHOT_RENDERER
    nonisolated static func resolveCursor(
        windowContents: [UInt16: GUIWindowContent],
        gutters: [UInt16: Wire.WindowGutter],
        activeWindowId: UInt16? = nil,
        cellW: Float,
        displayCellH: Float,
        scale: Float,
        gutterLeftMarginPx: Float,
        gutterPaddingPx: Float
    ) -> RenderCursor? {
        for windowId in semanticCursorWindowIds(gutters, windowContents: windowContents, activeWindowId: activeWindowId) {
            guard let content = windowContents[windowId] else { continue }
            guard content.cursorVisible else { continue }

            let gutter = gutters[windowId]
            let textCol = content.paneGeometry?.textRect.col ?? gutter.map { UInt16(Int($0.contentCol) + Int($0.lineNumberWidth) + Int($0.signColWidth)) } ?? 0
            let contentColOffset = Float(textCol) * cellW * scale + gutterLeftMarginPx + gutterPaddingPx
            let hScrollPx = Float(content.scrollLeft) * cellW * scale
            let cursorCol = resolvedSemanticCursorCol(content)
            let x = contentColOffset + Float(cursorCol) * cellW * scale - hScrollPx
            let textRow = content.paneGeometry?.textRect.row ?? gutter?.contentRow ?? 0
            let y = viewportLocalRowY(
                localRow: Int(content.cursorRow),
                origin: Float(textRow) * displayCellH * scale,
                cellHeight: displayCellH,
                scale: scale
            )
            return RenderCursor(x: x, y: y, shape: content.cursorShape, windowId: windowId)
        }
        return nil
    }

    /// Returns active semantic cursor owners in deterministic priority order. The agent prompt uses a reserved window id and must win over the retained chat content when both are active during focus transitions.
    nonisolated static func semanticCursorWindowIds(
        _ gutters: [UInt16: Wire.WindowGutter],
        windowContents: [UInt16: GUIWindowContent] = [:],
        activeWindowId: UInt16? = nil
    ) -> [UInt16] {
        if let activeWindowId, windowContents[activeWindowId] != nil {
            return [activeWindowId]
        }

        let activeGutterWindowIds = gutters.values
            .filter(\.isActive)
            .map(\.windowId)
            .sorted { lhs, rhs in
                let leftPriority = semanticCursorPriority(windowId: lhs)
                let rightPriority = semanticCursorPriority(windowId: rhs)
                if leftPriority == rightPriority { return lhs < rhs }
                return leftPriority < rightPriority
            }

        if !activeGutterWindowIds.isEmpty { return activeGutterWindowIds }

        return windowContents.keys.sorted()
    }

    #endif

    nonisolated static func semanticCursorPriority(windowId: UInt16) -> Int {
        windowId == 65_534 ? 0 : 1
    }

    /// Converts the semantic cursor column into the rendered column for the active cursor shape.
    /// Insert-mode beam cursors use the insertion point exactly. Normal-mode block cursors render over a character cell, so an end-of-line insertion point must draw over the final rendered character instead of the next empty cell.
    nonisolated static func resolvedSemanticCursorCol(_ content: GUIWindowContent) -> UInt16 {
        guard content.cursorShape == .block else { return content.cursorCol }
        let rowIndex = Int(content.cursorRow) + presentationOverscanBeforeRows(content)
        guard rowIndex >= 0, let row = content.rowStore.row(at: rowIndex) else { return content.cursorCol }

        let width = displayWidth(row.text)
        guard width > 0, Int(content.cursorCol) >= width else { return content.cursorCol }
        return UInt16(width - 1)
    }

    /// Snap device-pixel coordinates so cursor edges stay crisp while logical cell width remains fractional.
    nonisolated static func snapToPixel(_ value: Float) -> Float {
        round(value)
    }

    /// Convert a 24-bit RGB color to SIMD3<Float>. 0 maps to the provided default.
    private func colorFromU24(_ color: UInt32, default defaultColor: SIMD3<Float>) -> SIMD3<Float> {
        if color == 0 { return defaultColor }
        return SIMD3<Float>(
            Float((color >> 16) & 0xFF) / 255.0,
            Float((color >> 8) & 0xFF) / 255.0,
            Float(color & 0xFF) / 255.0
        )
    }

    struct SelectionSlice {
        let type: GUISelectionType
        let startRow: Int
        let endRow: Int
        /// `nil` is a character selection continuing from outside the visible rows.
        let startCol: UInt16?
        let endCol: UInt16?

        nonisolated init(type: GUISelectionType, startRow: Int, endRow: Int, startCol: UInt16?, endCol: UInt16?) {
            self.type = type
            self.startRow = startRow
            self.endRow = endRow
            self.startCol = startCol
            self.endCol = endCol
        }

        nonisolated init(_ selection: GUISelectionOverlay) {
            self.init(type: selection.type, startRow: Int(selection.startRow), endRow: Int(selection.endRow),
                      startCol: selection.startCol, endCol: selection.endCol)
        }
    }

    nonisolated static func projectedSelection(
        _ selection: GUIResidentSelection?, visibleStart: Int, visibleRows: Int
    ) -> SelectionSlice? {
        guard let selection, visibleRows > 0 else { return nil }
        let visibleEnd = visibleStart + visibleRows - 1
        let start = Int(selection.startRow)
        let end = Int(selection.endRow)
        guard start <= visibleEnd, end >= visibleStart else { return nil }
        return SelectionSlice(
            type: selection.type,
            startRow: max(start, visibleStart) - visibleStart,
            endRow: min(end, visibleEnd) - visibleStart,
            startCol: selection.type == .char && start < visibleStart ? nil : selection.startCol,
            endCol: selection.type == .char && end > visibleEnd ? nil : selection.endCol
        )
    }

    private func appendSelectionQuads(
        selection: SelectionSlice,
        rowOffset: Float, colOffset: Float,
        scrollLeft: Int,
        visibleRows: Int,
        cellW: Float, cellH: Float, scale: Float,
        clipRight: Float,
        clipLeft: Float,
        clipTop: Float,
        clipBottom: Float,
        quads: inout [QuadGPU]
    ) {
        guard visibleRows > 0, clipRight > clipLeft else { return }
        let startRow = max(selection.startRow, 0)
        let endRow = min(selection.endRow, visibleRows - 1)
        guard startRow <= endRow else { return }

        let selColor = currentThemeColors?.selectionBgSIMD ?? Self.systemSelectionColor
        let lineHeightPx = cellH * scale
        let colWidthPx = cellW * scale

        // Translate finite column endpoints into the presented space before clipping. A
        // continuing character selection (or a line selection) reaches the actual pane edge.
        for row in startRow...endRow {
            let startCol = selection.type == .block || (selection.type == .char && row == selection.startRow)
                ? selection.startCol : nil
            let endCol = selection.type == .block || (selection.type == .char && row == selection.endRow)
                ? selection.endCol : nil
            let rawX = startCol.map { colOffset + Float(Int($0) - scrollLeft) * colWidthPx } ?? clipLeft
            let rawRight = endCol.map { colOffset + Float(Int($0) - scrollLeft) * colWidthPx } ?? clipRight
            let x = max(rawX, clipLeft)
            let right = min(rawRight, clipRight)
            let y = Self.viewportLocalRowY(localRow: row, origin: rowOffset, cellHeight: cellH, scale: scale)
            guard right > x, let clipped = Self.clipVerticalQuad(y: y, height: lineHeightPx, top: clipTop, bottom: clipBottom) else { continue }

            var quad = QuadGPU()
            quad.position = SIMD2<Float>(x, clipped.y)
            quad.size = SIMD2<Float>(right - x, clipped.height)
            quad.color = selColor
            quad.alpha = 1.0
            quads.append(quad)
        }
    }

    /// Calculate the display width (in cell columns) of a string,
    /// accounting for wide characters (CJK, emoji, etc.).
    nonisolated static func displayWidth(_ text: String) -> Int {
        var width = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // CJK Unified Ideographs and common fullwidth ranges
            if (v >= 0x1100 && v <= 0x115F)    // Hangul Jamo
                || (v >= 0x2E80 && v <= 0x303E)  // CJK Radicals, Kangxi, Ideographic Description, CJK Symbols
                || (v >= 0x3040 && v <= 0x33BF)  // Hiragana, Katakana, Bopomofo, etc.
                || (v >= 0x3400 && v <= 0x4DBF)  // CJK Unified Ideographs Extension A
                || (v >= 0x4E00 && v <= 0xA4CF)  // CJK Unified Ideographs, Yi
                || (v >= 0xAC00 && v <= 0xD7AF)  // Hangul Syllables
                || (v >= 0xF900 && v <= 0xFAFF)  // CJK Compatibility Ideographs
                || (v >= 0xFE30 && v <= 0xFE6F)  // CJK Compatibility Forms
                || (v >= 0xFF01 && v <= 0xFF60)  // Fullwidth Forms
                || (v >= 0xFFE0 && v <= 0xFFE6)  // Fullwidth Signs
                || (v >= 0x20000 && v <= 0x2FA1F) // CJK Extensions B-F, Compatibility Supplement
            {
                width += 2
            } else {
                width += 1
            }
        }
        return width
    }
}
