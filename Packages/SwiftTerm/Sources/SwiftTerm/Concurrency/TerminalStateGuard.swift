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
    case progress(Terminal.ProgressReport)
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
    private static let sourceIDSequence = OSAllocatedUnfairLock(initialState: UInt64(0))

    private struct WeakInvalidation: Sendable {
        weak var target: TerminalRenderInvalidation?
    }

    private struct SubscriptionState: Sendable {
        var nextID: UInt64 = 0
        var entries: [UInt64: WeakInvalidation] = [:]

        mutating func pruneDead() {
            entries = entries.filter { $0.value.target != nil }
        }
    }

    private struct SearchIndexCache: Sendable {
        var ranges: [TerminalHighlightRange] = []
        var index = TerminalHighlightIndex([], version: 0)
        var buildCount: UInt64 = 0
        var nextVersion: UInt64 = 0
    }

    struct FrameSnapshotMetadata {
        let palette: TerminalFramePalette
        let cellMetrics: TerminalCellMetrics
        let imagesHeader: TerminalGuardImagesHeader
        let contentRevision: UInt64
        let eraseRevision: UInt64
        let lastMutationTime: ContinuousClock.Instant?
        let changedRowCount: Int
    }

    /// Monotonic process-unique source identifier (immune to malloc/pointer ABA reuse).
    let renderAccess = TerminalRenderAccess()
    let sourceID: UInt64
    private let lock = OSAllocatedUnfairLock<Void>()
    // An unfair lock alone lets the parser repeatedly reacquire it before
    // a woken renderer gets scheduled. Give already queued viewport requests
    // a turn between slices. Only the parser waits, always outside the lock.
    private let viewportRequests = DispatchGroup()
    // Never acquired while holding `lock`, and `lock` is never acquired while holding these.
    private let subscriptions = OSAllocatedUnfairLock(initialState: SubscriptionState())
    private let searchCache = OSAllocatedUnfairLock(initialState: SearchIndexCache())
    let owner: Owner

    // All accesses require lock except parser-only reads of stable content
    // while a checkpoint is being encoded. Scalar snapshots always take lock.
    final class Owner: @unchecked Sendable {
        let terminal: Terminal
        let events: TerminalEventCollector
        var palette: TerminalGuardPalette
        let images: TerminalGuardImages
        var cellMetrics: TerminalCellMetrics = .default
        var contentRevision: UInt64 = 1
        var eraseRevision: UInt64 = 0
        var lastMutationTime: ContinuousClock.Instant?
        var changedRowCount: Int = 0
        var latestSearchGeneration: UInt64 = 0
        var paletteForceBump = false
        var readingContent = false
        var retiredResources: [Any] = []

        init(_ terminal: Terminal, events: TerminalEventCollector) {
            self.events = events
            self.terminal = terminal
            precondition(!terminal.guardedParser, "Terminal already has an owner")
            self.palette = TerminalGuardPalette(terminal: terminal)
            self.images = TerminalGuardImages(terminal: terminal)
            events.alternate = terminal.isCurrentBufferAlternate
            terminal.tdel = events
        }

        func drainRetiredResources() -> [Any] {
            guard !retiredResources.isEmpty else { return [] }
            let drained = retiredResources
            retiredResources.removeAll(keepingCapacity: false)
            return drained
        }
    }

    /// Transfer an idle engine. Finish any outstanding legacy DEC 2026
    /// interval on its original queue before moving the engine.
    public convenience init(terminal: sending Terminal) {
        self.init(terminal, events: TerminalEventCollector())
    }

    private init(_ terminal: Terminal, events: TerminalEventCollector) {
        precondition(terminal.synchronizedOutputDeadline == nil, "Finish legacy synchronized output first")
        sourceID = Self.sourceIDSequence.withLock { seq -> UInt64 in
            seq += 1
            return seq
        }
        owner = Owner(terminal, events: events)
        events.stateOwner = self
        terminal.stateOwner = self
    }

    public convenience init(options: TerminalOptions = .default) {
        let events = TerminalEventCollector()
        self.init(Terminal(delegate: events, options: options), events: events)
    }

    func requireLock() { lock.precondition(.owner) }

    /// Base parser lock without write-transaction publication or `.content` notifications.
    func withParserLock<R>(_ body: (Terminal) throws -> R) rethrows -> R {
        try withParserLock(onLock: {}, onUnlock: {}, body)
    }

    func withParserLock<R>(
        onLock: () -> Void,
        onUnlock: () -> Void,
        _ body: (Terminal) throws -> R
    ) rethrows -> R {
        lock.precondition(.notOwner)
        viewportRequests.wait()
        return try lock.withLockUnchecked {
            onLock()
            defer { onUnlock() }
            precondition(!owner.readingContent, "Overlapping parser operations")
            return try body(owner.terminal)
        }
    }

    /// Acquires the parser lock directly while `owner.readingContent` is already owned by the caller
    /// (used strictly by `TerminalStateGuard.resize` to commit an off-lock staged resize).
    func withStagedResizeCommitLock<R>(
        onLock: () -> Void,
        onUnlock: () -> Void,
        _ body: (Terminal) throws -> R
    ) rethrows -> R {
        lock.precondition(.notOwner)
        viewportRequests.wait()
        return try lock.withLockUnchecked {
            onLock()
            defer { onUnlock() }
            return try body(owner.terminal)
        }
    }

    /// Parser write transaction. Keep this synchronous, bounded and non-reentrant. Never
    /// return or retain references to Terminal, Buffer or BufferLine.
    /// Publishes palette/erase hints once, releases retired large payloads outside the lock,
    /// and notifies bound render invalidations with `.content` outside the lock.
    public func withLock<R>(_ body: (Terminal) throws -> R) rethrows -> R {
        try withLock(onLock: {}, onUnlock: {}, body)
    }

    func withLock<R>(
        onLock: () -> Void,
        onUnlock: () -> Void,
        _ body: (Terminal) throws -> R
    ) rethrows -> R {
        var shouldNotify = false
        var deferredCleanup: [Any] = []
        defer {
            withExtendedLifetime(deferredCleanup) {}
            if shouldNotify {
                notifyContentInvalidated()
            }
        }
        return try withParserLock(onLock: onLock, onUnlock: onUnlock) { terminal in
            defer {
                let publication = finishParserTransactionLocked(terminal)
                shouldNotify = publication.shouldNotify
                deferredCleanup = publication.deferredCleanup
            }
            return try body(terminal)
        }
    }

    /// Read content or read viewport scalars. No content mutation, never emits `.content`.
    func withViewportLock<R>(_ body: (Terminal) throws -> R) rethrows -> R {
        try withViewportLock(onLock: {}, onUnlock: {}, body)
    }

    func withViewportLock<R>(
        onLock: () -> Void,
        onUnlock: () -> Void,
        _ body: (Terminal) throws -> R
    ) rethrows -> R {
        lock.precondition(.notOwner)
        viewportRequests.enter()
        defer { viewportRequests.leave() }
        return try lock.withLockUnchecked {
            onLock()
            defer { onUnlock() }
            return try body(owner.terminal)
        }
    }

    /// Viewport scalar mutation (scroll, selection, search highlights, anchored selection).
    /// Emits `.content` outside the lock if and only if effective values changed.
    func withViewportMutation<R>(_ body: (Terminal) throws -> (result: R, changed: Bool)) rethrows -> R {
        try withViewportMutation(onLock: {}, onUnlock: {}, body)
    }

    func withViewportMutation<R>(
        onLock: () -> Void,
        onUnlock: () -> Void,
        _ body: (Terminal) throws -> (result: R, changed: Bool)
    ) rethrows -> R {
        var didChange = false
        var deferredCleanup: [Any] = []
        defer {
            withExtendedLifetime(deferredCleanup) {}
            if didChange {
                notifyContentInvalidated()
            }
        }
        return try withViewportLock(onLock: onLock, onUnlock: onUnlock) { terminal in
            let outcome = try body(terminal)
            didChange = outcome.changed
            if didChange {
                owner.changedRowCount = 0
                owner.contentRevision &+= 1
            }
            deferredCleanup = owner.drainRetiredResources()
            return outcome.result
        }
    }

    func finishParserTransactionLocked(_ terminal: Terminal) -> (shouldNotify: Bool, deferredCleanup: [Any]) {
        requireLock()
        let syncActive = terminal.isSynchronizedOutputActive
        if !syncActive {
            if terminal.consumePendingDestructiveErase() {
                owner.eraseRevision &+= 1
            }
            if let range = terminal.getUpdateRange() {
                owner.changedRowCount = max(0, min(terminal.rows, range.endY - range.startY + 1))
                terminal.clearUpdateRange()
            } else {
                owner.changedRowCount = 0
            }
        }
        let forcePalette = owner.paletteForceBump
        owner.paletteForceBump = false
        _ = owner.palette.publishIfDirty(from: terminal, forceRevisionBump: forcePalette)
        owner.contentRevision &+= 1
        owner.lastMutationTime = ContinuousClock.now
        let cleanup = owner.drainRetiredResources()
        // Coalesce wakeups while DEC 2026 sync output is active; end/expiry/resize always wakes.
        return (shouldNotify: !syncActive, deferredCleanup: cleanup)
    }

    /// Subscribes `invalidation` weakly to `.content` updates and immediately requests an initial frame.
    func bind(to invalidation: TerminalRenderInvalidation) -> TerminalRenderBinding {
        let entryID: UInt64 = subscriptions.withLock { state in
            state.pruneDead()
            state.nextID &+= 1
            let id = state.nextID
            state.entries[id] = WeakInvalidation(target: invalidation)
            return id
        }
        let generation = invalidation.advanceGeneration()
        invalidation.invalidate(.content)
        return TerminalRenderBinding(sourceID: sourceID, generation: generation) { [weak self, weak invalidation] in
            self?.removeSubscription(id: entryID)
            _ = invalidation?.advanceGeneration()
        }
    }

    private func removeSubscription(id: UInt64) {
        subscriptions.withLock { state in
            _ = state.entries.removeValue(forKey: id)
        }
    }

    func notifyContentInvalidated() {
        let targets: [TerminalRenderInvalidation] = subscriptions.withLock { state in
            var alive: [TerminalRenderInvalidation] = []
            alive.reserveCapacity(state.entries.count)
            var hasDead = false
            for entry in state.entries.values {
                if let target = entry.target {
                    alive.append(target)
                } else {
                    hasDead = true
                }
            }
            if hasDead {
                state.pruneDead()
            }
            return alive
        }
        for target in targets {
            target.invalidate(.content)
        }
    }

    /// Parser-only long read between slices. Use getActiveLine or
    /// getScrollInvariantLine and getCharacter(for:) for screen probes.
    /// Do not mutate or retain any engine objects. Never access viewport
    /// scalars here (including getLine). Obtain scrollState separately.
    public func readContent<R: Sendable>(_ body: (Terminal) throws -> R) rethrows -> R {
        withParserLock { _ in owner.readingContent = true }
        defer { withViewportLock { _ in owner.readingContent = false } }
        return try body(owner.terminal)
    }

    public func drainEvents() -> [TerminalParseEvent] {
        withParserLock { _ in owner.events.drain() }
    }

    /// Restoration changes the baseline without emitting a screen switch.
    func didRestoreState() {
        requireLock()
        let terminal = owner.terminal
        owner.events.alternate = terminal.isCurrentBufferAlternate
        terminal.bumpBufferGeneration()
        terminal.foregroundColorSource = (terminal.foregroundColor == Color.defaultForeground) ? .default : .explicit
        terminal.backgroundColorSource = (terminal.backgroundColor == Color.defaultBackground) ? .default : .explicit
        terminal.cursorColorSource = (terminal.cursorColor == nil) ? .default : .explicit
        var restoredMask = TerminalAnsiOverrideMask.empty
        let defaults = terminal.defaultAnsiColors
        let active = terminal.ansiColors
        for idx in 0..<min(256, min(defaults.count, active.count)) where active[idx] != defaults[idx] {
            restoredMask.insert(UInt8(idx))
        }
        terminal.explicitAnsiColorMask = restoredMask
        terminal.paletteDirty = true
        owner.paletteForceBump = true
        owner.images.didRestoreState(retired: &owner.retiredResources)
    }

    func didResetToInitialState() {
        requireLock()
        owner.images.didReset(retired: &owner.retiredResources)
    }

    public var synchronizedOutputDeadline: ContinuousClock.Instant? {
        withViewportLock { $0.synchronizedOutputDeadline }
    }

    @discardableResult
    public func expireSynchronizedOutput(at now: ContinuousClock.Instant = .now) -> Bool {
        var shouldNotify = false
        var deferredCleanup: [Any] = []
        defer {
            withExtendedLifetime(deferredCleanup) {}
            if shouldNotify {
                notifyContentInvalidated()
            }
        }
        return withParserLock { terminal in
            guard terminal.expireSynchronizedOutput(at: now) else {
                return false
            }
            let publication = finishParserTransactionLocked(terminal)
            shouldNotify = publication.shouldNotify
            deferredCleanup = publication.deferredCleanup
            return true
        }
    }

    /// One bounded slice. Advance the input by exactly the returned count.
    public func feed(_ data: ArraySlice<UInt8>, budget: TerminalParseBudget = .init()) -> Int {
        guard !data.isEmpty else { return 0 }
        let signpost = TerminalRenderSignposter.shared.beginInterval(.parseSlice)
        defer { TerminalRenderSignposter.shared.endInterval(.parseSlice, signpost) }
        return withLock { $0.feed(data, budget: budget) }
    }

    /// Current deterministic cell geometry metrics (returns `.default` prior to installation).
    public var cellMetrics: TerminalCellMetrics {
        withViewportLock { _ in owner.cellMetrics }
    }

    /// Atomically allocates the next monotonic search generation under the viewport lock.
    /// Stored on `owner` (not inside `TerminalViewport`) so ED 3 / RIS resets never lose the watermark.
    public func allocateSearchGeneration() -> UInt64 {
        withViewportLock { _ in
            owner.latestSearchGeneration &+= 1
            if owner.latestSearchGeneration == 0 {
                owner.latestSearchGeneration = 1
            }
            return owner.latestSearchGeneration
        }
    }

    /// Reads the latest allocated search generation under the viewport lock.
    public var latestSearchGeneration: UInt64 {
        withViewportLock { _ in owner.latestSearchGeneration }
    }

    // MARK: - Internal Lock-Held Bridges (RenderSource / Viewport)

    func frameSnapshotMetadataLocked() -> FrameSnapshotMetadata {
        requireLock()
        return FrameSnapshotMetadata(
            palette: owner.palette.snapshot,
            cellMetrics: owner.cellMetrics,
            imagesHeader: owner.images.header,
            contentRevision: owner.contentRevision,
            eraseRevision: owner.eraseRevision,
            lastMutationTime: owner.lastMutationTime,
            changedRowCount: owner.changedRowCount
        )
    }

    /// Builds or reuses the off-lock search highlight interval index without rebuilding when `ranges` are unchanged.
    func resolveSearchHighlightIndex(_ ranges: [TerminalHighlightRange]) -> (index: TerminalHighlightIndex, reused: Bool) {
        let cached: TerminalHighlightIndex? = searchCache.withLock { cache in
            guard cache.buildCount > 0, cache.ranges.count == ranges.count else { return nil }
            if ranges.isEmpty { return cache.index }
            let sameBuffer = cache.ranges.withUnsafeBufferPointer { lhs in
                ranges.withUnsafeBufferPointer { rhs in
                    lhs.baseAddress == rhs.baseAddress && lhs.count == rhs.count
                }
            }
            if sameBuffer || cache.ranges == ranges {
                return cache.index
            }
            return nil
        }
        if let cached {
            return (cached, true)
        }
        let version: UInt64 = searchCache.withLock { cache in
            cache.nextVersion &+= 1
            return cache.nextVersion
        }
        let built = TerminalHighlightIndex(ranges, version: version)
        searchCache.withLock { cache in
            cache.ranges = ranges
            cache.index = built
            cache.buildCount &+= 1
        }
        return (built, false)
    }

    var highlightIndexBuildCount: UInt64 {
        searchCache.withLock { $0.buildCount }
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
