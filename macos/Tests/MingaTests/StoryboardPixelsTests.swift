import AppKit
import Testing

@Suite("Storyboard contrast samples")
struct StoryboardPixelsTests {
    private let side = 48
    private var frame: CGRect { CGRect(x: 0, y: 0, width: side, height: side) }

    @Test("Thin text uses supported near-opaque pixels without dropping a second ink")
    func thinText() throws {
        let pixels = try bitmap(background: 0x14161b, swatches: [
            (0x2c4e6d, 4), (0x50a4e9, 2), (0x50a3e8, 1), (0x65c4ff, 1),
            (0x797c86, 4), (0x838690, 1), (0x82858f, 1), (0x81848e, 1),
            (0xaa6347, 4),
        ])
        let result = try #require(pixels.sample(frame, countNearbyShades: true))
        #expect(result.bg == "#14161b")
        #expect(result.inks == ["#50a4e9", "#82858f", "#aa6347"])
    }

    @Test("A shade between two ink directions leaves both original inks visible")
    func ambiguousShade() throws {
        let pixels = try bitmap(background: 0x14161b, swatches: [
            (0x50a4e9, 4), (0x465564, 4), (0x6da9dc, 1), (0x6da9db, 1), (0x6ea9dc, 1),
        ])
        let result = try #require(pixels.sample(frame, countNearbyShades: true))
        #expect(result.inks == ["#465564", "#50a4e9"])
    }

    @Test("A Metal blend is an edge only beside the matching stem")
    func metalGlyphEdges() throws {
        let glyph: [(UInt32, Int)] = [
            (0xdf8e1d, 16), (0xeff1f5, side - 16),
            (0xd69453, 16), (0xeff1f5, side - 16),
            (0xc9b7ad, 16), (0xeff1f5, side - 16),
        ]
        let pixels = try bitmap(background: 0xeff1f5, swatches: glyph)
        let result = try #require(pixels.inks(frame))
        #expect(result.bg == "#eff1f5")
        #expect(result.inks == ["#df8e1d"])

        // A separate weak glyph can have exactly the colour of another glyph's antialiased edge.
        let withWeakGlyph = try bitmap(background: 0xeff1f5, swatches: glyph + [(0xeff1f5, 2 * side), (0xc9b7ad, 14)])
        #expect(withWeakGlyph.inks(frame)?.inks == ["#c9b7ad", "#df8e1d"])
    }

    @Test("The Metal edge test uses the selected surface, not the dominant background")
    func metalGlyphOnSelection() throws {
        let glyph = Array(repeating: [(UInt32(0xc6d0f5), 1), (UInt32(0x787e95), 1)], count: 16).flatMap { $0 }
        let pixels = try bitmap(background: 0xeff1f5, swatches: [(0x313244, 96)] + glyph)
        #expect(pixels.inks(frame)?.inks == ["#c6d0f5"])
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
