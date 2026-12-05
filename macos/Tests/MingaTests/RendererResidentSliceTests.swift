import MingaProtocol
import Testing

@Suite("Renderer resident row slicing")
struct RendererResidentSliceTests {
    @Test("resident gutter resolves retained suffix rows by final row-store index")
    func residentGutterUsesFinalRowStoreIndex() throws {
        let entries = try #require(Wire.GutterEntries.resident(
            contentEpoch: 8,
            lineCount: 100_000,
            overrides: [Wire.GutterEntry(
                bufLine: 42, displayType: .foldOpen, signType: .gitModified
            )]
        ))

        let retainedSuffixRow = GUIVisualRow(
            kind: .normal, rowId: 42, bufLine: 41,
            contentHash: 42, text: "retained suffix", spans: []
        )
        let finalRowStoreIndex = 42
        let gutter = try #require(entries.entry(rowIndex: finalRowStoreIndex))
        #expect(entries.count == 100_000)
        #expect(retainedSuffixRow.bufLine == 41)
        #expect(gutter.bufLine == 42)
        #expect(gutter.displayType == .foldOpen)
        #expect(gutter.signType == .gitModified)
        #expect(entries.entry(rowIndex: 99_999)?.signType == Wire.GutterSignType.none)
    }

    @Test("wrapped EOF projects one absolute origin for text, overlays, gutter, and accessibility", arguments: [false, true])
    func wrappedEOFProjection(earlierSourceLine: Bool) throws {
        let fixture = earlierSourceLine
            ? WrappedScrollFixture(groups: [4, 1, 1], fittedRows: 4)
            : WrappedScrollFixture()
        let top: UInt32 = earlierSourceLine ? 0 : 2
        let continuation: UInt16 = earlierSourceLine ? 2 : 1
        let content = try fixture.content(top: top, continuation: continuation)
        let geometry = try #require(content.paneGeometry)
        let anchor = fixture.rows.count - Int(fixture.fittedRows)
        let rank = UInt32(anchor)
        let count = UInt32(fixture.rows.count)
        let update = GUIResidentSemanticsUpdate(
            version: 1, mode: 0, windowId: 1, contentEpoch: 8, baseRevision: 0, revision: 1, targetRowRevision: 1,
            rowCount: count, firstRowId: 1, lastRowId: UInt64(count),
            cursor: GUIResidentCursor(eligible: true, row: rank, col: 0),
            cursorline: GUIResidentCursorline(row: rank, bg: 0x223344),
            selection: GUIResidentSelection(type: .char, startRow: rank, startCol: 0, endRow: rank + 1, endCol: 1),
            tabWidth: 2, activeGuideCol: 0, guideCols: [0], rowSplices: [],
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: count, runs: [
                GUIResidentGuideRun(start: 0, end: count, level: 2)
            ])],
            diagnostics: .replace([GUIResidentDiagnostic(
                startRow: rank, startCol: 0, endRow: rank, endCol: 1, severity: .error
            )]),
            annotations: .replace([GUIResidentAnnotation(
                row: count - 1, kind: .inlineText, fg: 0, bg: 0, text: "last"
            )])
        )
        let semantics = try ResidentSemanticStore().applying(update, content: content)
        let entries = try #require(Wire.GutterEntries.resident(
            contentEpoch: 8, lineCount: 3,
            overrides: [Wire.GutterEntry(bufLine: 2, displayType: .normal, signType: .gitAdded)]
        ))
        let gutter = Wire.WindowGutter(
            windowId: 1, contentRow: 0, contentCol: 0, contentHeight: fixture.fittedRows,
            isActive: true, contentWidth: 80, cursorLine: top, lineNumberStyle: .absolute,
            lineNumberWidth: 1, signColWidth: 0, entries: entries
        )
        let surface = PresentedWindowSurface(
            content: content, residentSemantics: semantics, gutter: .present(gutter),
            paneGeometry: geometry, indentGuides: nil
        )
        let prepared = ResidentRenderPreparation.prepare(
            content: content, fallbackVisibleRows: Int(fixture.fittedRows), overscanRows: 0
        )
        let presented = PreparedPresentedSurface(surface: surface, prepared: prepared)
        let ax = EditorAccessibilityProjection.build(
            surface: surface, connectionID: 1, isActivePane: true, localTransform: nil, cellWidth: 8, cellHeight: 20
        )

        #expect(content.wrappedResidentAnchor == anchor)
        #expect(surface.visibleRanks == anchor..<fixture.rows.count)
        #expect(prepared.visibleRanks == surface.visibleRanks)
        #expect(prepared.commands.map(\.rowIndex) == (anchor..<fixture.rows.count).map { UInt32($0) })
        #expect(prepared.commands.first?.presentationRow == 0)
        #expect(prepared.commands.first?.row.rowType == .wrapContinuation)
        #expect(surface.gutterEntry(atRowIndex: anchor) == nil)
        if earlierSourceLine {
            #expect(surface.gutterEntry(atRowIndex: anchor + 3)?.signType == .gitAdded)
        }
        #expect(presented.residentSemanticSlice?.cursor?.row == rank)
        #expect(presented.residentSemanticSlice?.cursorline?.row == rank)
        #expect(presented.residentSemanticRows.first?.presentationRow == 0)
        #expect(presented.residentSemanticRows.first?.guideLevel == 2)
        #expect(presented.residentSemanticRows.first?.diagnostics.first?.severity == .error)
        #expect(presented.residentSemanticRows.last?.annotations.map(\.text) == ["last"])
        #expect(CoreTextMetalRenderer.projectedSelection(
            semantics.selection, hiddenRows: .empty, visibleStart: anchor, visibleRows: Int(fixture.fittedRows)
        )?.startRow == 0)
        #expect(ax.value == (earlierSourceLine ? "row 3row 4\nrow 5\nrow 6" : "row 6row 7row 8"))
        #expect(ax.rows.map(\.absoluteRow) == Array(prepared.visibleRanks))
        #expect(ax.hasSelection)
    }

    @Test("fixed viewport visits the same rows for 5,000 and 65,536 row documents")
    func boundedVisitedRows() throws {
        let small = try content(rowCount: 5_000, visibleStart: 2_000, visibleRows: 40)
        let large = try content(rowCount: 65_536, visibleStart: 2_000, visibleRows: 40)

        let smallSlice = RendererSignposts.visibleSlice(for: small, fallbackVisibleRows: 40)
        let largeSlice = RendererSignposts.visibleSlice(for: large, fallbackVisibleRows: 40)

        #expect(smallSlice.rows.count == 44)
        #expect(largeSlice.rows.count == 44)
        #expect(smallSlice.counters.rowsVisited == largeSlice.counters.rowsVisited)
        #expect(smallSlice.counters.chunksTouched <= 2)
        #expect(largeSlice.counters.chunksTouched <= 2)
        #expect(smallSlice.rows.first?.bufLine == 1_998)
        #expect(largeSlice.rows.last?.bufLine == 2_041)
    }

    @Test("content, gutters, and atlas demand stay bounded to one identical range")
    func boundedCompletePreparation() throws {
        let small = try content(rowCount: 5_000, visibleStart: 2_000, visibleRows: 40, visualOffset: 3)
        let large = try content(rowCount: 65_536, visibleStart: 2_000, visibleRows: 40, visualOffset: 3)
        let entries = (0..<65_536).map {
            Wire.GutterEntry(bufLine: UInt32($0), displayType: .normal, signType: $0.isMultiple(of: 7) ? .gitAdded : .none)
        }
        let smallGutter = gutter(entries: Array(entries.prefix(5_000)))
        let largeGutter = gutter(entries: entries)
        let smallSlice = RendererSignposts.visibleSlice(for: small, fallbackVisibleRows: 40)
        let largeSlice = RendererSignposts.visibleSlice(for: large, fallbackVisibleRows: 40)

        #expect(smallSlice.visibleRanks == 2_001..<2_045)
        #expect(largeSlice.visibleRanks == smallSlice.visibleRanks)
        #expect(RendererSignposts.gutterRange(for: smallGutter, slice: smallSlice) == smallSlice.visibleRanks)
        #expect(RendererSignposts.gutterRange(for: largeGutter, slice: largeSlice) == largeSlice.visibleRanks)
        #expect(large.cursorRow == 0)
        #expect(large.selection?.startRow == 0)
        #expect(large.lineAnnotations[0].row == 0)

        let smallFrame = FrameState(cols: 80, rows: 40)
        let largeFrame = FrameState(cols: 80, rows: 40)
        let smallDemand = CoreTextMetalRenderer.atlasSlotDemand(frameState: smallFrame, windowContents: [1: small], gutters: [1: smallGutter], visibleSlices: [1: smallSlice])
        let largeDemand = CoreTextMetalRenderer.atlasSlotDemand(frameState: largeFrame, windowContents: [1: large], gutters: [1: largeGutter], visibleSlices: [1: largeSlice])
        #expect(smallDemand == largeDemand)
        #expect(largeDemand < 200)

        let prepared = ResidentRenderPreparation.prepare(
            content: large, fallbackVisibleRows: 40,
            overscanRows: RendererSignposts.configuredOverscanRows,
            scrollLeft: 0, viewportCols: 80
        )
        let nativeDemand = try NativeRenderDemand.checked(
            textureWidth: 640, slotHeight: 20, atlasSlots: largeDemand,
            lineInstances: prepared.commands.count, lineStride: MemoryLayout<LineGPU>.stride,
            quadInstances: largeDemand * 4, quadStride: MemoryLayout<QuadGPU>.stride,
            quadBufferCount: 3, policy: .default,
            deviceTextureWidth: 16_384, deviceTextureHeight: 16_384,
            deviceMaxBufferLength: 1_073_741_824
        )
        #expect(prepared.commands.count == 44)
        #expect(nativeDemand.atlasSlots == largeDemand)
        #expect(nativeDemand.textureHeight < 16_384)
        #expect(nativeDemand.aggregateDrawBufferBytes < FrameResourcePolicy.NativeRendererLimits.default.aggregateDrawBufferBytes)
    }

    @Test("idle and overlay-only frames report zero reset and reference work")
    func perFrameOperationCounters() throws {
        let resident = try content(rowCount: 65_536, visibleStart: 2_000, visibleRows: 40)
        var identities: [UInt16: ObjectIdentifier] = [:]
        let first = RendererSignposts.operationCounters(for: resident, lastContentIdentities: &identities)
        let idle = RendererSignposts.operationCounters(for: resident, lastContentIdentities: &identities)
        #expect(first.fullResets == 1)
        #expect(idle.fullResets == 0)
        #expect(idle.idsResolved == 0)

        let overlay = GUIWindowOverlayDelta(windowId: 1, contentEpoch: 8, cursorVisible: true,
            cursorRow: 3, cursorCol: 4, cursorShape: .beam, cursorline: nil)
        let updated = try #require(resident.applyingOverlayDelta(overlay))
        let overlayWork = RendererSignposts.operationCounters(for: updated, lastContentIdentities: &identities)
        #expect(overlayWork == ResidentRowStoreCounters())
        #expect(updated.rowStore.count == 65_536)
        #expect(updated.rowStore.counters == resident.rowStore.counters)

        let rowsDelta = GUIWindowRowsDelta(windowId: 1, contentEpoch: 8, cursorVisible: true,
            cursorRow: 3, cursorCol: 4, cursorShape: .beam, scrollLeft: 0,
            rows: [.reference(rowId: 2_004, contentHash: 2_004),
                   .reference(rowId: 2_005, contentHash: 2_005)],
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            lineAnnotations: [], paneGeometry: nil, cursorline: nil)
        let rowsUpdated = try updated.applyingRowsDeltaChecked(rowsDelta).get()
        let rowWork = RendererSignposts.operationCounters(for: rowsUpdated, lastContentIdentities: &identities)
        let rowsIdle = RendererSignposts.operationCounters(for: rowsUpdated, lastContentIdentities: &identities)
        #expect(rowWork.idsResolved == 4)
        #expect(rowsIdle.idsResolved == 0)
        #expect(rowsIdle.fullResets == 0)
    }

    @Test("ordinary edit and visible preparation satisfy the deterministic native gate")
    func deterministicComplexityGate() throws {
        let visibleRows = 40
        for rowCount in [5_000, 65_536] {
            let content = try content(rowCount: rowCount, visibleStart: 2_000, visibleRows: visibleRows)
            let replacement = GUIVisualRow(
                kind: .normal, rowId: 2_001, bufLine: 2_000,
                contentHash: 999_001, text: "edited", spans: []
            )
            let delta = GUIWindowRowsDelta(
                windowId: 1, contentEpoch: 8, cursorVisible: true,
                cursorRow: 0, cursorCol: 0, cursorShape: .block, scrollLeft: 0,
                baseRowCount: UInt32(rowCount), resultRowCount: UInt32(rowCount),
                rowSplices: [GUIWindowRowSplice(startIndex: 2_000, deleteCount: 1,
                    insertEntries: [.full(replacement)])],
                selection: content.selection, searchMatches: content.searchMatches,
                diagnosticUnderlines: content.diagnosticUnderlines,
                documentHighlights: content.documentHighlights,
                lineAnnotations: content.lineAnnotations, paneGeometry: content.paneGeometry,
                cursorline: content.cursorline, scrollPresentation: content.scrollPresentation
            )
            let updated = try content.applyingRowsDeltaChecked(delta).get()
            let slice = RendererSignposts.visibleSlice(for: updated, fallbackVisibleRows: visibleRows)
            var metrics = FrameMetrics()
            RendererSignposts.recordVisibleSlice(slice, in: &metrics)
            RendererSignposts.recordOperation(updated.rowStoreOperationCounters, in: &metrics)
            metrics.decorationsVisited = RendererSignposts.decorationCount(for: updated)

            let measurement = RendererComplexityMeasurement(
                fullResets: metrics.residentFullResets,
                chunksTouched: metrics.residentChunksTouched,
                editorRowsVisited: metrics.editorRowsVisited,
                visibleRows: visibleRows,
                overscanRows: RendererSignposts.configuredOverscanRows * 2,
                decorationsVisited: metrics.decorationsVisited
            )
            #expect(RendererComplexityGate.failures(measurement).isEmpty)
            #expect(metrics.editorRowsVisited == visibleRows + RendererSignposts.configuredOverscanRows * 2)
            #expect(metrics.decorationsVisited == 2)
            #expect(metrics.residentRowsVisited != metrics.editorRowsVisited)
        }
    }

    @Test("shared CoreText preparation clips text and spans with bounded gutter commands")
    func sharedCommandPreparationParity() throws {
        let resident = try content(rowCount: 65_536, visibleStart: 2_000, visibleRows: 40)
        let prepared = ResidentRenderPreparation.prepare(
            content: resident, fallbackVisibleRows: 40, overscanRows: 2,
            scrollLeft: 2, viewportCols: 4
        )

        #expect(prepared.commands.count == 44)
        #expect(prepared.commands.count == prepared.rows.count)
        #expect(prepared.commands.first?.presentationRow == -2)
        #expect(prepared.commands.first?.gutterBufferLine == prepared.rows.first?.bufLine)
        #expect(prepared.commands.allSatisfy { $0.row.text.count <= 4 })
        #expect(prepared.counters.chunksTouched <= 2)
        #expect(prepared.decorationsVisited == 2)

        let styled = GUIVisualRow(
            kind: .normal, rowId: 1, bufLine: 7, contentHash: 9,
            text: "abcdef", spans: [GUIHighlightSpan(
                startCol: 1, endCol: 5, fg: 1, bg: 2,
                attrs: 0, fontWeight: 0, fontId: 0
            )]
        )
        let clipped = ResidentRenderPreparation.clip(row: styled, scrollLeft: 2, viewportCols: 3)
        #expect(clipped.text == "cde")
        #expect(clipped.spans.first?.startCol == 0)
        #expect(clipped.spans.first?.endCol == 3)
    }

    @Test("shared preparation feeds atlas demand and row counters once")
    func sharedPreparationCounterParity() throws {
        let resident = try content(rowCount: 65_536, visibleStart: 2_000, visibleRows: 40)
        let prepared = ResidentRenderPreparation.prepare(
            content: resident, fallbackVisibleRows: 40, overscanRows: RendererSignposts.configuredOverscanRows,
            scrollLeft: 0, viewportCols: 80
        )
        var metrics = FrameMetrics()
        RendererSignposts.recordVisibleSlice(RendererSignposts.rowSlice(for: prepared), in: &metrics)

        let frame = FrameState(cols: 80, rows: 40)
        let gutters = [UInt16(1): gutter(entries: [])]
        let demand = CoreTextMetalRenderer.atlasSlotDemand(
            frameState: frame, windowContents: [1: resident], gutters: gutters, preparedRows: [1: prepared]
        )

        #expect(prepared.rows.count == 44)
        #expect(metrics.editorRowsVisited == prepared.counters.rowsVisited)
        #expect(metrics.editorRowsVisited == 44)
        #expect(demand > prepared.rows.count)
    }

    @Test("failure seams reject an extra reset, chunk, or full-row scan")
    func deterministicComplexityFailureSeams() throws {
        let boundary = RendererComplexityMeasurement(
            fullResets: 0, chunksTouched: 4, editorRowsVisited: 44,
            visibleRows: 40, overscanRows: 4, decorationsVisited: 10_000
        )
        #expect(RendererComplexityGate.failures(boundary).isEmpty)
        #expect(!RendererComplexityGate.failures(RendererComplexityMeasurement(
            fullResets: 1, chunksTouched: 4, editorRowsVisited: 44,
            visibleRows: 40, overscanRows: 4, decorationsVisited: 0)).isEmpty)
        #expect(!RendererComplexityGate.failures(RendererComplexityMeasurement(
            fullResets: 0, chunksTouched: 5, editorRowsVisited: 44,
            visibleRows: 40, overscanRows: 4, decorationsVisited: 0)).isEmpty)
        #expect(!RendererComplexityGate.failures(RendererComplexityMeasurement(
            fullResets: 0, chunksTouched: 4, editorRowsVisited: 65_536,
            visibleRows: 40, overscanRows: 4, decorationsVisited: 0)).isEmpty)
    }

    @Test("far-down resident viewport keeps cursor, selection, and annotation rows viewport-local")
    func viewportLocalOverlayCoordinates() throws {
        let resident = try content(rowCount: 65_536, visibleStart: 50_000, visibleRows: 40, visualOffset: 3)
        let slice = RendererSignposts.visibleSlice(for: resident, fallbackVisibleRows: 40)
        #expect(slice.originRank == 50_003)

        let gutters = [UInt16(1): gutter(entries: [])]
        let cursor = try #require(CoreTextMetalRenderer.resolveCursor(
            windowContents: [1: resident],
            gutters: gutters,
            cellW: 8,
            displayCellH: 20,
            scale: 1,
            gutterLeftMarginPx: 0,
            gutterPaddingPx: 0
        ))
        #expect(cursor.y == 0)

        let locallyScrolledOrigin: Float = -7
        let selectionRow = Int(try #require(resident.selection?.startRow))
        let annotationRow = Int(try #require(resident.lineAnnotations.first?.row))
        #expect(CoreTextMetalRenderer.viewportLocalRowY(
            localRow: selectionRow, origin: locallyScrolledOrigin, cellHeight: 20, scale: 1
        ) == -7)
        #expect(CoreTextMetalRenderer.viewportLocalRowY(
            localRow: annotationRow, origin: locallyScrolledOrigin, cellHeight: 20, scale: 1
        ) == -7)
    }

    @Test("slice origin preserves wraps and decorations sharing a buffer line")
    func wrappedRows() throws {
        let rows = [
            row(id: 1, line: 9),
            row(id: 2, line: 10),
            row(id: 3, line: 10, type: .wrapContinuation),
            row(id: 4, line: 10, type: .virtualLine),
            row(id: 5, line: 11),
            row(id: 6, line: 12)
        ]
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: rows, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [],
            scrollPresentation: presentation(visibleStart: 10, visibleRows: 2, totalRows: 6)
        )

        let slice = RendererSignposts.visibleSlice(for: content, fallbackVisibleRows: 2, overscanRows: 0)
        #expect(slice.originRank == 1)
        #expect(slice.rows.map(\.rowId) == [2, 3])
        #expect(slice.overscanBeforeRows == 0)
    }

    @Test("local viewport preparation stays bounded in both directions and at fractional offsets", arguments: [-1500.5, -22, -0.5, 0, 0.5, 22, 1500.5])
    func localViewportPreparation(offsetRows: Double) throws {
        for rowCount in [5_000, 65_536] {
            let resident = try content(rowCount: rowCount, visibleStart: 2_000, visibleRows: 40)
            let prepared = ResidentRenderPreparation.prepare(content: resident, fallbackVisibleRows: 40, overscanRows: 2, localOffsetRows: offsetRows)
            let firstVisible = Int((2_000 + offsetRows).rounded(.down))
            let endVisible = Int((2_040 + offsetRows).rounded(.up))
            #expect(prepared.visibleRanks == (firstVisible - 2)..<(endVisible + 2))
            #expect(prepared.counters.rowsVisited <= 45)
            #expect(prepared.commands.first?.presentationRow == firstVisible - 2 - 2_000)
            #expect(prepared.commands.last?.gutterBufferLine == UInt32(endVisible + 1))
            let slice = RendererSignposts.rowSlice(for: prepared)
            #expect(slice.overscanBeforeRows == 2_000 - prepared.visibleRanks.lowerBound)
        }
    }

    @Test("clipping preserves grapheme and wide-character boundaries", arguments: ["abcdef", "a界b", "é🙂z", "", "界界abc"])
    func clippingBoundaries(text: String) {
        let source = GUIVisualRow(kind: .normal, rowId: 1, bufLine: 0, contentHash: 1, text: text, spans: [])
        // Explicit expected display columns include duplicate indices for wide glyphs.
        let columns: [String]
        switch text {
        case "a界b": columns = ["a界b", "界b", "界b", "b", ""]
        case "é🙂z": columns = ["é🙂z", "🙂z", "🙂z", "z", ""]
        case "界界abc": columns = ["界界abc", "界界abc", "界abc", "界abc", "abc", "bc", "c", ""]
        default: columns = (0...text.count).map { String(text.dropFirst($0)) }
        }
        for (left, expected) in columns.enumerated() {
            #expect(ResidentRenderPreparation.clip(row: source, scrollLeft: left, viewportCols: 80).text == expected)
        }
        #expect(ResidentRenderPreparation.clip(row: source, scrollLeft: 0, viewportCols: 0).text.isEmpty)
        #expect(ResidentRenderPreparation.clip(row: source, scrollLeft: 100, viewportCols: 4).text.isEmpty)
        let wide = GUIVisualRow(kind: .normal, rowId: 2, bufLine: 0, contentHash: 2, text: "a界b", spans: [])
        #expect(ResidentRenderPreparation.clip(row: wide, scrollLeft: 0, viewportCols: 2).text == "a")
        #expect(ResidentRenderPreparation.clip(row: wide, scrollLeft: 0, viewportCols: 3).text == "a界")
    }

    @Test("a slice starting inside a wide glyph keeps its original display origin and style")
    func horizontalSlicePreservesWideGlyphOrigin() throws {
        let row = GUIVisualRow(
            kind: .normal, rowId: 1, bufLine: 0, contentHash: 1, text: "a界bc",
            spans: [GUIHighlightSpan(startCol: 1, endCol: 3, fg: 1, bg: 2, attrs: 0, fontWeight: 0, fontId: 0)]
        )
        let content = try GUIWindowContent(
            windowId: 1, fullRefresh: true, cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rows: [row], selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: []
        )
        for left in [1, 2] {
            let command = try #require(ResidentRenderPreparation.prepare(
                content: content, fallbackVisibleRows: 1, overscanRows: 0, scrollLeft: left, viewportCols: 4
            ).commands.first)
            #expect(command.row.text == "界bc")
            #expect(command.composedStartColumn == 1)
            #expect(command.composedUTF16Start == 1)
            #expect(command.row.spans.first?.startCol == 0)
            #expect(command.row.spans.first?.endCol == 2)
        }
    }

    @Test("resident selection projects continuation edges into a local slice")
    func residentSelectionProjection() throws {
        let selection = GUIResidentSelection(type: .char, startRow: 2, startCol: 7, endRow: 12, endCol: 3)
        let projected = try #require(CoreTextMetalRenderer.projectedSelection(selection, hiddenRows: .empty, visibleStart: 5, visibleRows: 4))
        #expect(projected.startRow == 0)
        #expect(projected.startCol == nil)
        #expect(projected.endRow == 3)
        #expect(projected.endCol == nil)
        #expect(CoreTextMetalRenderer.projectedSelection(selection, hiddenRows: .empty, visibleStart: 20, visibleRows: 4) == nil)

        let block = GUIResidentSelection(type: .block, startRow: 2, startCol: 3, endRow: 12, endCol: 7)
        let clippedBlock = try #require(CoreTextMetalRenderer.projectedSelection(block, hiddenRows: .empty, visibleStart: 5, visibleRows: 4))
        #expect(clippedBlock.startRow == 0)
        #expect(clippedBlock.endRow == 3)
        #expect(clippedBlock.startCol == 3)
        #expect(clippedBlock.endCol == 7)
    }

    @Test("resident semantics feed every prepared surface after local scrolling")
    func residentSemanticPresentationAfterLocalScroll() throws {
        let content = try content(
            rowCount: 8, visibleStart: 0, visibleRows: 3,
            rowStoreMode: .resident
        )
        let update = GUIResidentSemanticsUpdate(
            version: 1, mode: 0, windowId: 1, contentEpoch: 8,
            baseRevision: 0, revision: 1, targetRowRevision: 1,
            rowCount: 8, firstRowId: 1, lastRowId: 8,
            cursor: GUIResidentCursor(eligible: true, row: 4, col: 3),
            cursorline: GUIResidentCursorline(row: 4, bg: 0x223344),
            selection: GUIResidentSelection(type: .char, startRow: 4, startCol: 2, endRow: 6, endCol: 1),
            tabWidth: 2, activeGuideCol: 0, guideCols: [0], rowSplices: [],
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: 8, runs: [
                GUIResidentGuideRun(start: 0, end: 4, level: 0),
                GUIResidentGuideRun(start: 4, end: 6, level: 2),
                GUIResidentGuideRun(start: 6, end: 8, level: 0)
            ])],
            diagnostics: .replace([GUIResidentDiagnostic(startRow: 4, startCol: 4, endRow: 5, endCol: 1, severity: .error)]),
            annotations: .replace((0..<5).map { index in
                GUIResidentAnnotation(row: 4, kind: .inlineText, fg: 0xABCDEF, bg: 0, text: "hint \(index)")
            })
        )
        let semantics = try ResidentSemanticStore().applying(update, content: content)
        let rect = GUICellRect(row: 0, col: 0, width: 12, height: 3)
        let geometry = GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: 3), clipRect: rect,
            viewport: GUIViewportSummary(top: 0, left: 0, rows: 3, cols: 12, totalLines: 8, visualRowOffset: 0, totalVisualRows: 8),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
        let surface = PresentedWindowSurface(content: content, residentSemantics: semantics, gutter: .none, paneGeometry: geometry, indentGuides: nil)
        let prepared = ResidentRenderPreparation.prepare(content: content, fallbackVisibleRows: 3, overscanRows: 2, localOffsetRows: 3)
        let presented = PreparedPresentedSurface(surface: surface, prepared: prepared)
        let semanticRow = try #require(presented.residentSemanticRows.first { $0.absoluteRow == 4 })

        #expect(semanticRow.presentationRow == 4)
        #expect(semanticRow.guideLevel == 2)
        #expect(semanticRow.annotations.map(\.text) == ["hint 0", "hint 1", "hint 2", "hint 3", "hint 4"])
        #expect(semanticRow.diagnostics.map(\.severity) == [.error])
        #expect(presented.residentSemanticSlice?.cursorline?.row == 4)
        #expect(CoreTextMetalRenderer.projectedSelection(semantics.selection, hiddenRows: .empty, visibleStart: 3, visibleRows: 3)?.startRow == 1)
        #expect(CoreTextMetalRenderer.resolveCursor(preparedSurfaces: [presented], activeWindowId: 1, cellW: 8, displayCellH: 20, scale: 1, gutterLeftMarginPx: 0, gutterPaddingPx: 0)?.y == 80)
        #expect(CoreTextMetalRenderer.atlasSlotDemand(
            frameState: FrameState(cols: 12, rows: 3), preparedSurfaces: [presented]
        ) == presented.slice.rows.count + semanticRow.annotations.count + 32)
    }

    private func content(
        rowCount: Int, visibleStart: Int, visibleRows: Int,
        visualOffset: Int = 0, rowStoreMode: ResidentRowStoreMode = .windowed
    ) throws -> GUIWindowContent {
        try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: rowStoreMode,
            rows: (0..<rowCount).map { row(id: UInt64($0 + 1), line: UInt32($0)) },
            selection: GUISelectionOverlay(type: .char,
                startRow: 0, startCol: 0,
                endRow: 0, endCol: 1),
            searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            lineAnnotations: [GUILineAnnotation(row: 0,
                kind: .inlineText, fg: 0xFFFFFF, bg: 0, text: "hint")],
            scrollPresentation: presentation(
                visibleStart: visibleStart,
                visibleRows: visibleRows,
                totalRows: rowCount,
                visualOffset: visualOffset
            )
        )
    }

    private func presentation(visibleStart: Int, visibleRows: Int, totalRows: Int, visualOffset: Int = 0) -> GUIScrollPresentation {
        GUIScrollPresentation(
            windowId: 1,
            resetRequired: false,
            anchorTop: UInt32(visibleStart),
            anchorLeft: 0,
            anchorVisualRowOffset: UInt16(visualOffset),
            visibleStartLine: UInt32(visibleStart),
            visibleEndLine: UInt32(visibleStart + visibleRows),
            overscanStartLine: 0,
            overscanEndLine: UInt32(totalRows),
            contentEpoch: 8,
            layoutGeneration: 1
        )
    }

    private func gutter(entries: [Wire.GutterEntry]) -> Wire.WindowGutter {
        Wire.WindowGutter(windowId: 1, contentRow: 0, contentCol: 0, contentHeight: 40,
            isActive: true, contentWidth: 80, cursorLine: 2_003, lineNumberStyle: .absolute,
            lineNumberWidth: 5, signColWidth: 2, entries: entries)
    }

    private func row(id: UInt64, line: UInt32, type: GUIVisualRow.Kind = .normal) -> GUIVisualRow {
        GUIVisualRow(
            kind: type, rowId: id, bufLine: line,
            contentHash: UInt32(truncatingIfNeeded: id), text: "row \(id)", spans: []
        )
    }
}

/// Whole-source groups and payload-relative windowed equivalents for wrapped scroll regressions.
struct WrappedScrollFixture {
    var groups = [3, 1, 4]
    var fittedRows: UInt16 = 3

    var rows: [GUIVisualRow] {
        var result: [GUIVisualRow] = []
        for (line, groupCount) in groups.enumerated() {
            for ordinal in 0..<groupCount {
                let id = result.count + 1
                result.append(GUIVisualRow(
                    kind: ordinal == 0 ? .normal : .wrapContinuation,
                    rowId: UInt64(id), bufLine: UInt32(line), contentHash: UInt32(id),
                    text: "row \(id)", spans: []
                ))
            }
        }
        return result
    }

    func geometry(top: UInt32, continuation: UInt16, totalVisualRows: UInt32? = nil) -> GUIPaneGeometry {
        let rect = GUICellRect(row: 0, col: 0, width: 80, height: fittedRows)
        return GUIPaneGeometry(
            windowId: 1, totalRect: rect, contentRect: rect, textRect: rect,
            gutterRect: GUICellRect(row: 0, col: 0, width: 0, height: fittedRows), clipRect: rect,
            viewport: GUIViewportSummary(
                top: top, left: 0, rows: fittedRows, cols: 80, totalLines: UInt32(groups.count),
                visualRowOffset: UInt32(continuation), totalVisualRows: totalVisualRows ?? UInt32(groups.reduce(0, +))
            ),
            gutterMetrics: GUIGutterMetrics(lineNumberWidth: 0, signColWidth: 0), hitRegions: []
        )
    }

    func scroll(top: UInt32, continuation: UInt16, scrollSeq: UInt32 = 0) -> GUIScrollPresentation {
        GUIScrollPresentation(
            windowId: 1, resetRequired: false, anchorTop: top, anchorLeft: 0, anchorVisualRowOffset: continuation,
            visibleStartLine: top, visibleEndLine: UInt32(groups.count), overscanStartLine: 0,
            overscanEndLine: UInt32(groups.count), contentEpoch: 8, layoutGeneration: 1, scrollSeq: scrollSeq, isWrapped: true
        )
    }

    func content(top: UInt32, continuation: UInt16, resident: Bool = true, rowPayload: [GUIVisualRow]? = nil) throws -> GUIWindowContent {
        let payload = rowPayload ?? rows
        let start = resident ? 0 : groups.prefix(Int(top)).reduce(Int(continuation), +)
        return try GUIWindowContent(
            windowId: 1, fullRefresh: true, contentEpoch: 8,
            cursorRow: 0, cursorCol: 0, cursorShape: .block,
            rowStoreMode: resident ? .residentWrapped : .windowed, rows: Array(payload.dropFirst(start)),
            selection: nil, searchMatches: [], diagnosticUnderlines: [], documentHighlights: [],
            paneGeometry: geometry(top: top, continuation: continuation),
            scrollPresentation: scroll(top: top, continuation: resident ? continuation : 0)
        )
    }

    func delta(
        top: UInt32, continuation: UInt16, scrollSeq: UInt32 = 0, baseRowCount: UInt32? = nil,
        rowSplices: [GUIWindowRowSplice] = []
    ) -> GUIWindowRowsDelta {
        let count = UInt32(groups.reduce(0, +))
        return GUIWindowRowsDelta(
            windowId: 1, contentEpoch: 8, cursorVisible: true, cursorRow: 0, cursorCol: 0,
            cursorShape: .block, scrollLeft: 0, baseRowCount: baseRowCount ?? count, resultRowCount: count,
            rowSplices: rowSplices, selection: nil, searchMatches: [], diagnosticUnderlines: [],
            documentHighlights: [], lineAnnotations: [], paneGeometry: geometry(top: top, continuation: continuation),
            cursorline: nil, scrollPresentation: scroll(top: top, continuation: continuation, scrollSeq: scrollSeq)
        )
    }

    func semantics(rows: [GUIVisualRow], splices: [GUIResidentRowSplice] = []) -> GUIResidentSemanticsUpdate {
        let seed = splices.isEmpty
        let count = UInt32(rows.count)
        return GUIResidentSemanticsUpdate(
            version: 1, mode: seed ? 0 : 1, windowId: 1, contentEpoch: 8,
            baseRevision: seed ? 0 : 1, revision: seed ? 1 : 2, targetRowRevision: seed ? 1 : 2,
            rowCount: count, firstRowId: rows.first?.rowId ?? 0, lastRowId: rows.last?.rowId ?? 0,
            cursor: GUIResidentCursor(eligible: true, row: 0, col: 0), cursorline: nil, selection: nil,
            tabWidth: 2, activeGuideCol: 0, guideCols: [], rowSplices: splices,
            guideReplacements: [GUIResidentGuideReplacement(start: 0, end: count, runs: [
                GUIResidentGuideRun(start: 0, end: count, level: 0)
            ])],
            diagnostics: .replace([]), annotations: .replace([])
        )
    }
}
