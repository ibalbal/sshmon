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

    private let queueKey = DispatchSpecificKey<Void>()
    private let searchGenLock = OSAllocatedUnfairLock(initialState: UInt64(0))
    private let resizeLock = OSAllocatedUnfairLock(initialState: ResizeState())
    private let hooksLock = OSAllocatedUnfairLock<TerminalSessionDriverHooks?>(initialState: nil)

    // Strictly confined to `parserQueue`.
    var state: TerminalSessionState
    var feedback = TerminalFeedbackBatch()
    let closeRequested = OSAllocatedUnfairLock(initialState: false)
    var inputNoticeGen: UInt64 = 0
    var restoreGapGen: UInt64 = 0
    var shellReplacedNoticeGen: UInt64 = 0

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
    var currentParsedSize: TerminalSize
    private var activeBatch: ActiveBatchState?

    init(
        id: UUID,
        stateGuard: TerminalStateGuard,
        transport: any TerminalPTYTransport,
        plugins: [any TerminalSessionPlugin],
        initialSize: TerminalSize,
        platformCallbacks: TerminalSessionPlatformCallbacks,
        scheduler: any TerminalSessionScheduling,
        framePublishInterval: Duration,
        restoredBaseline: TerminalSessionRestoredBaseline? = nil
    ) {
        let queue = DispatchQueue(label: "com.airtty.terminal.parser.\(id.uuidString)", qos: .userInitiated)
        queue.setSpecific(key: queueKey, value: ())
        self.parserQueue = queue
        self.stateGuard = stateGuard
        self.platformCallbacks = platformCallbacks
        self.currentParsedSize = initialSize

        if let baseline = restoredBaseline {
            self.parsedOffset = baseline.streamOffset
            self.hasParsedOffset = true
            self.parsedShellGeneration = baseline.shellGeneration
            self.writableShellGeneration = baseline.shellGeneration
            self.currentPTYSessionID = baseline.ptySessionID
            self.pendingRestoredBaseline = baseline
        }

        var initialState = TerminalSessionState()
        initialState.scroll = stateGuard.scrollState
        self.state = initialState

        let gate = TerminalSessionInputGate()
        self.inputGate = gate
        self.writer = TerminalSessionTransportWriter(transport: transport, inputGate: gate)
        self.probes = TerminalSessionProbes(
            parserQueue: queue, queueKey: queueKey, stateGuard: stateGuard,
            plugins: plugins, scheduler: scheduler, framePublishInterval: framePublishInterval
        )
        writer.writes.onNoticesPending { [weak self] in
            queue.async { [weak self] in self?.drainInputNotices() }
        }
    }

    func installHooks(_ hooks: TerminalSessionDriverHooks) { hooksLock.withLock { $0 = hooks } }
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
                    if segment.kind != .synthetic { parsedShellGeneration = segment.shellGeneration }
                    batch.segmentIndex += 1
                    continue
                }
                batch.remaining = Array(segment.bytes)[...]
                batch.currentSegmentPrepared = true
            }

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
            }

            let parseEvents = stateGuard.drainEvents()
            processParseEvents(
                parseEvents,
                origin: .remote(segment.kind),
                segmentShellGeneration: segment.kind == .synthetic ? nil : segment.shellGeneration,
                consumedBytes: consumed
            )
            syncDec2026Timer()

            if batch.remaining.isEmpty {
                batch.segmentIndex += 1
                batch.currentSegmentPrepared = false
            }
            if isEnded { completeActiveBatch(batch); return }

            if batch.currentSegmentPrepared || batch.segmentIndex < batch.segments.count {
                activeBatch = batch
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
        guard !inputGate.isInputClosed else { return }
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
        guard let target, !isDetaching, !isEnded, !inputGate.isInputClosed, target != currentParsedSize else { return }
        currentParsedSize = target
        stateGuard.resize(cols: target.cols, rows: target.rows)
        let events = stateGuard.drainEvents()
        if !events.isEmpty {
            processParseEvents(events, origin: .localResize, segmentShellGeneration: nil, consumedBytes: 0)
        }
        syncDec2026Timer()
        writer.enqueueResize(target)
        scheduleCoalescedPublish()
    }

    // MARK: - Selection, Search, Screen Text & Notices

    func computeSelection(
        kind: TerminalSessionSelectionComputeKind,
        completion: @escaping @Sendable (TerminalSelectionRange?) -> Void
    ) {
        parserQueue.async { [stateGuard] in
            let range = stateGuard.readContent { terminal in
                switch kind {
                case .word(let row, let col):
                    return TerminalSessionTextAndSearch.computeWordSelection(terminal: terminal, row: row, col: col)
                case .line(let row):
                    return TerminalSessionTextAndSearch.computeLineSelection(terminal: terminal, row: row)
                }
            }
            completion(range)
        }
    }

    func selectedText() async -> String? {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard] in
                guard let selection = stateGuard.selectionSnapshot() else { cont.resume(returning: nil); return }
                let text = stateGuard.readContent { TerminalSessionTextAndSearch.extractText(terminal: $0, range: selection) }
                cont.resume(returning: text)
            }
        }
    }

    func screenText(range: TerminalTextRange) async -> String {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard] in
                let text = stateGuard.readContent { TerminalSessionTextAndSearch.extractText(terminal: $0, range: range) }
                cont.resume(returning: text)
            }
        }
    }

    func recordSearchGeneration(_ generation: UInt64) { searchGenLock.withLock { $0 = generation } }

    func search(_ query: TerminalSearchQuery?, generation: UInt64) async -> TerminalSearchSummary {
        await withCheckedContinuation { cont in
            parserQueue.async { [stateGuard, searchGenLock] in
                guard searchGenLock.withLock({ $0 == generation }) else {
                    cont.resume(returning: TerminalSearchSummary(matchCount: 0, truncated: false))
                    return
                }
                guard let query, !query.text.isEmpty else {
                    if searchGenLock.withLock({ $0 == generation }) { stateGuard.setSearchHighlights([], current: nil) }
                    cont.resume(returning: TerminalSearchSummary(matchCount: 0, truncated: false))
                    return
                }
                let result = stateGuard.readContent { TerminalSessionTextAndSearch.performSearch(terminal: $0, query: query) }
                if searchGenLock.withLock({ $0 == generation }) {
                    stateGuard.setSearchHighlights(result.matches, current: result.matches.first)
                }
                cont.resume(returning: TerminalSearchSummary(matchCount: result.matches.count, truncated: result.truncated))
            }
        }
    }

    func clearNotice(_ kind: TerminalSessionNoticeKind, expectedGen: UInt64) {
        parserQueue.async { [weak self] in
            guard let self else { return }
            switch kind {
            case .inputNotice: if self.inputNoticeGen == expectedGen { self.state.inputNotice = nil }
            case .restoreGap: if self.restoreGapGen == expectedGen { self.state.restoreGap = false }
            case .shellReplacedNotice: if self.shellReplacedNoticeGen == expectedGen { self.state.shellReplacedNotice = false }
            }
        }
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
        inputGate.shutdownOnDeinit()
        probes.cancelAllTimers(permanently: true)
        writer.shutdownOnDeinit()
    }

    // MARK: - Timers & Snapshot Publishing

    var isDisconnected: Bool {
        switch state.link {
        case .reconnecting, .daemonRestarting, .ended: return true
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

    func flushImmediately(completion: (@MainActor @Sendable () -> Void)? = nil) {
        _ = probes.consumePendingPublishFlag()
        publishCurrentSnapshot(completion: completion)
    }

    private func publishCurrentSnapshot(completion: (@MainActor @Sendable () -> Void)?) {
        let snapshot = TerminalSessionSnapshot(
            state: state,
            metrics: TerminalSessionMetrics(
                parsedOffset: parsedOffset, totalParsedBytes: totalParsedBytes,
                writableShellGeneration: writableShellGeneration, parsedShellGeneration: parsedShellGeneration
            ),
            inputNoticeGen: inputNoticeGen,
            restoreGapGen: restoreGapGen,
            shellReplacedNoticeGen: shellReplacedNoticeGen
        )
        if let hooks = currentHooks() {
            let pending = feedback
            feedback = TerminalFeedbackBatch()
            hooks.onSnapshot(snapshot, pending, completion)
        } else if let completion {
            DispatchQueue.main.async { MainActor.assumeIsolated { completion() } }
        }
    }
}
