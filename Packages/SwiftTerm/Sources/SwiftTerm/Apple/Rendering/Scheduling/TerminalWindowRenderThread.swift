import Foundation
import os
#if canImport(QuartzCore) && canImport(Metal)
import Metal
import QuartzCore
#endif
#if os(macOS)
import AppKit
#endif

#if canImport(QuartzCore) && canImport(Metal)
/// Unchecked Sendable transfer box handing a `CAMetalLayer` reference into the owning window render
/// thread so `TerminalMetalLayerDrawableSource` runs exclusively on that render thread (S1).
final class TerminalMetalLayerTransferBox: @unchecked Sendable {
    let layer: CAMetalLayer
    init(_ layer: CAMetalLayer) { self.layer = layer }
}
#endif

/// Unchecked Sendable transfer box handing a window-owned `TerminalGPUBackend` into this window's
/// single render thread so two window threads never share one mutable atlas (S1).
final class TerminalGPUBackendTransferBox: @unchecked Sendable {
    let backend: any TerminalGPUBackend
    init(_ backend: any TerminalGPUBackend) { self.backend = backend }
}

/// Dedicated per-window render thread running a persistent `RunLoop` with a permanent
/// `CFRunLoopSource` (zero per-slice wakeup closure allocation), ONE per-window `CADisplayLink`
/// cadence clock (timestamps only, paused whenever idle or discrete-only), and on-demand per-pane
/// `CAMetalLayer.nextDrawable()` acquisition (§1, §5.2.1「取缓冲方式改定」, §8.5, S1, O1, O2).
///
/// Ownership guarantees (S1):
/// - The per-window display cadence clock (`TerminalDisplayCadenceClock`) is paused/unpaused,
///   rate-configured (O1 cached), attached/detached, and invalidated EXCLUSIVELY on this render thread.
/// - `CAMetalLayer.nextDrawable()` is invoked EXCLUSIVELY on this render thread via
///   `TerminalMetalLayerDrawableSource`, gated by non-zero size & `inFlight < maximumDrawableCount`.
/// - All public lifecycle operations (`attachPane`, `detachPane`, `movePane`, `captureOffscreen`,
///   `installCadenceClock`, `invalidate(completion:)`) are asynchronous with completion callbacks.
/// - Each window thread optionally owns its dedicated `TerminalGPUBackend` / `TerminalMetalRenderer`;
///   `movePane` atomically hands off backend ownership so two window threads never share one mutable atlas.
public final class TerminalWindowRenderThread: Sendable {
    private static let windowIDSequence = OSAllocatedUnfairLock(initialState: UInt64(0))

    public let windowID: UInt64
    public let clock: any TerminalRenderClock
    public let layerConfiguration: TerminalMetalLayerConfiguration
    private let ownedBackendBox: TerminalGPUBackendTransferBox?
    private let host: TerminalWindowRunLoopHost

    public init(
        name: String? = nil,
        clock: any TerminalRenderClock = SystemTerminalRenderClock(),
        gpuBackend: (any TerminalGPUBackend)? = nil,
        layerConfiguration: TerminalMetalLayerConfiguration = .default,
        cadenceClockFactory: (@Sendable () -> any TerminalDisplayCadenceClocking)? = nil
    ) {
        let id = Self.windowIDSequence.withLock { seq -> UInt64 in
            seq &+= 1
            return seq
        }
        self.windowID = id
        self.clock = clock
        self.layerConfiguration = layerConfiguration
        self.ownedBackendBox = gpuBackend.map(TerminalGPUBackendTransferBox.init)
        let threadName = name ?? "com.airtty.render.window.\(id)"
        let resolvedFactory: (@Sendable () -> any TerminalDisplayCadenceClocking)?
        if let cadenceClockFactory {
            resolvedFactory = cadenceClockFactory
        } else {
            #if os(iOS) && canImport(QuartzCore) && canImport(Metal)
            resolvedFactory = { TerminalDisplayCadenceClock() }
            #else
            resolvedFactory = nil
            #endif
        }
        self.host = TerminalWindowRunLoopHost(
            threadName: threadName,
            clock: clock,
            initialCadenceClockFactory: resolvedFactory
        )
        self.host.start()
    }

    #if os(macOS) && canImport(QuartzCore) && canImport(Metal)
    /// Convenience initializer obtaining an unattached macOS `CADisplayLink` handle from `view` on `@MainActor`
    /// and handing exclusive RunLoop/rate/pause ownership to this window's render thread (§5.2.1, S1).
    @MainActor
    public convenience init(
        name: String? = nil,
        view: NSView,
        clock: any TerminalRenderClock = SystemTerminalRenderClock(),
        gpuBackend: (any TerminalGPUBackend)? = nil,
        layerConfiguration: TerminalMetalLayerConfiguration = .default
    ) {
        let handle = TerminalMacOSCadenceClockHandle(view: view)
        self.init(
            name: name,
            clock: clock,
            gpuBackend: gpuBackend,
            layerConfiguration: layerConfiguration,
            cadenceClockFactory: { TerminalDisplayCadenceClock(macOSHandle: handle) }
        )
    }

    /// Installs or replaces this window's macOS display cadence clock using `view.displayLink(target:selector:)`.
    @MainActor
    public func installCadenceClock(
        for view: NSView,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let handle = TerminalMacOSCadenceClockHandle(view: view)
        installCadenceClock(
            factory: { TerminalDisplayCadenceClock(macOSHandle: handle) },
            completion: completion
        )
    }
    #endif

    deinit {
        host.stopAndWait()
    }

    public var isRunning: Bool { host.isRunning }
    public var isOnRenderThread: Bool { host.isOnRenderThread }
    public var attachedPaneCount: Int { host.attachedPaneCount }
    public var isCadenceClockPaused: Bool { host.isCadenceClockPaused }
    public var lastRoundRobinServiceOrder: [UInt64] { host.lastServiceOrderSnapshot() }
    public var ownedGPUBackend: (any TerminalGPUBackend)? { ownedBackendBox?.backend }

    // MARK: - Public Async Lifecycle API (S1)

    /// Installs or replaces this window's cadence clock using a factory executed EXCLUSIVELY on this render thread.
    public func installCadenceClock(
        factory: @escaping @Sendable () -> any TerminalDisplayCadenceClocking,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let accepted = host.enqueueCommandAsync { runtime in
            runtime.installCadenceClock(factory)
            completion?()
        }
        if !accepted { completion?() }
    }

    #if canImport(QuartzCore) && canImport(Metal)
    /// Asynchronously attaches a pane backed by a real `CAMetalLayer`, configuring the layer and binding
    /// its on-demand `TerminalMetalLayerDrawableSource` on this window's render thread (§5.2.1, S1).
    public func attachPane(
        surface: TerminalRenderSurface,
        layer: CAMetalLayer,
        configuration: TerminalMetalLayerConfiguration? = nil,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let cfg = configuration ?? layerConfiguration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cfg.apply(to: layer)
        CATransaction.commit()
        let layerBox = TerminalMetalLayerTransferBox(layer)
        attachPane(
            surface: surface,
            drawableSourceFactory: { TerminalMetalLayerDrawableSource(layer: layerBox.layer, configuration: cfg) },
            completion: completion
        )
    }
    #endif

    /// Asynchronously attaches a pane using a caller-provided drawable source (e.g. test double or custom source).
    public func attachPane(
        surface: TerminalRenderSurface,
        drawableSource: any TerminalDrawableProviding,
        completion: (@Sendable () -> Void)? = nil
    ) {
        attachPane(surface: surface, drawableSourceFactory: { drawableSource }, completion: completion)
    }

    /// Asynchronously attaches a pane using a factory invoked EXCLUSIVELY on this window's render thread (S1).
    public func attachPane(
        surface: TerminalRenderSurface,
        drawableSourceFactory: @escaping @Sendable () -> any TerminalDrawableProviding,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let box = TerminalPaneRegistrationBox(
            surface: surface,
            createDrawableSourceOnRenderThread: drawableSourceFactory
        )
        let destBackendBox = ownedBackendBox
        let accepted = host.enqueueCommandAsync { runtime in
            if let destBackendBox { surface.handOffGPUBackend(destBackendBox.backend) }
            runtime.attach(box)
            completion?()
        }
        if !accepted { completion?() }
    }

    /// Asynchronously detaches a pane on this window's render thread without blocking the caller (S1).
    public func detachPane(
        surfaceID: UInt64,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        let accepted = host.enqueueCommandAsync { runtime in
            let ok = runtime.detach(surfaceID: surfaceID)
            completion(ok)
        }
        if !accepted { completion(false) }
    }

    /// Asynchronously detaches a pane with optional completion callback (S1).
    public func detachPaneAsync(
        surfaceID: UInt64,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        let accepted = host.enqueueCommandAsync { runtime in
            let ok = runtime.detach(surfaceID: surfaceID)
            completion?(ok)
        }
        if !accepted { completion?(false) }
    }

    #if canImport(QuartzCore) && canImport(Metal)
    /// Asynchronously migrates a pane across windows: detaches from `source` render thread, atomically
    /// hands off `destination`'s owned GPU backend (if present), advances `surfaceGeneration`, and
    /// attaches a fresh `TerminalMetalLayerDrawableSource` on `destination`'s render thread (S1).
    public static func movePane(
        surface: TerminalRenderSurface,
        from source: TerminalWindowRenderThread,
        to destination: TerminalWindowRenderThread,
        layer: CAMetalLayer,
        configuration: TerminalMetalLayerConfiguration? = nil,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let layerBox = TerminalMetalLayerTransferBox(layer)
        source.detachPane(surfaceID: surface.surfaceID) { _ in
            surface.noteSurfaceChanged()
            destination.attachPane(
                surface: surface,
                layer: layerBox.layer,
                configuration: configuration,
                completion: completion
            )
        }
    }
    #endif

    /// Asynchronously migrates a pane across windows using a drawable source (S1).
    public static func movePane(
        surface: TerminalRenderSurface,
        from source: TerminalWindowRenderThread,
        to destination: TerminalWindowRenderThread,
        drawableSource: any TerminalDrawableProviding,
        completion: (@Sendable () -> Void)? = nil
    ) {
        source.detachPane(surfaceID: surface.surfaceID) { _ in
            surface.noteSurfaceChanged()
            destination.attachPane(
                surface: surface,
                drawableSource: drawableSource,
                completion: completion
            )
        }
    }

    /// Non-blocking offscreen screenshot capture executed via this window's render thread (S1).
    public func captureOffscreen(
        surface: TerminalRenderSurface,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        let accepted = host.enqueueCommandAsync { _ in
            surface.captureOffscreenOnRenderThread(completion: completion)
        }
        if !accepted { completion(.success(nil)) }
    }

    public func signalWakeup() {
        host.signalWakeup()
    }

    /// Initiates asynchronous shutdown and invokes `completion` once the render thread has exited (S1).
    public func invalidate(completion: @escaping @Sendable () -> Void) {
        host.stopAsync(completion: completion)
    }

    /// Multi-caller safe shutdown barrier (safe for concurrent callers without semaphore deadlock, S1).
    public func invalidate() {
        host.stopAndWait()
    }

    // MARK: - Internal Test Helpers (O2)

    @discardableResult
    func detachPane(surfaceID: UInt64) -> Bool {
        let detached = OSAllocatedUnfairLock(initialState: false)
        host.enqueueCommandSync { runtime in
            let ok = runtime.detach(surfaceID: surfaceID)
            detached.withLock { $0 = ok }
        }
        return detached.withLock { $0 }
    }

    @discardableResult
    func deliverCadenceTickSync(
        _ tick: TerminalDisplayCadenceTick
    ) -> [UInt64: TerminalSurfaceTickOutcome] {
        let resultBox = OSAllocatedUnfairLock<[UInt64: TerminalSurfaceTickOutcome]>(initialState: [:])
        host.enqueueCommandSync { runtime in
            let outcomes = runtime.handleCadenceTick(tick)
            resultBox.withLock { $0 = outcomes }
        }
        return resultBox.withLock { $0 }
    }

    func drainWakeupsSync() {
        host.enqueueCommandSync { runtime in
            runtime.processWakeupsRoundRobin()
        }
    }

    func evaluateTimersSync() {
        host.enqueueCommandSync { runtime in
            runtime.handleTimerFired()
        }
    }
}
