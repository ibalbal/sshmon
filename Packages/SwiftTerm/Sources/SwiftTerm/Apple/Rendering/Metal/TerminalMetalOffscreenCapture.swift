#if canImport(Metal)
import Foundation
import Metal

/// Shared Metal scene encoding (single-pass fast path + deterministic multi-pass batched path for
/// permanent single-frame atlas capacity overflow, B6.4) and offscreen screenshot capture (sync + async S1).
/// Both screen submissions and offscreen captures execute this exact identical encoding pipeline (§5.2.1).
enum TerminalMetalOffscreenCapture {
    enum EncodeSceneOutcome {
        case encoded(TerminalMetalSceneEncoder.EncodedResources)
        case retryableFailure(TerminalRenderFailureReason)
    }

    private struct RetainedReadbackState: @unchecked Sendable {
        let texture: MTLTexture
        let buffers: [MTLBuffer]
        let textures: [MTLTexture]
    }

    static func encodeScene(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        targetTexture: MTLTexture,
        viewportSize: TerminalPixelSize,
        commandBuffer: MTLCommandBuffer,
        pipelines: MetalPipelineSet,
        atlasManager: TerminalGlyphAtlasManager,
        imageCache: TerminalImageTextureCache,
        bufferPool: TerminalMetalBufferPool,
        allowAsyncImageDecode: Bool,
        useBatchedEncoding: Bool
    ) -> EncodeSceneOutcome {
        if !useBatchedEncoding {
            let desc = makeRenderPassDescriptor(texture: targetTexture, scene: scene, loadAction: .clear)
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: desc) else {
                return .retryableFailure(.renderEncoderCreationFailed)
            }
            guard let encoded = TerminalMetalSceneEncoder.encode(
                scene: scene, cursorBlinkOn: cursorBlinkOn, viewportSize: viewportSize,
                pipelines: pipelines, atlasManager: atlasManager, imageCache: imageCache,
                bufferPool: bufferPool, encoder: encoder, allowAsyncImageDecode: allowAsyncImageDecode
            ) else {
                encoder.endEncoding()
                return .retryableFailure(.bufferAllocationFailed)
            }
            encoder.endEncoding()
            return .encoded(encoded)
        }
        return encodeSceneBatched(
            scene: scene, cursorBlinkOn: cursorBlinkOn, targetTexture: targetTexture, viewportSize: viewportSize,
            commandBuffer: commandBuffer, pipelines: pipelines, atlasManager: atlasManager,
            imageCache: imageCache, bufferPool: bufferPool, allowAsyncImageDecode: allowAsyncImageDecode
        )
    }

    /// Deterministic multi-pass batched encoding preserving exact canonical Z-order when a valid scene's
    /// unique glyphs exceed total atlas page capacity (B6.4).
    private static func encodeSceneBatched(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        targetTexture: MTLTexture,
        viewportSize: TerminalPixelSize,
        commandBuffer: MTLCommandBuffer,
        pipelines: MetalPipelineSet,
        atlasManager: TerminalGlyphAtlasManager,
        imageCache: TerminalImageTextureCache,
        bufferPool: TerminalMetalBufferPool,
        allowAsyncImageDecode: Bool
    ) -> EncodeSceneOutcome {
        var combined = TerminalMetalSceneEncoder.EncodedResources(
            buffers: [], bufferPoolGeneration: bufferPool.currentDeviceGeneration,
            pinnedImageKeys: [], retainedTextures: []
        )
        func cleanupCombined() {
            imageCache.unpin(keys: combined.pinnedImageKeys)
            bufferPool.recycle(combined.buffers, deviceGeneration: combined.bufferPoolGeneration)
        }
        func makeSubScene(
            rows: [TerminalPlacedRow],
            includeImages: Bool,
            includeOverlays: Bool
        ) -> TerminalRenderScene {
            TerminalRenderScene(
                revision: scene.revision, sessionID: scene.sessionID, bindingGeneration: scene.bindingGeneration,
                contentRevision: scene.contentRevision, layoutRevision: scene.layoutRevision,
                appearanceRevision: scene.appearanceRevision, interactionRevision: scene.interactionRevision,
                transformRevision: scene.transformRevision, layout: scene.layout,
                clearColor: scene.clearColor, clearsDefaultBackground: scene.clearsDefaultBackground,
                rows: rows, imageResources: includeImages ? scene.imageResources : [:],
                cursor: includeOverlays ? scene.cursor : nil,
                preeditOverlay: includeOverlays ? scene.preeditOverlay : nil,
                presentedSnapshot: scene.presentedSnapshot, updateHint: scene.updateHint,
                accentColor: scene.accentColor, prefersReducedMotion: scene.prefersReducedMotion,
                clipRect: scene.clipRect
            )
        }
        func encodePass(subScene: TerminalRenderScene, loadAction: MTLLoadAction) -> TerminalRenderFailureReason? {
            let desc = makeRenderPassDescriptor(texture: targetTexture, scene: scene, loadAction: loadAction)
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: desc) else {
                return .renderEncoderCreationFailed
            }
            guard let encoded = TerminalMetalSceneEncoder.encode(
                scene: subScene, cursorBlinkOn: cursorBlinkOn, viewportSize: viewportSize,
                pipelines: pipelines, atlasManager: atlasManager, imageCache: imageCache,
                bufferPool: bufferPool, encoder: encoder, allowAsyncImageDecode: allowAsyncImageDecode
            ) else {
                encoder.endEncoding()
                return .bufferAllocationFailed
            }
            encoder.endEncoding()
            combined.buffers.append(contentsOf: encoded.buffers)
            combined.bufferPoolGeneration = encoded.bufferPoolGeneration
            combined.pinnedImageKeys.append(contentsOf: encoded.pinnedImageKeys)
            combined.retainedTextures.append(contentsOf: encoded.retainedTextures)
            return nil
        }

        if !atlasManager.consumeFreshBatchReady() {
            guard atlasManager.beginFreshBatchPass() else {
                return .retryableFailure(.atlasAllocationFailed)
            }
        }

        var passIndex = 0
        var batchGlyphsByRow: [[TerminalPreparedGlyph]] = Array(repeating: [], count: scene.rows.count)
        var currentBatchHasGlyphs = false

        func flushRowBatch(includeBaseLayers: Bool) -> TerminalRenderFailureReason? {
            let placedRows: [TerminalPlacedRow] = scene.rows.enumerated().map { idx, placed in
                let src = placed.content
                let prepared = TerminalPreparedRow(
                    identity: src.identity, layoutRevision: src.layoutRevision,
                    appearanceRevision: src.appearanceRevision, renderMode: src.renderMode,
                    backgroundQuads: includeBaseLayers ? src.backgroundQuads : [],
                    glyphs: batchGlyphsByRow[idx],
                    underImages: includeBaseLayers ? src.underImages : []
                )
                return TerminalPlacedRow(
                    content: prepared, absoluteRow: placed.absoluteRow,
                    viewportRow: placed.viewportRow, rowOriginYPixels: placed.rowOriginYPixels
                )
            }
            return encodePass(
                subScene: makeSubScene(rows: placedRows, includeImages: includeBaseLayers, includeOverlays: false),
                loadAction: includeBaseLayers ? .clear : .load
            )
        }

        for rowIdx in scene.rows.indices {
            for glyph in scene.rows[rowIdx].content.glyphs {
                switch atlasManager.resolve(glyph.key) {
                case .resolved:
                    batchGlyphsByRow[rowIdx].append(glyph); currentBatchHasGlyphs = true
                case .empty:
                    continue
                case .allocationFailed:
                    cleanupCombined(); return .retryableFailure(.atlasAllocationFailed)
                case .frameCapacityExhausted:
                    if let failure = flushRowBatch(includeBaseLayers: passIndex == 0) {
                        cleanupCombined(); return .retryableFailure(failure)
                    }
                    passIndex += 1
                    batchGlyphsByRow = Array(repeating: [], count: scene.rows.count)
                    currentBatchHasGlyphs = false
                    guard atlasManager.beginFreshBatchPass() else {
                        cleanupCombined(); return .retryableFailure(.atlasAllocationFailed)
                    }
                    switch atlasManager.resolve(glyph.key) {
                    case .resolved:
                        batchGlyphsByRow[rowIdx].append(glyph); currentBatchHasGlyphs = true
                    case .allocationFailed:
                        cleanupCombined(); return .retryableFailure(.atlasAllocationFailed)
                    case .empty, .frameCapacityExhausted:
                        continue
                    }
                }
            }
        }

        if passIndex == 0 || currentBatchHasGlyphs {
            if let failure = flushRowBatch(includeBaseLayers: passIndex == 0) {
                cleanupCombined(); return .retryableFailure(failure)
            }
            passIndex += 1
        }

        // Prepare overlay glyphs (cursor & preedit) for the final canonical pass.
        var overlayKeys: [TerminalLogicalGlyphKey] = []
        if let cursor = scene.cursor, (!cursor.blinks || cursorBlinkOn) {
            overlayKeys.append(contentsOf: cursor.blockGlyphs.map(\.key))
        }
        if let preedit = scene.preeditOverlay {
            overlayKeys.append(contentsOf: preedit.glyphs.map(\.key))
        }
        for key in overlayKeys {
            switch atlasManager.resolve(key) {
            case .resolved, .empty:
                continue
            case .allocationFailed:
                cleanupCombined(); return .retryableFailure(.atlasAllocationFailed)
            case .frameCapacityExhausted:
                guard atlasManager.beginFreshBatchPass() else {
                    cleanupCombined(); return .retryableFailure(.atlasAllocationFailed)
                }
                for retryKey in overlayKeys {
                    if case .allocationFailed = atlasManager.resolve(retryKey) {
                        cleanupCombined(); return .retryableFailure(.atlasAllocationFailed)
                    }
                }
                break
            }
        }

        let finalRows: [TerminalPlacedRow] = scene.rows.map { placed in
            let src = placed.content
            let prepared = TerminalPreparedRow(
                identity: src.identity, layoutRevision: src.layoutRevision,
                appearanceRevision: src.appearanceRevision, renderMode: src.renderMode,
                decorationQuads: src.decorationQuads,
                placeholderImages: src.placeholderImages, overImages: src.overImages
            )
            return TerminalPlacedRow(
                content: prepared, absoluteRow: placed.absoluteRow,
                viewportRow: placed.viewportRow, rowOriginYPixels: placed.rowOriginYPixels
            )
        }
        if let failure = encodePass(
            subScene: makeSubScene(rows: finalRows, includeImages: true, includeOverlays: true),
            loadAction: .load
        ) {
            cleanupCombined(); return .retryableFailure(failure)
        }
        return .encoded(combined)
    }

    static func capture(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        colorPixelFormat: MTLPixelFormat,
        device: MTLDevice,
        queue: MTLCommandQueue,
        pipelines: MetalPipelineSet,
        atlasManager: TerminalGlyphAtlasManager,
        imageCache: TerminalImageTextureCache,
        bufferPool: TerminalMetalBufferPool,
        useBatchedEncoding: Bool = false
    ) throws -> TerminalOffscreenCaptureResult {
        let (texture, commandBuffer, encoded) = try prepareOffscreenCommandBuffer(
            scene: scene, cursorBlinkOn: cursorBlinkOn, colorPixelFormat: colorPixelFormat,
            device: device, queue: queue, pipelines: pipelines, atlasManager: atlasManager,
            imageCache: imageCache, bufferPool: bufferPool, useBatchedEncoding: useBatchedEncoding
        )
        guard scene.commitIfAuthorized({ commandBuffer.commit() }) else {
            imageCache.unpin(keys: encoded.pinnedImageKeys)
            bufferPool.recycle(encoded.buffers, deviceGeneration: encoded.bufferPoolGeneration)
            throw CancellationError()
        }
        commandBuffer.waitUntilCompleted()
        _ = encoded.retainedTextures.count
        imageCache.unpin(keys: encoded.pinnedImageKeys)
        bufferPool.recycle(encoded.buffers, deviceGeneration: encoded.bufferPoolGeneration)
        if commandBuffer.status == .error {
            throw MetalError.pipelineCreationFailed(
                commandBuffer.error?.localizedDescription ?? "Offscreen Metal command buffer failed"
            )
        }
        let result = readbackResult(texture: texture, scene: scene)
        guard scene.hasRenderAccess else { throw CancellationError() }
        return result
    }

    /// Non-blocking asynchronous offscreen Metal capture via `addCompletedHandler` (ZERO `waitUntilCompleted()`, S1).
    static func captureAsync(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        colorPixelFormat: MTLPixelFormat,
        device: MTLDevice,
        queue: MTLCommandQueue,
        pipelines: MetalPipelineSet,
        atlasManager: TerminalGlyphAtlasManager,
        imageCache: TerminalImageTextureCache,
        bufferPool: TerminalMetalBufferPool,
        useBatchedEncoding: Bool = false,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult, Error>) -> Void
    ) {
        let texture: MTLTexture
        let commandBuffer: MTLCommandBuffer
        let encoded: TerminalMetalSceneEncoder.EncodedResources
        do {
            (texture, commandBuffer, encoded) = try prepareOffscreenCommandBuffer(
                scene: scene, cursorBlinkOn: cursorBlinkOn, colorPixelFormat: colorPixelFormat,
                device: device, queue: queue, pipelines: pipelines, atlasManager: atlasManager,
                imageCache: imageCache, bufferPool: bufferPool, useBatchedEncoding: useBatchedEncoding
            )
        } catch {
            completion(.failure(error)); return
        }
        let retained = RetainedReadbackState(texture: texture, buffers: encoded.buffers, textures: encoded.retainedTextures)
        let pinnedKeys = encoded.pinnedImageKeys
        let bufferGen = encoded.bufferPoolGeneration
        let poolRef = bufferPool
        let cacheRef = imageCache
        let completed: MTLCommandBufferHandler = { completedBuffer in
            _ = retained.textures.count
            cacheRef.unpin(keys: pinnedKeys)
            poolRef.recycle(retained.buffers, deviceGeneration: bufferGen)
            if completedBuffer.status == .error {
                completion(.failure(MetalError.pipelineCreationFailed(
                    completedBuffer.error?.localizedDescription ?? "Offscreen Metal command buffer failed"
                )))
                return
            }
            let result = readbackResult(texture: retained.texture, scene: scene)
            guard scene.hasRenderAccess else { completion(.failure(CancellationError())); return }
            completion(.success(result))
        }
        if !scene.commitIfAuthorized({
            commandBuffer.addCompletedHandler(completed)
            commandBuffer.commit()
        }) {
            cacheRef.unpin(keys: pinnedKeys)
            poolRef.recycle(encoded.buffers, deviceGeneration: bufferGen)
            completion(.failure(CancellationError()))
        }
    }

    private static func prepareOffscreenCommandBuffer(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        colorPixelFormat: MTLPixelFormat,
        device: MTLDevice,
        queue: MTLCommandQueue,
        pipelines: MetalPipelineSet,
        atlasManager: TerminalGlyphAtlasManager,
        imageCache: TerminalImageTextureCache,
        bufferPool: TerminalMetalBufferPool,
        useBatchedEncoding: Bool
    ) throws -> (MTLTexture, MTLCommandBuffer, TerminalMetalSceneEncoder.EncodedResources) {
        let targetSize = scene.layout.drawableSize
        guard !targetSize.isEmpty else {
            throw MetalError.pipelineCreationFailed("Offscreen capture requested with zero drawableSize")
        }
        guard let texture = makeRenderTargetTexture(
            device: device, colorPixelFormat: colorPixelFormat, size: targetSize, forReadback: true
        ) else {
            throw MetalError.pipelineCreationFailed("Failed to allocate offscreen Metal render target")
        }
        guard let commandBuffer = queue.makeCommandBuffer() else {
            throw MetalError.commandQueueUnavailable
        }
        let encoded: TerminalMetalSceneEncoder.EncodedResources
        switch encodeScene(
            scene: scene, cursorBlinkOn: cursorBlinkOn, targetTexture: texture, viewportSize: targetSize,
            commandBuffer: commandBuffer, pipelines: pipelines, atlasManager: atlasManager,
            imageCache: imageCache, bufferPool: bufferPool, allowAsyncImageDecode: false,
            useBatchedEncoding: useBatchedEncoding
        ) {
        case .encoded(let res): encoded = res
        case .retryableFailure(let reason):
            throw MetalError.pipelineCreationFailed("Failed to encode offscreen Metal scene: \(reason)")
        }
        #if os(macOS)
        if texture.storageMode == .managed, let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.synchronize(resource: texture); blit.endEncoding()
        }
        #endif
        return (texture, commandBuffer, encoded)
    }

    private static func readbackResult(texture: MTLTexture, scene: TerminalRenderScene) -> TerminalOffscreenCaptureResult {
        let width = texture.width
        let height = texture.height
        let bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        return TerminalOffscreenCaptureResult(
            width: width, height: height, bytesPerRow: bytesPerRow, bgraPixels: pixels,
            sceneRevision: scene.revision, sessionID: scene.sessionID, bindingGeneration: scene.bindingGeneration
        )
    }

    static func makeRenderPassDescriptor(
        texture: MTLTexture, scene: TerminalRenderScene, loadAction: MTLLoadAction = .clear
    ) -> MTLRenderPassDescriptor {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = texture
        descriptor.colorAttachments[0].loadAction = loadAction
        descriptor.colorAttachments[0].storeAction = .store
        if loadAction == .clear {
            descriptor.colorAttachments[0].clearColor = MetalColorSpace.linearClearColor(
                from: scene.clearColor, clearsDefaultBackground: scene.clearsDefaultBackground
            )
        }
        return descriptor
    }

    static func makeRenderTargetTexture(
        device: MTLDevice, colorPixelFormat: MTLPixelFormat, size: TerminalPixelSize, forReadback: Bool = false
    ) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: colorPixelFormat, width: size.width, height: size.height, mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        #if os(macOS)
        descriptor.storageMode = (forReadback && !device.hasUnifiedMemory) ? .managed : .shared
        #else
        _ = forReadback
        descriptor.storageMode = .shared
        #endif
        return device.makeTexture(descriptor: descriptor)
    }
}
#endif
