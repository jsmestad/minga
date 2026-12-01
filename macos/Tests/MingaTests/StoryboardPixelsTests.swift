import AppKit
import Testing

@Suite("Storyboard contrast samples")
struct StoryboardPixelsTests {
    @Test("Thin text uses supported near-opaque pixels without dropping a second ink")
    func thinText() throws {
        let pixels = try bitmap(background: 0x14161b, swatches: [
            (0x2c4e6d, 4), (0x50a4e9, 2), (0x50a3e8, 1), (0x65c4ff, 1),
            (0x797c86, 4), (0x838690, 1), (0x82858f, 1), (0x81848e, 1),
            (0xaa6347, 4),
        ])
        let result = try #require(pixels.sample(CGRect(x: 0, y: 0, width: 32, height: 32), countNearbyShades: true))
        #expect(result.bg == "#14161b")
        #expect(result.inks == ["#50a4e9", "#838690", "#aa6347"])
    }

    @Test("A Metal glyph edge is not a separate ink, but distinct weak ink still counts")
    func metalGlyphEdges() throws {
        let pixels = try bitmap(background: 0xeff1f5, swatches: [
            (0xdf8e1d, 16), (0xc9b7ad, 14), (0x91a9a2, 14),
        ])
        let result = try #require(pixels.inks(CGRect(x: 0, y: 0, width: 32, height: 32)))
        #expect(result.bg == "#eff1f5")
        #expect(result.inks == ["#91a9a2", "#df8e1d"])
    }

    private func bitmap(background: UInt32, swatches: [(UInt32, Int)]) throws -> StoryboardPixels {
        let foreground = swatches.flatMap { Array(repeating: $0.0, count: $0.1) }
        let colors = foreground + Array(repeating: background, count: 32 * 32 - foreground.count)
        let bytes = Data(colors.flatMap { color in
            [UInt8(truncatingIfNeeded: color >> 16), UInt8(truncatingIfNeeded: color >> 8), UInt8(truncatingIfNeeded: color), 255]
        })
        let provider = try #require(CGDataProvider(data: bytes as CFData))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGImage(width: 32, height: 32, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 128,
                                         space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        return try #require(StoryboardPixels(png: png, scale: 1))
    }
}
