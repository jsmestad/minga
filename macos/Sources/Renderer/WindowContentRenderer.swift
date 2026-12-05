/// Renders semantic window content (from 0x80 opcode) into Metal textures.
///
/// Converts `GUIVisualRow` data into `NSAttributedString` via CoreText,
/// rasterizes via `BitmapRasterizer`, and caches textures in `LineTextureAtlas`.
/// Styled runs come from pre-resolved `GUIHighlightSpan` structs (BEAM-computed
/// colors) rather than cell-grid draw_text commands.
///
/// Selection, search matches, and diagnostics are NOT baked into the attributed
/// string. They are returned as overlay quad data for Metal to draw as separate
/// geometry (zero re-rasterization when selection changes).

import MingaProtocol
import Foundation
import CoreText
import CoreGraphics
import Metal
import AppKit

///
/// Each row's text + spans produce an `NSAttributedString` → `CTLine` →
/// bitmap → `MTLTexture`, cached by stable row identity plus content hash.
@MainActor
final class WindowContentRenderer {
    /// Metal device for texture creation.
    private let device: MTLDevice
    private let makeTexture: (MTLDevice, MTLTextureDescriptor) -> MTLTexture?
    private let resourcePolicy: FrameResourcePolicy.NativeRendererLimits

    /// Font manager for resolving font faces.
    private let fontManager: FontManager

    /// Shared pooled bitmap rasterizer.
    private let rasterizer: BitmapRasterizer

    /// First typed raster/context failure in this frame. Callers discard the
    /// whole candidate generation rather than treating a missing row as success.
    private(set) var nativePresentationFailure: NativePresentationFailure?

    private struct CachedLayout {
        let contentHash: Int
        let line: CTLine
        var lastUsedFrame: UInt64
    }
    private var lineLayoutCache: [AtlasKey: CachedLayout] = [:]

    /// Frame counter for LRU eviction.
    private var frameCounter: UInt64 = 0

    /// Eviction threshold (frames).
    private let evictionThreshold: UInt64 = 120

    /// Backing scale factor.
    let scale: CGFloat

    /// Cell width in points.
    let cellWidth: CGFloat

    /// Cell height in points.
    let cellHeight: CGFloat

    /// Line height in pixels at backing scale.
    let linePixelHeight: Int

    /// Font ascent in points.
    let ascent: CGFloat

    /// Font descent in points.
    let descent: CGFloat

    /// Maximum line width in pixels.
    private var maxLinePixelWidth: Int

    /// Default foreground color (24-bit RGB) for text between spans.
    /// Updated from theme's editor_fg color slot each frame.
    var defaultFgRGB: UInt32 = 0xBBC2CF

    /// Small cache for repeated syntax color conversions.
    private var nsColorCache: [UInt32: NSColor] = [:]

    /// Font for pill badge text (1.5pt smaller than primary for visual hierarchy).
    private let pillFont: CTFont

    /// Pill font ascent in points.
    private let pillAscent: CGFloat

    /// Pill font descent in points.
    private let pillDescent: CGFloat

    /// Horizontal padding inside pill badges (points).
    private let pillHPad: CGFloat = 5.0

    /// Corner radius for pill rounded rects (points).
    private let pillCornerRadius: CGFloat = 4.0

    /// Gap between line content and first annotation (points).
    let annotationGap: CGFloat = 12.0

    /// Gap between consecutive annotations (points).
    let annotationSpacing: CGFloat = 4.0

    init(device: MTLDevice, fontManager: FontManager, rasterizer: BitmapRasterizer,
         resourcePolicy: FrameResourcePolicy.NativeRendererLimits = .default,
         makeTexture: @escaping (MTLDevice, MTLTextureDescriptor) -> MTLTexture? = {
             $0.makeTexture(descriptor: $1)
         }) {
        self.device = device
        self.makeTexture = makeTexture
        self.resourcePolicy = resourcePolicy
        self.fontManager = fontManager
        self.rasterizer = rasterizer
        self.scale = fontManager.scale
        self.cellWidth = fontManager.cellWidth
        self.cellHeight = CGFloat(fontManager.cellHeight)
        self.ascent = fontManager.ascent
        self.descent = fontManager.primary.descent
        self.linePixelHeight = Int(ceil(cellHeight * scale))
        self.maxLinePixelWidth = Int(ceil(200.0 * cellWidth * scale))

        // Derive pill font: 1.5pt smaller than primary.
        let primarySize = CTFontGetSize(fontManager.primary.ctFont)
        self.pillFont = CTFontCreateCopyWithAttributes(
            fontManager.primary.ctFont,
            max(primarySize - 1.5, 8.0),
            nil, nil
        )
        self.pillAscent = CTFontGetAscent(pillFont)
        self.pillDescent = CTFontGetDescent(pillFont)
    }

    /// Creates a frame-private cache generation backed by a private raster pool.
    /// Cache insertion, eviction, and frame counters cannot affect the active renderer.
    func makeCandidate(rasterizer: BitmapRasterizer) -> WindowContentRenderer {
        let candidate = WindowContentRenderer(
            device: device, fontManager: fontManager, rasterizer: rasterizer,
            resourcePolicy: resourcePolicy, makeTexture: makeTexture
        )
        candidate.lineLayoutCache = lineLayoutCache
        candidate.frameCounter = frameCounter
        candidate.maxLinePixelWidth = maxLinePixelWidth
        candidate.defaultFgRGB = defaultFgRGB
        candidate.nsColorCache = nsColorCache
        return candidate
    }

    /// Update max line width on viewport resize.
    func updateViewportWidth(cols: UInt16) {
        let newWidth = Int(ceil(CGFloat(cols) * cellWidth * scale))
        if newWidth != maxLinePixelWidth {
            maxLinePixelWidth = newWidth
        }
    }

    /// Advance frame counter and evict stale textures.
    func beginFrame() {
        nativePresentationFailure = nil
        frameCounter += 1
        let threshold = frameCounter > evictionThreshold ? frameCounter - evictionThreshold : 0
        lineLayoutCache = lineLayoutCache.filter { $0.value.lastUsedFrame >= threshold }
    }

    /// Clear all cached textures.
    func invalidateAll() {
        lineLayoutCache.removeAll(keepingCapacity: true)
    }

    /// The text layout is retained beside the raster cache so input never reshapes a displayed line.
    func textLayout(row: GUIVisualRow, windowId: UInt16, contentEpoch: UInt32) -> CTLine {
        let key = AtlasKey.bufferRow(windowId: windowId, rowId: row.rowId)
        let hash = epochContentHash(row.contentHash, contentEpoch)
        if var cached = lineLayoutCache[key], cached.contentHash == hash {
            cached.lastUsedFrame = frameCounter
            lineLayoutCache[key] = cached
            return cached.line
        }
        let line = CTLineCreateWithAttributedString(buildAttributedString(text: row.text, spans: row.spans))
        lineLayoutCache[key] = CachedLayout(contentHash: hash, line: line, lastUsedFrame: frameCounter)
        return line
    }

    /// Rasterization and pointer mapping consume the same shaped line.
    func renderRowToAtlas(displayRow _: UInt16, row: GUIVisualRow, windowId: UInt16, contentEpoch: UInt32 = 0,
                          atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        let ctLine = textLayout(row: row, windowId: windowId, contentEpoch: contentEpoch)
        let hash = epochContentHash(row.contentHash, contentEpoch)
        let key = AtlasKey.bufferRow(windowId: windowId, rowId: row.rowId)
        guard !row.text.isEmpty else { return nil }
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: hash) else { return nil }
        switch lookup {
        case .hit(let entry):
            metrics.bufferRowsReused += 1
            return entry
        case .reserved(let reservation):
            return rasterizeRowToAtlas(row: row, ctLine: ctLine, reservation: reservation, atlas: atlas, metrics: &metrics)
        }
    }

    private func epochContentHash(_ contentHash: UInt32, _ contentEpoch: UInt32) -> Int {
        Int(contentHash) &* 31 &+ Int(contentEpoch)
    }

    private func rasterizeRowToAtlas(row: GUIVisualRow, ctLine: CTLine, reservation: Reservation,
                                     atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        let lineWidth = CTLineGetTypographicBounds(ctLine, nil, nil, nil)

        let pixelWidth = min(Int(ceil(lineWidth * scale)), maxLinePixelWidth)
        guard pixelWidth > 0, linePixelHeight > 0 else { return nil }

        let result: RasterizeResult
        do {
            result = try rasterizer.rasterize(ctLine, width: pixelWidth, height: linePixelHeight,
                                              scale: scale, descent: descent)
        } catch let failure as NativePresentationFailure {
            nativePresentationFailure = nativePresentationFailure ?? failure
            return nil
        } catch {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .rasterContext, reason: .unavailable)
            return nil
        }

        guard let entry = atlas.commitUpload(reservation: reservation,
                                             pointer: result.pointer, pixelWidth: pixelWidth,
                                             bytesPerRow: result.bytesPerRow) else {
            nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
            return nil
        }
        metrics.bufferRowsRasterized += 1
        metrics.recordMiss(reservation.reason)
        return entry
    }

    // MARK: - Simple Text Rendering

    /// Renders a plain text string with a single color into the atlas.
    ///
    /// Used for gutter line numbers and diagnostic signs
    /// that don't need the full span-based rendering pipeline. Bypasses
    /// StyledRun entirely: creates NSAttributedString directly from the
    /// text + color, rasterizes via CTLine, and uploads to the atlas.
    ///
    /// - Parameters:
    ///   - text: The string to render.
    ///   - fg: Foreground color as 24-bit RGB.
    ///   - bold: Whether to use the bold font variant.
    ///   - italic: Whether to use the italic font variant.
    ///   - key: Atlas cache key (must be unique within the atlas namespace).
    ///   - contentHash: Content hash for cache invalidation.
    ///   - atlas: The texture atlas to upload into.
    /// - Returns: An atlas entry, or nil if the text is empty.
    func renderSimpleText(_ text: String, fg: UInt32, bold: Bool = false, italic: Bool = false,
                          key: AtlasKey, contentHash: Int,
                          atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        guard !text.isEmpty else { return nil }
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: contentHash) else { return nil }

        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            return rasterizeSimpleTextToAtlas(text, fg: fg, bold: bold, italic: italic, reservation: reservation, atlas: atlas, metrics: &metrics)
        }
    }

    /// Caches a pane's stationary label independently of document rows and local scrolling.
    func renderFileLabel(_ identity: GUIFileIdentity, source: GUIReviewSource?, windowId: UInt16, maxPixelWidth: Int,
                         primary: UInt32, secondary: UInt32, reviewInk: UInt32, atlas: LineTextureAtlas,
                         metrics: inout FrameMetrics) -> AtlasEntry? {
        let width = min(maxPixelWidth, maxLinePixelWidth)
        guard width > 0 else { return nil }
        var hash = Hasher()
        hash.combine(identity)
        hash.combine(width)
        hash.combine(primary)
        hash.combine(secondary)
        hash.combine(source)
        hash.combine(reviewInk)
        let key = AtlasKey.fileLabel(windowId: windowId)
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: hash.finalize()) else { return nil }
        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            let face = fontManager.primary
            let nameFont = identity.isFocused ? face.ctFontBold ?? face.ctFont : face.ctFont
            let line = Self.fileLabelLine(
                identity, width: CGFloat(width) / scale, nameFont: nameFont, directoryFont: face.ctFont,
                primary: nsColor(from: identity.isFocused ? primary : secondary), secondary: nsColor(from: secondary),
                source: source, reviewInk: nsColor(from: reviewInk)
            )
            return rasterizeSimpleLineToAtlas(line, maxPixelWidth: width, reservation: reservation, atlas: atlas, metrics: &metrics)
        }
    }

    /// The shortest distinguishing directory takes precedence over general path at compact widths.
    static func fileLabelLine(_ identity: GUIFileIdentity, width: CGFloat, nameFont: CTFont, directoryFont: CTFont,
                              primary: NSColor, secondary: NSColor,
                              source: GUIReviewSource? = nil, reviewInk: NSColor? = nil) -> CTLine {
        let nameStyle: [NSAttributedString.Key: Any] = [.font: nameFont, .foregroundColor: primary]
        let directoryStyle: [NSAttributedString.Key: Any] = [.font: directoryFont, .foregroundColor: secondary]
        let mark = identity.isModified ? "● " : ""
        let name = NSAttributedString(string: mark + identity.basename, attributes: nameStyle)
        if let source {
            let positionStyle: [NSAttributedString.Key: Any] = [
                .font: directoryFont, .foregroundColor: reviewInk ?? secondary
            ]
            func sourceLine(directory: String, position: String) -> CTLine {
                let text = NSMutableAttributedString(attributedString: name)
                if !directory.isEmpty {
                    text.append(NSAttributedString(string: "  " + directory, attributes: directoryStyle))
                }
                text.append(NSAttributedString(string: "  " + position, attributes: positionStyle))
                return CTLineCreateWithAttributedString(text)
            }
            let position = "change \(source.ordinal) of \(source.total)"
            let full = sourceLine(directory: identity.directory, position: position)
            if CTLineGetTypographicBounds(full, nil, nil, nil) <= width { return full }
            let noDirectory = sourceLine(directory: "", position: position)
            if CTLineGetTypographicBounds(noDirectory, nil, nil, nil) <= width { return noDirectory }

            let compact = "\(source.ordinal)/\(source.total)"
            let short = sourceLine(directory: "", position: compact)
            if CTLineGetTypographicBounds(short, nil, nil, nil) <= width { return short }

            let token = NSMutableAttributedString(string: "…", attributes: nameStyle)
            token.append(NSAttributedString(string: "  " + compact, attributes: positionStyle))
            let truncation = CTLineCreateWithAttributedString(token)
            return CTLineCreateTruncatedLine(short, width, .end, truncation)
                ?? CTLineCreateWithAttributedString(NSAttributedString(string: compact, attributes: positionStyle))
        }
        func line(_ directory: String) -> CTLine {
            guard !directory.isEmpty else { return CTLineCreateWithAttributedString(name) }
            let text = NSMutableAttributedString(attributedString: name)
            text.append(NSAttributedString(string: "  " + directory, attributes: directoryStyle))
            return CTLineCreateWithAttributedString(text)
        }
        let full = line(identity.displayDirectory)
        if CTLineGetTypographicBounds(full, nil, nil, nil) <= width { return full }

        let qualifier = identity.qualifier
        if qualifier.isEmpty {
            let basename = line("")
            let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: nameStyle))
            return CTLineCreateTruncatedLine(basename, width, .end, ellipsis) ?? basename
        }
        let compact = qualifier == identity.displayDirectory ? full : line(qualifier)
        if CTLineGetTypographicBounds(compact, nil, nil, nil) <= width { return compact }

        // The truncation token carries the complete qualifier, even when only a prefix of the filename fits.
        let tokenText = NSMutableAttributedString(string: "…", attributes: nameStyle)
        tokenText.append(NSAttributedString(string: "  " + qualifier, attributes: directoryStyle))
        let token = CTLineCreateWithAttributedString(tokenText)
        // Keep the modified dot when possible; at the tightest width preserve the start
        // of the qualifier (the distinguishing component precedes any common suffix).
        let minimum = NSMutableAttributedString(string: mark, attributes: nameStyle)
        minimum.append(NSAttributedString(string: qualifier, attributes: directoryStyle))
        let minimumLine = CTLineCreateWithAttributedString(minimum)
        let markWidth = CTLineGetTypographicBounds(
            CTLineCreateWithAttributedString(NSAttributedString(string: mark, attributes: nameStyle)), nil, nil, nil
        )
        if CTLineGetTypographicBounds(token, nil, nil, nil) + markWidth < width,
           let truncated = CTLineCreateTruncatedLine(compact, width, .end, token) {
            return truncated
        }
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: directoryStyle))
        return CTLineCreateTruncatedLine(minimumLine, width, .end, ellipsis) ?? minimumLine
    }

    private func rasterizeSimpleTextToAtlas(_ text: String, fg: UInt32, bold: Bool, italic: Bool,
                                            reservation: Reservation, atlas: LineTextureAtlas,
                                            metrics: inout FrameMetrics) -> AtlasEntry? {
        let fgColor = nsColor(from: fg)
        let face = fontManager.primary
        let font = (italic ? face.ctFontItalic : bold ? face.ctFontBold : nil) ?? face.ctFont
        let ligatures = fontManager.primary.ligaturesEnabled ? 2 : 0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fgColor,
            .ligature: ligatures
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        return rasterizeSimpleLineToAtlas(CTLineCreateWithAttributedString(attrStr), maxPixelWidth: maxLinePixelWidth,
                                          reservation: reservation, atlas: atlas, metrics: &metrics)
    }

    private func rasterizeSimpleLineToAtlas(_ ctLine: CTLine, maxPixelWidth: Int, reservation: Reservation,
                                           atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        let lineWidth = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
        let pixelWidth = min(Int(ceil(lineWidth * scale)), maxPixelWidth)
        guard pixelWidth > 0, linePixelHeight > 0 else { return nil }

        let result: RasterizeResult
        do {
            result = try rasterizer.rasterize(ctLine, width: pixelWidth, height: linePixelHeight,
                                              scale: scale, descent: descent)
        } catch let failure as NativePresentationFailure {
            nativePresentationFailure = nativePresentationFailure ?? failure
            return nil
        } catch {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .rasterContext, reason: .unavailable)
            return nil
        }

        guard let entry = atlas.commitUpload(reservation: reservation,
                                             pointer: result.pointer, pixelWidth: pixelWidth,
                                             bytesPerRow: result.bytesPerRow) else {
            nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
            return nil
        }
        metrics.otherTexturesRasterized += 1
        metrics.recordMiss(reservation.reason)
        return entry
    }

    /// Shares one raster per mark variant and theme in a pane.
    func renderGutterTwist(
        _ variant: TwistVariant, singleLine: Bool, shared: Bool, strand: UInt32, shade: UInt32,
        background: UInt32, width: Int, windowId: UInt16,
        atlas: LineTextureAtlas, metrics: inout FrameMetrics
    ) -> AtlasEntry? {
        let markIndex: UInt64 = switch variant {
        case .head: singleLine ? 0 : 1
        case .body: 2
        case .last: 3
        case .kept: 4
        case .shared: 5
        }
        // Both palettes can appear in one draw batch, so their entries cannot share a slot.
        let key = AtlasKey(namespace: .gutterTwist, windowId: windowId, row: markIndex, subIndex: shared ? 1 : 0)
        var hash = Hasher()
        hash.combine(strand)
        hash.combine(shade)
        hash.combine(background)
        hash.combine(width)
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: hash.finalize()) else { return nil }
        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            var svg = variant.svg
                .replacingOccurrences(of: "#a463e6", with: "LIGHT_STRAND")
                .replacingOccurrences(of: "#6b3fa3", with: "SHADE_STRAND")
                .replacingOccurrences(of: "#4f9fe0", with: "SHADE_STRAND")
                .replacingOccurrences(of: "#1e1f24", with: "CODE_BACKGROUND")
                .replacingOccurrences(of: "LIGHT_STRAND", with: String(format: "#%06X", strand))
                .replacingOccurrences(of: "SHADE_STRAND", with: String(format: "#%06X", shade))
                .replacingOccurrences(of: "CODE_BACKGROUND", with: String(format: "#%06X", background))
            if singleLine {
                svg = svg.replacingOccurrences(of: "L3 26", with: "L3 21")
                    .replacingOccurrences(of: "L7 26", with: "L7 21")
            }
            guard let image = NSImage(data: Data(svg.utf8)) else {
                nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                    phase: .raster, dimension: .rasterContext, reason: .unavailable)
                return nil
            }
            let result: RasterizeResult
            do {
                result = try rasterizer.rasterizeGutterTwist(image, width: width, height: linePixelHeight)
            } catch let failure as NativePresentationFailure {
                nativePresentationFailure = nativePresentationFailure ?? failure
                return nil
            } catch {
                nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                    phase: .raster, dimension: .rasterContext, reason: .unavailable)
                return nil
            }
            guard let entry = atlas.commitUpload(reservation: reservation, pointer: result.pointer,
                                                 pixelWidth: width, bytesPerRow: result.bytesPerRow) else {
                nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
                return nil
            }
            metrics.otherTexturesRasterized += 1
            metrics.recordMiss(reservation.reason)
            return entry
        }
    }

    // MARK: - Annotation Rendering

    /// Renders a pill badge annotation into the atlas.
    func renderPillToAtlas(text: String, fg: UInt32, bg: UInt32,
                           key: AtlasKey, contentHash: Int,
                           atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        guard !text.isEmpty else { return nil }

        let fgColor = nsColor(from: fg)
        let ligatures = fontManager.primary.ligaturesEnabled ? 2 : 0
        let attrs: [NSAttributedString.Key: Any] = [
            .font: pillFont,
            .foregroundColor: fgColor,
            .ligature: ligatures
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        let textWidth = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
        let pillWidth = textWidth + 2 * pillHPad
        let pillContentHeight = pillAscent + pillDescent + 3.0
        let clampedWidth = max(pillWidth, pillContentHeight)

        guard let dimensions = validatedPillRasterDimensions(
            pointWidth: clampedWidth, atlas: atlas
        ) else { return nil }
        guard let lookup = atlas.lookupOrReserve(key: key, contentHash: contentHash) else { return nil }

        switch lookup {
        case .hit(let entry):
            metrics.otherTexturesReused += 1
            return entry
        case .reserved(let reservation):
            return rasterizePillToAtlas(
                ctLine: ctLine, textWidth: textWidth, bg: bg,
                pixelWidth: dimensions.width, pixelHeight: dimensions.height,
                reservation: reservation, atlas: atlas, metrics: &metrics
            )
        }
    }

    private func validatedPillRasterDimensions(
        pointWidth: CGFloat, atlas: LineTextureAtlas
    ) -> (width: Int, height: Int, rowBytes: Int, rasterBytes: Int)? {
        let scaledWidth = pointWidth * scale
        guard scaledWidth.isFinite, scaledWidth > 0,
              scaledWidth < CGFloat(Int.max) else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .arithmetic, reason: .overflow
            )
            return nil
        }
        let pixelWidth = Int(scaledWidth.rounded(.up))
        let pixelHeight = linePixelHeight
        let widthLimit = min(resourcePolicy.textureWidth,
                             nativeDeviceTextureDimensionLimit(device), atlas.atlasWidth)
        guard pixelWidth <= widthLimit else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .textureWidth,
                requested: pixelWidth, limit: widthLimit, reason: .limit
            )
            return nil
        }
        let heightLimit = min(resourcePolicy.textureHeight,
                              nativeDeviceTextureDimensionLimit(device), atlas.slotHeight)
        guard pixelHeight > 0, pixelHeight <= heightLimit else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .textureHeight,
                requested: pixelHeight, limit: heightLimit, reason: .limit
            )
            return nil
        }
        let (rowBytes, rowOverflow) = pixelWidth.multipliedReportingOverflow(by: 4)
        let (rasterBytes, rasterOverflow) = rowBytes.multipliedReportingOverflow(by: pixelHeight)
        guard !rowOverflow, !rasterOverflow else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .arithmetic, reason: .overflow
            )
            return nil
        }
        guard rasterBytes <= resourcePolicy.rasterBytes else {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .rasterBytes,
                requested: rasterBytes, limit: resourcePolicy.rasterBytes, reason: .limit
            )
            return nil
        }
        return (pixelWidth, pixelHeight, rowBytes, rasterBytes)
    }

    private func rasterizePillToAtlas(
        ctLine: CTLine, textWidth: CGFloat, bg: UInt32,
        pixelWidth: Int, pixelHeight: Int,
        reservation: Reservation, atlas: LineTextureAtlas,
        metrics: inout FrameMetrics
    ) -> AtlasEntry? {
        let bgR = CGFloat((bg >> 16) & 0xFF) / 255.0
        let bgG = CGFloat((bg >> 8) & 0xFF) / 255.0
        let bgB = CGFloat(bg & 0xFF) / 255.0
        let bgCGColor = CGColor(srgbRed: bgR, green: bgG, blue: bgB, alpha: 1.0)

        let result: RasterizeResult
        do {
            result = try rasterizer.rasterizePill(
                ctLine, textWidth: textWidth, bgColor: bgCGColor,
                width: pixelWidth, height: pixelHeight,
                scale: scale, descent: pillDescent, ascent: pillAscent,
                hPad: pillHPad, cornerRadius: pillCornerRadius
            )
        } catch let failure as NativePresentationFailure {
            nativePresentationFailure = nativePresentationFailure ?? failure
            return nil
        } catch {
            nativePresentationFailure = nativePresentationFailure ?? NativePresentationFailure(
                phase: .raster, dimension: .rasterContext, reason: .unavailable)
            return nil
        }

        guard let entry = atlas.commitUpload(reservation: reservation,
                                             pointer: result.pointer, pixelWidth: pixelWidth,
                                             bytesPerRow: result.bytesPerRow) else {
            nativePresentationFailure = nativePresentationFailure ?? atlas.nativePresentationFailure
            return nil
        }
        metrics.otherTexturesRasterized += 1
        metrics.recordMiss(reservation.reason)
        return entry
    }

    /// Renders a line annotation (pill or inline text) into the atlas.
    func renderAnnotationToAtlas(annotation: GUILineAnnotation,
                                 key: AtlasKey, atlas: LineTextureAtlas, metrics: inout FrameMetrics) -> AtlasEntry? {
        let contentHash = annotationContentHash(annotation)

        switch annotation.kind {
        case .inlinePill:
            return renderPillToAtlas(
                text: annotation.text, fg: annotation.fg, bg: annotation.bg,
                key: key, contentHash: contentHash, atlas: atlas, metrics: &metrics
            )
        case .inlineText:
            return renderSimpleText(
                annotation.text, fg: annotation.fg,
                key: key, contentHash: contentHash, atlas: atlas, metrics: &metrics
            )
        case .gutterIcon:
            return nil
        }
    }

    /// Computes a content hash for annotation atlas cache invalidation.
    private func annotationContentHash(_ ann: GUILineAnnotation) -> Int {
        var hasher = Hasher()
        hasher.combine(ann.text)
        hasher.combine(ann.fg)
        hasher.combine(ann.bg)
        hasher.combine(ann.kind.rawValue)
        return hasher.finalize()
    }

    // MARK: - Horizontal Scroll Clipping

    /// Clips a visual row's text and spans to the visible viewport window.
    ///
    /// Drops `scrollLeft` display columns from the start and keeps at most
    /// `viewportCols` display columns. Span boundaries are adjusted to
    /// the clipped coordinate system (0-based from the visible left edge).
    func clipRowToViewport(_ row: GUIVisualRow, scrollLeft: Int, viewportCols: Int) -> GUIVisualRow {
        ResidentRenderPreparation.clip(
            row: row, scrollLeft: scrollLeft, viewportCols: viewportCols
        )
    }

    private func clipSpans(_ spans: [GUIHighlightSpan], scrollLeft: Int, viewportCols: Int) -> [GUIHighlightSpan] {
        spans.compactMap { span in
            let spanStart = Int(span.startCol)
            let spanEnd = Int(span.endCol)

            guard spanEnd > scrollLeft, spanStart < scrollLeft + viewportCols else { return nil }

            let newStart = UInt16(max(spanStart - scrollLeft, 0))
            let newEnd = UInt16(min(spanEnd - scrollLeft, viewportCols))
            guard newStart < newEnd else { return nil }

            return GUIHighlightSpan(
                startCol: newStart, endCol: newEnd,
                fg: span.fg, bg: span.bg,
                attrs: span.attrs, fontWeight: span.fontWeight, fontId: span.fontId
            )
        }
    }

    private func scrollContentHash(_ baseHash: UInt32, scrollLeft: Int) -> UInt32 {
        guard scrollLeft > 0 else { return baseHash }
        var hasher = Hasher()
        hasher.combine(baseHash)
        hasher.combine(scrollLeft)
        return UInt32(truncatingIfNeeded: hasher.finalize())
    }

    // MARK: - Attributed String Building

    /// Builds an NSAttributedString from composed text and pre-resolved spans.
    ///
    /// Spans are in display column coordinates (CJK = 2 columns, ASCII = 1).
    /// We build a display-column-to-String.Index mapping once per line (O(n)),
    /// then look up each span boundary in O(1).
    ///
    /// Unlike the LineBuffer path, no gap-filling transparent spaces are needed
    /// because the BEAM sends composed text with virtual text already spliced.
    func buildAttributedString(text: String, spans: [GUIHighlightSpan]) -> NSAttributedString {
        let result = NSMutableAttributedString()

        guard !text.isEmpty else { return result }

        let defaultFgColor = nsColor(from: defaultFgRGB)
        let ligatures = fontManager.primary.ligaturesEnabled ? 2 : 0

        if spans.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: fontManager.primary.ctFont,
                .foregroundColor: defaultFgColor,
                .ligature: ligatures
            ]
            result.append(NSAttributedString(string: text, attributes: attrs))
            return result
        }

        if text.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return buildASCIIAttributedString(text: text, spans: spans, defaultFgColor: defaultFgColor, ligatures: ligatures)
        }

        let columnMap = buildDisplayColumnMap(for: text)
        let totalDisplayCols = columnMap.count - 1

        var lastCol = 0

        for span in spans {
            let spanStart = min(Int(span.startCol), totalDisplayCols)
            let spanEnd = min(Int(span.endCol), totalDisplayCols)

            // Fill gap before this span with default-styled text.
            if spanStart > lastCol {
                let gapStartIdx = columnMap[min(lastCol, columnMap.count - 1)]
                let gapEndIdx = columnMap[min(spanStart, columnMap.count - 1)]
                if gapStartIdx < gapEndIdx {
                    let gapText = String(text[gapStartIdx..<gapEndIdx])
                    let gapAttrs: [NSAttributedString.Key: Any] = [
                        .font: fontManager.primary.ctFont,
                        .foregroundColor: defaultFgColor,
                        .ligature: ligatures
                    ]
                    result.append(NSAttributedString(string: gapText, attributes: gapAttrs))
                }
            }

            guard spanStart < spanEnd else { continue }

            let segStartIdx = columnMap[spanStart]
            let segEndIdx = columnMap[min(spanEnd, columnMap.count - 1)]
            guard segStartIdx < segEndIdx else { continue }
            let segText = String(text[segStartIdx..<segEndIdx])

            let font = resolveFont(for: span)
            let fgColor = span.fg != 0 ? nsColor(from: span.fg) : defaultFgColor

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .ligature: ligatures
            ]

            if span.isUnderline {
                if span.isCurl {
                    attrs[.underlineStyle] = NSUnderlineStyle.thick.rawValue
                } else {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
            }

            if span.isStrikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attrs[.strikethroughColor] = fgColor
            }

            result.append(NSAttributedString(string: segText, attributes: attrs))
            lastCol = spanEnd
        }

        // Append trailing text, including a line made entirely of zero-width graphemes.
        if lastCol < totalDisplayCols || totalDisplayCols == 0 {
            let tailStartIdx = totalDisplayCols == 0 ? text.startIndex : columnMap[lastCol]
            let tailText = String(text[tailStartIdx...])
            if !tailText.isEmpty {
                let tailAttrs: [NSAttributedString.Key: Any] = [
                    .font: fontManager.primary.ctFont,
                    .foregroundColor: defaultFgColor,
                    .ligature: ligatures
                ]
                result.append(NSAttributedString(string: tailText, attributes: tailAttrs))
            }
        }

        return result
    }

    private func buildASCIIAttributedString(text: String, spans: [GUIHighlightSpan], defaultFgColor: NSColor, ligatures: Int) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let nsText = text as NSString
        let totalDisplayCols = nsText.length
        let defaultAttrs: [NSAttributedString.Key: Any] = [
            .font: fontManager.primary.ctFont,
            .foregroundColor: defaultFgColor,
            .ligature: ligatures
        ]
        var lastCol = 0

        for span in spans {
            let spanStart = min(Int(span.startCol), totalDisplayCols)
            let spanEnd = min(Int(span.endCol), totalDisplayCols)

            if spanStart > lastCol {
                appendASCII(text: nsText, start: lastCol, end: spanStart, attrs: defaultAttrs, to: result)
            }

            guard spanStart < spanEnd else { continue }

            let font = resolveFont(for: span)
            let fgColor = span.fg != 0 ? nsColor(from: span.fg) : defaultFgColor
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fgColor,
                .ligature: ligatures
            ]

            if span.isUnderline {
                attrs[.underlineStyle] = span.isCurl ? NSUnderlineStyle.thick.rawValue : NSUnderlineStyle.single.rawValue
            }

            if span.isStrikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attrs[.strikethroughColor] = fgColor
            }

            let segment = nsText.substring(with: NSRange(location: spanStart, length: spanEnd - spanStart))
            result.append(NSAttributedString(string: segment, attributes: attrs))
            lastCol = spanEnd
        }

        if lastCol < totalDisplayCols {
            appendASCII(text: nsText, start: lastCol, end: totalDisplayCols, attrs: defaultAttrs, to: result)
        }

        return result
    }

    private func appendASCII(text: NSString, start: Int, end: Int, attrs: [NSAttributedString.Key: Any], to result: NSMutableAttributedString) {
        guard start < end else { return }
        let segment = text.substring(with: NSRange(location: start, length: end - start))
        result.append(NSAttributedString(string: segment, attributes: attrs))
    }

    // MARK: - Display Column Mapping

    /// Builds a mapping from display column offset to String.Index.
    ///
    /// The array has `totalDisplayCols + 1` entries, where `map[col]` is
    /// the String.Index at that display column. A two-column grapheme occupies
    /// two entries, and zero-width graphemes stay in the text without adding entries.
    /// Built once per line in O(n), enabling O(1) span boundary lookups.
    func buildDisplayColumnMap(for text: String) -> [String.Index] {
        var map: [String.Index] = []
        // Reserve a reasonable estimate (most chars are 1 column)
        map.reserveCapacity(text.count + text.count / 4)

        var index = text.startIndex
        var unassignedStart = index
        while index < text.endIndex {
            let width = GUIDisplayColumnMap.width(of: text[index])
            text.formIndex(after: &index)
            guard width > 0 else { continue }
            // Include any preceding zero-width graphemes in this column's slice.
            map.append(unassignedStart)
            if width == 2 { map.append(unassignedStart) }
            unassignedStart = index
        }
        // Sentinel: one past the end
        map.append(text.endIndex)
        return map
    }

    // MARK: - Font Resolution

    /// Resolve CTFont for a highlight span.
    /// When bold attr is set but weight is default (0), use weight 5 (bold).
    private func resolveFont(for span: GUIHighlightSpan) -> CTFont {
        let face = fontManager.fontFace(for: span.fontId)
        let weight: UInt8 = (span.isBold && span.fontWeight == 0) ? 5 : span.fontWeight
        return face.fontForWeight(weight, isItalic: span.isItalic)
    }

    // MARK: - Color Conversion

    /// Convert 24-bit RGB to NSColor.
    private func nsColor(from rgb: UInt32) -> NSColor {
        if let cached = nsColorCache[rgb] {
            return cached
        }

        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        let color = NSColor(red: r, green: g, blue: b, alpha: 1.0)
        nsColorCache[rgb] = color
        return color
    }

}
