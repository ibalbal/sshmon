#if os(iOS) || os(visionOS)
import Foundation
import Metal
import QuartzCore
import UIKit
import os

final class WeakContainerLayerBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock()
    private weak var storage: CALayer?
    func set(_ layer: CALayer?) { lock.withLockUnchecked { storage = layer } }
    func insertSublayerAtBottom(_ sublayer: CALayer) {
        let container = lock.withLockUnchecked { storage }
        container?.insertSublayer(sublayer, at: 0)
    }
}

final class DeinitDetachBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<TerminalWindowRenderThread?>(initialState: nil)
    func set(_ thread: TerminalWindowRenderThread?) { lock.withLock { $0 = thread } }
    func take() -> TerminalWindowRenderThread? {
        lock.withLock { current in let old = current; current = nil; return old }
    }
}

/// Lightweight placeholder GPU backend used strictly while a `MobileTerminalView` is unmounted
/// (before `didMoveToWindow()` hands off the owning `UIWindow`'s dedicated `TerminalMetalRenderer`).
/// Allocates zero Metal pipelines, command queues, or glyph atlases.
final class UnmountedTerminalGPUBackend: TerminalGPUBackend, @unchecked Sendable {
    var deviceGeneration: UInt64 { 0 }
    var inFlightCount: Int { 0 }
    var maxInFlightFrames: Int { 3 }
    var glyphAtlasBytes: Int { 0 }
    var imageTextureBytes: Int { 0 }

    func prepareResources(for scene: TerminalRenderScene) -> TerminalResourcePrepareResult {
        _ = scene
        return .retryableFailure(reason: .surfaceUnavailable)
    }

    func submit(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool,
        token: TerminalSubmissionToken,
        correlation: TerminalPresentationCorrelation,
        target: TerminalGPURenderTarget,
        onComplete: @escaping @Sendable (TerminalGPUCompletionEvent) -> Void,
        onPresented: @escaping @Sendable (TerminalGPUPresentedEvent) -> Void
    ) -> TerminalGPUSubmissionOutcome {
        _ = (scene, cursorBlinkOn, token, correlation, target, onComplete, onPresented)
        return .skipped(reason: .surfaceUnavailable)
    }

    @discardableResult
    func invalidateDeviceResources() -> UInt64 { 0 }

    func invalidateSessionResources(sessionID: UInt64) {
        _ = sessionID
    }

    func captureOffscreen(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool
    ) throws -> TerminalOffscreenCaptureResult {
        _ = (scene, cursorBlinkOn)
        throw MetalError.deviceUnavailable
    }
}

/// Per-`UIWindow` owner of the single `TerminalWindowRenderThread` and dedicated
/// `TerminalMetalRenderer` on iOS / iPadOS (§1, §5.2.1, S1).
///
/// Guarantees:
/// - Each live `UIWindow` gets exactly one `TerminalWindowRenderThread` and one dedicated
///   `TerminalMetalRenderer` (two window render threads never share a mutable glyph atlas).
/// - Every `attachPane`, `movePane`, and `detachPane` call executes asynchronously without
///   blocking `@MainActor`.
/// - Disconnected `UIScene`s and deallocated `UIWindow`s tear down their render threads cleanly.
@MainActor
public final class MobileTerminalWindowRenderRegistry: MobileWindowRenderThreadProviding {
    private final class WindowEntry {
        weak var window: UIWindow?
        weak var scene: UIScene?
        let thread: TerminalWindowRenderThread
        var attachedSurfaceIDs: Set<UInt64> = []

        init(window: UIWindow, thread: TerminalWindowRenderThread) {
            self.window = window
            self.scene = window.windowScene
            self.thread = thread
        }
    }

    public let layerConfiguration: TerminalMetalLayerConfiguration
    private let backendFactory: @MainActor (UIWindow) -> (any TerminalGPUBackend)?
    private var entries: [ObjectIdentifier: WindowEntry] = [:]
    private var sceneDisconnectObserver: NSObjectProtocol?

    public init(
        layerConfiguration: TerminalMetalLayerConfiguration = .default,
        backendFactory: (@MainActor (UIWindow) -> (any TerminalGPUBackend)?)? = nil
    ) {
        self.layerConfiguration = layerConfiguration
        self.backendFactory = backendFactory ?? Self.makeDefaultMetalBackend
        self.sceneDisconnectObserver = NotificationCenter.default.addObserver(
            forName: UIScene.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let scene = notification.object as? UIScene else { return }
            MainActor.assumeIsolated {
                self?.handleSceneDidDisconnect(scene)
            }
        }
    }

    deinit {
        if let observer = sceneDisconnectObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        for entry in entries.values {
            entry.thread.invalidate(completion: {})
        }
    }

    // MARK: - MobileWindowRenderThreadProviding

    public func renderThread(for window: UIWindow) -> TerminalWindowRenderThread {
        entry(for: window).thread
    }

    public func attachPane(
        surface: TerminalRenderSurface,
        layer: CAMetalLayer,
        in window: UIWindow,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let target = entry(for: window)
        target.attachedSurfaceIDs.insert(surface.surfaceID)
        target.thread.attachPane(
            surface: surface,
            layer: layer,
            configuration: layerConfiguration,
            completion: completion
        )
    }

    public func movePane(
        surface: TerminalRenderSurface,
        layer: CAMetalLayer,
        from sourceWindow: UIWindow,
        to destinationWindow: UIWindow,
        completion: (@Sendable () -> Void)? = nil
    ) {
        guard sourceWindow !== destinationWindow else {
            attachPane(surface: surface, layer: layer, in: destinationWindow, completion: completion)
            return
        }
        let destination = entry(for: destinationWindow)
        destination.attachedSurfaceIDs.insert(surface.surfaceID)

        let sourceKey = ObjectIdentifier(sourceWindow)
        if let source = entries[sourceKey], source.window === sourceWindow {
            source.attachedSurfaceIDs.remove(surface.surfaceID)
            TerminalWindowRenderThread.movePane(
                surface: surface,
                from: source.thread,
                to: destination.thread,
                layer: layer,
                configuration: layerConfiguration,
                completion: completion
            )
        } else {
            destination.thread.attachPane(
                surface: surface,
                layer: layer,
                configuration: layerConfiguration,
                completion: completion
            )
        }
    }

    public func detachPane(
        surfaceID: UInt64,
        from window: UIWindow,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        compactDeadEntries()
        let key = ObjectIdentifier(window)
        guard let target = entries[key], target.window === window else {
            completion?(false)
            return
        }
        target.attachedSurfaceIDs.remove(surfaceID)
        target.thread.detachPaneAsync(surfaceID: surfaceID, completion: completion)
    }

    // MARK: - Cross-Session Isolated Drawable Source Attachment (06C-A)

    public func attachPane(
        surface: TerminalRenderSurface,
        drawableSource: any TerminalDrawableProviding,
        in window: UIWindow,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let target = entry(for: window)
        target.attachedSurfaceIDs.insert(surface.surfaceID)
        target.thread.attachPane(
            surface: surface,
            drawableSource: drawableSource,
            completion: completion
        )
    }

    public func movePane(
        surface: TerminalRenderSurface,
        drawableSource: any TerminalDrawableProviding,
        from sourceWindow: UIWindow,
        to destinationWindow: UIWindow,
        completion: (@Sendable () -> Void)? = nil
    ) {
        guard sourceWindow !== destinationWindow else {
            attachPane(surface: surface, drawableSource: drawableSource, in: destinationWindow, completion: completion)
            return
        }
        let destination = entry(for: destinationWindow)
        destination.attachedSurfaceIDs.insert(surface.surfaceID)

        let sourceKey = ObjectIdentifier(sourceWindow)
        if let source = entries[sourceKey], source.window === sourceWindow {
            source.attachedSurfaceIDs.remove(surface.surfaceID)
            TerminalWindowRenderThread.movePane(
                surface: surface,
                from: source.thread,
                to: destination.thread,
                drawableSource: drawableSource,
                completion: completion
            )
        } else {
            destination.thread.attachPane(
                surface: surface,
                drawableSource: drawableSource,
                completion: completion
            )
        }
    }

    // MARK: - Lifecycle Cleanup

    public func invalidate(window: UIWindow) {
        let key = ObjectIdentifier(window)
        guard let removed = entries.removeValue(forKey: key) else { return }
        removed.thread.invalidate()
    }

    public func invalidateAll() {
        let all = Array(entries.values)
        entries.removeAll()
        for entry in all {
            entry.thread.invalidate()
        }
    }

    // MARK: - Private Helpers

    private func entry(for window: UIWindow) -> WindowEntry {
        compactDeadEntries()
        let key = ObjectIdentifier(window)
        if let existing = entries[key] {
            if existing.window === window {
                existing.scene = window.windowScene ?? existing.scene
                return existing
            }
            entries.removeValue(forKey: key)
            existing.thread.invalidate(completion: {})
        }

        let backend = backendFactory(window)
        let thread = TerminalWindowRenderThread(
            name: "com.airtty.ios.render.window.\(UInt(bitPattern: key))",
            gpuBackend: backend,
            layerConfiguration: layerConfiguration
        )
        let created = WindowEntry(window: window, thread: thread)
        entries[key] = created
        return created
    }

    private func compactDeadEntries() {
        var staleKeys: [ObjectIdentifier] = []
        for (key, entry) in entries where entry.window == nil {
            staleKeys.append(key)
        }
        for key in staleKeys {
            if let removed = entries.removeValue(forKey: key) {
                removed.thread.invalidate(completion: {})
            }
        }
    }

    private func handleSceneDidDisconnect(_ scene: UIScene) {
        var matchedKeys: [ObjectIdentifier] = []
        for (key, entry) in entries {
            if entry.window == nil || entry.scene === scene || entry.window?.windowScene === scene {
                matchedKeys.append(key)
            }
        }
        for key in matchedKeys {
            if let removed = entries.removeValue(forKey: key) {
                removed.thread.invalidate(completion: {})
            }
        }
    }

    private static func makeDefaultMetalBackend(for window: UIWindow) -> (any TerminalGPUBackend)? {
        _ = window
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        do {
            return try TerminalMetalRenderer(
                device: device,
                colorPixelFormat: MetalPipelineSet.preferredColorPixelFormat
            )
        } catch {
            assertionFailure("Failed to initialize iOS TerminalMetalRenderer: \(error)")
            return nil
        }
    }
}

// MARK: - MobileTerminalView Render-Thread & Metal Layer Geometry Plumbing

extension MobileTerminalView {
    func syncActiveMetalLayerGeometry() {
        guard let metalLayer = metalLayerSwapDriver.currentMetalLayer else { return }
        let vis = visibilityState
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        metalLayer.contentsScale = CGFloat(vis.scale)
        metalLayer.drawableSize = CGSize(
            width: CGFloat(vis.drawableSize.width),
            height: CGFloat(vis.drawableSize.height)
        )
        CATransaction.commit()
    }

    func migrateRenderThread(
        from sourceWindow: UIWindow?,
        to destinationWindow: UIWindow?
    ) -> TerminalWindowRenderThread? {
        if let sourceWindow, let destinationWindow {
            let targetThread = windowRenderProvider.renderThread(for: destinationWindow)
            if let registry = windowRenderProvider as? MobileTerminalWindowRenderRegistry {
                registry.movePane(
                    surface: renderSurface,
                    drawableSource: isolatedDrawableSource,
                    from: sourceWindow,
                    to: destinationWindow,
                    completion: nil
                )
            } else if let layer = metalLayerSwapDriver.currentMetalLayer {
                windowRenderProvider.movePane(
                    surface: renderSurface,
                    layer: layer,
                    from: sourceWindow,
                    to: destinationWindow,
                    completion: nil
                )
            }
            return targetThread
        }
        if let destinationWindow {
            let targetThread = windowRenderProvider.renderThread(for: destinationWindow)
            if let registry = windowRenderProvider as? MobileTerminalWindowRenderRegistry {
                registry.attachPane(
                    surface: renderSurface,
                    drawableSource: isolatedDrawableSource,
                    in: destinationWindow,
                    completion: nil
                )
            } else if let layer = metalLayerSwapDriver.currentMetalLayer {
                windowRenderProvider.attachPane(
                    surface: renderSurface,
                    layer: layer,
                    in: destinationWindow,
                    completion: nil
                )
            }
            return targetThread
        }
        if let sourceWindow {
            windowRenderProvider.detachPane(
                surfaceID: renderSurface.surfaceID,
                from: sourceWindow,
                completion: nil
            )
        }
        return nil
    }
}
#endif
