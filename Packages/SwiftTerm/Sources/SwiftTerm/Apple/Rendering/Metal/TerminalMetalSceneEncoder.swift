#if canImport(Metal)
import Foundation
import Metal
import simd

/// Stateless Metal render-pass encoder shared identically by screen rendering (`submit`)
/// and deterministic offscreen screenshots (`captureOffscreen`).
enum TerminalMetalSceneEncoder {
    struct EncodedResources {
        var buffers: [MTLBuffer] = []
        var bufferPoolGeneration: UInt64 = 0
        var pinnedImageKeys: [ImageTextureCacheKey] = []
        var retainedTextures: [MTLTexture] = []
        var hadImageBudgetBackpressure: Bool = false
        var hadPendingAsyncImages: Bool = false
    }

    struct ImageBatch {
        let zIndex: Int
        let placementID: UInt64
        let texture: MTLTexture
        let vertices: [TerminalGPUGlyphVertex]
    }

    static func encode(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        viewportSize: TerminalPixelSize,
        pipelines: MetalPipelineSet,
        atlasManager: TerminalGlyphAtlasManager,
        imageCache: TerminalImageTextureCache,
        bufferPool: TerminalMetalBufferPool,
        encoder: MTLRenderCommandEncoder,
        allowAsyncImageDecode: Bool
    ) -> EncodedResources? {
        let viewport = viewportSize.simd
        guard let scissorRect = resolveScissorRect(
            clipRectPoints: scene.presentedSnapshot.clipRect,
            backingScale: scene.layout.scale,
            viewportSize: viewportSize
        ) else {
            return EncodedResources(
                buffers: [],
                bufferPoolGeneration: bufferPool.currentDeviceGeneration,
                pinnedImageKeys: [],
                retainedTextures: [],
                hadImageBudgetBackpressure: false,
                hadPendingAsyncImages: false
            )
        }
        let rowOriginX = scene.layout.rowOriginXPixels
        let cellHeightPx = Float(scene.layout.cellMetrics.cellHeightPx)

        var backgroundCells: [TerminalGPUColorCell] = []
        var decorationCells: [TerminalGPUColorCell] = []
        var grayCellsByPage: [Int: [TerminalGPUTextCell]] = [:]
        var colorCellsByPage: [Int: [TerminalGPUTextCell]] = [:]
        var underImages: [ImageBatch] = []
        var placeholderImages: [ImageBatch] = []
        var overImages: [ImageBatch] = []
        var pinnedImageKeys: [ImageTextureCacheKey] = []
        var retainedTextures: [MTLTexture] = atlasManager.retainedPageTextures()
        var hadImageBudgetBackpressure = false
        var hadPendingAsyncImages = false

        for placed in scene.rows {
            let row = placed.content
            let offsetX = rowOriginX
            let offsetY = placed.rowOriginYPixels

            for quad in row.backgroundQuads {
                appendQuad(quad, offsetX: offsetX, offsetY: offsetY, into: &backgroundCells)
            }
            appendImageDraws(
                row.underImages, scene: scene, offsetX: offsetX, offsetY: offsetY,
                imageCache: imageCache, allowAsyncDecode: allowAsyncImageDecode,
                into: &underImages, pinnedKeys: &pinnedImageKeys, retainedTextures: &retainedTextures,
                hadBackpressure: &hadImageBudgetBackpressure, hadPendingAsync: &hadPendingAsyncImages
            )
            for glyph in row.glyphs {
                appendGlyphCell(
                    glyph, offsetX: offsetX, offsetY: offsetY, cellHeightPx: cellHeightPx,
                    atlasManager: atlasManager, grayByPage: &grayCellsByPage, colorByPage: &colorCellsByPage
                )
            }
            for quad in row.decorationQuads {
                appendQuad(quad, offsetX: offsetX, offsetY: offsetY, into: &decorationCells)
            }
            appendImageDraws(
                row.placeholderImages, scene: scene, offsetX: offsetX, offsetY: offsetY,
                imageCache: imageCache, allowAsyncDecode: allowAsyncImageDecode,
                into: &placeholderImages, pinnedKeys: &pinnedImageKeys, retainedTextures: &retainedTextures,
                hadBackpressure: &hadImageBudgetBackpressure, hadPendingAsync: &hadPendingAsyncImages
            )
            appendImageDraws(
                row.overImages, scene: scene, offsetX: offsetX, offsetY: offsetY,
                imageCache: imageCache, allowAsyncDecode: allowAsyncImageDecode,
                into: &overImages, pinnedKeys: &pinnedImageKeys, retainedTextures: &retainedTextures,
                hadBackpressure: &hadImageBudgetBackpressure, hadPendingAsync: &hadPendingAsyncImages
            )
        }

        // Overlay quads & glyphs (cursor & IME preedit are already in drawable bottom-left pixel space).
        var overlayColorCells: [TerminalGPUColorCell] = []
        var overlayGrayByPage: [Int: [TerminalGPUTextCell]] = [:]
        var overlayColorByPage: [Int: [TerminalGPUTextCell]] = [:]

        if let cursor = scene.cursor, (!cursor.blinks || cursorBlinkOn) {
            for quad in cursor.quads {
                appendQuad(quad, offsetX: 0, offsetY: 0, into: &overlayColorCells)
            }
            for glyph in cursor.blockGlyphs {
                appendGlyphCell(
                    glyph, offsetX: 0, offsetY: 0, cellHeightPx: cellHeightPx,
                    atlasManager: atlasManager, grayByPage: &overlayGrayByPage, colorByPage: &overlayColorByPage
                )
            }
        }
        if let preedit = scene.preeditOverlay {
            for quad in preedit.quads {
                appendQuad(quad, offsetX: 0, offsetY: 0, into: &overlayColorCells)
            }
            for glyph in preedit.glyphs {
                appendGlyphCell(
                    glyph, offsetX: 0, offsetY: 0, cellHeightPx: cellHeightPx,
                    atlasManager: atlasManager, grayByPage: &overlayGrayByPage, colorByPage: &overlayColorByPage
                )
            }
        }

        // Sort image batches globally across ALL rows by (zIndex, placementID) so cross-row overlaps obey zIndex.
        let sortImages: (ImageBatch, ImageBatch) -> Bool = { lhs, rhs in
            if lhs.zIndex != rhs.zIndex { return lhs.zIndex < rhs.zIndex }
            return lhs.placementID < rhs.placementID
        }
        underImages.sort(by: sortImages)
        placeholderImages.sort(by: sortImages)
        overImages.sort(by: sortImages)

        // Encode all passes in exact canonical Z-order.
        var resources = EncodedResources(
            buffers: [],
            bufferPoolGeneration: bufferPool.currentDeviceGeneration,
            pinnedImageKeys: pinnedImageKeys,
            retainedTextures: retainedTextures,
            hadImageBudgetBackpressure: hadImageBudgetBackpressure,
            hadPendingAsyncImages: hadPendingAsyncImages
        )
        let viewportTranslate = scene.layout.viewportTransform.metalViewportTranslate(
            drawableHeightPixels: viewport.y,
            backingScale: scene.layout.scale
        )
        var transform = TerminalGPURowTransform(
            viewport: viewport,
            rowOffset: .zero,
            viewportTranslate: viewportTranslate,
            viewportScale: Float(scene.layout.viewportTransform.scale)
        )
        encoder.setScissorRect(scissorRect)

        guard drawColorCells(backgroundCells, pipeline: pipelines.cellColorPipeline, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawImages(underImages, pipelines: pipelines, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawGlyphPages(grayCellsByPage, isColor: false, pipelines: pipelines, atlasManager: atlasManager, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawGlyphPages(colorCellsByPage, isColor: true, pipelines: pipelines, atlasManager: atlasManager, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawColorCells(decorationCells, pipeline: pipelines.cellColorPipeline, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawImages(placeholderImages, pipelines: pipelines, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawImages(overImages, pipelines: pipelines, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawColorCells(overlayColorCells, pipeline: pipelines.cellColorPipeline, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawGlyphPages(overlayGrayByPage, isColor: false, pipelines: pipelines, atlasManager: atlasManager, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources),
              drawGlyphPages(overlayColorByPage, isColor: true, pipelines: pipelines, atlasManager: atlasManager, transform: &transform, encoder: encoder, pool: bufferPool, resources: &resources)
        else {
            imageCache.unpin(keys: pinnedImageKeys)
            bufferPool.recycle(resources.buffers, deviceGeneration: resources.bufferPoolGeneration)
            return nil
        }

        return resources
    }

    // MARK: - Primitive Conversion Helpers

    private static func resolveScissorRect(
        clipRectPoints: TerminalRect,
        backingScale: Double,
        viewportSize: TerminalPixelSize
    ) -> MTLScissorRect? {
        guard !clipRectPoints.isEmpty, viewportSize.width > 0, viewportSize.height > 0 else {
            return nil
        }
        let scale = max(1.0, backingScale)
        let minX = max(0, min(viewportSize.width, Int(floor(clipRectPoints.minX * scale))))
        let minY = max(0, min(viewportSize.height, Int(floor(clipRectPoints.minY * scale))))
        let maxX = max(0, min(viewportSize.width, Int(ceil(clipRectPoints.maxX * scale))))
        let maxY = max(0, min(viewportSize.height, Int(ceil(clipRectPoints.maxY * scale))))
        guard maxX > minX, maxY > minY else { return nil }
        return MTLScissorRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func appendQuad(
        _ quad: TerminalPreparedQuad,
        offsetX: Float,
        offsetY: Float,
        into cells: inout [TerminalGPUColorCell]
    ) {
        var x0 = quad.x0
        var y0 = quad.y0
        var x1 = quad.x1
        var y1 = quad.y1
        if let clip = quad.clip {
            x0 = max(x0, clip.minX)
            y0 = max(y0, clip.minY)
            x1 = min(x1, clip.maxX)
            y1 = min(y1, clip.maxY)
        }
        guard x1 > x0, y1 > y0 else { return }
        cells.append(
            TerminalGPUColorCell(
                position: SIMD2<Float>(x0 + offsetX, y0 + offsetY),
                size: SIMD2<Float>(x1 - x0, y1 - y0),
                color: quad.color.simd
            )
        )
    }

    private static func appendGlyphCell(
        _ glyph: TerminalPreparedGlyph,
        offsetX: Float,
        offsetY: Float,
        cellHeightPx: Float,
        atlasManager: TerminalGlyphAtlasManager,
        grayByPage: inout [Int: [TerminalGPUTextCell]],
        colorByPage: inout [Int: [TerminalGPUTextCell]]
    ) {
        guard case .resolved(let resolved) = atlasManager.resolve(glyph.key),
              let geom = TerminalGlyphAtlasManager.placementGeometry(
                for: glyph, resolved: resolved, cellHeightPx: cellHeightPx
              ) else {
            return
        }
        let colorSIMD: SIMD4<Float>
        let styleParams: SIMD4<Float>
        if resolved.isColor {
            colorSIMD = SIMD4<Float>(1, 1, 1, glyph.color.a)
            styleParams = SIMD4<Float>(0, 1, 0, 0)
        } else {
            colorSIMD = glyph.color.simd
            styleParams = SIMD4<Float>(glyph.backgroundLuminance, 0, glyph.bypassStemWeight ? 1 : 0, 0)
        }
        let cell = TerminalGPUTextCell(
            position: SIMD2<Float>(geom.x0 + offsetX, geom.y0 + offsetY),
            size: SIMD2<Float>(geom.x1 - geom.x0, geom.y1 - geom.y0),
            texOrigin: SIMD2<Float>(geom.u0, geom.v0),
            texSize: SIMD2<Float>(geom.u1 - geom.u0, geom.v1 - geom.v0),
            color: colorSIMD,
            styleParams: styleParams
        )
        if resolved.isColor {
            colorByPage[resolved.pageIndex, default: []].append(cell)
        } else {
            grayByPage[resolved.pageIndex, default: []].append(cell)
        }
    }

    private static func appendImageDraws(
        _ draws: [TerminalPreparedImageDraw],
        scene: TerminalRenderScene,
        offsetX: Float,
        offsetY: Float,
        imageCache: TerminalImageTextureCache,
        allowAsyncDecode: Bool,
        into batches: inout [ImageBatch],
        pinnedKeys: inout [ImageTextureCacheKey],
        retainedTextures: inout [MTLTexture],
        hadBackpressure: inout Bool,
        hadPendingAsync: inout Bool
    ) {
        guard !draws.isEmpty else { return }
        for draw in draws {
            let cached: TerminalCachedImageTexture?
            if let pinned = imageCache.pinCachedTexture(for: draw.resourceKey, sessionID: scene.sessionID) {
                cached = pinned
            } else if let resource = scene.imageResources[draw.resourceKey] {
                switch imageCache.prepareTexture(
                    for: resource, sessionID: scene.sessionID,
                    pinForInFlight: true, allowAsyncDecode: allowAsyncDecode
                ) {
                case .ready(let uploaded):
                    cached = uploaded
                case .pendingAsyncDecode:
                    hadPendingAsync = true
                    cached = nil
                case .budgetBackpressure:
                    hadBackpressure = true
                    cached = nil
                case .allocationFailed, .decodeFailed:
                    cached = nil
                }
            } else {
                cached = nil
            }
            guard let texInfo = cached else { continue }
            pinnedKeys.append(texInfo.cacheKey)
            retainedTextures.append(texInfo.texture)

            var x0 = draw.rectX0
            var y0 = draw.rectY0
            var x1 = draw.rectX1
            var y1 = draw.rectY1
            var u0 = draw.uvX0
            var v0 = draw.uvY0
            var u1 = draw.uvX1
            var v1 = draw.uvY1

            if !draw.isPlaceholder && draw.preserveAspectRatio
                && u0 <= 0.001 && v0 <= 0.001 && u1 >= 0.999 && v1 >= 0.999
                && texInfo.pixelWidth > 0 && texInfo.pixelHeight > 0 {
                let rw = x1 - x0
                let rh = y1 - y0
                if rw > 0, rh > 0 {
                    let iw = Float(texInfo.pixelWidth)
                    let ih = Float(texInfo.pixelHeight)
                    let fit = min(rw / iw, rh / ih)
                    let fw = iw * fit
                    let fh = ih * fit
                    x0 += (rw - fw) * 0.5
                    y0 += (rh - fh) * 0.5
                    x1 = x0 + fw
                    y1 = y0 + fh
                }
            }
            if let clip = draw.clip {
                let w = x1 - x0
                let h = y1 - y0
                guard w > 0, h > 0 else { continue }
                let cx0 = max(x0, clip.minX)
                let cy0 = max(y0, clip.minY)
                let cx1 = min(x1, clip.maxX)
                let cy1 = min(y1, clip.maxY)
                guard cx1 > cx0, cy1 > cy0 else { continue }
                let du = u1 - u0
                let dv = v1 - v0
                u0 += ((cx0 - x0) / w) * du
                v0 += ((cy0 - y0) / h) * dv
                u1 = u0 + ((cx1 - cx0) / w) * du
                v1 = v0 + ((cy1 - cy0) / h) * dv
                x0 = cx0; y0 = cy0; x1 = cx1; y1 = cy1
            }
            guard x1 > x0, y1 > y0 else { continue }

            let style = SIMD4<Float>(0, texInfo.isPremultiplied ? 1.0 : 0.0, 0, 0)
            let white = SIMD4<Float>(1, 1, 1, 1)
            let p0 = SIMD2<Float>(x0 + offsetX, y0 + offsetY)
            let p1 = SIMD2<Float>(x1 + offsetX, y0 + offsetY)
            let p2 = SIMD2<Float>(x0 + offsetX, y1 + offsetY)
            let p3 = SIMD2<Float>(x1 + offsetX, y1 + offsetY)
            let verts: [TerminalGPUGlyphVertex] = [
                TerminalGPUGlyphVertex(position: p0, texCoord: SIMD2<Float>(u0, v0), color: white, styleParams: style),
                TerminalGPUGlyphVertex(position: p1, texCoord: SIMD2<Float>(u1, v0), color: white, styleParams: style),
                TerminalGPUGlyphVertex(position: p2, texCoord: SIMD2<Float>(u0, v1), color: white, styleParams: style),
                TerminalGPUGlyphVertex(position: p1, texCoord: SIMD2<Float>(u1, v0), color: white, styleParams: style),
                TerminalGPUGlyphVertex(position: p3, texCoord: SIMD2<Float>(u1, v1), color: white, styleParams: style),
                TerminalGPUGlyphVertex(position: p2, texCoord: SIMD2<Float>(u0, v1), color: white, styleParams: style)
            ]
            batches.append(ImageBatch(
                zIndex: draw.zIndex, placementID: draw.placementID, texture: texInfo.texture, vertices: verts
            ))
        }
    }

    // MARK: - Metal Draw Helpers

    private static func drawColorCells(
        _ cells: [TerminalGPUColorCell],
        pipeline: MTLRenderPipelineState,
        transform: inout TerminalGPURowTransform,
        encoder: MTLRenderCommandEncoder,
        pool: TerminalMetalBufferPool,
        resources: inout EncodedResources
    ) -> Bool {
        guard !cells.isEmpty else { return true }
        guard let acquired = pool.makeBuffer(cells) else { return false }
        resources.buffers.append(acquired.buffer)
        resources.bufferPoolGeneration = acquired.deviceGeneration
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(acquired.buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&transform, length: MemoryLayout<TerminalGPURowTransform>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: cells.count * 6)
        return true
    }

    private static func drawGlyphPages(
        _ pages: [Int: [TerminalGPUTextCell]],
        isColor: Bool,
        pipelines: MetalPipelineSet,
        atlasManager: TerminalGlyphAtlasManager,
        transform: inout TerminalGPURowTransform,
        encoder: MTLRenderCommandEncoder,
        pool: TerminalMetalBufferPool,
        resources: inout EncodedResources
    ) -> Bool {
        guard !pages.isEmpty else { return true }
        let pipeline = isColor ? pipelines.cellTextPipeline : pipelines.cellTextGrayPipeline
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
        encoder.setVertexBytes(&transform, length: MemoryLayout<TerminalGPURowTransform>.stride, index: 1)
        for pageIndex in pages.keys.sorted() {
            guard let cells = pages[pageIndex], !cells.isEmpty,
                  let texture = atlasManager.texture(isColor: isColor, pageIndex: pageIndex) else {
                continue
            }
            guard let acquired = pool.makeBuffer(cells) else { return false }
            resources.buffers.append(acquired.buffer)
            resources.bufferPoolGeneration = acquired.deviceGeneration
            encoder.setVertexBuffer(acquired.buffer, offset: 0, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: cells.count * 6)
        }
        return true
    }

    private static func drawImages(
        _ batches: [ImageBatch],
        pipelines: MetalPipelineSet,
        transform: inout TerminalGPURowTransform,
        encoder: MTLRenderCommandEncoder,
        pool: TerminalMetalBufferPool,
        resources: inout EncodedResources
    ) -> Bool {
        guard !batches.isEmpty else { return true }
        encoder.setRenderPipelineState(pipelines.textPipeline)
        encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
        encoder.setVertexBytes(&transform, length: MemoryLayout<TerminalGPURowTransform>.stride, index: 1)
        for batch in batches {
            guard !batch.vertices.isEmpty else { continue }
            guard let acquired = pool.makeBuffer(batch.vertices) else { return false }
            resources.buffers.append(acquired.buffer)
            resources.bufferPoolGeneration = acquired.deviceGeneration
            encoder.setVertexBuffer(acquired.buffer, offset: 0, index: 0)
            encoder.setFragmentTexture(batch.texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: batch.vertices.count)
        }
        return true
    }
}
#endif
