import os

/// An immutable read/commit capability. It never retains the parser or its buffers.
struct TerminalRenderAccessTicket: Sendable {
    let owner: TerminalRenderAccess
    let generation: UInt64

    var isVisible: Bool { owner.snapshot.displays(generation) }
    var isCurrent: Bool { owner.snapshot.permits(generation) }

    /// Final frame swap or Metal submission only. No encoding, GPU waits or client callbacks.
    func commit(_ handoff: () -> Void) -> Bool {
        owner.commit(generation, handoff)
    }
}

protocol TerminalRenderAccessObserver: AnyObject, Sendable {
    func renderAccessChanged(_ access: TerminalRenderAccess)
}

final class TerminalRenderAccess: Sendable {
    enum Mode { case allowed, suspended, revoked }

    struct Snapshot: Sendable {
        var mode: Mode = .allowed
        var generation: UInt64 = 1
        var paused = false

        func permits(_ expected: UInt64) -> Bool { !paused && displays(expected) }

        func displays(_ expected: UInt64) -> Bool {
            mode == .allowed && generation == expected
        }
    }

    private struct Observer: Sendable {
        weak var value: (any TerminalRenderAccessObserver)?
    }

    // Lock order is gate -> published. CA callbacks only take published. It is a
    // leaf lock: copy values only, never call out, wait or acquire another lock.
    private let gate = OSAllocatedUnfairLock(initialState: [Observer]())
    private let published = OSAllocatedUnfairLock(initialState: Snapshot())
    var snapshot: Snapshot { published.withLock { $0 } }

    fileprivate func commit(_ generation: UInt64, _ handoff: () -> Void) -> Bool {
        gate.withLockUnchecked { _ in
            guard snapshot.permits(generation) else { return false }
            // gate is the revocation barrier. Keep the final handoff (addPresentedHandler,
            // present and commit) inside it so revoke cannot return between authorization
            // and submission. CA callbacks read only published and never wait for gate.
            handoff()
            return true
        }
    }

    func observe(_ observer: any TerminalRenderAccessObserver) -> Snapshot {
        gate.withLock { observers in
            observers.removeAll { $0.value == nil || $0.value === observer }
            observers.append(Observer(value: observer))
            return snapshot
        }
    }

    func remove(_ observer: any TerminalRenderAccessObserver) {
        gate.withLock { observers in
            observers.removeAll { $0.value == nil || $0.value === observer }
        }
    }

    // Connectivity gates reads and commits without changing the physical binding generation.
    func pause() {
        gate.withLock { _ in published.withLock { $0.paused = true } }
    }

    func transition(to mode: Mode) -> Bool {
        let (changed, observers) = gate.withLock { observers -> (Bool, [any TerminalRenderAccessObserver]) in
            var next = snapshot
            let resuming = next.paused && mode == .allowed
            next.paused = false
            let changed = next.mode != .revoked && next.mode != mode
            if changed {
                next.generation += 1
                next.mode = mode
            }
            published.withLock { [next] in $0 = next }
            // Concurrent revokers must also finish synchronous layer isolation.
            return (changed || resuming, changed || mode == .revoked ? observers.compactMap(\.value) : [])
        }
        for observer in observers { observer.renderAccessChanged(self) }
        return changed
    }
}

extension TerminalStateGuard {
    public func pauseRenderAccess() { renderAccess.pause() }
    public func suspendRenderAccess() { changeRenderAccess(to: .suspended) }
    public func authorizeRenderAccess() { changeRenderAccess(to: .allowed) }
    public func revokeRenderAccess() { changeRenderAccess(to: .revoked) }

    private func changeRenderAccess(to mode: TerminalRenderAccess.Mode) {
        if renderAccess.transition(to: mode) { notifyContentInvalidated() }
    }
}
