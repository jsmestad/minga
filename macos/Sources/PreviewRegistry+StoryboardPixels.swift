import AppKit

/// Colours read from a captured storyboard window, for the layout audit's contrast rule (#4036).
///
/// The surface under a part is its most common colour. Text is antialiased, so its edge pixels are blends of the
/// surface and the ink; the ink itself is the colour farthest from the surface in its direction that still covers a
/// few pixels, the full-coverage stem of a glyph. Colours are hex strings so the audit never decodes the PNG.
struct StoryboardPixels {
    private static let transparent: UInt32 = 1 << 24
    private static let linearSRGB = (0...255).map { byte in
        let value = Double(byte) / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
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
    func sample(_ frame: CGRect, excluding covered: [CGRect] = [], singleInk: Bool = false,
                countNearbyShades: Bool = false) -> (inks: [String], bg: String)? {
        guard let histogram = histogram(frame, excluding: covered),
              let bg = histogram.counts.max(by: { $0.value < $1.value })?.key else { return nil }
        let counts = histogram.counts
        let visible = counts.filter { $0.key != bg && Self.distance($0.key, bg) > 24 }
        if singleInk {
            // A small monochrome glyph may have three strong pixels without any three identical RGB values.
            // Use the third strongest actual pixel so one isolated pixel cannot pass the contrast check.
            var remaining = 3
            for (color, count) in visible.sorted(by: { Self.distance($0.key, bg) > Self.distance($1.key, bg) }) {
                remaining -= count
                if remaining <= 0 { return ([Self.hex(color)], Self.hex(bg)) }
            }
            return nil
        }
        let floor = max(3, (visible.values.max() ?? 0) / 20)
        let orderedInks = visible.sorted { Self.distance($0.key, bg) > Self.distance($1.key, bg) }
        var anchors: [UInt32] = []
        for (color, count) in orderedInks where count >= floor
            && !anchors.contains(where: { Self.sameDirection(color, $0, from: bg) }) {
            anchors.append(color)
        }
        guard !anchors.isEmpty else { return nil }
        let inks = countNearbyShades ? anchors.map { anchor in
            // Do not let a refined shade merge two original ink directions, or let an isolated pixel pass.
            orderedInks.prefix(while: { $0.key != anchor }).first { shade, count in
                guard Self.sameDirection(shade, anchor, from: bg),
                      !anchors.contains(where: { $0 != anchor && Self.sameDirection(shade, $0, from: bg) }) else { return false }
                var support = count
                for (neighbor, population) in visible where support < 3 && neighbor != shade && Self.distance(neighbor, shade) <= 3 {
                    support += population
                }
                return support >= 3
            }?.key ?? anchor
        } : anchors
        return (inks.map(Self.hex).sorted(), Self.hex(bg))
    }

    /// The surface and every distinct ink in a frame: per direction away from a surface, the farthest colour that
    /// covers enough pixels to be a stem. A region can have several surfaces (the editor background, the cursor
    /// line, a selection); a colour that lies between any surface and a kept ink is an antialiased edge, not an ink.
    /// Syntax colours in the editor come out once each.
    func inks(_ frame: CGRect, minimumPixels: Int = 12, excluding covered: [CGRect] = [],
              excludingMarks marks: [CGRect] = []) -> (bg: String, inks: [String])? {
        guard let histogram = histogram(frame, excluding: covered + marks, identifyBands: !covered.isEmpty),
              let bg = histogram.counts.max(by: { $0.value < $1.value })?.key else { return nil }
        let counts = histogram.counts
        let total = counts.values.reduce(0, +)
        var surfaces = histogram.bands
        for (color, count) in counts where count * 50 >= total {
            surfaces.insert(color)
        }
        let visible = counts.filter { entry in
            !surfaces.contains(entry.key) && surfaces.allSatisfy { Self.distance(entry.key, $0) > 24 }
        }
        // A glyph's stems repeat its ink many times; an antialiased blend is scattered. Keep colours that cover at
        // least a twentieth as many pixels as the most common ink.
        let floor = max(minimumPixels, (visible.values.max() ?? 0) / 20)
        let candidates = visible.filter { $0.value >= floor }
            .sorted { Self.distance($0.key, bg) > Self.distance($1.key, bg) }
        let edges = lineTextureEdges(candidates.map(\.key), on: surfaces)
        let countsWithoutEdges = edges.isEmpty ? visible : removingEdges(edges, from: visible, in: histogram.region, floor: floor)
        var kept: [UInt32] = []
        for (color, _) in candidates where countsWithoutEdges[color, default: 0] >= floor
            && !kept.contains(where: { ink in
                surfaces.contains { Self.sameDirection(color, ink, from: $0) && Self.distance(color, $0) < Self.distance(ink, $0) }
            }) {
            kept.append(color)
        }
        return (Self.hex(bg), kept.map(Self.hex).sorted())
    }

    private func lineTextureEdges(_ colors: [UInt32], on surfaces: Set<UInt32>) -> [UInt32: Set<UInt32>] {
        var edges: [UInt32: Set<UInt32>] = [:]
        for color in colors {
            for ink in colors where color != ink {
                if surfaces.contains(where: {
                    Self.distance(color, $0) < Self.distance(ink, $0) && Self.lineTextureEdge(color, ink: ink, surface: $0)
                }) {
                    edges[color, default: []].insert(ink)
                }
            }
        }
        return edges
    }

    private func removingEdges(_ edges: [UInt32: Set<UInt32>], from counts: [UInt32: Int],
                               in region: Region, floor: Int) -> [UInt32: Int] {
        var remaining = counts
        region.forEachSpan { span, y in
            let row = y * width
            for x in span {
                let color = rgb[row + x]
                guard let stems = edges[color], let count = remaining[color], count >= floor else { continue }
                // The same RGB can be a genuine ink elsewhere. Sample within two backing pixels of the stem,
                // since a Metal glyph can have two rows of partial coverage at its edge.
                let touchesStem = (y - 2...y + 2).contains { neighborY in
                    (x - 2...x + 2).contains { neighborX in
                        region.contains(x: neighborX, y: neighborY) && stems.contains(rgb[neighborY * width + neighborX])
                    }
                }
                if touchesStem { remaining[color] = count - 1 }
            }
        }
        return remaining
    }

    private struct Region {
        let x: Range<Int>
        let y: Range<Int>
        let holes: [(x: Range<Int>, y: Range<Int>)]

        func contains(x: Int, y: Int) -> Bool {
            self.x.contains(x) && self.y.contains(y) && !holes.contains { $0.x.contains(x) && $0.y.contains(y) }
        }

        func forEachSpan(_ body: (Range<Int>, Int) -> Void) {
            for row in y {
                var from = x.lowerBound
                for hole in holes where hole.y.contains(row) {
                    if from < hole.x.lowerBound { body(from..<hole.x.lowerBound, row) }
                    from = max(from, hole.x.upperBound)
                }
                if from < x.upperBound { body(from..<x.upperBound, row) }
            }
        }
    }

    private func histogram(_ frame: CGRect, excluding covered: [CGRect], identifyBands: Bool = false)
        -> (counts: [UInt32: Int], bands: Set<UInt32>, region: Region)? {
        let x0 = max(Int((frame.minX * scale).rounded(.down)), 0)
        let y0 = max(Int((frame.minY * scale).rounded(.down)), 0)
        let x1 = min(Int((frame.maxX * scale).rounded(.up)), width)
        let y1 = min(Int((frame.maxY * scale).rounded(.up)), height)
        guard x1 > x0, y1 > y0 else { return nil }
        let holes = covered.compactMap { cover -> (x: Range<Int>, y: Range<Int>)? in
            let hole = cover.intersection(frame)
            guard !hole.isNull, !hole.isEmpty else { return nil }
            let left = max(x0, Int((hole.minX * scale).rounded(.down)))
            let right = min(x1, Int((hole.maxX * scale).rounded(.up)))
            let top = max(y0, Int((hole.minY * scale).rounded(.down)))
            let bottom = min(y1, Int((hole.maxY * scale).rounded(.up)))
            guard left < right, top < bottom else { return nil }
            return (left..<right, top..<bottom)
        }.sorted { $0.x.lowerBound < $1.x.lowerBound }
        let region = Region(x: x0..<x1, y: y0..<y1, holes: holes)
        var counts: [UInt32: Int] = [:]
        var bands: Set<UInt32> = []
        // Masking a modal can leave a cursor-line band below the global surface threshold.
        // A continuous fill spanning an eighth of the editor width is a surface, not a glyph stem.
        let bandWidth = identifyBands ? max(1, (x1 - x0) / 8) : nil
        region.forEachSpan { span, y in
            let row = y * width
            var color = Self.transparent
            var length = 0
            func tallyRun() {
                guard color != Self.transparent else { return }
                counts[color, default: 0] += length
                if let bandWidth, length >= bandWidth { bands.insert(color) }
            }
            // A flat background can span thousands of pixels. Update the histogram once per contiguous run.
            for x in span {
                let next = rgb[row + x]
                if next == color {
                    length += 1
                } else {
                    tallyRun()
                    color = next
                    length = 1
                }
            }
            tallyRun()
        }
        return (counts, bands, region)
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

    /// Metal decodes an already-premultiplied sRGB atlas texel before blending it onto the editor surface.
    /// That edge does not lie on the straight RGB blend used for ordinary chrome. Allow two sRGB levels for the atlas and capture quantization.
    private static func lineTextureEdge(_ color: UInt32, ink: UInt32, surface: UInt32) -> Bool {
        func component(_ shift: UInt32) -> (ink: Int, surface: Double, low: Double, high: Double) {
            let byte = Int(color >> shift & 255)
            return (Int(ink >> shift & 255), linearSRGB[Int(surface >> shift & 255)],
                    linearSRGB[max(0, byte - 2)], linearSRGB[min(255, byte + 2)])
        }
        let red = component(16), green = component(8), blue = component(0)
        for alpha in 1..<255 {
            let remaining = Double(255 - alpha) / 255
            func matches(_ channel: (ink: Int, surface: Double, low: Double, high: Double)) -> Bool {
                let blended = linearSRGB[(channel.ink * alpha + 127) / 255] + remaining * channel.surface
                return blended >= channel.low && blended <= channel.high
            }
            if matches(red) && matches(green) && matches(blue) { return true }
        }
        return false
    }

    private static func hex(_ color: UInt32) -> String { String(format: "#%06x", color) }
}
