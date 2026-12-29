import Foundation
import Observation
import os
import SwiftTerm

/// Cross-platform terminal session engine owning the single transport consumer,
/// bounded L3 `TerminalOutputCoalescer`, dedicated serial `parserQueue`, `TerminalStateGuard`,
/// plugin pipeline, checkpointing/cold restoration, viewport/search bridges, and `@MainActor @Observable`
/// session state (§3, §6, §13.8, §13.9).
/// Lifecycle teardown (`detach`/`close`/`forget`) lives in `TerminalSessionLifecycle.swift`;
/// cold restoration & startup decision table lives in `TerminalSessionRestoration.swift`.
@MainActor @Observable
public final class TerminalSessionCore: Identifiable {
    private var receivedFeedback = TerminalFeedbackBatch()

    public nonisolated let id: UUID
    /// Process-unique object identity per `TerminalSessionCore` allocation (changes even when a session reinstalls a fresh Core with the same `id` UUID).
    public nonisolated let instanceID = UUID()
    public nonisolated let provenance: TerminalSessionProvenance
    public nonisolated var queryResponsePolicy: TerminalQueryResponsePolicy { stateGuard.queryResponsePolicy }
    @ObservationIgnored private var published: TerminalSessionState
    public private(set) var state: TerminalSessionState {
        get {
            access(keyPath: \.state)
            guard !scope.isLive else { return published }
            var redacted = TerminalSessionState()
            redacted.checkpoint = .init(eligibility: .disabled, lastSavedAt: nil, failure: nil)
            redacted.link = .ended(exitCode: nil, error: Self.restoreDeniedError("Session authorization revoked"))
            return redacted
        }
        set { publishState(from: published, to: newValue) { published = newValue } }
    }
    public var isHistoryOnly: Bool {
        access(keyPath: \.isHistoryOnly)
        return scope.isLive && published.isHistoryOnly
    }
    public var historyOutputCount: Int? {
        access(keyPath: \.historyOutputCount)
        return scope.isLive ? published.scroll.historyOutputCount : nil
    }
    @ObservationIgnored private(set) var publishedInputStamp = WriteAdmissionStamp()
    @ObservationIgnored private var publishedMetrics = TerminalSessionMetrics()
    public var metrics: TerminalSessionMetrics {
        access(keyPath: \.metrics)
        return scope.isLive ? publishedMetrics : .init()
    }
    /// Low-frequency observable mirror of `metrics.parsedShellGeneration` (mutates at most once per
    /// shell generation instead of per echoed byte).
    public var parsedShellGeneration: UInt64? {
        access(keyPath: \.parsedShellGeneration)
        return scope.isLive ? publishedMetrics.parsedShellGeneration : nil
    }
    @ObservationIgnored private var publishedHostedPTYSessionID: String?
    public var hostedPTYSessionID: String? {
        access(keyPath: \.hostedPTYSessionID)
        guard scope.isLive, !restoreRejected else { return nil }
        return publishedHostedPTYSessionID
    }
    public internal(set) var lastCloseOutcome: TerminalCloseOutcome? = nil
    public private(set) var lastReconnectFailure: AirTTYConnError? = nil
    public var feedbackSequence: UInt64 { receivedFeedback.sequence }
    public var recentFeedbackEvents: [TerminalSessionFeedbackEvent] { scope.isLive ? receivedFeedback.events : [] }

    public nonisolated var renderSource: TerminalRenderSource { TerminalRenderSource(state: stateGuard) }

    // Internal hooks & shared collaborators.
    nonisolated let stateGuard: TerminalStateGuard
    let scrollPublication: TerminalScrollPublication
    let inputAppearance: TerminalAppearanceStore
    @ObservationIgnored var scrollRevision: UInt64 = 0
    var statePublishCount: UInt64 = 0
    @ObservationIgnored var pendingControl: TerminalControlRequest?
    var waitingForControl: TerminalPendingControlWait?
    @ObservationIgnored var hasSubmittedInitialClaimOnWire: Bool = false
    @ObservationIgnored var inFlightInitialClaim: (
        expectedPTYSessionID: String,
        requireUncontrolled: Bool,
        task: Task<TerminalControlRequestResult, Never>
    )?
    var isClosePending: Bool = false

    let transport: any TerminalPTYTransport
    let checkpoints: TerminalCheckpointStore
    let checkpointing: TerminalCheckpointContext?
    nonisolated let scope: TerminalSessionScope
    @ObservationIgnored var pendingForget: (mode: TerminalForgetMode, task: Task<TerminalForgetOutcome, Never>)?
    var failedRemoval: FailedCheckpointRemoval?
    var pendingRestoringCheckpoint: TerminalCheckpoint?
    let hasInitialRestoreCheckpoint: Bool
    let restorationMode: TerminalRestorationMode
    let openingIntent: AirTTYTerminalOpenIntent
    let coalescer: TerminalOutputCoalescer
    let driver: TerminalSessionParserDriver
    let readerTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    let restoreTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    let restoreCancelledLock = OSAllocatedUnfairLock(initialState: false)
    let protocolErrorFlag = OSAllocatedUnfairLock(initialState: false)

    var hasStarted = false
    var hasLaunchedTransport = false
    var isRestoring = false
    var restoreRejected = false
    var isDetaching = false
    var isEnded = false
    var isForgotten = false
    var activeCloseBox: CloseSettlementBox?
    var activeDetachBox: DetachSettlementBox?
    var deferredStart = TerminalDeferredStartState()
    var terminalCloseOutcome: TerminalCloseOutcome?
    var endedWaiters: [CheckedContinuation<Void, Never>] = []

    private var selectionGeneration: UInt64 = 0

    // Per-notice generation tracking prevents stale parser snapshots from resurrecting cleared notices.
    private var appliedInputNoticeGen: UInt64 = 0
    private var clearedInputNoticeGen: UInt64 = 0
    private var appliedRestoreGapGen: UInt64 = 0
    private var clearedRestoreGapGen: UInt64 = 0
    private var appliedShellReplacedNoticeGen: UInt64 = 0
    private var clearedShellReplacedNoticeGen: UInt64 = 0

    @_disfavoredOverload
    public convenience init(
        id: UUID = UUID(),
        transport: any TerminalPTYTransport,
        appearance: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext?,
        hostingResolver: any TerminalHostingResolver,
        restoring read: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic,
        opening intent: AirTTYTerminalOpenIntent = .new,
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        initialSize: TerminalSize,
        provenance: TerminalSessionProvenance = .remote,
        queryResponsePolicy: TerminalQueryResponsePolicy? = nil,
        platformCallbacks: TerminalSessionPlatformCallbacks = .init()
    ) {
        self.init(
            id: id, transport: transport, appearance: appearance, checkpoints: checkpoints,
            checkpointing: checkpointing, hostingResolver: hostingResolver,
            restoring: read?.value, read: read, restorationMode: restorationMode, opening: intent,
            plugins: plugins, initialSize: initialSize, provenance: provenance,
            queryResponsePolicy: queryResponsePolicy, platformCallbacks: platformCallbacks,
            scheduler: SystemTerminalSessionScheduler.shared, dateProvider: { Date() },
            framePublishInterval: .milliseconds(16), serializeStateOverride: nil
        )
    }

    init(
        id: UUID = UUID(),
        transport: any TerminalPTYTransport,
        appearance: TerminalAppearanceStore,
        checkpoints: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext?,
        hostingResolver: any TerminalHostingResolver,
        restoring checkpoint: TerminalCheckpoint? = nil, read: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic,
        opening intent: AirTTYTerminalOpenIntent = .new,
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        initialSize: TerminalSize,
        provenance: TerminalSessionProvenance = .remote,
        queryResponsePolicy: TerminalQueryResponsePolicy? = nil,
        platformCallbacks: TerminalSessionPlatformCallbacks = .init(),
        scheduler: any TerminalSessionScheduling = SystemTerminalSessionScheduler.shared,
        dateProvider: @escaping @Sendable () -> Date = { Date() },
        framePublishInterval: Duration = .milliseconds(16),
        serializeStateOverride: (@Sendable () throws -> Data)? = nil
    ) {
        self.id = id
        self.provenance = provenance
        self.scrollPublication = TerminalScrollPublication(scheduler: scheduler)
        self.inputAppearance = appearance
        self.transport = transport
        self.checkpoints = checkpoints
        self.checkpointing = checkpointing
        self.pendingRestoringCheckpoint = checkpoint
        self.hasInitialRestoreCheckpoint = (checkpoint != nil)
        self.restorationMode = restorationMode
        self.openingIntent = intent
        let clampedSize = TerminalSize(cols: max(2, initialSize.cols), rows: max(1, initialSize.rows))
        let resolvedQueryPolicy = queryResponsePolicy ?? provenance.defaultQueryResponsePolicy
        let options = TerminalOptions(
            cols: clampedSize.cols,
            rows: clampedSize.rows,
            cursorStyle: Self.mapCursorStyle(appearance.cursorStyle),
            scrollback: appearance.scrollbackLines,
            allowRemoteDECCOLMResize: restorationMode == .historyOnly,
            queryResponsePolicy: resolvedQueryPolicy
        )
        let guardState = TerminalStateGuard(options: options)
        self.stateGuard = guardState
        let scope = TerminalSessionScope(id: id, store: checkpoints, context: checkpointing,
            guardState: guardState, intent: intent, checkpoint: checkpoint, read: read)
        self.scope = scope
        let rejected = !scope.isLive || (checkpoint != nil && scope.restore == nil)
        self.restoreRejected = rejected
        let initialHostedPTYID = Self.initialHostedPTYSessionID(
            checkpoint: checkpoint, intent: intent, isAuthorized: !rejected && scope.isLive
        )
        self.publishedHostedPTYSessionID = initialHostedPTYID

        let initialEligibility: TerminalCheckpointEligibility =
            (restorationMode != .historyOnly && (checkpointing?.allowsPersistence ?? false) && scope.access != nil)
                ? .pending
                : .disabled
        var initialState = TerminalSessionState()
        initialState.scroll = guardState.scrollState
        initialState.gridSize = clampedSize
        _ = guardState.applySemanticSummary(to: &initialState)
        initialState.checkpoint = TerminalCheckpointStatus(
            eligibility: initialEligibility,
            lastSavedAt: nil,
            failure: nil
        )
        self.published = initialState

        let driver = TerminalSessionParserDriver(
            id: id, coreInstanceID: instanceID, stateGuard: guardState, transport: transport, plugins: plugins,
            initialSize: clampedSize, initialOSC52Policy: appearance.osc52Policy,
            platformCallbacks: platformCallbacks, scheduler: scheduler,
            framePublishInterval: framePublishInterval, checkpoints: checkpoints,
            checkpointing: checkpointing, scope: scope, hostingResolver: hostingResolver,
            initialHostedPTYSessionID: initialHostedPTYID, restorationMode: restorationMode,
            hasPendingRestoreCheckpoint: checkpoint != nil,
            dateProvider: dateProvider, serializeStateOverride: serializeStateOverride
        )
        self.driver = driver

        let coalescer = TerminalOutputCoalescer(deliveryQueue: driver.parserQueue)
        coalescer.setAsyncSegmentBatchHandler { [weak driver] segments, done in
            guard let driver else { done(); return }
            driver.handleSegmentBatchAsync(segments, completion: done)
        }
        self.coalescer = coalescer

        let readerLock = self.readerTaskLock
        let protocolErrFlag = self.protocolErrorFlag
        driver.installHooks(TerminalSessionDriverHooks(
            onSnapshot: { [weak self, delivery = TerminalFrameDelivery()] snapshot, feedback, completion in
                delivery.submit(snapshot, feedback: feedback, completion: completion) { [weak self] snapshot, batch in
                    guard let self else { return false }
                    guard self.applyParserSnapshot(snapshot) else { return false }
                    self.applyFeedback(batch)
                    return true
                }
            },
            onRevoked: { [weak self] in
                guard let self else { return }
                self.state = self.state
                self.receivedFeedback = .init()
                self.lastCloseOutcome = nil; self.lastReconnectFailure = nil
                self.withMutation(keyPath: \.metrics) {}
                self.withMutation(keyPath: \.parsedShellGeneration) {}
                self.withMutation(keyPath: \.hostedPTYSessionID) {}
            },
            onProtocolError: { _ in
                protocolErrFlag.withLock { $0 = true }
                readerLock.withLock { task in task?.cancel(); task = nil }
                coalescer.invalidate()
            },
            onSessionEnded: { [weak self] exitCode, error in
                self?.handleSessionEnded(exitCode: exitCode, error: error)
            }
        ))
        if !scope.isLive { driver.publishRevocation() }
    }

    deinit {
        scope.end()
        restoreCancelledLock.withLock { $0 = true }
        restoreTaskLock.withLock { task in task?.cancel(); task = nil }
        readerTaskLock.withLock { task in task?.cancel(); task = nil }
        coalescer.invalidate()
        driver.shutdownOnDeinit()
    }

    // MARK: - Startup, Reconnect & Checkpoint Entry Points

    public func start() {
        guard !hasStarted, !isDetaching, !isEnded else { return }
        hasStarted = true
        beginStartFlow()
    }

    public func reconnectNow() {
        guard scope.isLive, hasStarted, hasLaunchedTransport, !isRestoring, !isDetaching, !isEnded,
              !state.isHistoryOnly, restorationMode != .historyOnly else { return }
        let transport = self.transport
        Task.detached(priority: .userInitiated) { await transport.reconnectNow() }
    }

    var canAcceptDirectDriverSend: Bool {
        scope.isLive && (hasStarted || (openingIntent == .new && !hasInitialRestoreCheckpoint))
    }

    public func saveCheckpoint() async {
        guard !isForgotten, !isRestoring, hasStarted, scope.isLive,
              !state.isHistoryOnly, restorationMode != .historyOnly else { return }
        await driver.saveCheckpointNow()
    }

    // MARK: - Viewport, Selection & Search

    public func scroll(_ request: TerminalScrollRequest) {
        scrollRevision &+= 1
        applyScroll(request)
    }

    func applyScroll(_ request: TerminalScrollRequest) {
        let next = scrollForPublication(stateGuard.scroll(request))
        if state.scroll != next { state.scroll = next }
    }

    @discardableResult
    public func select(_ request: TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome {
        selectionGeneration &+= 1
        guard canRead else { return .rejectedBufferChanged }
        return stateGuard.applyAnchoredSelection(request)
    }

    public func select(_ request: TerminalSelectionRequest) {
        selectionGeneration &+= 1
        guard canRead else { return }
        switch request {
        case .clear: stateGuard.setSelection(nil)
        case .range(let range): stateGuard.setSelection(range)
        case .all: stateGuard.setSelection(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max))
        case .word(let row, let col): scheduleSelectionCompute(kind: .word(row: row, col: col), generation: selectionGeneration)
        case .line(let row): scheduleSelectionCompute(kind: .line(row: row), generation: selectionGeneration)
        }
    }

    private func scheduleSelectionCompute(kind: TerminalSessionSelectionComputeKind, generation: UInt64) {
        driver.computeSelection(kind: kind) { [weak self] computed in
            DispatchQueue.main.async {
                guard let self, let computed, self.canRead, self.selectionGeneration == generation else { return }
                self.stateGuard.applyAnchoredSelection(computed)
            }
        }
    }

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

    public func clearCloseOutcome() {
        if lastCloseOutcome != nil { lastCloseOutcome = nil }
    }

    public func clearReconnectFailure() {
        if lastReconnectFailure != nil { lastReconnectFailure = nil }
    }

    public func consumeFeedbackEvents(through sequence: UInt64) {
        guard !recentFeedbackEvents.isEmpty else { return }
        receivedFeedback.consume(through: sequence)
    }

    // MARK: - Internal Test Barriers & MainActor Publication

    func waitUntilParserIdle() async { await driver.drainIdle(coalescer: coalescer) }
    func waitUntilParserProcessed() async { await driver.drainProcessed(coalescer: coalescer) }

    func appendFeedbackEvent(_ kind: TerminalSessionFeedbackEvent.Kind) {
        receivedFeedback.append(kind)
    }

    func applyDirectState(_ next: TerminalSessionState) {
        if state != next {
            state = next
            statePublishCount &+= 1
        }
    }

    func syncScrollMirrorFromGuard() {
        let actual = scrollForPublication(stateGuard.scrollState)
        if state.scroll != actual { var next = state; next.scroll = actual; applyDirectState(next) }
    }

    private func applyFeedback(_ batch: TerminalFeedbackBatch) {
        guard scope.isLive, !batch.events.isEmpty else { return }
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

    @discardableResult
    private func applyParserSnapshot(_ snapshot: TerminalSessionSnapshot) -> Bool {
        guard scope.isLive else { return false }
        if snapshot.restoreToken != nil && (restoreCancelledLock.withLock { $0 } || isDetaching || isEnded || isForgotten) {
            return false
        }
        let metricsChanged = publishedMetrics != snapshot.metrics
        let parsedShellGenChanged = publishedMetrics.parsedShellGeneration != snapshot.metrics.parsedShellGeneration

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
        nextState.scroll = scrollForPublication(stateGuard.scrollState)
        let authority = checkpoints.authority
        let changed = published != nextState
            || published.controlState?.hasActiveController != nextState.controlState?.hasActiveController
        let hostedPTYChanged = publishedHostedPTYSessionID != snapshot.hostedPTYSessionID
        var applied = false
        var derivedStart: DeferredTransportStart?
        let install = {
            guard let connection = self.scope.connection,
                  authority.connections[connection.serial]?.binding == connection else { return }
            if let token = snapshot.restoreToken {
                guard authority.validLocked(token), token.operation == .publish else { return }
                if let restoreIntent = snapshot.restoreStartIntent {
                    guard let permit = authority.deriveStartFromPublishLocked(token, intent: restoreIntent) else { return }
                    derivedStart = DeferredTransportStart(intent: restoreIntent, permit: permit)
                }
                token.consumed = true
            }
            self.publishedInputStamp = snapshot.inputStamp
            self.publishedMetrics = snapshot.metrics
            self.publishedHostedPTYSessionID = snapshot.hostedPTYSessionID
            self.published = nextState
            applied = true
        }
        let commit = { authority.lock.withLock { install() } }
        let updateHosted = { hostedPTYChanged ? self.withMutation(keyPath: \.hostedPTYSessionID, commit) : commit() }
        let updateParsedGen = { parsedShellGenChanged ? self.withMutation(keyPath: \.parsedShellGeneration, updateHosted) : updateHosted() }
        let updateMetrics = { metricsChanged ? self.withMutation(keyPath: \.metrics, updateParsedGen) : updateParsedGen() }
        if changed { publishState(from: published, to: nextState, install: updateMetrics) } else { updateMetrics() }
        if applied { refreshControlWait(publishedControlRole: nextState.controlState?.role) }
        if applied && changed { statePublishCount &+= 1 }
        if applied && snapshot.restoreToken != nil {
            if let derivedStart {
                self.deferredStart.publishedRestoreStart = derivedStart
            }
            if nextState.isHistoryOnly { driver.enterHistoryOnlyMode() }
            stateGuard.authorizeRenderAccess()
        }
        return applied
    }

    nonisolated static func mapCursorStyle(_ style: TerminalCursorStyle) -> CursorStyle {
        switch style {
        case .blinkBlock: .blinkBlock; case .steadyBlock: .steadyBlock
        case .blinkUnderline: .blinkUnderline; case .steadyUnderline: .steadyUnderline
        case .blinkBar: .blinkBar; case .steadyBar: .steadyBar
        }
    }
}
