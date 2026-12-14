import Foundation
#if canImport(CoreText) && canImport(CoreGraphics)
import CoreGraphics
import CoreText

/// Immutable per-cell layout & style metadata captured strictly during Stage-1 shaping
/// (independent of palette, theme, selection, search highlights, hover, and images).
struct TerminalShapedCellTemplate: Sendable {
    let col: Int
    let span: Int
    let attribute: Attribute
    let hasHyperlink: Bool
    let isKittyPlaceholder: Bool
    let strikeYPx: Double?
    let strikeThicknessPx: Double?
}

/// Immutable per-glyph layout primitive produced by Stage-1 shaping (zero resolved colors).
struct TerminalShapedGlyphTemplate: Sendable {
    let cellIndex: Int
    let key: TerminalLogicalGlyphKey
    let originX: Float
    let originY: Float
    let explicitWidth: Float
    let explicitHeight: Float
    let isColorHint: Bool
    let bypassStemWeight: Bool
    let fitBox: TerminalGPUClipRect?
    let renderMode: BufferLine.RenderLineMode
    let decClipRect: TerminalGPUClipRect?
}

/// Immutable Stage-1 shaped row template cached strictly by `TerminalRowShapeCacheKey`
/// (`lineIdentity`, `cols`, `layoutRevision`, `ligatureBreakColumns`).
final class TerminalShapedRowTemplate: Sendable {
    let identity: UInt64
    let cols: Int
    let layoutRevision: UInt64
    let renderMode: BufferLine.RenderLineMode
    let pivotY: Double
    let decClipRect: TerminalGPUClipRect?
    let ligatureBreakColumns: Range<Int>?
    let cells: [TerminalShapedCellTemplate]
    let glyphs: [TerminalShapedGlyphTemplate]

    init(
        identity: UInt64,
        cols: Int,
        layoutRevision: UInt64,
        renderMode: BufferLine.RenderLineMode,
        pivotY: Double,
        decClipRect: TerminalGPUClipRect?,
        ligatureBreakColumns: Range<Int>?,
        cells: [TerminalShapedCellTemplate],
        glyphs: [TerminalShapedGlyphTemplate]
    ) {
        self.identity = identity
        self.cols = cols
        self.layoutRevision = layoutRevision
        self.renderMode = renderMode
        self.pivotY = pivotY
        self.decClipRect = decClipRect
        self.ligatureBreakColumns = ligatureBreakColumns
        self.cells = cells
        self.glyphs = glyphs
    }
}

/// Stage-1 text & procedural shaper decoupled from colors, selection, search, palette, theme, and hover (S7).
final class TerminalRowShaper {
    private struct RawShapeCell {
        let cellIndex: Int
        let col: Int
        let span: Int
        let cell: CharData
        let cluster: String
        let isProcedural: Bool
        let proceduralCodePoint: UInt32
        let isKittyPlaceholder: Bool
        let isLigatureSuppressed: Bool
    }

    private struct ShapeContext {
        let layoutPresentation: TerminalLayoutPresentation
        let fontCache: TerminalFontCache
        let renderMode: BufferLine.RenderLineMode
        let decClipRect: TerminalGPUClipRect?

        var layout: TerminalLayoutSnapshot { layoutPresentation.layout }
        var scale: Double { layout.scale }
        var cellWidthPx: Double { layout.cellMetrics.widthPixels }
        var cellHeightPx: Double { layout.cellMetrics.heightPixels }
        var baselinePts: Double { layout.cellMetrics.baselinePoints }
    }

    let textShaper: TerminalCoreTextShaper
    /// Exact invocation count of Stage-1 `shapeRow` (asserted == 0 across visual-only updates in S7 tests).
    private(set) var shapeRowCallCount: UInt64 = 0

    init(textShaper: TerminalCoreTextShaper = TerminalCoreTextShaper()) {
        self.textShaper = textShaper
    }

    func reset() {
        textShaper.reset()
    }

    func shapeRow(
        line: TerminalFrameLine,
        cols: Int,
        layoutPresentation: TerminalLayoutPresentation,
        ligatureBreakColumns: Range<Int>?,
        fontCache: TerminalFontCache
    ) -> TerminalShapedRowTemplate {
        shapeRowCallCount &+= 1

        let layout = layoutPresentation.layout
        let cellWidthPx = layout.cellMetrics.widthPixels
        let cellHeightPx = layout.cellMetrics.heightPixels
        let rowWidthPx = Float((Double(cols) * cellWidthPx).rounded())
        let renderMode = line.renderMode
        let decClipRect: TerminalGPUClipRect? = (renderMode == .doubledTop || renderMode == .doubledDown)
            ? TerminalGPUClipRect(minX: 0, minY: 0, maxX: rowWidthPx, maxY: Float(cellHeightPx.rounded()))
            : nil
        let pivotY: Double = (renderMode == .doubledTop) ? cellHeightPx : 0.0

        let ctx = ShapeContext(
            layoutPresentation: layoutPresentation,
            fontCache: fontCache,
            renderMode: renderMode,
            decClipRect: decClipRect
        )

        let (cellTemplates, rawCells) = decomposePureCells(
            line: line,
            cols: cols,
            layoutPresentation: layoutPresentation,
            ligatureBreakColumns: ligatureBreakColumns,
            fontCache: fontCache
        )

        var glyphTemplates: [TerminalShapedGlyphTemplate] = []
        glyphTemplates.reserveCapacity(rawCells.count)
        shapeGlyphTemplates(rawCells: rawCells, ctx: ctx, glyphs: &glyphTemplates)

        return TerminalShapedRowTemplate(
            identity: line.identity,
            cols: cols,
            layoutRevision: layoutPresentation.layoutRevision,
            renderMode: renderMode,
            pivotY: pivotY,
            decClipRect: decClipRect,
            ligatureBreakColumns: ligatureBreakColumns,
            cells: cellTemplates,
            glyphs: glyphTemplates
        )
    }

    // MARK: - Pure Cell Decomposition (Color-Free)

    private func decomposePureCells(
        line: TerminalFrameLine,
        cols: Int,
        layoutPresentation: TerminalLayoutPresentation,
        ligatureBreakColumns: Range<Int>?,
        fontCache: TerminalFontCache
    ) -> ([TerminalShapedCellTemplate], [RawShapeCell]) {
        let limit = min(cols, line.cells.count)
        var templates: [TerminalShapedCellTemplate] = []
        var rawCells: [RawShapeCell] = []
        templates.reserveCapacity(limit)
        rawCells.reserveCapacity(limit)

        let customProcedural = layoutPresentation.customProceduralGlyphsEnabled
        let scale = layoutPresentation.layout.scale
        let baselinePts = layoutPresentation.layout.cellMetrics.baselinePoints

        var col = 0
        while col < limit {
            let cell = line.cells[col]
            if cell.width == 0 {
                col += 1
                continue
            }
            let rawWidth = max(1, Int(cell.width))
            let span = min(rawWidth, limit - col)
            let cluster: String
            let isKittyPlaceholder: Bool
            if let grapheme = line.graphemes[col] {
                cluster = grapheme
                isKittyPlaceholder = (grapheme.unicodeScalars.first?.value == KittyPlaceholder.baseScalar)
            } else if cell.code == 0 {
                cluster = " "
                isKittyPlaceholder = false
            } else {
                let ch = cell.getCharacter()
                cluster = String(ch)
                isKittyPlaceholder = (ch.unicodeScalars.first?.value == KittyPlaceholder.baseScalar)
            }

            var isProcedural = false
            var proceduralCP: UInt32 = 0
            #if os(macOS) || os(iOS) || os(visionOS)
            if customProcedural && !isKittyPlaceholder && cell.code != 0 && cluster.unicodeScalars.count == 1,
               let scalar = cluster.unicodeScalars.first,
               ProceduralGlyphRenderer.supportsAnyProcedural(codePoint: scalar.value) {
                isProcedural = true
                proceduralCP = scalar.value
            }
            #endif

            let style = cell.attribute.style
            let strikeYPx: Double?
            let strikeThicknessPx: Double?
            if style.contains(.crossedOut) {
                let font = fontCache.font(
                    for: layoutPresentation.font,
                    isBold: style.contains(.bold),
                    isItalic: style.contains(.italic)
                )
                let fm = fontCache.metrics(for: font)
                strikeThicknessPx = max(1.0, (fm.underlineThickness * scale).rounded())
                strikeYPx = (baselinePts + (fm.xHeight + fm.underlineThickness) * 0.5) * scale
            } else {
                strikeYPx = nil
                strikeThicknessPx = nil
            }

            let cellIndex = templates.count
            templates.append(
                TerminalShapedCellTemplate(
                    col: col,
                    span: span,
                    attribute: cell.attribute,
                    hasHyperlink: line.hyperlinks[col] != nil,
                    isKittyPlaceholder: isKittyPlaceholder,
                    strikeYPx: strikeYPx,
                    strikeThicknessPx: strikeThicknessPx
                )
            )
            let cellRange = col..<(col + span)
            let isSuppressed = ligatureBreakColumns.map { $0.overlaps(cellRange) } ?? false
            rawCells.append(
                RawShapeCell(
                    cellIndex: cellIndex,
                    col: col,
                    span: span,
                    cell: cell,
                    cluster: cluster,
                    isProcedural: isProcedural,
                    proceduralCodePoint: proceduralCP,
                    isKittyPlaceholder: isKittyPlaceholder,
                    isLigatureSuppressed: isSuppressed
                )
            )
            col += span
        }
        return (templates, rawCells)
    }

    // MARK: - CoreText & Procedural Glyph Shaping

    private func shapeGlyphTemplates(
        rawCells: [RawShapeCell],
        ctx: ShapeContext,
        glyphs: inout [TerminalShapedGlyphTemplate]
    ) {
        let metrics = ctx.layout.cellMetrics
        let exactRowHeightPx = metrics.cellHeightPx
        let minThicknessPx = max(1, Int(ctx.scale.rounded()))
        let proceduralThicknessPx = max(minThicknessPx, Int((ctx.scale * metrics.underlineThicknessPoints * 1.35).rounded()))
        let scaleMilli = max(1000, Int((ctx.scale * 1000.0).rounded()))
        let ligaturesEnabled = ctx.layoutPresentation.ligaturesEnabled

        var runCells: [RawShapeCell] = []
        var runIsBold = false
        var runIsItalic = false
        var runUseLigatures = false
        var runSpan = 1

        func flushTextRun() {
            guard !runCells.isEmpty else { return }
            let font = ctx.fontCache.font(for: ctx.layoutPresentation.font, isBold: runIsBold, isItalic: runIsItalic)
            emitBatchRun(cells: runCells, font: font, useLigatures: runUseLigatures, ctx: ctx, glyphs: &glyphs)
            runCells.removeAll(keepingCapacity: true)
        }

        for info in rawCells {
            if info.isKittyPlaceholder || info.cell.attribute.style.contains(.invisible) {
                flushTextRun()
                continue
            }

            if info.isProcedural {
                flushTextRun()
                let pxX0 = Int((Double(info.col) * ctx.cellWidthPx).rounded())
                let pxX1 = Int((Double(info.col + info.span) * ctx.cellWidthPx).rounded())
                let itemWidthPx = max(1, pxX1 - pxX0)
                let cp = info.proceduralCodePoint
                let thickness: Int
                let antiAlias: Bool
                if BoxDrawingRenderer.supports(codePoint: cp) {
                    thickness = proceduralThicknessPx
                    antiAlias = false
                } else if BlockElementRenderer.supports(codePoint: cp) {
                    thickness = 0
                    antiAlias = ctx.layoutPresentation.antiAliasCustomBlockGlyphs
                } else {
                    thickness = proceduralThicknessPx
                    antiAlias = true
                }
                glyphs.append(
                    TerminalShapedGlyphTemplate(
                        cellIndex: info.cellIndex,
                        key: .procedural(
                            codePoint: cp,
                            cellWidthPx: itemWidthPx,
                            cellHeightPx: exactRowHeightPx,
                            baseThicknessPx: thickness,
                            scaleMilli: scaleMilli,
                            antiAlias: antiAlias
                        ),
                        originX: Float(pxX0),
                        originY: 0,
                        explicitWidth: Float(itemWidthPx),
                        explicitHeight: Float(exactRowHeightPx),
                        isColorHint: false,
                        bypassStemWeight: true,
                        fitBox: nil,
                        renderMode: ctx.renderMode,
                        decClipRect: ctx.decClipRect
                    )
                )
                continue
            }

            if info.cell.code == 0 || info.cluster == " " {
                flushTextRun()
                continue
            }

            let isBold = info.cell.attribute.style.contains(.bold)
            let isItalic = info.cell.attribute.style.contains(.italic)
            let isSingleBMP = info.cluster.utf16.count == 1 && info.cluster.unicodeScalars.count == 1
            let isolateForLigatureControl = info.isLigatureSuppressed
                || (!ligaturesEnabled && info.cell.isSimpleRune && TerminalRowGeometry.isLigatureOperatorScalar(info.cell.code))

            if !isSingleBMP || isolateForLigatureControl {
                flushTextRun()
                let font = ctx.fontCache.font(for: ctx.layoutPresentation.font, isBold: isBold, isItalic: isItalic)
                emitIsolatedCell(info: info, font: font, ctx: ctx, glyphs: &glyphs)
                continue
            }

            let wantLigatures = ligaturesEnabled && !info.isLigatureSuppressed
            let contiguous = runCells.last.map { $0.col + $0.span == info.col } ?? true
            if !runCells.isEmpty && (!contiguous || runIsBold != isBold || runIsItalic != isItalic || runUseLigatures != wantLigatures || runSpan != info.span) {
                flushTextRun()
            }
            if runCells.isEmpty {
                runIsBold = isBold
                runIsItalic = isItalic
                runUseLigatures = wantLigatures
                runSpan = info.span
            }
            runCells.append(info)
        }
        flushTextRun()
    }

    private func emitBatchRun(
        cells: [RawShapeCell],
        font: CTFont,
        useLigatures: Bool,
        ctx: ShapeContext,
        glyphs: inout [TerminalShapedGlyphTemplate]
    ) {
        var text = ""
        text.reserveCapacity(cells.count)
        for info in cells { text.append(info.cluster) }
        guard let shaped = textShaper.shape(text: text, font: font, ligaturesEnabled: useLigatures, fontCache: ctx.fontCache) else {
            return
        }

        for run in shaped.runs {
            let scaledSizeMilli = max(1, Int((run.fontPointSize * max(1.0, ctx.scale) * 1000.0).rounded()))
            var lastStringIndex = -1
            var clusterAnchorX = 0.0
            for i in 0..<run.glyphs.count {
                let rawIndex = run.stringIndices[i]
                let strIndex = min(cells.count - 1, max(0, rawIndex))
                let info = cells[strIndex]

                let baseXPx: Double
                if rawIndex == lastStringIndex {
                    baseXPx = Double(info.col) * ctx.cellWidthPx + (run.positionsX[i] - clusterAnchorX) * ctx.scale
                } else {
                    lastStringIndex = rawIndex
                    clusterAnchorX = run.positionsX[i]
                    baseXPx = Double(info.col) * ctx.cellWidthPx
                }
                let baseYPx = (ctx.baselinePts + run.positionsY[i]) * ctx.scale

                let scalarVal = info.cluster.unicodeScalars.first?.value
                let isPrivateUse = scalarVal.map { (0xE000...0xF8FF).contains($0) || (0xF0000...0x10FFFF).contains($0) } ?? false
                let fitBox: TerminalGPUClipRect?
                if isPrivateUse || run.isColorHint {
                    let cellX0 = Float((Double(info.col) * ctx.cellWidthPx).rounded())
                    fitBox = TerminalGPUClipRect(
                        minX: cellX0, minY: 0,
                        maxX: cellX0 + Float(Double(info.span) * ctx.cellWidthPx),
                        maxY: Float(ctx.cellHeightPx)
                    )
                } else {
                    fitBox = nil
                }

                glyphs.append(
                    TerminalShapedGlyphTemplate(
                        cellIndex: info.cellIndex,
                        key: .fontGlyph(
                            fontPostScriptName: run.fontPostScriptName,
                            scaledPointSizeMilli: scaledSizeMilli,
                            glyphID: run.glyphs[i],
                            isColorHint: run.isColorHint
                        ),
                        originX: Float(baseXPx),
                        originY: Float(baseYPx),
                        explicitWidth: 0,
                        explicitHeight: 0,
                        isColorHint: run.isColorHint,
                        bypassStemWeight: false,
                        fitBox: fitBox,
                        renderMode: ctx.renderMode,
                        decClipRect: ctx.decClipRect
                    )
                )
            }
        }
    }

    private func emitIsolatedCell(
        info: RawShapeCell,
        font: CTFont,
        ctx: ShapeContext,
        glyphs: inout [TerminalShapedGlyphTemplate]
    ) {
        guard let shaped = textShaper.shape(text: info.cluster, font: font, ligaturesEnabled: false, fontCache: ctx.fontCache) else {
            return
        }
        let segOriginXPx = Double(info.col) * ctx.cellWidthPx
        let totalGlyphCount = shaped.runs.reduce(0) { $0 + $1.glyphs.count }
        let singleGlyphIsolated = totalGlyphCount == 1
        let isMultiScalarCluster = info.cluster.unicodeScalars.count > 1 || info.cluster.utf16.count > 1
        let firstScalarVal = info.cluster.unicodeScalars.first?.value
        let isPrivateUse = firstScalarVal.map { (0xE000...0xF8FF).contains($0) || (0xF0000...0x10FFFF).contains($0) } ?? false

        for run in shaped.runs {
            let scaledSizeMilli = max(1, Int((run.fontPointSize * max(1.0, ctx.scale) * 1000.0).rounded()))
            let baseFirstX = run.positionsX.first ?? 0.0
            for i in 0..<run.glyphs.count {
                let originXPx = segOriginXPx + (i == 0 ? 0.0 : (run.positionsX[i] - baseFirstX) * ctx.scale)
                let originYPx = (ctx.baselinePts + run.positionsY[i]) * ctx.scale
                let shouldFit = singleGlyphIsolated && (isMultiScalarCluster || isPrivateUse || run.isColorHint)
                let fitBox: TerminalGPUClipRect? = shouldFit
                    ? TerminalGPUClipRect(
                        minX: Float(segOriginXPx.rounded()), minY: 0,
                        maxX: Float(segOriginXPx.rounded() + Double(info.span) * ctx.cellWidthPx),
                        maxY: Float(ctx.cellHeightPx)
                    )
                    : nil

                glyphs.append(
                    TerminalShapedGlyphTemplate(
                        cellIndex: info.cellIndex,
                        key: .fontGlyph(
                            fontPostScriptName: run.fontPostScriptName,
                            scaledPointSizeMilli: scaledSizeMilli,
                            glyphID: run.glyphs[i],
                            isColorHint: run.isColorHint
                        ),
                        originX: Float(originXPx),
                        originY: Float(originYPx),
                        explicitWidth: 0,
                        explicitHeight: 0,
                        isColorHint: run.isColorHint,
                        bypassStemWeight: false,
                        fitBox: fitBox,
                        renderMode: ctx.renderMode,
                        decClipRect: ctx.decClipRect
                    )
                )
            }
        }
    }
}
#endif
