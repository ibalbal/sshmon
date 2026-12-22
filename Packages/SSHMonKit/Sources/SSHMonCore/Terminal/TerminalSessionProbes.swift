import Foundation
import os
import SwiftTerm

/// Parser-queue plugin runner + one-shot timer coordinator (DEC 2026 timeout, throttled <= 4 Hz
/// `probeTick` with trailing tail probe & `ActivityDetector` hysteresis deadlines, and frame-coalesced
/// `@MainActor` state publication). Strictly zero polling.
final class TerminalSessionProbes: @unchecked Sendable {
    private enum TimerSlot: Sendable {
        case probe
        case syncOutput
        case framePublish
    }

    private struct ActiveTimers {
        var probe: (any TerminalSessionTimerToken)?
        var syncOutput: (any TerminalSessionTimerToken)?
        var framePublish: (any TerminalSessionTimerToken)?
        var shutdown = false
    }

    private struct PluginSlot {
        var plugin: any TerminalSessionPlugin
        let receivesProbeTicks: Bool
    }

    static let minimumProbeInterval: Duration = .milliseconds(250)

    private let parserQueue: DispatchQueue
    private let queueKey: DispatchSpecificKey<Void>
    private let stateGuard: TerminalStateGuard
    private let scheduler: any TerminalSessionScheduling
    private let framePublishInterval: Duration
    private let timersLock = OSAllocatedUnfairLock(initialState: ActiveTimers())

    // Strictly confined to `parserQueue`.
    private var plugins: [PluginSlot]
    private let probeInterval: Duration?
    private var lastProbeAt: ContinuousClock.Instant?
    private var probeScheduledAt: ContinuousClock.Instant?
    private var lastConsumedSettleDeadline: ContinuousClock.Instant?
    private var syncOutputDeadline: ContinuousClock.Instant?
    private var syncOutputTarget: ContinuousClock.Instant?
    private var hasPendingPublish = false

    init(
        parserQueue: DispatchQueue,
        queueKey: DispatchSpecificKey<Void>,
        stateGuard: TerminalStateGuard,
        plugins: [any TerminalSessionPlugin],
        scheduler: any TerminalSessionScheduling,
        framePublishInterval: Duration
    ) {
        self.parserQueue = parserQueue
        self.queueKey = queueKey
        self.stateGuard = stateGuard
        let allPlugins: [any TerminalSessionPlugin] = plugins + [LocalhostPortHint()]
        var slots: [PluginSlot] = []
        slots.reserveCapacity(allPlugins.count)
        var shortestRequested: Duration?
        for plugin in allPlugins {
            let requested = plugin.screenProbeInterval
            if let requested {
                shortestRequested = shortestRequested.map { min($0, requested) } ?? requested
            }
            slots.append(PluginSlot(plugin: plugin, receivesProbeTicks: requested != nil))
        }
        self.plugins = slots
        self.probeInterval = shortestRequested.map { max(Self.minimumProbeInterval, $0) }
        self.scheduler = scheduler
        self.framePublishInterval = framePublishInterval
    }

    /// Restores parser-side title and working directory metadata into both observable state
    /// and the corresponding plugins without dispatching signals or side effects.
    func applyRestoredMetadata(
        title: String,
        workingDirectory: String?,
        into state: inout TerminalSessionState
    ) {
        state.title = title
        state.workingDirectory = workingDirectory
        for index in plugins.indices {
            if var resolver = plugins[index].plugin as? TitleResolver {
                resolver.restore(title: title, directory: workingDirectory)
                plugins[index].plugin = resolver
            } else if var tracker = plugins[index].plugin as? DirectoryTracker {
                tracker.restore(directory: workingDirectory)
                plugins[index].plugin = tracker
            }
        }
    }

    /// On the parser queue before the first live byte, snapshot both normal and alternate screens'
    /// hint baselines so switching screens never erases the inactive buffer's historical baseline.
    func captureHintBaseline(into state: inout TerminalSessionState) {
        stateGuard.readContent { terminal in
            let normalReader = TerminalSessionScreenReader(terminal: terminal, kind: .normal)
            let altReader = TerminalSessionScreenReader(terminal: terminal, kind: .alt)
            defer {
                normalReader.invalidate()
                altReader.invalidate()
            }
            for index in plugins.indices {
                if var approval = plugins[index].plugin as? ApprovalHint {
                    approval.captureBaselines(normal: normalReader, alternate: altReader)
                    plugins[index].plugin = approval
                    state.approvalHint = nil
                } else if var quota = plugins[index].plugin as? QuotaHint {
                    quota.captureBaselines(normal: normalReader, alternate: altReader)
                    plugins[index].plugin = quota
                    state.quotaHint = nil
                } else if var port = plugins[index].plugin as? LocalhostPortHint {
                    port.captureBaselines(normal: normalReader, alternate: altReader)
                    plugins[index].plugin = port
                    state.detectedLocalhostPort = nil
                }
            }
        }
    }

    // MARK: - Plugin Dispatch (Parser Queue Only)

    @discardableResult
    func dispatchSignals(
        _ signals: [TerminalSignal],
        into state: inout TerminalSessionState
    ) -> Bool {
        guard !signals.isEmpty else { return false }
        if signals.contains(where: { if case .probeTick = $0 { return false }; return true }) {
            lastConsumedSettleDeadline = nil
        }
        let now = scheduler.now
        return stateGuard.readContent { terminal in
            let reader = TerminalSessionScreenReader(terminal: terminal)
            defer { reader.invalidate() }
            var anyChanged = false
            for signal in signals {
                let isProbeTick: Bool
                if case .probeTick = signal { isProbeTick = true } else { isProbeTick = false }
                for index in plugins.indices {
                    if isProbeTick && !plugins[index].receivesProbeTicks {
                        continue
                    }
                    let (updated, changed) = Self.applyPlugin(
                        plugins[index].plugin,
                        signal: signal,
                        screen: reader,
                        now: now,
                        state: &state
                    )
                    plugins[index].plugin = updated
                    if changed { anyChanged = true }
                }
            }
            return anyChanged
        }
    }

    private static func applyPlugin<P: TerminalSessionPlugin>(
        _ plugin: P,
        signal: TerminalSignal,
        screen: any TerminalScreenReader,
        now: ContinuousClock.Instant,
        state: inout TerminalSessionState
    ) -> (plugin: any TerminalSessionPlugin, changed: Bool) {
        var mutable = plugin
        guard let output = mutable.handle(signal, screen: screen, now: now) else {
            return (mutable, false)
        }
        let changed = state[keyPath: mutable.stateKey] != output
        if changed {
            state[keyPath: mutable.stateKey] = output
        }
        return (mutable, changed)
    }

    /// Computes the earliest pending `ActivityDetector` settling deadline (hysteresis dwell,
    /// quiet streaming/submit window, or busy OSC title lease) so zero polling is required (B9).
    func nextActivitySettleDeadline(now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        var earliest: ContinuousClock.Instant?
        for slot in plugins {
            guard let detector = slot.plugin as? ActivityDetector, detector.status == .connected else {
                continue
            }
            if let dwell = detector.viewport.pendingSettleDeadline {
                earliest = earliest.map { min($0, dwell) } ?? dwell
            }
            if (detector.isStreamingOutput || detector.hasPendingInteractiveSubmit),
               detector.screenSignal != .aiBusy {
                let quiet = detector.quietMonitorDeadline
                earliest = earliest.map { min($0, quiet) } ?? quiet
            }
            if let lease = detector.titleLeaseDeadline, detector.screenSignal != .aiBusy {
                earliest = earliest.map { min($0, lease) } ?? lease
            }
        }
        guard let earliest else { return nil }
        if let consumed = lastConsumedSettleDeadline, earliest <= consumed {
            return nil
        }
        return earliest < now ? now : earliest
    }

    func markProbeTickConsumed() {
        let now = scheduler.now
        if let existing = lastConsumedSettleDeadline {
            lastConsumedSettleDeadline = max(existing, now)
        } else {
            lastConsumedSettleDeadline = now
        }
    }

    // MARK: - Unified Throttled Probe Timer (<= 4 Hz)

    func scheduleLiveProbe(onFire: @escaping @Sendable () -> Void) {
        guard let interval = probeInterval else { return }
        let now = scheduler.now
        let target: ContinuousClock.Instant
        if let lastProbeAt {
            let earliestNext = lastProbeAt + interval
            target = earliestNext > now ? earliestNext : (now + interval)
        } else {
            target = now + interval
        }
        scheduleProbe(at: target, onFire: onFire)
    }

    func scheduleSettleProbeIfNeeded(onFire: @escaping @Sendable () -> Void) {
        guard let interval = probeInterval else { return }
        let now = scheduler.now
        guard let deadline = nextActivitySettleDeadline(now: now) else { return }
        let minAllowed = lastProbeAt.map { $0 + interval } ?? now
        scheduleProbe(at: max(deadline, minAllowed), onFire: onFire)
    }

    private func scheduleProbe(
        at target: ContinuousClock.Instant,
        onFire: @escaping @Sendable () -> Void
    ) {
        if let existing = probeScheduledAt, existing <= target, hasActiveProbeTimer {
            return
        }
        cancelProbeTimer()
        let now = scheduler.now
        let delay = target > now ? (target - now) : .zero
        probeScheduledAt = target
        let token = scheduler.scheduleOneShot(on: parserQueue, after: delay) { [weak self] in
            self?.runOnParserQueue {
                onFire()
            }
        }
        storeTimer(.probe, token: token)
    }

    /// Enforces the hard <= 4 Hz ceiling on wakeups (re-arming if the OS woke early) and
    /// returns `true` when the caller should run `.probeTick`.
    func prepareProbeTick(reschedule: @escaping @Sendable () -> Void) -> Bool {
        clearProbeTimerRecord()
        guard let interval = probeInterval else { return false }
        let now = scheduler.now
        if let lastProbeAt {
            let earliestNext = lastProbeAt + interval
            if now < earliestNext {
                scheduleProbe(at: earliestNext, onFire: reschedule)
                return false
            }
        }
        lastProbeAt = now
        return true
    }

    func cancelProbeTimer() {
        probeScheduledAt = nil
        let old = timersLock.withLock { state -> (any TerminalSessionTimerToken)? in
            let existing = state.probe
            state.probe = nil
            return existing
        }
        old?.cancel()
    }

    private func clearProbeTimerRecord() {
        probeScheduledAt = nil
        timersLock.withLock { $0.probe = nil }
    }

    private var hasActiveProbeTimer: Bool {
        timersLock.withLock { $0.probe != nil && !$0.shutdown }
    }

    // MARK: - DEC 2026 Synchronized Output Timer (150 ms)

    func syncDec2026Timer(
        isEnded: Bool,
        onExpired: @escaping @Sendable (ContinuousClock.Instant) -> Void
    ) {
        guard !isEnded, let deadline = stateGuard.synchronizedOutputDeadline else {
            cancelDec2026Timer()
            return
        }
        if syncOutputDeadline == deadline, hasActiveSyncTimer {
            return
        }
        cancelDec2026Timer()
        let realNow = ContinuousClock.now
        let remaining = deadline > realNow ? (deadline - realNow) : .zero
        let schedulerTarget = scheduler.now + remaining
        syncOutputDeadline = deadline
        syncOutputTarget = schedulerTarget
        armDec2026Timer(
            expectedDeadline: deadline,
            target: schedulerTarget,
            delay: remaining,
            onExpired: onExpired
        )
    }

    private func armDec2026Timer(
        expectedDeadline: ContinuousClock.Instant,
        target: ContinuousClock.Instant,
        delay: Duration,
        onExpired: @escaping @Sendable (ContinuousClock.Instant) -> Void
    ) {
        let token = scheduler.scheduleOneShot(on: parserQueue, after: delay) { [weak self] in
            guard let strongSelf = self else { return }
            strongSelf.runOnParserQueue {
                guard strongSelf.syncOutputDeadline == expectedDeadline else { return }
                let now = strongSelf.scheduler.now
                if now < target {
                    strongSelf.armDec2026Timer(
                        expectedDeadline: expectedDeadline,
                        target: target,
                        delay: target - now,
                        onExpired: onExpired
                    )
                    return
                }
                strongSelf.cancelDec2026Timer()
                onExpired(max(now, expectedDeadline))
            }
        }
        storeTimer(.syncOutput, token: token)
    }

    func cancelDec2026Timer() {
        syncOutputDeadline = nil
        syncOutputTarget = nil
        let old = timersLock.withLock { state -> (any TerminalSessionTimerToken)? in
            let existing = state.syncOutput
            state.syncOutput = nil
            return existing
        }
        old?.cancel()
    }

    private var hasActiveSyncTimer: Bool {
        timersLock.withLock { $0.syncOutput != nil && !$0.shutdown }
    }

    // MARK: - Frame-Coalesced State Publish Timer

    func markPublishPending(onFlush: @escaping @Sendable () -> Void) {
        hasPendingPublish = true
        if framePublishInterval <= .zero {
            cancelFramePublishTimer()
            hasPendingPublish = false
            onFlush()
            return
        }
        let alreadyArmed = timersLock.withLock { $0.framePublish != nil && !$0.shutdown }
        guard !alreadyArmed else { return }
        let token = scheduler.scheduleOneShot(on: parserQueue, after: framePublishInterval) { [weak self] in
            guard let strongSelf = self else { return }
            strongSelf.runOnParserQueue {
                strongSelf.timersLock.withLock { $0.framePublish = nil }
                guard strongSelf.hasPendingPublish else { return }
                strongSelf.hasPendingPublish = false
                onFlush()
            }
        }
        storeTimer(.framePublish, token: token)
    }

    func consumePendingPublishFlag() -> Bool {
        cancelFramePublishTimer()
        let hadPending = hasPendingPublish
        hasPendingPublish = false
        return hadPending
    }

    func cancelFramePublishTimer() {
        let old = timersLock.withLock { state -> (any TerminalSessionTimerToken)? in
            let existing = state.framePublish
            state.framePublish = nil
            return existing
        }
        old?.cancel()
    }

    // MARK: - Shutdown & Helpers

    func cancelAllTimers(permanently: Bool) {
        let tokens = timersLock.withLock { state -> [any TerminalSessionTimerToken] in
            if permanently { state.shutdown = true }
            var list: [any TerminalSessionTimerToken] = []
            if let t = state.probe { list.append(t); state.probe = nil }
            if let t = state.syncOutput { list.append(t); state.syncOutput = nil }
            if let t = state.framePublish { list.append(t); state.framePublish = nil }
            return list
        }
        for token in tokens {
            token.cancel()
        }
    }

    private func storeTimer(
        _ slot: TimerSlot,
        token: any TerminalSessionTimerToken
    ) {
        let cancelNew: Bool = timersLock.withLock { state in
            if state.shutdown { return true }
            switch slot {
            case .probe: state.probe = token
            case .syncOutput: state.syncOutput = token
            case .framePublish: state.framePublish = token
            }
            return false
        }
        if cancelNew {
            token.cancel()
        }
    }

    func runOnParserQueue(_ work: @escaping @Sendable () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            work()
        } else {
            parserQueue.sync(execute: work)
        }
    }
}
