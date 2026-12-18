import Foundation

/// Serializes physical binding changes only. Render steps, GPU callbacks and
/// parser operations never take this lock. Notifications can reenter bind.
final class TerminalSurfaceRenderAccess: TerminalRenderAccessObserver, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private weak var surface: TerminalRenderSurface?
    private var requested: TerminalRenderSource?
    private var clearColor: TerminalLinearColor?
    private var generation: UInt64?
    private var closed = false

    func bind(_ source: any TerminalFrameProviding, color: TerminalLinearColor?, to surface: TerminalRenderSurface) {
        lock.lock()
        defer { lock.unlock() }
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

    func renderAccessChanged(_ access: TerminalRenderAccess) {
        lock.lock()
        defer { lock.unlock() }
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

    func unbind(_ surface: TerminalRenderSurface, closing: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = closing
        requested?.renderAccess.remove(self)
        requested = nil
        generation = nil
        if !closing || surface.activeGenerations.sessionID != 0 { surface.applyUnbind() }
    }
}

extension TerminalRenderScene {
    func isCapturable(on gate: TerminalSurfaceSessionGate) -> Bool {
        let current = gate.current
        return current.sessionID == sessionID && current.bindingGeneration == bindingGeneration && hasRenderAccess
    }
}

extension TerminalRenderSurface {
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
