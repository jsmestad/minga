import AppKit
import Foundation
import Metal
import MingaProtocol
@testable import MingaUI
import QuartzCore
import Testing

/// Temporal offscreen Metal acceptance tests (Minga issue #2999).
///
/// These exercise the production presentation path
/// `CoreTextMetalRenderer.render(snapshot:..., drawableProvider:, onPresented:)`
/// (via the `render(frameState:...)` fixture wrapper in
/// RendererSnapshotTestSupport) against real GPU work, then read the
/// drawable-copy-completed pixels through `OffscreenReadback`. Completion is always
/// awaited asynchronously via `addCompletedHandler`; nothing here blocks the
/// main actor, spins a run loop, sleeps, or uses a semaphore.
///
/// Live-resize crop cannot be proven at the direct-renderer pixel layer here:
/// the renderer receives an already-committed snapshot and cannot observe the
/// AppKit live-resize gesture that produces a transient crop. That state-machine
/// behaviour is covered by LiveResizeDebounceTests; we deliberately do not fake
/// a pixel test for it.
@Suite("Temporal offscreen Metal rendering", .serialized)
struct TemporalOffscreenMetalTests {
    // Saturated, well-separated background colors make robust A/B regions.
    private static let colorA: UInt32 = 0xE0_10_10 // saturated red
    private static let colorB: UInt32 = 0x10_10_E0 // saturated blue
    private static let neutral: UInt32 = 0x20_20_20 // neutral clear/background
    private static let authoredMinga: UInt32 = 0xF0_71_BD
    private static let authoredHuman: UInt32 = 0x55_C9_F7
    private static let authoredSharedShade: UInt32 = 0x40_90_45
    private static let authoredKept: UInt32 = 0xD3_A4_45

    @MainActor private func authorshipTheme() -> ThemeColors {
        let theme = ThemeColors()
        let roles: [(ColorRole, UInt32)] = [
            (.minga, Self.authoredMinga), (.mingaShade, 0x56_36_7D), (.you, Self.authoredHuman),
            (.youShade, Self.authoredSharedShade), (.mingaKept, Self.authoredKept)
        ]
        theme.applySlots(roles.map { role, color in
            (role.rawValue, UInt8(truncatingIfNeeded: color >> 16),
             UInt8(truncatingIfNeeded: color >> 8), UInt8(truncatingIfNeeded: color))
        })
        return theme
    }

    private static func expectedColor(_ rgb24: UInt32) -> PixelColor {
        PixelColor(
            r: Double((rgb24 >> 16) & 0xFF) / 255.0,
            g: Double((rgb24 >> 8) & 0xFF) / 255.0,
            b: Double(rgb24 & 0xFF) / 255.0,
            a: 1.0
        )
    }

    @MainActor private func nativeTestFactories() -> NativeRenderFactories {
        offscreenNativeTestFactories()
    }

    @MainActor
    private func makeRenderer(factories: NativeRenderFactories,
                             fontManager: FontManager) -> CoreTextMetalRenderer? {
        makeOffscreenRenderer(factories: factories, fontManager: fontManager)
    }

    /// Full-width row of `text` painted with a single saturated background span,
    /// so the content area for that row reads back as `bg`.
    private func bandRow(rowId: UInt64, text: String, bg: UInt32) -> GUIVisualRow {
        let span = GUIHighlightSpan(
            startCol: 0, endCol: UInt16(text.count),
            fg: bg, bg: 0, attrs: 0, fontWeight: 0, fontId: 0
        )
        return GUIVisualRow(kind: .normal, rowId: rowId, bufLine: UInt32(rowId),
                            contentHash: UInt32(truncatingIfNeeded: rowId &* 2_654_435_761),
                            text: text, spans: [span])
    }

    private func windowWithGutter(windowId: UInt16, rows: [GUIVisualRow],
                                  scrollLeft: UInt16 = 0,
                                  cursorline: GUICursorline? = nil,
                                  paneGeometry: GUIPaneGeometry? = nil) throws -> GUIWindowContent {
        try GUIWindowContent(
            windowId: windowId, fullRefresh: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, scrollLeft: scrollLeft, rows: rows, selection: nil,
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: paneGeometry, cursorline: cursorline
        )
    }

    private func gutter(windowId: UInt16, cols: UInt16, rows: UInt16,
                        lineNumberWidth: UInt8 = 4, isActive: Bool = true) -> Wire.WindowGutter {
        let entries = (0..<Int(rows)).map { i in
            Wire.GutterEntry(bufLine: UInt32(i), displayType: .normal, signType: .none)
        }
        return Wire.WindowGutter(
            windowId: windowId, contentRow: 0, contentCol: 0,
            contentHeight: rows, isActive: isActive, contentWidth: cols,
            cursorLine: 0, lineNumberStyle: .absolute,
            lineNumberWidth: lineNumberWidth, signColWidth: 1, entries: entries
        )
    }

    private func requireDevice() -> (MTLDevice, MTLCommandQueue)? {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            Issue.record("A Metal device and command queue are required for temporal offscreen pixel acceptance tests; none available in this environment")
            return nil
        }
        return (device, queue)
    }

    private func blankRows(startingAt firstRowId: UInt64, count: UInt16) -> [GUIVisualRow] {
        (0..<Int(count)).map { offset -> GUIVisualRow in
            let rowId = firstRowId + UInt64(offset)
            return GUIVisualRow(
                kind: .normal, rowId: rowId, bufLine: UInt32(offset),
                contentHash: UInt32(truncatingIfNeeded: rowId), text: "", spans: []
            )
        }
    }

    @Test("diagnostics draw error waves and warning dots and leave the sign column empty")
    @MainActor
    func diagnosticMarkShapes() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let scale: Float = 2
        let font = FontManager(name: "Menlo", size: 13, scale: CGFloat(scale))
        let cellW = Float(font.cellWidth) * scale
        let cellH = Float(font.cellHeight) * scale
        let cols: UInt16 = 32, rows: UInt16 = 3
        let width = Int(ceil(Float(cols) * cellW))
        let height = Int(ceil(Float(rows) * cellH))
        var frameState = FrameState(cols: cols, rows: rows)
        frameState.defaultBg = Self.neutral
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 2, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0, rows: blankRows(startingAt: 1, count: rows), selection: nil, searchMatches: [],
            diagnosticUnderlines: [
                .init(startRow: 0, startCol: 6, endRow: 0, endCol: 22, severity: .error),
                .init(startRow: 1, startCol: 6, endRow: 1, endCol: 22, severity: .warning),
            ],
            documentHighlights: []
        )
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: font))
        let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
        let drawable = ReadbackDrawable(texture: texture)
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0,
            contentHeight: rows, isActive: true, contentWidth: cols,
            cursorLine: 2, lineNumberStyle: .absolute, lineNumberWidth: 4, signColWidth: 3,
            entries: Wire.GutterEntries([
                .init(bufLine: 0, displayType: .normal, signType: .none),
                .init(bufLine: 1, displayType: .normal, signType: .none),
                .init(bufLine: 2, displayType: .normal, signType: .none),
            ]),
            diagnosticOverview: Wire.DiagnosticOverview(revision: 1, marks: [
                .init(line: 0, severity: .error), .init(line: 1, severity: .warning),
            ])
        )
        let outcome = await waiter.awaitOutcome {
            renderer.render(
                frameState: frameState, fontManager: font, windowContents: [1: content],
                windowGutters: [1: gutter],
                drawableProvider: { drawable }, viewportSize: CGSize(width: width, height: height),
                contentScale: scale, onPresented: { waiter.succeed($0) }
            )
        }
        guard case .presented = outcome else {
            Issue.record("Diagnostic frame did not present: \(outcome)")
            return
        }
        let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
        let signCenterX = Int((Float(CoreTextMetalRenderer.gutterLeftMarginPt) + 4) * scale + 4 * cellW)
        let errorY = Int(cellH * 0.5)
        let warningY = Int(cellH * 1.5)
        let background = Self.expectedColor(Self.neutral)
        // Diagnostics never take the sign column: it stays background beside both lines.
        for y in [errorY, warningY] {
            for x in (signCenterX - 4)...(signCenterX + 4) {
                #expect(image.pixel(x: x, y: y).rgbDistanceSquared(to: background) < 0.025)
            }
        }

        func markHeights(row: Int) -> [Int?] {
            let bottom = Int(Float(row + 1) * cellH)
            return (Int(10 * cellW)..<Int(26 * cellW)).map { x in
                (bottom - 7..<bottom).first {
                    image.pixel(x: x, y: $0).rgbDistanceSquared(to: background) > 0.025
                }
            }
        }
        let error = markHeights(row: 0)
        let warning = markHeights(row: 1)
        let firstError = try #require(error.firstIndex { $0 != nil })
        let lastError = try #require(error.lastIndex { $0 != nil })
        #expect(lastError - firstError >= Int(4 * cellW))
        #expect(error[firstError...lastError].allSatisfy { $0 != nil })
        #expect(Set(error.compactMap { $0 }).count >= 2)
        let firstWarning = try #require(warning.firstIndex { $0 != nil })
        let lastWarning = try #require(warning.lastIndex { $0 != nil })
        #expect(lastWarning - firstWarning >= Int(4 * cellW))
        #expect(warning[firstWarning...lastWarning].contains(nil))
    }

    @Test("a folded line's diagnostic shares the code baseline with expanded line spacing")
    @MainActor
    func foldedDiagnosticBaseline() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let scale: Float = 2
        let font = FontManager(name: "Menlo", size: 13, scale: CGFloat(scale))
        let cellW = Float(font.cellWidth) * scale
        let cellH = Float(font.cellHeight) * scale
        let cols: UInt16 = 26, rows: UInt16 = 2
        var frameState = FrameState(cols: cols, rows: rows)
        frameState.defaultBg = Self.neutral
        frameState.lineSpacing = 1.6
        let width = Int(ceil(Float(cols) * cellW))
        let height = Int(ceil(Float(rows) * cellH * frameState.lineSpacing))
        let row = GUIVisualRow(kind: .foldStart(sourceLines: 3), rowId: 1, bufLine: 0, contentHash: 1, text: "H", spans: [])
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 1, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0, rows: [row], selection: nil, searchMatches: [],
            diagnosticUnderlines: [], documentHighlights: []
        )
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0,
            contentHeight: rows, isActive: true, contentWidth: cols,
            cursorLine: 0, lineNumberStyle: .none, lineNumberWidth: 0, signColWidth: 0,
            entries: Wire.GutterEntries([]),
            cursorDiagnostic: "HHHHHH"
        )
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: font))
        let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
        let drawable = ReadbackDrawable(texture: texture)
        let outcome = await waiter.awaitOutcome {
            renderer.render(
                frameState: frameState, fontManager: font, windowContents: [1: content],
                windowGutters: [1: gutter],
                drawableProvider: { drawable }, viewportSize: CGSize(width: width, height: height),
                contentScale: scale, onPresented: { waiter.succeed($0) }
            )
        }
        guard case .presented = outcome else {
            Issue.record("Folded diagnostic frame did not present: \(outcome)")
            return
        }
        let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
        let background = Self.expectedColor(Self.neutral)
        func topInk(_ xs: Range<Int>) -> Int? {
            (0..<Int(cellH * frameState.lineSpacing)).first { y in
                xs.contains { image.pixel(x: $0, y: y).rgbDistanceSquared(to: background) > 0.05 }
            }
        }
        let codeTop = try #require(topInk(0..<Int(2.5 * cellW)))
        let messageTop = try #require(topInk(Int(3.5 * cellW)..<Int(7 * cellW)))
        #expect(abs(codeTop - messageTop) <= 2)
    }

    // Catppuccin Frappé, as the BEAM sends it: text, muted text, the fold capsule's tint and the cursor line.
    private static let frappeBg: UInt32 = 0x30_34_46
    private static let frappeText: UInt32 = 0xC6_D0_F5
    private static let frappeMuted: UInt32 = 0x94_9C_BB
    private static let frappeCapsule: UInt32 = 0x4E_53_69
    private static let frappeCursorline: UInt32 = 0x41_45_59

    private func span(_ start: Int, _ end: Int, fg: UInt32, bg: UInt32 = 0) -> GUIHighlightSpan {
        GUIHighlightSpan(startCol: UInt16(start), endCol: UInt16(end), fg: fg, bg: bg, attrs: 0, fontWeight: 0, fontId: 0)
    }

    /// A window fold header's tail as the BEAM composes it: the capsule from `capsule`, and the closer after it when there is one.
    private func windowFoldTailSpans(capsule: Int, closer: String? = nil) -> [GUIHighlightSpan] {
        let pill = span(capsule, capsule + 3, fg: Self.frappeText, bg: Self.frappeCapsule)
        guard let closer else { return [pill] }
        return [pill, span(capsule + 4, capsule + 4 + closer.count, fg: 0xCA_9E_E6)]
    }

    /// A decoration fold's row as the BEAM composes it: the capsule from `capsule`, then the count.
    private func foldTailSpans(capsule: Int, count: String) -> [GUIHighlightSpan] {
        [span(capsule, capsule + 3, fg: Self.frappeText, bg: Self.frappeCapsule),
         span(capsule + 4, capsule + 4 + count.count, fg: Self.frappeMuted)]
    }

    private struct FoldFixture {
        let image: ReadbackImage
        let cellW: Float
        /// The row pitch, including line spacing.
        let cellH: Float
        /// The height of a text line, without line spacing.
        let textH: Float
        let foldX: Int
        /// The closed folds' capsules and counts the renderer reported with the frame, in view points.
        let foldSummaries: [PresentedEditorGeometry.FoldSummary]
    }

    /// Renders rows and their gutter entries, at 2x unless told otherwise, in Frappé colours, and writes a PNG when
    /// `MINGA_FOLD_CAPTURE_DIR` names a directory (pass it to xcodebuild as `TEST_RUNNER_MINGA_FOLD_CAPTURE_DIR`).
    @MainActor
    private func renderFoldFixture(
        name: String, rows: [GUIVisualRow], entries: [Wire.GutterEntry], cursorLine: UInt32, cursorRow: UInt16,
        scale: Float = 2, lineSpacing: Float = 1, selection: GUISelectionOverlay? = nil
    ) async throws -> FoldFixture? {
        guard let (device, queue) = requireDevice() else { return nil }
        let font = FontManager(name: "Menlo", size: 13, scale: CGFloat(scale))
        let cellW = Float(font.cellWidth) * scale
        let cellH = Float(font.cellHeight) * scale * lineSpacing
        let cols: UInt16 = 44, count = UInt16(rows.count)
        let width = Int(ceil(Float(cols) * cellW)), height = Int(ceil(Float(count) * cellH))
        var frameState = FrameState(cols: cols, rows: count)
        frameState.lineSpacing = lineSpacing
        frameState.defaultBg = Self.frappeBg
        frameState.gutterColors.fg = Self.frappeMuted
        frameState.gutterColors.currentFg = 0xBA_BB_F1
        frameState.gutterColors.foldFg = Self.frappeMuted
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: cursorRow, cursorCol: 0, cursorShape: .beam,
            scrollLeft: 0, rows: rows, selection: selection, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], cursorline: GUICursorline(row: cursorRow, bg: Self.frappeCursorline)
        )
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: count, isActive: true, contentWidth: cols,
            cursorLine: cursorLine, lineNumberStyle: .absolute, lineNumberWidth: 3, signColWidth: 3,
            entries: Wire.GutterEntries(entries)
        )
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: font))
        let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
        let drawable = ReadbackDrawable(texture: texture)
        let snapshot = rendererSnapshot(frameState: frameState, windowContents: [1: content], windowGutters: [1: gutter])
        var geometry: PresentedEditorGeometry?
        let outcome = await waiter.awaitOutcome {
            renderer.render(
                snapshot: snapshot, fontManager: font,
                drawableProvider: { drawable }, viewportSize: CGSize(width: width, height: height),
                contentScale: scale, presentationInputSeq: 1,
                onInteractionPresented: { presented, _, presentedGeometry in
                    geometry = presentedGeometry
                    waiter.succeed(presented)
                }
            )
        }
        guard case .presented = outcome else {
            Issue.record("\(name) did not present: \(outcome)")
            return nil
        }
        let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
        try writeEvidence(image, name: name)
        let foldX = Int((Float(CoreTextMetalRenderer.gutterLeftMarginPt) * scale).rounded()
            + Float(CoreTextMetalRenderer.foldColumnOffset(gutter)) * cellW)
        return FoldFixture(image: image, cellW: cellW, cellH: cellH, textH: cellH / lineSpacing, foldX: foldX,
                           foldSummaries: geometry?.foldSummaries ?? [])
    }

    private func writeEvidence(_ image: ReadbackImage, name: String) throws {
        guard let directory = ProcessInfo.processInfo.environment["MINGA_FOLD_CAPTURE_DIR"] else { return }
        // A capture that was asked for and cannot be encoded fails the test, so a strip never goes missing unnoticed.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(image.bytes) as CFData),
              let cgImage = CGImage(
                  width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: image.bytesPerRow, space: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                      | CGImageAlphaInfo.premultipliedFirst.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ),
              let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
            Issue.record("\(name) could not be encoded as a PNG for \(directory)")
            return
        }
        try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
    }

    /// Pixels of `color` in the cell-wide column at `x` on presentation row `row`.
    private func ink(_ fixture: FoldFixture, row: Int, x: Int, color: UInt32) -> [(x: Int, y: Int)] {
        let reference = Self.expectedColor(color)
        let top = Int(Float(row) * fixture.cellH), bottom = Int(Float(row + 1) * fixture.cellH)
        return (top..<bottom).flatMap { y in
            (x..<x + Int(fixture.cellW)).compactMap { px in
                fixture.image.pixel(x: px, y: y).rgbDistanceSquared(to: reference) < 0.01 ? (px, y) : nil
            }
        }
    }

    @Test("a closed fold draws a solid ▸ clear of the line number and a rounded capsule on its header")
    @MainActor
    func closedFoldMarkAndCapsule() async throws {
        let header = "def merge(a, b) do  ⋯  end"
        let rows = [
            GUIVisualRow(kind: .normal, rowId: 1, bufLine: 28, contentHash: 1,
                         text: "@spec merge(t(), t()) :: t()", spans: [span(0, 5, fg: 0xEF_9F_76)]),
            GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 2, bufLine: 29, contentHash: 2, text: header,
                         spans: [span(0, 3, fg: 0xCA_9E_E6), span(4, 9, fg: 0x8C_AA_EE)]
                            + windowFoldTailSpans(capsule: 19, closer: "end")),
            GUIVisualRow(kind: .normal, rowId: 3, bufLine: 36, contentHash: 3, text: "", spans: []),
        ]
        let entries: [Wire.GutterEntry] = [
            .init(bufLine: 28, displayType: .normal, signType: .none),
            .init(bufLine: 29, displayType: .foldStart, signType: .gitModified, foldEndLine: 35),
            .init(bufLine: 36, displayType: .normal, signType: .none),
        ]
        guard let fixture = try await renderFoldFixture(
            name: "macos-closed-fold-2x", rows: rows, entries: entries, cursorLine: 29, cursorRow: 1) else { return }

        // The triangle is 0.36 of the row tall and fills its own cell, not the line number's pad cell.
        let mark = ink(fixture, row: 1, x: fixture.foldX, color: Self.frappeMuted)
        let ys = mark.map(\.y), xs = mark.map(\.x)
        let markHeight = Float(try #require(ys.max()) - (try #require(ys.min())) + 1)
        #expect(abs(markHeight - fixture.textH * 0.36) <= 3, "triangle is \(markHeight) px tall")
        let padCell = fixture.foldX - Int(3 * fixture.cellW)
        #expect(ink(fixture, row: 1, x: padCell, color: Self.frappeMuted).isEmpty)
        #expect(try #require(xs.min()) - padCell >= Int(fixture.cellW * 1.5), "the mark sits clear of the digits")
        // ▸ points right: its left column is taller than its right column.
        let left = mark.filter { $0.x == xs.min()! + 1 }.count, right = mark.filter { $0.x == xs.max()! - 1 }.count
        #expect(left > right * 2)

        // The capsule is a pill 0.62 of the row tall, drawn over the cursor line: the top of the row has no tint,
        // and its corners are round.
        // The pill is the longest run of its tint just above the ellipsis; glyph edges never make a run that long.
        let tint = Self.expectedColor(Self.frappeCapsule)
        func tinted(_ x: Int, _ y: Int) -> Bool { fixture.image.pixel(x: x, y: y).rgbDistanceSquared(to: tint) < 0.002 }
        let centerY = Int(1.5 * fixture.cellH - 0.15 * fixture.textH)
        var runs: [ClosedRange<Int>] = [], start: Int?
        for x in 0...fixture.image.width {
            if x < fixture.image.width, tinted(x, centerY) { start = start ?? x } else if let first = start {
                runs.append(first...(x - 1)); start = nil
            }
        }
        let pill = try #require(runs.max { $0.count < $1.count })
        #expect(abs(Float(pill.count) - 3 * fixture.cellW) <= 2, "capsule is \(pill.count) px wide")
        // Measure where the round end has reached full height, inside the first padding cell, clear of the dots.
        let midX = pill.lowerBound + Int(0.31 * fixture.textH) + 2
        var top = centerY, bottom = centerY
        while tinted(midX, top - 1) { top -= 1 }
        while tinted(midX, bottom + 1) { bottom += 1 }
        #expect(abs(Float(bottom - top + 1) - fixture.textH * 0.62) <= 3, "capsule is \(bottom - top + 1) px tall")
        #expect(!tinted(pill.lowerBound, top), "the capsule's corner is square")

        // The renderer reports the pill it drew and the closer after it, for the storyboard's layout audit. A window fold
        // draws no count.
        let summary = try #require(fixture.foldSummaries.first)
        #expect(fixture.foldSummaries.count == 1)
        #expect(summary.capsuleText == "⋯")
        #expect(summary.closerText == "end")
        #expect(summary.count == nil && !summary.decoration, "a window fold has no count")
        let closer = try #require(summary.closer)
        let scale = CGFloat(2)
        #expect(abs(summary.capsule.minX * scale - CGFloat(pill.lowerBound)) <= 1, "reported capsule \(summary.capsule)")
        #expect(abs(summary.capsule.width * scale - CGFloat(pill.count)) <= 2)
        #expect(abs(summary.capsule.minY * scale - CGFloat(top)) <= 1)
        #expect(abs(summary.capsule.maxY * scale - CGFloat(bottom + 1)) <= 1)
        #expect(abs(closer.minX - summary.capsule.maxX - CGFloat(fixture.cellW) / scale) <= 0.5,
                "one unpainted cell between the capsule and the closer")
        #expect(abs(closer.width - 3 * CGFloat(fixture.cellW) / scale) <= 0.5)
        #expect(abs(closer.minY - CGFloat(fixture.cellH) / scale) <= 0.5 && abs(closer.height - CGFloat(fixture.cellH) / scale) <= 0.5,
                "the closer spans its row")

        // At 1x the mark and the capsule still land on whole pixels in their cells.
        guard let small = try await renderFoldFixture(
            name: "macos-closed-fold-1x", rows: rows, entries: entries, cursorLine: 29, cursorRow: 1, scale: 1) else { return }
        #expect(!ink(small, row: 1, x: small.foldX, color: Self.frappeMuted).isEmpty)
    }

    @Test("a closed fold's capsule stays visible on the cursor line under a selection that covers its header")
    @MainActor
    func closedFoldCapsuleOverSelection() async throws {
        let header = "def merge(a, b) do  ⋯ "
        let rows = [
            GUIVisualRow(kind: .normal, rowId: 1, bufLine: 28, contentHash: 1, text: "@spec merge(t(), t()) :: t()", spans: []),
            GUIVisualRow(kind: .foldStart(sourceLines: 7), rowId: 2, bufLine: 29, contentHash: 2, text: header,
                         spans: windowFoldTailSpans(capsule: 19)),
            GUIVisualRow(kind: .normal, rowId: 3, bufLine: 36, contentHash: 3, text: "@doc false", spans: []),
        ]
        let entries: [Wire.GutterEntry] = [
            .init(bufLine: 28, displayType: .normal, signType: .none),
            .init(bufLine: 29, displayType: .foldStart, signType: .none, foldEndLine: 35),
            .init(bufLine: 36, displayType: .normal, signType: .none),
        ]
        let selection = GUISelectionOverlay(type: .line, startRow: 0, startCol: 0, endRow: 2, endCol: 0)
        guard let fixture = try await renderFoldFixture(
            name: "macos-closed-fold-selected-2x", rows: rows, entries: entries, cursorLine: 29, cursorRow: 1,
            selection: selection) else { return }

        // The selection paints the whole row; the capsule draws after it, so its tint still spans the capsule's cells.
        let tint = Self.expectedColor(Self.frappeCapsule)
        let centerY = Int(1.5 * fixture.cellH - 0.15 * fixture.textH)
        let tinted = (0..<fixture.image.width).filter {
            fixture.image.pixel(x: $0, y: centerY).rgbDistanceSquared(to: tint) < 0.002
        }
        #expect(Float(tinted.count) >= 2 * fixture.cellW, "only \(tinted.count) capsule pixels on the selected header")
    }

    @Test("an open fold shows ▾ only on the cursor's row")
    @MainActor
    func openFoldMarkFollowsTheCursor() async throws {
        let rows = [
            GUIVisualRow(kind: .normal, rowId: 1, bufLine: 29, contentHash: 1, text: "def merge(a, b) do",
                         spans: [span(0, 3, fg: 0xCA_9E_E6), span(4, 9, fg: 0x8C_AA_EE)]),
            GUIVisualRow(kind: .normal, rowId: 2, bufLine: 30, contentHash: 2,
                         text: "  Enum.map(a, fn line ->", spans: []),
            GUIVisualRow(kind: .normal, rowId: 3, bufLine: 31, contentHash: 3, text: "    line + 1", spans: []),
            GUIVisualRow(kind: .normal, rowId: 4, bufLine: 32, contentHash: 4, text: "  end)", spans: []),
            GUIVisualRow(kind: .normal, rowId: 5, bufLine: 33, contentHash: 5, text: "end", spans: [span(0, 3, fg: 0xCA_9E_E6)]),
        ]
        let entries: [Wire.GutterEntry] = [
            .init(bufLine: 29, displayType: .foldOpen, signType: .none, foldEndLine: 33),
            .init(bufLine: 30, displayType: .foldOpen, signType: .none, foldEndLine: 32),
            .init(bufLine: 31, displayType: .normal, signType: .none),
            .init(bufLine: 32, displayType: .normal, signType: .none),
            .init(bufLine: 33, displayType: .normal, signType: .none),
        ]
        guard let fixture = try await renderFoldFixture(
            name: "macos-open-fold-cursor-2x", rows: rows, entries: entries, cursorLine: 29, cursorRow: 0) else { return }

        let cursorMark = ink(fixture, row: 0, x: fixture.foldX, color: Self.frappeMuted)
        #expect(!cursorMark.isEmpty)
        #expect(ink(fixture, row: 1, x: fixture.foldX, color: Self.frappeMuted).isEmpty)
        // ▾ points down: its top row is wider than its bottom row.
        let ys = cursorMark.map(\.y)
        let topRow = cursorMark.filter { $0.y == ys.min()! + 1 }.count, bottomRow = cursorMark.filter { $0.y == ys.max()! - 1 }.count
        #expect(topRow > bottomRow * 2)

        // Line spacing adds air around the row, not size to the mark: at 1.6 the ▾ is as big as at 1.0
        // and stays in its cell.
        guard let spaced = try await renderFoldFixture(
            name: "macos-open-fold-cursor-2x-spacing-1.6", rows: rows, entries: entries, cursorLine: 29, cursorRow: 0,
            lineSpacing: 1.6) else { return }
        let spacedMark = ink(spaced, row: 0, x: spaced.foldX - Int(spaced.cellW), color: Self.frappeMuted)
            + ink(spaced, row: 0, x: spaced.foldX + Int(spaced.cellW), color: Self.frappeMuted)
        let spacedCell = ink(spaced, row: 0, x: spaced.foldX, color: Self.frappeMuted)
        #expect(!spacedCell.isEmpty)
        #expect(spacedMark.isEmpty, "the ▾ spills out of its cell at 1.6 line spacing")
        func extent(_ points: [(x: Int, y: Int)]) -> (width: Int, height: Int) {
            let xs = points.map(\.x), ys = points.map(\.y)
            return ((xs.max() ?? 0) - (xs.min() ?? 0) + 1, (ys.max() ?? 0) - (ys.min() ?? 0) + 1)
        }
        let plainSize = extent(cursorMark), spacedSize = extent(spacedCell)
        #expect(abs(plainSize.width - spacedSize.width) <= 1 && abs(plainSize.height - spacedSize.height) <= 1,
                "the ▾ is \(plainSize) at 1.0 and \(spacedSize) at 1.6 line spacing")
    }

    @Test("a decoration fold's row starts with its capsule")
    @MainActor
    func decorationFoldCapsule() async throws {
        let rows = [
            GUIVisualRow(kind: .normal, rowId: 1, bufLine: 4, contentHash: 1, text: "Read lib/minga/fold.ex", spans: []),
            GUIVisualRow(kind: .foldStart(sourceLines: 7), rowId: 2, bufLine: 5, contentHash: 2, text: " ⋯  6 lines",
                         spans: foldTailSpans(capsule: 0, count: "6 lines")),
            GUIVisualRow(kind: .normal, rowId: 3, bufLine: 12, contentHash: 3, text: "Done.", spans: []),
        ]
        let entries: [Wire.GutterEntry] = [
            .init(bufLine: 4, displayType: .normal, signType: .none),
            .init(bufLine: 5, displayType: .foldStart, signType: .none, foldEndLine: 11),
            .init(bufLine: 12, displayType: .normal, signType: .none),
        ]
        guard let fixture = try await renderFoldFixture(
            name: "macos-decoration-fold-2x", rows: rows, entries: entries, cursorLine: 12, cursorRow: 2) else { return }

        #expect(!ink(fixture, row: 1, x: fixture.foldX, color: Self.frappeMuted).isEmpty)
        // Only a decoration fold keeps a count, so the renderer marks it for the audit.
        let summary = try #require(fixture.foldSummaries.first)
        #expect(summary.decoration && summary.countText == "6 lines" && summary.closer == nil)
        let tint = Self.expectedColor(Self.frappeCapsule)
        let tinted = (Int(fixture.cellH)..<Int(2 * fixture.cellH)).contains { y in
            (0..<fixture.image.width).contains { fixture.image.pixel(x: $0, y: y).rgbDistanceSquared(to: tint) < 0.002 }
        }
        #expect(tinted)
    }

    /// The fold strip's lines: a spec, a `def` header over six body lines, `end`, a blank line and a doc line.
    private static let foldStripLines = [
        "@spec merge([splice()], [integer()])",
        "def merge(edit_splices, changed_lines) do",
        "  restyled = Enum.map(changed_lines, & &1)",
        "",
        "  edit_splices",
        "  |> Enum.map(&span/1)",
        "  |> union(restyled)",
        "  |> Enum.map(&to_splice(&1, edit_splices))",
        "end",
        "",
        "@doc \"Returns the line before the edits.\"",
        "def to_splice(span, edits), do: span",
    ]

    /// One window of the fold strip in a resident store, with the fold over lines 2 to 7 closed or open. A closed header has its own identity and the capsule's tail, as the BEAM sends it.
    ///
    /// With `closer`, the fold also covers its `end` on line 8 and the closed header keeps that word after the capsule, as the BEAM sends a fold whose last line closes it: `def merge(edit_splices, changed_lines) do  ⋯  end`. A window fold draws no count.
    private func foldStripContent(closed: Bool, closer: Bool = false, cols: UInt16 = 64) throws -> GUIWindowContent {
        let rows = Self.foldStripLines.enumerated().map { index, text in
            let keyword = text.hasPrefix("def ") ? [span(0, 3, fg: 0xCA_9E_E6)] : text == "end" ? [span(0, 3, fg: 0xCA_9E_E6)] : []
            guard index == 1, closed else {
                return GUIVisualRow(kind: .normal, rowId: UInt64(index + 1), bufLine: UInt32(index),
                                    contentHash: UInt32(index + 1), text: text, spans: keyword)
            }
            let capsule = text.count + 1
            guard closer else {
                return GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 100, bufLine: 1, contentHash: 100,
                                    text: text + "  ⋯ ", spans: keyword + windowFoldTailSpans(capsule: capsule))
            }
            return GUIVisualRow(kind: .foldStart(sourceLines: 1), rowId: 101, bufLine: 1, contentHash: 101,
                                text: text + "  ⋯  end", spans: keyword + windowFoldTailSpans(capsule: capsule, closer: "end"))
        }
        let lines = UInt16(rows.count), gutterCols: UInt16 = 6
        let total = GUICellRect(row: 0, col: 0, width: cols, height: lines)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: total, contentRect: total,
            textRect: GUICellRect(row: 0, col: gutterCols, width: cols - gutterCols, height: lines),
            gutterRect: GUICellRect(row: 0, col: 0, width: gutterCols, height: lines), clipRect: total,
            viewport: GUIViewportSummary(top: 0, left: 0, rows: lines, cols: cols - gutterCols, totalLines: UInt32(lines),
                                         visualRowOffset: 0, totalVisualRows: UInt32(lines)),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 3, signColWidth: 3),
            hitRegions: [GUIHitRegion(kind: .gutter, rect: GUICellRect(row: 0, col: 0, width: gutterCols, height: lines), windowId: 1)]
        )
        let scroll = GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: 0, anchorLeft: 0, anchorVisualRowOffset: 0,
            visibleStartLine: 0, visibleEndLine: UInt32(lines), overscanStartLine: 0, overscanEndLine: UInt32(lines),
            contentEpoch: 3, layoutGeneration: 1
        )
        return try GUIWindowContent(
            windowId: 1, fullRefresh: false, contentEpoch: 3, cursorRow: 1, cursorCol: 0, cursorShape: .beam,
            rowStoreMode: .resident, rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: geometry,
            cursorline: GUICursorline(row: 1, bg: Self.frappeCursorline), scrollPresentation: scroll,
            hiddenRows: closed ? try #require(HiddenRowRanges(ranges: [(startRow: 2, rowCount: closer ? 7 : 6)])) : .empty
        )
    }

    /// The fold strip's gutter: line numbers, and the header's fold mark closed or open.
    private func foldStripGutter(closed: Bool, closer: Bool = false, cols: UInt16 = 64) throws -> Wire.WindowGutter {
        let header = Wire.GutterEntry(bufLine: 1, displayType: closed ? .foldStart : .foldOpen, signType: .none, foldEndLine: closer ? 8 : 7)
        let lines = UInt16(Self.foldStripLines.count)
        return Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: lines, isActive: true, contentWidth: cols,
            cursorLine: 1, lineNumberStyle: .absolute, lineNumberWidth: 3, signColWidth: 3,
            entries: try #require(Wire.GutterEntries.resident(contentEpoch: 3, lineCount: UInt32(lines), overrides: [header]))
        )
    }

    /// The A2 row splice the BEAM sends when the fold opens or closes: the header row replaced, and the new hidden-row list.
    private func foldStripSplice(from previous: GUIWindowContent, closing: Bool, closer: Bool = false, cols: UInt16 = 64) throws -> GUIWindowContent {
        let header = try foldStripContent(closed: closing, closer: closer, cols: cols).rowStore.row(at: 1)
        let count = UInt32(previous.rowStore.count)
        let delta = GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 3, cursorVisible: true, cursorRow: 1, cursorCol: 0, cursorShape: .beam,
            scrollLeft: 0, baseRowCount: count, resultRowCount: count,
            rowSplices: [GUIWindowRowSplice(startIndex: 1, deleteCount: 1, insertEntries: [.full(try #require(header))])],
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
            paneGeometry: nil, cursorline: GUICursorline(row: 1, bg: Self.frappeCursorline),
            scrollPresentation: previous.scrollPresentation,
            hiddenRows: closing ? try #require(HiddenRowRanges(ranges: [(startRow: 2, rowCount: closer ? 7 : 6)])) : nil
        )
        return try #require(previous.applyingRowsDelta(delta))
    }

    /// Resident semantics for the strip: the cursor and cursor line on `cursorRow` (`end`, store row 8, unless told otherwise), an indent guide on the body, and an error and an annotation on `end`.
    private func foldStripSemantics(for content: GUIWindowContent, cursorRow: UInt32 = 8) throws -> ResidentSemanticStore {
        let count = UInt32(content.rowStore.count)
        let update = GUIResidentSemanticsUpdate(
            version: 1, mode: 0, windowId: 1, contentEpoch: 3, baseRevision: 0, revision: 1, targetRowRevision: 1,
            rowCount: count, firstRowId: 1, lastRowId: UInt64(count),
            cursor: GUIResidentCursor(eligible: true, row: cursorRow, col: 1),
            cursorline: GUIResidentCursorline(row: cursorRow, bg: Self.frappeCursorline),
            selection: nil, tabWidth: 2, activeGuideCol: 0, guideCols: [0], rowSplices: [],
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: count, runs: [
                GUIResidentGuideRun(start: 0, end: 2, level: 0),
                GUIResidentGuideRun(start: 2, end: 8, level: 1),
                GUIResidentGuideRun(start: 8, end: count, level: 0),
            ])],
            diagnostics: .replace([GUIResidentDiagnostic(startRow: 8, startCol: 0, endRow: 8, endCol: 3, severity: .error)]),
            annotations: .replace([GUIResidentAnnotation(row: 8, kind: .inlineText, fg: Self.frappeMuted, bg: 0, text: "closes merge")])
        )
        return try ResidentSemanticStore().applying(update, content: content)
    }

    /// One renderer that draws several fold strip frames in a row, as the view's renderer does, so state such as the cursor animation carries from one frame to the next.
    @MainActor
    private final class FoldStripDrawer {
        let font: FontManager
        let renderer: CoreTextMetalRenderer
        let waiter: PresentationWaiter

        init(font: FontManager, renderer: CoreTextMetalRenderer, waiter: PresentationWaiter) {
            self.font = font
            self.renderer = renderer
            self.waiter = waiter
        }
    }

    /// A renderer for the fold strip at 2x, with its font and the waiter its presentations report to.
    @MainActor
    private func makeFoldStripDrawer() throws -> FoldStripDrawer {
        let font = FontManager(name: "Menlo", size: 13, scale: 2)
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: font))
        return FoldStripDrawer(font: font, renderer: renderer, waiter: waiter)
    }

    /// Renders one fold strip frame at 2x in Frappé colours, and writes it as `name`.png when `MINGA_FOLD_CAPTURE_DIR` is set. Returns the image, the row pitch in pixels, the text layout pointer hits would read and the fold summaries the storyboard audit would read.
    ///
    /// Each frame gets a new renderer unless `drawer` is given. The image is `cols` by `rows` cells.
    @MainActor
    private func renderFoldStripFrame(
        name: String, content: GUIWindowContent, gutter: Wire.WindowGutter?, motion: FoldMotionFrame?,
        semantics: ResidentSemanticStore? = nil, drawer: FoldStripDrawer? = nil, capsuleHover: CGPoint? = nil,
        cols: UInt16 = 64, rows: UInt16 = UInt16(TemporalOffscreenMetalTests.foldStripLines.count)
    ) async throws -> (
        image: ReadbackImage, rowPitch: Float, layout: PresentedTextLayout?,
        foldSummaries: [PresentedEditorGeometry.FoldSummary], foldCapsules: [CGRect]
    )? {
        guard let (device, queue) = requireDevice() else { return nil }
        let scale: Float = 2
        let drawer = try drawer ?? makeFoldStripDrawer()
        let font = drawer.font
        let cellW = Float(font.cellWidth) * scale, cellH = Float(font.cellHeight) * scale
        let width = Int(ceil(Float(cols) * cellW)), height = Int(ceil(Float(rows) * cellH))
        var frameState = FrameState(cols: cols, rows: rows)
        frameState.defaultBg = Self.frappeBg
        frameState.gutterColors.fg = Self.frappeMuted
        frameState.gutterColors.currentFg = 0xBA_BB_F1
        frameState.gutterColors.foldFg = Self.frappeMuted
        frameState.gutterColors.errorFg = 0xE7_82_84
        var metadata = EditorSnapshotMetadata()
        metadata.textPresentations = [1: 1]
        let snapshot: CommittedEditorSnapshot
        switch CommittedEditorSnapshot.make(
            generation: 1, frameSeq: 1, frameState: frameState, themeColors: nil, windowContents: [1: content],
            windowResidentSemantics: semantics.map { [1: $0] } ?? [:], windowGutters: gutter.map { [1: $0] } ?? [:],
            windowIndentGuides: [:], metadata: metadata
        ) {
        case .success(let made): snapshot = made
        case .failure(let rejection):
            Issue.record("\(name) snapshot rejected: \(String(describing: rejection.logDescription))")
            return nil
        }
        let waiter = drawer.waiter
        let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
        let drawable = ReadbackDrawable(texture: texture)
        var layout: PresentedTextLayout?
        var geometry: PresentedEditorGeometry?
        let outcome = await waiter.awaitOutcome {
            drawer.renderer.render(
                snapshot: snapshot, fontManager: font, drawableProvider: { drawable },
                viewportSize: CGSize(width: width, height: height), contentScale: scale, foldMotion: motion,
                foldCapsuleHoverPoint: capsuleHover,
                onPresented: { waiter.succeed($0) },
                onInteractionPresented: { _, presented, presentedGeometry in
                    layout = presented
                    geometry = presentedGeometry
                }
            )
        }
        guard case .presented = outcome else {
            Issue.record("\(name) did not present: \(outcome)")
            return nil
        }
        // The interaction layout may be published on the next main-queue turn.
        for _ in 0..<100 where layout == nil { await Task.yield() }
        let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
        try writeEvidence(image, name: name)
        return (image, cellH, layout, geometry?.foldSummaries ?? [], geometry?.foldCapsules ?? [])
    }

    /// Pixels in rows `rows` (in row pitches) whose colour differs between two images of one size.
    private func differingPixels(_ a: ReadbackImage, _ b: ReadbackImage, rows: Range<Float>, rowPitch: Float) -> Int {
        let top = Int(rows.lowerBound * rowPitch), bottom = min(Int(rows.upperBound * rowPitch), a.height)
        return (top..<bottom).reduce(0) { total, y in
            total + (0..<a.width).filter { a.pixel(x: $0, y: y).rgbDistanceSquared(to: b.pixel(x: $0, y: y)) > 0.0004 }.count
        }
    }

    @Test("a fold opens and closes in five frames that start and end on the committed frames", arguments: [true, false])
    @MainActor
    func foldMotionStrip(opening: Bool) async throws {
        let previous = try foldStripContent(closed: opening)
        let next = try foldStripSplice(from: previous, closing: !opening)
        let transition = try #require(FoldTransition.begin(from: previous, to: next, at: 0, localMotion: false, reduceMotion: false))
        #expect(transition.bodyRows == 6)
        let direction = opening ? "open" : "close"
        guard let before = try await renderFoldStripFrame(
                  name: "macos-fold-\(direction)-before", content: previous, gutter: try foldStripGutter(closed: opening), motion: nil),
              let after = try await renderFoldStripFrame(
                  name: "macos-fold-\(direction)-after", content: next, gutter: try foldStripGutter(closed: !opening), motion: nil)
        else { return }
        // Only the closed fold has a capsule, so the committed frame reports one after a close and none after an open.
        #expect(after.foldSummaries.count == (opening ? 0 : 1))
        var frames: [ReadbackImage] = []
        for progress in [0.0, 0.25, 0.5, 0.75, 1.0] {
            guard let frame = try await renderFoldStripFrame(
                name: "macos-fold-\(direction)-\(Int(progress * 100))", content: next,
                gutter: try foldStripGutter(closed: !opening), motion: transition.frame(at: progress * FoldTransition.duration)
            ) else { return }
            frames.append(frame.image)
            // The storyboard audit reads the committed frame's capsule at every point of the motion.
            #expect(frame.foldSummaries == after.foldSummaries, "fold summaries at \(progress)")
            // A click acts on the row drawn under it: the middle of row 2 shows the fold's first line while the gap covers it, and `end` otherwise.
            let motion = transition.frame(at: progress * FoldTransition.duration)
            let layout = try #require(frame.layout)
            let pane = try #require(layout.panes.first)
            let hit = try #require(layout.hit(at: CGPoint(x: pane.rect.midX, y: CGFloat(2.5 * frame.rowPitch / 2))))
            #expect(hit.target.rowID == (motion.gapRows > 0.5 ? 3 : 9), "row 2 at \(progress) hits row \(hit.target.rowID)")
        }
        let pitch = before.rowPitch, rows = Float(Self.foldStripLines.count)
        // The first frame is the frame the user saw before the change and the last is the committed frame, so starting and ending the motion never jumps.
        #expect(differingPixels(frames[0], before.image, rows: 0..<rows, rowPitch: pitch) == 0)
        #expect(differingPixels(frames[4], after.image, rows: 0..<rows, rowPitch: pitch) == 0)
        // The row above the header never moves.
        for frame in frames {
            #expect(differingPixels(frame, after.image, rows: 0..<1, rowPitch: pitch) == 0)
        }
        // Every frame in between differs from both ends, below the header.
        for frame in frames[1...3] {
            #expect(differingPixels(frame, before.image, rows: 2..<rows, rowPitch: pitch) > 0)
            #expect(differingPixels(frame, after.image, rows: 2..<rows, rowPitch: pitch) > 0)
        }
        // A fold's own rows sit at their open places: once the gap passes the first body row, that row matches the open frame.
        // The gap is 4.11 rows halfway through an opening and 3.73 rows a quarter into a closing.
        let openImage = opening ? after.image : before.image
        let halfway = opening ? frames[2] : frames[1]
        #expect(differingPixels(halfway, openImage, rows: 2..<3, rowPitch: pitch) == 0)

        // With resident semantics, the cursor, cursor line, indent guides, error and annotation on `end` move with their row, so the ends still match.
        let semanticBefore = try foldStripSemantics(for: previous), semanticAfter = try foldStripSemantics(for: next)
        guard let marksBefore = try await renderFoldStripFrame(
                  name: "macos-fold-\(direction)-marks-before", content: previous, gutter: try foldStripGutter(closed: opening),
                  motion: nil, semantics: semanticBefore),
              let marksAfter = try await renderFoldStripFrame(
                  name: "macos-fold-\(direction)-marks-after", content: next, gutter: try foldStripGutter(closed: !opening),
                  motion: nil, semantics: semanticAfter)
        else { return }
        var marked: [ReadbackImage] = []
        for progress in [0.0, 0.5, 1.0] {
            guard let frame = try await renderFoldStripFrame(
                name: "macos-fold-\(direction)-marks-\(Int(progress * 100))", content: next,
                gutter: try foldStripGutter(closed: !opening), motion: transition.frame(at: progress * FoldTransition.duration),
                semantics: semanticAfter
            ) else { return }
            marked.append(frame.image)
        }
        #expect(differingPixels(marked[0], marksBefore.image, rows: 0..<rows, rowPitch: pitch) == 0)
        #expect(differingPixels(marked[2], marksAfter.image, rows: 0..<rows, rowPitch: pitch) == 0)
        #expect(differingPixels(marked[1], marksAfter.image, rows: 2..<rows, rowPitch: pitch) > 0)
    }

    /// The pixels of row `row`, from `x` rightward, that differ from `background`, as (x, y). Two pixels at each edge of the
    /// row are left out, where its fill meets its neighbours' and the image's rounded-up last column.
    private func ink(in image: ReadbackImage, row: Int, rowPitch: Float, from x: Int, background: UInt32) -> [(x: Int, y: Int)] {
        let reference = Self.expectedColor(background)
        let top = Int(Float(row) * rowPitch) + 2, bottom = min(Int(Float(row + 1) * rowPitch) - 2, image.height)
        return (top..<bottom).flatMap { y in
            (x..<(image.width - 2)).compactMap { px in image.pixel(x: px, y: y).rgbDistanceSquared(to: reference) > 0.0004 ? (px, y) : nil }
        }
    }

    @Test("a closed fold matches the approved mock-up: no count, a hover tint, a turning mark and a closer that closes up", arguments: [true, false])
    @MainActor
    func foldMatchesTheMockup(opening: Bool) async throws {
        // 72 columns, so the closed header's whole tail fits in the pane.
        let cols: UInt16 = 72
        let closedContent = try foldStripContent(closed: true, closer: true, cols: cols)
        let openContent = try foldStripContent(closed: false, cols: cols)
        let closedGutter = try foldStripGutter(closed: true, closer: true, cols: cols)
        let openGutter = try foldStripGutter(closed: false, closer: true, cols: cols)
        guard let closedRest = try await renderFoldStripFrame(
                  name: "mockup-closed-rest", content: closedContent, gutter: closedGutter, motion: nil, cols: cols),
              let openRest = try await renderFoldStripFrame(
                  name: "mockup-open-rest", content: openContent, gutter: openGutter, motion: nil, cols: cols)
        else { return }
        let pitch = closedRest.rowPitch
        let font = FontManager(name: "Menlo", size: 13, scale: 2)
        let cellW = Float(font.cellWidth) * 2
        let summary = try #require(closedRest.foldSummaries.first)
        let closerLeft = Int(try #require(summary.closer).minX * 2)
        #expect(summary.closerText == "end" && summary.count == nil)

        // Where the resting tail's last ink ends; the motion below measures the close-up against it.
        let closerRight = try #require(
            ink(in: closedRest.image, row: 1, rowPitch: pitch, from: closerLeft, background: Self.frappeCursorline).map(\.x).max()
        )

        // At rest the frame reports its capsule for hover; a hover over it lightens only the capsule.
        let capsule = try #require(closedRest.foldCapsules.first)
        #expect(closedRest.foldCapsules.count == 1)
        #expect(abs(capsule.minX - summary.capsule.minX) < 0.5 && abs(capsule.width - summary.capsule.width) < 0.5)
        guard let hovered = try await renderFoldStripFrame(
            name: "mockup-closed-hover", content: closedContent, gutter: closedGutter, motion: nil,
            capsuleHover: CGPoint(x: capsule.midX, y: capsule.midY), cols: cols
        ) else { return }
        // The pill's first padding cell, clear of the ellipsis.
        let padX = Int((capsule.minX + capsule.height / 2) * 2) + 2, padY = Int(capsule.midY * 2)
        let restPixel = closedRest.image.pixel(x: padX, y: padY), hoverPixel = hovered.image.pixel(x: padX, y: padY)
        #expect(restPixel.rgbDistanceSquared(to: Self.expectedColor(Self.frappeCapsule)) < 0.002)
        let surface = SIMD3<Float>(0x30, 0x34, 0x46) / 255, fill = SIMD3<Float>(0x4E, 0x53, 0x69) / 255
        let lit = CoreTextMetalRenderer.foldCapsuleHoverFill(fill, surface: surface)
        let litColor = PixelColor(r: Double(lit.x), g: Double(lit.y), b: Double(lit.z), a: 1)
        #expect(hoverPixel.rgbDistanceSquared(to: litColor) < 0.002, "the hovered capsule is \(hoverPixel), not \(litColor)")
        #expect(differingPixels(hovered.image, closedRest.image, rows: 0..<1, rowPitch: pitch) == 0)
        #expect(differingPixels(hovered.image, closedRest.image, rows: 2..<Float(Self.foldStripLines.count), rowPitch: pitch) == 0)
        // A pointer beside the capsule tints nothing.
        guard let beside = try await renderFoldStripFrame(
            name: "mockup-closed-beside", content: closedContent, gutter: closedGutter, motion: nil,
            capsuleHover: CGPoint(x: capsule.maxX + 4, y: capsule.midY), cols: cols
        ) else { return }
        #expect(differingPixels(beside.image, closedRest.image, rows: 0..<Float(Self.foldStripLines.count), rowPitch: pitch) == 0)

        // The motion: frames at 0, 40, 80, 120 and 160 ms.
        let previous = opening ? closedContent : openContent
        let next = try foldStripSplice(from: previous, closing: !opening, closer: true, cols: cols)
        let transition = try #require(FoldTransition.begin(from: previous, to: next, at: 0, localMotion: false, reduceMotion: false))
        #expect(transition.bodyRows == 7)
        let direction = opening ? "open" : "close"
        let nextGutter = opening ? openGutter : closedGutter
        var frames: [ReadbackImage] = []
        for ms in [0, 40, 80, 120, 160] {
            let motion = transition.frame(at: Double(ms) / 1000)
            guard let frame = try await renderFoldStripFrame(
                name: "mockup-\(direction)-\(String(format: "%03d", ms))ms", content: next, gutter: nextGutter, motion: motion,
                capsuleHover: CGPoint(x: capsule.midX, y: capsule.midY), cols: cols
            ) else { return }
            frames.append(frame.image)
            // A slide drops hover: the frame reports no capsule to hover, and the moving capsule keeps its resting tint.
            #expect(frame.foldCapsules.isEmpty, "a capsule reported for hover at \(ms) ms")
            // The tail closes up toward the line: its last ink moves left by the cells the capsule and its margins gave up.
            let tail = CoreTextMetalRenderer.foldTailMotion(
                of: transition.closedHeader, capsule: try #require(CoreTextMetalRenderer.foldCapsuleSpan(of: transition.closedHeader)),
                widthFactor: motion.capsuleWidth
            )
            if motion.capsuleOpacity > 0.05 {
                let right = try #require(ink(in: frame.image, row: 1, rowPitch: pitch, from: closerLeft - Int(6 * cellW), background: Self.frappeCursorline).map(\.x).max())
                #expect(abs(Float(closerRight - right) - tail.tailShift * cellW) <= 2,
                        "at \(ms) ms the tail moved \(closerRight - right) px, not \(tail.tailShift * cellW)")
            }
        }
        // The motion starts on the frame the user saw and ends on the committed frame.
        let closedImage = closedRest.image, openImage = openRest.image
        let rows = Float(Self.foldStripLines.count)
        #expect(differingPixels(frames[0], opening ? closedImage : openImage, rows: 0..<rows, rowPitch: pitch) == 0)
        #expect(differingPixels(frames[4], opening ? openImage : closedImage, rows: 0..<rows, rowPitch: pitch) == 0)
        // The mark turns: its cell differs from both resting marks halfway.
        let markColumns = 0..<Int(6 * cellW)
        func markDiffers(_ a: ReadbackImage, _ b: ReadbackImage) -> Bool {
            (Int(pitch)..<Int(2 * pitch)).contains { y in markColumns.contains { a.pixel(x: $0, y: y).rgbDistanceSquared(to: b.pixel(x: $0, y: y)) > 0.0004 } }
        }
        #expect(markDiffers(frames[2], closedImage) && markDiffers(frames[2], openImage))
    }

    /// Strips of 58 and 52 columns leave 52 and 46 for text: the 50-column closed header's `end` ends two columns before the
    /// pane's edge, or four past it, where the slide brings it into view.
    nonisolated private static let edgeCases: [(opening: Bool, cols: UInt16)] = [(true, 58), (false, 58), (true, 52), (false, 52)]

    @Test("a fold header's closer near or past the pane's edge draws whole while its tail slides", arguments: edgeCases)
    @MainActor
    func slidingCloserKeepsItsInkNearThePaneEdge(opening: Bool, cols: UInt16) async throws {
        func midFrame(cols: UInt16) async throws -> ReadbackImage? {
            let previous = try foldStripContent(closed: opening, closer: opening, cols: cols)
            let next = try foldStripSplice(from: previous, closing: !opening, closer: true, cols: cols)
            let transition = try #require(FoldTransition.begin(from: previous, to: next, at: 0, localMotion: false, reduceMotion: false))
            // The frame before the change is drawn first, as on screen, so the closed header's cached texture is the one it made.
            let drawer = try makeFoldStripDrawer()
            guard try await renderFoldStripFrame(
                name: "mockup-edge-\(opening ? "open" : "close")-\(cols)-before", content: previous,
                gutter: try foldStripGutter(closed: opening, closer: true, cols: cols), motion: nil, drawer: drawer, cols: cols
            ) != nil else { return nil }
            return try await renderFoldStripFrame(
                name: "mockup-edge-\(opening ? "open" : "close")-\(cols)", content: next,
                gutter: try foldStripGutter(closed: !opening, closer: true, cols: cols),
                motion: transition.frame(at: opening ? 0.08 : 0.04), drawer: drawer, cols: cols
            )?.image
        }
        // At 80 ms into an opening and 40 ms into a closing the tail has slid about three columns, so a closer past the edge
        // is partly in view while the capsule is narrow enough to stay whole; a capsule cut by the edge is flat by design.
        guard let narrow = try await midFrame(cols: cols), let wide = try await midFrame(cols: 72) else { return }
        // On the header row, every pixel the narrow pane shows matches the wide pane, where nothing cuts the tail.
        let pitch = Float(narrow.height) / Float(Self.foldStripLines.count)
        let top = Int(pitch) + 2, bottom = Int(2 * pitch) - 2
        let differing = (top..<bottom).reduce(0) { total, y in
            total + (0..<(narrow.width - 2)).filter { narrow.pixel(x: $0, y: y).rgbDistanceSquared(to: wide.pixel(x: $0, y: y)) > 0.0004 }.count
        }
        #expect(differing == 0, "\(differing) header pixels differ from the uncut tail")
    }

    @Test("a cursor on a row an opening fold reveals shows only inside the fold's open part")
    @MainActor
    func revealedCursorClipsToTheGap() async throws {
        let previous = try foldStripContent(closed: true)
        let next = try foldStripSplice(from: previous, closing: false)
        let transition = try #require(FoldTransition.begin(from: previous, to: next, at: 0, localMotion: false, reduceMotion: false))
        let motion = transition.frame(at: 0.4 * FoldTransition.duration)
        // 0.4 into the opening the gap is 3.43 rows, so its edge cuts through row 5, the fold's fourth line.
        let gapEnd = Float(motion.headerRow + 1) + motion.gapRows
        #expect(gapEnd > 5 && gapEnd < 6)
        guard let revealed = try await renderFoldStripFrame(
                  name: "macos-fold-open-cursor-revealed-40", content: next, gutter: try foldStripGutter(closed: false),
                  motion: motion, semantics: try foldStripSemantics(for: next, cursorRow: 5)),
              let above = try await renderFoldStripFrame(
                  name: "macos-fold-open-cursor-above-40", content: next, gutter: try foldStripGutter(closed: false),
                  motion: motion, semantics: try foldStripSemantics(for: next, cursorRow: 0))
        else { return }
        let pitch = revealed.rowPitch
        // Inside the open part the cursor and its line show on row 5.
        #expect(differingPixels(revealed.image, above.image, rows: 5..<gapEnd, rowPitch: pitch) > 0)
        // Below the edge, where `end` slides up, nothing of them draws; two pixels allow for snapping the cursor to the pixel grid.
        #expect(differingPixels(revealed.image, above.image, rows: (gapEnd + 2 / pitch)..<6, rowPitch: pitch) == 0)
    }

    /// The top pixel row of the cursor in `image`, found by its colour, or nil when no cursor pixel shows.
    @MainActor
    private func cursorTop(in image: ReadbackImage, renderer: CoreTextMetalRenderer) -> Int? {
        let color = renderer.cursorColor
        let ink = PixelColor(r: Double(color.x), g: Double(color.y), b: Double(color.z), a: 1)
        return (0..<image.height).first { y in
            (0..<image.width).contains { image.pixel(x: $0, y: y).rgbDistanceSquared(to: ink) < 0.002 }
        }
    }

    @Test("a cursor below a fold rides its row on every step while the fold opens or closes", arguments: [true, false])
    @MainActor
    func cursorRidesItsRowBelowAMovingFold(opening: Bool) async throws {
        let previous = try foldStripContent(closed: opening)
        let next = try foldStripSplice(from: previous, closing: !opening)
        let transition = try #require(FoldTransition.begin(from: previous, to: next, at: 0, localMotion: false, reduceMotion: false))
        let direction = opening ? "open" : "close"
        // One renderer draws the frame before the change and then every step, as the view's does, so its cursor animation sees the cursor's committed place jump six rows.
        let drawer = try makeFoldStripDrawer()
        guard try await renderFoldStripFrame(
            name: "macos-fold-\(direction)-cursor-before", content: previous, gutter: try foldStripGutter(closed: opening),
            motion: nil, semantics: try foldStripSemantics(for: previous), drawer: drawer
        ) != nil else { return }
        for progress in [0.0, 0.25, 0.5, 0.75, 1.0] {
            let motion = transition.frame(at: progress * FoldTransition.duration)
            guard let frame = try await renderFoldStripFrame(
                name: "macos-fold-\(direction)-cursor-\(Int(progress * 100))", content: next,
                gutter: try foldStripGutter(closed: !opening), motion: motion,
                semantics: try foldStripSemantics(for: next), drawer: drawer
            ) else { return }
            // The cursor is on `end`, store row 8, which the frame draws 2 + gap rows down.
            let rowTop = Int(((2 + motion.gapRows) * frame.rowPitch).rounded())
            let top = try #require(cursorTop(in: frame.image, renderer: drawer.renderer), "no cursor at \(progress)")
            #expect(abs(top - rowTop) <= 1, "the cursor's top is \(top) px at \(progress), its row's is \(rowTop) px")
            #expect(!drawer.renderer.cursorAnimating, "the cursor animates on its own at \(progress)")
        }
        // The committed frame after the motion starts no cursor animation either.
        guard try await renderFoldStripFrame(
            name: "macos-fold-\(direction)-cursor-after", content: next, gutter: try foldStripGutter(closed: !opening),
            motion: nil, semantics: try foldStripSemantics(for: next), drawer: drawer
        ) != nil else { return }
        #expect(!drawer.renderer.cursorAnimating)
    }

    /// The A2 row splice the BEAM sends when `zo` opens the fold whose header is store row `header`: the header row replaced by a plain row, and no hidden rows.
    private func openingSplice(of previous: GUIWindowContent, header: Int) throws -> GUIWindowContent {
        let row = try #require(previous.rowStore.row(at: header))
        let open = GUIVisualRow(kind: .normal, rowId: 900_000, bufLine: row.bufLine, contentHash: 9000, text: "line \(row.bufLine)", spans: [])
        let count = UInt32(previous.rowStore.count)
        let delta = GUIWindowRowsDelta(
            windowId: 1, contentEpoch: previous.contentEpoch, cursorVisible: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            scrollLeft: 0, baseRowCount: count, resultRowCount: count,
            rowSplices: [GUIWindowRowSplice(startIndex: UInt32(header), deleteCount: 1, insertEntries: [.full(open)])],
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [], lineAnnotations: [],
            paneGeometry: nil, cursorline: nil, scrollPresentation: previous.scrollPresentation
        )
        return try #require(previous.applyingRowsDelta(delta))
    }

    @Test("a press during a fold's slide hits the row drawn under the pointer, and a row the gap hides is not hittable")
    @MainActor
    func pressDuringSlideHitsTheDrawnRow() async throws {
        // Lines 0 to 3, a closed fold over lines 4 to 14 (ten hidden rows), then lines 15 to 29, in a 20-row window.
        let fixture = FoldedResidentFixture(
            plan: Array(repeating: .line, count: 4) + [.fold(11)] + Array(repeating: .line, count: 15), viewportRows: 20
        )
        let previous = try fixture.content(anchorTop: 0)
        let next = try openingSplice(of: previous, header: 4)
        let transition = try #require(FoldTransition.begin(from: previous, to: next, at: 0, localMotion: false, reduceMotion: false))
        #expect(transition.bodyRows == 10)
        // 0.215 of the way through, ease-out has opened a third of the gap: it ends 3.3 rows below the header, at 8.3 rows.
        let motion = transition.frame(at: 0.215 * FoldTransition.duration)
        #expect(motion.gapRows > 3.25 && motion.gapRows < 3.35)
        guard let frame = try await renderFoldStripFrame(
            name: "macos-fold-open-press-12", content: next, gutter: nil, motion: motion, cols: 80, rows: 20
        ) else { return }
        let layout = try #require(frame.layout)
        let pane = try #require(layout.panes.first)
        func storeRow(atRow row: Float) throws -> Int {
            let hit = try #require(layout.hit(at: CGPoint(x: pane.rect.midX, y: CGFloat(row * frame.rowPitch / 2))))
            return Int(hit.target.rowIndex)
        }
        // Five rows below the header the committed layout has the fold's fifth line, store row 9. The frame shows line 16 there, which slid up from below the fold.
        #expect(try storeRow(atRow: 9.5) == 16)
        // The fold's fourth line shows only down to the gap's bottom edge, and a press on that sliver hits it.
        #expect(try storeRow(atRow: 8.15) == 8)
        // The fold's fifth line is cut away entirely, so a press where it would be hits line 15, painted there.
        #expect(try storeRow(atRow: 9.15) == 15)
        // No row the gap hides entirely can be hit.
        #expect(!pane.rows.contains { (9..<15).contains(Int($0.rowIndex)) })
    }

    private func horizontalGeometry(cols: UInt16, rows: UInt16, left: UInt16) -> GUIPaneGeometry {
        let pane = GUICellRect(row: 0, col: 0, width: cols, height: rows)
        return GUIPaneGeometry(
            windowId: 1, totalRect: pane, contentRect: pane,
            textRect: GUICellRect(row: 0, col: 5, width: cols - 5, height: rows),
            gutterRect: GUICellRect(row: 0, col: 0, width: 5, height: rows), clipRect: pane,
            viewport: GUIViewportSummary(top: 0, left: left, rows: rows, cols: cols - 5, totalLines: UInt32(rows),
                visualRowOffset: 0, totalVisualRows: UInt32(rows)),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 4, signColWidth: 1), hitRegions: []
        )
    }

    @Test("windowed caret and line annotation follow their text across prediction and echo")
    @MainActor
    func horizontalPanKeepsWindowedCaretAndAnnotationAligned() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let scale: Float = 2
        let font = FontManager(name: "Menlo", size: 13, scale: CGFloat(scale))
        let cellWidthPoints = Float(font.cellWidth)
        let cellWidthPixels = cellWidthPoints * scale
        let cellH = Float(font.cellHeight) * scale
        let cols: UInt16 = 32, rowCount: UInt16 = 2
        let width = Int(ceil(Float(cols) * cellWidthPixels))
        let height = Int(ceil(Float(rowCount) * cellH))
        var frameState = FrameState(cols: cols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        let paneGutter = gutter(windowId: 1, cols: cols, rows: rowCount)
        let rows = [
            bandRow(rowId: 1, text: "        ABC", bg: 0xFFFFFF),
            bandRow(rowId: 2, text: "short line", bg: 0xFFFFFF),
        ]
        let pillColor: UInt32 = 0x20_E0_20
        let annotation = GUILineAnnotation(row: 1, kind: .inlinePill, fg: pillColor, bg: pillColor, text: "hint")
        var metadata = EditorSnapshotMetadata.empty
        metadata.textPresentations[1] = 1

        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: font))
        renderer.setCursorAnimateConfigEnabled(true)
        let animationGeneration = renderer.cursorAnimationGeneration
        let color = renderer.cursorColor
        let caretColor = PixelColor(r: Double(color.x), g: Double(color.y), b: Double(color.z), a: 1)

        var caretXs: [Float] = []
        var pillXs: [Int] = []
        let states: [(left: UInt16, localColumns: Float)] = [(0, 0), (0, 2.5), (2, 0.5)]
        for (index, state) in states.enumerated() {
            let content = try GUIWindowContent(
                windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 8, cursorShape: .beam,
                scrollLeft: state.left, rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
                documentHighlights: [], lineAnnotations: [annotation],
                paneGeometry: horizontalGeometry(cols: cols, rows: rowCount, left: state.left),
                accessibilityCursor: GUIAccessibilityCursor(row: 0, utf16: 8)
            )
            let seq = UInt32(index + 1)
            let snapshot = rendererSnapshot(frameSeq: seq, frameState: frameState, windowContents: [1: content],
                windowGutters: [1: paneGutter], metadata: metadata)
            let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
            let drawable = ReadbackDrawable(texture: texture, drawableID: index + 1)
            var textLayout: PresentedTextLayout?
            waiter.reset()
            let outcome = await waiter.awaitOutcome {
                renderer.render(snapshot: snapshot, fontManager: font, drawableProvider: { drawable },
                    viewportSize: CGSize(width: width, height: height), contentScale: scale,
                    scrollOffset: SIMD2<Float>(state.localColumns * cellWidthPoints, 0), presentationWindowId: 1, presentationInputSeq: seq,
                    onInteractionPresented: { presented, layout, _ in
                        textLayout = layout
                        waiter.succeed(presented)
                    })
            }
            guard case .presented = outcome else {
                Issue.record("Horizontal pan frame did not present: \(outcome)")
                return
            }
            let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
            let layout = try #require(textLayout)
            let row = try #require(layout.panes.first?.rows.first)
            let glyphX = row.x(at: 8)
            #expect(layout.hit(at: CGPoint(x: glyphX + 0.25, y: row.rect.midY))?.target.utf16Offset == 8)
            let caretX = Float(glyphX) * scale
            caretXs.append(caretX)
            #expect(image.pixel(x: Int(caretX.rounded()) + 1, y: 2).rgbDistanceSquared(to: caretColor) < 0.02)
            #expect(renderer.cursorAnimationGeneration == animationGeneration)
            let pillX = try #require((0..<width).first { x in
                image.matching(x0: x, y0: Int(cellH), x1: x + 1, y1: height,
                    reference: Self.expectedColor(pillColor), thresholdSquared: 0.02) > 0
            })
            pillXs.append(pillX)
        }
        #expect(abs(caretXs[0] - caretXs[1] - 2.5 * cellWidthPixels) <= 1)
        #expect(abs(caretXs[1] - caretXs[2]) <= 1)
        #expect(abs(Float(pillXs[0] - pillXs[1]) - 2.5 * cellWidthPixels) <= 1)
        #expect(abs(pillXs[1] - pillXs[2]) <= 1)
    }

    @Test("prediction reveals a windowed caret hidden by the committed horizontal slice")
    @MainActor
    func horizontalPredictionRevealsWindowedCaret() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        let cellW = Float(font.cellWidth)
        let cols: UInt16 = 26
        let width = Int(ceil(Float(cols) * cellW))
        let height = font.cellHeight
        var frameState = FrameState(cols: cols, rows: 1)
        frameState.defaultBg = Self.neutral
        let paneGutter = gutter(windowId: 1, cols: cols, rows: 1)
        let row = bandRow(rowId: 1, text: "        A", bg: 0xFFFFFF)
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: font))
        let color = renderer.cursorColor
        let caretColor = PixelColor(r: Double(color.x), g: Double(color.y), b: Double(color.z), a: 1)
        let caretX = Int((5.5 * cellW + Float(CoreTextMetalRenderer.gutterPixelPaddingPt)).rounded())

        let states: [(left: UInt16, localColumns: Float, committedVisible: Bool)] = [
            (10, 0, false), (10, -2.5, false), (8, -0.5, true),
        ]
        for (index, state) in states.enumerated() {
            let scroll = GUIScrollPresentation(
                windowId: 1, resetRequired: false, anchorTop: 0, anchorLeft: state.left, anchorVisualRowOffset: 0,
                visibleStartLine: 0, visibleEndLine: 1, overscanStartLine: 0, overscanEndLine: 1,
                contentEpoch: 1, layoutGeneration: 1, canPanHorizontally: true
            )
            let content = try GUIWindowContent(
                windowId: 1, fullRefresh: true, contentEpoch: 1, cursorVisible: state.committedVisible,
                cursorRow: 0, cursorCol: state.committedVisible ? 8 : 0, cursorShape: .beam, scrollLeft: state.left,
                rows: [row], selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
                paneGeometry: horizontalGeometry(cols: cols, rows: 1, left: state.left),
                scrollPresentation: scroll, accessibilityCursor: GUIAccessibilityCursor(row: 0, utf16: 8)
            )
            let seq = UInt32(index + 1)
            let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
            let drawable = ReadbackDrawable(texture: texture, drawableID: index + 1)
            waiter.reset()
            let outcome = await waiter.awaitOutcome {
                renderer.render(frameState: frameState, fontManager: font, windowContents: [1: content],
                    windowGutters: [1: paneGutter], drawableProvider: { drawable },
                    viewportSize: CGSize(width: width, height: height), contentScale: 1,
                    scrollOffset: SIMD2<Float>(state.localColumns * cellW, 0), presentationWindowId: 1,
                    presentationInputSeq: seq, onPresented: { waiter.succeed($0) })
            }
            guard case .presented = outcome else {
                Issue.record("Windowed caret frame did not present: \(outcome)")
                return
            }
            let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
            let pixels = image.matching(x0: caretX - 1, y0: 1, x1: caretX + 3, y1: 3,
                reference: caretColor, thresholdSquared: 0.02)
            #expect((pixels > 0) == (index != 0))
        }
    }

    @Test("resident character selection paints the exposed strip without crossing the pane clip", arguments: [-1, 1])
    @MainActor
    func horizontalPanClipsResidentSelectionAtPresentedEdges(direction: Int) async throws {
        guard let (device, queue) = requireDevice() else { return }
        let font = FontManager(name: "Menlo", size: 13, scale: 1)
        let cellW = Float(font.cellWidth)
        let cols: UInt16 = 18, rowCount: UInt16 = 1, left: UInt16 = 4
        let paneRight = Int(Float(cols) * cellW)
        let textLeft = Int(ceil(5 * cellW + Float(CoreTextMetalRenderer.gutterPixelPaddingPt)))
        let width = paneRight + 8
        let height = font.cellHeight
        var frameState = FrameState(cols: cols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        let theme = ThemeColors()
        let red = Self.expectedColor(Self.colorA)
        theme.selectionBgSIMD = SIMD3<Float>(Float(red.r), Float(red.g), Float(red.b))
        let row = bandRow(rowId: 1, text: String(repeating: " ", count: 32), bg: Self.neutral)
        let content = try GUIWindowContent(windowId: 1, fullRefresh: true, contentEpoch: 1,
            cursorVisible: false, cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: left,
            rowStoreMode: .resident, rows: [row], selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: horizontalGeometry(cols: cols, rows: rowCount, left: left))
        let selection = GUIResidentSelection(type: .char, startRow: 0, startCol: direction > 0 ? 11 : 0,
            endRow: 0, endCol: direction > 0 ? 23 : 8)
        let semantics = try ResidentSemanticStore().applying(GUIResidentSemanticsUpdate(
            version: 1, mode: 0, windowId: 1, contentEpoch: 1, baseRevision: 0, revision: 1,
            targetRowRevision: 1, rowCount: 1, firstRowId: 1, lastRowId: 1,
            cursor: GUIResidentCursor(eligible: false, row: 0, col: 0), cursorline: nil, selection: selection,
            tabWidth: 4, activeGuideCol: 0, guideCols: [], rowSplices: [],
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: 1, runs: [
                GUIResidentGuideRun(start: 0, end: 1, level: 0)
            ])],
            diagnostics: .replace([]), annotations: .replace([])
        ), content: content)
        let snapshot = try CommittedEditorSnapshot.make(generation: 1, frameSeq: 1, frameState: frameState,
            themeColors: theme, windowContents: [1: content], windowResidentSemantics: [1: semantics],
            windowGutters: [1: gutter(windowId: 1, cols: cols, rows: rowCount)], windowIndentGuides: [:]).get()

        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: font))
        let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
        let drawable = ReadbackDrawable(texture: texture)
        let outcome = await waiter.awaitOutcome {
            renderer.render(snapshot: snapshot, fontManager: font, cursorBlinkVisible: false, drawableProvider: { drawable },
                viewportSize: CGSize(width: width, height: height), contentScale: 1,
                scrollOffset: SIMD2<Float>(Float(direction) * 1.5 * cellW, 0),
                presentationWindowId: 1, presentationInputSeq: 1, onPresented: { waiter.succeed($0) })
        }
        guard case .presented = outcome else {
            Issue.record("Selection pan frame did not present: \(outcome)")
            return
        }
        let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
        let exposedX = direction > 0 ? paneRight - 2 : textLeft + 2
        let unselectedX = direction > 0 ? textLeft + 2 : paneRight - 2
        #expect(image.pixel(x: exposedX, y: height / 2).rgbDistanceSquared(to: red) < 0.02)
        #expect(image.pixel(x: unselectedX, y: height / 2).rgbDistanceSquared(to: red) > 0.02)
        #expect(image.pixel(x: textLeft - 2, y: height / 2).rgbDistanceSquared(to: red) > 0.02)
        #expect(image.pixel(x: paneRight + 2, y: height / 2).rgbDistanceSquared(to: red) > 0.02)
    }

    @Test("resident scrolling fills text and line numbers before the echo", arguments: [22, -22])
    @MainActor
    func residentScrollFillsViewport(offsetRows: Int) async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let cols: UInt16 = 80
        let visibleRows: UInt16 = 40
        let totalRows: UInt32 = 1_000
        let width = Int((Float(cols) * cellW).rounded(.up))
        let height = Int(Float(visibleRows) * cellH)
        var fs = FrameState(cols: cols, rows: visibleRows)
        fs.defaultBg = Self.neutral
        fs.gutterColors.fg = 0xBBBBBB
        fs.totalLineCount = totalRows

        func geometry(_ top: UInt32) -> GUIPaneGeometry {
            GUIPaneGeometry(
                windowId: 1,
                totalRect: GUICellRect(row: 0, col: 0, width: cols, height: visibleRows),
                contentRect: GUICellRect(row: 0, col: 0, width: cols, height: visibleRows),
                textRect: GUICellRect(row: 0, col: 5, width: cols - 5, height: visibleRows),
                gutterRect: GUICellRect(row: 0, col: 0, width: 5, height: visibleRows),
                clipRect: GUICellRect(row: 0, col: 0, width: cols, height: visibleRows),
                viewport: GUIViewportSummary(top: top, left: 0, rows: visibleRows, cols: cols - 5, totalLines: totalRows, visualRowOffset: 0, totalVisualRows: totalRows),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 4, signColWidth: 1),
                hitRegions: []
            )
        }
        func scroll(_ top: UInt32) -> GUIScrollPresentation {
            GUIScrollPresentation(windowId: 1, resetRequired: false, anchorTop: top, anchorLeft: 0,
                anchorVisualRowOffset: 0, visibleStartLine: top, visibleEndLine: top + UInt32(visibleRows),
                overscanStartLine: 0, overscanEndLine: totalRows, contentEpoch: 1, layoutGeneration: 1)
        }
        let allRows = (0..<totalRows).map { line in
            GUIVisualRow(kind: .normal, rowId: UInt64(line + 1), bufLine: line,
                contentHash: line + 1, text: "Resident line \(line + 1): already loaded in memory", spans: [])
        }
        let initial = try GUIWindowContent(windowId: 1, fullRefresh: true, contentEpoch: 1,
            cursorVisible: false, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: .resident,
            rows: allRows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], paneGeometry: geometry(100), scrollPresentation: scroll(100))
        let echoed = try #require(initial.applyingRowsDelta(GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 1, cursorVisible: false, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, scrollLeft: 0, baseRowCount: totalRows, resultRowCount: totalRows,
            rowSplices: [], selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [], paneGeometry: geometry(UInt32(100 + offsetRows)),
            cursorline: nil, scrollPresentation: scroll(UInt32(100 + offsetRows)))))
        let fullGutter = Wire.WindowGutter(windowId: 1, contentRow: 0, contentCol: 0,
            contentHeight: visibleRows, isActive: true, contentWidth: cols,
            cursorLine: 0, lineNumberStyle: .absolute, lineNumberWidth: 4, signColWidth: 1,
            entries: try #require(Wire.GutterEntries.resident(contentEpoch: 1, lineCount: totalRows, overrides: [])))
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: fontManager))

        renderer.scrollIndicatorAlpha = 1
        var firstPixels: [UInt8]?
        for (index, fixture) in [(initial, Float(offsetRows) * cellH), (echoed, Float(0))].enumerated() {
            let (content, offset) = fixture
            #expect(content.rowStore.count == Int(totalRows))
            let preparation = ResidentRenderPreparation.prepare(content: content,
                fallbackVisibleRows: Int(visibleRows), overscanRows: RendererSignposts.configuredOverscanRows,
                localOffsetRows: Double(offset / cellH))
            #expect(preparation.commands.count == 44)
            let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
            let drawable = ReadbackDrawable(texture: texture, drawableID: index + 1)
            let outcome = await waiter.awaitOutcome {
                renderer.render(frameState: fs, fontManager: fontManager, cursorBlinkVisible: false,
                    windowContents: [1: content], windowGutters: [1: fullGutter],
                    drawableProvider: { drawable }, viewportSize: CGSize(width: width, height: height),
                    contentScale: 1, scrollOffset: SIMD2<Float>(0, offset),
                    presentationWindowId: 1, presentationInputSeq: UInt32(index + 1),
                    onPresented: { waiter.succeed($0) })
            }
            guard case .presented = outcome else {
                Issue.record("Scroll frame did not present: \(outcome)")
                return
            }
            let image = try #require(await OffscreenReadback.read(texture: texture, queue: queue))
            if let firstPixels {
                #expect(image.bytes == firstPixels, "authoritative echo changed the visible text, gutter, or scrollbar")
            } else {
                firstPixels = image.bytes
            }
            let background = image.pixel(x: width - 10, y: height - 2)
            let gutterEnd = Int(Float(5) * cellW + Float(CoreTextMetalRenderer.gutterLeftMarginPt))
            let textStart = Int(Float(5) * cellW + Float(CoreTextMetalRenderer.gutterPixelPaddingPt))
            var textRows = 0
            var numberedRows = 0
            for row in 0..<Int(visibleRows) {
                let top = Int(Float(row) * cellH)
                let bottom = Int(Float(row + 1) * cellH)
                if image.occupancy(x0: textStart, y0: top, x1: width - 25, y1: bottom,
                    differingFrom: background, thresholdSquared: 0.01) > 0 { textRows += 1 }
                if image.occupancy(x0: 0, y0: top, x1: gutterEnd, y1: bottom,
                    differingFrom: background, thresholdSquared: 0.01) > 0 { numberedRows += 1 }
            }
            #expect(textRows == 40)
            #expect(numberedRows == 40)
        }
    }

    @Test("cursor-line background reaches the pane edge without entering gutters or adjacent panes",
          arguments: [(UInt16(1), false), (UInt16(2), false), (UInt16(1), true)])
    @MainActor
    func cursorlineReachesPaneEdge(activeWindow: UInt16, resizeInFlight: Bool) async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let paneCols: UInt16 = 18
        let rowCount: UInt16 = 4
        let rightCol = paneCols + 1
        let gridCols = resizeInFlight ? paneCols : rightCol + paneCols
        let width = Int((Float(gridCols) * cellW).rounded(.up)) + Int(CoreTextMetalRenderer.gutterPixelPaddingPt)
        let height = Int((Float(rowCount) * cellH).rounded(.up))

        var frameState = FrameState(cols: gridCols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        frameState.totalLineCount = UInt32(rowCount)
        let gutters: [UInt16: Wire.WindowGutter] = [
            1: gutter(windowId: 1, cols: paneCols, rows: rowCount, isActive: activeWindow == 1),
            2: Wire.WindowGutter(
                windowId: 2, contentRow: 0, contentCol: rightCol,
                contentHeight: rowCount, isActive: activeWindow == 2, contentWidth: paneCols,
                cursorLine: 0, lineNumberStyle: .hybrid,
                lineNumberWidth: 4, signColWidth: 1, entries: []
            )
        ]
        let leftRows = blankRows(startingAt: 1, count: rowCount)
        let rightRows = blankRows(startingAt: 101, count: rowCount)
        let left = try windowWithGutter(
            windowId: 1, rows: leftRows, scrollLeft: 3,
            cursorline: activeWindow == 1 ? GUICursorline(row: 1, bg: Self.colorA) : nil
        )
        let right = try windowWithGutter(
            windowId: 2, rows: rightRows,
            cursorline: activeWindow == 2 ? GUICursorline(row: 1, bg: Self.colorA) : nil
        )
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager),
              let texture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
            Issue.record("renderer or drawable texture unavailable")
            return
        }
        let drawable = ReadbackDrawable(texture: texture)
        var metadata = EditorSnapshotMetadata.empty
        metadata.splitBorderColor = Self.colorB
        metadata.verticalSeparators = [Wire.VerticalSeparator(col: paneCols, startRow: 0, endRow: rowCount - 1)]

        let outcome = await waiter.awaitOutcome {
            renderer.render(
                frameState: frameState, fontManager: fontManager,
                windowContents: [1: left, 2: right], windowGutters: gutters,
                metadata: metadata,
                drawableProvider: { drawable }, viewportSize: CGSize(width: width, height: height),
                contentScale: 1, presentationWindowId: activeWindow, presentationInputSeq: 1,
                onPresented: { waiter.succeed($0) }
            )
        }
        guard case .presented = outcome,
              let image = await OffscreenReadback.read(texture: texture, queue: queue) else {
            Issue.record("cursor-line frame did not present: \(outcome)")
            return
        }

        let cursorline = Self.expectedColor(Self.colorA)
        let rowTop = Int(cellH)
        let rowBottom = min(height, Int((cellH * 2).rounded(.up)))
        let splitX = Float(paneCols) * cellW
        let paneCol: UInt16 = activeWindow == 1 ? 0 : rightCol
        let paneLeft = Int((Float(paneCol) * cellW).rounded(.up))
        let paneRight = activeWindow == 1 ? Int(splitX.rounded(.down)) : width
        let gutterCellsRight = Int((Float(paneCol + 5) * cellW).rounded(.up))
        let textOrigin = Float(paneCol + 5) * cellW + Float(CoreTextMetalRenderer.gutterPixelPaddingPt)
        let paddingRight = Int(textOrigin.rounded(.down))
        let textLeft = Int(textOrigin.rounded(.up))
        let (neighborLeft, neighborRight) = activeWindow == 1 ? (Int(splitX.rounded(.up)), width) : (0, paneLeft)

        #expect(image.matching(
            x0: paneLeft, y0: rowTop, x1: gutterCellsRight, y1: rowBottom,
            reference: cursorline, thresholdSquared: 0.02
        ) == 0, "cursor-line color entered line-number or sign cells")
        #expect(image.matching(
            x0: gutterCellsRight, y0: rowTop, x1: paddingRight, y1: rowBottom,
            reference: cursorline, thresholdSquared: 0.02
        ) == 0, "cursor-line color entered gutter padding")
        let midY = (rowTop + rowBottom) / 2
        #expect(image.matching(
            x0: textLeft, y0: midY, x1: paneRight, y1: midY + 1,
            reference: cursorline, thresholdSquared: 0.02
        ) == paneRight - textLeft, "cursor-line color did not cover the full width of the text region")
        #expect(image.matching(
            x0: neighborLeft, y0: rowTop, x1: neighborRight, y1: rowBottom,
            reference: cursorline, thresholdSquared: 0.02
        ) == 0, "cursor-line color crossed into the adjacent pane")
    }

    @Test("pending, shared, human and kept strands use their own theme ink")
    @MainActor
    func authoredTwistDrawsInCodeFacingGap() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let scale: Float = 2
        let fontManager = FontManager(name: "Menlo", size: 13, scale: CGFloat(scale))
        let cols: UInt16 = 24
        let rows: UInt16 = 5
        let cellW = Float(fontManager.cellWidth) * scale
        let cellH = Float(fontManager.cellHeight) * scale
        let width = Int((Float(cols) * cellW).rounded(.up))
        let height = Int((Float(rows) * cellH).rounded(.up))
        let original = gutter(windowId: 1, cols: cols, rows: rows)
        let authored = Wire.WindowGutterUpdate(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: rows,
            isActive: true, contentWidth: cols, cursorLine: 0, lineNumberStyle: .absolute,
            lineNumberWidth: original.lineNumberWidth, signColWidth: original.signColWidth,
            entryUpdate: .replace(original.entries),
            authorshipUpdate: .snapshot(revision: 7, regions: [
                Wire.AuthoredGutterRegion(role: .pending, unit: 12, firstLine: 0, firstColumn: 0, lastLine: 1),
                Wire.AuthoredGutterRegion(role: .you, unit: 0, firstLine: 0, firstColumn: 2, lastLine: 0),
                Wire.AuthoredGutterRegion(role: .you, unit: 0, firstLine: 2, firstColumn: 0, lastLine: 2),
                Wire.AuthoredGutterRegion(role: .shared, unit: 0, firstLine: 3, firstColumn: 0, lastLine: 3),
                Wire.AuthoredGutterRegion(role: .kept, unit: 0, firstLine: 4, firstColumn: 0, lastLine: 4)
            ])
        )
        let resolved = try #require(authored.resolved(reusing: nil))
        let content = try windowWithGutter(windowId: 1, rows: blankRows(startingAt: 1, count: rows))
        var frameState = FrameState(cols: cols, rows: rows)
        frameState.defaultBg = Self.neutral
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: fontManager))
        let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
        let drawable = ReadbackDrawable(texture: texture)
        let theme = authorshipTheme()
        let snapshot = rendererSnapshot(frameState: frameState, themeColors: theme, windowContents: [1: content], windowGutters: [1: resolved])
        var hitGeometry: PresentedEditorGeometry?
        let outcome = await waiter.awaitOutcome {
            renderer.render(
                snapshot: snapshot, fontManager: fontManager,
                drawableProvider: { drawable }, viewportSize: CGSize(width: width, height: height),
                contentScale: scale, presentationWindowId: 1, presentationInputSeq: 1,
                onInteractionPresented: { snapshot, _, geometry in
                    hitGeometry = geometry
                    waiter.succeed(snapshot)
                }
            )
        }
        guard case .presented = outcome,
              let image = await OffscreenReadback.read(texture: texture, queue: queue) else {
            Issue.record("authored gutter frame did not present: \(outcome)")
            return
        }

        let x0 = Int((5 * cellW + Float(CoreTextMetalRenderer.gutterLeftMarginPt) * scale).rounded(.up))
        let x1 = Int((5 * cellW + Float(CoreTextMetalRenderer.gutterPixelPaddingPt) * scale).rounded(.down))
        let strand = Self.expectedColor(Self.authoredMinga)
        let geometry = try #require(hitGeometry)
        let pixelCenter = Double(x0 + x1) / 2
        let hitX = pixelCenter / Double(scale)
        let physicalColumn = UInt16(pixelCenter / Double(cellW))
        #expect(geometry.ribbonHit(at: CGPoint(x: hitX, y: Double(cellH) / 4)) == .head(.reviewRibbonAct(
            windowID: 1, gutterRevision: 7, kind: .pending, unit: 12, sourceLine: 0, byteColumn: 0,
            screenRow: 0, screenColumn: physicalColumn
        )))
        #expect(geometry.ribbonHit(at: CGPoint(x: Double(x0 - 1) / Double(scale), y: Double(cellH) / 4)) == nil)
        for screenRow in 1..<rows {
            let y = (Double(screenRow) + 0.5) * Double(cellH) / Double(scale)
            #expect(geometry.ribbonHit(at: CGPoint(x: hitX, y: y)) == .mark, "body, human, shared and kept marks never offer a review action")
        }
        #expect(image.matching(x0: x0, y0: 0, x1: x1, y1: Int(cellH), reference: strand, thresholdSquared: 0.02) > 0)
        #expect(image.matching(x0: x0, y0: Int(cellH), x1: x1, y1: Int(2 * cellH), reference: strand, thresholdSquared: 0.02) > 0)
        let join = Int(cellH)
        for y in (join - 2)...(join + 1) {
            #expect(image.matching(x0: x0, y0: y, x1: x1, y1: y + 1, reference: strand, thresholdSquared: 0.02) > 0,
                    "the bright strand must cross the head-to-body join without a gap")
        }
        #expect(image.matching(x0: x0, y0: Int(2 * cellH), x1: x1, y1: Int(3 * cellH), reference: strand, thresholdSquared: 0.02) == 0)
        #expect(image.matching(x0: x0, y0: Int(3 * cellH), x1: x1, y1: Int(4 * cellH), reference: strand, thresholdSquared: 0.02) > 0)
        let shared = Self.expectedColor(Self.authoredSharedShade)
        #expect(image.matching(x0: x0, y0: 0, x1: x1, y1: Int(cellH), reference: shared, thresholdSquared: 0.02) > 0)
        #expect(image.matching(x0: x0, y0: Int(3 * cellH), x1: x1, y1: Int(4 * cellH), reference: shared, thresholdSquared: 0.02) > 0)
        let human = Self.expectedColor(Self.authoredHuman)
        #expect(image.matching(x0: x0, y0: 0, x1: x1, y1: Int(2 * cellH), reference: human, thresholdSquared: 0.02) == 0)
        #expect(image.matching(x0: x0, y0: Int(2 * cellH), x1: x1, y1: Int(3 * cellH), reference: human, thresholdSquared: 0.02) > 0)
        #expect(image.matching(x0: x0, y0: Int(3 * cellH), x1: x1, y1: height, reference: human, thresholdSquared: 0.02) == 0)
        let kept = Self.expectedColor(Self.authoredKept)
        #expect(image.matching(x0: x0, y0: Int(4 * cellH), x1: x1, y1: height, reference: kept, thresholdSquared: 0.02) > 0)
    }

    @Test("a virtual top row does not hide a continuing twist or move the next region's head")
    @MainActor
    func authoredTwistPinsAcrossLeadingVirtualRow() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let scale: Float = 2
        let fontManager = FontManager(name: "Menlo", size: 13, scale: CGFloat(scale))
        let cols: UInt16 = 24
        let rows: UInt16 = 2
        let cellW = Float(fontManager.cellWidth) * scale
        let cellH = Float(fontManager.cellHeight) * scale
        let width = Int((Float(cols) * cellW).rounded(.up))
        let height = Int((Float(rows) * cellH).rounded(.up))
        let original = gutter(windowId: 1, cols: cols, rows: rows)
        let authored = Wire.WindowGutterUpdate(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: rows,
            isActive: true, contentWidth: cols, cursorLine: 0, lineNumberStyle: .absolute,
            lineNumberWidth: original.lineNumberWidth, signColWidth: original.signColWidth,
            entryUpdate: .replace(original.entries),
            authorshipUpdate: .snapshot(revision: 7, regions: [
                Wire.AuthoredGutterRegion(role: .pending, unit: 12, firstLine: 0, firstColumn: 3, lastLine: 2),
                Wire.AuthoredGutterRegion(role: .deletion, unit: 14, firstLine: 4, firstColumn: 7, lastLine: 4)
            ])
        )
        let resolved = try #require(authored.resolved(reusing: nil))
        var frameState = FrameState(cols: cols, rows: rows)
        frameState.defaultBg = Self.neutral
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        let renderer = try #require(makeRenderer(factories: factories, fontManager: fontManager))
        let x0 = Int((5 * cellW + Float(CoreTextMetalRenderer.gutterLeftMarginPt) * scale).rounded(.up))
        let x1 = Int((5 * cellW + Float(CoreTextMetalRenderer.gutterPixelPaddingPt) * scale).rounded(.down))
        let strand = Self.expectedColor(Self.authoredMinga)
        let theme = authorshipTheme()

        for line: UInt32 in [1, 3, 4] {
            waiter.reset()
            let sequence = line + 1
            let visible = [
                GUIVisualRow(kind: .virtualLine, rowId: UInt64(sequence * 2), bufLine: line,
                             contentHash: sequence, text: "annotation", spans: []),
                GUIVisualRow(kind: .normal, rowId: UInt64(sequence * 2 + 1), bufLine: line,
                             contentHash: sequence, text: "code", spans: [])
            ]
            let content = try windowWithGutter(windowId: 1, rows: visible)
            let texture = try #require(OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height))
            let drawable = ReadbackDrawable(texture: texture, drawableID: Int(sequence))
            let snapshot = rendererSnapshot(frameSeq: sequence, frameState: frameState, themeColors: theme, windowContents: [1: content], windowGutters: [1: resolved])
            var hitGeometry: PresentedEditorGeometry?
            let outcome = await waiter.awaitOutcome {
                renderer.render(
                    snapshot: snapshot, fontManager: fontManager,
                    drawableProvider: { drawable }, viewportSize: CGSize(width: width, height: height),
                    contentScale: scale, scrollOffset: SIMD2<Float>(0, line == 1 ? cellH / scale / 4 : 0),
                    presentationWindowId: 1, presentationInputSeq: sequence,
                    onInteractionPresented: { snapshot, _, geometry in
                        hitGeometry = geometry
                        waiter.succeed(snapshot)
                    }
                )
            }
            guard case .presented = outcome,
                  let image = await OffscreenReadback.read(texture: texture, queue: queue) else {
                Issue.record("authored gutter frame did not present: \(outcome)")
                return
            }
            let top = image.matching(x0: x0, y0: 0, x1: x1, y1: Int(cellH), reference: strand, thresholdSquared: 0.02)
            let code = image.matching(x0: x0, y0: Int(cellH), x1: x1, y1: height, reference: strand, thresholdSquared: 0.02)
            #expect((top > 0) == (line == 1))
            #expect((code > 0) == (line != 3))
            let geometry = try #require(hitGeometry)
            let pixelCenter = Double(x0 + x1) / 2
            let hitX = pixelCenter / Double(scale)
            let rowHeight = Double(cellH) / Double(scale)
            let topHit = geometry.ribbonHit(at: CGPoint(x: hitX, y: rowHeight / 2))
            let codeHit = geometry.ribbonHit(at: CGPoint(x: hitX, y: rowHeight * 1.5))
            let column = UInt16(pixelCenter / Double(cellW))
            if line == 1 {
                #expect(topHit == .head(.reviewRibbonAct(windowID: 1, gutterRevision: 7, kind: .pending, unit: 12, sourceLine: 0, byteColumn: 3, screenRow: 0, screenColumn: column)))
                #expect(codeHit == .mark)
                let spy = SpyEncoder()
                let dispatcher = CommandDispatcher(cols: cols, rows: rows, guiState: GUIState())
                let view = EditorNSView(encoder: spy, dispatcher: dispatcher, coreTextRenderer: renderer, fontManager: fontManager)
                view.frame = CGRect(x: 0, y: 0, width: Double(width) / Double(scale), height: Double(height) / Double(scale))
                dispatcher.promoteVisibleEditorPresentation(
                    snapshot: snapshot, localTransform: nil, geometry: geometry, connectionID: dispatcher.connectionID
                )

                let priorActionCount = spy.actions.count

                func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) throws -> NSEvent {
                    let location = view.convert(CGPoint(x: x, y: y), to: nil)
                    return try #require(NSEvent.mouseEvent(with: type, location: location,
                                                    modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                }
                let topY = rowHeight / 2
                view.rightMouseDown(with: try mouse(.rightMouseDown, x: hitX, y: topY))
                view.rightMouseUp(with: try mouse(.rightMouseUp, x: hitX, y: topY))
                view.mouseDown(with: try mouse(.leftMouseDown, x: hitX, y: topY))
                view.mouseUp(with: try mouse(.leftMouseUp, x: hitX, y: topY))
                let bodyY = rowHeight * 1.5
                view.rightMouseDown(with: try mouse(.rightMouseDown, x: hitX, y: bodyY))
                view.rightMouseUp(with: try mouse(.rightMouseUp, x: hitX, y: bodyY))
                let expected = OutboundAction.reviewRibbonAct(windowID: 1, gutterRevision: 7, kind: .pending, unit: 12, sourceLine: 0, byteColumn: 3, screenRow: 0, screenColumn: column)
                #expect(Array(spy.actions.dropFirst(priorActionCount)) == [expected, expected])

                let neighborX = Double(x0 - 1) / Double(scale)
                view.rightMouseDown(with: try mouse(.rightMouseDown, x: neighborX, y: bodyY))
                view.rightMouseUp(with: try mouse(.rightMouseUp, x: neighborX, y: bodyY))
                #expect(spy.mouseEventCalls.map(\.eventType) == [MOUSE_PRESS, MOUSE_RELEASE])
            } else if line == 4 {
                #expect(topHit == nil)
                #expect(codeHit == .head(.reviewRibbonAct(windowID: 1, gutterRevision: 7, kind: .deletion, unit: 14, sourceLine: 4, byteColumn: 7, screenRow: 1, screenColumn: column)))
            } else {
                #expect(topHit == nil && codeHit == nil)
            }
        }
    }

    // MARK: 1. Sequence of production frames: every drawable-copy-completed frame is nonblank
    // with occupied gutter/line-number columns.

    @Test("local-scroll and settle-offset frames each present nonblank content with gutter occupancy")
    @MainActor
    func scrollAndSettleSequenceIsNonblankWithGutter() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager) else {
            Issue.record("renderer unavailable"); return
        }

        let cols: UInt16 = 24, rowCount: UInt16 = 8
        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let width = Int((Float(cols) * cellW).rounded(.up)) + 16
        let height = Int((Float(rowCount) * cellH).rounded(.up)) + 8

        var frameState = FrameState(cols: cols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        frameState.gutterColors = GutterThemeColors()
        frameState.totalLineCount = UInt32(rowCount)
        let windowGutters: [UInt16: Wire.WindowGutter] = [1: gutter(windowId: 1, cols: cols, rows: rowCount)]

        let text = String(repeating: "M", count: Int(cols))
        let rows = (0..<Int(rowCount)).map { bandRow(rowId: UInt64($0), text: text, bg: Self.colorA) }
        let content = try windowWithGutter(windowId: 1, rows: rows)

        // base frame, precise local-scroll frame, settle-offset frame
        let offsets: [SIMD2<Float>] = [.zero, SIMD2<Float>(0, 6), SIMD2<Float>(0, 2.5)]
        let neutralColor = Self.expectedColor(Self.neutral)
        let gutterPixelWidth = Int((Float(4 + 1) * cellW).rounded(.up))

        for (index, offset) in offsets.enumerated() {
            waiter.reset()
            guard let texture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
                Issue.record("drawable texture allocation failed"); return
            }
            let drawable = ReadbackDrawable(texture: texture, drawableID: index + 1)

            let outcome = await waiter.awaitOutcome {
                renderer.render(
                    frameState: frameState, fontManager: fontManager,
                    windowContents: [1: content],
                    windowGutters: windowGutters,
                    drawableProvider: { drawable },
                    viewportSize: CGSize(width: width, height: height),
                    contentScale: 1, scrollOffset: offset,
                    presentationWindowId: 1, presentationInputSeq: UInt32(index + 1),
                    onPresented: { waiter.succeed($0) }
                )
            }
            guard case .presented = outcome else {
                Issue.record("frame \(index) did not present: \(outcome)"); continue
            }
            guard let image = await OffscreenReadback.read(texture: texture, queue: queue) else {
                Issue.record("readback failed for frame \(index)"); continue
            }

            // Content region (to the right of the gutter) must be non-blank:
            // the saturated band must clearly dominate over the neutral clear.
            let contentColor = Self.expectedColor(Self.colorA)
            let contentPixels = image.occupancy(
                x0: gutterPixelWidth + 2, y0: 1, x1: width - 1, y1: Int(cellH),
                differingFrom: neutralColor, thresholdSquared: 0.02
            )
            #expect(contentPixels > 0, "frame \(index) content region is blank")
            let classifiedContent = image.classifyAB(
                x0: gutterPixelWidth + 2, y0: 0, x1: width - 1, y1: Int(cellH),
                a: contentColor, b: neutralColor, ambiguousBand: 0.01
            )
            #expect(classifiedContent.a > 0, "frame \(index) content row has no saturated text pixels")

            // Gutter/line-number occupancy: glyph pixels must appear in the
            // gutter columns (digits painted over the background).
            let gutterOccupancy = image.occupancy(
                x0: 0, y0: 0, x1: gutterPixelWidth, y1: height,
                differingFrom: neutralColor, thresholdSquared: 0.02
            )
            #expect(gutterOccupancy > 0, "frame \(index) gutter has no line-number occupancy")
        }
    }

    @Test("the scrollbar overview marks the document's diagnostics while the thumb is hidden")
    @MainActor
    func scrollbarOverviewMarksDiagnostics() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager) else {
            Issue.record("renderer unavailable"); return
        }
        renderer.scrollIndicatorAlpha = 0

        let cols: UInt16 = 24, rowCount: UInt16 = 8
        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let width = Int((Float(cols) * cellW).rounded(.up))
        let height = Int((Float(rowCount) * cellH).rounded(.up))

        var frameState = FrameState(cols: cols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        frameState.totalLineCount = 100
        let plain = gutter(windowId: 1, cols: cols, rows: rowCount, lineNumberWidth: 0)
        // Lines far outside the windowed rows (50 to 57): the overview covers the whole document.
        let overviewGutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: rowCount, isActive: true, contentWidth: cols,
            cursorLine: 50, lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 1, entries: plain.entries,
            diagnosticOverview: Wire.DiagnosticOverview(revision: 3, marks: [
                .init(line: 0, severity: .error), .init(line: 90, severity: .warning),
            ])
        )

        let rows = (0..<Int(rowCount)).map { bandRow(rowId: UInt64($0), text: " ", bg: Self.neutral) }
        let rect = GUICellRect(row: 0, col: 0, width: cols, height: rowCount)
        let content = try windowWithGutter(
            windowId: 1,
            rows: rows,
            paneGeometry: GUIPaneGeometry(
                windowId: 1, totalRect: rect, contentRect: rect,
                textRect: GUICellRect(row: 0, col: 1, width: cols - 1, height: rowCount),
                gutterRect: GUICellRect(row: 0, col: 0, width: 1, height: rowCount),
                clipRect: rect,
                viewport: GUIViewportSummary(
                    top: 50, left: 0, rows: rowCount, cols: cols - 1,
                    totalLines: 100, visualRowOffset: 0, totalVisualRows: 100
                ),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 1),
                hitRegions: []
            )
        )
        guard let texture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
            Issue.record("drawable texture allocation failed"); return
        }
        let drawable = ReadbackDrawable(texture: texture)
        let outcome = await waiter.awaitOutcome {
            renderer.render(
                frameState: frameState, fontManager: fontManager,
                windowContents: [1: content], windowGutters: [1: overviewGutter], drawableProvider: { drawable },
                viewportSize: CGSize(width: width, height: height), contentScale: 1,
                scrollOffset: .zero, presentationWindowId: 1, presentationInputSeq: 100,
                onPresented: { waiter.succeed($0) }
            )
        }
        guard case .presented = outcome,
              let image = await OffscreenReadback.read(texture: texture, queue: queue) else {
            Issue.record("overview frame did not present"); return
        }

        let markX = width - 5
        let background = Self.expectedColor(Self.neutral)
        let errorInk = Self.expectedColor(frameState.gutterColors.errorFg)
        #expect(image.pixel(x: markX, y: 1).rgbDistanceSquared(to: errorInk) < 0.05, "no error mark at the top")
        // The track holds height / 2 marks; line 90 of 100 takes the mark 90% of the way down them.
        let markHeight = Int(EditorScrollTrack.overviewMarkHeight)
        let warningY = Int(0.9 * Double(height / markHeight)) * markHeight + markHeight / 2
        let warning = image.pixel(x: markX, y: warningY)
        #expect(warning.rgbDistanceSquared(to: background) > 0.01, "no warning mark at line 90 of 100")
        #expect(warning.rgbDistanceSquared(to: errorInk) > 0.05, "the warning mark took the error colour")
        #expect(image.pixel(x: markX, y: height / 2).rgbDistanceSquared(to: background) < 0.01,
                "a mark where the document has no diagnostic")
    }

    @Test("scrollbar track masks editor glyphs beneath the thumb overlay")
    @MainActor
    func scrollbarTrackMasksEditorContent() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager) else {
            Issue.record("renderer unavailable"); return
        }
        renderer.scrollIndicatorAlpha = 1

        let cols: UInt16 = 24, rowCount: UInt16 = 8
        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let width = Int((Float(cols) * cellW).rounded(.up))
        let height = Int((Float(rowCount) * cellH).rounded(.up)) + 8

        var frameState = FrameState(cols: cols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        frameState.totalLineCount = 100
        let windowGutters: [UInt16: Wire.WindowGutter] = [1: gutter(windowId: 1, cols: cols, rows: rowCount, lineNumberWidth: 0)]

        let text = String(repeating: "M", count: Int(cols))
        let rows = (0..<Int(rowCount)).map { bandRow(rowId: UInt64($0), text: text, bg: Self.colorA) }
        let rect = GUICellRect(row: 0, col: 0, width: cols, height: rowCount)
        let content = try windowWithGutter(
            windowId: 1,
            rows: rows,
            paneGeometry: GUIPaneGeometry(
                windowId: 1,
                totalRect: rect,
                contentRect: rect,
                textRect: GUICellRect(row: 0, col: 1, width: cols - 1, height: rowCount),
                gutterRect: GUICellRect(row: 0, col: 0, width: 1, height: rowCount),
                clipRect: rect,
                viewport: GUIViewportSummary(
                    top: 50, left: 0, rows: rowCount, cols: cols - 1,
                    totalLines: 100, visualRowOffset: 0, totalVisualRows: 100
                ),
                gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 1),
                hitRegions: []
            )
        )
        guard let texture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
            Issue.record("drawable texture allocation failed"); return
        }
        let drawable = ReadbackDrawable(texture: texture)
        let outcome = await waiter.awaitOutcome {
            renderer.render(
                frameState: frameState, fontManager: fontManager,
                windowContents: [1: content], windowGutters: windowGutters, drawableProvider: { drawable },
                viewportSize: CGSize(width: width, height: height), contentScale: 1,
                scrollOffset: .zero, presentationWindowId: 1, presentationInputSeq: 100,
                onPresented: { waiter.succeed($0) }
            )
        }
        guard case .presented = outcome,
              let image = await OffscreenReadback.read(texture: texture, queue: queue) else {
            Issue.record("scrollbar frame did not present"); return
        }

        let sampleY = 4
        let trackColor = Self.expectedColor(Self.neutral)
        let contentOccupancy = image.occupancy(
            x0: max(0, width - 32), y0: sampleY, x1: max(1, width - 12), y1: min(height, sampleY + Int(cellH)),
            differingFrom: trackColor, thresholdSquared: 0.02
        )
        #expect(contentOccupancy > 0, "content immediately beside the scrollbar track is blank")
        #expect(image.pixel(x: width - 5, y: sampleY).rgbDistanceSquared(to: trackColor) < 0.02,
                "editor content bled through the opaque scrollbar track")

        renderer.scrollIndicatorAlpha = 0.5
        waiter.reset()
        guard let fadedTexture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
            Issue.record("faded drawable texture allocation failed"); return
        }
        let fadedDrawable = ReadbackDrawable(texture: fadedTexture, drawableID: 2)
        let fadedOutcome = await waiter.awaitOutcome {
            renderer.render(
                frameState: frameState, fontManager: fontManager,
                windowContents: [1: content], windowGutters: windowGutters, drawableProvider: { fadedDrawable },
                viewportSize: CGSize(width: width, height: height), contentScale: 1,
                scrollOffset: .zero, presentationWindowId: 1, presentationInputSeq: 101,
                onPresented: { waiter.succeed($0) }
            )
        }
        guard case .presented = fadedOutcome,
              let fadedImage = await OffscreenReadback.read(texture: fadedTexture, queue: queue) else {
            Issue.record("faded scrollbar frame did not complete"); return
        }
        #expect(fadedImage.pixel(x: width - 5, y: sampleY)
            .rgbDistanceSquared(to: image.pixel(x: width - 5, y: sampleY)) > 0.001,
            "scrollbar track did not fade with the thumb")
    }

    // MARK: 2. Out-of-order A/B completion — pixels are wholly A or wholly B,
    // identity matches pixels, and a late older completion cannot promote.

    @Test("out-of-order A/B completion presents the winner wholly and never promotes the late older frame")
    @MainActor
    func outOfOrderABCompletionIsCoherent() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)

        let width = 64, height = 64
        let coordinator = QueuedCompletionCoordinator()
        var presentedDrawables: [Int] = []
        var factories = nativeTestFactories()
        factories.observeCompletion = { coordinator.observeCompletion($0, $1) }
        factories.present = { drawable in
            if let d = drawable as? ReadbackDrawable { presentedDrawables.append(d.drawableID) }
        }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager) else {
            Issue.record("renderer unavailable"); return
        }

        func emptyFrame(_ bg: UInt32) -> FrameState {
            var fs = FrameState(cols: 4, rows: 4)
            fs.defaultBg = bg
            return fs
        }
        guard let textureA = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height),
              let textureB = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
            Issue.record("drawable texture allocation failed"); return
        }
        let drawableA = ReadbackDrawable(texture: textureA, drawableID: 1) // older generation
        let drawableB = ReadbackDrawable(texture: textureB, drawableID: 2) // newer generation

        var presentedSnapshotA: CommittedEditorSnapshot?
        var presentedSnapshotB: CommittedEditorSnapshot?

        // Submit A (gen 1) then B (gen 2). GPU runs both; completions are queued.
        renderer.render(
            frameState: emptyFrame(Self.colorA), fontManager: fontManager,
            drawableProvider: { drawableA },
            viewportSize: CGSize(width: width, height: height), contentScale: 1,
            presentationInputSeq: 1,
            onPresented: { presentedSnapshotA = $0 }
        )
        renderer.render(
            frameState: emptyFrame(Self.colorB), fontManager: fontManager,
            drawableProvider: { drawableB },
            viewportSize: CGSize(width: width, height: height), contentScale: 1,
            presentationInputSeq: 2,
            onPresented: { presentedSnapshotB = $0 }
        )

        // Stage 1: both offscreen renders complete (order irrelevant). Flush both
        // to submit the presentation-copy blits.
        await coordinator.waitForPending(2)
        coordinator.flushFirst()
        coordinator.flushFirst()

        // Stage 2: both presentation copies complete. Promote the NEWER frame (B)
        // first, then deliver the older frame (A) late — it must be superseded.
        await coordinator.waitForPending(2)
        coordinator.flushLast() // serial command-queue completion order is A then B, so deliver B first
        coordinator.flushFirst()

        // B is the newer generation; regardless of copy completion order the
        // generation gate guarantees only B promotes and presents.
        #expect(presentedSnapshotB != nil, "newer frame B never presented")
        #expect(presentedSnapshotA == nil, "older frame A promoted after a newer generation completed")
        #expect(presentedDrawables == [2], "only the newer drawable B may present; got \(presentedDrawables)")

        // Identity ↔ pixels: the presented snapshot is B, and B's drawable is wholly B.
        #expect(presentedSnapshotB?.frameState.defaultBg == Self.colorB)
        guard let imageB = await OffscreenReadback.read(texture: textureB, queue: queue) else {
            Issue.record("readback failed for B"); return
        }
        let ab = imageB.classifyAB(x0: 0, y0: 0, x1: width, y1: height,
                                   a: Self.expectedColor(Self.colorA),
                                   b: Self.expectedColor(Self.colorB),
                                   ambiguousBand: 0.01)
        #expect(ab.b > 0, "winner drawable has no B pixels")
        #expect(ab.a == 0, "winner drawable contains A pixels — hybrid frame")

        // The superseded drawable A received its own clean blit (wholly A),
        // proving frames never blend into a hybrid surface even out of order.
        guard let imageA = await OffscreenReadback.read(texture: textureA, queue: queue) else {
            Issue.record("readback failed for A"); return
        }
        let abA = imageA.classifyAB(x0: 0, y0: 0, x1: width, y1: height,
                                    a: Self.expectedColor(Self.colorA),
                                    b: Self.expectedColor(Self.colorB),
                                    ambiguousBand: 0.01)
        #expect(abA.a > 0, "superseded drawable A has no A pixels")
        #expect(abA.b == 0, "superseded drawable A contains B pixels — hybrid frame")
    }

    // MARK: 3. Split panes — saturated colors stay inside each pane's clip
    // rectangle and pane row bands align vertically within one device pixel.

    @Test("split pane saturated colors stay within each pane clip and rows align within one device pixel")
    @MainActor
    func splitPanesClipAndAlign() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)

        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let leftCols: UInt16 = 16, rightCols: UInt16 = 16, rowCount: UInt16 = 6
        let totalCols = leftCols + rightCols
        let width = Int((Float(totalCols) * cellW).rounded(.up)) + 8
        let height = Int((Float(rowCount) * cellH).rounded(.up)) + 4
        let splitX = Int((Float(leftCols) * cellW).rounded())

        var frameState = FrameState(cols: totalCols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        frameState.totalLineCount = UInt32(rowCount)

        // Left pane window (id 1) at col 0; right pane window (id 2) at leftCols.
        let windowGutters: [UInt16: Wire.WindowGutter] = [
            1: Wire.WindowGutter(
                windowId: 1, contentRow: 0, contentCol: 0, contentHeight: rowCount,
                isActive: true, contentWidth: leftCols, cursorLine: 0,
                lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0, entries: []
            ),
            2: Wire.WindowGutter(
                windowId: 2, contentRow: 0, contentCol: leftCols, contentHeight: rowCount,
                isActive: false, contentWidth: rightCols, cursorLine: 0,
                lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0, entries: []
            )
        ]

        let leftText = String(repeating: "M", count: Int(leftCols))
        let rightText = String(repeating: "M", count: Int(rightCols))
        let leftRows = (0..<Int(rowCount)).map { bandRow(rowId: UInt64($0), text: leftText, bg: Self.colorA) }
        let rightRows = (0..<Int(rowCount)).map { bandRow(rowId: UInt64(100 + $0), text: rightText, bg: Self.colorB) }
        let leftContent = try windowWithGutter(windowId: 1, rows: leftRows)
        let rightContent = try windowWithGutter(windowId: 2, rows: rightRows)

        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager) else {
            Issue.record("renderer unavailable"); return
        }
        guard let texture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
            Issue.record("drawable texture allocation failed"); return
        }
        let drawable = ReadbackDrawable(texture: texture)

        let outcome = await waiter.awaitOutcome {
            renderer.render(
                frameState: frameState, fontManager: fontManager,
                windowContents: [1: leftContent, 2: rightContent],
                windowGutters: windowGutters,
                drawableProvider: { drawable },
                viewportSize: CGSize(width: width, height: height), contentScale: 1,
                onPresented: { waiter.succeed($0) }
            )
        }
        guard case .presented = outcome else { Issue.record("split frame did not present: \(outcome)"); return }
        guard let image = await OffscreenReadback.read(texture: texture, queue: queue) else {
            Issue.record("readback failed"); return
        }

        let a = Self.expectedColor(Self.colorA)
        let b = Self.expectedColor(Self.colorB)
        let yMid = Int(cellH / 2)

        // Color A must be confined to the left of the split; B to the right.
        let paneBottom = Int(Float(rowCount) * cellH)
        let leftA = image.matching(x0: 1, y0: 0, x1: splitX - 2, y1: paneBottom, reference: a, thresholdSquared: 0.02)
        let leftB = image.matching(x0: 1, y0: 0, x1: splitX - 2, y1: paneBottom, reference: b, thresholdSquared: 0.02)
        #expect(leftA > 0, "left pane has no A pixels")
        #expect(leftB == 0, "B color leaked into the left pane clip rect")
        let rightB = image.matching(x0: splitX + 2, y0: 0, x1: width - 1, y1: paneBottom, reference: b, thresholdSquared: 0.02)
        let rightA = image.matching(x0: splitX + 2, y0: 0, x1: width - 1, y1: paneBottom, reference: a, thresholdSquared: 0.02)
        #expect(rightB > 0, "right pane has no B pixels")
        #expect(rightA == 0, "A color leaked into the right pane clip rect")

        // Row-band top edges must align vertically across panes within 1 device px.
        func firstBandTop(x0: Int, x1: Int, reference: PixelColor) -> Int? {
            var y = 0
            while y < height {
                if image.matching(x0: x0, y0: y, x1: x1, y1: y + 1, reference: reference, thresholdSquared: 0.02) > 0 {
                    return y
                }
                y += 1
            }
            return nil
        }
        let leftTop = firstBandTop(x0: 1, x1: splitX - 2, reference: a)
        let rightTop = firstBandTop(x0: splitX + 2, x1: width - 1, reference: b)
        _ = yMid
        if let lt = leftTop, let rt = rightTop {
            #expect(abs(lt - rt) <= 1, "pane row bands misaligned: left top \(lt) vs right top \(rt)")
        } else {
            Issue.record("could not locate a row band in one of the panes (left: \(String(describing: leftTop)), right: \(String(describing: rightTop)))")
        }
    }

    // MARK: 4. Cursor blink toggles only the cursor ROI.

    @Test("cursor blink toggles only the cursor region of interest")
    @MainActor
    func cursorBlinkTogglesOnlyCursorROI() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)

        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let cols: UInt16 = 20, rowCount: UInt16 = 6
        let width = Int((Float(cols) * cellW).rounded(.up)) + 8
        let height = Int((Float(rowCount) * cellH).rounded(.up)) + 4

        var frameState = FrameState(cols: cols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        frameState.totalLineCount = UInt32(rowCount)
        var metadata = EditorSnapshotMetadata()
        metadata.cursorShape = .block
        let windowGutters: [UInt16: Wire.WindowGutter] = [1: Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: rowCount,
            isActive: true, contentWidth: cols, cursorLine: 2,
            lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0, entries: []
        )]
        let text = String(repeating: " ", count: Int(cols))
        let rows = (0..<Int(rowCount)).map { bandRow(rowId: UInt64($0), text: text, bg: Self.neutral) }
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorVisible: true, cursorRow: 2, cursorCol: 3,
            cursorShape: .block, rows: rows, selection: nil, searchMatches: [],
            diagnosticUnderlines: [], documentHighlights: []
        )

        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager) else {
            Issue.record("renderer unavailable"); return
        }

        func renderFrame(cursorVisible: Bool, seq: UInt32) async -> ReadbackImage? {
            waiter.reset()
            guard let texture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else { return nil }
            let drawable = ReadbackDrawable(texture: texture, drawableID: Int(seq))
            let outcome = await waiter.awaitOutcome {
                renderer.render(
                    frameState: frameState, fontManager: fontManager,
                    cursorBlinkVisible: cursorVisible, windowContents: [1: content],
                    windowGutters: windowGutters, metadata: metadata,
                    drawableProvider: { drawable },
                    viewportSize: CGSize(width: width, height: height), contentScale: 1,
                    presentationWindowId: 1, presentationInputSeq: seq,
                    onPresented: { waiter.succeed($0) }
                )
            }
            guard case .presented = outcome else {
                Issue.record("cursor frame (visible=\(cursorVisible)) did not present: \(outcome)")
                return nil
            }
            return await OffscreenReadback.read(texture: texture, queue: queue)
        }

        guard let onImage = await renderFrame(cursorVisible: true, seq: 1),
              let offImage = await renderFrame(cursorVisible: false, seq: 2) else { return }

        // Cursor ROI around (row 2, col 3).
        let roiX0 = Int((Float(3) * cellW).rounded()) - 1
        let roiX1 = Int((Float(4) * cellW).rounded()) + 1
        let roiY0 = Int((Float(2) * cellH).rounded()) - 1
        let roiY1 = Int((Float(3) * cellH).rounded()) + 1

        // Inside the ROI, the two frames must differ (cursor drawn vs not).
        var roiDiffers = false
        var y = max(0, roiY0)
        while y < min(height, roiY1) && !roiDiffers {
            var x = max(0, roiX0)
            while x < min(width, roiX1) {
                if onImage.pixel(x: x, y: y).rgbDistanceSquared(to: offImage.pixel(x: x, y: y)) > 0.01 {
                    roiDiffers = true; break
                }
                x += 1
            }
            y += 1
        }
        #expect(roiDiffers, "cursor ROI did not change between blink-on and blink-off frames")

        // Outside the ROI, the two frames must be identical (blink is local).
        var outsideDiffCount = 0
        y = 0
        while y < height {
            var x = 0
            while x < width {
                let inRoi = x >= roiX0 && x < roiX1 && y >= roiY0 && y < roiY1
                if !inRoi {
                    if onImage.pixel(x: x, y: y).rgbDistanceSquared(to: offImage.pixel(x: x, y: y)) > 0.01 {
                        outsideDiffCount += 1
                    }
                }
                x += 1
            }
            y += 1
        }
        #expect(outsideDiffCount == 0, "blink changed \(outsideDiffCount) pixels outside the cursor ROI")
    }

    @Test("accessibility ranges paint selection quads through the production frame path")
    @MainActor
    func accessibilityRangesPaintSelection() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)
        let cellW = Float(fontManager.cellWidth)
        let cellH = Float(fontManager.cellHeight)
        let cols: UInt16 = 12, rowCount: UInt16 = 3
        let width = Int((Float(cols) * cellW).rounded(.up)) + 8
        let height = Int((Float(rowCount) * cellH).rounded(.up)) + 4

        var frameState = FrameState(cols: cols, rows: rowCount)
        frameState.defaultBg = Self.neutral
        frameState.totalLineCount = UInt32(rowCount)
        let themeColors = ThemeColors()
        themeColors.selectionBgSIMD = SIMD3<Float>(Float(0xE0) / 255, Float(0x10) / 255, Float(0x10) / 255)
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: rowCount,
            isActive: true, contentWidth: cols, cursorLine: 0,
            lineNumberStyle: .absolute, lineNumberWidth: 0, signColWidth: 0, entries: []
        )
        let pane = GUICellRect(row: 0, col: 0, width: cols, height: rowCount)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: pane, contentRect: pane, textRect: pane,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: rowCount), clipRect: pane,
            viewport: GUIViewportSummary(top: 0, left: 0, rows: rowCount, cols: cols, totalLines: UInt32(rowCount), visualRowOffset: 0, totalVisualRows: UInt32(rowCount)),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0),
            hitRegions: []
        )
        let text = String(repeating: " ", count: Int(cols))
        let rows = (0..<Int(rowCount)).map { bandRow(rowId: UInt64($0), text: text, bg: Self.neutral) }

        let waiter = PresentationWaiter()
        var factories = nativeTestFactories()
        factories.reportFailure = { waiter.fail($0) }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager) else {
            Issue.record("renderer unavailable"); return
        }

        func renderFrame(selection: GUISelectionOverlay?, seq: UInt32) async throws -> ReadbackImage? {
            // Unsorted on purpose: the renderer must still find each row's range.
            let content = try GUIWindowContent(
                windowId: 1, fullRefresh: true, cursorVisible: false, cursorRow: 0, cursorCol: 0,
                cursorShape: .block, rows: rows, selection: selection, searchMatches: [],
                diagnosticUnderlines: [], documentHighlights: [], paneGeometry: geometry,
                accessibilitySelectionRanges: [
                    GUIAccessibilityRange(row: 2, startUTF16: 7, endUTF16: 11),
                    GUIAccessibilityRange(row: 0, startUTF16: 2, endUTF16: 6),
                ]
            )
            waiter.reset()
            guard let texture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else { return nil }
            let drawable = ReadbackDrawable(texture: texture, drawableID: Int(seq))
            let outcome = await waiter.awaitOutcome {
                renderer.render(
                    frameState: frameState, fontManager: fontManager, windowContents: [1: content],
                    windowGutters: [1: gutter], themeColors: themeColors,
                    drawableProvider: { drawable },
                    viewportSize: CGSize(width: width, height: height), contentScale: 1,
                    presentationWindowId: 1, presentationInputSeq: seq,
                    onPresented: { waiter.succeed($0) }
                )
            }
            guard case .presented = outcome else {
                Issue.record("selection frame \(seq) did not present: \(outcome)")
                return nil
            }
            return await OffscreenReadback.read(texture: texture, queue: queue)
        }

        func cell(_ image: ReadbackImage, col: Float, row: Float) -> PixelColor {
            image.pixel(x: Int((col + 0.5) * cellW), y: Int((row + 0.5) * cellH))
        }
        let selected = Self.expectedColor(Self.colorA)
        let neutral = Self.expectedColor(Self.neutral)

        // A nil selection with non-empty ranges paints exactly the ranged cells.
        guard let ranged = try await renderFrame(selection: nil, seq: 1) else { return }
        #expect(cell(ranged, col: 4, row: 0).rgbDistanceSquared(to: selected) < 0.02, "row 0 range did not paint")
        #expect(cell(ranged, col: 9, row: 2).rgbDistanceSquared(to: selected) < 0.02, "row 2 range did not paint")
        #expect(cell(ranged, col: 0, row: 0).rgbDistanceSquared(to: neutral) < 0.02, "row 0 painted before its range")
        #expect(cell(ranged, col: 9, row: 0).rgbDistanceSquared(to: neutral) < 0.02, "row 0 painted after its range")
        #expect(cell(ranged, col: 4, row: 1).rgbDistanceSquared(to: neutral) < 0.02, "a row without ranges painted")

        // Linewise selections paint whole rows through the cell pass and ignore the ranges.
        let line = GUISelectionOverlay(type: .line, startRow: 1, startCol: 0, endRow: 1, endCol: 0)
        guard let linewise = try await renderFrame(selection: line, seq: 2) else { return }
        #expect(cell(linewise, col: 4, row: 1).rgbDistanceSquared(to: selected) < 0.02, "linewise row did not paint")
        #expect(cell(linewise, col: 4, row: 0).rgbDistanceSquared(to: neutral) < 0.02, "linewise frame painted an accessibility range")
    }

    // MARK: 5. Failure preservation + recovery — a nil drawable preserves the
    // last good presented pixels and snapshot; a later valid frame recovers.

    @Test("nil drawable preserves last good pixels and snapshot, then a valid frame recovers")
    @MainActor
    func nilDrawablePreservesThenRecovers() async throws {
        guard let (device, queue) = requireDevice() else { return }
        let fontManager = FontManager(name: "Menlo", size: 13, scale: 1)

        let width = 64, height = 64
        // A single renderer preserves last-good state across frames; its
        // reportFailure is routed through a mutable sink the test retargets.
        final class FailureSink { var handler: (@MainActor (NativePresentationFailure) -> Void)? }
        let sink = FailureSink()
        var factories = nativeTestFactories()
        factories.reportFailure = { failure in sink.handler?(failure) }
        guard let renderer = makeRenderer(factories: factories, fontManager: fontManager) else {
            Issue.record("renderer unavailable"); return
        }

        func emptyFrame(_ bg: UInt32) -> FrameState {
            var fs = FrameState(cols: 4, rows: 4); fs.defaultBg = bg; return fs
        }

        // Frame 1: good frame (color A). Await onPresented, read pixels A.
        guard let goodTexture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
            Issue.record("texture alloc failed"); return
        }
        let goodDrawable = ReadbackDrawable(texture: goodTexture, drawableID: 1)
        let goodWaiter = PresentationWaiter()
        sink.handler = { goodWaiter.fail($0) }
        let goodOutcome = await goodWaiter.awaitOutcome {
            renderer.render(
                frameState: emptyFrame(Self.colorA), fontManager: fontManager,
                drawableProvider: { goodDrawable },
                viewportSize: CGSize(width: width, height: height), contentScale: 1,
                presentationInputSeq: 1,
                onPresented: { goodWaiter.succeed($0) }
            )
        }
        guard case .presented(let goodSnapshot) = goodOutcome else {
            Issue.record("good frame did not present: \(goodOutcome)"); return
        }
        #expect(goodSnapshot.frameState.defaultBg == Self.colorA)
        let goodGeneration = renderer.lastCompletedPresentationGeneration
        #expect(goodGeneration > 0)
        guard let goodImage = await OffscreenReadback.read(texture: goodTexture, queue: queue) else {
            Issue.record("readback failed for good frame"); return
        }
        #expect(goodImage.pixel(x: width / 2, y: height / 2)
            .rgbDistanceSquared(to: Self.expectedColor(Self.colorA)) < 0.02)

        // Frame 2: nil drawable at acquisition time. The offscreen render still
        // runs; the drawable is nil so presentation is refused. Must NOT promote
        // and must NOT present onto the good drawable.
        let failWaiter = PresentationWaiter()
        sink.handler = { failWaiter.fail($0) }
        let failOutcome = await failWaiter.awaitOutcome {
            renderer.render(
                frameState: emptyFrame(Self.colorB), fontManager: fontManager,
                drawableProvider: { nil },
                viewportSize: CGSize(width: width, height: height), contentScale: 1,
                presentationInputSeq: 2,
                onPresented: { failWaiter.succeed($0) }
            )
        }
        guard case .failed(let failure) = failOutcome else {
            Issue.record("nil-drawable frame unexpectedly presented: \(failOutcome)"); return
        }
        #expect(failure.phase == .drawable)
        // Generation must be unchanged — the good frame is still the last good one.
        #expect(renderer.lastCompletedPresentationGeneration == goodGeneration,
                "failed frame promoted its generation")
        // The good drawable's pixels are untouched by the failed frame.
        guard let preservedImage = await OffscreenReadback.read(texture: goodTexture, queue: queue) else {
            Issue.record("readback failed for preserved frame"); return
        }
        #expect(preservedImage.pixel(x: width / 2, y: height / 2)
            .rgbDistanceSquared(to: Self.expectedColor(Self.colorA)) < 0.02,
            "failed frame corrupted the last good presented pixels")

        // Frame 3: valid recovery frame (color B) onto a fresh drawable.
        guard let recoveryTexture = OffscreenReadback.makeDrawableTexture(device: device, width: width, height: height) else {
            Issue.record("texture alloc failed"); return
        }
        let recoveryDrawable = ReadbackDrawable(texture: recoveryTexture, drawableID: 3)
        let recoveryWaiter = PresentationWaiter()
        sink.handler = { recoveryWaiter.fail($0) }
        let recoveryOutcome = await recoveryWaiter.awaitOutcome {
            renderer.render(
                frameState: emptyFrame(Self.colorB), fontManager: fontManager,
                drawableProvider: { recoveryDrawable },
                viewportSize: CGSize(width: width, height: height), contentScale: 1,
                presentationInputSeq: 3,
                onPresented: { recoveryWaiter.succeed($0) }
            )
        }
        guard case .presented(let recoverySnapshot) = recoveryOutcome else {
            Issue.record("recovery frame did not present: \(recoveryOutcome)"); return
        }
        #expect(recoverySnapshot.frameState.defaultBg == Self.colorB)
        #expect(renderer.lastCompletedPresentationGeneration > goodGeneration)
        guard let recoveryImage = await OffscreenReadback.read(texture: recoveryTexture, queue: queue) else {
            Issue.record("readback failed for recovery frame"); return
        }
        #expect(recoveryImage.pixel(x: width / 2, y: height / 2)
            .rgbDistanceSquared(to: Self.expectedColor(Self.colorB)) < 0.02,
            "recovery frame did not present the new content")
    }
}
