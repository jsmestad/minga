import AppKit

/// Colours read from a captured storyboard window, so the layout audit can tell that a part drew visible ink (#4036).
///
/// The surface under a part is its most common colour. Text is antialiased, so its edge pixels are blends of the
/// surface and the ink; the ink itself is the colour farthest from the surface in its direction that still covers a
/// few pixels, the full-coverage stem of a glyph. Colours are hex strings so the audit never decodes the PNG.
struct StoryboardPixels {
    private static let transparent: UInt32 = 1 << 24
    private let width: Int
    private let height: Int
    private let rgb: [UInt32]
    let scale: CGFloat

    init?(png: Data, scale: CGFloat) {
        guard let bitmap = NSBitmapImageRep(data: png),
              let srgb = bitmap.converting(to: .sRGB, renderingIntent: .default) else { return nil }
        width = srgb.pixelsWide
        height = srgb.pixelsHigh
        self.scale = scale
        let samples = srgb.samplesPerPixel
        let hasAlpha = srgb.hasAlpha
        guard let data = srgb.bitmapData, srgb.bitsPerSample == 8, !srgb.isPlanar,
              samples == 3 || (samples == 4 && hasAlpha) else { return nil }
        let firstAlpha = hasAlpha && srgb.bitmapFormat.contains(.alphaFirst)
        let alphaOffset = firstAlpha ? 0 : 3
        let colorOffset = firstAlpha ? 1 : 0
        let rowBytes = srgb.bytesPerRow
        // AppKit can store an opaque RGB bitmap in four bytes per pixel even though it reports three samples.
        let pixelStride = srgb.bitsPerPixel / 8
        var pixels = [UInt32](repeating: 0, count: width * height)
        for y in 0..<height {
            let sourceRow = y * rowBytes
            let targetRow = y * width
            for x in 0..<width {
                let base = sourceRow + x * pixelStride
                if hasAlpha && data[base + alphaOffset] < 255 {
                    pixels[targetRow + x] = Self.transparent
                } else {
                    let color = base + colorOffset
                    pixels[targetRow + x] = (UInt32(data[color]) << 16) | (UInt32(data[color + 1]) << 8) | UInt32(data[color + 2])
                }
            }
        }
        rgb = pixels
    }

    /// The surface and the inks under a part given in window points, or nil for an empty frame. The surface is the
    /// most common colour; each ink is the farthest colour in its direction from the surface that covers a few pixels,
    /// so an icon and the words beside it come out as two inks and their antialiased edges as none.
    func sample(_ frame: CGRect, singleInk: Bool = false) -> (inks: [String], bg: String)? {
        guard let counts = histogram(frame),
              let bg = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        let visible = counts.filter { $0.key != bg && Self.distance($0.key, bg) > 24 }
        let orderedInks = visible.sorted { Self.distance($0.key, bg) > Self.distance($1.key, bg) }
        if singleInk {
            // A small monochrome glyph may have three strong pixels without any three identical RGB values.
            // Use the third strongest actual pixel so one isolated pixel does not count as a drawn glyph.
            var remaining = 3
            for (color, count) in orderedInks {
                remaining -= count
                if remaining <= 0 { return ([Self.hex(color)], Self.hex(bg)) }
            }
            return nil
        }
        let floor = max(3, (visible.values.max() ?? 0) / 20)
        var anchors: [UInt32] = []
        for (color, count) in orderedInks where count >= floor
            && !anchors.contains(where: { Self.sameDirection(color, $0, from: bg) }) {
            anchors.append(color)
        }
        guard !anchors.isEmpty else { return nil }
        return (anchors.map(Self.hex).sorted(), Self.hex(bg))
    }

    private func histogram(_ frame: CGRect) -> [UInt32: Int]? {
        let x0 = max(Int((frame.minX * scale).rounded(.down)), 0)
        let y0 = max(Int((frame.minY * scale).rounded(.down)), 0)
        let x1 = min(Int((frame.maxX * scale).rounded(.up)), width)
        let y1 = min(Int((frame.maxY * scale).rounded(.up)), height)
        guard x1 > x0, y1 > y0 else { return nil }
        var counts: [UInt32: Int] = [:]
        for y in y0..<y1 {
            let row = y * width
            for x in x0..<x1 where rgb[row + x] != Self.transparent {
                counts[rgb[row + x], default: 0] += 1
            }
        }
        return counts
    }

    private static func channels(_ color: UInt32) -> (Double, Double, Double) {
        (Double(color >> 16 & 255), Double(color >> 8 & 255), Double(color & 255))
    }

    private static func distance(_ a: UInt32, _ b: UInt32) -> Double {
        let (ar, ag, ab) = channels(a), (br, bg, bb) = channels(b)
        return ((ar - br) * (ar - br) + (ag - bg) * (ag - bg) + (ab - bb) * (ab - bb)).squareRoot()
    }

    /// True when `a` lies on the blend from `surface` toward `b`: an antialiased edge of the same ink.
    private static func sameDirection(_ a: UInt32, _ b: UInt32, from surface: UInt32) -> Bool {
        let (sr, sg, sb) = channels(surface), (ar, ag, ab) = channels(a), (br, bg, bb) = channels(b)
        let va = (ar - sr, ag - sg, ab - sb), vb = (br - sr, bg - sg, bb - sb)
        let dot = va.0 * vb.0 + va.1 * vb.1 + va.2 * vb.2
        let na = (va.0 * va.0 + va.1 * va.1 + va.2 * va.2).squareRoot()
        let nb = (vb.0 * vb.0 + vb.1 * vb.1 + vb.2 * vb.2).squareRoot()
        guard na > 0, nb > 0 else { return true }
        return dot / (na * nb) > 0.99
    }

    private static func hex(_ color: UInt32) -> String { String(format: "#%06x", color) }
}
