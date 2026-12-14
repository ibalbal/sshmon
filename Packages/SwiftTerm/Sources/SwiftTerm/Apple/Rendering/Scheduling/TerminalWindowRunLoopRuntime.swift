import Foundation
import os

final class TerminalPaneRegistrationBox: @unchecked Sendable {
    let surface: TerminalRenderSurface
    let createDrawableSourceOnRenderThread: @Sendable () -> any TerminalDrawableProviding
    init(surface: TerminalRenderSurface, createDrawableSourceOnRenderThread: @escaping @Sendable () -> any TerminalDrawableProviding) {
        self.surface = surface; self.createDrawableSourceOnRenderThread = createDrawableSourceOnRenderThread
    }
}

private final class AttachedPane {
    let surface: TerminalRenderSurface
    let drawableSource: any TerminalDrawableProviding
    var nextWakeDeadline: ContinuousClock.Instant?
    var nextWakeReason: RenderInvalidationReasons = []
    var requiresCadenceClock: Bool = false
    var frameRateTarget: TerminalFrameRateTarget = .paused

    init(surface: TerminalRenderSurface, drawableSource: any TerminalDrawableProviding) {
        self.surface = surface; self.drawableSource = drawableSource
    }

    func update(from decision: TerminalSchedulerDecision) {
        nextWakeDeadline = decision.nextWakeDeadline; nextWakeReason = decision.nextWakeReason
        requiresCadenceClock = decision.requiresCadenceClock; frameRateTarget = decision.frameRateTarget
    }
}

final class TerminalRenderThreadRuntime {
    /// Bounded per-pane pre-prepare budget (B2) so one heavy pane never starves siblings on wakeup.
    static let perWakeupRoundPrePrepareBudgetNs: UInt64 = 3_000_000

    let clock: any TerminalRenderClock
    weak var host: TerminalWindowRunLoopHost?
    var runLoop: RunLoop?
    var cfRunLoop: CFRunLoop?
    private var cadenceClock: (any TerminalDisplayCadenceClocking)?
    /// O1: cache last applied window frame-rate range so `preferredFrameRateRange` is written ONLY when changed.
    private var lastAppliedWindowFrameRateRange: TerminalFrameRateTarget?
    private var wakeupTimer: CFRunLoopTimer?
    private var fallbackCadenceDeadline: ContinuousClock.Instant?
    private var fallbackTickIndex: UInt64 = 0
    private var panes: [UInt64: AttachedPane] = [:]
    private var paneOrder: [UInt64] = []
    private var roundRobinCursor: Int = 0

    init(clock: any TerminalRenderClock, host: TerminalWindowRunLoopHost) {
        self.clock = clock; self.host = host
    }

    /// Installs or replaces the single per-window display cadence clock EXCLUSIVELY on this render thread (S1).
    func installCadenceClock(_ factory: @Sendable () -> any TerminalDisplayCadenceClocking) {
        if let existing = cadenceClock {
            existing.isPaused = true
            if let runLoop { existing.detach(from: runLoop) }
            existing.invalidate(); cadenceClock = nil; lastAppliedWindowFrameRateRange = nil
        }
        let created = factory()
        created.isPaused = true
        weak let weakHost = host
        created.onTick = { tick in weakHost?.handleCadenceTickOnRenderThread(tick) }
        if let runLoop { created.attach(to: runLoop) }
        cadenceClock = created; fallbackCadenceDeadline = nil
        syncWindowCadenceClock(); rescheduleTimer()
    }

    func attach(_ box: TerminalPaneRegistrationBox) {
        guard let host else { return }
        let id = box.surface.surfaceID
        if panes[id] != nil { _ = detach(surfaceID: id) }
        let drawableSource = box.createDrawableSourceOnRenderThread()
        #if canImport(QuartzCore) && canImport(Metal)
        if let metalSource = drawableSource as? TerminalMetalLayerDrawableSource {
            let inv = box.surface.invalidation
            metalSource.setOnSlotAvailable { inv.invalidate(.retry) }
        }
        #endif
        let attached = AttachedPane(surface: box.surface, drawableSource: drawableSource)
        panes[id] = attached; paneOrder.append(id)
        weak let weakHost = host
        box.surface.invalidation.setWakeHandler { weakHost?.signalWakeup() }
        host.updatePaneCount(panes.count)
        evaluatePaneWakeup(attached, at: clock.now, allowPrePrepare: true)
        syncWindowCadenceClock(); rescheduleTimer()
    }

    func detach(surfaceID: UInt64) -> Bool {
        guard let pane = panes.removeValue(forKey: surfaceID) else { return false }
        paneOrder.removeAll { $0 == surfaceID }
        roundRobinCursor = paneOrder.isEmpty ? 0 : (roundRobinCursor % paneOrder.count)
        pane.surface.invalidation.setWakeHandler(nil)
        #if canImport(QuartzCore) && canImport(Metal)
        if let metalSource = pane.drawableSource as? TerminalMetalLayerDrawableSource { metalSource.setOnSlotAvailable(nil) }
        #endif
        host?.updatePaneCount(panes.count)
        syncWindowCadenceClock(); rescheduleTimer()
        return true
    }

    func processWakeupsRoundRobin() {
        let count = paneOrder.count
        guard count > 0 else { syncWindowCadenceClock(); return }
        let sweepStart = clock.now
        var serviced: [UInt64] = []; serviced.reserveCapacity(count)
        let start = roundRobinCursor % count
        for offset in 0..<count {
            let paneID = paneOrder[(start + offset) % count]
            serviced.append(paneID)
            if let pane = panes[paneID] {
                let elapsedNs = TerminalTimingRingBuffer.nanoseconds(from: sweepStart.duration(to: clock.now))
                let withinBudget = (offset == 0) || (elapsedNs < Self.perWakeupRoundPrePrepareBudgetNs)
                evaluatePaneWakeup(pane, at: clock.now, allowPrePrepare: withinBudget)
            }
        }
        roundRobinCursor = (start + 1) % count
        host?.recordServiceOrder(serviced)
        syncWindowCadenceClock(); rescheduleTimer()
    }

    @discardableResult
    func handleCadenceTick(_ tick: TerminalDisplayCadenceTick) -> [UInt64: TerminalSurfaceTickOutcome] {
        let count = paneOrder.count
        guard count > 0 else { syncWindowCadenceClock(); return [:] }
        var outcomes: [UInt64: TerminalSurfaceTickOutcome] = [:]; outcomes.reserveCapacity(count)
        var serviced: [UInt64] = []; serviced.reserveCapacity(count)
        let start = roundRobinCursor % count
        for offset in 0..<count {
            let paneID = paneOrder[(start + offset) % count]
            guard let pane = panes[paneID], pane.requiresCadenceClock else { continue }
            serviced.append(paneID)
            let outcome = pane.surface.renderCadenceTick(tick: tick, drawableSource: pane.drawableSource, at: clock.now)
            pane.update(from: outcome.decision)
            outcomes[paneID] = outcome
        }
        roundRobinCursor = (start + 1) % count
        host?.recordServiceOrder(serviced)
        syncWindowCadenceClock(); rescheduleTimer()
        return outcomes
    }

    func handleTimerFired() {
        let now = clock.now
        let count = paneOrder.count
        guard count > 0 else { invalidateTimer(); syncWindowCadenceClock(); return }
        if cadenceClock == nil, let fb = fallbackCadenceDeadline, now >= fb {
            fallbackCadenceDeadline = nil; fallbackTickIndex &+= 1
            let media = clock.mediaTime
            let tick = TerminalDisplayCadenceTick(timestamp: media, targetTimestamp: media + (1.0 / 60.0), duration: 1.0 / 60.0, tickIndex: fallbackTickIndex)
            _ = handleCadenceTick(tick)
            return
        }
        let start = roundRobinCursor % count
        for offset in 0..<count {
            let paneID = paneOrder[(start + offset) % count]
            guard let pane = panes[paneID], let deadline = pane.nextWakeDeadline, now >= deadline else { continue }
            if !pane.nextWakeReason.isEmpty { pane.surface.invalidation.invalidate(pane.nextWakeReason) }
            evaluatePaneWakeup(pane, at: now, allowPrePrepare: true)
        }
        roundRobinCursor = (start + 1) % count
        syncWindowCadenceClock(); rescheduleTimer()
    }

    func shutdownAll() {
        invalidateTimer(); fallbackCadenceDeadline = nil
        if let cadenceClock {
            cadenceClock.isPaused = true
            if let runLoop { cadenceClock.detach(from: runLoop) }
            cadenceClock.invalidate(); self.cadenceClock = nil; lastAppliedWindowFrameRateRange = nil
        }
        for id in paneOrder {
            guard let pane = panes.removeValue(forKey: id) else { continue }
            pane.surface.invalidation.setWakeHandler(nil)
            #if canImport(QuartzCore) && canImport(Metal)
            if let metalSource = pane.drawableSource as? TerminalMetalLayerDrawableSource { metalSource.setOnSlotAvailable(nil) }
            #endif
        }
        paneOrder.removeAll(); roundRobinCursor = 0
        host?.updatePaneCount(0); host?.updateCadenceClockPaused(true)
    }

    private func evaluatePaneWakeup(_ pane: AttachedPane, at now: ContinuousClock.Instant, allowPrePrepare: Bool) {
        let outcome = pane.surface.renderImmediateIfNeeded(drawableSource: pane.drawableSource, allowPrePrepare: allowPrePrepare, at: now)
        pane.update(from: outcome.decision)
    }

    private func syncWindowCadenceClock() {
        var requesting: [AttachedPane] = []
        var maxHz: Float = 0; var prefHz: Float = 0; var minHz: Float = 0
        for pane in panes.values where pane.requiresCadenceClock {
            requesting.append(pane)
            maxHz = max(maxHz, pane.frameRateTarget.maximumHz)
            prefHz = max(prefHz, pane.frameRateTarget.preferredHz)
            minHz = max(minHz, pane.frameRateTarget.minimumHz)
        }
        if let cadenceClock {
            if requesting.isEmpty {
                if !cadenceClock.isPaused { cadenceClock.isPaused = true }
            } else {
                let rMax = max(1.0, maxHz); let rPref = min(rMax, max(1.0, prefHz)); let rMin = min(rPref, max(1.0, minHz))
                let aggregated = TerminalFrameRateTarget(minimumHz: rMin, maximumHz: rMax, preferredHz: rPref, shouldPauseDisplayLink: false)
                if lastAppliedWindowFrameRateRange != aggregated {
                    cadenceClock.preferredFrameRateRange = aggregated; lastAppliedWindowFrameRateRange = aggregated
                }
                if cadenceClock.isPaused {
                    cadenceClock.isPaused = false
                    for pane in requesting { pane.surface.diagnostics.recordDisplayLinkWakeup() }
                }
            }
            host?.updateCadenceClockPaused(cadenceClock.isPaused)
            fallbackCadenceDeadline = nil
        } else {
            host?.updateCadenceClockPaused(requesting.isEmpty)
            if requesting.isEmpty { fallbackCadenceDeadline = nil }
            else if fallbackCadenceDeadline == nil {
                let shortest = requesting.map { $0.surface.currentRefreshPeriod }.min() ?? .milliseconds(16)
                fallbackCadenceDeadline = clock.now.advanced(by: shortest)
            }
        }
    }

    private func rescheduleTimer() {
        invalidateTimer()
        guard let cfRunLoop else { return }
        var earliest: ContinuousClock.Instant? = fallbackCadenceDeadline
        for pane in panes.values {
            guard let dl = pane.nextWakeDeadline else { continue }
            earliest = earliest.map { min($0, dl) } ?? dl
        }
        guard let target = earliest else { return }
        let deltaSec = max(0.0005, Double(TerminalTimingRingBuffer.nanoseconds(from: clock.now.duration(to: target))) / 1_000_000_000.0)
        if let timer = CFRunLoopTimerCreateWithHandler(kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + deltaSec, 0, 0, 0, { [weak host] _ in
            host?.handleTimerOnRenderThread()
        }) {
            wakeupTimer = timer; CFRunLoopAddTimer(cfRunLoop, timer, .commonModes)
        }
    }

    private func invalidateTimer() {
        if let timer = wakeupTimer { CFRunLoopTimerInvalidate(timer); wakeupTimer = nil }
    }
}

final class TerminalWindowRunLoopHost: @unchecked Sendable {
    private enum LifecycleState { case idle, starting, running, stopping, stopped }

    private struct SharedState {
        var cfRunLoop: CFRunLoop?
        var wakeupSource: CFRunLoopSource?
        var threadID: ObjectIdentifier?
        var lifecycle: LifecycleState = .idle
        var pendingCommands: [(@Sendable (TerminalRenderThreadRuntime) -> Void)] = []
        var stopWaiters: [DispatchSemaphore] = []
        var stopCompletions: [@Sendable () -> Void] = []
        var attachedPaneCount = 0
        var cadenceClockPaused = true
        var lastServiceOrder: [UInt64] = []
    }

    private let threadName: String
    private let clock: any TerminalRenderClock
    private let initialCadenceClockFactory: (@Sendable () -> any TerminalDisplayCadenceClocking)?
    private let lock = OSAllocatedUnfairLock()
    private var shared = SharedState()
    private var runtime: TerminalRenderThreadRuntime?

    init(
        threadName: String, clock: any TerminalRenderClock,
        initialCadenceClockFactory: (@Sendable () -> any TerminalDisplayCadenceClocking)? = nil
    ) {
        self.threadName = threadName; self.clock = clock; self.initialCadenceClockFactory = initialCadenceClockFactory
    }

    var isRunning: Bool { lock.withLockUnchecked { shared.lifecycle == .starting || shared.lifecycle == .running } }
    var attachedPaneCount: Int { lock.withLockUnchecked { shared.attachedPaneCount } }
    var isCadenceClockPaused: Bool { lock.withLockUnchecked { shared.cadenceClockPaused } }
    var isOnRenderThread: Bool {
        let currentID = ObjectIdentifier(Thread.current)
        return lock.withLockUnchecked { shared.threadID == currentID }
    }

    func updatePaneCount(_ count: Int) { lock.withLockUnchecked { shared.attachedPaneCount = count } }
    func updateCadenceClockPaused(_ paused: Bool) { lock.withLockUnchecked { shared.cadenceClockPaused = paused } }
    func recordServiceOrder(_ order: [UInt64]) { lock.withLockUnchecked { shared.lastServiceOrder = order } }
    func lastServiceOrderSnapshot() -> [UInt64] { lock.withLockUnchecked { shared.lastServiceOrder } }

    func start() {
        let worker = Thread { [self] in self.runThreadMain() }
        worker.name = threadName; worker.qualityOfService = .userInteractive
        let workerID = ObjectIdentifier(worker)
        lock.withLockUnchecked { shared.threadID = workerID; shared.lifecycle = .starting }
        worker.start()
    }

    func signalWakeup() {
        let (rl, src) = lock.withLockUnchecked { () -> (CFRunLoop?, CFRunLoopSource?) in
            guard shared.lifecycle == .running else { return (nil, nil) }
            return (shared.cfRunLoop, shared.wakeupSource)
        }
        if let src { CFRunLoopSourceSignal(src) }
        if let rl { CFRunLoopWakeUp(rl) }
    }

    @discardableResult
    func enqueueCommandAsync(_ body: @escaping @Sendable (TerminalRenderThreadRuntime) -> Void) -> Bool {
        if isOnRenderThread, let runtime {
            guard lock.withLockUnchecked({ shared.lifecycle == .starting || shared.lifecycle == .running }) else { return false }
            body(runtime); return true
        }
        let (rl, src, accepted) = lock.withLockUnchecked { () -> (CFRunLoop?, CFRunLoopSource?, Bool) in
            guard shared.lifecycle == .starting || shared.lifecycle == .running else { return (nil, nil, false) }
            shared.pendingCommands.append(body)
            return (shared.cfRunLoop, shared.wakeupSource, true)
        }
        guard accepted else { return false }
        if let src { CFRunLoopSourceSignal(src) }
        if let rl { CFRunLoopWakeUp(rl) }
        return true
    }

    func enqueueCommandSync(_ body: @escaping @Sendable (TerminalRenderThreadRuntime) -> Void) {
        if isOnRenderThread, let runtime { body(runtime); return }
        let done = DispatchSemaphore(value: 0)
        guard enqueueCommandAsync({ runtime in body(runtime); done.signal() }) else { return }
        done.wait()
    }

    func stopAsync(completion: (@Sendable () -> Void)? = nil) {
        let (rl, src, alreadyStopped) = lock.withLockUnchecked { () -> (CFRunLoop?, CFRunLoopSource?, Bool) in
            if shared.lifecycle == .idle || shared.lifecycle == .stopped { return (nil, nil, true) }
            shared.lifecycle = .stopping
            if let completion { shared.stopCompletions.append(completion) }
            return (shared.cfRunLoop, shared.wakeupSource, false)
        }
        if alreadyStopped { completion?(); return }
        if let src { CFRunLoopSourceSignal(src) }
        if let rl { CFRunLoopWakeUp(rl) }
    }

    func stopAndWait() {
        if isOnRenderThread { stopAsync(); return }
        let waiter = DispatchSemaphore(value: 0)
        let (rl, src, shouldWait) = lock.withLockUnchecked { () -> (CFRunLoop?, CFRunLoopSource?, Bool) in
            if shared.lifecycle == .idle || shared.lifecycle == .stopped { return (nil, nil, false) }
            shared.lifecycle = .stopping
            shared.stopWaiters.append(waiter)
            return (shared.cfRunLoop, shared.wakeupSource, true)
        }
        guard shouldWait else { return }
        if let src { CFRunLoopSourceSignal(src) }
        if let rl { CFRunLoopWakeUp(rl) }
        waiter.wait()
    }

    func handleCadenceTickOnRenderThread(_ tick: TerminalDisplayCadenceTick) { _ = runtime?.handleCadenceTick(tick) }
    func handleTimerOnRenderThread() { runtime?.handleTimerFired() }

    private func runThreadMain() {
        let currentRunLoop = RunLoop.current; let cfRL = CFRunLoopGetCurrent()
        let localRuntime = TerminalRenderThreadRuntime(clock: clock, host: self)
        localRuntime.runLoop = currentRunLoop; localRuntime.cfRunLoop = cfRL
        self.runtime = localRuntime
        if let factory = initialCadenceClockFactory { localRuntime.installCadenceClock(factory) }

        var context = CFRunLoopSourceContext()
        context.version = 0
        context.info = Unmanaged.passUnretained(self).toOpaque()
        context.perform = { info in
            guard let info else { return }
            Unmanaged<TerminalWindowRunLoopHost>.fromOpaque(info).takeUnretainedValue().performWakeupOnRenderThread()
        }
        let source = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
        if let source { CFRunLoopAddSource(cfRL, source, .commonModes) }

        let shouldSignal = lock.withLockUnchecked { () -> Bool in
            shared.cfRunLoop = cfRL; shared.wakeupSource = source
            if shared.lifecycle == .starting { shared.lifecycle = .running }
            return !shared.pendingCommands.isEmpty || shared.lifecycle == .stopping
        }
        if shouldSignal, let source { CFRunLoopSourceSignal(source); CFRunLoopWakeUp(cfRL) }
        CFRunLoopRun()

        localRuntime.shutdownAll()
        if let source { CFRunLoopRemoveSource(cfRL, source, .commonModes); CFRunLoopSourceInvalidate(source) }
        self.runtime = nil
        let (waiters, completions) = lock.withLockUnchecked { () -> ([DispatchSemaphore], [@Sendable () -> Void]) in
            shared.lifecycle = .stopped; shared.cfRunLoop = nil; shared.wakeupSource = nil; shared.threadID = nil
            shared.pendingCommands.removeAll()
            let w = shared.stopWaiters; let c = shared.stopCompletions
            shared.stopWaiters.removeAll(); shared.stopCompletions.removeAll()
            return (w, c)
        }
        for sem in waiters { sem.signal() }
        for cb in completions { cb() }
    }

    private func performWakeupOnRenderThread() {
        guard let runtime else { return }
        while true {
            let (commands, stopping, cfRL) = lock.withLockUnchecked {
                () -> ([@Sendable (TerminalRenderThreadRuntime) -> Void], Bool, CFRunLoop?) in
                let drained = shared.pendingCommands; shared.pendingCommands.removeAll(keepingCapacity: true)
                return (drained, shared.lifecycle == .stopping, shared.cfRunLoop)
            }
            for command in commands { command(runtime) }
            if stopping {
                runtime.shutdownAll()
                if let cfRL { CFRunLoopStop(cfRL) }
                return
            }
            runtime.processWakeupsRoundRobin()
            if !lock.withLockUnchecked({ !shared.pendingCommands.isEmpty || shared.lifecycle == .stopping }) { return }
        }
    }
}
