import Foundation
import os
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(Metal)
import Metal
#endif
#if canImport(QuartzCore)
import QuartzCore
#endif

#if canImport(QuartzCore) && canImport(Metal)
/// `CAMetalLayer` carrying an immutable monotonically increasing layer token so layer identity
/// never relies on memory addresses or `ObjectIdentifier` (immune to heap address reuse).
public final class TerminalTokenizedMetalLayer: CAMetalLayer {
    public let layerToken: UInt64

    public init(token: UInt64) {
        self.layerToken = token
        super.init()
    }

    public override init(layer: Any) {
        self.layerToken = (layer as? TerminalTokenizedMetalLayer)?.layerToken ?? 0
        super.init(layer: layer)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is unavailable")
    }
}

public final class TerminalMetalLayerBox: @unchecked Sendable {
    public let layer: CAMetalLayer
    public let layerID: UInt64
    public init(_ layer: CAMetalLayer, layerID: UInt64 = 0) {
        self.layer = layer
        self.layerID = layerID != 0 ? layerID : ((layer as? TerminalTokenizedMetalLayer)?.layerToken ?? 0)
    }
}

/// Physical QuartzCore + Metal layer swap driver detaching/hiding old `CAMetalLayer`s immediately
/// (with `CATransaction.setDisableActions(true)`) and presenting a fresh target-clear-colored layer.
/// Layer identity is tracked exclusively by monotonically increasing `UInt64` tokens (never addresses).
public final class TerminalMetalLayerSwapDriver: TerminalLayerSwapDriver, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var nextLayerID: UInt64
        var activeLayerID: UInt64
        var activeLayer: CAMetalLayer?
        var templateLayer: CAMetalLayer
        var containerLayer: CALayer?
        weak var initialUntokenizedLayer: CAMetalLayer?
        var initialUntokenizedLayerID: UInt64
        var revokedLayerIDs: Set<UInt64> = []
        var installReplacement: (@Sendable (TerminalMetalLayerBox, TerminalMetalLayerBox?) -> Void)?
        var onLayerReplaced: (@Sendable (TerminalMetalLayerBox?, TerminalMetalLayerBox?, UInt64) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock()
    private var storage: State

    public init(
        initialLayer: CAMetalLayer, containerLayer: CALayer? = nil,
        installReplacement: (@Sendable (TerminalMetalLayerBox, TerminalMetalLayerBox?) -> Void)? = nil,
        onLayerReplaced: (@Sendable (TerminalMetalLayerBox?, TerminalMetalLayerBox?, UInt64) -> Void)? = nil
    ) {
        let initialToken: UInt64
        let untokenized: CAMetalLayer?
        if let tokenized = initialLayer as? TerminalTokenizedMetalLayer, tokenized.layerToken != 0 {
            initialToken = tokenized.layerToken
            untokenized = nil
        } else {
            initialToken = 1
            untokenized = initialLayer
        }
        self.storage = State(
            nextLayerID: initialToken &+ 1,
            activeLayerID: initialToken,
            activeLayer: initialLayer,
            templateLayer: initialLayer,
            containerLayer: containerLayer ?? initialLayer.superlayer,
            initialUntokenizedLayer: untokenized,
            initialUntokenizedLayerID: untokenized != nil ? initialToken : 0,
            installReplacement: installReplacement,
            onLayerReplaced: onLayerReplaced
        )
    }

    public var activeLayerID: UInt64 { lock.withLockUnchecked { storage.activeLayerID } }
    public var currentMetalLayer: CAMetalLayer? { lock.withLockUnchecked { storage.activeLayer } }

    public func layerID(for layer: CAMetalLayer) -> UInt64 {
        if let tokenized = layer as? TerminalTokenizedMetalLayer { return tokenized.layerToken }
        return lock.withLockUnchecked { tokenLocked(for: layer) }
    }

    private func tokenLocked(for layer: CAMetalLayer) -> UInt64 {
        if let tokenized = layer as? TerminalTokenizedMetalLayer { return tokenized.layerToken }
        if let initial = storage.initialUntokenizedLayer, initial === layer { return storage.initialUntokenizedLayerID }
        return 0
    }

    public func currentEligibleLayer(forSessionID sessionID: UInt64, isolator: TerminalCrossSessionLayerIsolator) -> (layer: CAMetalLayer, layerID: UInt64)? {
        guard let pair = lock.withLockUnchecked({ () -> (CAMetalLayer, UInt64)? in
            guard let layer = storage.activeLayer, storage.activeLayerID != 0 else { return nil }
            return (layer, storage.activeLayerID)
        }), isolator.isLayerEligible(layerID: pair.1, forSessionID: sessionID) else { return nil }
        return pair
    }

    public func isMetalLayerEligible(_ layer: CAMetalLayer) -> Bool {
        lock.withLockUnchecked {
            guard let active = storage.activeLayer, storage.activeLayerID != 0, active === layer else { return false }
            let token = tokenLocked(for: layer)
            return token != 0 && token == storage.activeLayerID && !storage.revokedLayerIDs.contains(token)
        }
    }

    public func swapToFreshLayer(
        forSessionID newSessionID: UInt64, clearColor: TerminalLinearColor
    ) -> (revokedLayerID: UInt64, activeLayerID: UInt64) {
        let snap = lock.withLockUnchecked { () -> (
            old: CAMetalLayer?, template: CAMetalLayer, oldID: UInt64, freshID: UInt64, container: CALayer?,
            install: (@Sendable (TerminalMetalLayerBox, TerminalMetalLayerBox?) -> Void)?,
            notify: (@Sendable (TerminalMetalLayerBox?, TerminalMetalLayerBox?, UInt64) -> Void)?
        ) in
            let old = storage.activeLayer
            let oldID = storage.activeLayerID
            if oldID != 0 { storage.revokedLayerIDs.insert(oldID) }
            if let old { storage.templateLayer = old }
            let freshID = storage.nextLayerID
            storage.nextLayerID &+= 1
            return (old, storage.templateLayer, oldID, freshID, storage.containerLayer ?? old?.superlayer, storage.installReplacement, storage.onLayerReplaced)
        }

        let fresh = Self.cloneLayer(from: snap.template, token: snap.freshID, clearColor: clearColor)
        let freshBox = TerminalMetalLayerBox(fresh, layerID: snap.freshID)
        let oldBox = snap.old.map { TerminalMetalLayerBox($0, layerID: snap.oldID) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let old = snap.old { old.isHidden = true; old.opacity = 0; old.removeFromSuperlayer() }
        if let install = snap.install { install(freshBox, oldBox) }
        else if let container = snap.container { container.addSublayer(fresh) }
        CATransaction.commit()

        lock.withLockUnchecked {
            storage.activeLayer = fresh; storage.templateLayer = fresh; storage.activeLayerID = snap.freshID
            if storage.containerLayer == nil { storage.containerLayer = fresh.superlayer ?? snap.container }
        }
        snap.notify?(oldBox, freshBox, newSessionID)
        return (snap.oldID, snap.freshID)
    }

    public func detachActiveLayerForUnbind() -> UInt64 {
        let snap = lock.withLockUnchecked { () -> (
            old: CAMetalLayer?, oldID: UInt64,
            notify: (@Sendable (TerminalMetalLayerBox?, TerminalMetalLayerBox?, UInt64) -> Void)?
        ) in
            let old = storage.activeLayer
            let oldID = storage.activeLayerID
            if oldID != 0 { storage.revokedLayerIDs.insert(oldID) }
            if let old { storage.templateLayer = old }
            storage.activeLayer = nil; storage.activeLayerID = 0
            return (old, oldID, storage.onLayerReplaced)
        }
        if let old = snap.old {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            old.isHidden = true; old.opacity = 0; old.removeFromSuperlayer()
            CATransaction.commit()
            snap.notify?(TerminalMetalLayerBox(old, layerID: snap.oldID), nil, 0)
        }
        return snap.oldID
    }

    private static func cloneLayer(from src: CAMetalLayer, token: UInt64, clearColor: TerminalLinearColor) -> TerminalTokenizedMetalLayer {
        let fresh = TerminalTokenizedMetalLayer(token: token)
        fresh.device = src.device ?? MTLCreateSystemDefaultDevice()
        fresh.pixelFormat = src.pixelFormat; fresh.framebufferOnly = src.framebufferOnly
        fresh.maximumDrawableCount = src.maximumDrawableCount; fresh.presentsWithTransaction = src.presentsWithTransaction
        fresh.allowsNextDrawableTimeout = src.allowsNextDrawableTimeout
        fresh.isOpaque = src.isOpaque; fresh.colorspace = src.colorspace ?? CGColorSpace(name: CGColorSpace.sRGB)
        fresh.contentsScale = src.contentsScale; fresh.frame = src.frame
        fresh.drawableSize = src.drawableSize; fresh.contentsGravity = src.contentsGravity
        #if os(macOS)
        fresh.displaySyncEnabled = src.displaySyncEnabled
        fresh.wantsExtendedDynamicRangeContent = src.wantsExtendedDynamicRangeContent
        fresh.autoresizingMask = src.autoresizingMask
        #endif
        fresh.backgroundColor = cgColor(from: clearColor); fresh.isHidden = false; fresh.opacity = 1.0
        return fresh
    }

    public static func cgColor(from linear: TerminalLinearColor) -> CGColor {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let c: [CGFloat] = [
            CGFloat(MetalColorSpace.linearToSrgb(linear.r)), CGFloat(MetalColorSpace.linearToSrgb(linear.g)),
            CGFloat(MetalColorSpace.linearToSrgb(linear.b)), CGFloat(min(1.0, max(0.0, linear.a)))
        ]
        return CGColor(colorSpace: srgb, components: c) ?? CGColor(red: 0, green: 0, blue: 0, alpha: 1)
    }
}

/// Cross-session-isolated on-demand `nextDrawable()` provider (§5.2.1 B4 +「取缓冲方式改定」).
/// Always acquires drawables from `swapDriver.currentMetalLayer` with per-layer in-flight slot accounting,
/// so old detached layers never starve or leak drawables into a newly bound session's fresh layer.
public final class TerminalIsolatedMetalLayerDrawableSource: TerminalDrawableProviding, @unchecked Sendable {
    private struct SlotState: Sendable {
        var inFlightByLayer: [UInt64: Int] = [:]; var layerFIFO: [UInt64] = []
        var maxDrawables: Int; var onSlotAvailable: (@Sendable () -> Void)?
    }

    public let swapDriver: TerminalMetalLayerSwapDriver; public let isolator: TerminalCrossSessionLayerIsolator
    public let configuration: TerminalMetalLayerConfiguration; private let slots: OSAllocatedUnfairLock<SlotState>

    public init(swapDriver: TerminalMetalLayerSwapDriver, isolator: TerminalCrossSessionLayerIsolator, configuration: TerminalMetalLayerConfiguration = .default) {
        self.swapDriver = swapDriver; self.isolator = isolator; self.configuration = configuration
        self.slots = OSAllocatedUnfairLock(initialState: SlotState(maxDrawables: max(2, min(3, configuration.maximumDrawableCount))))
    }

    public var maximumDrawableCount: Int { slots.withLock { $0.maxDrawables } }
    public var inFlightDrawableCount: Int { let id = swapDriver.activeLayerID; return slots.withLock { id == 0 ? 0 : ($0.inFlightByLayer[id] ?? 0) } }
    public var drawablePixelSize: TerminalPixelSize {
        guard let sz = swapDriver.currentMetalLayer?.drawableSize else { return .zero }
        return TerminalPixelSize(width: Int(sz.width.rounded()), height: Int(sz.height.rounded()))
    }
    public func setOnSlotAvailable(_ handler: (@Sendable () -> Void)?) { slots.withLock { $0.onSlotAvailable = handler } }

    public func acquireDrawableIfAvailable() -> TerminalDrawableAcquireResult {
        guard let layer = swapDriver.currentMetalLayer else { return .unavailable }
        let layerID = swapDriver.layerID(for: layer)
        guard layerID != 0, swapDriver.isMetalLayerEligible(layer) else { return .unavailable }
        let sz = layer.drawableSize
        guard sz.width >= 1, sz.height >= 1 else { return .drawableSizeZero }
        let reserved = slots.withLock { s -> Bool in
            let current = s.inFlightByLayer[layerID] ?? 0
            guard current < s.maxDrawables else { return false }
            s.inFlightByLayer[layerID] = current + 1; s.layerFIFO.append(layerID)
            return true
        }
        guard reserved else { return .inFlightDrawablesFull }
        guard let drawable = layer.nextDrawable() else { releaseDrawableSlot(forLayerID: layerID); return .unavailable }
        guard swapDriver.isMetalLayerEligible(layer) else { releaseDrawableSlot(forLayerID: layerID); return .unavailable }
        return .acquired(.metalDrawable(TerminalMetalDrawableBox(drawable)))
    }

    public func releaseDrawableSlot() {
        let activeID = swapDriver.activeLayerID
        let wake = slots.withLock { s -> (@Sendable () -> Void)? in
            let targetID = s.layerFIFO.isEmpty ? activeID : s.layerFIFO.removeFirst()
            return Self.decrementSlotLocked(layerID: targetID, activeID: activeID, state: &s)
        }
        wake?()
    }

    public func releaseDrawableSlot(forLayerID layerID: UInt64) {
        let activeID = swapDriver.activeLayerID
        let wake = slots.withLock { s -> (@Sendable () -> Void)? in
            if let idx = s.layerFIFO.firstIndex(of: layerID) { s.layerFIFO.remove(at: idx) }
            return Self.decrementSlotLocked(layerID: layerID, activeID: activeID, state: &s)
        }
        wake?()
    }

    private static func decrementSlotLocked(layerID: UInt64, activeID: UInt64, state s: inout SlotState) -> (@Sendable () -> Void)? {
        guard layerID != 0, let count = s.inFlightByLayer[layerID] else { return nil }
        let wasFull = (layerID == activeID && count >= s.maxDrawables)
        if count <= 1 { s.inFlightByLayer.removeValue(forKey: layerID) } else { s.inFlightByLayer[layerID] = count - 1 }
        return wasFull ? s.onSlotAvailable : nil
    }
}
#endif
