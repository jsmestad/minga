import Foundation
import Metal
import QuartzCore
@testable import MingaUI

/// Offscreen tests use a fake drawable, which cannot be scheduled by Metal.
@MainActor
func completeTestPresentation(_ drawable: CAMetalDrawable, _ completion: NativeCommandCompletion) {
    completion(true, Int(MTLCommandBufferStatus.completed.rawValue))
    testDrawable(drawable).show()
}

@MainActor
func testDrawable(_ drawable: CAMetalDrawable) -> ReadbackDrawable {
    guard let drawable = drawable as? ReadbackDrawable else {
        preconditionFailure("expected an offscreen test drawable")
    }
    return drawable
}

/// Production Metal resources, with shader lookup extended to the test bundle.
@MainActor
func offscreenNativeTestFactories() -> NativeRenderFactories {
    var factories = NativeRenderFactories.production
    factories.makeLibrary = { device in
        Bundle.allBundles.lazy.compactMap { try? device.makeDefaultLibrary(bundle: $0) }.first
    }
    factories.observeDisplay = { drawable, receive in testDrawable(drawable).observeDisplay(receive) }
    factories.schedulePresentation = { _, drawable, completion in
        completeTestPresentation(drawable, completion)
    }
    return factories
}

/// Constructs the same production renderer for temporal and corpus pixel tests.
@MainActor
func makeOffscreenRenderer(device: MTLDevice? = MTLCreateSystemDefaultDevice(),
                           factories: NativeRenderFactories,
                           fontManager: FontManager) -> CoreTextMetalRenderer? {
    guard let renderer = CoreTextMetalRenderer(device: device, factories: factories) else { return nil }
    renderer.setupRenderers(fontManager: fontManager)
    return renderer
}
