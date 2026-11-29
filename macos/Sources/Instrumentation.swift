/// Startup timing instrumentation. Visible in Instruments (os_signpost)
/// and Console.app without depending on the BEAM being alive.

import os
import Foundation
import Darwin
import MingaUI
import Metal
import QuartzCore

let startupLog = OSLog(subsystem: PortLogger.subsystem, category: "Startup")
let renderLog = OSLog(subsystem: PortLogger.subsystem, category: "Render")
let protocolLog = OSLog(subsystem: PortLogger.subsystem, category: "Protocol")
let inputLog = OSLog(subsystem: PortLogger.subsystem, category: "Input")

/// Interval signposts for the main-thread frame transaction path: `FrameStage`, `FrameFreeze`, and `FramePublish`.
///
/// They share the `Render` category with the renderer's `Frame` interval, so `xctrace` and Instruments record them with the existing frame signposts. Each frame emits at most one interval of each name per packet, and every interval carries `frame=<frameSeq>`. The dynamic-tracing category would make them free when nothing records, but `xctrace record` does not enable that category, so it cannot produce the measurement recorded on issue #3652, which also measures the cost of these intervals.
let frameTransactionSignposter = OSSignposter(logHandle: renderLog)

/// Emits opt-in startup probe timestamps to stderr, which is separate from the protocol transport.
func recordStartupPhase(_ phase: String, frameSequence: UInt32 = 0, presentedTime: Double = 0) {
    guard ProcessInfo.processInfo.environment["MINGA_STARTUP_TIMER"] == "1" else { return }
    let line = "[startup-native] \(phase) uptime_ns=\(DispatchTime.now().uptimeNanoseconds) frame=\(frameSequence) presented_time=\(presentedTime)\n"
    line.withCString { bytes in
        _ = Darwin.write(STDERR_FILENO, bytes, strlen(bytes))
    }
}

// Non-merge probe. A marked prompt can be recognized without trusting a callback or published layout.
let nativeDisplayProbeTag = ProcessInfo.processInfo.environment["MINGA_NATIVE_DISPLAY_PROBE_TAG"]
    .flatMap { UInt32($0) }.map { $0 & 0xFFFFF }

func recordNativeDisplayProbe(_ message: @autoclosure () -> String) {
    guard let tag = nativeDisplayProbeTag else { return }
    let line = "DISPLAY_PROBE tag=\(tag) mach=\(mach_absolute_time()) \(message())\n"
    line.withCString { _ = Darwin.write(STDERR_FILENO, $0, strlen($0)) }
}

func encodeNativeDisplayProbeMark(
    generation: UInt64, aperture: CGRect, viewport: SIMD2<Float>, scale: Float,
    encoder: MTLRenderCommandEncoder, pipeline: MTLRenderPipelineState
) {
    guard let tag = nativeDisplayProbeTag, generation < 256 else { return }
    let code = (tag << 8) | UInt32(generation)
    let count = 30
    let pitch = max(2, round(3 * scale))
    let x = floor(Float(aperture.maxX) * scale) - Float(count + 2) * pitch
    let y = ceil(Float(aperture.minY) * scale) + pitch
    guard x >= Float(aperture.minX) * scale, y + pitch <= Float(aperture.maxY) * scale else { return }
    var uniforms = CTUniformsGPU(viewportSize: viewport, scrollOffset: .zero)
    var params = BgParamsGPU(scale: scale)
    withUnsafeTemporaryAllocation(of: QuadGPU.self, capacity: count) { quads in
        let base = quads.baseAddress!
        for i in 0..<count {
            var quad = QuadGPU()
            quad.position = SIMD2<Float>(x + Float(i) * pitch, y)
            quad.size = SIMD2<Float>(pitch, pitch)
            quad.alpha = 1
            switch i {
            case 0: quad.color = SIMD3<Float>(1, 0, 1)
            case 1: quad.color = SIMD3<Float>(0, 1, 1)
            default: quad.color = SIMD3<Float>(repeating: code & (1 << (i - 2)) == 0 ? 0 : 1)
            }
            base.advanced(by: i).initialize(to: quad)
        }
        defer { base.deinitialize(count: count) }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(base, length: count * MemoryLayout<QuadGPU>.stride, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<CTUniformsGPU>.size, index: 1)
        encoder.setFragmentBytes(&params, length: MemoryLayout<BgParamsGPU>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
    }
    recordNativeDisplayProbe("mark generation=\(generation) code=\(code) x=\(x) y=\(y) pitch=\(pitch)")
}

func recordNativeDisplayProbeDrawable(_ drawable: CAMetalDrawable, generation: UInt64, frame: UInt32, connection: UInt64, epoch: UInt64) {
    recordNativeDisplayProbe("submit generation=\(generation) frame=\(frame) connection=\(connection) epoch=\(epoch) layer=\(ObjectIdentifier(drawable.layer)) drawable=\(drawable.drawableID)")
}
