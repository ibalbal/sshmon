#if canImport(QuartzCore) && canImport(Metal)
import CoreGraphics
import Foundation
import Metal
import QuartzCore
import os
#if os(macOS)
import AppKit
#endif

public extension TerminalLayerContentsGravity {
    var caLayerContentsGravity: CALayerContentsGravity {
        switch self {
        case .resize: .resize
        case .topLeft: .topLeft
        case .bottomLeft: .bottomLeft
        }
    }

    #if os(macOS)
    var nsViewLayerContentsPlacement: NSView.LayerContentsPlacement {
        switch self {
        case .resize: .scaleAxesIndependently
        case .topLeft: .topLeft
        case .bottomLeft: .bottomLeft
        }
    }
    #endif
}

public extension TerminalMetalLayerConfiguration {
    /// Applies this layer configuration to a `CAMetalLayer` on the host/UI thread (B1/B2/§5.2.1).
    func apply(to layer: CAMetalLayer) {
        layer.maximumDrawableCount = maximumDrawableCount
        layer.allowsNextDrawableTimeout = allowsNextDrawableTimeout
        layer.presentsWithTransaction = presentsWithTransaction
        layer.framebufferOnly = framebufferOnly
        layer.isOpaque = isOpaque
        layer.contentsGravity = contentsGravity.caLayerContentsGravity
        #if os(macOS)
        layer.displaySyncEnabled = displaySyncEnabled
        layer.wantsExtendedDynamicRangeContent = wantsExtendedDynamicRangeContent
        #endif
        if !wantsExtendedDynamicRangeContent, let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
            layer.colorspace = srgb
        }
    }
}

/// Per-pane on-demand `CAMetalLayer.nextDrawable()` source executed EXCLUSIVELY on the owning
/// window render thread (§5.2.1「取缓冲方式改定」).
///
/// Guarantees:
/// - Never calls `nextDrawable()` when `drawableSize` is zero or `inFlightDrawableCount >= maximumDrawableCount`.
/// - Enforces `allowsNextDrawableTimeout = true` so `nextDrawable()` never hangs indefinitely; returns `.unavailable`
///   when `nil` so the surface recovers without blocking the render thread.
/// - Releases drawable slots atomically via `releaseDrawableSlot()` on GPU presentation/completion/abort callbacks
///   and optionally invokes `onSlotAvailable` when transitioning down from full.
public final class TerminalMetalLayerDrawableSource: TerminalDrawableProviding, @unchecked Sendable {
    private struct SlotState: Sendable {
        var inFlight: Int = 0
        var maxDrawables: Int
        var onSlotAvailable: (@Sendable () -> Void)?
    }

    public let layer: CAMetalLayer
    public let configuration: TerminalMetalLayerConfiguration
    private let state: OSAllocatedUnfairLock<SlotState>

    public init(
        layer: CAMetalLayer,
        configuration: TerminalMetalLayerConfiguration = .default
    ) {
        self.layer = layer
        self.configuration = configuration
        let maxCount = max(2, min(3, configuration.maximumDrawableCount))
        self.state = OSAllocatedUnfairLock(initialState: SlotState(inFlight: 0, maxDrawables: maxCount))
    }

    public var maximumDrawableCount: Int {
        state.withLock { $0.maxDrawables }
    }

    public var inFlightDrawableCount: Int {
        state.withLock { $0.inFlight }
    }

    public var drawablePixelSize: TerminalPixelSize {
        let sz = layer.drawableSize
        return TerminalPixelSize(width: Int(sz.width.rounded()), height: Int(sz.height.rounded()))
    }

    public func setOnSlotAvailable(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onSlotAvailable = handler }
    }

    /// MUST be called exclusively on the owning window render thread.
    public func acquireDrawableIfAvailable() -> TerminalDrawableAcquireResult {
        let size = drawablePixelSize
        guard !size.isEmpty else { return .drawableSizeZero }

        let reserved = state.withLock { s -> Bool in
            guard s.inFlight < s.maxDrawables else { return false }
            s.inFlight += 1
            return true
        }
        guard reserved else { return .inFlightDrawablesFull }

        guard let drawable = layer.nextDrawable() else {
            releaseDrawableSlot()
            return .unavailable
        }
        return .acquired(.metalDrawable(TerminalMetalDrawableBox(drawable)))
    }

    public func releaseDrawableSlot() {
        let wake: (@Sendable () -> Void)? = state.withLock { s in
            let wasFull = s.inFlight >= s.maxDrawables
            s.inFlight = max(0, s.inFlight - 1)
            return wasFull ? s.onSlotAvailable : nil
        }
        wake?()
    }
}

/// Weak-forwarding Obj-C selector target preventing retain cycles with `CADisplayLink`.
final class TerminalCadenceProxyTarget: NSObject, @unchecked Sendable {
    var handler: ((CADisplayLink) -> Void)?

    @objc func handleCadenceTick(_ link: CADisplayLink) {
        handler?(link)
    }
}

#if os(macOS)
/// Unattached macOS `CADisplayLink` handle obtained from `NSView.displayLink(target:selector:)` on `@MainActor`
/// and handed to the owning window render thread for exclusive RunLoop attachment, pausing, rate control,
/// and invalidation (§5.2.1「取缓冲方式改定」).
public final class TerminalMacOSCadenceClockHandle: @unchecked Sendable {
    let displayLink: CADisplayLink
    let proxy: TerminalCadenceProxyTarget

    @MainActor
    public init(view: NSView) {
        let proxy = TerminalCadenceProxyTarget()
        let link = view.displayLink(target: proxy, selector: #selector(TerminalCadenceProxyTarget.handleCadenceTick(_:)))
        self.proxy = proxy
        self.displayLink = link
    }
}
#endif

/// Per-window display cadence clock backed by `CADisplayLink` (macOS `NSView.displayLink(target:selector:)`
/// or iOS `CADisplayLink`).
///
/// Ownership rules (§5.2.1):
/// - ONE cadence clock per window, added to the owning `TerminalWindowRenderThread`'s `RunLoop` (`.common`).
/// - Provides timestamps ONLY (`timestamp`, `targetTimestamp`, `duration`) — NEVER acquires drawables.
/// - `isPaused`, `preferredFrameRateRange` (cached, O1), `attach`, `detach`, and `invalidate` execute
///   EXCLUSIVELY on the owning window render thread.
public final class TerminalDisplayCadenceClock: TerminalDisplayCadenceClocking, @unchecked Sendable {
    private let displayLink: CADisplayLink
    private let proxy: TerminalCadenceProxyTarget
    private let owningThreadID: ObjectIdentifier
    private var attachedRunLoop: RunLoop?
    private var nextTickIndex: UInt64 = 0
    private var isInvalidated = false
    private var lastMinHz: Float = 0
    private var lastMaxHz: Float = 0
    private var lastPrefHz: Float = 0

    public var onTick: ((TerminalDisplayCadenceTick) -> Void)?

    #if os(macOS)
    /// MUST be invoked on the owning `TerminalWindowRenderThread` to take exclusive ownership of `handle`.
    public init(macOSHandle handle: TerminalMacOSCadenceClockHandle) {
        self.owningThreadID = ObjectIdentifier(Thread.current)
        self.displayLink = handle.displayLink
        self.proxy = handle.proxy
        self.displayLink.isPaused = true
        self.proxy.handler = { [weak self] link in
            self?.emitTick(from: link)
        }
    }
    #elseif os(iOS)
    /// MUST be invoked on the owning `TerminalWindowRenderThread`.
    public init() {
        self.owningThreadID = ObjectIdentifier(Thread.current)
        let proxy = TerminalCadenceProxyTarget()
        let link = CADisplayLink(target: proxy, selector: #selector(TerminalCadenceProxyTarget.handleCadenceTick(_:)))
        self.proxy = proxy
        self.displayLink = link
        self.displayLink.isPaused = true
        self.proxy.handler = { [weak self] link in
            self?.emitTick(from: link)
        }
    }
    #endif

    var isOwnedByCurrentThread: Bool {
        ObjectIdentifier(Thread.current) == owningThreadID
    }

    public var isPaused: Bool {
        get { displayLink.isPaused }
        set {
            guard !isInvalidated else { return }
            if displayLink.isPaused != newValue {
                displayLink.isPaused = newValue
            }
        }
    }

    public var preferredFrameRateRange: TerminalFrameRateTarget {
        get {
            let range = displayLink.preferredFrameRateRange
            return TerminalFrameRateTarget(
                minimumHz: range.minimum,
                maximumHz: range.maximum,
                preferredHz: range.preferred ?? range.maximum,
                shouldPauseDisplayLink: displayLink.isPaused
            )
        }
        set {
            guard !isInvalidated else { return }
            guard !newValue.shouldPauseDisplayLink, newValue.maximumHz > 0 else { return }
            let minHz = max(1.0, newValue.minimumHz)
            let maxHz = max(minHz, newValue.maximumHz)
            let prefHz = min(maxHz, max(minHz, newValue.preferredHz))
            // O1: skip redundant QuartzCore writes when unchanged.
            guard minHz != lastMinHz || maxHz != lastMaxHz || prefHz != lastPrefHz else { return }
            lastMinHz = minHz; lastMaxHz = maxHz; lastPrefHz = prefHz
            displayLink.preferredFrameRateRange = CAFrameRateRange(
                minimum: minHz, maximum: maxHz, preferred: prefHz
            )
        }
    }

    public func attach(to runLoop: RunLoop) {
        guard !isInvalidated else { return }
        if let existing = attachedRunLoop {
            if existing === runLoop { return }
            displayLink.remove(from: existing, forMode: .common)
        }
        displayLink.add(to: runLoop, forMode: .common)
        attachedRunLoop = runLoop
    }

    public func detach(from runLoop: RunLoop) {
        displayLink.isPaused = true
        displayLink.remove(from: runLoop, forMode: .common)
        if attachedRunLoop === runLoop {
            attachedRunLoop = nil
        }
    }

    public func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        onTick = nil
        proxy.handler = nil
        displayLink.isPaused = true
        if let runLoop = attachedRunLoop {
            displayLink.remove(from: runLoop, forMode: .common)
            attachedRunLoop = nil
        }
        displayLink.invalidate()
    }

    private func emitTick(from link: CADisplayLink) {
        guard !isInvalidated, let handler = onTick else { return }
        nextTickIndex &+= 1
        let duration = link.duration > 0 ? link.duration : max(1.0 / 120.0, link.targetTimestamp - link.timestamp)
        let tick = TerminalDisplayCadenceTick(
            timestamp: link.timestamp,
            targetTimestamp: link.targetTimestamp,
            duration: duration,
            tickIndex: nextTickIndex
        )
        handler(tick)
    }
}
#endif
