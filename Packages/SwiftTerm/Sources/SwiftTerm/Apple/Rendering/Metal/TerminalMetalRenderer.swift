#if canImport(Metal)
import Foundation
import Metal
import os
#if canImport(QuartzCore)
import QuartzCore
#endif

/// Shared cross-platform Metal backend conforming to `TerminalGPUBackend` (macOS 15+ & iOS 17+).
///
/// Guarantees (§5.2.1, B6, B7, S1):
/// - Uses build-time compiled `MetalPipelineSet(device:colorPixelFormat:)` (`bundle: .module`).
/// - Screen rendering consumes ONLY the single-frame `TerminalGPURenderTarget` acquired on demand on the
///   owning window render thread (never retaining drawables across frames).
/// - Strict B7 clock separation: `submittedTime` = commit instant, `gpuCompletedTime` = `addCompletedHandler`
///   instant, `presentedTime` = real hardware `MTLDrawable.presentedTime` ONLY; simulator/headless emit
///   `TerminalGPUNonScreenCompletionEvent` with ZERO synthetic positive `presentedTime`.
/// - Deterministic multi-pass batched encoding for single-frame atlas overflow (B6.4).
/// - Atomic `invalidateDevice(newDevice:)` + macOS `MTLCopyAllDevicesWithObserver` waking all surfaces.
public final class TerminalMetalRenderer: TerminalSurfaceScopedGPUBackend, @unchecked Sendable {
    private struct ResourceState {
        var device: MTLDevice; var commandQueue: MTLCommandQueue; var pipelines: MetalPipelineSet
        var deviceGeneration: UInt64; var needsDeviceRebuild = false
        var inFlightBySurface: [UInt64: Int] = [:]; var totalInFlight = 0
    }
    private struct SurfaceWakeRegistration: Sendable {
        var activeSessionID: @Sendable () -> UInt64
        var onAsyncImageReady: @Sendable () -> Void
        var onDeviceInvalidated: (@Sendable (UInt64) -> Void)?
        var preCommitGate: (@Sendable (TerminalSubmissionToken, TerminalGPURenderTarget) -> Bool)?
    }
    private struct WakeState: Sendable {
        var surfaces: [UInt64: SurfaceWakeRegistration] = [:]
        var external: (@Sendable (ImageResourceKey, UInt64) -> Void)?
        var externalKeyed: (@Sendable (ImageTextureCacheKey) -> Void)?
    }
    private struct RetainedGPUResources: @unchecked Sendable { let buffers: [MTLBuffer]; let textures: [MTLTexture] }
    private struct CompletionTimingState: Sendable {
        var completedTime: ContinuousClock.Instant?; var gpuStartTime: CFTimeInterval?; var gpuEndTime: CFTimeInterval?
    }

    public let colorPixelFormat: MTLPixelFormat
    public let maxInFlightFrames: Int
    public let clock: any TerminalRenderClock
    public let bufferPool: TerminalMetalBufferPool
    public let atlasManager: TerminalGlyphAtlasManager
    public let imageCache: TerminalImageTextureCache

    public var submissionGate: (@Sendable (TerminalSubmissionToken) -> Bool)?

    private let lock = OSAllocatedUnfairLock()
    private var storage: ResourceState
    private let wakeState = OSAllocatedUnfairLock(initialState: WakeState())
    #if os(macOS)
    private var deviceObserverToken: NSObjectProtocol?
    #endif

    public init(
        device: MTLDevice,
        colorPixelFormat: MTLPixelFormat = .bgra8Unorm_srgb,
        maxInFlightFrames: Int = 3,
        imageCacheMaxBytes: Int = 64 * 1024 * 1024,
        asyncDecodeThresholdBytes: Int = 256 * 1024,
        atlasInitialSize: Int = 1024,
        atlasMaxSize: Int = 4096,
        atlasMaxPagesPerKind: Int = 4,
        clock: any TerminalRenderClock = SystemTerminalRenderClock()
    ) throws {
        guard let queue = device.makeCommandQueue() else { throw MetalError.commandQueueUnavailable }
        let pipelines = try MetalPipelineSet(device: device, colorPixelFormat: colorPixelFormat)
        let atlasManager = try TerminalGlyphAtlasManager(
            device: device, initialSize: atlasInitialSize, maxSize: atlasMaxSize, maxPagesPerKind: atlasMaxPagesPerKind
        )
        let bufferPool = TerminalMetalBufferPool(device: device, deviceGeneration: 1)
        let imageCache = TerminalImageTextureCache(
            device: device, deviceGeneration: 1, maxBytes: imageCacheMaxBytes,
            asyncDecodeThresholdBytes: asyncDecodeThresholdBytes
        )
        self.colorPixelFormat = colorPixelFormat
        self.maxInFlightFrames = max(1, maxInFlightFrames)
        self.clock = clock
        self.bufferPool = bufferPool
        self.atlasManager = atlasManager
        self.imageCache = imageCache
        self.storage = ResourceState(device: device, commandQueue: queue, pipelines: pipelines, deviceGeneration: 1)
        imageCache.setOnAsyncImageReadyKeyed { [weak self] cacheKey in
            self?.handleAsyncImageReady(cacheKey: cacheKey)
        }
        #if os(macOS)
        let (_, observer) = MTLCopyAllDevicesWithObserver { [weak self] dev, notification in
            guard notification == .wasRemoved || notification == .removalRequested else { return }
            _ = self?.handleDeviceRemovalNotification(removedRegistryID: dev.registryID)
        }
        self.deviceObserverToken = observer
        #endif
    }

    deinit {
        #if os(macOS)
        if let observer = deviceObserverToken { MTLRemoveDeviceObserver(observer); deviceObserverToken = nil }
        #endif
    }

    public var deviceGeneration: UInt64 { lock.withLockUnchecked { storage.deviceGeneration } }
    public var inFlightCount: Int { lock.withLockUnchecked { storage.totalInFlight } }
    public var glyphAtlasBytes: Int { atlasManager.totalAllocatedBytes }
    public var imageTextureBytes: Int { imageCache.cachedByteCount }
    public func inFlightCount(forSurfaceID surfaceID: UInt64) -> Int { lock.withLockUnchecked { storage.inFlightBySurface[surfaceID] ?? 0 } }
    public func inFlightCount(forSession sessionID: UInt64) -> Int { inFlightCount(forSurfaceID: sessionID) }
    public func setOnAsyncImageReady(_ handler: (@Sendable (ImageResourceKey, UInt64) -> Void)?) { wakeState.withLock { $0.external = handler } }
    public func setOnAsyncImageReadyKeyed(_ handler: (@Sendable (ImageTextureCacheKey) -> Void)?) { wakeState.withLock { $0.externalKeyed = handler } }

    func registerSurfaceWakeHandler(
        surfaceID: UInt64, activeSessionID: @escaping @Sendable () -> UInt64, onAsyncImageReady: @escaping @Sendable () -> Void
    ) {
        updateSurfaceRegistration(surfaceID: surfaceID) { reg in
            reg.activeSessionID = activeSessionID; reg.onAsyncImageReady = onAsyncImageReady
        }
    }

    func registerDeviceInvalidationHandler(surfaceID: UInt64, onDeviceInvalidated: @escaping @Sendable (UInt64) -> Void) {
        updateSurfaceRegistration(surfaceID: surfaceID) { $0.onDeviceInvalidated = onDeviceInvalidated }
    }

    func registerSurfacePreCommitGate(
        surfaceID: UInt64, gate: @escaping @Sendable (TerminalSubmissionToken, TerminalGPURenderTarget) -> Bool
    ) {
        updateSurfaceRegistration(surfaceID: surfaceID) { $0.preCommitGate = gate }
    }

    func unregisterSurfaceWakeHandler(surfaceID: UInt64) { _ = wakeState.withLock { $0.surfaces.removeValue(forKey: surfaceID) } }

    private func updateSurfaceRegistration(surfaceID: UInt64, _ mutate: @Sendable (inout SurfaceWakeRegistration) -> Void) {
        wakeState.withLock { state in
            var reg = state.surfaces[surfaceID] ?? SurfaceWakeRegistration(
                activeSessionID: { 0 }, onAsyncImageReady: {}, onDeviceInvalidated: nil, preCommitGate: nil
            )
            mutate(&reg)
            state.surfaces[surfaceID] = reg
        }
    }

    private func isSubmissionAllowed(surfaceID: UInt64, token: TerminalSubmissionToken, target: TerminalGPURenderTarget) -> Bool {
        if let gate = submissionGate, !gate(token) { return false }
        let surfaceGate = wakeState.withLock { $0.surfaces[surfaceID]?.preCommitGate }
        if let surfaceGate, !surfaceGate(token, target) { return false }
        return true
    }

    private func handleAsyncImageReady(cacheKey: ImageTextureCacheKey) {
        guard cacheKey.deviceGeneration == deviceGeneration else { return }
        let (regs, ext, extKeyed) = wakeState.withLock { (Array($0.surfaces.values), $0.external, $0.externalKeyed) }
        for reg in regs where reg.activeSessionID() == cacheKey.sourceID { reg.onAsyncImageReady() }
        ext?(cacheKey.resourceKey, cacheKey.sourceID)
        extKeyed?(cacheKey)
    }

    private func notifySurfacesOfDeviceInvalidation(_ newGen: UInt64) {
        let handlers = wakeState.withLock { Array($0.surfaces.values.compactMap(\.onDeviceInvalidated)) }
        for handler in handlers { handler(newGen) }
    }

    // MARK: - TerminalGPUBackend

    public func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult {
        if lock.withLockUnchecked({ storage.needsDeviceRebuild }) {
            _ = attemptAutomaticDeviceRebuild()
            if lock.withLockUnchecked({ storage.needsDeviceRebuild }) { return .deviceInvalidated }
        }
        return prepareResources(for: scene, allowAsyncImageDecode: true)
    }

    public func submit(
        scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        submit(surfaceID: token.sessionID, scene: scene, cursorBlinkOn: cursorBlinkOn, token: token,
               correlation: correlation, target: target, onComplete: onComplete, onPresented: onPresented,
               onNonScreenComplete: { _ in })
    }

    public func submit(
        scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        submit(surfaceID: token.sessionID, scene: scene, cursorBlinkOn: cursorBlinkOn, token: token,
               correlation: correlation, target: target, onComplete: onComplete, onPresented: onPresented,
               onNonScreenComplete: onNonScreenComplete)
    }

    func submit(
        surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        submit(surfaceID: surfaceID, scene: scene, cursorBlinkOn: cursorBlinkOn, token: token,
               correlation: correlation, target: target, onComplete: onComplete, onPresented: onPresented,
               onNonScreenComplete: { _ in })
    }

    func submit(
        surfaceID: UInt64, scene: TerminalRenderScene, cursorBlinkOn: Bool, token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation, target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void,
        onNonScreenComplete: @escaping @Sendable (TerminalGPUNonScreenCompletionEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        let targetSize = target.pixelSize
        guard !targetSize.isEmpty else { return .skipped(reason: .drawableSizeZero) }
        guard scene.hasRenderAccess, isSubmissionAllowed(surfaceID: surfaceID, token: token, target: target) else { return .skipped(reason: .staleSession) }

        enum SlotReservation {
            case acquired(MTLDevice, MTLCommandQueue, MetalPipelineSet)
            case rejected(TerminalGPUSubmissionOutcome)
        }
        let reserved = lock.withLockUnchecked { () -> SlotReservation in
            guard !storage.needsDeviceRebuild, storage.deviceGeneration == token.deviceGeneration else {
                return .rejected(.deviceInvalidated)
            }
            let current = storage.inFlightBySurface[surfaceID] ?? 0
            guard current < maxInFlightFrames else { return .rejected(.skipped(reason: .inFlightLimitReached)) }
            storage.inFlightBySurface[surfaceID] = current + 1
            storage.totalInFlight += 1
            return .acquired(storage.device, storage.commandQueue, storage.pipelines)
        }
        guard case .acquired(let device, let queue, let pipelines) = reserved else {
            if case .rejected(let outcome) = reserved { return outcome }
            return .deviceInvalidated
        }
        func releaseSlot() { decrementInFlight(surfaceKey: surfaceID) }

        let targetTexture: MTLTexture
        let nonScreenKind: TerminalGPUNonScreenCompletionKind?
        #if canImport(QuartzCore)
        let metalDrawable: CAMetalDrawable?
        switch target {
        case .metalDrawable(let box):
            targetTexture = box.drawable.texture; metalDrawable = box.drawable
            #if targetEnvironment(simulator)
            nonScreenKind = .simulator
            #else
            nonScreenKind = nil
            #endif
        case .headless(_, let size):
            guard let off = TerminalMetalOffscreenCapture.makeRenderTargetTexture(
                device: device, colorPixelFormat: colorPixelFormat, size: size
            ) else { releaseSlot(); return .retryableFailure(reason: .bufferAllocationFailed) }
            targetTexture = off; metalDrawable = nil; nonScreenKind = .headless
        }
        #else
        guard case .headless(_, let size) = target,
              let off = TerminalMetalOffscreenCapture.makeRenderTargetTexture(
                device: device, colorPixelFormat: colorPixelFormat, size: size
              ) else { releaseSlot(); return .retryableFailure(reason: .bufferAllocationFailed) }
        targetTexture = off; nonScreenKind = .headless
        #endif

        guard let commandBuffer = queue.makeCommandBuffer() else {
            releaseSlot(); return .retryableFailure(reason: .commandBufferCreationFailed)
        }
        let encoded: TerminalMetalSceneEncoder.EncodedResources
        switch TerminalMetalOffscreenCapture.encodeScene(
            scene: scene, cursorBlinkOn: cursorBlinkOn, targetTexture: targetTexture, viewportSize: targetSize,
            commandBuffer: commandBuffer, pipelines: pipelines, atlasManager: atlasManager,
            imageCache: imageCache, bufferPool: bufferPool, allowAsyncImageDecode: true,
            useBatchedEncoding: atlasManager.requiresBatchedEncoding(for: scene)
        ) {
        case .encoded(let res): encoded = res
        case .retryableFailure(let reason): releaseSlot(); return .retryableFailure(reason: reason)
        }

        if encoded.hadImageBudgetBackpressure {
            imageCache.unpin(keys: encoded.pinnedImageKeys)
            bufferPool.recycle(encoded.buffers, deviceGeneration: encoded.bufferPoolGeneration)
            releaseSlot(); return .retryableFailure(reason: .imageMemoryBudgetExhausted)
        }
        if !isSubmissionAllowed(surfaceID: surfaceID, token: token, target: target) {
            imageCache.unpin(keys: encoded.pinnedImageKeys)
            bufferPool.recycle(encoded.buffers, deviceGeneration: encoded.bufferPoolGeneration)
            releaseSlot(); return .skipped(reason: .staleSession)
        }

        let clockRef = clock
        let poolRef = bufferPool
        let imageCacheRef = imageCache
        let retained = RetainedGPUResources(buffers: encoded.buffers, textures: encoded.retainedTextures)
        let pinnedKeys = encoded.pinnedImageKeys
        let bufferGen = encoded.bufferPoolGeneration

        // B7: stamp actual commit instant & media time right at commandBuffer.commit().
        let commitInstant = clockRef.now
        let commitMediaTime = clockRef.mediaTime
        var baseCorrelation = correlation
        baseCorrelation.submissionID = token.submissionID; baseCorrelation.sourceID = token.sessionID
        baseCorrelation.submittedTime = commitInstant; baseCorrelation.submittedMediaTime = commitMediaTime
        baseCorrelation.gpuCompletedTime = nil; baseCorrelation.gpuStartTime = nil; baseCorrelation.gpuEndTime = nil
        baseCorrelation.presentedTime = 0; baseCorrelation.nonScreenCompletionKind = nonScreenKind
        let stampedCorrelation = baseCorrelation
        let completionTimingBox = OSAllocatedUnfairLock(initialState: CompletionTimingState())

        let completed: MTLCommandBufferHandler = { [weak self] completedBuffer in
            _ = retained.textures.count
            imageCacheRef.unpin(keys: pinnedKeys)
            poolRef.recycle(retained.buffers, deviceGeneration: bufferGen)
            self?.decrementInFlight(surfaceKey: surfaceID)

            let succeeded = (completedBuffer.status != .error)
            let errDesc = completedBuffer.error?.localizedDescription
            let completedAt = clockRef.now
            let gpuStart = completedBuffer.gpuStartTime > 0 ? completedBuffer.gpuStartTime : nil
            let gpuEnd = completedBuffer.gpuEndTime > 0 ? completedBuffer.gpuEndTime : nil
            completionTimingBox.withLock {
                $0 = CompletionTimingState(completedTime: completedAt, gpuStartTime: gpuStart, gpuEndTime: gpuEnd)
            }
            onComplete(TerminalGPUCompletionEvent(
                token: token, succeeded: succeeded, errorDescription: errDesc,
                submittedTime: commitInstant, completedTime: completedAt,
                gpuStartTime: gpuStart, gpuEndTime: gpuEnd, nonScreenKind: nonScreenKind
            ))
            if let kind = nonScreenKind {
                var corr = stampedCorrelation
                corr.gpuCompletedTime = completedAt; corr.gpuStartTime = gpuStart; corr.gpuEndTime = gpuEnd
                corr.presentedTime = 0; corr.nonScreenCompletionKind = kind
                onNonScreenComplete(TerminalGPUNonScreenCompletionEvent(
                    kind: kind, token: token, succeeded: succeeded, errorDescription: errDesc,
                    submittedTime: commitInstant, gpuCompletedTime: completedAt,
                    gpuStartTime: gpuStart, gpuEndTime: gpuEnd, correlation: corr
                ))
            }
        }

        guard scene.commitIfAuthorized({
            #if canImport(QuartzCore)
            if let drawable = metalDrawable {
                #if !targetEnvironment(simulator)
                drawable.addPresentedHandler { presentedDrawable in
                    let pTime = presentedDrawable.presentedTime
                    let invokedAt = clockRef.now
                    let timing = completionTimingBox.withLock { $0 }
                    var corr = stampedCorrelation
                    corr.gpuCompletedTime = timing.completedTime
                    corr.gpuStartTime = timing.gpuStartTime
                    corr.gpuEndTime = timing.gpuEndTime
                    corr.presentedTime = pTime
                    onPresented(TerminalGPUPresentedEvent(
                        token: token, presentedTime: pTime, callbackInvokedTime: invokedAt, correlation: corr
                    ))
                }
                #endif
                commandBuffer.present(drawable)
            }
            #endif
            commandBuffer.addCompletedHandler(completed)
            commandBuffer.commit()
        }) else {
            imageCacheRef.unpin(keys: pinnedKeys)
            poolRef.recycle(encoded.buffers, deviceGeneration: bufferGen)
            releaseSlot(); return .skipped(reason: .staleSession)
        }
        return .submitted(token: token)
    }

    @discardableResult
    public func invalidateDeviceResources() -> UInt64 {
        let currentDevice = lock.withLockUnchecked { storage.device }
        do { return try invalidateDevice(newDevice: currentDevice) } catch {
            if let fallback = MTLCreateSystemDefaultDevice(), fallback.registryID != currentDevice.registryID {
                do { return try invalidateDevice(newDevice: fallback) } catch {}
            }
            let gen = markDeviceRebuildPending()
            notifySurfacesOfDeviceInvalidation(gen)
            return gen
        }
    }

    @discardableResult
    public func invalidateDevice(newDevice: MTLDevice) throws -> UInt64 {
        guard let queue = newDevice.makeCommandQueue() else { throw MetalError.commandQueueUnavailable }
        let pipelines = try MetalPipelineSet(device: newDevice, colorPixelFormat: colorPixelFormat)
        try atlasManager.invalidate(newDevice: newDevice)
        let (newGen, retired) = lock.withLockUnchecked {
            let previous = storage
            storage = ResourceState(device: newDevice, commandQueue: queue, pipelines: pipelines,
                deviceGeneration: previous.deviceGeneration &+ 1, inFlightBySurface: previous.inFlightBySurface,
                totalInFlight: previous.totalInFlight)
            return (storage.deviceGeneration, previous)
        }
        withExtendedLifetime(retired) {}
        bufferPool.invalidate(newDevice: newDevice, deviceGeneration: newGen)
        imageCache.invalidateForDeviceRebuild(newDevice: newDevice, deviceGeneration: newGen)
        notifySurfacesOfDeviceInvalidation(newGen)
        return newGen
    }

    public func invalidateSessionResources(sessionID: UInt64) { imageCache.invalidateSession(sessionID: sessionID) }

    public func captureOffscreen(scene: TerminalRenderScene, cursorBlinkOn: Bool) throws -> TerminalOffscreenCaptureResult {
        guard scene.hasRenderAccess else { throw CancellationError() }
        try ensurePreparedForCapture(scene)
        let (device, queue, pipelines) = lock.withLockUnchecked { (storage.device, storage.commandQueue, storage.pipelines) }
        return try TerminalMetalOffscreenCapture.capture(
            scene: scene, cursorBlinkOn: cursorBlinkOn, colorPixelFormat: colorPixelFormat,
            device: device, queue: queue, pipelines: pipelines, atlasManager: atlasManager,
            imageCache: imageCache, bufferPool: bufferPool,
            useBatchedEncoding: atlasManager.requiresBatchedEncoding(for: scene)
        )
    }

    public func captureOffscreenAsync(
        scene: TerminalRenderScene, cursorBlinkOn: Bool,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult, Error>) -> Void
    ) {
        guard scene.hasRenderAccess else { completion(.failure(CancellationError())); return }
        do { try ensurePreparedForCapture(scene) } catch { completion(.failure(error)); return }
        let (device, queue, pipelines) = lock.withLockUnchecked { (storage.device, storage.commandQueue, storage.pipelines) }
        TerminalMetalOffscreenCapture.captureAsync(
            scene: scene, cursorBlinkOn: cursorBlinkOn, colorPixelFormat: colorPixelFormat,
            device: device, queue: queue, pipelines: pipelines, atlasManager: atlasManager,
            imageCache: imageCache, bufferPool: bufferPool,
            useBatchedEncoding: atlasManager.requiresBatchedEncoding(for: scene), completion: completion
        )
    }

    #if os(macOS)
    @discardableResult
    func handleDeviceRemovalNotification(removedRegistryID: UInt64, replacementDevice: MTLDevice? = nil) -> UInt64? {
        let active = lock.withLockUnchecked { storage.device }
        guard active.registryID == removedRegistryID else { return nil }
        let candidate = replacementDevice ?? MTLCreateSystemDefaultDevice() ?? MTLCopyAllDevices().first { $0.registryID != removedRegistryID }
        if let candidate {
            do { return try invalidateDevice(newDevice: candidate) } catch {}
        }
        let gen = markDeviceRebuildPending()
        notifySurfacesOfDeviceInvalidation(gen)
        return gen
    }
    #endif

    private func ensurePreparedForCapture(_ scene: TerminalRenderScene) throws {
        switch prepareResources(for: scene, allowAsyncImageDecode: false) {
        case .ready: return
        case .retryableFailure(let reason): throw MetalError.pipelineCreationFailed("Offscreen prepare failed: \(reason)")
        case .deviceInvalidated: throw MetalError.deviceUnavailable
        case .fatalShaderError(let msg): throw MetalError.pipelineCreationFailed(msg)
        }
    }

    private func prepareResources(for scene: TerminalRenderScene, allowAsyncImageDecode: Bool) -> TerminalResourcePrepareResult {
        switch atlasManager.prepareScene(scene) {
        case .ready: break
        case .allocationFailed: return .retryableFailure(reason: .atlasAllocationFailed)
        case .frameCapacityExhausted:
            guard atlasManager.beginFreshBatchPass() else { return .retryableFailure(reason: .atlasAllocationFailed) }
        }
        for resource in scene.imageResources.values {
            switch imageCache.prepareTexture(
                for: resource, sessionID: scene.sessionID, pinForInFlight: false, allowAsyncDecode: allowAsyncImageDecode
            ) {
            case .ready, .pendingAsyncDecode, .decodeFailed: break
            case .budgetBackpressure: return .retryableFailure(reason: .imageMemoryBudgetExhausted)
            case .allocationFailed: return .retryableFailure(reason: .bufferAllocationFailed)
            }
        }
        return .ready(
            atlasGeneration: atlasManager.combinedGeneration,
            glyphAtlasBytes: atlasManager.totalAllocatedBytes,
            imageTextureBytes: imageCache.cachedByteCount
        )
    }

    private func attemptAutomaticDeviceRebuild() -> UInt64? {
        guard let replacement = MTLCreateSystemDefaultDevice() else { return nil }
        do { return try invalidateDevice(newDevice: replacement) } catch { return nil }
    }

    private func decrementInFlight(surfaceKey: UInt64) {
        lock.withLockUnchecked {
            if let count = storage.inFlightBySurface[surfaceKey] {
                if count <= 1 { storage.inFlightBySurface.removeValue(forKey: surfaceKey) }
                else { storage.inFlightBySurface[surfaceKey] = count - 1 }
            }
            storage.totalInFlight = max(0, storage.totalInFlight - 1)
        }
    }

    private func markDeviceRebuildPending() -> UInt64 {
        lock.withLockUnchecked {
            storage.needsDeviceRebuild = true
            storage.deviceGeneration &+= 1
            return storage.deviceGeneration
        }
    }
}
#endif
