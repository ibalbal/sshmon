#if os(macOS)
import Foundation
import CoreText
import Metal
import MetalKit
import QuartzCore
import AppKit

@available(macOS 14.0, *)
final class MetalDisplayLinkDriver: NSObject {
    private weak var renderer: MetalTerminalRenderer?
    private weak var boundView: MTKView?
    private weak var boundWindow: NSWindow?
    private var displayLink: CADisplayLink?
    private(set) var hasPendingFrame = false

    init(renderer: MetalTerminalRenderer) {
        self.renderer = renderer
        super.init()
    }

    func requestFrame(in view: MTKView) {
        if boundView !== view || boundWindow !== view.window || displayLink == nil {
            invalidate()
            let link = view.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            boundView = view
            boundWindow = view.window
            displayLink = link
        }
        hasPendingFrame = true
        if displayLink?.isPaused == true {
            displayLink?.isPaused = false
        }
    }

    func pause() {
        hasPendingFrame = false
        if displayLink?.isPaused == false {
            displayLink?.isPaused = true
        }
    }

    func invalidate() {
        hasPendingFrame = false
        displayLink?.isPaused = true
        displayLink?.remove(from: .main, forMode: .common)
        displayLink = nil
        boundView = nil
        boundWindow = nil
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        guard let renderer, let view = renderer.view, hasPendingFrame else {
            pause()
            return
        }
        if renderer.terminalView?.isInteractiveLiveResizeActive == true {
            pause()
            view.setNeedsDisplay(view.bounds)
            return
        }
        hasPendingFrame = false
        renderer.recordActiveVSyncPresentation(timestamp: link.timestamp)
        // Must go through `MTKView.draw()` so MetalKit resets `_currentDrawable` after `draw(in:)`;
        // calling `renderFrame(into: nil, in: view)` directly leaves `view.currentDrawable` cached
        // and re-renders into the same already-presented drawable across VSync frames.
        view.draw()
        if !hasPendingFrame {
            link.isPaused = true
        }
    }

    func firePendingFrameForTesting() {
        guard let renderer, let view = renderer.view, hasPendingFrame else {
            pause()
            return
        }
        hasPendingFrame = false
        view.draw()
        if !hasPendingFrame {
            pause()
        }
    }
}

/// Pure value-type state machine owning in-flight frame slots, deferred redraw, and surface
/// recovery flags. All transitions execute atomically under `MetalFramePacer`'s single `NSCondition`.
struct MetalFramePacingState: Equatable {
    static let maxInFlightFrames = 3

    private(set) var inFlightFrames = 0
    private(set) var pendingRedraw = false
    var surfaceNeedsRecovery = false

    var needsSurfaceRecovery: Bool {
        surfaceNeedsRecovery || pendingRedraw
    }

    /// Acquires a slot when under `maxInFlightFrames` without marking `pendingRedraw` on failure
    /// (used while a bounded live-resize wait is still in progress).
    mutating func tryAcquireSlot() -> Bool {
        guard inFlightFrames < Self.maxInFlightFrames else {
            return false
        }
        inFlightFrames += 1
        return true
    }

    /// Atomically acquires a slot or records `pendingRedraw` in the same transition, eliminating
    /// the split-lock lost-wakeup window between failed acquisition and marking pending redraw.
    mutating func acquireOrMarkPending() -> Bool {
        if tryAcquireSlot() {
            return true
        }
        pendingRedraw = true
        return false
    }

    /// Releases one in-flight slot and atomically consumes `pendingRedraw`.
    /// Returns `true` when the caller must schedule a follow-up redraw.
    mutating func releaseSlot() -> Bool {
        inFlightFrames = max(0, inFlightFrames - 1)
        let shouldRequestRedraw = pendingRedraw
        pendingRedraw = false
        return shouldRequestRedraw
    }
}

/// Single-lock frame-pacing owner backed by one `NSCondition` (no semaphore).
/// Normal frames fail fast and mark `pendingRedraw`; live-resize frames wait up to a fixed
/// deadline on the same condition lock and mark `pendingRedraw` under the lock on timeout.
final class MetalFramePacer {
    static let resizeSlotWaitTimeout: TimeInterval = 0.016

    private let condition = NSCondition()
    private var state = MetalFramePacingState()

    var pendingRedraw: Bool {
        condition.lock()
        defer { condition.unlock() }
        return state.pendingRedraw
    }

    var needsSurfaceRecovery: Bool {
        condition.lock()
        defer { condition.unlock() }
        return state.needsSurfaceRecovery
    }

    func setSurfaceNeedsRecovery(_ value: Bool) {
        condition.lock()
        state.surfaceNeedsRecovery = value
        condition.unlock()
    }

    func acquireSlot(waitTimeout: TimeInterval = 0) -> Bool {
        condition.lock()
        defer { condition.unlock() }

        guard waitTimeout > 0 else {
            return state.acquireOrMarkPending()
        }
        if state.tryAcquireSlot() {
            return true
        }
        let deadline = Date(timeIntervalSinceNow: waitTimeout)
        while Date() < deadline {
            let signaled = condition.wait(until: deadline)
            if state.tryAcquireSlot() {
                return true
            }
            if !signaled {
                break
            }
        }
        return state.acquireOrMarkPending()
    }

    func releaseSlot() -> Bool {
        condition.lock()
        let shouldRequestRedraw = state.releaseSlot()
        condition.signal()
        condition.unlock()
        return shouldRequestRedraw
    }
}

/// Orchestrates GPU terminal rendering via Metal with scroll-invariant row-local GPU buffer
/// caching, resilient drawable/occlusion recovery, independent glyph atlases, and native IME
/// marked-text rendering.
final class MetalTerminalRenderer: NSObject, MTKViewDelegate {
    weak var terminalView: TerminalView?
    weak var view: MTKView?
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelines: MetalPipelineSet
    let bufferPool: MetalBufferPool
    let atlasStore: MetalGlyphAtlasStore
    let textureStore: MetalTextureStore
    private let shaperCache = MetalShaperCache(maxEntries: 2048)
    private let rowBuilder: MetalRowBuilder
    private let overlayBuilder: MetalCursorAndOverlayBuilder

    private var rowCache: [UInt64: RowCacheEntry] = [:]
    private var cacheBufferingMode: MetalBufferingMode?
    private var cacheSignature: RendererCacheSignature?
    private var frameCounter: UInt64 = 0

    private static let cursorBlinkInterval: TimeInterval = 0.6
    var cursorBlinkTimer: Timer?
    var cursorBlinkOn = true

    private var lastPresentedDrawableSize: CGSize = .zero
    private var lastPresentedVSyncTimestamp: CFTimeInterval = 0
    private var isDrawingFrame = false
    private var isInActiveVSyncDraw = false
    private let framePacer = MetalFramePacer()
    var consecutiveDrawableRetryCount = 0
    var drawableRetryWorkItem: DispatchWorkItem?
    private var displayLinkStorage: AnyObject?
    var onDidPresentDrawableForTesting: ((CAMetalDrawable) -> Void)?
    var redrawRequestCountForTesting = 0
    var reentrantDeferCountForTesting = 0

    @available(macOS 14.0, *)
    var displayLinkDriverForTesting: MetalDisplayLinkDriver? {
        displayLinkStorage as? MetalDisplayLinkDriver
    }

    var pendingRedraw: Bool {
        framePacer.pendingRedraw
    }

    var needsSurfaceRecovery: Bool {
        framePacer.needsSurfaceRecovery
    }

    init(view: MTKView, terminalView: TerminalView) throws {
        guard let device = view.device ?? MTLCreateSystemDefaultDevice() else {
            throw MetalError.deviceUnavailable
        }
        self.device = device
        self.view = view
        view.device = device
        guard let commandQueue = device.makeCommandQueue() else {
            throw MetalError.commandQueueUnavailable
        }
        self.commandQueue = commandQueue
        self.pipelines = try MetalPipelineSet(device: device, colorPixelFormat: view.colorPixelFormat)
        self.bufferPool = MetalBufferPool(device: device)
        self.atlasStore = try MetalGlyphAtlasStore(device: device)
        self.textureStore = MetalTextureStore(device: device)
        self.rowBuilder = MetalRowBuilder(
            device: device,
            atlasStore: atlasStore,
            textureStore: textureStore,
            shaperCache: shaperCache
        )
        self.overlayBuilder = MetalCursorAndOverlayBuilder(atlasStore: atlasStore)
        self.terminalView = terminalView
        super.init()
        if #available(macOS 14.0, *) {
            self.displayLinkStorage = MetalDisplayLinkDriver(renderer: self)
        }
    }

    deinit {
        if #available(macOS 14.0, *), let driver = displayLinkStorage as? MetalDisplayLinkDriver {
            driver.invalidate()
        }
        cursorBlinkTimer?.invalidate()
        drawableRetryWorkItem?.cancel()
    }

    func tearDownDisplayLink() {
        if #available(macOS 14.0, *), let driver = displayLinkStorage as? MetalDisplayLinkDriver {
            driver.invalidate()
        }
        displayLinkStorage = nil
    }

    func recordActiveVSyncPresentation(timestamp: CFTimeInterval) {
        if timestamp > 0 {
            lastPresentedVSyncTimestamp = timestamp
        }
    }

    private func syncDrawableSizeIfNeeded(in view: MTKView) {
        let scale = terminalView?.backingScaleFactor() ?? 2.0
        let targetDrawableSize = CGSize(
            width: max(1, round(view.bounds.width * scale)),
            height: max(1, round(view.bounds.height * scale))
        )
        if view.drawableSize != targetDrawableSize {
            view.drawableSize = targetDrawableSize
        }
    }

    /// Synchronously renders on the caller's active `CADisplayLink` VSync tick via `MTKView.draw()`
    /// so `TerminalDisplayScheduler` never hops to a second `CADisplayLink` tick while still letting
    /// MetalKit reset `_currentDrawable` cleanly (preventing drawable reuse corruption).
    func drawNowOnActiveVSync(vsyncTimestamp: CFTimeInterval? = nil) {
        guard let view else { return }
        if isDrawingFrame || isInActiveVSyncDraw {
            reentrantDeferCountForTesting += 1
            requestVSyncFrame()
            return
        }
        if terminalView?.isInteractiveLiveResizeActive == true {
            if #available(macOS 14.0, *), let driver = displayLinkStorage as? MetalDisplayLinkDriver {
                driver.pause()
            }
            redrawRequestCountForTesting += 1
            view.setNeedsDisplay(view.bounds)
            return
        }
        guard view.window != nil else {
            redrawRequestCountForTesting += 1
            view.setNeedsDisplay(view.bounds)
            return
        }
        if let ts = vsyncTimestamp, ts > 0, ts == lastPresentedVSyncTimestamp {
            // Another display link already presented on this exact VSync timestamp; defer to the next tick
            // instead of consuming two drawables from the swapchain in one refresh interval.
            requestVSyncFrame()
            return
        }
        if #available(macOS 14.0, *), let driver = displayLinkStorage as? MetalDisplayLinkDriver {
            driver.pause()
        }
        if let ts = vsyncTimestamp {
            recordActiveVSyncPresentation(timestamp: ts)
        }
        syncDrawableSizeIfNeeded(in: view)
        redrawRequestCountForTesting += 1
        isInActiveVSyncDraw = true
        defer { isInActiveVSyncDraw = false }
        // Must go through `MTKView.draw()` so MetalKit resets `_currentDrawable` after `draw(in:)`.
        view.draw()
    }

    /// Requests a VSync-aligned 120Hz ProMotion frame via `NSView.displayLink` (`CADisplayLink`)
    /// when attached to a visible window, falling back to `MTKView.setNeedsDisplay` during live
    /// resize, off-window rendering, or macOS 13. Using `CADisplayLink` instead of attaching
    /// `CAMetalDisplayLink` to `MTKView`'s layer keeps `MTKView.currentDrawable` and
    /// `presentsWithTransaction` live-resize redraws safe from `CAMetalLayerInvalidOperation`.
    func requestVSyncFrame() {
        guard let view else { return }
        redrawRequestCountForTesting += 1
        if #available(macOS 14.0, *),
           terminalView?.isInteractiveLiveResizeActive != true,
           let window = view.window,
           window.occlusionState.contains(.visible) {
            if displayLinkStorage == nil {
                displayLinkStorage = MetalDisplayLinkDriver(renderer: self)
            }
            if let driver = displayLinkStorage as? MetalDisplayLinkDriver {
                syncDrawableSizeIfNeeded(in: view)
                driver.requestFrame(in: view)
                return
            }
        }
        view.setNeedsDisplay(view.bounds)
    }

    // MARK: - Surface & Cursor Lifecycle Hooks

    func invalidateRowCaches() {
        rowCache.removeAll(keepingCapacity: true)
    }

    func handleBackingPropertiesChanged() {
        rowCache.removeAll(keepingCapacity: true)
        cacheSignature = nil
        atlasStore.fontCache.reset()
    }

    func handleSurfaceActivated(forceRedraw: Bool) {
        drawableRetryWorkItem?.cancel()
        drawableRetryWorkItem = nil
        consecutiveDrawableRetryCount = 0
        syncBlinkTimerState()
        if forceRedraw {
            setSurfaceNeedsRecovery(false)
            if let view {
                view.setNeedsDisplay(view.bounds)
            }
        }
    }

    func handleWindowVisibilityChanged(isVisible: Bool) {
        if !isVisible {
            if #available(macOS 14.0, *), let driver = displayLinkStorage as? MetalDisplayLinkDriver {
                driver.pause()
            }
            stopCursorBlinkTimer()
            drawableRetryWorkItem?.cancel()
            drawableRetryWorkItem = nil
            return
        }
        consecutiveDrawableRetryCount = 0
        syncBlinkTimerState()
        if needsSurfaceRecovery {
            setSurfaceNeedsRecovery(false)
            requestVSyncFrame()
        }
    }

    private func deferOrStartBlinkTimerIfNeeded() {
        guard shouldBlinkNow() else {
            stopCursorBlinkTimer()
            return
        }
        if let timer = cursorBlinkTimer, timer.isValid {
            timer.fireDate = Date(timeIntervalSinceNow: Self.cursorBlinkInterval)
        } else {
            syncBlinkTimerState()
        }
    }

    func handleCursorStateChanged(resetBlink: Bool) {
        if resetBlink {
            cursorBlinkOn = true
            deferOrStartBlinkTimerIfNeeded()
        } else {
            syncBlinkTimerState()
        }
    }

    func resetCursorBlink() {
        let wasHiddenByBlink = !cursorBlinkOn
        cursorBlinkOn = true
        deferOrStartBlinkTimerIfNeeded()
        if wasHiddenByBlink {
            requestVSyncFrame()
        }
    }

    // MARK: - Frame Pacing & Surface State (Single Lock Owner)

    private func releaseFrameSlot() {
        if framePacer.releaseSlot() {
            DispatchQueue.main.async { [weak self] in
                self?.requestVSyncFrame()
            }
        }
    }

    func setSurfaceNeedsRecovery(_ value: Bool) {
        framePacer.setSurfaceNeedsRecovery(value)
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        // Drawable size is synchronized inside `draw(in:)` to prevent feedback loops.
    }

    func draw(in view: MTKView) {
        if isDrawingFrame {
            reentrantDeferCountForTesting += 1
            requestVSyncFrame()
            return
        }
        isDrawingFrame = true
        defer { isDrawingFrame = false }
        renderFrame(into: nil, in: view)
    }

    func renderFrame(into externalDrawable: CAMetalDrawable?, in view: MTKView) {
        guard let terminalView else { return }
        guard view.bounds.width > 0, view.bounds.height > 0 else {
            markSurfaceRecoveryNeeded(scheduleRetryIfVisible: false)
            return
        }

        terminalView.syncMetalPresentationMode()
        let scale = terminalView.backingScaleFactor()
        let targetDrawableSize = CGSize(
            width: max(1, round(view.bounds.width * scale)),
            height: max(1, round(view.bounds.height * scale))
        )
        let isDrawableResize = externalDrawable == nil
            && view.presentsWithTransaction
            && (view.drawableSize != targetDrawableSize
                || (lastPresentedDrawableSize != .zero && lastPresentedDrawableSize != targetDrawableSize))

        guard framePacer.acquireSlot(
            waitTimeout: isDrawableResize ? MetalFramePacer.resizeSlotWaitTimeout : 0
        ) else {
            return
        }
        if externalDrawable == nil {
            if view.drawableSize != targetDrawableSize {
                view.drawableSize = targetDrawableSize
            }
            if let metalLayer = view.layer as? CAMetalLayer, metalLayer.drawableSize != targetDrawableSize {
                metalLayer.drawableSize = targetDrawableSize
            }
        }

        syncBlinkTimerState()

        let resolvedDrawable: CAMetalDrawable?
        let resolvedPassDescriptor: MTLRenderPassDescriptor?
        if let externalDrawable {
            resolvedDrawable = externalDrawable
            let desc = MTLRenderPassDescriptor()
            desc.colorAttachments[0].texture = externalDrawable.texture
            desc.colorAttachments[0].storeAction = .store
            resolvedPassDescriptor = desc
        } else {
            resolvedDrawable = view.currentDrawable
            resolvedPassDescriptor = view.currentRenderPassDescriptor
        }

        guard let drawable = resolvedDrawable,
              let passDescriptor = resolvedPassDescriptor else {
            releaseFrameSlot()
            markSurfaceRecoveryNeeded(scheduleRetryIfVisible: true)
            return
        }

        passDescriptor.colorAttachments[0].clearColor = MetalColorSpace.linearClearColor(
            from: terminalView.nativeBackgroundColor,
            clearsDefaultBackground: terminalView.clearsDefaultBackground
        )
        passDescriptor.colorAttachments[0].loadAction = .clear

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            releaseFrameSlot()
            markSurfaceRecoveryNeeded(scheduleRetryIfVisible: true)
            return
        }

        // Only build & consume dirty range once drawable + command buffer + encoder all exist.
        let drawData = buildDrawData(terminalView: terminalView, scale: scale)

        setSurfaceNeedsRecovery(false)
        consecutiveDrawableRetryCount = 0
        drawableRetryWorkItem?.cancel()
        drawableRetryWorkItem = nil

        commandBuffer.addCompletedHandler { [weak self] _ in
            self?.releaseFrameSlot()
        }

        bufferPool.beginFrame()
        let activeTex = drawable.texture
        let viewport = SIMD2<Float>(Float(activeTex.width), Float(activeTex.height))
        encodeDrawData(drawData, encoder: encoder, viewport: viewport)
        encoder.endEncoding()

        if externalDrawable == nil && view.presentsWithTransaction {
            bufferPool.commit(commandBuffer: commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilScheduled()
            drawable.present()
        } else {
            commandBuffer.present(drawable)
            bufferPool.commit(commandBuffer: commandBuffer)
            commandBuffer.commit()
        }
        if externalDrawable == nil {
            lastPresentedDrawableSize = CGSize(width: activeTex.width, height: activeTex.height)
        }
        onDidPresentDrawableForTesting?(drawable)
    }

    // MARK: - Build Draw Data (Scroll-Invariant Row Caching)

    var cachedRowIdentities: Set<UInt64> {
        Set(rowCache.keys)
    }

    func buildDrawData(terminalView: TerminalView, scale: CGFloat) -> DrawData {
        var lastResult = DrawData.empty
        for attempt in 0..<3 {
            atlasStore.beginBuildPass()
            lastResult = buildDrawDataSinglePass(
                terminalView: terminalView,
                scale: scale,
                consumeDirtyRange: attempt == 0
            )
            if !atlasStore.atlasChangedDuringBuild {
                break
            }
            rowCache.removeAll(keepingCapacity: true)
        }
        return lastResult
    }

    private func buildDrawDataSinglePass(
        terminalView: TerminalView,
        scale: CGFloat,
        consumeDirtyRange: Bool
    ) -> DrawData {
        frameCounter &+= 1
        textureStore.pruneKittyTextures(terminal: terminalView.terminal)

        let buffer = terminalView.terminal.displayBuffer
        guard buffer.lines.count > 0, terminalView.cellDimension != nil else {
            return .empty
        }
        let isAltBuffer = terminalView.terminal.isDisplayBufferAlternate
        let subRowOffset: CGFloat = isAltBuffer ? 0 : terminalView.subRowPixelOffset
        let cellWidth = terminalView.cellDimension.width
        let cellHeight = terminalView.cellDimension.height
        let lineDescent = CTFontGetDescent(terminalView.fontSet.normal)
        let lineLeading = CTFontGetLeading(terminalView.fontSet.normal)
        let yOffset = ceil(lineDescent + lineLeading)
        let viewWidthPx = terminalView.bounds.width * scale
        let viewHeight = terminalView.bounds.height

        let extraSubRow = subRowOffset > 0.01 ? 1 : 0
        let firstRow = max(0, buffer.yDisp)
        let lastRow = min(buffer.lines.count - 1, buffer.yDisp + buffer.rows - 1 + extraSubRow)
        guard firstRow <= lastRow else { return .empty }

        let bufferingMode = terminalView.metalBufferingMode
        if cacheBufferingMode != bufferingMode {
            if bufferingMode == .perFrameAggregated {
                for (key, var entry) in rowCache {
                    entry.buffers = nil
                    rowCache[key] = entry
                }
            }
            cacheBufferingMode = bufferingMode
        }

        let kittyState = terminalView.terminal.kittyGraphicsState
        let kittyStamp = KittyCacheStamp(
            imagesCount: kittyState.imagesById.count,
            placementsCount: kittyState.placementsByKey.count,
            nextImageId: kittyState.nextImageId,
            nextPlacementId: kittyState.nextPlacementId
        )
        let signature = RendererCacheSignature(
            scale: Double(scale),
            cellWidth: Double(cellWidth),
            cellHeight: Double(cellHeight),
            viewWidth: Double(terminalView.bounds.width),
            cols: buffer.cols,
            fontName: terminalView.fontSet.normal.fontName,
            fontSize: Double(terminalView.fontSet.normal.pointSize),
            isAltBuffer: isAltBuffer,
            clearsDefaultBg: terminalView.clearsDefaultBackground,
            bgColorSIMD: MetalGeometry.colorToSIMD(terminalView.nativeBackgroundColor),
            fgColorSIMD: MetalGeometry.colorToSIMD(terminalView.nativeForegroundColor),
            paletteVersion: terminalView.renderPaletteVersion,
            customBlockGlyphs: terminalView.customBlockGlyphs,
            antiAliasCustomBlockGlyphs: terminalView.antiAliasCustomBlockGlyphs,
            fontLigaturesEnabled: terminalView.fontLigaturesEnabled,
            linkHighlightMode: terminalView.linkHighlightMode,
            kittyStamp: kittyStamp
        )
        if signature != cacheSignature {
            let fontOrScaleChanged = cacheSignature == nil
                || cacheSignature?.fontName != signature.fontName
                || cacheSignature?.fontSize != signature.fontSize
                || cacheSignature?.scale != signature.scale
            rowCache.removeAll(keepingCapacity: true)
            if fontOrScaleChanged {
                atlasStore.fontCache.reset()
            }
            cacheSignature = signature
        }

        if consumeDirtyRange {
            terminalView.metalDirtyRange = nil
        }

        var virtualPlacementsByImageId: [UInt32: [KittyPlacementRecord]] = [:]
        if !kittyState.placementsByKey.isEmpty {
            for record in kittyState.placementsByKey.values
            where record.isVirtual && record.isAlternateBuffer == isAltBuffer {
                virtualPlacementsByImageId[record.imageId, default: []].append(record)
            }
        }

        let cmdRelevant = (terminalView.linkHighlightMode == .alwaysWithModifier) ? terminalView.commandActive : false
        var visibleRows: [VisibleRowRenderItem] = []
        visibleRows.reserveCapacity(lastRow - firstRow + 1)
        var frameData: FrameDrawData? = (bufferingMode == .perFrameAggregated)
            ? FrameDrawData(
                backgroundCells: [], glyphCellsGray: [], glyphCellsColor: [], decorationCells: [],
                underImageDraws: [], placeholderImageDraws: [], overImageDraws: [], otherImageDraws: []
            )
            : nil

        for row in firstRow...lastRow {
            let line = buffer.lines[row]
            let lineID = line.cacheIdentity
            let visualState = RowVisualState(
                renderVersion: line.renderVersion,
                renderMode: line.renderMode,
                selectionColumns: terminalView.selectedColumnsRange(row: row, cols: buffer.cols),
                searchSpans: terminalView.search?.rowSpans(forRow: row) ?? [],
                ligatureSuppressedColumns: terminalView.ligatureSuppressedColumnsForCursor(row: row, line: line, cols: buffer.cols),
                hoveredLinkColumns: hoveredLinkColumns(forRow: row, terminalView: terminalView),
                commandRelevant: cmdRelevant
            )

            let lineOffset = cellHeight * CGFloat(row - buffer.yDisp + 1) - subRowOffset
            let rawRowOriginPxY = (viewHeight - lineOffset) * scale
            let rowOffsetY = subRowOffset <= 0.01 ? Float(round(rawRowOriginPxY)) : Float(rawRowOriginPxY)

            let entry = rowCache[lineID]
            let cacheHit = entry != nil
                && entry!.visualState == visualState
                && (!entry!.hasKittyPlaceholders || entry!.builtAtRow == row)
                && (bufferingMode != .perFrameAggregated || entry!.data != nil)

            let rowData: RowDrawData?
            let rowBuffers: RowDrawBuffers?

            if cacheHit, var cached = entry {
                cached.lastUsedFrame = frameCounter
                if bufferingMode == .perRowPersistent {
                    if let existingBuffers = cached.buffers {
                        rowBuffers = existingBuffers
                    } else if let existingData = cached.data {
                        let builtBuffers = rowBuilder.makeRowBuffers(from: existingData)
                        cached.buffers = builtBuffers
                        rowBuffers = builtBuffers
                    } else {
                        let rebuilt = rowBuilder.buildRowDrawData(
                            row: row, line: line, cols: buffer.cols, terminalView: terminalView,
                            cellWidth: cellWidth, cellHeight: cellHeight, yOffset: yOffset,
                            viewWidthPx: viewWidthPx, scale: scale,
                            virtualPlacementsByImageId: virtualPlacementsByImageId
                        )
                        let builtBuffers = rowBuilder.makeRowBuffers(from: rebuilt)
                        cached.data = rebuilt
                        cached.buffers = builtBuffers
                        rowBuffers = builtBuffers
                    }
                    rowData = cached.data
                } else {
                    rowData = cached.data
                    rowBuffers = nil
                }
                rowCache[lineID] = cached
            } else {
                let built = rowBuilder.buildRowDrawData(
                    row: row, line: line, cols: buffer.cols, terminalView: terminalView,
                    cellWidth: cellWidth, cellHeight: cellHeight, yOffset: yOffset,
                    viewWidthPx: viewWidthPx, scale: scale,
                    virtualPlacementsByImageId: virtualPlacementsByImageId
                )
                let buffers = (bufferingMode == .perRowPersistent) ? rowBuilder.makeRowBuffers(from: built) : nil
                rowCache[lineID] = RowCacheEntry(
                    lineID: lineID,
                    visualState: visualState,
                    builtAtRow: row,
                    hasKittyPlaceholders: built.hasKittyPlaceholders,
                    data: (bufferingMode == .perFrameAggregated) ? built : nil,
                    buffers: buffers,
                    lastUsedFrame: frameCounter
                )
                rowData = built
                rowBuffers = buffers
            }

            if let rowBuffers {
                visibleRows.append(VisibleRowRenderItem(buffers: rowBuffers, rowOffsetY: rowOffsetY))
            }
            if bufferingMode == .perFrameAggregated, let rowData, var aggregated = frameData {
                appendOffsetRowData(rowData, offsetY: rowOffsetY, into: &aggregated)
                frameData = aggregated
            }
        }

        pruneRowCacheIfNeeded()

        let cursor = overlayBuilder.buildCursor(
            terminalView: terminalView, scale: scale, cellWidth: cellWidth, cellHeight: cellHeight,
            lineDescent: lineDescent, lineLeading: lineLeading, yDisp: buffer.yDisp,
            subRowOffset: subRowOffset, firstRow: firstRow, lastRow: lastRow, cursorBlinkOn: cursorBlinkOn
        )
        let markedText = overlayBuilder.buildMarkedTextOverlay(
            terminalView: terminalView, scale: scale, cellWidth: cellWidth, cellHeight: cellHeight,
            lineDescent: lineDescent, lineLeading: lineLeading, yDisp: buffer.yDisp, subRowOffset: subRowOffset
        )
        return DrawData(rows: visibleRows, frame: frameData, cursor: cursor, markedText: markedText)
    }

    private func hoveredLinkColumns(forRow row: Int, terminalView: TerminalView) -> Range<Int>? {
        switch terminalView.linkHighlightMode {
        case .hover:
            return terminalView.linkHighlightRange?.first(where: { $0.row == row })?.range
        case .hoverWithModifier:
            return terminalView.commandActive
                ? terminalView.linkHighlightRange?.first(where: { $0.row == row })?.range
                : nil
        case .always, .alwaysWithModifier:
            return nil
        }
    }

    private func pruneRowCacheIfNeeded() {
        let maxCachedRows = 256
        guard rowCache.count > maxCachedRows else { return }
        let cutoffFrame = frameCounter > 4 ? frameCounter - 4 : 0
        rowCache = rowCache.filter { $0.value.lastUsedFrame >= cutoffFrame }
    }
}
#endif
