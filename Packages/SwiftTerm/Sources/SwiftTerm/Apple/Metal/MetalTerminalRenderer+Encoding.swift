#if os(macOS)
import Foundation
import Metal

extension MetalTerminalRenderer {
    func encodeDrawData(_ drawData: DrawData, encoder: MTLRenderCommandEncoder, viewport: SIMD2<Float>) {
        if let frame = drawData.frame {
            drawFrameData(frame, encoder: encoder, viewport: viewport)
        } else {
            let rows = drawData.rows
            drawRowCells(
                rows: rows, bufferKey: \.backgroundBuffer, countKey: \.backgroundCount,
                pipeline: pipelines.cellColorPipeline, texture: nil, encoder: encoder, viewport: viewport
            )
            drawRowImages(rows: rows, imageKey: \.underImageBuffers, encoder: encoder, viewport: viewport)
            drawRowCells(
                rows: rows, bufferKey: \.glyphGrayBuffer, countKey: \.glyphGrayCount,
                pipeline: pipelines.cellTextGrayPipeline, texture: atlasStore.grayscaleAtlas.texture,
                encoder: encoder, viewport: viewport
            )
            drawRowCells(
                rows: rows, bufferKey: \.glyphColorBuffer, countKey: \.glyphColorCount,
                pipeline: pipelines.cellTextPipeline, texture: atlasStore.colorAtlas.texture,
                encoder: encoder, viewport: viewport
            )
            drawRowCells(
                rows: rows, bufferKey: \.decorationBuffer, countKey: \.decorationCount,
                pipeline: pipelines.cellColorPipeline, texture: nil, encoder: encoder, viewport: viewport
            )
            drawRowImages(rows: rows, imageKey: \.placeholderImageBuffers, encoder: encoder, viewport: viewport)
            drawRowImages(rows: rows, imageKey: \.overImageBuffers, encoder: encoder, viewport: viewport)
            drawRowImages(rows: rows, imageKey: \.otherImageBuffers, encoder: encoder, viewport: viewport)
        }

        drawOverlay(drawData.cursor, encoder: encoder, viewport: viewport)
        drawOverlay(drawData.markedText, encoder: encoder, viewport: viewport)
    }

    func appendOffsetRowData(_ row: RowDrawData, offsetY: Float, into frame: inout FrameDrawData) {
        let delta = SIMD2<Float>(0, offsetY)
        for var cell in row.backgroundCells { cell.position += delta; frame.backgroundCells.append(cell) }
        for var cell in row.glyphCellsGray { cell.position += delta; frame.glyphCellsGray.append(cell) }
        for var cell in row.glyphCellsColor { cell.position += delta; frame.glyphCellsColor.append(cell) }
        for var cell in row.decorationCells { cell.position += delta; frame.decorationCells.append(cell) }
        for draw in row.underImageDraws { frame.underImageDraws.append(offsetImageDraw(draw, delta: delta)) }
        for draw in row.placeholderImageDraws { frame.placeholderImageDraws.append(offsetImageDraw(draw, delta: delta)) }
        for draw in row.overImageDraws { frame.overImageDraws.append(offsetImageDraw(draw, delta: delta)) }
        for draw in row.otherImageDraws { frame.otherImageDraws.append(offsetImageDraw(draw, delta: delta)) }
    }

    private func offsetImageDraw(_ draw: ImageDraw, delta: SIMD2<Float>) -> ImageDraw {
        let shifted = draw.vertices.map { v in
            GlyphVertex(position: v.position + delta, texCoord: v.texCoord, color: v.color, styleParams: v.styleParams)
        }
        return ImageDraw(texture: draw.texture, vertices: shifted)
    }

    private func drawRowCells(
        rows: [VisibleRowRenderItem],
        bufferKey: KeyPath<RowDrawBuffers, MTLBuffer?>,
        countKey: KeyPath<RowDrawBuffers, Int>,
        pipeline: MTLRenderPipelineState,
        texture: MTLTexture?,
        encoder: MTLRenderCommandEncoder,
        viewport: SIMD2<Float>
    ) {
        guard rows.contains(where: { $0.buffers[keyPath: bufferKey] != nil && $0.buffers[keyPath: countKey] > 0 }) else {
            return
        }
        encoder.setRenderPipelineState(pipeline)
        if let texture {
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
        }
        for item in rows {
            guard let buffer = item.buffers[keyPath: bufferKey] else { continue }
            let count = item.buffers[keyPath: countKey]
            guard count > 0 else { continue }
            var transform = RowTransform(viewport: viewport, rowOffset: SIMD2<Float>(0, item.rowOffsetY))
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&transform, length: MemoryLayout<RowTransform>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: count * 6)
        }
    }

    private func drawRowImages(
        rows: [VisibleRowRenderItem],
        imageKey: KeyPath<RowDrawBuffers, [ImageDrawBuffer]>,
        encoder: MTLRenderCommandEncoder,
        viewport: SIMD2<Float>
    ) {
        guard rows.contains(where: { !$0.buffers[keyPath: imageKey].isEmpty }) else { return }
        encoder.setRenderPipelineState(pipelines.textPipeline)
        encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
        for item in rows {
            let draws = item.buffers[keyPath: imageKey]
            guard !draws.isEmpty else { continue }
            var transform = RowTransform(viewport: viewport, rowOffset: SIMD2<Float>(0, item.rowOffsetY))
            encoder.setVertexBytes(&transform, length: MemoryLayout<RowTransform>.stride, index: 1)
            for draw in draws {
                encoder.setVertexBuffer(draw.buffer, offset: 0, index: 0)
                encoder.setFragmentTexture(draw.texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: draw.vertexCount)
            }
        }
    }

    private func drawFrameData(_ frame: FrameDrawData, encoder: MTLRenderCommandEncoder, viewport: SIMD2<Float>) {
        drawCellBuffer(frame.backgroundCells, pipeline: pipelines.cellColorPipeline, texture: nil, encoder: encoder, viewport: viewport)
        drawImageBatches(frame.underImageDraws, encoder: encoder, viewport: viewport)
        drawCellBuffer(frame.glyphCellsGray, pipeline: pipelines.cellTextGrayPipeline, texture: atlasStore.grayscaleAtlas.texture, encoder: encoder, viewport: viewport)
        drawCellBuffer(frame.glyphCellsColor, pipeline: pipelines.cellTextPipeline, texture: atlasStore.colorAtlas.texture, encoder: encoder, viewport: viewport)
        drawCellBuffer(frame.decorationCells, pipeline: pipelines.cellColorPipeline, texture: nil, encoder: encoder, viewport: viewport)
        drawImageBatches(frame.placeholderImageDraws, encoder: encoder, viewport: viewport)
        drawImageBatches(frame.overImageDraws, encoder: encoder, viewport: viewport)
        drawImageBatches(frame.otherImageDraws, encoder: encoder, viewport: viewport)
    }

    private func drawCellBuffer<T>(
        _ cells: [T],
        pipeline: MTLRenderPipelineState,
        texture: MTLTexture?,
        encoder: MTLRenderCommandEncoder,
        viewport: SIMD2<Float>
    ) {
        guard !cells.isEmpty, let buffer = bufferPool.makeBuffer(cells) else { return }
        var transform = RowTransform(viewport: viewport, rowOffset: .zero)
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        encoder.setVertexBytes(&transform, length: MemoryLayout<RowTransform>.stride, index: 1)
        if let texture {
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
        }
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: cells.count * 6)
    }

    private func drawImageBatches(_ draws: [ImageDraw], encoder: MTLRenderCommandEncoder, viewport: SIMD2<Float>) {
        guard !draws.isEmpty else { return }
        var transform = RowTransform(viewport: viewport, rowOffset: .zero)
        encoder.setRenderPipelineState(pipelines.textPipeline)
        encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
        encoder.setVertexBytes(&transform, length: MemoryLayout<RowTransform>.stride, index: 1)
        for draw in draws {
            guard let buffer = bufferPool.makeBuffer(draw.vertices) else { continue }
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setFragmentTexture(draw.texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: draw.vertices.count)
        }
    }

    private func drawOverlay(_ overlay: OverlayDrawData, encoder: MTLRenderCommandEncoder, viewport: SIMD2<Float>) {
        var transform = RowTransform(viewport: viewport, rowOffset: .zero)
        if !overlay.colorVertices.isEmpty, let buffer = bufferPool.makeBuffer(overlay.colorVertices) {
            encoder.setRenderPipelineState(pipelines.colorPipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&transform, length: MemoryLayout<RowTransform>.stride, index: 1)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: overlay.colorVertices.count)
        }
        if !overlay.glyphVerticesGray.isEmpty, let buffer = bufferPool.makeBuffer(overlay.glyphVerticesGray) {
            encoder.setRenderPipelineState(pipelines.textGrayPipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&transform, length: MemoryLayout<RowTransform>.stride, index: 1)
            encoder.setFragmentTexture(atlasStore.grayscaleAtlas.texture, index: 0)
            encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: overlay.glyphVerticesGray.count)
        }
        if !overlay.glyphVerticesColor.isEmpty, let buffer = bufferPool.makeBuffer(overlay.glyphVerticesColor) {
            encoder.setRenderPipelineState(pipelines.textPipeline)
            encoder.setVertexBuffer(buffer, offset: 0, index: 0)
            encoder.setVertexBytes(&transform, length: MemoryLayout<RowTransform>.stride, index: 1)
            encoder.setFragmentTexture(atlasStore.colorAtlas.texture, index: 0)
            encoder.setFragmentSamplerState(pipelines.sampler, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: overlay.glyphVerticesColor.count)
        }
    }

    // MARK: - Recovery & Blink Timer

    func markPendingRedraw() {
        stateLock.lock()
        pendingRedraw = true
        stateLock.unlock()
    }

    func consumePendingRedraw() -> Bool {
        stateLock.lock()
        let result = pendingRedraw
        pendingRedraw = false
        stateLock.unlock()
        return result
    }

    func setSurfaceNeedsRecovery(_ value: Bool) {
        stateLock.lock()
        surfaceNeedsRecovery = value
        stateLock.unlock()
    }

    func markSurfaceRecoveryNeeded(scheduleRetryIfVisible: Bool) {
        setSurfaceNeedsRecovery(true)
        guard scheduleRetryIfVisible,
              let view,
              let window = view.window,
              window.occlusionState.contains(.visible),
              consecutiveDrawableRetryCount < 3 else {
            return
        }
        consecutiveDrawableRetryCount += 1
        drawableRetryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, self.needsSurfaceRecovery else { return }
            view.setNeedsDisplay(view.bounds)
        }
        drawableRetryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16 * consecutiveDrawableRetryCount), execute: item)
    }

    func shouldBlinkNow() -> Bool {
        guard let terminalView, let view else { return false }
        guard let window = view.window, window.occlusionState.contains(.visible) else { return false }
        let hasFocus = terminalView.caretViewTracksFocus ? terminalView.hasFocus : true
        guard hasFocus, !terminalView.terminal.displayCursorHidden else { return false }
        return MetalCursorAndOverlayBuilder.isBlinkStyle(terminalView.terminal.options.cursorStyle)
    }

    func syncBlinkTimerState() {
        if shouldBlinkNow() {
            if cursorBlinkTimer == nil {
                startCursorBlinkTimer()
            }
        } else {
            stopCursorBlinkTimer()
        }
    }

    func restartBlinkTimerIfNeeded() {
        stopCursorBlinkTimer()
        if shouldBlinkNow() {
            startCursorBlinkTimer()
        }
    }

    private func startCursorBlinkTimer() {
        cursorBlinkOn = true
        let timer = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in
            guard let self, self.view != nil else { return }
            guard self.shouldBlinkNow() else {
                self.stopCursorBlinkTimer()
                return
            }
            self.cursorBlinkOn.toggle()
            self.requestVSyncFrame()
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorBlinkTimer = timer
    }

    func stopCursorBlinkTimer() {
        cursorBlinkTimer?.invalidate()
        cursorBlinkTimer = nil
        cursorBlinkOn = true
    }
}
#endif
