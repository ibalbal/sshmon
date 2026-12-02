#if os(macOS)
import Foundation
import CoreText
import Metal
import AppKit

/// Builds scroll-invariant row-local GPU primitives (`y = 0` at row bottom) with exact CoreText
/// UTF-16 string-index column mapping matching the CoreGraphics renderer.
final class MetalRowBuilder {
    let device: MTLDevice
    let atlasStore: MetalGlyphAtlasStore
    let textureStore: MetalTextureStore
    private let shaperCache: MetalShaperCache

    init(
        device: MTLDevice,
        atlasStore: MetalGlyphAtlasStore,
        textureStore: MetalTextureStore,
        shaperCache: MetalShaperCache
    ) {
        self.device = device
        self.atlasStore = atlasStore
        self.textureStore = textureStore
        self.shaperCache = shaperCache
    }

    func buildRowDrawData(
        row: Int,
        line: BufferLine,
        cols: Int,
        terminalView: TerminalView,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        yOffset: CGFloat,
        viewWidthPx: CGFloat,
        scale: CGFloat,
        virtualPlacementsByImageId: [UInt32: [KittyPlacementRecord]]
    ) -> RowDrawData {
        var backgroundCells: [ColorCell] = []
        var glyphCellsGray: [TextCell] = []
        var glyphCellsColor: [TextCell] = []
        var decorationCells: [ColorCell] = []
        var underImageDraws: [ImageDraw] = []
        var placeholderImageDraws: [ImageDraw] = []
        var overImageDraws: [ImageDraw] = []
        var otherImageDraws: [ImageDraw] = []

        let renderMode = line.renderMode
        let cellWidthPx = cellWidth * scale
        let cellHeightPx = cellHeight * scale
        let baseCellWidthPx = max(1, Int(round(cellWidthPx)))
        let baseCellHeightPx = max(1, Int(round(cellHeightPx)))

        let clipRect: ClipRect? = {
            switch renderMode {
            case .doubledDown, .doubledTop:
                return ClipRect(minX: 0, minY: 0, maxX: Float(viewWidthPx), maxY: Float(cellHeightPx))
            case .single, .doubleWidth:
                return nil
            }
        }()
        let pivotY: CGFloat = (renderMode == .doubledTop) ? cellHeightPx : 0

        let lineInfo = terminalView.buildAttributedString(row: row, line: line, cols: cols)
        let shapedSegments = buildShapedSegments(lineInfo.segments, terminalView: terminalView)

        if !lineInfo.boxDrawings.isEmpty || !lineInfo.blockElements.isEmpty || !lineInfo.proceduralGlyphs.isEmpty {
            appendCustomBoxAndBlockGlyphs(
                lineInfo: lineInfo,
                terminalView: terminalView,
                cellWidthPx: cellWidthPx,
                cellHeightPx: cellHeightPx,
                baseCellWidthPx: baseCellWidthPx,
                baseCellHeightPx: baseCellHeightPx,
                scale: scale,
                renderMode: renderMode,
                clipRect: clipRect,
                pivotY: pivotY,
                output: &glyphCellsGray
            )
        }

        appendBackgroundCells(
            shapedSegments: shapedSegments,
            cols: cols,
            terminalView: terminalView,
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx,
            viewWidthPx: viewWidthPx,
            renderMode: renderMode,
            clipRect: clipRect,
            pivotY: pivotY,
            output: &backgroundCells
        )

        if !lineInfo.searchSpans.isEmpty {
            appendSearchHighlightCells(
                spans: lineInfo.searchSpans,
                terminalView: terminalView,
                cellWidthPx: cellWidthPx,
                cellHeightPx: cellHeightPx,
                scale: scale,
                renderMode: renderMode,
                clipRect: clipRect,
                pivotY: pivotY,
                backgroundOutput: &backgroundCells,
                borderOutput: &decorationCells
            )
        }

        if let images = lineInfo.images, !images.isEmpty {
            appendLineImages(
                images: images,
                terminalView: terminalView,
                cellWidth: cellWidth,
                cellHeight: cellHeight,
                scale: scale,
                renderMode: renderMode,
                clipRect: clipRect,
                pivotY: pivotY,
                under: &underImageDraws,
                over: &overImageDraws,
                other: &otherImageDraws
            )
        }

        appendGlyphsAndDecorations(
            shapedSegments: shapedSegments,
            searchSpans: lineInfo.searchSpans,
            terminalView: terminalView,
            cellWidth: cellWidth,
            cellHeight: cellHeight,
            yOffset: yOffset,
            scale: scale,
            renderMode: renderMode,
            clipRect: clipRect,
            pivotY: pivotY,
            grayOutput: &glyphCellsGray,
            colorOutput: &glyphCellsColor,
            decorationsOutput: &decorationCells
        )

        if !lineInfo.kittyPlaceholders.isEmpty {
            appendKittyPlaceholders(
                placeholders: lineInfo.kittyPlaceholders,
                virtualPlacementsByImageId: virtualPlacementsByImageId,
                terminalView: terminalView,
                cellWidth: cellWidth,
                cellHeight: cellHeight,
                scale: scale,
                renderMode: renderMode,
                clipRect: clipRect,
                pivotY: pivotY,
                output: &placeholderImageDraws
            )
        }

        return RowDrawData(
            backgroundCells: backgroundCells,
            glyphCellsGray: glyphCellsGray,
            glyphCellsColor: glyphCellsColor,
            decorationCells: decorationCells,
            underImageDraws: underImageDraws,
            placeholderImageDraws: placeholderImageDraws,
            overImageDraws: overImageDraws,
            otherImageDraws: otherImageDraws,
            hasKittyPlaceholders: !lineInfo.kittyPlaceholders.isEmpty
        )
    }

    func makeRowBuffers(from data: RowDrawData) -> RowDrawBuffers {
        let (bgBuf, bgCount) = makeStaticBuffer(data.backgroundCells)
        let (grayBuf, grayCount) = makeStaticBuffer(data.glyphCellsGray)
        let (colorBuf, colorCount) = makeStaticBuffer(data.glyphCellsColor)
        let (decBuf, decCount) = makeStaticBuffer(data.decorationCells)
        return RowDrawBuffers(
            backgroundBuffer: bgBuf,
            backgroundCount: bgCount,
            glyphGrayBuffer: grayBuf,
            glyphGrayCount: grayCount,
            glyphColorBuffer: colorBuf,
            glyphColorCount: colorCount,
            decorationBuffer: decBuf,
            decorationCount: decCount,
            underImageBuffers: makeImageDrawBuffers(data.underImageDraws),
            placeholderImageBuffers: makeImageDrawBuffers(data.placeholderImageDraws),
            overImageBuffers: makeImageDrawBuffers(data.overImageDraws),
            otherImageBuffers: makeImageDrawBuffers(data.otherImageDraws)
        )
    }

    private func buildShapedSegments(_ segments: [ViewLineSegment], terminalView: TerminalView) -> [MetalShapedSegment] {
        var result: [MetalShapedSegment] = []
        result.reserveCapacity(segments.count)
        let fontCache = atlasStore.fontCache
        for segment in segments {
            let totalLen = segment.attributedString.length
            guard totalLen > 0 else { continue }
            let fullString = segment.attributedString.string as NSString
            var shapedRuns: [MetalShapedRun] = []
            segment.attributedString.enumerateAttributes(in: NSRange(location: 0, length: totalLen), options: []) { attributes, range, _ in
                let text = fullString.substring(with: range)
                guard !text.isEmpty else { return }
                let runFont = (attributes[.font] as? TTFont) ?? terminalView.fontSet.normal
                let runLigatures = ((attributes[.ligature] as? Int) ?? (terminalView.fontLigaturesEnabled ? 1 : 0)) != 0
                guard let shaped = shaperCache.shape(
                    text: text,
                    font: runFont as CTFont,
                    ligaturesEnabled: runLigatures,
                    fontCache: fontCache
                ) else {
                    return
                }
                shapedRuns.append(MetalShapedRun(attributes: attributes, utf16Offset: range.location, shaperRun: shaped))
            }
            if !shapedRuns.isEmpty {
                result.append(MetalShapedSegment(segment: segment, runs: shapedRuns))
            }
        }
        return result
    }

    private func appendBackgroundCells(
        shapedSegments: [MetalShapedSegment],
        cols: Int,
        terminalView: TerminalView,
        cellWidthPx: CGFloat,
        cellHeightPx: CGFloat,
        viewWidthPx: CGFloat,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        output: inout [ColorCell]
    ) {
        let clearsDefaultBg = terminalView.clearsDefaultBackground
        let nativeBg = terminalView.nativeBackgroundColor

        for shaped in shapedSegments {
            let isIsolated = shaped.segment.isIsolatedCell
            let segCol = shaped.segment.column
            let segColWidth = shaped.segment.columnWidth
            var drewIsolatedBg = false

            for run in shaped.runs {
                if isIsolated && drewIsolatedBg { continue }
                let attrs = run.attributes
                let selBg = attrs[.selectionBackgroundColor] as? TTColor
                let rawBg = attrs[.backgroundColor] as? TTColor

                let cellBg: TTColor?
                if clearsDefaultBg {
                    cellBg = (rawBg != nil && rawBg!.cgColor.alpha > 0) ? rawBg : nil
                } else if rawBg === nativeBg {
                    cellBg = nil
                } else {
                    cellBg = rawBg
                }

                guard cellBg != nil || (selBg != nil && selBg!.cgColor.alpha > 0) else {
                    if isIsolated { drewIsolatedBg = true }
                    continue
                }

                let startColumn = isIsolated ? segCol : (segCol + run.utf16Offset * segColWidth)
                let columnSpan = isIsolated ? segColWidth : (run.shaperRun.utf16Length * segColWidth)
                guard columnSpan > 0 else { continue }
                let endColumn = startColumn + columnSpan

                let x0 = CGFloat(startColumn) * cellWidthPx
                var x1 = CGFloat(endColumn) * cellWidthPx
                if endColumn >= cols {
                    x1 = viewWidthPx
                }
                let (tx0, ty0, tx1, ty1) = MetalGeometry.transformRect(
                    x0: x0, y0: 0, x1: x1, y1: cellHeightPx,
                    renderMode: renderMode, pivotY: pivotY
                )
                guard let clipped = MetalGeometry.clipRect(tx0, ty0, tx1, ty1, clipRect) else {
                    if isIsolated { drewIsolatedBg = true }
                    continue
                }
                if let cellBg {
                    output.append(MetalGeometry.makeColorCell(
                        x0: clipped.0, y0: clipped.1, x1: clipped.2, y1: clipped.3,
                        color: MetalGeometry.colorToSIMD(cellBg)
                    ))
                }
                if let selBg, selBg.cgColor.alpha > 0 {
                    output.append(MetalGeometry.makeColorCell(
                        x0: clipped.0, y0: clipped.1, x1: clipped.2, y1: clipped.3,
                        color: MetalGeometry.colorToSIMD(selBg)
                    ))
                }
                if isIsolated { drewIsolatedBg = true }
            }
        }
    }

    private func appendSearchHighlightCells(
        spans: [RowSearchHighlightSpan],
        terminalView: TerminalView,
        cellWidthPx: CGFloat,
        cellHeightPx: CGFloat,
        scale: CGFloat,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        backgroundOutput: inout [ColorCell],
        borderOutput: inout [ColorCell]
    ) {
        let palette = terminalView.searchHighlightColors()
        let inactiveSIMD = MetalGeometry.colorToSIMD(palette.inactiveFill)
        let activeSIMD = MetalGeometry.colorToSIMD(palette.activeFill)
        let borderSIMD = MetalGeometry.colorToSIMD(palette.activeBorder)
        let borderThickness = max(1, round(1.5 * scale))

        for span in spans {
            let x0 = CGFloat(span.columnRange.lowerBound) * cellWidthPx
            let x1 = CGFloat(span.columnRange.upperBound) * cellWidthPx
            guard x1 > x0 else { continue }
            let insetY = min(1.0 * scale, cellHeightPx * 0.1)
            let y0 = insetY
            let y1 = max(y0 + 1, cellHeightPx - insetY)

            let (tx0, ty0, tx1, ty1) = MetalGeometry.transformRect(
                x0: x0, y0: y0, x1: x1, y1: y1,
                renderMode: renderMode, pivotY: pivotY
            )
            if let clipped = MetalGeometry.clipRect(tx0, ty0, tx1, ty1, clipRect) {
                backgroundOutput.append(MetalGeometry.makeColorCell(
                    x0: clipped.0, y0: clipped.1, x1: clipped.2, y1: clipped.3,
                    color: span.isActive ? activeSIMD : inactiveSIMD
                ))
            }

            if span.isActive {
                let edges: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                    (x0, y0, x1, min(y1, y0 + borderThickness)),
                    (x0, max(y0, y1 - borderThickness), x1, y1),
                    (x0, y0 + borderThickness, min(x1, x0 + borderThickness), max(y0 + borderThickness, y1 - borderThickness)),
                    (max(x0, x1 - borderThickness), y0 + borderThickness, x1, max(y0 + borderThickness, y1 - borderThickness)),
                ]
                for edge in edges where edge.2 > edge.0 && edge.3 > edge.1 {
                    let t = MetalGeometry.transformRect(
                        x0: edge.0, y0: edge.1, x1: edge.2, y1: edge.3,
                        renderMode: renderMode, pivotY: pivotY
                    )
                    if let clipped = MetalGeometry.clipRect(t.0, t.1, t.2, t.3, clipRect) {
                        borderOutput.append(MetalGeometry.makeColorCell(
                            x0: clipped.0, y0: clipped.1, x1: clipped.2, y1: clipped.3,
                            color: borderSIMD
                        ))
                    }
                }
            }
        }
    }

    private func appendGlyphsAndDecorations(
        shapedSegments: [MetalShapedSegment],
        searchSpans: [RowSearchHighlightSpan],
        terminalView: TerminalView,
        cellWidth: CGFloat,
        cellHeight: CGFloat,
        yOffset: CGFloat,
        scale: CGFloat,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        grayOutput: inout [TextCell],
        colorOutput: inout [TextCell],
        decorationsOutput: inout [ColorCell]
    ) {
        let underlinePosition = terminalView.fontSet.underlinePosition()
        let underlineThickness = max(round(scale * terminalView.fontSet.underlineThickness()) / scale, 0.5)
        let decorationCellWidth = ceil(cellWidth)
        let defaultBgLinear = MetalGeometry.colorToSIMD(terminalView.nativeBackgroundColor)
        let cellHeightPx = cellHeight * scale
        let searchColors = searchSpans.isEmpty ? nil : terminalView.searchHighlightColors()
        let inactiveSearchLinear = searchColors.map { MetalGeometry.colorToSIMD($0.inactiveFill) } ?? .zero
        let activeSearchLinear = searchColors.map { MetalGeometry.colorToSIMD($0.activeFill) } ?? .zero

        for shaped in shapedSegments {
            let isIsolated = shaped.segment.isIsolatedCell
            let segCol = shaped.segment.column
            let segColWidth = shaped.segment.columnWidth
            let segOriginX = CGFloat(segCol) * cellWidth

            for run in shaped.runs {
                guard run.shaperRun.glyphCount > 0 else { continue }
                let attrs = run.attributes
                let runFont = (attrs[.font] as? TTFont) ?? terminalView.fontSet.normal
                let textColor = (attrs[.foregroundColor] as? TTColor) ?? terminalView.nativeForegroundColor
                let textColorSIMD = MetalGeometry.colorToSIMD(textColor)

                var resolvedBg = defaultBgLinear
                if let rawBg = attrs[.backgroundColor] as? TTColor, rawBg.cgColor.alpha > 0 {
                    resolvedBg = MetalColorSpace.compositeLinearOver(src: MetalGeometry.colorToSIMD(rawBg), dst: defaultBgLinear)
                }
                if let selBg = attrs[.selectionBackgroundColor] as? TTColor, selBg.cgColor.alpha > 0 {
                    resolvedBg = MetalColorSpace.compositeLinearOver(src: MetalGeometry.colorToSIMD(selBg), dst: resolvedBg)
                }
                let bgLuminance = MetalColorSpace.relativeLuminance(resolvedBg)
                let grayStyleParams = SIMD4<Float>(bgLuminance, 0, 0, 0)
                let colorStyleParams = SIMD4<Float>(bgLuminance, 1, 0, 0)

                for glyphRun in run.shaperRun.glyphRuns {
                    let scaledFont = atlasStore.scaledFont(for: glyphRun.font, scale: scale)
                    let baseFirstX = glyphRun.positions.first?.x ?? 0
                    let canAspectFitSingleIsolated = isIsolated && glyphRun.glyphs.count == 1

                    for i in 0..<glyphRun.glyphs.count {
                        let glyph = glyphRun.glyphs[i]
                        guard let entry = atlasStore.glyphEntry(for: scaledFont, glyph: glyph),
                              entry.size.width > 0, entry.size.height > 0 else {
                            continue
                        }
                        let ctPos = glyphRun.positions[i]
                        let baseX: CGFloat
                        let cellOriginPxX: CGFloat
                        let maxBoxSizePx: CGSize?
                        if isIsolated {
                            baseX = segOriginX + (i == 0 ? 0 : (ctPos.x - baseFirstX))
                            cellOriginPxX = (segOriginX * scale).rounded()
                            maxBoxSizePx = canAspectFitSingleIsolated
                                ? CGSize(width: CGFloat(max(1, segColWidth)) * cellWidth * scale, height: cellHeightPx)
                                : nil
                        } else {
                            let colIndex = segCol + (run.utf16Offset + glyphRun.stringIndices[i]) * segColWidth
                            baseX = CGFloat(colIndex) * cellWidth
                            cellOriginPxX = (baseX * scale).rounded()
                            // Also clamp oversized single-cell PUA/symbol glyphs into their cell width
                            let scalarVal = run.shaperRun.utf16Length == 1
                                ? shaped.segment.attributedString.string.unicodeScalars.first?.value
                                : nil
                            let isPrivateUse = scalarVal.map { (0xE000...0xF8FF).contains($0) || (0xF0000...0x10FFFF).contains($0) } ?? false
                            maxBoxSizePx = (isPrivateUse || entry.isColor)
                                ? CGSize(width: CGFloat(max(1, segColWidth)) * cellWidth * scale, height: cellHeightPx)
                                : nil
                        }
                        let baseY = yOffset + ctPos.y
                        let placed = MetalGeometry.placementRectForGlyph(
                            baseOriginPx: CGPoint(x: baseX * scale, y: baseY * scale),
                            bearingPx: entry.bearing,
                            glyphSizePx: entry.size,
                            cellOriginPxX: cellOriginPxX,
                            maxBoxSizePx: maxBoxSizePx,
                            allowSubpixel: false
                        )

                        let (tx0, ty0, tx1, ty1) = MetalGeometry.transformRect(
                            x0: placed.minX, y0: placed.minY,
                            x1: placed.maxX, y1: placed.maxY,
                            renderMode: renderMode, pivotY: pivotY
                        )
                        let atlasSize = Float(entry.atlasKind == .color ? atlasStore.colorAtlas.size : atlasStore.grayscaleAtlas.size)
                        let u0 = Float(entry.region.x) / atlasSize
                        let v0 = Float(entry.region.y) / atlasSize
                        let u1 = Float(entry.region.x + entry.region.width) / atlasSize
                        let v1 = Float(entry.region.y + entry.region.height) / atlasSize
                        let color = entry.isColor ? SIMD4<Float>(1, 1, 1, 1) : textColorSIMD
                        var styleParams = entry.isColor ? colorStyleParams : grayStyleParams
                        if !entry.isColor, !searchSpans.isEmpty {
                            let approxCol = isIsolated ? segCol : (segCol + (run.utf16Offset + glyphRun.stringIndices[i]) * segColWidth)
                            if let matchedSpan = searchSpans.first(where: { $0.columnRange.contains(approxCol) }) {
                                let overlay = matchedSpan.isActive ? activeSearchLinear : inactiveSearchLinear
                                let composited = MetalColorSpace.compositeLinearOver(src: overlay, dst: resolvedBg)
                                styleParams.x = MetalColorSpace.relativeLuminance(composited)
                            }
                        }

                        if let clipped = MetalGeometry.clipRect(tx0, ty0, tx1, ty1, u0, v0, u1, v1, clipRect) {
                            let cell = MetalGeometry.makeTextCell(
                                x0: clipped.x0, y0: clipped.y0, x1: clipped.x1, y1: clipped.y1,
                                u0: clipped.u0, v0: clipped.v0, u1: clipped.u1, v1: clipped.v1,
                                color: color,
                                styleParams: styleParams
                            )
                            switch entry.atlasKind {
                            case .grayscale:
                                grayOutput.append(cell)
                            case .color:
                                colorOutput.append(cell)
                            }
                        }
                    }
                }

                let startColumn = isIsolated ? segCol : (segCol + run.utf16Offset * segColWidth)
                let columnSpan = isIsolated ? segColWidth : (run.shaperRun.utf16Length * segColWidth)
                if columnSpan > 0 {
                    appendDecorationsForRun(
                        attrs: attrs,
                        runFont: runFont as CTFont,
                        startColumn: startColumn,
                        columnSpan: columnSpan,
                        cellWidth: cellWidth,
                        decorationCellWidth: decorationCellWidth,
                        yOffset: yOffset,
                        underlinePosition: underlinePosition,
                        underlineThickness: underlineThickness,
                        scale: scale,
                        terminalView: terminalView,
                        renderMode: renderMode,
                        clipRect: clipRect,
                        pivotY: pivotY,
                        output: &decorationsOutput
                    )
                }
            }
        }
    }

    private func appendDecorationsForRun(
        attrs: [NSAttributedString.Key: Any],
        runFont: CTFont,
        startColumn: Int,
        columnSpan: Int,
        cellWidth: CGFloat,
        decorationCellWidth: CGFloat,
        yOffset: CGFloat,
        underlinePosition: CGFloat,
        underlineThickness: CGFloat,
        scale: CGFloat,
        terminalView: TerminalView,
        renderMode: BufferLine.RenderLineMode,
        clipRect: ClipRect?,
        pivotY: CGFloat,
        output: inout [ColorCell]
    ) {
        let x0 = CGFloat(startColumn) * cellWidth * scale
        let x1 = max(x0 + decorationCellWidth * scale, CGFloat(startColumn + columnSpan) * cellWidth * scale)

        if let rawStyle = attrs[.underlineStyle] as? Int, rawStyle != 0 {
            let style = MetalGeometry.resolveUnderlineStyle(attrs)
            let color = MetalGeometry.colorToSIMD((attrs[.underlineColor] as? TTColor) ?? terminalView.nativeForegroundColor)
            let thickness = underlineThickness * scale
            let segStyle: UnderlineStyle = (style == .double) ? .single : style
            MetalGeometry.appendUnderlineSegments(
                x0: x0, x1: x1, yCenter: (yOffset + underlinePosition) * scale,
                thickness: thickness, color: color, style: segStyle,
                patternScale: scale, renderMode: renderMode, clipRect: clipRect, pivotY: pivotY, output: &output
            )
            if style == .double {
                MetalGeometry.appendUnderlineSegments(
                    x0: x0, x1: x1, yCenter: (yOffset + underlinePosition - underlineThickness - 1) * scale,
                    thickness: thickness, color: color, style: segStyle,
                    patternScale: scale, renderMode: renderMode, clipRect: clipRect, pivotY: pivotY, output: &output
                )
            }
        }

        if let rawStyle = attrs[.strikethroughStyle] as? Int, rawStyle != 0 {
            let style = NSUnderlineStyle(rawValue: rawStyle)
            let color = MetalGeometry.colorToSIMD((attrs[.strikethroughColor] as? TTColor) ?? terminalView.nativeForegroundColor)
            let strikeStyle: UnderlineStyle = style.contains(.patternDot) ? .dotted :
                (style.contains(.patternDash) || style.contains(.patternDashDot) || style.contains(.patternDashDotDot) ? .dashed : .single)
            let strikeThickness = max(round(scale * CTFontGetUnderlineThickness(runFont)) / scale, 0.5)
            let strikePosition = (CTFontGetXHeight(runFont) + strikeThickness) * 0.5
            MetalGeometry.appendUnderlineSegments(
                x0: x0, x1: x1, yCenter: (yOffset + strikePosition) * scale,
                thickness: strikeThickness * scale, color: color, style: strikeStyle,
                patternScale: scale, renderMode: renderMode, clipRect: clipRect, pivotY: pivotY, output: &output
            )
            if style.contains(.double) {
                MetalGeometry.appendUnderlineSegments(
                    x0: x0, x1: x1, yCenter: (yOffset + strikePosition - strikeThickness - 1) * scale,
                    thickness: strikeThickness * scale, color: color, style: strikeStyle,
                    patternScale: scale, renderMode: renderMode, clipRect: clipRect, pivotY: pivotY, output: &output
                )
            }
        }
    }

    private func makeStaticBuffer<T>(_ vertices: [T]) -> (MTLBuffer?, Int) {
        let count = vertices.count
        guard count > 0 else { return (nil, 0) }
        let byteCount = count * MemoryLayout<T>.stride
        guard let buffer = device.makeBuffer(length: byteCount, options: .storageModeShared) else {
            return (nil, 0)
        }
        _ = vertices.withUnsafeBytes { raw in
            memcpy(buffer.contents(), raw.baseAddress!, byteCount)
        }
        return (buffer, count)
    }

    private func makeImageDrawBuffers(_ draws: [ImageDraw]) -> [ImageDrawBuffer] {
        guard !draws.isEmpty else { return [] }
        return draws.compactMap { draw in
            let (buf, count) = makeStaticBuffer(draw.vertices)
            guard let buf, count > 0 else { return nil }
            return ImageDrawBuffer(texture: draw.texture, buffer: buf, vertexCount: count)
        }
    }
}
#endif
