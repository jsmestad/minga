import CoreText
import Metal
import MingaProtocol
@testable import MingaUI
import QuartzCore
import Synchronization
import Testing

private enum InjectedSubmissionFailure: Error { case failed }

/// Zero-gutter pane geometry so `render(frameState:windowContents:)` fixtures can
/// build a committed snapshot without seeding removed `FrameState` gutter fields
/// (#2999 AC6). The gutter authority now lives on the snapshot's surfaces.
private func nativeContentGeometry(windowId: UInt16 = 1, cols: UInt16, rows: UInt16) -> GUIPaneGeometry {
    let rect = GUICellRect(row: 0, col: 0, width: cols, height: rows)
    return GUIPaneGeometry(
        windowId: windowId,
        totalRect: rect, contentRect: rect, textRect: rect,
        gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: rows),
        clipRect: rect,
        viewport: GUIViewportSummary(top: 0, left: 0, rows: rows, cols: cols, totalLines: UInt32(rows), visualRowOffset: 0, totalVisualRows: UInt32(rows)),
        gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
        hitRegions: []
    )
}

@Suite("Failure-atomic native render demand")
struct NativeRenderResourcesTests {
    private let policy = FrameResourcePolicy.NativeRendererLimits(
        rasterBytes: 4_096, atlasBytes: 16_384,
        aggregateDrawBufferBytes: 8_192, renderTargetBytes: 4_096,
        textureWidth: 128, textureHeight: 128
    )

    @MainActor private func nativeTestFactories() -> NativeRenderFactories {
        offscreenNativeTestFactories()
    }

    @Test("checked multiply overflow is a typed local failure")
    func multiplyOverflow() {
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: Int.max, slotHeight: 2, atlasSlots: 1,
                lineInstances: 0, lineStride: 32,
                quadInstances: 0, quadStride: 48, quadBufferCount: 3,
                policy: policy, deviceTextureWidth: Int.max,
                deviceTextureHeight: Int.max, deviceMaxBufferLength: Int.max
            )
        }
    }

    @Test("checked aggregate add overflow is a typed local failure")
    func addOverflow() {
        let permissive = FrameResourcePolicy.NativeRendererLimits(
            rasterBytes: .max, atlasBytes: .max,
            aggregateDrawBufferBytes: .max,
            textureWidth: 1, textureHeight: 1
        )
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 1, slotHeight: 1, atlasSlots: 1,
                lineInstances: Int.max / 2, lineStride: 2,
                quadInstances: 1, quadStride: 2, quadBufferCount: 1,
                policy: permissive, deviceTextureWidth: 1,
                deviceTextureHeight: 1, deviceMaxBufferLength: .max
            )
        }
    }

    @Test("exact texture atlas raster and triple-buffer boundaries pass")
    func exactBoundaries() throws {
        let demand = try NativeRenderDemand.checked(
            textureWidth: 64, slotHeight: 16, atlasSlots: 4,
            lineInstances: 64, lineStride: 32,
            quadInstances: 32, quadStride: 48, quadBufferCount: 3,
            policy: policy, deviceTextureWidth: 128,
            deviceTextureHeight: 128, deviceMaxBufferLength: 8_192
        )
        #expect(demand.rasterBytes == 4_096)
        #expect(demand.atlasBytes == 16_384)
        #expect(demand.textureHeight == 64)
        #expect(demand.lineBufferBytes == 2_048)
        #expect(demand.quadBufferBytes == 4_608)
        #expect(demand.aggregateDrawBufferBytes == 6_656)
    }

    @Test("offscreen target dimensions and bytes are checked before allocation")
    func checkedRenderTargetDemand() throws {
        let exact = try NativeRenderTargetDemand.checked(
            width: 32, height: 32, policy: policy,
            deviceTextureDimension: 128, frameSequence: 5
        )
        #expect(exact.byteCount == 4_096)

        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderTargetDemand.checked(
                width: 33, height: 32, policy: policy,
                deviceTextureDimension: 128, frameSequence: 6
            )
        }
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderTargetDemand.checked(
                width: 129, height: 1, policy: policy,
                deviceTextureDimension: 128, frameSequence: 7
            )
        }
    }

    @Test("atlas slots derive from bytes and native geometry")
    func derivedAtlasSlots() throws {
        #expect(try NativeRenderDemand.maximumAtlasSlots(
            textureWidth: 64, slotHeight: 16, policy: policy,
            deviceTextureHeight: 48
        ) == 3)
    }

    @Test("one byte beyond each hard ceiling fails without truncation")
    func beyondBoundaries() {
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 65, slotHeight: 16, atlasSlots: 4,
                lineInstances: 0, lineStride: 32,
                quadInstances: 0, quadStride: 48, quadBufferCount: 3,
                policy: policy, deviceTextureWidth: 128,
                deviceTextureHeight: 128, deviceMaxBufferLength: 8_192
            )
        }
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 64, slotHeight: 16, atlasSlots: 5,
                lineInstances: 0, lineStride: 32,
                quadInstances: 0, quadStride: 48, quadBufferCount: 3,
                policy: policy, deviceTextureWidth: 128,
                deviceTextureHeight: 128, deviceMaxBufferLength: 8_192
            )
        }
    }

    @Test("line and every triple-buffered quad allocation contribute to aggregate demand")
    func aggregateBufferClasses() throws {
        let demand = try NativeRenderDemand.checked(
            textureWidth: 1, slotHeight: 1, atlasSlots: 1,
            lineInstances: 17, lineStride: MemoryLayout<LineGPU>.stride,
            quadInstances: 19, quadStride: MemoryLayout<QuadGPU>.stride,
            quadBufferCount: 3, policy: policy,
            deviceTextureWidth: 128, deviceTextureHeight: 128,
            deviceMaxBufferLength: 8_192
        )
        #expect(demand.lineBufferBytes == 17 * MemoryLayout<LineGPU>.stride)
        #expect(demand.quadBufferBytes == 19 * MemoryLayout<QuadGPU>.stride * 3)
        #expect(demand.aggregateDrawBufferBytes == demand.lineBufferBytes + demand.quadBufferBytes)
    }

    @Test("aggregate may exceed the per-buffer device limit when every buffer fits")
    func aggregateMayExceedDeviceLimit() throws {
        let boundaryPolicy = FrameResourcePolicy.NativeRendererLimits(
            rasterBytes: 4, atlasBytes: 4, aggregateDrawBufferBytes: 400,
            textureWidth: 1, textureHeight: 1
        )
        let demand = try NativeRenderDemand.checked(
            textureWidth: 1, slotHeight: 1, atlasSlots: 1,
            lineInstances: 80, lineStride: 1,
            quadInstances: 80, quadStride: 1, quadBufferCount: 3,
            policy: boundaryPolicy, deviceTextureWidth: 1,
            deviceTextureHeight: 1, deviceMaxBufferLength: 100
        )
        let prepared = try NativeDrawBufferDemand.checked(
            lineCount: 80, lineStride: 1, quadPassCounts: [80], quadStride: 1,
            quadBufferCount: 3, alignment: 0, limit: 400,
            deviceLimit: 100, frameSequence: 1
        )
        #expect(demand.aggregateDrawBufferBytes == 320)
        #expect(prepared.aggregateBytes == 320)
    }

    @Test("one individual buffer above the device limit fails")
    func individualBufferExceedsDeviceLimit() {
        let boundaryPolicy = FrameResourcePolicy.NativeRendererLimits(
            rasterBytes: 4, atlasBytes: 4, aggregateDrawBufferBytes: 1_000,
            textureWidth: 1, textureHeight: 1
        )
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 1, slotHeight: 1, atlasSlots: 1,
                lineInstances: 101, lineStride: 1,
                quadInstances: 1, quadStride: 1, quadBufferCount: 3,
                policy: boundaryPolicy, deviceTextureWidth: 1,
                deviceTextureHeight: 1, deviceMaxBufferLength: 100
            )
        }
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeDrawBufferDemand.checked(
                lineCount: 101, lineStride: 1, quadPassCounts: [1], quadStride: 1,
                quadBufferCount: 3, alignment: 0, limit: 1_000,
                deviceLimit: 100, frameSequence: 2
            )
        }
    }

    @Test("aggregate above product policy fails even when each buffer fits the device")
    func aggregateExceedsProductPolicy() {
        let boundaryPolicy = FrameResourcePolicy.NativeRendererLimits(
            rasterBytes: 4, atlasBytes: 4, aggregateDrawBufferBytes: 319,
            textureWidth: 1, textureHeight: 1
        )
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 1, slotHeight: 1, atlasSlots: 1,
                lineInstances: 80, lineStride: 1,
                quadInstances: 80, quadStride: 1, quadBufferCount: 3,
                policy: boundaryPolicy, deviceTextureWidth: 1,
                deviceTextureHeight: 1, deviceMaxBufferLength: 100
            )
        }
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeDrawBufferDemand.checked(
                lineCount: 80, lineStride: 1, quadPassCounts: [80], quadStride: 1,
                quadBufferCount: 3, alignment: 0, limit: 319,
                deviceLimit: 100, frameSequence: 3
            )
        }
    }

    @Test("65,536 visible rows retain a fixed exact instance range")
    func fixedVisibleRange65536() throws {
        let permissive = FrameResourcePolicy.NativeRendererLimits(
            rasterBytes: 1_048_576, atlasBytes: 1_073_741_824,
            aggregateDrawBufferBytes: 1_073_741_824,
            textureWidth: 1, textureHeight: 65_536
        )
        let demand = try NativeRenderDemand.checked(
            textureWidth: 1, slotHeight: 1, atlasSlots: 65_536,
            lineInstances: 65_536, lineStride: MemoryLayout<LineGPU>.stride,
            quadInstances: 0, quadStride: MemoryLayout<QuadGPU>.stride,
            quadBufferCount: 3, policy: permissive,
            deviceTextureWidth: 1, deviceTextureHeight: 65_536,
            deviceMaxBufferLength: 1_073_741_824
        )
        #expect(demand.atlasSlots == 65_536)
        #expect(demand.lineInstances == 65_536)
        #expect(demand.lineBufferBytes == 65_536 * MemoryLayout<LineGPU>.stride)
    }

    @Test("atlas texture factory refusal preserves allocator index and cache")
    @MainActor func atlasTextureRefusalIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = LineTextureAtlas(
            device: device, slotHeight: 16, policy: policy,
            makeTexture: { _, _ in nil }
        )
        let originalAllocator = atlas.allocator
        let result = atlas.ensureCapacity(maxSlots: 4, width: 64, frameSequence: 42)
        guard case .failure(let failure) = result else {
            Issue.record("texture refusal unexpectedly succeeded")
            return
        }
        #expect(failure.phase == .atlas)
        #expect(failure.dimension == .texture)
        #expect(atlas.slotCount == originalAllocator.capacity)
        #expect(atlas.texture == nil)
    }

    @Test("atlas exhaustion records one typed slot failure")
    @MainActor func atlasFullIsTyped() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = LineTextureAtlas(device: device, slotHeight: 16, policy: policy)
        atlas.beginFrame()

        if case .some = atlas.lookupOrReserve(
            key: .bufferRow(windowId: 1, rowId: 1), contentHash: 1
        ) {
            Issue.record("zero-capacity atlas unexpectedly reserved a slot")
        }
        #expect(atlas.nativePresentationFailure == NativePresentationFailure(
            phase: .atlas, dimension: .atlasSlots,
            requested: 1, limit: 0, reason: .limit
        ))

        _ = atlas.lookupOrReserve(key: .bufferRow(windowId: 1, rowId: 2), contentHash: 2)
        #expect(atlas.nativePresentationFailure?.requested == 1)
    }

    @Test("warmed atlas generation slots reuse textures without copying")
    @MainActor func warmedAtlasGenerationSlotsReuseTextures() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        var textureAllocations = 0
        let atlas = LineTextureAtlas(
            device: device, slotHeight: 16, policy: policy,
            makeTexture: { device, descriptor in
                textureAllocations += 1
                return device.makeTexture(descriptor: descriptor)
            }
        )
        guard case .success = atlas.ensureCapacity(maxSlots: 4, width: 64) else { return }
        atlas.beginFrame()
        let key = AtlasKey.bufferRow(windowId: 1, rowId: 9)
        guard case .reserved(let reservation)? = atlas.lookupOrReserve(key: key, contentHash: 1),
              let bytes = malloc(64 * 16 * 4) else { return }
        defer { free(bytes) }
        memset(bytes, 0x7f, 64 * 16 * 4)
        #expect(atlas.commitUpload(reservation: reservation, pointer: bytes,
                                  pixelWidth: 64, bytesPerRow: 256) != nil)
        let slotZeroTexture = try #require(atlas.texture.map(ObjectIdentifier.init))

        var completed = atlas
        for slot in 1...2 {
            let candidate = completed.makeCandidate(texturePoolSlot: slot)
            guard case .success = candidate.ensureCapacity(maxSlots: 4, width: 64) else { return }
            candidate.beginFrame()
            guard case .reserved(let cold)? = candidate.lookupOrReserve(key: key, contentHash: 1) else { return }
            #expect(candidate.commitUpload(reservation: cold, pointer: bytes,
                                           pixelWidth: 64, bytesPerRow: 256) != nil)
            completed = candidate
        }
        #expect(textureAllocations == 3)

        let reused = completed.makeCandidate(texturePoolSlot: 0)
        guard case .success = reused.ensureCapacity(maxSlots: 4, width: 64) else { return }
        reused.beginFrame()
        guard case .reserved(let changed)? = reused.lookupOrReserve(key: key, contentHash: 2) else { return }
        #expect(reused.commitUpload(reservation: changed, pointer: bytes,
                                    pixelWidth: 64, bytesPerRow: 256) != nil)
        #expect(textureAllocations == 3)
        #expect(reused.texture.map(ObjectIdentifier.init) == slotZeroTexture)
        #expect(completed.allocator.pixelWidth(forSlot: 0) == 64)
    }

    @Test("window invalidation clears every warmed atlas generation")
    @MainActor func windowInvalidationClearsEveryAtlasGeneration() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = LineTextureAtlas(device: device, slotHeight: 16, policy: policy)
        let key = AtlasKey.bufferRow(windowId: 7, rowId: 9)
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: 64 * 16 * 4, alignment: 16)
        defer { bytes.deallocate() }
        memset(bytes, 0x7f, 64 * 16 * 4)

        var completed = atlas
        for slot in 0..<LineTextureAtlas.textureGenerationCount {
            let candidate = completed.makeCandidate(texturePoolSlot: slot)
            guard case .success = candidate.ensureCapacity(maxSlots: 4, width: 64) else { return }
            candidate.beginFrame()
            guard case .reserved(let reservation)? = candidate.lookupOrReserve(key: key, contentHash: 1) else { return }
            #expect(candidate.commitUpload(reservation: reservation, pointer: bytes,
                                           pixelWidth: 64, bytesPerRow: 256) != nil)
            completed = candidate
        }

        completed.invalidateWindow(7)

        for slot in 0..<LineTextureAtlas.textureGenerationCount {
            let candidate = completed.makeCandidate(texturePoolSlot: slot)
            candidate.beginFrame()
            guard case .reserved = candidate.lookupOrReserve(key: key, contentHash: 1) else {
                Issue.record("atlas generation \(slot) retained an invalidated window")
                return
            }
        }
    }

    @Test("a full atlas evicts its least recently used row and reuses that slot for the upload")
    @MainActor func fullAtlasEvictsLeastRecentlyUsedRow() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = LineTextureAtlas(device: device, slotHeight: 16, policy: policy)
        guard case .success = atlas.ensureCapacity(maxSlots: 2, width: 64) else { return }
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: 64 * 16 * 4, alignment: 16)
        defer { bytes.deallocate() }
        memset(bytes, 0x7f, 64 * 16 * 4)
        let first = AtlasKey.bufferRow(windowId: 1, rowId: 1)
        let second = AtlasKey.bufferRow(windowId: 1, rowId: 2)
        let third = AtlasKey.bufferRow(windowId: 1, rowId: 3)

        func upload(_ key: AtlasKey) -> Reservation? {
            guard case .reserved(let reservation)? = atlas.lookupOrReserve(key: key, contentHash: Int(key.row)) else {
                return nil
            }
            #expect(atlas.commitUpload(reservation: reservation, pointer: bytes,
                                       pixelWidth: 64, bytesPerRow: 256) != nil)
            return reservation
        }

        atlas.beginFrame()
        let firstSlot = try #require(upload(first)).slotIndex
        atlas.beginFrame()
        let secondSlot = try #require(upload(second)).slotIndex
        atlas.beginFrame()
        let evicting = try #require(upload(third))

        #expect(evicting.reason == .evicted(oldKey: first))
        #expect(evicting.slotIndex == firstSlot)
        atlas.beginFrame()
        guard case .hit(let entry)? = atlas.lookupOrReserve(key: second, contentHash: 2) else {
            Issue.record("the more recently used row was evicted")
            return
        }
        #expect(entry.slotIndex == secondSlot)
        atlas.beginFrame()
        guard case .reserved(let reload)? = atlas.lookupOrReserve(key: first, contentHash: 1) else {
            Issue.record("the evicted row still reported a cache hit")
            return
        }
        #expect(reload.reason == .evicted(oldKey: third))
    }

    @Test("growth staging refusal rolls back texture and allocator")
    @MainActor func growthStagingRefusalIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        var refuseStaging = false
        let atlas = LineTextureAtlas(
            device: device, slotHeight: 16, policy: policy,
            allocateStaging: { refuseStaging ? nil : malloc($0) },
            deallocateStaging: { free($0) }
        )
        guard case .success = atlas.ensureCapacity(maxSlots: 2, width: 32) else { return }
        let activeAllocator = atlas.allocator
        let activeTexture = atlas.texture.map(ObjectIdentifier.init)
        let activeWidth = atlas.atlasWidth
        let activeHeight = atlas.atlasHeight

        refuseStaging = true
        let result = atlas.ensureCapacity(maxSlots: 4, width: 64, frameSequence: 43)
        guard case .failure(let failure) = result else {
            Issue.record("staging refusal unexpectedly grew atlas")
            return
        }
        #expect(failure.phase == .atlas)
        #expect(failure.dimension == .atlasBytes)
        #expect(failure.reason == .allocation)
        #expect(atlas.allocator == activeAllocator)
        #expect(atlas.texture.map(ObjectIdentifier.init) == activeTexture)
        #expect(atlas.atlasWidth == activeWidth)
        #expect(atlas.atlasHeight == activeHeight)
    }

    @Test("late older completion cannot replace a newer completed generation")
    func completionOrdering() throws {
        var ordering = NativePresentationGeneration()
        let olderReservation = ordering.issue(slotCount: 3)
        let newerReservation = ordering.issue(slotCount: 3)
        let older = try #require(olderReservation)
        let newer = try #require(newerReservation)
        let scheduledNewer = ordering.schedule(newer.generation)
        let scheduledOlder = ordering.schedule(older.generation)
        #expect(scheduledNewer)
        #expect(!scheduledOlder)
        let promotedNewer = ordering.complete(newer.generation)
        let promotedOlder = ordering.complete(older.generation)
        #expect(promotedNewer)
        #expect(!promotedOlder)
        #expect(ordering.completed == newer.generation)
        #expect(ordering.inFlightCount == 2)
        ordering.retire(older.generation)
        ordering.retire(newer.generation)
        #expect(ordering.inFlightCount == 0)
    }

    @Test("retired generation releases its native frame slot")
    func retirementReleasesSlot() throws {
        var ordering = NativePresentationGeneration()
        let firstReservation = ordering.issue(slotCount: 2)
        let secondReservation = ordering.issue(slotCount: 2)
        let first = try #require(firstReservation)
        let second = try #require(secondReservation)
        #expect(ordering.issue(slotCount: 2) == nil)

        ordering.retire(first.generation)
        let replacementReservation = ordering.issue(slotCount: 2)
        let replacement = try #require(replacementReservation)

        #expect(replacement.slot == first.slot)
        #expect(replacement.slot != second.slot)
        #expect(ordering.inFlightCount == 2)
    }

    @Test("sequential native generations rotate reusable frame slots")
    func sequentialGenerationsRotateFrameSlots() throws {
        var ordering = NativePresentationGeneration()
        var slots: [Int] = []

        for _ in 0..<4 {
            let issued = ordering.issue(slotCount: 3)
            let reservation = try #require(issued)
            slots.append(reservation.slot)
            let completed = ordering.complete(reservation.generation)
            #expect(completed)
            ordering.retire(reservation.generation)
        }

        #expect(slots == [0, 1, 2, 0])
    }

    @Test("production raster allocator refusal is a typed local failure")
    @MainActor func productionRasterAllocatorRefusal() {
        let rasterizer = BitmapRasterizer()
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "x"))
        do {
            _ = try rasterizer.rasterize(
                line, width: Int.max / 8, height: 1, scale: 1, descent: 0
            )
            Issue.record("operating-system allocator unexpectedly accepted an impossible request")
        } catch let failure as NativePresentationFailure {
            #expect(failure.phase == .raster)
            #expect(failure.dimension == .buffer)
            #expect(failure.reason == .allocation)
        } catch {
            Issue.record("unexpected failure type: \(error)")
        }
    }

    @Test("raster allocation refusal is typed and does not create a context")
    @MainActor func rasterAllocationFailure() {
        var contextCalls = 0
        let rasterizer = BitmapRasterizer(factories: .init(
            allocate: { _ in nil },
            deallocate: { free($0) },
            makeContext: { _, _, _, _, _, _ in
                contextCalls += 1
                return nil
            }
        ))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "x"))
        #expect(throws: NativePresentationFailure.self) {
            _ = try rasterizer.rasterize(line, width: 8, height: 16, scale: 1, descent: 2)
        }
        #expect(contextCalls == 0)
    }

    @Test("raster context refusal is typed after successful candidate allocation")
    @MainActor func rasterContextFailure() {
        let rasterizer = BitmapRasterizer(factories: .init(
            allocate: { malloc($0) },
            deallocate: { free($0) },
            makeContext: { _, _, _, _, _, _ in nil }
        ))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "x"))
        do {
            _ = try rasterizer.rasterize(line, width: 8, height: 16, scale: 1, descent: 2)
            Issue.record("context refusal unexpectedly rasterized")
        } catch let failure as NativePresentationFailure {
            #expect(failure.phase == .raster)
            #expect(failure.dimension == .rasterContext)
            #expect(failure.reason == .context)
        } catch {
            Issue.record("unexpected failure type: \(error)")
        }
    }

    @Test("rasterizer releases cached context before freeing its pool")
    @MainActor func rasterizerTeardownOrdering() throws {
        weak var cachedContext: CGContext?
        var contextReleasedBeforeFree = false
        var rasterizer: BitmapRasterizer? = BitmapRasterizer(factories: .init(
            allocate: { malloc($0) },
            deallocate: { pointer in
                contextReleasedBeforeFree = cachedContext == nil
                free(pointer)
            },
            makeContext: { data, width, height, bytesPerRow, colorSpace, bitmapInfo in
                let context = CGContext(
                    data: data, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo
                )
                cachedContext = context
                return context
            }
        ))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "x"))
        _ = try rasterizer?.rasterize(line, width: 8, height: 16, scale: 1, descent: 2)
        #expect(cachedContext != nil)

        rasterizer = nil
        #expect(contextReleasedBeforeFree)
    }

    @Test("exact aggregate includes alignment once for every prebuilt quad pass")
    func exactAlignedAggregate() throws {
        let demand = try NativeDrawBufferDemand.checked(
            lineCount: 2, lineStride: 32,
            quadPassCounts: [1, 2, 0, 3], quadStride: 48,
            quadBufferCount: 3, alignment: 256,
            limit: 4_096, deviceLimit: 4_096, frameSequence: 9
        )
        #expect(demand.lineBytes == 64)
        #expect(demand.quadBytesPerBuffer == 656)
        #expect(demand.aggregateBytes == 64 + (656 * 3))
    }

    @Test("each exact line and quad candidate allocation failure is atomic")
    @MainActor func eachBufferClassFailureIsAtomic() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let drawableDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 640, height: 128, mipmapped: false
        )
        drawableDescriptor.usage = .renderTarget
        guard let drawableTexture = device.makeTexture(descriptor: drawableDescriptor) else { return }
        let row = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0,
                               contentHash: 1, text: "atomic", spans: [])
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: nativeContentGeometry(cols: 40, rows: 2)
        )
        let frame = FrameState(cols: 40, rows: 2)
        let expected: [NativeRenderResourceDimension] = [
            .lineBuffer, .quadBuffer0, .quadBuffer1, .quadBuffer2
        ]
        for preallocatedAtlas in [false, true] {
            for failedCall in expected.indices {
                var bufferCall = 0
                var reports: [NativePresentationFailure] = []
                var presentCalls = 0
                var factories = nativeTestFactories()
                factories.makeBuffer = { device, length, options in
                    defer { bufferCall += 1 }
                    return bufferCall == failedCall ? nil : device.makeBuffer(length: length, options: options)
                }
                factories.schedulePresentation = { _, drawable, completion in
                    presentCalls += 1
                    completeTestPresentation(drawable, completion)
                }
                factories.reportFailure = { reports.append($0) }
                guard let renderer = CoreTextMetalRenderer(factories: factories) else { continue }
                let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
                renderer.setupRenderers(fontManager: fontManager)
                if preallocatedAtlas {
                    guard case .success = renderer.atlas?.ensureCapacity(maxSlots: 32, width: 640) else {
                        Issue.record("failed to prepare no-growth atlas")
                        return
                    }
                }
                let before = renderer.activeResourceSnapshot()
                renderer.render(
                    frameState: frame, fontManager: fontManager,
                    windowContents: [1: content],
                    drawableProvider: { ReadbackDrawable(texture: drawableTexture) },
                    viewportSize: CGSize(width: 640, height: 128), contentScale: 1,
                    presentationInputSeq: UInt32(100 + failedCall)
                )
                #expect(reports.count == 1)
                #expect(reports.first?.dimension == expected[failedCall])
                #expect(renderer.activeResourceSnapshot() == before)
                #expect(renderer.lastCompletedPresentationGeneration == 0)
                #expect(presentCalls == 0)
            }
        }
    }

    @Test("growth preparation failures stay local across atlas raster context and encoder phases")
    @MainActor func growthPreparationFailuresAreAtomic() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let drawableDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 640, height: 128, mipmapped: false
        )
        drawableDescriptor.usage = .renderTarget
        guard let drawableTexture = device.makeTexture(descriptor: drawableDescriptor) else { return }
        let row = GUIVisualRow(kind: .normal, rowId: 2, bufLine: 0,
                               contentHash: 2, text: "fault", spans: [])
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: nativeContentGeometry(cols: 40, rows: 2)
        )
        let frame = FrameState(cols: 40, rows: 2)
        let cases: [(NativePresentationFailure.Phase, (inout NativeRenderFactories) -> Void)] = [
            (.atlas, { factories in factories.makeTexture = { _, _ in nil } }),
            (.raster, { factories in
                factories.makeRasterizer = {
                    BitmapRasterizer(factories: .init(
                        allocate: { _ in nil },
                        deallocate: { free($0) },
                        makeContext: { _, _, _, _, _, _ in nil }
                    ))
                }
            }),
            (.raster, { factories in
                factories.makeRasterizer = {
                    BitmapRasterizer(factories: .init(
                        allocate: { malloc($0) },
                        deallocate: { free($0) },
                        makeContext: { _, _, _, _, _, _ in nil }
                    ))
                }
            }),
            (.command, { factories in factories.makeEncoder = { _, _ in nil } })
        ]
        for (expectedPhase, configure) in cases {
            var reports: [NativePresentationFailure] = []
            var presentCalls = 0
            var factories = nativeTestFactories()
            configure(&factories)
            factories.schedulePresentation = { _, drawable, completion in
                presentCalls += 1
                completeTestPresentation(drawable, completion)
            }
            factories.reportFailure = { reports.append($0) }
            guard let renderer = CoreTextMetalRenderer(factories: factories) else {
                Issue.record("renderer unavailable")
                return
            }
            let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
            renderer.setupRenderers(fontManager: fontManager)
            let before = renderer.activeResourceSnapshot()
            renderer.render(
                frameState: frame, fontManager: fontManager,
                windowContents: [1: content],
                drawableProvider: { ReadbackDrawable(texture: drawableTexture) },
                viewportSize: CGSize(width: 640, height: 128), contentScale: 1,
                presentationInputSeq: 200
            )
            #expect(reports.count == 1)
            #expect(reports.first?.phase == expectedPhase)
            #expect(renderer.activeResourceSnapshot() == before)
            #expect(renderer.lastCompletedPresentationGeneration == 0)
            #expect(presentCalls == 0)
        }
    }

    @Test("submission gate failure preserves active generation and never registers present")
    @MainActor func submissionFailurePrecedesPresent() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        var reports: [NativePresentationFailure] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.preSubmit = { _ in throw InjectedSubmissionFailure.failed }
        factories.schedulePresentation = { _, drawable, completion in
            presentCalls += 1
            completeTestPresentation(drawable, completion)
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { ReadbackDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 77
        )

        #expect(presentCalls == 0)
        #expect(reports.count == 1)
        #expect(reports.first?.phase == .submission)
        #expect(renderer.lastNativePresentationFailure == reports.first)
        #expect(renderer.activeResourceSnapshot() == before)
        #expect(renderer.lastCompletedPresentationGeneration == 0)
    }

    @Test("completion failure cannot promote its candidate generation")
    @MainActor func completionFailureIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }
        var reports: [NativePresentationFailure] = []
        var finishedAttempts = 0
        var textPresentations = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completion(false, Int(MTLCommandBufferStatus.error.rawValue))
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else {
            Issue.record("renderer unavailable")
            return
        }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()
        renderer.render(
            snapshot: CommittedEditorSnapshot(generation: 1, frameSeq: 1, frameState: FrameState(cols: 4, rows: 4), themeColors: nil, surfaces: [], activeWindowId: nil, metadata: .empty), fontManager: fontManager,
            acquireDrawable: { $0(ReadbackDrawable(texture: texture)) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 301,
            onAttemptFinished: { _ in finishedAttempts += 1 },
            onInteractionPresented: { _, _, _ in textPresentations += 1 }
        )
        #expect(reports.count == 1)
        #expect(finishedAttempts == 1 && textPresentations == 0)
        #expect(reports.first?.phase == .completion)
        #expect(renderer.activeResourceSnapshot() == before)
        #expect(renderer.lastCompletedPresentationGeneration == 0)
    }

    @Test("renderer recovers after three consecutive completion failures")
    @MainActor func completionFailuresReleaseNativeSlots() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        var completionCalls = 0
        var presentCalls = 0
        var reports: [NativePresentationFailure] = []
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completionCalls += 1
            let succeeds = completionCalls > 3
            completion(succeeds, Int((succeeds ? MTLCommandBufferStatus.completed : .error).rawValue))
        }
        factories.schedulePresentation = { _, drawable, completion in
            presentCalls += 1
            completeTestPresentation(drawable, completion)
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)

        for sequence in 1...4 {
            renderer.render(
                frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
                drawableProvider: { ReadbackDrawable(texture: texture) },
                viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
                presentationInputSeq: UInt32(sequence)
            )
        }

        #expect(reports.count == 3)
        #expect(presentCalls == 1)
        #expect(renderer.lastCompletedPresentationGeneration == 4)
    }

    enum DisplayOutcome: CaseIterable {
        case displayed
        case dropped
        case scheduleError
    }

    @Test("input requires both successful scheduling and a positive display receipt", arguments: [false, true], DisplayOutcome.allCases)
    @MainActor func twoStagePresentationOrdering(receiptFirst: Bool, outcome: DisplayOutcome) throws {
        let drop = outcome == .dropped
        let failSchedule = outcome == .scheduleError
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var drawableReply: NativeDrawableReply?
        var presentCalls = 0
        var finishedAttempts: [NativeDrawAttemptOutcome] = []
        var scheduleReply: NativeCommandCompletion?
        var failures: [NativePresentationFailure] = []
        var textPresentations = 0
        let metrics = GUIFramePresentationMetrics()
        let committedFrame = GUICommittedFrame(generation: 3, frameSeq: 42)
        metrics.beginCommitted(frame: committedFrame, impact: .editor)
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.schedulePresentation = { _, _, completion in
            presentCalls += 1
            scheduleReply = completion
        }
        factories.reportFailure = { failures.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        renderer.presentationMetrics = metrics
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()
        let drawable = ReadbackDrawable(texture: texture)

        renderer.render(
            snapshot: CommittedEditorSnapshot(generation: 3, frameSeq: 42, frameState: FrameState(cols: 4, rows: 4), themeColors: nil, surfaces: [], activeWindowId: nil, metadata: .empty), fontManager: fontManager,
            acquireDrawable: { drawableReply = $0 },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 302,
            onAttemptFinished: { finishedAttempts.append($0) },
            onInteractionPresented: { snapshot, _, _ in
                #expect(snapshot.frameSeq == 42)
                textPresentations += 1
            }
        )
        #expect(completions.count == 1)
        #expect(finishedAttempts.isEmpty && textPresentations == 0)
        #expect(presentCalls == 0)
        #expect(metrics.snapshot().isEmpty)
        #expect(renderer.activeResourceSnapshot() == before)

        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(renderer.inFlightPresentationCount == 1)
        #expect(completions.count == 1)
        let reply = try #require(drawableReply)
        drawableReply = nil
        reply(drawable)
        #expect(completions.count == 2)
        #expect(finishedAttempts.isEmpty && textPresentations == 0)
        #expect(presentCalls == 0)
        #expect(metrics.snapshot() == [
            .init(frame: committedFrame, domain: .editor, outcome: .submitted)
        ])
        #expect(renderer.activeResourceSnapshot() == before)

        completions[1](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(presentCalls == 1)
        let scheduled = try #require(scheduleReply)
        if receiptFirst {
            if drop { drawable.drop() } else { drawable.show() }
        }
        #expect(renderer.inFlightPresentationCount == 1)
        #expect(finishedAttempts.isEmpty && textPresentations == 0)
        #expect(renderer.activeResourceSnapshot() == before)
        scheduled(!failSchedule, Int((failSchedule ? MTLCommandBufferStatus.error : .completed).rawValue))
        if !receiptFirst {
            if !failSchedule { #expect(renderer.inFlightPresentationCount == 1) }
            if drop { drawable.drop() } else { drawable.show() }
        }
        #expect(renderer.inFlightPresentationCount == 0)
        if failSchedule {
            #expect(failures.map(\.dimension) == [.presentationSchedule])
            #expect(finishedAttempts == [.displayFailed] && textPresentations == 0)
            #expect(renderer.activeResourceSnapshot() == before)
            return
        }
        #expect(failures.isEmpty)
        #expect(finishedAttempts == [drop ? .displayFailed : .retired])
        #expect(metrics.snapshot() == [
            .init(frame: committedFrame, domain: .editor, outcome: .submitted),
            .init(frame: committedFrame, domain: .editor, outcome: .presented)
        ])
        #expect(renderer.lastCompletedPresentationGeneration == 1)
        #expect(renderer.activeResourceSnapshot() != before)

        #expect(renderer.inFlightPresentationCount == 0)
        #expect(textPresentations == (drop ? 0 : 1))
    }

    @Test("old connection retires its slot without presenting or promoting resources", arguments: [false, true])
    @MainActor func oldConnectionCompletionOnlyRetiresResources(waitingForDrawable: Bool) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        let texture = try #require(device.makeTexture(descriptor: descriptor))

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var drawableReply: NativeDrawableReply?
        var finishedAttempts = 0
        var presentCalls = 0
        var promotedConnections: [UInt64] = []
        let currentConnectionID = Mutex<UInt64>(1)
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.schedulePresentation = { _, drawable, completion in
            presentCalls += 1
            completeTestPresentation(drawable, completion)
        }
        let renderer = try #require(CoreTextMetalRenderer(factories: factories))
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            snapshot: CommittedEditorSnapshot(generation: 9, frameSeq: 90, frameState: FrameState(cols: 4, rows: 4), themeColors: nil, surfaces: [], activeWindowId: nil, metadata: .empty), fontManager: fontManager,
            acquireDrawable: { drawableReply = $0 },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 1,
            connectionID: 1,
            presentationDiscardReason: { currentConnectionID.withLock { $0 == 1 ? nil : .connectionReplaced } },
            onAttemptFinished: { _ in finishedAttempts += 1 },
            onPresented: { _ in promotedConnections.append(1) }
        )
        #expect(renderer.inFlightPresentationCount == 1)
        #expect(completions.count == 1)

        if waitingForDrawable {
            completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
            #expect(renderer.inFlightPresentationCount == 1)
            #expect(finishedAttempts == 0)
            currentConnectionID.withLock { $0 = 2 }
            let reply = try #require(drawableReply)
            drawableReply = nil
            reply(ReadbackDrawable(texture: texture))
        } else {
            currentConnectionID.withLock { $0 = 2 }
            completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
            #expect(drawableReply == nil)
        }
        #expect(finishedAttempts == 1)
        #expect(renderer.inFlightPresentationCount == 0)
        #expect(completions.count == 1)
        #expect(presentCalls == 0)
        #expect(promotedConnections.isEmpty)
        #expect(renderer.activeResourceSnapshot() == before)

        let newFrame = GUICommittedFrame(connectionID: 2, generation: 1, frameSeq: 1)
        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { ReadbackDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 2, presentationFrame: newFrame,
            connectionID: 2,
            presentationDiscardReason: { currentConnectionID.withLock { $0 == 2 ? nil : .connectionReplaced } },
            onPresented: { _ in promotedConnections.append(2) }
        )
        #expect(completions.count == 2)
        completions[1](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(completions.count == 3)
        completions[2](true, Int(MTLCommandBufferStatus.completed.rawValue))

        #expect(renderer.inFlightPresentationCount == 0)
        #expect(presentCalls == 1)
        #expect(promotedConnections == [2])
        #expect(renderer.activeResourceSnapshot() != before)
    }

    @Test("a saturated native drawable pool does not block the main actor")
    @MainActor func saturatedDrawablePoolDoesNotBlockMainActor() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try #require(CoreTextMetalRenderer(device: device, factories: nativeTestFactories()))
        let layer = CAMetalLayer()
        layer.device = device
        layer.drawableSize = CGSize(width: 64, height: 64)
        layer.maximumDrawableCount = 3
        var held = autoreleasepool { (0..<layer.maximumDrawableCount).compactMap { _ in layer.nextDrawable() } }
        try #require(held.count == layer.maximumDrawableCount)

        let request = renderer.drawableRequest(for: layer)
        var released = false
        let acquired: Bool = await withCheckedContinuation { continuation in
            request { value in
                #expect(released)
                continuation.resume(returning: value != nil)
            }
            DispatchQueue.main.async {
                released = true
                held.removeAll()
            }
        }
        #expect(acquired)
    }

    @Test("warm native slots reuse draw buffers and render targets after three in-flight generations")
    @MainActor func warmNativeSlotsReuseResources() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }
        let row = GUIVisualRow(kind: .normal, rowId: 51, bufLine: 0,
                               contentHash: 51, text: "warm", spans: [])
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: nativeContentGeometry(cols: 4, rows: 4)
        )
        let frame = FrameState(cols: 4, rows: 4)

        var bufferAllocations = 0
        var textureAllocations = 0
        var factories = nativeTestFactories()
        factories.makeBuffer = { device, length, options in
            bufferAllocations += 1
            return device.makeBuffer(length: length, options: options)
        }
        factories.makeTexture = { device, descriptor in
            textureAllocations += 1
            return device.makeTexture(descriptor: descriptor)
        }
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)

        for seq in 1...3 {
            renderer.render(
                frameState: frame, fontManager: fontManager,
                windowContents: [1: content], drawableProvider: { ReadbackDrawable(texture: texture) },
                viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
                presentationInputSeq: UInt32(seq)
            )
        }
        let warmBufferAllocations = bufferAllocations
        let warmTextureAllocations = textureAllocations

        renderer.render(
            frameState: frame, fontManager: fontManager,
            windowContents: [1: content], drawableProvider: { ReadbackDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 4
        )

        #expect(bufferAllocations == warmBufferAllocations)
        #expect(textureAllocations == warmTextureAllocations)
        #expect(renderer.lastCompletedPresentationGeneration == 4)
    }

    @Test("a fourth native generation defers without failure until a complete slot releases")
    @MainActor func fourthInFlightGenerationDefersUntilCompleteSlotRelease() {
        guard let device = MTLCreateSystemDefaultDevice() else {
            Issue.record("Metal device is required for native generation coverage")
            return
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            Issue.record("Metal texture is required for native generation coverage")
            return
        }

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var reports: [NativePresentationFailure] = []
        var capacityAvailableCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else {
            Issue.record("Native renderer is required for generation coverage")
            return
        }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        renderer.onPresentationCapacityAvailable = { capacityAvailableCalls += 1 }
        let drawable = ReadbackDrawable(texture: texture)

        var outcomes: [NativeRenderSubmissionOutcome] = []
        for sequence in 1...4 {
            outcomes.append(renderer.render(
                frameState: FrameState(cols: 4, rows: 4),
                fontManager: fontManager,
                drawableProvider: { drawable },
                viewportSize: CGSize(width: 64, height: 64),
                contentScale: 1,
                presentationInputSeq: UInt32(sequence)
            ))
        }

        #expect(outcomes == [.submitted, .submitted, .submitted, .deferredCapacity])
        #expect(completions.count == 3)
        #expect(reports.isEmpty)
        #expect(renderer.capacityDeferralCount == 1)
        #expect(capacityAvailableCalls == 0)
        #expect(renderer.inFlightPresentationCount == 3)

        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(completions.count == 4)
        #expect(capacityAvailableCalls == 0)
        #expect(renderer.inFlightPresentationCount == 3)

        completions[3](true, Int(MTLCommandBufferStatus.completed.rawValue))
        #expect(capacityAvailableCalls == 1)
        #expect(renderer.inFlightPresentationCount == 2)
        #expect(renderer.lastCompletedPresentationGeneration == 1)
    }

    @Test("failed frame preserves a populated completed frame")
    @MainActor func failedFramePreservesPopulatedFrame() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }
        let row = GUIVisualRow(kind: .normal, rowId: 41, bufLine: 0,
                               contentHash: 41, text: "ok", spans: [])
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, rows: [row], selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: nativeContentGeometry(cols: 4, rows: 4)
        )
        let frame = FrameState(cols: 4, rows: 4)

        var refuseSubmission = false
        var reports: [NativePresentationFailure] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.preSubmit = { _ in
            if refuseSubmission { throw InjectedSubmissionFailure.failed }
        }
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.schedulePresentation = { _, drawable, completion in
            presentCalls += 1
            completeTestPresentation(drawable, completion)
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let drawable = ReadbackDrawable(texture: texture)

        renderer.render(
            frameState: frame, fontManager: fontManager,
            windowContents: [1: content], drawableProvider: { drawable },
            viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 310
        )
        let completed = renderer.activeResourceSnapshot()
        #expect(renderer.lastCompletedPresentationGeneration == 1)
        #expect(completed.allocator?.occupiedCount == 1)
        #expect(presentCalls == 1)

        refuseSubmission = true
        renderer.render(
            frameState: frame, fontManager: fontManager,
            windowContents: [1: content], drawableProvider: { drawable },
            viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 311
        )

        #expect(reports.count == 1)
        #expect(reports.first?.phase == .submission)
        #expect(presentCalls == 1)
        #expect(renderer.activeResourceSnapshot() == completed)
        #expect(renderer.lastCompletedPresentationGeneration == 1)
    }

    @Test("late older renderer completion cannot replace newer resources", arguments: [false, true])
    @MainActor func rendererCompletionOrdering(waitingOnCopy: Bool) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.schedulePresentation = { _, drawable, completion in
            presentCalls += 1
            completeTestPresentation(drawable, completion)
        }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let drawable = ReadbackDrawable(texture: texture)

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { drawable }, viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 320
        )
        renderer.render(
            frameState: FrameState(cols: 5, rows: 4), fontManager: fontManager,
            drawableProvider: { drawable }, viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 321
        )
        try #require(completions.count == 2)

        let olderCompletion = completions[0]
        let newerCompletion = completions[1]
        if waitingOnCopy {
            olderCompletion(true, Int(MTLCommandBufferStatus.completed.rawValue))
            try #require(completions.count == 3)
        }

        newerCompletion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        try #require(completions.count == (waitingOnCopy ? 4 : 3))
        completions[completions.count - 1](true, Int(MTLCommandBufferStatus.completed.rawValue))
        let newer = renderer.activeResourceSnapshot()
        #expect(renderer.lastCompletedPresentationGeneration == 2)
        #expect(presentCalls == 1)

        if waitingOnCopy {
            completions[2](true, Int(MTLCommandBufferStatus.completed.rawValue))
        } else {
            olderCompletion(true, Int(MTLCommandBufferStatus.completed.rawValue))
            #expect(completions.count == 3)
        }
        #expect(renderer.inFlightPresentationCount == 0)
        #expect(renderer.activeResourceSnapshot() == newer)
        #expect(renderer.lastCompletedPresentationGeneration == 2)
        #expect(presentCalls == 1)
    }

    @Test("renderer setup rejects promotion from an older configuration epoch")
    @MainActor func setupInvalidatesInFlightCandidate() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        typealias Completion = @MainActor @Sendable (Bool, Int) -> Void
        var completions: [Completion] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in completions.append(completion) }
        factories.schedulePresentation = { _, drawable, completion in
            presentCalls += 1
            completeTestPresentation(drawable, completion)
        }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { ReadbackDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 303
        )
        #expect(completions.count == 1)

        fontManager.setPrimaryFont(FontManager.Configuration(
            family: "Menlo", size: 15, scale: 2, ligatures: true, weight: 2
        ))
        renderer.setupRenderers(fontManager: fontManager)
        let configured = renderer.activeResourceSnapshot()
        completions[0](true, Int(MTLCommandBufferStatus.completed.rawValue))

        #expect(completions.count == 1)
        #expect(presentCalls == 0)
        #expect(renderer.activeResourceSnapshot() == configured)
        #expect(renderer.lastCompletedPresentationGeneration == 0)
    }

    @Test("presentation-copy submission failure leaves drawable and resources untouched")
    @MainActor func presentationCopySubmissionFailureIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 64, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        var reports: [NativePresentationFailure] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.prePresentationSubmit = { _ in throw InjectedSubmissionFailure.failed }
        factories.schedulePresentation = { _, drawable, completion in
            presentCalls += 1
            completeTestPresentation(drawable, completion)
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { ReadbackDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64), contentScale: 1,
            presentationInputSeq: 304
        )

        #expect(reports.count == 1)
        #expect(reports.first?.phase == .submission)
        #expect(reports.first?.dimension == .presentationCopy)
        #expect(presentCalls == 0)
        #expect(renderer.activeResourceSnapshot() == before)
    }

    @Test("oversized viewport fails before integer conversion or allocation")
    @MainActor func oversizedViewportIsTyped() {
        var reports: [NativePresentationFailure] = []
        var factories = nativeTestFactories()
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { nil },
            viewportSize: CGSize(width: CGFloat.greatestFiniteMagnitude, height: 64),
            contentScale: 1, presentationInputSeq: 307
        )

        #expect(reports.count == 1)
        #expect(reports.first?.dimension == .textureWidth)
        #expect(reports.first?.reason == .limit)
    }

    @Test("resized late-acquired drawable is rejected before copy or presentation")
    @MainActor func resizedDrawableIsAtomic() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb, width: 65, height: 64, mipmapped: false
        )
        descriptor.usage = .renderTarget
        guard let texture = device.makeTexture(descriptor: descriptor) else { return }

        var reports: [NativePresentationFailure] = []
        var presentCalls = 0
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.schedulePresentation = { _, drawable, completion in
            presentCalls += 1
            completeTestPresentation(drawable, completion)
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { ReadbackDrawable(texture: texture) },
            viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 306
        )

        #expect(reports.count == 1)
        #expect(reports.first?.dimension == .textureWidth)
        #expect(reports.first?.reason == .mismatch)
        #expect(presentCalls == 0)
        #expect(renderer.activeResourceSnapshot() == before)
    }

    @Test("nil late-acquired drawable failure is typed and leaves resources untouched")
    @MainActor func nilDrawableIsAtomic() {
        var reports: [NativePresentationFailure] = []
        var receiptOutcomes: [NativeOperationResult.Outcome] = []
        var factories = nativeTestFactories()
        factories.observeCompletion = { _, completion in
            completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
        }
        factories.reportFailure = { reports.append($0) }
        guard let renderer = CoreTextMetalRenderer(factories: factories) else { return }
        renderer.onNativePresentationFailure = { _, outcome in receiptOutcomes.append(outcome) }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        renderer.setupRenderers(fontManager: fontManager)
        let before = renderer.activeResourceSnapshot()

        renderer.render(
            frameState: FrameState(cols: 4, rows: 4), fontManager: fontManager,
            drawableProvider: { nil }, viewportSize: CGSize(width: 64, height: 64),
            contentScale: 1, presentationInputSeq: 305,
            presentationFrame: GUICommittedFrame(generation: 2, frameSeq: 305)
        )

        #expect(reports.count == 1)
        #expect(reports.first?.phase == .drawable)
        #expect(reports.first?.frameSequence == 305)
        #expect(receiptOutcomes == [.unavailable])
        #expect(renderer.activeResourceSnapshot() == before)
    }

    @Test("device dimensions tighten configured policy")
    func deviceLimits() {
        #expect(throws: NativePresentationFailure.self) {
            _ = try NativeRenderDemand.checked(
                textureWidth: 65, slotHeight: 1, atlasSlots: 1,
                lineInstances: 0, lineStride: 32,
                quadInstances: 0, quadStride: 48, quadBufferCount: 3,
                policy: policy, deviceTextureWidth: 64,
                deviceTextureHeight: 128, deviceMaxBufferLength: 8_192
            )
        }
    }
}
