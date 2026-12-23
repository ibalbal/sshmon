import Foundation

/// Authoritative identity of the bound render source and its render-access generation
/// (increments on session switch, unbind, revocation, and PTY replacement).
public struct TerminalBindingIdentity: Equatable, Hashable, Sendable {
    public static let unbound = TerminalBindingIdentity(sessionID: 0, accessGeneration: 0)

    public let sessionID: UInt64
    public let accessGeneration: UInt64

    public init(sessionID: UInt64, accessGeneration: UInt64) {
        self.sessionID = sessionID
        self.accessGeneration = accessGeneration
    }
}

extension TerminalRenderSource {
    public var currentBindingIdentity: TerminalBindingIdentity {
        let snap = renderAccess.snapshot
        guard snap.mode == .allowed else { return .unbound }
        return TerminalBindingIdentity(sessionID: sourceID, accessGeneration: snap.generation)
    }
}

extension TerminalPresentationState {
    /// Clears all session-scoped presentation fields (IME preedit, hover link, interaction gesture/activity,
    /// sub-row scroll offset) while preserving view-scoped layout, appearance, and focus ownership.
    @discardableResult
    public mutating func clearSessionScopedState() -> Bool {
        var changed = false
        if interaction.ime != nil
            || interaction.hoveredLink != nil
            || interaction.linkModifierActive
            || interaction.isInteractiveGestureActive
            || interaction.lastInputEventSequence != 0
            || interaction.lastInputActivityTime != nil {
            interaction.ime = nil
            interaction.hoveredLink = nil
            interaction.linkModifierActive = false
            interaction.isInteractiveGestureActive = false
            interaction.lastInputEventSequence = 0
            interaction.lastInputActivityTime = nil
            interaction.interactionRevision &+= 1
            changed = true
        }
        if abs(transform.subrowOffset) > 1e-6 {
            transform.subrowOffset = 0
            transform.transformRevision &+= 1
            changed = true
        }
        return changed
    }
}

/// Physical swaps must finish synchronously before revoke returns. Only binding
/// operations use this queue. GPU callbacks, ticket reads and rendering never sync to it.
final class TerminalSurfaceRenderAccess: TerminalRenderAccessObserver, @unchecked Sendable {
    private let bindings = DispatchQueue(label: "com.airtty.render.binding")
    private let bindingKey = DispatchSpecificKey<Void>()
    private weak var surface: TerminalRenderSurface?
    private var requested: TerminalRenderSource?
    private var clearColor: TerminalLinearColor?
    private var generation: UInt64?
    private var closed = false

    init() { bindings.setSpecific(key: bindingKey, value: ()) }

    // Identity and layer notifications may synchronously reenter the same binding.
    private func serialize(_ operation: () -> Void) {
        if DispatchQueue.getSpecific(key: bindingKey) != nil { operation() }
        else { bindings.sync(execute: operation) }
    }

    func bind(_ source: any TerminalFrameProviding, color: TerminalLinearColor?, to surface: TerminalRenderSurface) {
        serialize {
            guard !closed else { return }
            let old = requested
            let previous = generation
            self.surface = surface
            requested = source as? TerminalRenderSource
            clearColor = color
            if old?.sourceID != source.sourceID { old?.renderAccess.remove(self) }
            guard let requested else {
                generation = nil
                surface.applyBind(source, clearColor: color)
                return
            }
            let snapshot = requested.renderAccess.observe(self)
            generation = snapshot.generation
            // A transition can race a same-source bind before its notification.
            if snapshot.mode != .allowed || (old?.sourceID == source.sourceID && previous != generation) {
                if surface.activeGenerations.sessionID != 0 { surface.applyUnbind() }
            }
            if snapshot.mode == .allowed && self.requested?.sourceID == source.sourceID && generation == snapshot.generation {
                surface.applyBind(source, clearColor: color, ticket: .init(owner: requested.renderAccess, generation: snapshot.generation))
            }
        }
    }

    func renderAccessChanged(_ access: TerminalRenderAccess) {
        serialize {
            guard let requested, requested.renderAccess === access, let surface else { return }
            let snapshot = access.snapshot
            guard generation != snapshot.generation else { return }
            generation = snapshot.generation
            // Even a coalesced suspend/authorize pair invalidates the old layer,
            // cached scenes and all old binding tokens before reading again.
            if surface.activeGenerations.sessionID != 0 { surface.applyUnbind() }
            if snapshot.mode == .allowed && self.requested?.renderAccess === access && generation == snapshot.generation {
                surface.applyBind(requested, clearColor: clearColor, ticket: .init(owner: access, generation: snapshot.generation))
            }
        }
    }

    func unbind(_ surface: TerminalRenderSurface, closing: Bool = false) {
        serialize {
            guard !closed else { return }
            closed = closing
            requested?.renderAccess.remove(self)
            requested = nil
            generation = nil
            if !closing || surface.activeGenerations.sessionID != 0 { surface.applyUnbind() }
        }
    }
}

extension TerminalRenderScene {
    func isCapturable(on gate: TerminalSurfaceSessionGate) -> Bool {
        let current = gate.current
        return current.sessionID == sessionID && current.bindingGeneration == bindingGeneration && hasRenderAccess
    }
}

extension TerminalRenderSurface {
    public var currentBindingIdentity: TerminalBindingIdentity { mailbox.currentBindingIdentity }
    public var onBindingIdentityChanged: (@Sendable (TerminalBindingIdentity) -> Void)? {
        get { mailbox.onBindingIdentityChanged }
        set { mailbox.onBindingIdentityChanged = newValue }
    }

    public func captureOffscreen(
        on windowThread: TerminalWindowRenderThread,
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        let gate = sessionGate
        let binding = gate.current
        guard binding.sessionID != 0 else { completion(.success(nil)); return }
        windowThread.captureOffscreen(surface: self) { result in
            let current = gate.current
            guard current.sessionID == binding.sessionID, current.bindingGeneration == binding.bindingGeneration else {
                completion(.success(nil))
                return
            }
            completion(result)
        }
    }
}

extension TerminalSurfaceMailbox {
    func beginBind(
        source: any TerminalFrameProviding, clearColor: TerminalLinearColor?, ticket: TerminalRenderAccessTicket? = nil
    ) -> (oldBinding: TerminalRenderBinding?, isCrossSession: Bool, previousSessionID: UInt64, tuple: TerminalSurfaceGenerationTuple, resolvedClearColor: TerminalLinearColor, accepted: Bool) {
        let newSessionID = source.sourceID
        let out = storage.withLock { box -> (TerminalRenderBinding?, Bool, UInt64, TerminalSurfaceGenerationTuple, TerminalLinearColor, Bool, TerminalBindingIdentity?, (@Sendable (TerminalBindingIdentity) -> Void)?) in
            let fallbackClear = clearColor ?? MetalColorSpace.linearColor(from: box.presentation.appearance.defaultBackground)
            guard !box.isClosed else { return (nil, false, 0, sessionGate.current, fallbackClear, false, nil, nil) }
            let previousID = box.activeSourceID
            let crossSession = (previousID != newSessionID)
            if crossSession { box.pendingCrossSessionTransition = true }
            let old = box.activeBinding
            let nextIdentity = TerminalBindingIdentity(sessionID: newSessionID, accessGeneration: ticket?.generation ?? 0)
            let identityChanged = (box.activeBindingIdentity != nextIdentity)
            if identityChanged {
                box.activeBindingIdentity = nextIdentity
                _ = box.presentation.clearSessionScopedState()
            }
            box.boundTicket = ticket
            box.activeBinding = nil; box.activeSourceID = newSessionID

            let tuple = sessionGate.update { t in
                t.sessionID = newSessionID; t.bindingGeneration &+= 1
                if crossSession { t.surfaceGeneration &+= 1 }
            }
            Self.resetDroppedPresentationState(&box)
            if crossSession {
                box.publishedSnapshot = nil; box.publishedSceneRevision = 0
                box.lastPresentedSubmissionID = 0; box.pendingAsyncFailureSubmissionID = 0
                box.inFlightSnapshots.removeAll(keepingCapacity: true)
            }
            box.pendingRebind = TerminalPendingSourceRebind(
                source: source, clearColorOverride: clearColor, isCrossSession: crossSession,
                hadCrossSessionTransition: box.pendingCrossSessionTransition,
                previousSessionID: previousID, newSessionID: newSessionID,
                newBindingGeneration: tuple.bindingGeneration, newSurfaceGeneration: tuple.surfaceGeneration
            )
            return (old, crossSession, previousID, tuple, fallbackClear, true, identityChanged ? nextIdentity : nil, identityChanged ? box.onBindingIdentityChanged : nil)
        }
        if let changedID = out.6 { out.7?(changedID) }
        return (out.0, out.1, out.2, out.3, out.4, out.5)
    }

    func finishBind(newBinding: TerminalRenderBinding, expectedGeneration: UInt64) -> Bool {
        storage.withLock { box in
            guard !box.isClosed, sessionGate.current.bindingGeneration == expectedGeneration else { return true }
            box.activeBinding = newBinding
            return false
        }
    }

    func unbind(diagnostics: TerminalRenderDiagnostics) -> (oldBinding: TerminalRenderBinding?, previousSessionID: UInt64, tuple: TerminalSurfaceGenerationTuple) {
        let result = storage.withLock { box -> (TerminalRenderBinding?, UInt64, TerminalSurfaceGenerationTuple, [SendableSignpostState], [SendableSignpostState], Bool, (@Sendable (TerminalBindingIdentity) -> Void)?) in
            let old = box.activeBinding; let prev = box.activeSourceID
            let identityChanged = (box.activeBindingIdentity != .unbound)
            box.activeBindingIdentity = .unbound
            if identityChanged { _ = box.presentation.clearSessionScopedState() }
            box.pendingAsyncFailureSubmissionID = 0
            box.boundTicket = nil
            box.activeBinding = nil; box.activeSourceID = 0
            box.publishedSnapshot = nil; box.publishedSceneRevision = 0; box.lastPresentedSubmissionID = 0
            Self.resetDroppedPresentationState(&box)
            box.inFlightSnapshots.removeAll(keepingCapacity: true)
            let (gpuSp, presSp) = Self.drainAllSignposts(&box)
            let tuple = sessionGate.update { t in t.sessionID = 0; t.bindingGeneration &+= 1; t.surfaceGeneration &+= 1 }
            box.pendingCrossSessionTransition = true
            box.pendingRebind = TerminalPendingSourceRebind(
                source: nil, clearColorOverride: nil, isCrossSession: true,
                hadCrossSessionTransition: true,
                previousSessionID: prev, newSessionID: 0,
                newBindingGeneration: tuple.bindingGeneration, newSurfaceGeneration: tuple.surfaceGeneration
            )
            return (old, prev, tuple, gpuSp, presSp, identityChanged, identityChanged ? box.onBindingIdentityChanged : nil)
        }
        Self.endSignposts(gpu: result.3, presented: result.4, diagnostics: diagnostics)
        if result.5 { result.6?(.unbound) }
        return (result.0, result.1, result.2)
    }

    func close(diagnostics: TerminalRenderDiagnostics) -> TerminalRenderBinding? {
        let result = storage.withLock { box -> (TerminalRenderBinding?, [SendableSignpostState], [SendableSignpostState]) in
            guard !box.isClosed else { return (nil, [], []) }
            box.isClosed = true
            let old = box.activeBinding
            box.activeBinding = nil; box.activeBindingIdentity = .unbound; box.publishedSnapshot = nil
            box.lastPresentedSubmissionID = 0; box.onPresentedSnapshot = nil; box.onBindingIdentityChanged = nil
            Self.resetDroppedPresentationState(&box)
            box.inFlightSnapshots.removeAll(); box.inFlightSubmitTimes.removeAll()
            let (gpuSp, presSp) = Self.drainAllSignposts(&box)
            _ = sessionGate.update { t in t.sessionID = 0; t.surfaceGeneration &+= 1; t.bindingGeneration &+= 1 }
            return (old, gpuSp, presSp)
        }
        Self.endSignposts(gpu: result.1, presented: result.2, diagnostics: diagnostics)
        return result.0
    }
}
