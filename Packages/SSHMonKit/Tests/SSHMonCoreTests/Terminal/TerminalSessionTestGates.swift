import Foundation
import os

/// Reusable lock-protected one-shot async gate for deterministic test synchronization.
/// `wait(onParked:)` atomically checks `isOpen` and stores the continuation under the lock
/// before invoking `onParked`, making early-signal and late-wait races impossible.
final class TestAsyncGate: Sendable {
    private struct State: Sendable {
        var isOpen = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let pending = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            guard !s.isOpen else { return [] }
            s.isOpen = true
            let waiters = s.waiters
            s.waiters.removeAll()
            return waiters
        }
        for waiter in pending {
            waiter.resume()
        }
    }

    func wait(onParked: (@Sendable () -> Void)? = nil) async {
        if state.withLock({ $0.isOpen }) {
            onParked?()
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadyOpen = state.withLock { s -> Bool in
                if s.isOpen { return true }
                s.waiters.append(cont)
                return false
            }
            onParked?()
            if alreadyOpen {
                cont.resume()
            }
        }
    }
}
