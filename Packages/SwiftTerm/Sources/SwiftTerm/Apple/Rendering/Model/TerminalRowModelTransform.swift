import Foundation
#if canImport(CoreText) && canImport(CoreGraphics)

/// Pure transform-only fast-path updater for `TerminalRowModel.updateTransform` (repositioning
/// placed rows, cursor, preedit, and presented snapshot without re-shaping any row).
enum TerminalRowModelTransformUpdater {
    static func apply(
        to scene: TerminalRenderScene,
        transform: TerminalTransformPresentation,
        sceneRevision: UInt64,
        textContentRevision: inout UInt64
    ) -> (scene: TerminalRenderScene, updatedLayout: TerminalLayoutSnapshot, updatedClipRect: TerminalRect) {
        let oldLayout = scene.layout
        var updatedLayout = oldLayout
        updatedLayout.drawableSize = transform.drawableSize
        updatedLayout.subrowOffset = scene.prefersReducedMotion ? 0.0 : transform.subrowOffset
        updatedLayout.contentInsets = transform.contentInsets
        // Preserve authoritative frame grid (`oldLayout.columns`/`rows`) and recompute viewport scaling/panning.
        updatedLayout.viewportTransform = TerminalViewportTransform.compute(
            gridCols: oldLayout.columns,
            gridRows: oldLayout.rows,
            cellWidthPoints: oldLayout.cellMetrics.widthPoints,
            cellHeightPoints: oldLayout.cellMetrics.heightPoints,
            viewportBoundsPoints: updatedLayout.viewportBoundsPoints,
            contentInsets: transform.contentInsets,
            minViewportScale: transform.minViewportScale,
            manualViewportScale: transform.manualViewportScale,
            requestedPanOffset: transform.panOffset,
            scalePolicy: transform.viewportScalePolicy
        )

        let updatedClipRect = updatedLayout.effectiveClipRect(transformClip: transform.clipRect)
        let deltaPxX = updatedLayout.rowOriginXPixels - oldLayout.rowOriginXPixels
        let deltaPxY = updatedLayout.rowOriginYPixels(viewportRow: 0) - oldLayout.rowOriginYPixels(viewportRow: 0)
        let deltaPtX = Double(deltaPxX) / max(1.0, updatedLayout.scale)
        let deltaPtY = (Double(updatedLayout.drawableSize.height) - Double(updatedLayout.rowOriginYPixels(viewportRow: 0))) / max(1.0, updatedLayout.scale)
            - (Double(oldLayout.drawableSize.height) - Double(oldLayout.rowOriginYPixels(viewportRow: 0))) / max(1.0, oldLayout.scale)
        let allowSubpixel = !scene.prefersReducedMotion && abs(updatedLayout.subrowOffset) > 0.01

        func shiftRect(_ rect: TerminalRect) -> TerminalRect {
            let oldGrid = oldLayout.viewportTransform.viewToGrid(rect)
            let shiftedGrid = TerminalRect(
                x: oldGrid.x + deltaPtX,
                y: oldGrid.y + deltaPtY,
                width: oldGrid.width,
                height: oldGrid.height
            )
            return updatedLayout.viewportTransform.gridToView(shiftedGrid)
        }

        func shiftClip(_ clip: TerminalGPUClipRect?) -> TerminalGPUClipRect? {
            clip.map {
                TerminalGPUClipRect(
                    minX: $0.minX + deltaPxX,
                    minY: $0.minY + deltaPxY,
                    maxX: $0.maxX + deltaPxX,
                    maxY: $0.maxY + deltaPxY
                )
            }
        }

        func shiftQuad(_ quad: TerminalPreparedQuad) -> TerminalPreparedQuad {
            TerminalPreparedQuad(
                x0: quad.x0 + deltaPxX,
                y0: quad.y0 + deltaPxY,
                x1: quad.x1 + deltaPxX,
                y1: quad.y1 + deltaPxY,
                color: quad.color,
                clip: shiftClip(quad.clip)
            )
        }

        func shiftGlyph(_ glyph: TerminalPreparedGlyph) -> TerminalPreparedGlyph {
            var copy = glyph
            copy.originX += deltaPxX
            copy.originY += deltaPxY
            copy.clip = shiftClip(glyph.clip)
            copy.fitBox = shiftClip(glyph.fitBox)
            copy.allowSubpixel = allowSubpixel
            return copy
        }

        let repositionedRows = scene.rows.map { row in
            TerminalPlacedRow(
                content: row.content,
                absoluteRow: row.absoluteRow,
                viewportRow: row.viewportRow,
                rowOriginYPixels: updatedLayout.rowOriginYPixels(viewportRow: row.viewportRow)
            )
        }

        let updatedCursor = scene.cursor.map { c in
            TerminalCursorGeometry(
                col: c.col,
                viewportRow: c.viewportRow,
                style: c.style,
                isFocused: c.isFocused,
                blinks: c.blinks,
                quads: c.quads.map(shiftQuad),
                blockGlyphs: c.blockGlyphs.map(shiftGlyph),
                cursorRectPoints: shiftRect(c.cursorRectPoints)
            )
        }

        let updatedPreedit = scene.preeditOverlay.map { p in
            let geom = TerminalPreeditGeometry(
                text: p.geometry.text,
                anchorCol: p.geometry.anchorCol,
                anchorViewportRow: p.geometry.anchorViewportRow,
                pillRect: shiftRect(p.geometry.pillRect),
                insertionUTF16Offset: p.geometry.insertionUTF16Offset,
                insertionColumnOffset: p.geometry.insertionColumnOffset,
                insertionCaretRect: shiftRect(p.geometry.insertionCaretRect),
                segments: p.geometry.segments.map {
                    TerminalPreeditSegmentGeometry(
                        graphemeIndex: $0.graphemeIndex,
                        utf16Range: $0.utf16Range,
                        displayColumns: $0.displayColumns,
                        rect: shiftRect($0.rect)
                    )
                }
            )
            return TerminalPreeditOverlay(
                quads: p.quads.map(shiftQuad),
                glyphs: p.glyphs.map(shiftGlyph),
                geometry: geom
            )
        }

        var updatedSnapshot = scene.presentedSnapshot
        updatedSnapshot.sceneRevision = sceneRevision
        updatedSnapshot.layout = updatedLayout
        updatedSnapshot.clipRect = updatedClipRect
        if updatedLayout != oldLayout || updatedClipRect != scene.presentedSnapshot.clipRect {
            textContentRevision &+= 1
            updatedSnapshot.textContentRevision = textContentRevision
        }
        updatedSnapshot.visibleLines = updatedSnapshot.visibleLines.map { line in
            var copy = line
            let nextTransform = TerminalPresentedLineTransform.make(
                viewportRow: line.viewportRow,
                renderMode: line.lineTransform.renderMode,
                layout: updatedLayout,
                clipRect: transform.clipRect
            )
            copy.lineTransform = nextTransform
            copy.lineRect = nextTransform.lineRectPoints(layout: updatedLayout)
            return copy
        }
        updatedSnapshot.insertionPointRect = updatedSnapshot.insertionPointRect.map(shiftRect)
        updatedSnapshot.preeditGeometry = updatedPreedit?.geometry

        let updatedScene = TerminalRenderScene(
            revision: sceneRevision,
            sessionID: scene.sessionID,
            bindingGeneration: scene.bindingGeneration,
            contentRevision: scene.contentRevision,
            layoutRevision: scene.layoutRevision,
            appearanceRevision: scene.appearanceRevision,
            interactionRevision: scene.interactionRevision,
            transformRevision: transform.transformRevision,
            layout: updatedLayout,
            clearColor: scene.clearColor,
            clearsDefaultBackground: scene.clearsDefaultBackground,
            rows: repositionedRows,
            imageResources: scene.imageResources,
            cursor: updatedCursor,
            preeditOverlay: updatedPreedit,
            presentedSnapshot: updatedSnapshot,
            updateHint: scene.updateHint,
            accentColor: scene.accentColor,
            prefersReducedMotion: scene.prefersReducedMotion,
            clipRect: transform.clipRect
        )
        return (updatedScene, updatedLayout, updatedClipRect)
    }
}
#endif
