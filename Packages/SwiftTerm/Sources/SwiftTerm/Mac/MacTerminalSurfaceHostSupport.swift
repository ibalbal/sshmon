#if os(macOS)
import AppKit
import Foundation
import Metal
import QuartzCore
import os

/// Hit-test-transparent child view owning the direct `CAMetalLayer` backing layer so
/// `MacTerminalSurfaceView` stays layer-backed (safe for overlays such as `TerminalFindBarView`)
/// while preserving `useDirectBackingLayer == true` direct Metal scanout and instant layer swaps.
final class MacTerminalDirectMetalBackingView: NSView {
    let metalLayer: CAMetalLayer
    let layerID: UInt64

    init(
        frame frameRect: NSRect,
        metalLayer: CAMetalLayer,
        layerID: UInt64,
        layerContentsPlacement: NSView.LayerContentsPlacement = .topLeft
    ) {
        self.metalLayer = metalLayer
        self.layerID = layerID
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layerContentsPlacement = layerContentsPlacement
        self.layerContentsRedrawPolicy = .duringViewResize
        self.autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }

    override var isOpaque: Bool { metalLayer.isOpaque }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        _ = point
        return nil
    }
}

/// Zero-resource unattached placeholder backend used solely while a `MacTerminalSurfaceView`
/// has not yet been mounted into a window (`TerminalWindowRenderThread.attachPane` hands off
/// the window's dedicated `TerminalMetalRenderer` atomically on mount).
final class UnattachedMacTerminalGPUBackend: TerminalGPUBackend, @unchecked Sendable {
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

    func invalidateDeviceResources() -> UInt64 { 0 }
    func invalidateSessionResources(sessionID: UInt64) { _ = sessionID }

    func captureOffscreen(
        scene: TerminalRenderScene,
        cursorBlinkOn: Bool
    ) throws -> TerminalOffscreenCaptureResult {
        _ = (scene, cursorBlinkOn)
        throw MetalError.deviceUnavailable
    }
}

/// Sendable weak box bridging QuartzCore/Metal layer-swap notifications back to `@MainActor`.
final class WeakMacTerminalSurfaceViewBox: @unchecked Sendable {
    weak var view: MacTerminalSurfaceView?
}

/// Serializes detach/attach/move transitions for one `TerminalRenderSurface` across window
/// render threads directly via render-thread completion callbacks (zero MainActor round-trip lag,
/// zero concurrent two-window access to the same surface).
final class MacRenderThreadHandoffCoordinator: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var inFlight = false
        var attachedThread: TerminalWindowRenderThread?
        weak var desiredThread: TerminalWindowRenderThread?
    }

    private enum Action {
        case attach(TerminalWindowRenderThread)
        case detach(TerminalWindowRenderThread)
        case move(from: TerminalWindowRenderThread, to: TerminalWindowRenderThread)
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let surface: TerminalRenderSurface
    private let drawableSource: TerminalIsolatedMetalLayerDrawableSource

    init(
        surface: TerminalRenderSurface,
        drawableSource: TerminalIsolatedMetalLayerDrawableSource
    ) {
        self.surface = surface
        self.drawableSource = drawableSource
    }

    var currentTargetThread: TerminalWindowRenderThread? {
        state.withLock { $0.desiredThread ?? $0.attachedThread }
    }

    func setDesiredThread(_ target: TerminalWindowRenderThread?) {
        let action = state.withLock { s -> Action? in
            s.desiredThread = target
            guard !s.inFlight else { return nil }
            return nextActionLocked(&s)
        }
        execute(action)
    }

    private func nextActionLocked(_ s: inout State) -> Action? {
        let current = s.attachedThread
        let target = s.desiredThread
        if current === target {
            s.inFlight = false
            return nil
        }
        s.inFlight = true
        switch (current, target) {
        case (nil, let dst?):
            return .attach(dst)
        case (let src?, nil):
            return .detach(src)
        case (let src?, let dst?):
            return .move(from: src, to: dst)
        case (nil, nil):
            s.inFlight = false
            return nil
        }
    }

    private func execute(_ action: Action?) {
        guard let action else { return }
        switch action {
        case .attach(let destination):
            destination.attachPane(surface: surface, drawableSource: drawableSource) { [weak self] in
                self?.stepCompleted(nowAttachedTo: destination)
            }
        case .detach(let source):
            source.detachPane(surfaceID: surface.surfaceID) { [weak self] _ in
                self?.stepCompleted(nowAttachedTo: nil)
            }
        case .move(let source, let destination):
            TerminalWindowRenderThread.movePane(
                surface: surface,
                from: source,
                to: destination,
                drawableSource: drawableSource
            ) { [weak self] in
                self?.stepCompleted(nowAttachedTo: destination)
            }
        }
    }

    private func stepCompleted(nowAttachedTo thread: TerminalWindowRenderThread?) {
        let nextAction = state.withLock { s -> Action? in
            if thread == nil && s.desiredThread != nil {
                surface.noteSurfaceChanged()
            }
            s.attachedThread = thread
            return nextActionLocked(&s)
        }
        execute(nextAction)
    }
}
#endif
