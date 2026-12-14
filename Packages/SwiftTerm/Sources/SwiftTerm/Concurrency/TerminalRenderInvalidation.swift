import Foundation
import os

/// Coalesced reasons a terminal render surface needs attention from the window render thread.
///
/// The terminal guard only produces `.content`. Presentation parameter updates, blink timers,
/// surface lifecycle events, and GPU retry wakeups all merge into the same per-pane invalidation.
public struct RenderInvalidationReasons: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Terminal content, viewport scroll, selection, search highlights, palette, or images changed.
    public static let content = RenderInvalidationReasons(rawValue: 1 << 0)
    /// Platform presentation inputs (layout, appearance, interaction, transform, accessibility) changed.
    public static let presentation = RenderInvalidationReasons(rawValue: 1 << 1)
    /// Cursor blink phase toggled or requires re-evaluation.
    public static let blink = RenderInvalidationReasons(rawValue: 1 << 2)
    /// Surface visibility, drawable size, scale, device, or rebinding state changed.
    public static let surface = RenderInvalidationReasons(rawValue: 1 << 3)
    /// Prior GPU submission failed or in-flight backpressure released and needs retry.
    public static let retry = RenderInvalidationReasons(rawValue: 1 << 4)

    public static let all: RenderInvalidationReasons = [
        .content, .presentation, .blink, .surface, .retry
    ]
}

/// Per-pane thread-safe coalesced invalidation latch bridging parser, main, and render threads.
///
/// Synchronization contract (§5.2.1):
/// - Producers merge reason bits under a short `OSAllocatedUnfairLock`.
/// - Only an empty → non-empty transition invokes the wake handler, ALWAYS outside the lock,
///   regardless of whether the display link is currently paused.
/// - The window render thread calls `takePending()` BEFORE beginning frame processing so any
///   invalidation arriving during processing re-arms the pending set and fires a fresh wake.
/// - Before pausing the display link, the render thread checks `hasPending` once more.
/// - Unbinding or rebinding advances `generation` so stale wakeups and callbacks are ignored.
public final class TerminalRenderInvalidation: Sendable {
    private struct State: Sendable {
        var pending: RenderInvalidationReasons = []
        var wakeHandler: (@Sendable () -> Void)?
        var generation: UInt64 = 0
        var isClosed = false
        var isWakeSuppressed = false
        var suppressedWakeCount: UInt64 = 0
        var actualWakeCount: UInt64 = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(wakeHandler: (@Sendable () -> Void)? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(wakeHandler: wakeHandler))
    }

    /// Installs or replaces the wakeup callback (typically signaling a window RunLoop `CFRunLoopSource`).
    /// If pending reasons already accumulated prior to installation and wakes are not suppressed,
    /// fires the handler once outside the lock.
    public func setWakeHandler(_ handler: (@Sendable () -> Void)?) {
        let shouldWake: (@Sendable () -> Void)? = state.withLock { current in
            current.wakeHandler = handler
            guard !current.isClosed, !current.isWakeSuppressed, !current.pending.isEmpty else { return nil }
            if handler != nil {
                current.actualWakeCount &+= 1
            }
            return handler
        }
        shouldWake?()
    }

    /// Suppresses RunLoop wakeups while keeping dirty bits coalesced (used for hidden/minimized/
    /// backgrounded/zero-size surfaces to guarantee zero wakeups while hidden, S5).
    /// Passing `false` unsuppresses and fires at most one wakeup if dirty reasons accumulated while hidden.
    public func setWakeSuppressed(_ suppressed: Bool) {
        let wake: (@Sendable () -> Void)? = state.withLock { current in
            guard !current.isClosed, current.isWakeSuppressed != suppressed else { return nil }
            current.isWakeSuppressed = suppressed
            guard !suppressed, !current.pending.isEmpty, let handler = current.wakeHandler else { return nil }
            current.actualWakeCount &+= 1
            return handler
        }
        wake?()
    }

    /// Atomically merges `reasons`, enables wakeup suppression for all subsequent invalidations, and
    /// emits at most one wakeup for the transition into hidden/non-renderable state so the render
    /// thread can pause its display link and cancel timers (S5).
    public func invalidateAndSuppress(_ reasons: RenderInvalidationReasons) {
        let wake: (@Sendable () -> Void)? = state.withLock { current in
            guard !current.isClosed else { return nil }
            let wasSuppressed = current.isWakeSuppressed
            current.isWakeSuppressed = true
            if !reasons.isEmpty {
                current.pending.formUnion(reasons)
            }
            guard !wasSuppressed, let handler = current.wakeHandler else {
                if wasSuppressed && !reasons.isEmpty {
                    current.suppressedWakeCount &+= 1
                }
                return nil
            }
            current.actualWakeCount &+= 1
            return handler
        }
        wake?()
    }

    /// Atomically clears wakeup suppression, merges `reasons`, and fires one wakeup so the render
    /// thread fetches the latest accumulated state once on becoming visible (S5).
    public func unsuppressAndInvalidate(_ reasons: RenderInvalidationReasons) {
        let wake: (@Sendable () -> Void)? = state.withLock { current in
            guard !current.isClosed else { return nil }
            current.isWakeSuppressed = false
            if !reasons.isEmpty {
                current.pending.formUnion(reasons)
            }
            guard !current.pending.isEmpty, let handler = current.wakeHandler else { return nil }
            current.actualWakeCount &+= 1
            return handler
        }
        wake?()
    }

    public var isWakeSuppressed: Bool {
        state.withLock { $0.isWakeSuppressed }
    }

    public var suppressedWakeCount: UInt64 {
        state.withLock { $0.suppressedWakeCount }
    }

    public var actualWakeCount: UInt64 {
        state.withLock { $0.actualWakeCount }
    }

    /// Coalesces `reasons` into the pending set. Triggers the wake handler outside the lock
    /// if and only if wakes are not suppressed and the pending set transitioned from empty to non-empty.
    public func invalidate(_ reasons: RenderInvalidationReasons) {
        guard !reasons.isEmpty else { return }
        let wake: (@Sendable () -> Void)? = state.withLock { current in
            guard !current.isClosed else { return nil }
            let wasEmpty = current.pending.isEmpty
            current.pending.formUnion(reasons)
            if current.isWakeSuppressed {
                current.suppressedWakeCount &+= 1
                return nil
            }
            guard wasEmpty, let handler = current.wakeHandler else { return nil }
            current.actualWakeCount &+= 1
            return handler
        }
        wake?()
    }

    /// Atomically drains and returns all pending reasons. Must be invoked by the render thread
    /// BEFORE starting frame work so concurrent invalidations during work are preserved.
    public func takePending() -> RenderInvalidationReasons {
        state.withLock { current in
            let drained = current.pending
            current.pending = []
            return drained
        }
    }

    /// Non-destructively checks whether any invalidation reasons are queued.
    public var hasPending: Bool {
        state.withLock { !$0.pending.isEmpty }
    }

    /// Non-destructively reads the currently pending reasons.
    public func peekPending() -> RenderInvalidationReasons {
        state.withLock { $0.pending }
    }

    /// Monotonic generation incremented on rebind/unbind/close to reject stale callbacks.
    public var currentGeneration: UInt64 {
        state.withLock { $0.generation }
    }

    /// Advances and returns the binding/surface invalidation generation.
    @discardableResult
    public func advanceGeneration() -> UInt64 {
        state.withLock { current in
            current.generation &+= 1
            return current.generation
        }
    }

    /// Permanently closes this invalidation latch, clearing any wake handler and advancing generation.
    public func close() {
        state.withLock { current in
            current.isClosed = true
            current.pending = []
            current.wakeHandler = nil
            current.generation &+= 1
        }
    }
}

/// Active subscription binding a `TerminalRenderSource` to a pane's `TerminalRenderInvalidation`.
///
/// `unbind()` is idempotent and thread-safe. Dropping the last reference automatically unbinds.
public final class TerminalRenderBinding: Sendable {
    private struct State: Sendable {
        var isBound = true
        var onUnbind: (@Sendable () -> Void)?
    }

    /// Stable identity of the bound `TerminalRenderSource` / guard (session isolation).
    public let sourceID: UInt64
    /// Monotonic binding generation assigned at `bind(to:)` time.
    public let generation: UInt64
    private let state: OSAllocatedUnfairLock<State>

    public init(
        sourceID: UInt64,
        generation: UInt64,
        onUnbind: @escaping @Sendable () -> Void
    ) {
        self.sourceID = sourceID
        self.generation = generation
        self.state = OSAllocatedUnfairLock(initialState: State(isBound: true, onUnbind: onUnbind))
    }

    public var isBound: Bool {
        state.withLock { $0.isBound }
    }

    /// Idempotently removes this subscription from the source. Safe to call multiple times from any thread.
    public func unbind() {
        let callback: (@Sendable () -> Void)? = state.withLock { current in
            guard current.isBound else { return nil }
            current.isBound = false
            let cb = current.onUnbind
            current.onUnbind = nil
            return cb
        }
        callback?()
    }

    deinit {
        unbind()
    }
}
