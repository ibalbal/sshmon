import Foundation
import os
import SwiftTerm

/// Exclusive owner of `parserQueue` and all `TerminalStateGuard` parse, read, and resize calls.
/// Transport barrier & parse event handling lives in `TerminalSessionEventHandler.swift`; bounded serial
/// writes live in `TerminalSessionTransportWriter.swift`; admission gating lives in
/// `TerminalSessionInputGate.swift`; plugin/timer coordination lives in `TerminalSessionProbes.swift`.
final class TerminalSessionParserDriver: @unchecked Sendable {
    struct ResizeState: Sendable {
        var pendingTarget: TerminalSize?
        var scheduled = false
    }

    private struct ActiveBatchState {
        let segments: [AirTTYTerminalOutput]
        var segmentIndex = 0
        var currentSegmentPrepared = false
        var remaining: ArraySlice<UInt8> = [][...]
        var sawLiveOutput = false
        let completion: @Sendable () -> Void
    }

    let parserQueue: DispatchQueue
    let stateGuard: TerminalStateGuard
    let platformCallbacks: TerminalSessionPlatformCallbacks
    let inputGate: TerminalSessionInputGate
    let probes: TerminalSessionProbes
    let writer: TerminalSessionTransportWriter
    let checkpointController: TerminalSessionCheckpointController

    private let queueKey = DispatchSpecificKey<Void>()
    let searchGenLock = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let resizeLock = OSAllocatedUnfairLock(initialState: ResizeState())
    private let hooksLock = OSAllocatedUnfairLock<TerminalSessionDriverHooks?>(initialState: nil)
    private let afterSliceHookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let beforePublishRestoreHookLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    #if DEBUG
    private let beforeTransportStartHookLock = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
    #endif

    // Strictly confined to `parserQueue`.
    var state: TerminalSessionState {
        didSet {
            if state.title != oldValue.title || state.workingDirectory != oldValue.workingDirectory {
                checkpointController.markDirty(isEnded: isEnded)
            }
        }
    }
    var feedback = TerminalFeedbackBatch()
    let closeRequested = OSAllocatedUnfairLock(initialState: false)
    var inputNoticeGen: UInt64 = 0
    var restoreGapGen: UInt64 = 0
    var shellReplacedNoticeGen: UInt64 = 0

    let syntheticTrace = TerminalSyntheticTrace()
    var parsedOffset: UInt64 = 0
    var hasParsedOffset = false
    var totalParsedBytes: UInt64 = 0
    var writableShellGeneration: UInt64?
    var parsedShellGeneration: UInt64?

    var lastAttachedInfo: AirTTYTerminalAttachedInfo?
    var currentSessionID: String?
    var currentPTYSessionID: String?
    var pendingRestoredBaseline: TerminalSessionRestoredBaseline?
    var hasEverAttached = false
    var allowLiveProbes = false
    var isDetaching = false
    var isEnded = false
    var hasUncommittedSyntheticOutput = false
    var pendingRestorePublishToken: CheckpointGrant?
    var currentParsedSize: TerminalSize
    private var activeBatch: ActiveBatchState?
    private var needsPostHooksPublish = false

    init(
        id: UUID,
        stateGuard: TerminalStateGuard,
        transport: any TerminalPTYTransport,
        plugins: [any TerminalSessionPlugin],
        initialSize: TerminalSize,
        platformCallbacks: TerminalSessionPlatformCallbacks,
        scheduler: any TerminalSessionScheduling,
        framePublishInterval: Duration,
        checkpoints: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext?,
        scope: TerminalSessionScope? = nil,
        hostingResolver: any TerminalHostingResolver,
        restorationMode: TerminalRestorationMode,
        hasPendingRestoreCheckpoint: Bool = false,
        dateProvider: @escaping @Sendable () -> Date,
        serializeStateOverride: (@Sendable () throws -> Data)?
    ) {
        let queue = DispatchQueue(label: "com.airtty.terminal.parser.\(id.uuidString)", qos: .userInitiated)
        queue.setSpecific(key: queueKey, value: ())
        self.parserQueue = queue
        self.stateGuard = stateGuard
        self.platformCallbacks = platformCallbacks
        self.currentParsedSize = initialSize

        let scope = scope ?? TerminalSessionScope(id: id, store: checkpoints, context: checkpointing,
                                                  guardState: stateGuard)
        let checkpointController = TerminalSessionCheckpointController(
            sessionID: id, parserQueue: queue, queueKey: queueKey, stateGuard: stateGuard,
            checkpoints: checkpoints, checkpointing: checkpointing, scope: scope,
            hostingResolver: hostingResolver, restorationMode: restorationMode, scheduler: scheduler,
            dateProvider: dateProvider, serializeStateOverride: serializeStateOverride
        )
        self.checkpointController = checkpointController

        var initialState = TerminalSessionState()
        initialState.scroll = stateGuard.scrollState
        initialState.checkpoint = checkpointController.currentStatus
        self.state = initialState

        let gate = TerminalSessionInputGate(
            startsInRestorePreparation: restorationMode == .automatic && hasPendingRestoreCheckpoint,
            startsInHistoryOnly: restorationMode == .historyOnly, scope: scope
        )
        self.inputGate = gate
        let writer = TerminalSessionTransportWriter(transport: transport, inputGate: gate)
        if restorationMode == .historyOnly {
            writer.closeWithoutStart()
        }
        self.writer = writer
        self.probes = TerminalSessionProbes(
            parserQueue: queue, queueKey: queueKey, stateGuard: stateGuard,
            plugins: plugins, scheduler: scheduler, framePublishInterval: framePublishInterval
        )
        checkpointController.installPeriodicCaptureHandler { [weak self] in
            self?.runPeriodicCheckpointCapture()
        }
        writer.writes.onNoticesPending { [weak self] in
            queue.async { [weak self] in self?.drainInputNotices() }
        }
        checkpointController.activateRegistration { [weak self] in
            guard let self else { return }
            self.publishRevocation()
            if let pendingToken = self.pendingRestorePublishToken,
               !self.checkpointController.canPublishRestore(pendingToken) {
                self.resetRestoredParserState()
                return
            }
            let waiters = self.checkpointController.applyRevocationOnParserQueue(into: &self.state)
            self.flushImmediately { _ in for waiter in waiters { waiter.finish() } }
        }
    }

    func setAfterSliceHookForTesting(_ hook: (@Sendable () -> Void)?) {
        afterSliceHookLock.withLock { $0 = hook }
    }

    func setBeforePublishRestoreHookForTesting(_ hook: (@Sendable () -> Void)?) {
        beforePublishRestoreHookLock.withLock { $0 = hook }
    }

    func invokeBeforePublishRestoreHook() {
        beforePublishRestoreHookLock.withLock { $0 }?()
    }

    #if DEBUG
    func setBeforeTransportStartHookForTesting(_ hook: (@Sendable () async -> Void)?) {
        beforeTransportStartHookLock.withLock { $0 = hook }
    }

    func invokeBeforeTransportStartHookIfSet() async {
        if let hook = beforeTransportStartHookLock.withLock({ $0 }) {
            await hook()
        }
    }
    #endif

    func installHooks(_ hooks: TerminalSessionDriverHooks) {
        hooksLock.withLock { $0 = hooks }
        parserQueue.async { [weak self] in
            guard let self, self.needsPostHooksPublish else { return }
            self.needsPostHooksPublish = false
            self.flushImmediately()
        }
    }
    func currentHooks() -> TerminalSessionDriverHooks? { hooksLock.withLock { $0 } }

    @discardableResult
    func observeDeliveredEvent(_ event: AirTTYTerminalEvent) -> Bool {
        inputGate.observeDeliveredEvent(event)
    }

    // MARK: - Inter-Slice Output Parsing (Async Coalescer Callback on `parserQueue`, Structural #1)

    func handleSegmentBatchAsync(
        _ segments: [AirTTYTerminalOutput],
        completion: @escaping @Sendable () -> Void
    ) {
        guard !isEnded, !segments.isEmpty else {
            completion()
            return
        }
        activeBatch = ActiveBatchState(segments: segments, completion: completion)
        processNextBatchSlice()
    }

    private func processNextBatchSlice() {
        guard var batch = activeBatch else { return }
        if isEnded { completeActiveBatch(batch); return }

        while batch.segmentIndex < batch.segments.count {
            let segment = batch.segments[batch.segmentIndex]
            if !batch.currentSegmentPrepared {
                guard validateSegment(segment) else { completeActiveBatch(batch); return }
                if segment.kind == .live {
                    if !allowLiveProbes { probes.captureHintBaseline(into: &state) }
                    allowLiveProbes = true
                    batch.sawLiveOutput = true
                } else {
                    allowLiveProbes = false
                    probes.cancelProbeTimer()
                }
                if segment.bytes.isEmpty {
                    batch.segmentIndex += 1
                    continue
                }
                batch.remaining = Array(segment.bytes)[...]
                batch.currentSegmentPrepared = true
            }

            if segment.kind == .synthetic { syntheticTrace.begin(parsedOffset, parsedShellGeneration) }
            let consumed = stateGuard.feed(batch.remaining, budget: TerminalParseBudget())
            guard consumed > 0 else {
                triggerProtocolError("Terminal parser made no progress on non-empty output slice")
                completeActiveBatch(batch)
                return
            }

            batch.remaining = batch.remaining.dropFirst(consumed)
            totalParsedBytes &+= UInt64(consumed)
            if segment.kind != .synthetic {
                parsedOffset &+= UInt64(consumed)
                hasParsedOffset = true
                parsedShellGeneration = segment.shellGeneration
                hasUncommittedSyntheticOutput = false
            } else {
                syntheticTrace.end(parsedOffset, parsedShellGeneration)
                hasUncommittedSyntheticOutput = true
            }

            let parseEvents = stateGuard.drainEvents()
            processParseEvents(
                parseEvents,
                origin: .remote(segment.kind),
                segmentShellGeneration: segment.kind == .synthetic ? nil : segment.shellGeneration,
                consumedBytes: consumed
            )
            syncDec2026Timer()
            checkpointController.markDirty(isEnded: isEnded)

            if batch.remaining.isEmpty {
                batch.segmentIndex += 1
                batch.currentSegmentPrepared = false
            }
            if isEnded { completeActiveBatch(batch); return }

            if batch.currentSegmentPrepared || batch.segmentIndex < batch.segments.count {
                activeBatch = batch
                if let hook = afterSliceHookLock.withLock({ $0 }) { hook() }
                parserQueue.async { [weak self] in self?.processNextBatchSlice() }
                return
            }
            completeActiveBatch(batch)
            return
        }
        completeActiveBatch(batch)
    }

    private func completeActiveBatch(_ batch: ActiveBatchState) {
        activeBatch = nil
        if !isEnded {
            if batch.sawLiveOutput && allowLiveProbes && !isDetaching && inputGate.canEmitLiveSideEffect
                && !isDisconnected && stateGuard.synchronizedOutputDeadline == nil {
                scheduleLiveProbe()
            }
            scheduleCoalescedPublish()
        }
        batch.completion()
    }

    private func validateSegment(_ segment: AirTTYTerminalOutput) -> Bool {
        switch segment.kind {
        case .synthetic:
            guard segment.offsets.isEmpty else {
                triggerProtocolError("Synthetic output segment must carry an empty offset range")
                return false
            }
            return true
        case .live, .replay:
            let span = segment.offsets.upperBound - segment.offsets.lowerBound
            guard span == UInt64(segment.bytes.count) else {
                triggerProtocolError("Output segment byte count \(segment.bytes.count) mismatches offset span \(segment.offsets)")
                return false
            }
            if hasParsedOffset, segment.offsets.lowerBound != parsedOffset {
                triggerProtocolError("Non-contiguous output offset \(segment.offsets.lowerBound) (expected \(parsedOffset)) without streamGap")
                return false
            }
            if !hasParsedOffset {
                parsedOffset = segment.offsets.lowerBound
                hasParsedOffset = true
            }
            return true
        }
    }

    // MARK: - Stamped Inputs, Paste & Coalesced Resize (B1, B7, Structural #4)

    func enqueueResize(_ target: TerminalSize) {
        guard inputGate.allowsLocalResize else { return }
        let shouldSchedule: Bool = resizeLock.withLock { state in
            state.pendingTarget = target
            guard !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        parserQueue.async { [weak self] in self?.drainPendingResize() }
    }

    private func drainPendingResize() {
        let target: TerminalSize? = resizeLock.withLock { state in
            state.scheduled = false
            let pending = state.pendingTarget
            state.pendingTarget = nil
            return pending
        }
        guard let target, !isDetaching, !isEnded, inputGate.allowsLocalResize, target != currentParsedSize else { return }
        currentParsedSize = target
        stateGuard.resize(cols: target.cols, rows: target.rows)
        let events = stateGuard.drainEvents()
        if !events.isEmpty {
            processParseEvents(events, origin: .localResize, segmentShellGeneration: nil, consumedBytes: 0)
        }
        syncDec2026Timer()
        checkpointController.markDirty(isEnded: isEnded)
        if !inputGate.isHistoryOnly && !state.isHistoryOnly && !inputGate.isInputClosed {
            writer.enqueueResize(target)
        }
        scheduleCoalescedPublish()
    }

    // MARK: - Lifecycle Control & Deterministic Idle Drain

    func beginDetaching() -> Bool {
        let shouldSendDetach = inputGate.beginDetaching()
        writer.purgeStalePending()
        parserQueue.async { [weak self] in
            guard let self else { return }
            self.isDetaching = true
            self.allowLiveProbes = false
            self.probes.cancelProbeTimer()
        }
        return shouldSendDetach
    }

    func markEndedWithoutStart() {
        inputGate.closeWithoutStart()
        writer.closeWithoutStart()
        probes.cancelAllTimers(permanently: true)
        checkpointController.cancelTimers(permanently: true)
        parserQueue.async { [weak self] in
            guard let self else { return }
            self.isDetaching = true
            self.isEnded = true
            self.state.link = .ended(exitCode: nil, error: nil)
        }
    }

    func drainIdle(coalescer: TerminalOutputCoalescer) async {
        await drain(coalescer: coalescer, flushPendingPublish: true)
    }

    func drainProcessed(coalescer: TerminalOutputCoalescer) async {
        await drain(coalescer: coalescer, flushPendingPublish: false)
    }

    private func drain(coalescer: TerminalOutputCoalescer, flushPendingPublish: Bool) async {
        await coalescer.waitUntilDrained()
        await syncParserQueue(flushPendingPublish: flushPendingPublish)
        await writer.drain()
        await coalescer.waitUntilDrained()
        await syncParserQueue(flushPendingPublish: flushPendingPublish)
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { cont.resume() }
        }
    }

    private func syncParserQueue(flushPendingPublish: Bool) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            parserQueue.async { [weak self] in
                if flushPendingPublish { self?.flushPendingPublishNow() }
                cont.resume()
            }
        }
    }

    func shutdownOnDeinit() {
        hooksLock.withLock { $0 = nil }
        #if DEBUG
        beforeTransportStartHookLock.withLock { $0 = nil }
        #endif
        inputGate.shutdownOnDeinit()
        probes.cancelAllTimers(permanently: true)
        checkpointController.cancelTimers(permanently: true)
        writer.shutdownOnDeinit()
    }

    // MARK: - Timers & Snapshot Publishing

    var isDisconnected: Bool {
        switch state.link {
        case .restored, .reconnecting, .daemonRestarting, .ended: return true
        case .connecting, .attached: return false
        }
    }

    func syncDec2026Timer() {
        probes.syncDec2026Timer(isEnded: isEnded) { [weak self] expiry in
            self?.handleDec2026Expired(at: expiry)
        }
    }

    private func handleDec2026Expired(at expiry: ContinuousClock.Instant) {
        guard !isEnded, stateGuard.expireSynchronizedOutput(at: expiry) else { return }
        checkpointController.markDirty(isEnded: isEnded)
        let events = stateGuard.drainEvents()
        if !events.isEmpty {
            let kind: AirTTYTerminalOutput.Kind = allowLiveProbes ? .live : .replay
            processParseEvents(events, origin: .remote(kind), segmentShellGeneration: nil, consumedBytes: 0)
        }
        if allowLiveProbes && !isDetaching && !isEnded && inputGate.canEmitLiveSideEffect && !isDisconnected {
            scheduleLiveProbe()
        }
        scheduleCoalescedPublish()
    }

    private func scheduleLiveProbe() { probes.scheduleLiveProbe { [weak self] in self?.runProbeTick() } }
    func scheduleSettleProbeIfNeeded() { probes.scheduleSettleProbeIfNeeded { [weak self] in self?.runProbeTick() } }

    private func runProbeTick() {
        guard allowLiveProbes, !isDetaching, !isEnded, inputGate.canEmitLiveSideEffect, !isDisconnected,
              stateGuard.synchronizedOutputDeadline == nil else { return }
        guard probes.prepareProbeTick(reschedule: { [weak self] in self?.runProbeTick() }) else { return }
        if probes.dispatchSignals([.probeTick], into: &state) { scheduleCoalescedPublish() }
        probes.markProbeTickConsumed()
        scheduleSettleProbeIfNeeded()
    }

    func scheduleCoalescedPublish() {
        probes.markPublishPending { [weak self] in self?.publishCurrentSnapshot(completion: nil) }
    }

    private func flushPendingPublishNow() {
        if probes.consumePendingPublishFlag() { publishCurrentSnapshot(completion: nil) }
    }

    func flushImmediately(
        restoreToken: CheckpointGrant? = nil,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        _ = probes.consumePendingPublishFlag()
        publishCurrentSnapshot(restoreToken: restoreToken, completion: completion)
    }

    private func publishCurrentSnapshot(
        restoreToken: CheckpointGrant? = nil,
        completion: (@MainActor @Sendable (Bool) -> Void)?
    ) {
        let effectiveRestoreToken = restoreToken ?? pendingRestorePublishToken
        let snapshot = TerminalSessionSnapshot(
            state: state,
            metrics: TerminalSessionMetrics(
                parsedOffset: parsedOffset, totalParsedBytes: totalParsedBytes,
                writableShellGeneration: writableShellGeneration, parsedShellGeneration: parsedShellGeneration
            ),
            inputNoticeGen: inputNoticeGen,
            restoreGapGen: restoreGapGen,
            shellReplacedNoticeGen: shellReplacedNoticeGen,
            restoreToken: effectiveRestoreToken
        )
        if let hooks = currentHooks() {
            needsPostHooksPublish = false
            let pending = feedback
            feedback = TerminalFeedbackBatch()
            hooks.onSnapshot(snapshot, pending, completion)
        } else {
            needsPostHooksPublish = true
            if let completion {
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(false) } }
            }
        }
    }
}
