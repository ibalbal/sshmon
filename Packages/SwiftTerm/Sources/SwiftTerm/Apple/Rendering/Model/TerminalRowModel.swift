import Foundation
#if canImport(CoreText) && canImport(CoreGraphics)

/// Platform-independent scene and shaping model (`TerminalRowModeling`) for macOS and iOS.
///
/// Consumes an immutable `TerminalRenderFrame` + `TerminalPresentationState` on the render thread
/// and produces an immutable `TerminalRenderScene` paired atomically with `TerminalPresentedSnapshot`.
/// Has zero knowledge of display links, DEC 2026 gating, GPU backpressure, or live `Terminal`.
public final class TerminalRowModel: TerminalRowModeling {
    private struct LayoutEpochState: Equatable {
        let layoutRevision: UInt64
        let font: TerminalFontDescription
        let scale: Double
        let cellMetrics: TerminalCellMetrics
        let ligaturesEnabled: Bool
        let customProceduralGlyphsEnabled: Bool
        let antiAliasCustomBlockGlyphs: Bool
    }

    private struct PaletteHeadlineState: Equatable {
        let revision: UInt64
        let foreground: TerminalFrameColor
        let background: TerminalFrameColor
        let cursor: TerminalFrameColor?
        let foregroundSource: TerminalColorSource
        let backgroundSource: TerminalColorSource
        let cursorSource: TerminalColorSource
        let explicitAnsiMask: TerminalAnsiOverrideMask
    }

    private struct TextContentSignature: Equatable {
        let sessionID: UInt64
        let bindingGeneration: UInt64
        let contentRevision: UInt64
        let bufferGeneration: UInt64
        let historyTrimmedLines: Int
        let reflowGeneration: UInt64
        let viewportTopLine: Int
        let cols: Int
        let rows: Int
        let firstLineAbsoluteIndex: Int
        let lineIdentities: [UInt64]
        let selection: TerminalSelectionRange?
        let inputAnchor: TerminalInputAnchor
        var layout: TerminalLayoutSnapshot
        var clipRect: TerminalRect
        let ime: TerminalIMEComposition?
    }

    private let rowCache: TerminalRowCache
    private let fontCache: TerminalFontCache
    private let textShaper: TerminalCoreTextShaper
    private let rowShaper: TerminalRowShaper

    private var shapedRowCount: UInt64 = 0
    private var lastLayoutEpochState: LayoutEpochState?
    private var effectiveLayoutEpoch: UInt64 = 0
    private var lastAppearance: TerminalAppearancePresentation?
    private var effectiveAppearanceEpoch: UInt64 = 0
    private var lastPaletteHeadline: PaletteHeadlineState?
    private var effectivePaletteEpoch: UInt64 = 0
    private var lastTextContentSignature: TextContentSignature?
    private var textContentRevision: UInt64 = 0

    public init(maxCacheEntries: Int = 512) {
        self.rowCache = TerminalRowCache(maxEntries: maxCacheEntries)
        self.fontCache = TerminalFontCache()
        self.textShaper = TerminalCoreTextShaper()
        self.rowShaper = TerminalRowShaper(textShaper: self.textShaper)
    }

    public var metrics: TerminalRowModelMetrics {
        TerminalRowModelMetrics(
            rowCacheHits: rowCache.hits,
            rowCacheMisses: rowCache.misses,
            rowCacheEvictions: rowCache.evictions,
            shapedRows: shapedRowCount,
            cachedRowCount: rowCache.count,
            maxCacheEntries: rowCache.maxEntries
        )
    }

    /// Underlying Stage-1 `shapeRow` invocation counter (S7 verification).
    var underlyingShapeRowCallCount: UInt64 {
        rowShaper.shapeRowCallCount
    }

    /// Underlying CoreText `CTLineCreateWithAttributedString` invocation counter (S7 verification).
    var underlyingCoreTextCreateCount: UInt64 {
        textShaper.coreTextCreateCount
    }

    public func buildScene(
        frame: TerminalRenderFrame,
        presentation: TerminalPresentationState,
        sessionID: UInt64,
        bindingGeneration: UInt64,
        sceneRevision: UInt64
    ) -> TerminalRenderScene {
        let baseLayout = presentation.layout.layout
        // S9: `reduceMotion` suppresses fractional sub-row smooth-scroll glide.
        let effectiveSubrowOffset = presentation.accessibility.reduceMotion
            ? 0.0
            : presentation.transform.subrowOffset
        let authoritativeCols = max(1, frame.cols > 0 ? frame.cols : baseLayout.columns)
        let authoritativeRows = max(1, frame.rows > 0 ? frame.rows : baseLayout.rows)
        let boundsPoints = TerminalRect(
            x: 0,
            y: 0,
            width: Double(presentation.transform.drawableSize.width) / max(1.0, baseLayout.scale),
            height: Double(presentation.transform.drawableSize.height) / max(1.0, baseLayout.scale)
        )
        let viewportTransform = TerminalViewportTransform.compute(
            gridCols: authoritativeCols,
            gridRows: authoritativeRows,
            cellWidthPoints: baseLayout.cellMetrics.widthPoints,
            cellHeightPoints: baseLayout.cellMetrics.heightPoints,
            viewportBoundsPoints: boundsPoints,
            contentInsets: presentation.transform.contentInsets,
            minViewportScale: presentation.transform.minViewportScale,
            manualViewportScale: presentation.transform.manualViewportScale,
            requestedPanOffset: presentation.transform.panOffset,
            scalePolicy: presentation.transform.viewportScalePolicy
        )
        let effectiveLayout = TerminalLayoutSnapshot(
            revision: baseLayout.revision,
            drawableSize: presentation.transform.drawableSize,
            scale: baseLayout.scale,
            cellMetrics: baseLayout.cellMetrics,
            columns: authoritativeCols,
            rows: authoritativeRows,
            contentInsets: presentation.transform.contentInsets,
            subrowOffset: effectiveSubrowOffset,
            viewportTransform: viewportTransform
        )
        var effectiveLayoutPresentation = presentation.layout
        effectiveLayoutPresentation.layout = effectiveLayout
        let effectiveClipRect = effectiveLayout.effectiveClipRect(transformClip: presentation.transform.clipRect)

        let cols = authoritativeCols

        let layoutKeyRevision = advanceLayoutEpochIfNeeded(effectiveLayoutPresentation)
        let appearanceKeyRevision = advanceAppearanceEpochIfNeeded(presentation.appearance)
        let paletteKeyRevision = advancePaletteEpochIfNeeded(frame.palette)

        let colorResolver = TerminalColorResolver(
            palette: frame.palette,
            appearance: presentation.appearance,
            accessibility: presentation.accessibility,
            reverseVideo: frame.modes.reverseVideo
        )
        let indexedImages = TerminalImagePlacementBuilder.IndexedFrameImages(frameImages: frame.images)

        // S7: Logical ligature-break cursor comes strictly from independent `frame.inputAnchor`
        // (NEVER visible `frame.cursor`), so hidden-cursor programs still break ligatures at logical cursor.
        let logicalCursorAbsRow: Int? = frame.inputAnchor.isPendingWrap ? nil : frame.inputAnchor.bufferRow
        let logicalCursorCol: Int? = frame.inputAnchor.isPendingWrap ? nil : frame.inputAnchor.col

        var placedRows: [TerminalPlacedRow] = []
        placedRows.reserveCapacity(frame.lines.count)
        var lineTransforms: [TerminalPresentedLineTransform] = []
        lineTransforms.reserveCapacity(frame.lines.count)

        for (index, line) in frame.lines.enumerated() {
            let absoluteRow = frame.firstLineAbsoluteIndex + index
            let viewportRow = absoluteRow - frame.scroll.topLine
            let lineTransform = TerminalPresentedLineTransform.make(
                viewportRow: viewportRow,
                renderMode: line.renderMode,
                layout: effectiveLayout,
                clipRect: presentation.transform.clipRect
            )
            lineTransforms.append(lineTransform)

            let cursorColOnRow: Int? = (logicalCursorAbsRow == absoluteRow) ? logicalCursorCol : nil
            let ligatureBreakCols = TerminalRowGeometry.ligatureBreakColumns(
                for: line,
                cols: cols,
                cursorCol: cursorColOnRow,
                ligaturesEnabled: effectiveLayoutPresentation.ligaturesEnabled
            )
            let selectionCols = TerminalRowGeometry.selectionColumns(
                forAbsoluteRow: absoluteRow,
                cols: cols,
                selection: frame.selection
            )
            let searchSpans = TerminalRowGeometry.searchSpans(
                forAbsoluteRow: absoluteRow,
                cols: cols,
                highlights: frame.searchHighlights,
                currentHighlight: frame.currentSearchHighlight
            )
            let hoveredLinkCols: Range<Int>? = (presentation.interaction.hoveredLink?.absoluteRow == absoluteRow)
                ? presentation.interaction.hoveredLink?.columns
                : nil

            let rowImages = TerminalImagePlacementBuilder.buildRowImages(
                line: line,
                absoluteRow: absoluteRow,
                cols: cols,
                indexedImages: indexedImages,
                layout: effectiveLayout
            )

            // S7 Stage-1 key: ONLY text identity, columns, layout/font epoch, and logical ligature break!
            let shapeKey = TerminalRowShapeCacheKey(
                lineIdentity: line.identity,
                cols: cols,
                layoutRevision: layoutKeyRevision,
                ligatureBreakColumns: ligatureBreakCols
            )

            // S7 Stage-2 visual overlay key: dynamic colors, selection, search, hover, images.
            // Dynamic viewport clipping is enforced uniformly by GPU hardware scissor.
            let overlaySignature = TerminalRowVisualOverlaySignature(
                appearanceEpoch: appearanceKeyRevision,
                paletteEpoch: paletteKeyRevision,
                ligatureBreakColumns: ligatureBreakCols,
                selectionColumns: selectionCols,
                searchSpans: searchSpans,
                hoveredLinkColumns: hoveredLinkCols,
                linkModifierActive: presentation.interaction.linkModifierActive,
                reverseVideo: frame.modes.reverseVideo,
                increasedContrast: presentation.accessibility.increasedContrast,
                reduceTransparency: presentation.accessibility.reduceTransparency,
                differentiateWithoutColor: presentation.accessibility.differentiateWithoutColor,
                rowImageSignature: rowImages.signature
            )

            let preparedRow: TerminalPreparedRow
            if let cached = rowCache.lookup(shapeKey) {
                if cached.lastVisualSignature == overlaySignature {
                    preparedRow = cached.lastPreparedRow
                } else {
                    // Stage-2 pure recolor/overlay update — ZERO `shapeRow` / ZERO CoreText calls!
                    let rematerialized = TerminalRowMaterializer.materializeRow(
                        template: cached.template,
                        layout: effectiveLayout,
                        colorResolver: colorResolver,
                        overlaySignature: overlaySignature,
                        underImages: rowImages.underImages,
                        placeholderImages: rowImages.placeholderImages,
                        overImages: rowImages.overImages
                    )
                    rowCache.updateMaterializedRow(rematerialized, visualSignature: overlaySignature, for: shapeKey)
                    preparedRow = rematerialized
                }
            } else {
                let template = rowShaper.shapeRow(
                    line: line,
                    cols: cols,
                    layoutPresentation: effectiveLayoutPresentation,
                    ligatureBreakColumns: ligatureBreakCols,
                    fontCache: fontCache
                )
                shapedRowCount &+= 1
                let materialized = TerminalRowMaterializer.materializeRow(
                    template: template,
                    layout: effectiveLayout,
                    colorResolver: colorResolver,
                    overlaySignature: overlaySignature,
                    underImages: rowImages.underImages,
                    placeholderImages: rowImages.placeholderImages,
                    overImages: rowImages.overImages
                )
                rowCache.insert(
                    TerminalCachedRowEntry(
                        template: template,
                        lastVisualSignature: overlaySignature,
                        lastPreparedRow: materialized
                    ),
                    for: shapeKey
                )
                preparedRow = materialized
            }

            placedRows.append(
                TerminalPlacedRow(
                    content: preparedRow,
                    absoluteRow: absoluteRow,
                    viewportRow: viewportRow,
                    rowOriginYPixels: lineTransform.rowOriginYPixels
                )
            )
        }

        let cursorLineTransform: TerminalPresentedLineTransform? = frame.cursor.flatMap { cur in
            let idx = (frame.scroll.topLine + cur.row) - frame.firstLineAbsoluteIndex
            return (idx >= 0 && idx < lineTransforms.count) ? lineTransforms[idx] : nil
        }
        let cursorGeometry = TerminalOverlayBuilder.buildCursor(
            frame: frame,
            layout: effectiveLayout,
            lineTransform: cursorLineTransform,
            clipRect: effectiveClipRect,
            fontDescription: effectiveLayoutPresentation.font,
            colorResolver: colorResolver,
            interaction: presentation.interaction,
            accessibility: presentation.accessibility,
            customProceduralGlyphsEnabled: effectiveLayoutPresentation.customProceduralGlyphsEnabled,
            antiAliasCustomBlockGlyphs: effectiveLayoutPresentation.antiAliasCustomBlockGlyphs,
            fontCache: fontCache,
            textShaper: textShaper
        )

        let anchorLineTransform: TerminalPresentedLineTransform? = {
            let idx = frame.inputAnchor.bufferRow - frame.firstLineAbsoluteIndex
            return (idx >= 0 && idx < lineTransforms.count) ? lineTransforms[idx] : nil
        }()
        let preeditOverlay = TerminalIMEGeometryBuilder.build(
            ime: presentation.interaction.ime,
            inputAnchor: frame.inputAnchor,
            layout: effectiveLayout,
            anchorLineTransform: anchorLineTransform,
            clipRect: effectiveClipRect,
            fontDescription: effectiveLayoutPresentation.font,
            colorResolver: colorResolver,
            accessibility: presentation.accessibility,
            fontCache: fontCache,
            textShaper: textShaper
        )

        let currentTextRev = advanceTextContentRevisionIfNeeded(
            frame: frame,
            layout: effectiveLayout,
            clipRect: effectiveClipRect,
            ime: presentation.interaction.ime,
            sessionID: sessionID,
            bindingGeneration: bindingGeneration
        )

        let snapshot = TerminalPresentedSnapshotBuilder.build(
            frame: frame,
            layout: effectiveLayout,
            lineTransforms: lineTransforms,
            clipRect: effectiveClipRect,
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            sceneRevision: sceneRevision,
            textContentRevision: currentTextRev,
            preeditGeometry: preeditOverlay?.geometry
        )

        return TerminalRenderScene(
            revision: sceneRevision,
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            contentRevision: frame.updateHint.contentRevision,
            layoutRevision: presentation.layout.layoutRevision,
            appearanceRevision: presentation.appearance.appearanceRevision,
            interactionRevision: presentation.interaction.interactionRevision,
            transformRevision: presentation.transform.transformRevision,
            layout: effectiveLayout,
            clearColor: colorResolver.clearColor,
            clearsDefaultBackground: colorResolver.effectiveClearsDefaultBackground,
            rows: placedRows,
            imageResources: frame.images.resources,
            cursor: cursorGeometry,
            preeditOverlay: preeditOverlay,
            presentedSnapshot: snapshot,
            updateHint: frame.updateHint,
            accentColor: colorResolver.accentColor,
            prefersReducedMotion: presentation.accessibility.reduceMotion,
            clipRect: presentation.transform.clipRect
        )
    }

    public func updateTransform(
        for scene: TerminalRenderScene,
        transform: TerminalTransformPresentation,
        sceneRevision: UInt64
    ) -> TerminalRenderScene {
        let result = TerminalRowModelTransformUpdater.apply(
            to: scene,
            transform: transform,
            sceneRevision: sceneRevision,
            textContentRevision: &textContentRevision
        )
        lastTextContentSignature?.layout = result.updatedLayout
        lastTextContentSignature?.clipRect = result.updatedClipRect
        return result.scene
    }

    public func invalidateAll() {
        rowCache.removeAll()
        rowShaper.reset()
        fontCache.reset()
        lastLayoutEpochState = nil
        lastAppearance = nil
        lastPaletteHeadline = nil
        lastTextContentSignature = nil
    }

    // MARK: - Defensive Epoch Tracking

    private func advanceLayoutEpochIfNeeded(_ lp: TerminalLayoutPresentation) -> UInt64 {
        let state = LayoutEpochState(
            layoutRevision: lp.layoutRevision,
            font: lp.font,
            scale: lp.layout.scale,
            cellMetrics: lp.layout.cellMetrics,
            ligaturesEnabled: lp.ligaturesEnabled,
            customProceduralGlyphsEnabled: lp.customProceduralGlyphsEnabled,
            antiAliasCustomBlockGlyphs: lp.antiAliasCustomBlockGlyphs
        )
        if lastLayoutEpochState != state {
            lastLayoutEpochState = state
            effectiveLayoutEpoch &+= 1
        }
        return effectiveLayoutEpoch
    }

    private func advanceAppearanceEpochIfNeeded(_ appearance: TerminalAppearancePresentation) -> UInt64 {
        if lastAppearance != appearance {
            lastAppearance = appearance
            effectiveAppearanceEpoch &+= 1
        }
        return effectiveAppearanceEpoch
    }

    private func advancePaletteEpochIfNeeded(_ palette: TerminalFramePalette) -> UInt64 {
        let state = PaletteHeadlineState(
            revision: palette.revision,
            foreground: palette.foreground,
            background: palette.background,
            cursor: palette.cursor,
            foregroundSource: palette.foregroundSource,
            backgroundSource: palette.backgroundSource,
            cursorSource: palette.cursorSource,
            explicitAnsiMask: palette.explicitAnsiMask
        )
        if lastPaletteHeadline != state {
            lastPaletteHeadline = state
            effectivePaletteEpoch &+= 1
        }
        return effectivePaletteEpoch
    }

    private func advanceTextContentRevisionIfNeeded(
        frame: TerminalRenderFrame,
        layout: TerminalLayoutSnapshot,
        clipRect: TerminalRect,
        ime: TerminalIMEComposition?,
        sessionID: UInt64,
        bindingGeneration: UInt64
    ) -> UInt64 {
        let sig = TextContentSignature(
            sessionID: sessionID,
            bindingGeneration: bindingGeneration,
            contentRevision: frame.updateHint.contentRevision,
            bufferGeneration: frame.updateHint.bufferGeneration,
            historyTrimmedLines: frame.updateHint.historyTrimmedLines,
            reflowGeneration: frame.updateHint.reflowGeneration,
            viewportTopLine: frame.scroll.topLine,
            cols: frame.cols,
            rows: frame.rows,
            firstLineAbsoluteIndex: frame.firstLineAbsoluteIndex,
            lineIdentities: frame.lines.map(\.identity),
            selection: frame.selection,
            inputAnchor: frame.inputAnchor,
            layout: layout,
            clipRect: clipRect,
            ime: ime
        )
        if lastTextContentSignature != sig {
            lastTextContentSignature = sig
            textContentRevision &+= 1
        }
        return textContentRevision
    }
}
#endif
