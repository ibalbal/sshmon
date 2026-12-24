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
        if crossSession { clearFrameProvenance() }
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
        // A rebind can invalidate this read without invalidating the last complete
        // frame. Only applyRebind knows whether the session itself changed.
        var candidate = frame
        let changed = copy(source, &candidate)
        guard !candidate.isAccessRevoked, candidate.renderTicket?.isVisible != false, context.isStillEligible(against: gate) else {
            return .invalidatedDuringCopy
        }
        frame = candidate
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
        let layerID = driver.activeLayerID
        let previous = state.withLock { s in
            let old = s.driver
            s.driver = driver
            s.activeLayerID = layerID
            return old
        }
        withExtendedLifetime(previous) {}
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
        let pending = state.withLock { s in
            s.activeSessionID = sessionID
            return s.activeLayerID == 0 ? (s.driver, s.isolationEpoch) : nil
        }
        guard let (driver, epoch) = pending else { return }
        let layerID = driver.activeLayerID
        state.withLock { s in
            if s.driver === driver, s.isolationEpoch == epoch, s.activeLayerID == 0 { s.activeLayerID = layerID }
        }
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

extension TerminalDrawableProviding {
    /// Capture only the source and original layer identity, never the drawable or surface.
    func slotRelease(for target: TerminalGPURenderTarget) -> @Sendable () -> Void {
        #if canImport(QuartzCore) && canImport(Metal)
        if let source = self as? TerminalIsolatedMetalLayerDrawableSource, case .metalDrawable(let box) = target {
            let layerID = source.swapDriver.layerID(for: box.drawable.layer)
            if layerID != 0 { return { source.releaseDrawableSlot(forLayerID: layerID) } }
        }
        #endif
        return { self.releaseDrawableSlot() }
    }
}
