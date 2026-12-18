import os

/// An immutable read/commit capability. It never retains the parser or its buffers.
struct TerminalRenderAccessTicket: Sendable {
    let owner: TerminalRenderAccess
    let generation: UInt64

    var isVisible: Bool { owner.snapshot.displays(generation) }
    var isCurrent: Bool { owner.snapshot.permits(generation) }

    /// Only the final handoff (frame swap or commandBuffer.commit) belongs here.
    /// No encoding, GPU waits, parser locks or client callbacks.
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
    private struct State: Sendable {
        var snapshot = Snapshot()
        var observers: [Observer] = []
    }

    private let storage = OSAllocatedUnfairLock(initialState: State())
    var snapshot: Snapshot { storage.withLock { $0.snapshot } }

    fileprivate func commit(_ generation: UInt64, _ handoff: () -> Void) -> Bool {
        storage.withLockUnchecked { state in
            guard state.snapshot.permits(generation) else { return false }
            handoff()
            return true
        }
    }

    func observe(_ observer: any TerminalRenderAccessObserver) -> Snapshot {
        storage.withLock { state in
            state.observers.removeAll { $0.value == nil || $0.value === observer }
            state.observers.append(Observer(value: observer))
            return state.snapshot
        }
    }

    func remove(_ observer: any TerminalRenderAccessObserver) {
        storage.withLock { state in
            state.observers.removeAll { $0.value == nil || $0.value === observer }
        }
    }

    // Connectivity gates reads and commits without changing the physical binding generation.
    func pause() {
        storage.withLock { $0.snapshot.paused = true }
    }

    func transition(to mode: Mode) -> Bool {
        let (changed, observers) = storage.withLock { state -> (Bool, [any TerminalRenderAccessObserver]) in
            let resuming = state.snapshot.paused && mode == .allowed
            state.snapshot.paused = false
            let changed = state.snapshot.mode != .revoked && state.snapshot.mode != mode
            if changed {
                state.snapshot.generation += 1
                state.snapshot.mode = mode
            }
            // Concurrent revokers must also finish synchronous layer isolation.
            return (changed || resuming, changed || mode == .revoked ? state.observers.compactMap(\.value) : [])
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
