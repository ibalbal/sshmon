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

// MARK: - Immutable Frame Capture Context & Render-Thread Applied Binding Tracker (B4)

/// Immutable provenance tuple captured atomically before `copyFrame` and carried unchanged through
/// `copyFrame -> buildScene -> prepareResources -> encode -> submit` (§5.2.1 B4).
public struct TerminalCapturedFrameContext: Equatable, Hashable, Sendable {
    public let sourceID: UInt64; public let bindingGeneration: UInt64
    public let surfaceGeneration: UInt64; public let deviceGeneration: UInt64; public let isCrossSessionClear: Bool

    public init(sourceID: UInt64, bindingGeneration: UInt64, surfaceGeneration: UInt64, deviceGeneration: UInt64, isCrossSessionClear: Bool = false) {
        self.sourceID = sourceID; self.bindingGeneration = bindingGeneration; self.surfaceGeneration = surfaceGeneration; self.deviceGeneration = deviceGeneration; self.isCrossSessionClear = isCrossSessionClear
    }
    public func matchesGate(_ t: TerminalSurfaceGenerationTuple) -> Bool {
        sourceID == t.sessionID && bindingGeneration == t.bindingGeneration && surfaceGeneration == t.surfaceGeneration && deviceGeneration == t.deviceGeneration
    }
    public func matchesSessionAndBinding(_ t: TerminalSurfaceGenerationTuple) -> Bool { sourceID == t.sessionID && bindingGeneration == t.bindingGeneration }
    public func isStillEligible(against gate: TerminalSurfaceSessionGate) -> Bool { matchesGate(gate.current) }
    public func isStillEligible(against gate: TerminalSurfaceSessionGate, isolator: TerminalCrossSessionLayerIsolator, layerID: UInt64? = nil) -> Bool {
        guard matchesGate(gate.current) else { return false }
        return layerID.map { isolator.isLayerEligible(layerID: $0, forSessionID: sourceID) } ?? isolator.isSessionActive(sourceID)
    }
    public func matchesScene(_ scene: TerminalRenderScene) -> Bool {
        scene.hasRenderAccess && scene.sessionID == sourceID && scene.bindingGeneration == bindingGeneration
    }
    public func makeSubmissionToken(sceneRevision: UInt64, submissionID: UInt64) -> TerminalSubmissionToken {
        TerminalSubmissionToken(sessionID: sourceID, surfaceGeneration: surfaceGeneration, deviceGeneration: deviceGeneration,
                                bindingGeneration: bindingGeneration, sceneRevision: sceneRevision, submissionID: submissionID)
    }
    public func withSurfaceAndDeviceGenerations(surfaceGeneration: UInt64, deviceGeneration: UInt64) -> Self {
        Self(sourceID: sourceID, bindingGeneration: bindingGeneration, surfaceGeneration: surfaceGeneration,
             deviceGeneration: deviceGeneration, isCrossSessionClear: isCrossSessionClear)
    }
}

public struct TerminalRenderRebindDecision: Equatable, Sendable {
    public let previousAppliedSourceID: UInt64; public let targetSourceID: UInt64
    public let targetBindingGeneration: UInt64; public let targetSurfaceGeneration: UInt64; public let isCrossSession: Bool
    public var requiresOldSessionResourcePurge: Bool { isCrossSession && previousAppliedSourceID != 0 }
    public var requiresClearToTargetBackground: Bool { isCrossSession && targetSourceID != 0 }
}

/// Render-thread-exclusive tracker of the actually applied source identity & frame provenance.
/// Compares against `appliedSourceID` (NOT mailbox's `previousID`), so `A -> B -> B` or `A -> B -> A`
/// before mailbox drain is ALWAYS classified as cross-session and purges A's frame before B renders.
public struct TerminalRenderBindingTracker: Equatable, Sendable {
    public private(set) var appliedSourceID: UInt64 = 0
    public private(set) var appliedBindingGeneration: UInt64 = 0
    public private(set) var appliedSurfaceGeneration: UInt64 = 1
    public private(set) var frameProvenance: TerminalCapturedFrameContext?

    public init() {}

    @discardableResult
    public mutating func applyRebind(
        targetSourceID: UInt64, targetBindingGeneration: UInt64,
        targetSurfaceGeneration: UInt64, mailboxObservedCrossSession: Bool = false
    ) -> TerminalRenderRebindDecision {
        let previous = appliedSourceID
        let crossSession = (previous != targetSourceID) || mailboxObservedCrossSession || (targetSourceID == 0 && previous != 0)
        appliedSourceID = targetSourceID; appliedBindingGeneration = targetBindingGeneration; appliedSurfaceGeneration = targetSurfaceGeneration
        if crossSession { frameProvenance = nil }
        return TerminalRenderRebindDecision(
            previousAppliedSourceID: previous, targetSourceID: targetSourceID,
            targetBindingGeneration: targetBindingGeneration, targetSurfaceGeneration: targetSurfaceGeneration, isCrossSession: crossSession
        )
    }

    public mutating func syncSurfaceGeneration(_ newSurfaceGeneration: UInt64, deviceGeneration: UInt64) {
        appliedSurfaceGeneration = newSurfaceGeneration
        if let current = frameProvenance, current.sourceID == appliedSourceID {
            frameProvenance = current.withSurfaceAndDeviceGenerations(surfaceGeneration: newSurfaceGeneration, deviceGeneration: deviceGeneration)
        }
    }

    public mutating func refreshSameSessionProvenance(deviceGeneration: UInt64) {
        guard appliedSourceID != 0, let existing = frameProvenance, existing.sourceID == appliedSourceID else { frameProvenance = nil; return }
        frameProvenance = TerminalCapturedFrameContext(
            sourceID: appliedSourceID, bindingGeneration: appliedBindingGeneration,
            surfaceGeneration: appliedSurfaceGeneration, deviceGeneration: deviceGeneration
        )
    }

    public func captureContext(deviceGeneration: UInt64, isCrossSessionClear: Bool = false) -> TerminalCapturedFrameContext {
        TerminalCapturedFrameContext(
            sourceID: appliedSourceID, bindingGeneration: appliedBindingGeneration,
            surfaceGeneration: appliedSurfaceGeneration, deviceGeneration: deviceGeneration, isCrossSessionClear: isCrossSessionClear
        )
    }

    public mutating func recordCopiedFrameProvenance(_ context: TerminalCapturedFrameContext) {
        guard context.sourceID == appliedSourceID, context.bindingGeneration == appliedBindingGeneration else { frameProvenance = nil; return }
        frameProvenance = context
    }

    public mutating func clearFrameProvenance() { frameProvenance = nil }
}

enum TerminalValidatedCopyOutcome: Equatable, Sendable {
    case copied(changed: Bool, context: TerminalCapturedFrameContext), invalidatedBeforeCopy, invalidatedDuringCopy
}

struct TerminalBoundFrameCapture {
    let source: any TerminalFrameProviding
    let context: TerminalCapturedFrameContext

    func executeValidatedCopy(
        into frame: inout TerminalRenderFrame, gate: TerminalSurfaceSessionGate,
        copy: (any TerminalFrameProviding, inout TerminalRenderFrame) -> Bool
    ) -> TerminalValidatedCopyOutcome {
        guard source.sourceID == context.sourceID, context.isStillEligible(against: gate) else { return .invalidatedBeforeCopy }
        let changed = copy(source, &frame)
        guard !frame.isAccessRevoked, frame.renderTicket?.isVisible != false, context.isStillEligible(against: gate) else {
            frame = TerminalRenderFrame()
            return .invalidatedDuringCopy
        }
        return .copied(changed: changed, context: context)
    }
}

// MARK: - Mandatory Physical Layer Isolation (B4)

public struct TerminalLayerIsolationEvent: Equatable, Sendable {
    public let isolationEpoch: UInt64; public let previousSessionID: UInt64; public let newSessionID: UInt64
    public let revokedLayerID: UInt64; public let activeLayerID: UInt64; public let clearColor: TerminalLinearColor
}

public protocol TerminalLayerSwapDriver: AnyObject, Sendable {
    var activeLayerID: UInt64 { get }
    func swapToFreshLayer(forSessionID newSessionID: UInt64, clearColor: TerminalLinearColor) -> (revokedLayerID: UInt64, activeLayerID: UInt64)
    func detachActiveLayerForUnbind() -> UInt64
}

/// Always-active logical swap driver installed by default so cross-session revocation is NEVER nil/optional.
public final class TerminalLogicalLayerSwapDriver: TerminalLayerSwapDriver, @unchecked Sendable {
    public struct LogicalLayerSnapshot: Equatable, Sendable {
        public let layerID: UInt64; public let isDisplayEligible: Bool; public let displayedClearColor: TerminalLinearColor?
    }

    private struct State: Sendable {
        var nextLayerID: UInt64 = 2
        var active: LogicalLayerSnapshot? = LogicalLayerSnapshot(layerID: 1, isDisplayEligible: true, displayedClearColor: nil)
        var revoked: [LogicalLayerSnapshot] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    public init() {}
    public var activeLayerID: UInt64 { state.withLock { $0.active?.layerID ?? 0 } }
    public var activeLayer: LogicalLayerSnapshot? { state.withLock { $0.active } }
    public var revokedLayers: [LogicalLayerSnapshot] { state.withLock { $0.revoked } }

    public func swapToFreshLayer(forSessionID newSessionID: UInt64, clearColor: TerminalLinearColor) -> (revokedLayerID: UInt64, activeLayerID: UInt64) {
        _ = newSessionID
        return state.withLock { s in
            var revokedID: UInt64 = 0
            if let old = s.active {
                revokedID = old.layerID
                s.revoked.append(LogicalLayerSnapshot(layerID: old.layerID, isDisplayEligible: false, displayedClearColor: old.displayedClearColor))
            }
            let freshID = s.nextLayerID; s.nextLayerID &+= 1
            s.active = LogicalLayerSnapshot(layerID: freshID, isDisplayEligible: true, displayedClearColor: clearColor)
            return (revokedID, freshID)
        }
    }

    public func detachActiveLayerForUnbind() -> UInt64 {
        state.withLock { s in
            guard let old = s.active else { return 0 }
            s.revoked.append(LogicalLayerSnapshot(layerID: old.layerID, isDisplayEligible: false, displayedClearColor: old.displayedClearColor))
            s.active = nil
            return old.layerID
        }
    }
}

/// Mandatory cross-session layer isolator owned unconditionally by every `TerminalRenderSurface` (§5.2.1 B4).
public final class TerminalCrossSessionLayerIsolator: @unchecked Sendable {
    private struct State: Sendable {
        var isolationEpoch: UInt64 = 0; var activeSessionID: UInt64 = 0; var activeLayerID: UInt64
        var revokedLayerIDs: Set<UInt64> = []; var clearColor: TerminalLinearColor = .black
        var driver: any TerminalLayerSwapDriver; var observer: (@Sendable (TerminalLayerIsolationEvent) -> Void)?
    }

    private let state: OSAllocatedUnfairLock<State>
    public init(driver: any TerminalLayerSwapDriver = TerminalLogicalLayerSwapDriver()) {
        self.state = OSAllocatedUnfairLock(initialState: State(activeLayerID: driver.activeLayerID, driver: driver))
    }

    public var activeLayerID: UInt64 { state.withLock { $0.activeLayerID } }
    public var activeSessionID: UInt64 { state.withLock { $0.activeSessionID } }
    public var isolationEpoch: UInt64 { state.withLock { $0.isolationEpoch } }
    public var currentClearColor: TerminalLinearColor { state.withLock { $0.clearColor } }
    public func setObserver(_ observer: (@Sendable (TerminalLayerIsolationEvent) -> Void)?) { state.withLock { $0.observer = observer } }
    public func installDriver(_ driver: any TerminalLayerSwapDriver) {
        state.withLock { s in s.driver = driver; s.activeLayerID = driver.activeLayerID }
    }

    @discardableResult
    public func isolateForSessionSwitch(from previousSessionID: UInt64, to newSessionID: UInt64, clearColor: TerminalLinearColor) -> TerminalLayerIsolationEvent {
        let (driver, prevLayerID, epoch) = state.withLock { s -> (any TerminalLayerSwapDriver, UInt64, UInt64) in
            let oldLayerID = s.activeLayerID
            if oldLayerID != 0 { s.revokedLayerIDs.insert(oldLayerID) }
            s.isolationEpoch &+= 1; s.activeSessionID = newSessionID; s.clearColor = clearColor; s.activeLayerID = 0
            return (s.driver, oldLayerID, s.isolationEpoch)
        }
        let revokedID: UInt64; let freshID: UInt64
        if newSessionID != 0 {
            let swapped = driver.swapToFreshLayer(forSessionID: newSessionID, clearColor: clearColor)
            revokedID = swapped.revokedLayerID != 0 ? swapped.revokedLayerID : prevLayerID; freshID = swapped.activeLayerID
        } else {
            let detached = driver.detachActiveLayerForUnbind()
            revokedID = detached != 0 ? detached : prevLayerID; freshID = 0
        }
        let observer = state.withLock { s -> (@Sendable (TerminalLayerIsolationEvent) -> Void)? in
            if revokedID != 0 { s.revokedLayerIDs.insert(revokedID) }
            if s.isolationEpoch == epoch { s.activeLayerID = freshID } else if freshID != 0 { s.revokedLayerIDs.insert(freshID) }
            return s.observer
        }
        let event = TerminalLayerIsolationEvent(
            isolationEpoch: epoch, previousSessionID: previousSessionID, newSessionID: newSessionID,
            revokedLayerID: revokedID, activeLayerID: freshID, clearColor: clearColor
        )
        observer?(event)
        return event
    }

    public func syncSessionWithoutSwap(_ sessionID: UInt64) {
        state.withLock { s in s.activeSessionID = sessionID; if s.activeLayerID == 0 { s.activeLayerID = s.driver.activeLayerID } }
    }

    public func isLayerEligible(layerID: UInt64, forSessionID sessionID: UInt64) -> Bool {
        state.withLock { s in layerID != 0 && layerID == s.activeLayerID && !s.revokedLayerIDs.contains(layerID) && s.activeSessionID == sessionID }
    }

    public func isLayerRevoked(_ layerID: UInt64) -> Bool { state.withLock { $0.revokedLayerIDs.contains(layerID) } }
    public func isSessionActive(_ sessionID: UInt64) -> Bool { state.withLock { $0.activeSessionID != 0 && $0.activeSessionID == sessionID } }
    public func makePreCommitGate(sessionGate: TerminalSurfaceSessionGate) -> @Sendable (TerminalSubmissionToken, TerminalGPURenderTarget) -> Bool {
        { [weak sessionGate, weak self] token, target in
            guard let sessionGate, let self, sessionGate.isEligible(token), self.isSessionActive(token.sessionID) else { return false }
            #if canImport(QuartzCore) && canImport(Metal)
            if case .metalDrawable(let box) = target, !self.isMetalLayerEligibleIfPhysical(box.drawable.layer) { return false }
            #else
            _ = target
            #endif
            return true
        }
    }
    #if canImport(QuartzCore) && canImport(Metal)
    public func isMetalLayerEligibleIfPhysical(_ layer: CAMetalLayer) -> Bool {
        let driver = state.withLock { $0.driver }
        guard let metalDriver = driver as? TerminalMetalLayerSwapDriver else { return true }
        return metalDriver.isMetalLayerEligible(layer)
    }
    #endif
}

extension OnceDrawableSlotRelease {
    static func make(for drawableSource: (any TerminalDrawableProviding)?, target: TerminalGPURenderTarget) -> OnceDrawableSlotRelease? {
        guard let src = drawableSource else { return nil }
        #if canImport(QuartzCore) && canImport(Metal)
        if let iso = src as? TerminalIsolatedMetalLayerDrawableSource, case .metalDrawable(let box) = target {
            let layerID = iso.swapDriver.layerID(for: box.drawable.layer)
            if layerID != 0 { return OnceDrawableSlotRelease { iso.releaseDrawableSlot(forLayerID: layerID) } }
        }
        #else
        _ = target
        #endif
        return OnceDrawableSlotRelease { src.releaseDrawableSlot() }
    }
}

#if canImport(QuartzCore) && canImport(Metal)
public final class TerminalMetalLayerBox: @unchecked Sendable {
    public let layer: CAMetalLayer
    public init(_ layer: CAMetalLayer) { self.layer = layer }
}

/// Physical QuartzCore + Metal layer swap driver detaching/hiding old `CAMetalLayer`s immediately
/// (with `CATransaction.setDisableActions(true)`) and presenting a fresh target-clear-colored layer.
public final class TerminalMetalLayerSwapDriver: TerminalLayerSwapDriver, @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var nextLayerID: UInt64 = 2; var activeLayerID: UInt64 = 1
        var activeLayer: CAMetalLayer?; var templateLayer: CAMetalLayer; var containerLayer: CALayer?
        var layerIDsByObject: [ObjectIdentifier: UInt64]; var revokedObjectIDs: Set<ObjectIdentifier> = []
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
        self.storage = State(
            activeLayer: initialLayer, templateLayer: initialLayer,
            containerLayer: containerLayer ?? initialLayer.superlayer,
            layerIDsByObject: [ObjectIdentifier(initialLayer): 1],
            installReplacement: installReplacement, onLayerReplaced: onLayerReplaced
        )
    }

    public var activeLayerID: UInt64 { lock.withLockUnchecked { storage.activeLayerID } }
    public var currentMetalLayer: CAMetalLayer? { lock.withLockUnchecked { storage.activeLayer } }
    public func layerID(for layer: CAMetalLayer) -> UInt64 { let id = ObjectIdentifier(layer); return lock.withLockUnchecked { storage.layerIDsByObject[id] ?? 0 } }

    public func currentEligibleLayer(forSessionID sessionID: UInt64, isolator: TerminalCrossSessionLayerIsolator) -> (layer: CAMetalLayer, layerID: UInt64)? {
        guard let pair = lock.withLockUnchecked({ () -> (CAMetalLayer, UInt64)? in
            guard let layer = storage.activeLayer, storage.activeLayerID != 0 else { return nil }
            return (layer, storage.activeLayerID)
        }), isolator.isLayerEligible(layerID: pair.1, forSessionID: sessionID) else { return nil }
        return pair
    }

    public func isMetalLayerEligible(_ layer: CAMetalLayer) -> Bool {
        let objID = ObjectIdentifier(layer)
        return lock.withLockUnchecked { storage.activeLayer.map { ObjectIdentifier($0) == objID } == true && !storage.revokedObjectIDs.contains(objID) }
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
            if let old { storage.revokedObjectIDs.insert(ObjectIdentifier(old)); storage.templateLayer = old }
            let freshID = storage.nextLayerID
            storage.nextLayerID &+= 1
            return (old, storage.templateLayer, storage.activeLayerID, freshID, storage.containerLayer ?? old?.superlayer, storage.installReplacement, storage.onLayerReplaced)
        }

        let fresh = Self.cloneLayer(from: snap.template, clearColor: clearColor)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let old = snap.old { old.isHidden = true; old.opacity = 0; old.removeFromSuperlayer() }
        if let install = snap.install { install(TerminalMetalLayerBox(fresh), snap.old.map(TerminalMetalLayerBox.init)) }
        else if let container = snap.container { container.addSublayer(fresh) }
        CATransaction.commit()

        lock.withLockUnchecked {
            storage.activeLayer = fresh; storage.templateLayer = fresh; storage.activeLayerID = snap.freshID
            storage.layerIDsByObject[ObjectIdentifier(fresh)] = snap.freshID
            if storage.containerLayer == nil { storage.containerLayer = fresh.superlayer ?? snap.container }
        }
        snap.notify?(snap.old.map(TerminalMetalLayerBox.init), TerminalMetalLayerBox(fresh), newSessionID)
        return (snap.oldID, snap.freshID)
    }

    public func detachActiveLayerForUnbind() -> UInt64 {
        let snap = lock.withLockUnchecked { () -> (
            old: CAMetalLayer?, oldID: UInt64,
            notify: (@Sendable (TerminalMetalLayerBox?, TerminalMetalLayerBox?, UInt64) -> Void)?
        ) in
            let old = storage.activeLayer
            let oldID = storage.activeLayerID
            if let old { storage.revokedObjectIDs.insert(ObjectIdentifier(old)); storage.templateLayer = old }
            storage.activeLayer = nil; storage.activeLayerID = 0
            return (old, oldID, storage.onLayerReplaced)
        }
        if let old = snap.old {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            old.isHidden = true; old.opacity = 0; old.removeFromSuperlayer()
            CATransaction.commit()
            snap.notify?(TerminalMetalLayerBox(old), nil, 0)
        }
        return snap.oldID
    }

    private static func cloneLayer(from src: CAMetalLayer, clearColor: TerminalLinearColor) -> CAMetalLayer {
        let fresh = CAMetalLayer()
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
