import Foundation

/// Stage-2 pure color & overlay materializer (S7 / S3 / S9).
///
/// Consumes a cached `TerminalShapedRowTemplate` and applies palette, theme/appearance,
/// accent color, selection, search highlights, hyperlink hover, clip rect, and row images
/// with ZERO CoreText shaping and ZERO `shapeRow` calls.
enum TerminalRowMaterializer {
    static func materializeRow(
        template: TerminalShapedRowTemplate,
        layout: TerminalLayoutSnapshot,
        colorResolver: TerminalColorResolver,
        overlaySignature: TerminalRowVisualOverlaySignature,
        underImages: [TerminalPreparedImageDraw],
        placeholderImages: [TerminalPreparedImageDraw],
        overImages: [TerminalPreparedImageDraw]
    ) -> TerminalPreparedRow {
        let cellWidthPx = layout.cellMetrics.widthPixels
        let cellHeightPx = layout.cellMetrics.heightPixels
        let scale = layout.scale
        let renderMode = template.renderMode
        let pivotY = template.pivotY
        let effectiveClip = intersectClip(template.decClipRect, overlaySignature.rowLocalClipRect)

        let selRange = overlaySignature.selectionColumns
        let hoveredLinkCols = overlaySignature.hoveredLinkColumns
        let linkPolicy = colorResolver.appearance.linkPolicy
        let linkMod = overlaySignature.linkModifierActive

        let cells = template.cells
        var foregrounds: [TerminalLinearColor] = []
        var bgLuminances: [Float] = []
        foregrounds.reserveCapacity(cells.count)
        bgLuminances.reserveCapacity(cells.count)

        var backgroundQuads: [TerminalPreparedQuad] = []
        var decorationQuads: [TerminalPreparedQuad] = []

        var runStartCol: Int?
        var runEndCol = 0
        var runColor: TerminalLinearColor = .clear

        func flushBgRun() {
            guard let start = runStartCol, runEndCol > start else { return }
            let x0 = Double(start) * cellWidthPx
            let x1 = Double(runEndCol) * cellWidthPx
            if let quad = TerminalRowGeometry.makeTransformedQuad(
                x0: x0, y0: 0, x1: x1, y1: cellHeightPx,
                color: runColor, renderMode: renderMode, pivotY: pivotY, clipRect: effectiveClip
            ) {
                backgroundQuads.append(quad)
            }
            runStartCol = nil
        }

        let metrics = layout.cellMetrics
        let underlineThickPx = max(1.0, (metrics.underlineThicknessPoints * scale).rounded())
        let underlineCenterYPx = (metrics.baselinePoints - metrics.underlineOffsetPoints) * scale

        for cell in cells {
            let colors = colorResolver.resolveCellColors(cell.attribute)
            var foreground = colors.foreground

            if colors.drawsBackgroundQuad {
                if runStartCol != nil, runEndCol == cell.col, runColor == colors.background {
                    runEndCol = cell.col + cell.span
                } else {
                    flushBgRun()
                    runStartCol = cell.col
                    runEndCol = cell.col + cell.span
                    runColor = colors.background
                }
            } else {
                flushBgRun()
            }

            let cellRange = cell.col..<(cell.col + cell.span)
            let isSelected = selRange.map { $0.overlaps(cellRange) } ?? false
            var bgResolved = colorResolver.effectiveDefaultBackground
            if colors.drawsBackgroundQuad {
                bgResolved = MetalColorSpace.compositeLinearOver(src: colors.background, dst: bgResolved)
            }
            if isSelected {
                bgResolved = MetalColorSpace.compositeLinearOver(src: colorResolver.selectionColor, dst: bgResolved)
            }
            if let hit = overlaySignature.searchSpans.first(where: { $0.columnRange.contains(cell.col) }) {
                let overlay = hit.isCurrent
                    ? colorResolver.currentSearchHighlightColor
                    : colorResolver.searchHighlightColor
                bgResolved = MetalColorSpace.compositeLinearOver(src: overlay, dst: bgResolved)
                if !colors.isInvisible {
                    foreground = colorResolver.searchForeground(foreground, over: bgResolved)
                }
            }
            foregrounds.append(foreground)
            bgLuminances.append(bgResolved.relativeLuminance)

            let isHovered = hoveredLinkCols.map { $0.overlaps(cellRange) } ?? false
            let isLinkActive: Bool
            switch linkPolicy {
            case .always:
                isLinkActive = cell.hasHyperlink
            case .alwaysWithModifier:
                isLinkActive = linkMod && cell.hasHyperlink
            case .hover:
                isLinkActive = isHovered
            case .hoverWithModifier:
                isLinkActive = linkMod && isHovered
            }

            let style = cell.attribute.style
            let hasUnderline = style.contains(.underline) || isLinkActive
            let hasStrike = style.contains(.crossedOut)
            if hasUnderline || hasStrike {
                let x0 = Double(cell.col) * cellWidthPx
                let x1 = Double(cell.col + cell.span) * cellWidthPx
                if hasUnderline {
                    let variant: UnderlineStyle
                    let color: TerminalLinearColor
                    if isLinkActive && !style.contains(.underline) {
                        variant = .dashed
                        // S9: system accentColor visibly styles actively hovered links without re-shaping.
                        color = isHovered ? colorResolver.accentColor : colorResolver.linkColor
                    } else {
                        variant = cell.attribute.underlineStyle == .none ? .single : cell.attribute.underlineStyle
                        color = colors.underlineColor ?? colors.foreground
                    }
                    TerminalRowGeometry.appendLineDecoration(
                        x0: x0, x1: x1, yCenter: underlineCenterYPx, thickness: underlineThickPx,
                        color: color, style: variant == .double ? .single : variant,
                        scale: scale, renderMode: renderMode, pivotY: pivotY, clipRect: effectiveClip,
                        output: &decorationQuads
                    )
                    if variant == .double {
                        TerminalRowGeometry.appendLineDecoration(
                            x0: x0, x1: x1, yCenter: underlineCenterYPx - underlineThickPx - scale,
                            thickness: underlineThickPx, color: color, style: .single,
                            scale: scale, renderMode: renderMode, pivotY: pivotY, clipRect: effectiveClip,
                            output: &decorationQuads
                        )
                    }
                }
                if hasStrike, let strikeY = cell.strikeYPx, let strikeThick = cell.strikeThicknessPx {
                    TerminalRowGeometry.appendLineDecoration(
                        x0: x0, x1: x1, yCenter: strikeY, thickness: strikeThick,
                        color: colors.foreground, style: .single,
                        scale: scale, renderMode: renderMode, pivotY: pivotY, clipRect: effectiveClip,
                        output: &decorationQuads
                    )
                }
            }
        }
        flushBgRun()

        // Selection & search highlight quads (normal + current + differentiateWithoutColor).
        appendSelectionAndSearchOverlays(
            overlaySignature: overlaySignature,
            colorResolver: colorResolver,
            cellWidthPx: cellWidthPx,
            cellHeightPx: cellHeightPx,
            scale: scale,
            renderMode: renderMode,
            pivotY: pivotY,
            clipRect: effectiveClip,
            backgroundQuads: &backgroundQuads,
            decorationQuads: &decorationQuads
        )

        // Materialize glyphs with resolved foreground color, background luminance, and clip rect (ZERO shaping!).
        var glyphs: [TerminalPreparedGlyph] = []
        glyphs.reserveCapacity(template.glyphs.count)
        for gt in template.glyphs {
            let idx = gt.cellIndex
            let fgColor = gt.isColorHint ? .white : foregrounds[idx]
            let bgLum = bgLuminances[idx]
            let glyphClip = intersectClip(gt.decClipRect, overlaySignature.rowLocalClipRect)
            glyphs.append(
                TerminalPreparedGlyph(
                    key: gt.key,
                    originX: gt.originX,
                    originY: gt.originY,
                    explicitWidth: gt.explicitWidth,
                    explicitHeight: gt.explicitHeight,
                    color: fgColor,
                    backgroundLuminance: bgLum,
                    bypassStemWeight: gt.bypassStemWeight,
                    fitBox: gt.fitBox,
                    allowSubpixel: false,
                    renderMode: gt.renderMode,
                    clip: glyphClip
                )
            )
        }

        let finalUnder = clipImages(underImages, to: overlaySignature.rowLocalClipRect)
        let finalPlaceholder = clipImages(placeholderImages, to: overlaySignature.rowLocalClipRect)
        let finalOver = clipImages(overImages, to: overlaySignature.rowLocalClipRect)

        return TerminalPreparedRow(
            identity: template.identity,
            layoutRevision: template.layoutRevision,
            appearanceRevision: colorResolver.appearance.appearanceRevision,
            renderMode: renderMode,
            backgroundQuads: backgroundQuads,
            glyphs: glyphs,
            decorationQuads: decorationQuads,
            underImages: finalUnder,
            placeholderImages: finalPlaceholder,
            overImages: finalOver,
            ligatureBreakColumns: template.ligatureBreakColumns,
            hasSelection: overlaySignature.selectionColumns != nil,
            hasSearchHighlight: !overlaySignature.searchSpans.isEmpty
        )
    }

    private static func appendSelectionAndSearchOverlays(
        overlaySignature: TerminalRowVisualOverlaySignature,
        colorResolver: TerminalColorResolver,
        cellWidthPx: Double,
        cellHeightPx: Double,
        scale: Double,
        renderMode: BufferLine.RenderLineMode,
        pivotY: Double,
        clipRect: TerminalGPUClipRect?,
        backgroundQuads: inout [TerminalPreparedQuad],
        decorationQuads: inout [TerminalPreparedQuad]
    ) {
        if let sel = overlaySignature.selectionColumns, sel.upperBound > sel.lowerBound {
            let x0 = Double(sel.lowerBound) * cellWidthPx
            let x1 = Double(sel.upperBound) * cellWidthPx
            if let quad = TerminalRowGeometry.makeTransformedQuad(
                x0: x0, y0: 0, x1: x1, y1: cellHeightPx,
                color: colorResolver.selectionColor, renderMode: renderMode, pivotY: pivotY, clipRect: clipRect
            ) {
                backgroundQuads.append(quad)
            }
            if overlaySignature.differentiateWithoutColor {
                let ruleH = max(1.0, (1.5 * scale).rounded())
                if let rule = TerminalRowGeometry.makeTransformedQuad(
                    x0: x0, y0: 0, x1: x1, y1: ruleH,
                    color: colorResolver.effectiveDefaultForeground,
                    renderMode: renderMode, pivotY: pivotY, clipRect: clipRect
                ) {
                    decorationQuads.append(rule)
                }
            }
        }

        let borderThickness = max(1.0, ((overlaySignature.differentiateWithoutColor ? 2.0 : 1.5) * scale).rounded())
        let insetY = min(1.0 * scale, cellHeightPx * 0.1)
        for span in overlaySignature.searchSpans where span.upperBound > span.lowerBound {
            let x0 = Double(span.lowerBound) * cellWidthPx
            let x1 = Double(span.upperBound) * cellWidthPx
            let y0 = insetY
            let y1 = max(y0 + 1.0, cellHeightPx - insetY)
            let fillColor = span.isCurrent
                ? colorResolver.currentSearchHighlightColor
                : colorResolver.searchHighlightColor
            if let fill = TerminalRowGeometry.makeTransformedQuad(
                x0: x0, y0: y0, x1: x1, y1: y1,
                color: fillColor, renderMode: renderMode, pivotY: pivotY, clipRect: clipRect
            ) {
                backgroundQuads.append(fill)
            }

            if span.isCurrent {
                let edges: [(Double, Double, Double, Double)] = [
                    (x0, y0, x1, min(y1, y0 + borderThickness)),
                    (x0, max(y0, y1 - borderThickness), x1, y1),
                    (x0, y0 + borderThickness, min(x1, x0 + borderThickness), max(y0 + borderThickness, y1 - borderThickness)),
                    (max(x0, x1 - borderThickness), y0 + borderThickness, x1, max(y0 + borderThickness, y1 - borderThickness))
                ]
                for edge in edges where edge.2 > edge.0 && edge.3 > edge.1 {
                    if let q = TerminalRowGeometry.makeTransformedQuad(
                        x0: edge.0, y0: edge.1, x1: edge.2, y1: edge.3,
                        color: colorResolver.currentSearchBorderColor,
                        renderMode: renderMode, pivotY: pivotY, clipRect: clipRect
                    ) {
                        decorationQuads.append(q)
                    }
                }
            } else if overlaySignature.differentiateWithoutColor {
                let barH = max(1.0, scale.rounded())
                if let bar = TerminalRowGeometry.makeTransformedQuad(
                    x0: x0, y0: y0, x1: x1, y1: min(y1, y0 + barH),
                    color: colorResolver.effectiveDefaultForeground,
                    renderMode: renderMode, pivotY: pivotY, clipRect: clipRect
                ) {
                    decorationQuads.append(bar)
                }
            }
        }
    }

    private static func intersectClip(
        _ a: TerminalGPUClipRect?,
        _ b: TerminalGPUClipRect?
    ) -> TerminalGPUClipRect? {
        switch (a, b) {
        case (nil, nil): return nil
        case (let x?, nil): return x
        case (nil, let y?): return y
        case (let x?, let y?):
            let minX = max(x.minX, y.minX)
            let minY = max(x.minY, y.minY)
            let maxX = max(minX, min(x.maxX, y.maxX))
            let maxY = max(minY, min(x.maxY, y.maxY))
            return TerminalGPUClipRect(minX: minX, minY: minY, maxX: maxX, maxY: maxY)
        }
    }

    private static func clipImages(
        _ draws: [TerminalPreparedImageDraw],
        to clip: TerminalGPUClipRect?
    ) -> [TerminalPreparedImageDraw] {
        guard let clip, !draws.isEmpty else { return draws }
        return draws.compactMap { draw in
            guard let clipped = TerminalRowGeometry.clipUVRect(
                x0: draw.rectX0, y0: draw.rectY0, x1: draw.rectX1, y1: draw.rectY1,
                u0: draw.uvX0, v0: draw.uvY0, u1: draw.uvX1, v1: draw.uvY1,
                clip: clip
            ) else {
                return nil
            }
            return TerminalPreparedImageDraw(
                placementID: draw.placementID,
                resourceKey: draw.resourceKey,
                rectX0: clipped.x0, rectY0: clipped.y0,
                rectX1: clipped.x1, rectY1: clipped.y1,
                uvX0: clipped.u0, uvY0: clipped.v0,
                uvX1: clipped.u1, uvY1: clipped.v1,
                zIndex: draw.zIndex,
                isPlaceholder: draw.isPlaceholder,
                preserveAspectRatio: draw.preserveAspectRatio,
                clip: intersectClip(draw.clip, clip)
            )
        }
    }
}
