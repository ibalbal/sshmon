import Foundation
import Observation
import os
import SwiftTerm

/// Cross-platform terminal session engine owning the single transport consumer,
/// bounded L3 `TerminalOutputCoalescer`, dedicated serial `parserQueue`, `TerminalStateGuard`,
/// plugin pipeline, viewport/search bridges, and `@MainActor @Observable` session state (§3).
@MainActor @Observable
public final class TerminalSessionCore: Identifiable {
    private var receivedFeedback = TerminalFeedbackBatch()

    @MainActor
    private final class CloseSettlementBox {
        private var outcome: TerminalCloseOutcome?
        private var waiters: [CheckedContinuation<TerminalCloseOutcome, Never>] = []

        func settle(_ value: TerminalCloseOutcome) {
            guard outcome == nil else { return }
            outcome = value
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume(returning: value) }
        }

        func wait() async -> TerminalCloseOutcome {
            if let outcome { return outcome }
            return await withCheckedContinuation { waiters.append($0) }
        }
    }

    public nonisolated let id: UUID
    public private(set) var state: TerminalSessionState
    public private(set) var metrics: TerminalSessionMetrics
    public private(set) var lastCloseOutcome: TerminalCloseOutcome? = nil
    public private(set) var lastReconnectFailure: AirTTYConnError? = nil
    public var feedbackSequence: UInt64 { receivedFeedback.sequence }
    public var recentFeedbackEvents: [TerminalSessionFeedbackEvent] { receivedFeedback.events }

    public nonisolated var renderSource: TerminalRenderSource { TerminalRenderSource(state: stateGuard) }

    // Internal test/verification hooks.
    nonisolated let stateGuard: TerminalStateGuard
    private(set) var statePublishCount: UInt64 = 0
    private(set) var isClosePending: Bool = false

    private let transport: any TerminalPTYTransport
    private let openingIntent: AirTTYTerminalOpenIntent
    private let coalescer: TerminalOutputCoalescer
    private let driver: TerminalSessionParserDriver
    private let readerTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    private var hasStarted = false
    private var isDetaching = false
    private var isEnded = false
    private var activeCloseBox: CloseSettlementBox?
    private var terminalCloseOutcome: TerminalCloseOutcome?
    private var endedWaiters: [CheckedContinuation<Void, Never>] = []

    private var selectionGeneration: UInt64 = 0
    private var searchGeneration: UInt64 = 0

    // Per-notice generation tracking prevents stale parser snapshots from resurrecting cleared notices.
    private var appliedInputNoticeGen: UInt64 = 0
    private var clearedInputNoticeGen: UInt64 = 0
    private var appliedRestoreGapGen: UInt64 = 0
    private var clearedRestoreGapGen: UInt64 = 0
    private var appliedShellReplacedNoticeGen: UInt64 = 0
    private var clearedShellReplacedNoticeGen: UInt64 = 0

    public convenience init(
        id: UUID = UUID(),
        transport: any TerminalPTYTransport,
        appearance: TerminalAppearanceStore,
        opening intent: AirTTYTerminalOpenIntent = .new,
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        initialSize: TerminalSize,
        platformCallbacks: TerminalSessionPlatformCallbacks = .init()
    ) {
        self.init(
            id: id, transport: transport, appearance: appearance, opening: intent,
            plugins: plugins, initialSize: initialSize, platformCallbacks: platformCallbacks,
            scheduler: SystemTerminalSessionScheduler.shared, framePublishInterval: .milliseconds(16),
            restoredBaseline: nil
        )
    }

    init(
        id: UUID = UUID(),
        transport: any TerminalPTYTransport,
        appearance: TerminalAppearanceStore,
        opening intent: AirTTYTerminalOpenIntent = .new,
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        initialSize: TerminalSize,
        platformCallbacks: TerminalSessionPlatformCallbacks = .init(),
        scheduler: any TerminalSessionScheduling,
        framePublishInterval: Duration = .milliseconds(16),
        restoredBaseline: TerminalSessionRestoredBaseline? = nil
    ) {
        self.id = id
        self.transport = transport
        self.openingIntent = intent

        let clampedSize = TerminalSize(cols: max(2, initialSize.cols), rows: max(1, initialSize.rows))
        let options = TerminalOptions(
            cols: clampedSize.cols,
            rows: clampedSize.rows,
            cursorStyle: Self.mapCursorStyle(appearance.cursorStyle),
            scrollback: appearance.scrollbackLines
        )
        let guardState = TerminalStateGuard(options: options)
        self.stateGuard = guardState

        var initialState = TerminalSessionState()
        initialState.scroll = guardState.scrollState
        self.state = initialState
        self.metrics = TerminalSessionMetrics(
            parsedOffset: restoredBaseline?.streamOffset ?? 0,
            totalParsedBytes: 0,
            writableShellGeneration: restoredBaseline?.shellGeneration,
            parsedShellGeneration: restoredBaseline?.shellGeneration
        )

        let driver = TerminalSessionParserDriver(
            id: id, stateGuard: guardState, transport: transport, plugins: plugins,
            initialSize: clampedSize, platformCallbacks: platformCallbacks,
            scheduler: scheduler, framePublishInterval: framePublishInterval,
            restoredBaseline: restoredBaseline
        )
        self.driver = driver

        let coalescer = TerminalOutputCoalescer(deliveryQueue: driver.parserQueue)
        coalescer.setAsyncSegmentBatchHandler { [weak driver] segments, done in
            guard let driver else { done(); return }
            driver.handleSegmentBatchAsync(segments, completion: done)
        }
        self.coalescer = coalescer

        let readerLock = self.readerTaskLock
        driver.installHooks(TerminalSessionDriverHooks(
            onSnapshot: { [weak self, delivery = TerminalFrameDelivery()] snapshot, feedback, completion in
                delivery.submit(snapshot, feedback: feedback, completion: completion) { [weak self] snapshot, batch in
                    self?.applyParserSnapshot(snapshot)
                    self?.applyFeedback(batch)
                }
            },
            onProtocolError: { _ in
                readerLock.withLock { task in task?.cancel(); task = nil }
                coalescer.invalidate()
            },
            onSessionEnded: { [weak self] exitCode, error in
                self?.handleSessionEnded(exitCode: exitCode, error: error)
            }
        ))
    }

    deinit {
        readerTaskLock.withLock { task in task?.cancel(); task = nil }
        coalescer.invalidate()
        driver.shutdownOnDeinit()
    }

    // MARK: - Lifecycle

    public func start() {
        guard !hasStarted, !isDetaching, !isEnded else { return }
        hasStarted = true
        let (transport, intent, coalescer, driver) = (self.transport, self.openingIntent, self.coalescer, self.driver)
        let task = Task.detached(priority: .userInitiated) {
            await TerminalSessionTransportWriter.runEventReader(
                transport: transport, openingIntent: intent, coalescer: coalescer, driver: driver
            )
        }
        readerTaskLock.withLock { $0 = task }
    }

    public func reconnectNow() {
        guard hasStarted, !isDetaching, !isEnded else { return }
        let transport = self.transport
        Task.detached(priority: .userInitiated) { await transport.reconnectNow() }
    }

    public func detach() async {
        if isEnded { return }
        if !hasStarted {
            isDetaching = true
            isEnded = true
            driver.markEndedWithoutStart()
            publishEndedStateWithoutStart()
            await transport.detach()
            return
        }

        isDetaching = true
        if driver.beginDetaching() {
            await driver.writer.detachOnce().value
        }
        await waitUntilEnded()
        if let task = readerTaskLock.withLock({ $0 }) {
            await task.value
        }
    }

    public func close() async {
        _ = await closeInternal()
    }

    func closeInternal() async -> TerminalCloseOutcome {
        // 1. Coalesce onto any active close box FIRST, even while detaching concurrently (B3, Structural #3).
        if let existing = activeCloseBox {
            return await existing.wait()
        }
        // 2. Already ended: return recorded terminal outcome without mutating lastCloseOutcome.
        if isEnded {
            return terminalCloseOutcome ?? .attachmentEndedWithoutConfirmedExit(error: nil)
        }
        // 3. Detaching without an active close box: wait for teardown, record outcome only if none recorded.
        if isDetaching {
            await waitUntilEnded()
            let outcome = terminalCloseOutcome ?? .attachmentEndedWithoutConfirmedExit(error: nil)
            if lastCloseOutcome == nil {
                lastCloseOutcome = outcome
                appendFeedbackEvent(.closeOutcome(outcome))
            }
            return outcome
        }
        // 4. Never started: end locally and forward close once.
        if !hasStarted {
            let box = CloseSettlementBox()
            activeCloseBox = box
            isEnded = true
            driver.markEndedWithoutStart()
            publishEndedStateWithoutStart()
            await transport.close()
            let outcome: TerminalCloseOutcome = .attachmentEndedWithoutConfirmedExit(error: nil)
            terminalCloseOutcome = outcome
            lastCloseOutcome = outcome
            appendFeedbackEvent(.closeOutcome(outcome))
            activeCloseBox = nil
            box.settle(outcome)
            return outcome
        }

        // 5. Normal active close: coalesce future callers on this box until host verdict settles.
        let box = CloseSettlementBox()
        activeCloseBox = box
        isClosePending = true
        driver.closeRequested.withLock { $0 = true }
        await transport.close()
        return await box.wait()
    }

    private func waitUntilEnded() async {
        guard !isEnded else { return }
        await withCheckedContinuation { cont in
            if isEnded { cont.resume() } else { endedWaiters.append(cont) }
        }
    }

    private func publishEndedStateWithoutStart() {
        var next = state
        next.link = .ended(exitCode: nil, error: nil)
        next.scroll = stateGuard.scrollState
        if state != next {
            state = next
            statePublishCount &+= 1
        }
    }

    // MARK: - Inputs & Resize

    public func send(_ input: TerminalInput) {
        guard !isDetaching, !isEnded else { return }
        let data: Data
        switch input {
        case .text(let text):
            guard !text.isEmpty else { return }
            data = Data(text.utf8)
        case .bytes(let raw):
            guard !raw.isEmpty else { return }
            data = raw
        }
        driver.enqueueUserWrite(data: data, inputKind: TerminalSessionTextAndSearch.classifyUserInput(data))
    }

    public func paste(_ text: String) {
        guard !text.isEmpty, !isDetaching, !isEnded else { return }
        driver.enqueuePaste(text)
    }

    public func resize(_ size: TerminalSize) {
        guard !isDetaching, !isEnded else { return }
        driver.enqueueResize(TerminalSize(cols: max(2, size.cols), rows: max(1, size.rows)))
    }

    // MARK: - Viewport, Selection & Search

    public func scroll(_ request: TerminalScrollRequest) {
        let next = stateGuard.scroll(request)
        if state.scroll != next { state.scroll = next }
    }

    public func select(_ request: TerminalSelectionRequest) {
        selectionGeneration &+= 1
        let generation = selectionGeneration
        switch request {
        case .clear:
            stateGuard.setSelection(nil)
        case .range(let range):
            stateGuard.setSelection(range)
        case .all:
            stateGuard.setSelection(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max))
        case .word(let row, let col):
            scheduleSelectionCompute(kind: .word(row: row, col: col), generation: generation)
        case .line(let row):
            scheduleSelectionCompute(kind: .line(row: row), generation: generation)
        }
    }

    private func scheduleSelectionCompute(kind: TerminalSessionSelectionComputeKind, generation: UInt64) {
        driver.computeSelection(kind: kind) { [weak self] computed in
            DispatchQueue.main.async {
                guard let self, self.selectionGeneration == generation else { return }
                self.stateGuard.setSelection(computed)
            }
        }
    }

    public func selectedText() async -> String? { await driver.selectedText() }

    public func search(_ query: TerminalSearchQuery?) async -> TerminalSearchSummary {
        searchGeneration &+= 1
        let generation = searchGeneration
        driver.recordSearchGeneration(generation)
        return await driver.search(query, generation: generation)
    }

    public func screenText(range: TerminalTextRange) async -> String { await driver.screenText(range: range) }

    // MARK: - Notice Clearing & Feedback Consumption

    public func clearInputNotice() {
        clearedInputNoticeGen = max(clearedInputNoticeGen, appliedInputNoticeGen)
        if state.inputNotice != nil { state.inputNotice = nil }
        driver.clearNotice(.inputNotice, expectedGen: clearedInputNoticeGen)
    }

    public func clearRestoreGap() {
        clearedRestoreGapGen = max(clearedRestoreGapGen, appliedRestoreGapGen)
        if state.restoreGap { state.restoreGap = false }
        driver.clearNotice(.restoreGap, expectedGen: clearedRestoreGapGen)
    }

    public func clearShellReplacedNotice() {
        clearedShellReplacedNoticeGen = max(clearedShellReplacedNoticeGen, appliedShellReplacedNoticeGen)
        if state.shellReplacedNotice { state.shellReplacedNotice = false }
        driver.clearNotice(.shellReplacedNotice, expectedGen: clearedShellReplacedNoticeGen)
    }

    public func clearReconnectFailure() {
        if lastReconnectFailure != nil { lastReconnectFailure = nil }
    }

    public func consumeFeedbackEvents(through sequence: UInt64) {
        guard !recentFeedbackEvents.isEmpty else { return }
        receivedFeedback.consume(through: sequence)
    }

    // MARK: - Internal Test Barriers

    func waitUntilParserIdle() async { await driver.drainIdle(coalescer: coalescer) }
    func waitUntilParserProcessed() async { await driver.drainProcessed(coalescer: coalescer) }

    // MARK: - MainActor Snapshot, Feedback & Settlement Handlers

    private func appendFeedbackEvent(_ kind: TerminalSessionFeedbackEvent.Kind) {
        receivedFeedback.append(kind)
    }

    private func applyFeedback(_ batch: TerminalFeedbackBatch) {
        guard !batch.events.isEmpty else { return }
        receivedFeedback.append(contentsOf: batch)
        for event in batch.events {
            switch event.kind {
            case .reconnectFailed(let error):
                lastReconnectFailure = error
            case .closeOutcome(let outcome):
                guard let box = activeCloseBox else { continue }
                activeCloseBox = nil
                isClosePending = false
                lastCloseOutcome = outcome
                box.settle(outcome)
            case .inputNotice, .restoreGap, .shellReplaced:
                break
            }
        }
    }

    private func shouldHideNotice(gen: UInt64, applied: inout UInt64, cleared: UInt64) -> Bool {
        if gen > applied { applied = gen }
        return gen <= cleared
    }

    private func applyParserSnapshot(_ snapshot: TerminalSessionSnapshot) {
        if metrics != snapshot.metrics { metrics = snapshot.metrics }

        var nextState = snapshot.state
        if shouldHideNotice(gen: snapshot.inputNoticeGen, applied: &appliedInputNoticeGen, cleared: clearedInputNoticeGen) {
            nextState.inputNotice = nil
        }
        if shouldHideNotice(gen: snapshot.restoreGapGen, applied: &appliedRestoreGapGen, cleared: clearedRestoreGapGen) {
            nextState.restoreGap = false
        }
        if shouldHideNotice(
            gen: snapshot.shellReplacedNoticeGen,
            applied: &appliedShellReplacedNoticeGen,
            cleared: clearedShellReplacedNoticeGen
        ) {
            nextState.shellReplacedNotice = false
        }

        // Preserve newer main-thread scroll state across asynchronous parser snapshots.
        nextState.scroll = stateGuard.scrollState
        if state != nextState {
            state = nextState
            statePublishCount &+= 1
        }
    }

    private func handleSessionEnded(exitCode: Int32?, error: AirTTYConnError?) {
        isEnded = true
        let endedOutcome: TerminalCloseOutcome = (exitCode != nil && error == nil)
            ? .confirmedHostExit(exitCode: exitCode!)
            : .attachmentEndedWithoutConfirmedExit(error: error)
        terminalCloseOutcome = endedOutcome
        if let box = activeCloseBox {
            activeCloseBox = nil
            isClosePending = false
            lastCloseOutcome = endedOutcome
            appendFeedbackEvent(.closeOutcome(endedOutcome))
            box.settle(endedOutcome)
        }
        let waiters = endedWaiters
        endedWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private static func mapCursorStyle(_ style: TerminalCursorStyle) -> CursorStyle {
        switch style {
        case .blinkBlock: return .blinkBlock
        case .steadyBlock: return .steadyBlock
        case .blinkUnderline: return .blinkUnderline
        case .steadyUnderline: return .steadyUnderline
        case .blinkBar: return .blinkBar
        case .steadyBar: return .steadyBar
        }
    }
}
