import AppKit
import Testing

@Suite("Storyboard ink samples")
struct StoryboardPixelsTests {
    private let side = 48
    private var frame: CGRect { CGRect(x: 0, y: 0, width: side, height: side) }

    @Test("Each ink direction keeps its strongest stem and drops its antialiased edges")
    func inkDirections() throws {
        let pixels = try bitmap(background: 0x14161b, swatches: [
            (0x50a4e9, 8), (0x2c4e6d, 4), (0xaa6347, 8),
        ])
        let result = try #require(pixels.sample(frame))
        #expect(result.bg == "#14161b")
        #expect(result.inks == ["#50a4e9", "#aa6347"])
    }

    @Test("A single-ink glyph needs three strong pixels")
    func singleInk() throws {
        let drawn = try bitmap(background: 0xeff1f5, swatches: [(0x4c4f69, 2), (0x4c4f6a, 1)])
        // The third strongest pixel is the reported ink.
        #expect(drawn.sample(frame, singleInk: true)?.inks == ["#4c4f6a"])
        let isolated = try bitmap(background: 0xeff1f5, swatches: [(0x4c4f69, 1)])
        #expect(isolated.sample(frame, singleInk: true) == nil)
    }

    private func bitmap(background: UInt32, swatches: [(UInt32, Int)]) throws -> StoryboardPixels {
        let foreground = swatches.flatMap { Array(repeating: $0.0, count: $0.1) }
        let colors = foreground + Array(repeating: background, count: side * side - foreground.count)
        let bytes = Data(colors.flatMap { color in
            [UInt8(truncatingIfNeeded: color >> 16), UInt8(truncatingIfNeeded: color >> 8), UInt8(truncatingIfNeeded: color), 255]
        })
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                         space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        return try #require(StoryboardPixels(png: png, scale: 1))
    }
}
