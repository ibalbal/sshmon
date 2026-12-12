import Foundation
import os

/// Old view timers borrow this token weakly. Once the interval ends, they
/// cannot touch an engine that has since been handed to another queue.
final class TerminalSyncWindow {
    let deadline: ContinuousClock.Instant
    init(guarded: Bool) {
        deadline = .now + (guarded ? .milliseconds(150) : .seconds(1))
    }
}

public enum TerminalSemanticMark: Sendable, Equatable {
    case promptStart, commandStart, commandExecuted, commandFinished(exitCode: Int?)

    init(_ kind: BufferLineSemanticMarker.Kind) {
        switch kind {
        case .promptStart: self = .promptStart
        case .commandStart: self = .commandStart
        case .commandExecuted: self = .commandExecuted
        case .commandFinished(let code): self = .commandFinished(exitCode: code)
        }
    }
}

public enum TerminalParseEvent: Sendable, Equatable {
    case title(String), workingDirectory(URL), semanticMark(TerminalSemanticMark)
    case alternateScreen(Bool), synchronizedOutput(Bool), bell
    case send(Data), clipboardCopy(Data), notification(title: String, body: String)
    case sizeChanged(cols: Int, rows: Int)
}

public struct TerminalParseBudget: Sendable {
    public let time: Duration
    public let bytes: Int

    public init(time: Duration = .milliseconds(2), bytes: Int = 65536) {
        precondition(time > .zero && bytes > 0)
        self.time = min(time, .milliseconds(2))
        self.bytes = min(bytes, 65536)
    }
}

/// Transfer exclusive ownership at initialization. The session's serial parser
/// is the only content writer. Other callers may only copy frames or manipulate
/// viewport scalars via the dedicated API. Never leak a borrowed engine object.
public final class TerminalStateGuard: Sendable {
    private let lock = OSAllocatedUnfairLock<Void>()
    // An unfair lock alone lets the parser repeatedly reacquire it before
    // a woken renderer gets scheduled. Give already queued viewport requests
    // a turn between slices. Only the parser waits, always outside the lock.
    private let viewportRequests = DispatchGroup()
    private let owner: Owner

    // All accesses require lock except parser-only reads of stable content
    // while a checkpoint is being encoded. Scalar snapshots always take lock.
    private final class Owner: @unchecked Sendable {
        let terminal: Terminal
        let events: TerminalEventCollector
        var readingContent = false
        init(_ terminal: Terminal, events: TerminalEventCollector) {
            self.events = events
            self.terminal = terminal
            precondition(!terminal.guardedParser, "Terminal already has an owner")
            events.alternate = terminal.isCurrentBufferAlternate
            terminal.tdel = events
        }
    }

    /// Transfer an idle engine. Finish any outstanding legacy DEC 2026
    /// interval on its original queue before moving the engine.
    public convenience init(terminal: sending Terminal) {
        self.init(terminal, events: TerminalEventCollector())
    }

    private init(_ terminal: Terminal, events: TerminalEventCollector) {
        precondition(terminal.synchronizedOutputDeadline == nil, "Finish legacy synchronized output first")
        owner = Owner(terminal, events: events)
        terminal.stateOwner = self
    }

    public convenience init(options: TerminalOptions = .default) {
        let events = TerminalEventCollector()
        self.init(Terminal(delegate: events, options: options), events: events)
    }

    func requireLock() { lock.precondition(.owner) }

    /// Parser only. Keep this synchronous, bounded and non-reentrant. Never
    /// return or retain references to Terminal, Buffer or BufferLine.
    public func withLock<R>(_ body: (Terminal) throws -> R) rethrows -> R {
        lock.precondition(.notOwner)
        viewportRequests.wait()
        return try lock.withLockUnchecked {
            precondition(!owner.readingContent, "Overlapping parser operations")
            return try body(owner.terminal)
        }
    }

    /// Read content or read/write viewport scalars. No content mutation.
    func withViewportLock<R>(_ body: (Terminal) throws -> R) rethrows -> R {
        lock.precondition(.notOwner)
        viewportRequests.enter()
        defer { viewportRequests.leave() }
        return try lock.withLockUnchecked { try body(owner.terminal) }
    }

    /// Parser-only long read between slices. Use getActiveLine or
    /// getScrollInvariantLine and getCharacter(for:) for screen probes.
    /// Do not mutate or retain any engine objects. Never access viewport
    /// scalars here (including getLine). Obtain scrollState separately.
    public func readContent<R: Sendable>(_ body: (Terminal) throws -> R) rethrows -> R {
        withLock { _ in owner.readingContent = true }
        defer { withViewportLock { _ in owner.readingContent = false } }
        return try body(owner.terminal)
    }

    public func drainEvents() -> [TerminalParseEvent] {
        withLock { _ in owner.events.drain() }
    }

    /// Restoration changes the baseline without emitting a screen switch.
    func didRestoreState() {
        requireLock()
        owner.events.alternate = owner.terminal.isCurrentBufferAlternate
    }

    public var synchronizedOutputDeadline: ContinuousClock.Instant? {
        withViewportLock { $0.synchronizedOutputDeadline }
    }

    @discardableResult
    public func expireSynchronizedOutput(at now: ContinuousClock.Instant = .now) -> Bool {
        withLock { $0.expireSynchronizedOutput(at: now) }
    }

    /// One bounded slice. Advance the input by exactly the returned count.
    public func feed(_ data: ArraySlice<UInt8>, budget: TerminalParseBudget = .init()) -> Int {
        withLock { $0.feed(data, budget: budget) }
    }
}

extension Terminal {
    /// The owner arms a one-shot timer on its own queue. Stale wakeups are harmless.
    @discardableResult
    public func expireSynchronizedOutput(at now: ContinuousClock.Instant = .now) -> Bool {
        stateOwner?.requireLock()
        guard let deadline = synchronizedOutputDeadline, now >= deadline else { return false }
        endSynchronizedOutput()
        return true
    }

    public func feed(_ data: ArraySlice<UInt8>, budget: TerminalParseBudget) -> Int {
        // Leave room for the last non-preemptible parser quantum and unlock.
        let deadline = ContinuousClock.now + budget.time - min(.microseconds(250), budget.time / 8)
        let limit = min(data.count, budget.bytes)
        var consumed = 0
        while consumed < limit {
            let count = min(256, limit - consumed)
            feed(buffer: data.dropFirst(consumed).prefix(count))
            consumed += count
            if ContinuousClock.now >= deadline { break }
        }
        return consumed
    }
}
