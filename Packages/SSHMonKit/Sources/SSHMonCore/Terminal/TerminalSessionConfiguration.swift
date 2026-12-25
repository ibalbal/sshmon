import Foundation
import SwiftTerm

/// Value-type configuration queue owned exclusively by `TerminalSessionInputGate.State`.
/// Enforces monotonic configuration revisions, bounded single-slot coalescing, layout-delta merging
/// without overwriting pending color/scrollback/cursor/policy fields, cold-restore publication gating,
/// and guaranteed single settlement of every waiting continuation on lifecycle termination.
struct TerminalSessionConfigurationQueue: Sendable {
    struct PendingFull: Sendable {
        let configuration: TerminalEngineConfiguration
        let continuation: CheckedContinuation<TerminalConfigurationResult, Never>
    }

    struct PendingBatch: Sendable {
        let full: PendingFull?
        let resizeOverride: TerminalSize?
    }

    enum SubmitAction {
        case settleNow(TerminalConfigurationResult)
        case queued(replaced: CheckedContinuation<TerminalConfigurationResult, Never>?, shouldSchedule: Bool)
    }

    private var pendingFull: PendingFull?
    private var pendingResizeOverride: TerminalSize?
    private var scheduled = false
    private(set) var highestValidRevision: UInt64?
    var awaitingRestorePublish: Bool

    init(awaitingRestorePublish: Bool) {
        self.awaitingRestorePublish = awaitingRestorePublish
    }

    mutating func submit(
        _ configuration: TerminalEngineConfiguration,
        continuation: CheckedContinuation<TerminalConfigurationResult, Never>,
        isClosed: Bool
    ) -> SubmitAction {
        if isClosed {
            return .settleNow(.closed)
        }
        guard configuration.isValid else {
            return .settleNow(.invalid)
        }
        if let highest = highestValidRevision, configuration.revision <= highest {
            return .settleNow(.superseded)
        }
        highestValidRevision = configuration.revision
        let replaced = pendingFull?.continuation
        pendingFull = PendingFull(configuration: configuration, continuation: continuation)
        // Newer full configuration supersedes any earlier layout-only resize delta.
        pendingResizeOverride = nil
        let shouldSchedule = !awaitingRestorePublish && !scheduled
        if shouldSchedule { scheduled = true }
        return .queued(replaced: replaced, shouldSchedule: shouldSchedule)
    }

    /// Merges a layout-only `resize(_:)` delta into the pending slot without generating a full
    /// revision or discarding pending color/cursor/scrollback/metrics/OSC52 updates.
    mutating func submitLayoutResize(_ size: TerminalSize, isClosed: Bool) -> Bool {
        guard !isClosed else { return false }
        pendingResizeOverride = size
        guard !awaitingRestorePublish, !scheduled else { return false }
        scheduled = true
        return true
    }

    /// Releases the cold-restore gate after archived size/viewport/history publication (or corrupt fallback).
    mutating func releaseRestoreGate(isClosed: Bool) -> Bool {
        awaitingRestorePublish = false
        guard !isClosed, (pendingFull != nil || pendingResizeOverride != nil), !scheduled else {
            return false
        }
        scheduled = true
        return true
    }

    mutating func takeNext(isClosed: Bool) -> PendingBatch? {
        scheduled = false
        guard !isClosed, !awaitingRestorePublish else { return nil }
        let full = pendingFull
        let resize = pendingResizeOverride
        pendingFull = nil
        pendingResizeOverride = nil
        guard full != nil || resize != nil else { return nil }
        return PendingBatch(full: full, resizeOverride: resize)
    }

    mutating func close() -> CheckedContinuation<TerminalConfigurationResult, Never>? {
        awaitingRestorePublish = false
        scheduled = false
        let existing = pendingFull?.continuation
        pendingFull = nil
        pendingResizeOverride = nil
        return existing
    }
}

extension TerminalSessionCore {
    /// Applies a complete, monotonic engine configuration on the serial parser queue (§13.4).
    /// `.applied` certifies local engine commit only; remote PTY resize stays asynchronously coalesced.
    public func applyConfiguration(
        _ configuration: TerminalEngineConfiguration
    ) async -> TerminalConfigurationResult {
        guard scope.isLive, !isDetaching, !isEnded, !isForgotten, !restoreRejected else {
            return .closed
        }
        guard configuration.isValid else {
            return .invalid
        }
        var layoutChanged = false
        let rawResult = await withCheckedContinuation { (continuation: CheckedContinuation<TerminalConfigurationResult, Never>) in
            layoutChanged = driver.enqueueConfiguration(configuration, continuation: continuation)
        }
        let result: TerminalConfigurationResult = (rawResult == .unchanged && layoutChanged) ? .applied : rawResult
        if result == .applied, canRead {
            syncScrollMirrorFromGuard()
        }
        return result
    }

    public func resize(_ size: TerminalSize) {
        let blocksRestoreResize = (restorationMode != .historyOnly && (isRestoring || (!hasStarted && hasInitialRestoreCheckpoint)))
        guard hasStarted, scope.isLive, !isDetaching, !isEnded, !blocksRestoreResize else { return }
        let clamped = TerminalSize(
            cols: min(TerminalEngineConfiguration.maxGridDimension, max(TerminalEngineConfiguration.minColumns, size.cols)),
            rows: min(TerminalEngineConfiguration.maxGridDimension, max(TerminalEngineConfiguration.minRows, size.rows))
        )
        if restorationMode == .historyOnly || state.isHistoryOnly {
            driver.enqueueLayoutResize(clamped)
        } else {
            driver.recordRemoteLocalLayoutResize(clamped)
        }
    }
}

extension TerminalSessionParserDriver {
    @discardableResult
    func enqueueConfiguration(
        _ configuration: TerminalEngineConfiguration,
        continuation: CheckedContinuation<TerminalConfigurationResult, Never>
    ) -> Bool {
        let layoutChanged = inputGate.submitConfiguration(configuration, continuation: continuation) { [weak self] in
            self?.parserQueue.async { [weak self] in self?.drainPendingConfiguration() }
        }
        if layoutChanged, !inputGate.isHistoryOnly {
            writer.notifyLocalLayoutChanged()
        }
        return layoutChanged
    }

    func enqueueLayoutResize(_ target: TerminalSize) {
        inputGate.submitLayoutResize(target) { [weak self] in
            self?.parserQueue.async { [weak self] in self?.drainPendingConfiguration() }
        }
    }

    func releaseRestoreConfigurationGate() {
        inputGate.releaseRestoreConfigurationGate { [weak self] in
            self?.parserQueue.async { [weak self] in self?.drainPendingConfiguration() }
        }
    }

    /// Invoked on `parserQueue` immediately after cold-restore snapshot publication succeeds.
    func releaseRestoreConfigurationGateOnParserQueue() {
        inputGate.releaseRestoreConfigurationGate {
            drainPendingConfiguration()
        }
    }

    func drainPendingConfiguration() {
        guard let batch = inputGate.takeNextConfiguration() else { return }
        let full = batch.full
        let resizeOverride = batch.resizeOverride
        guard !isDetaching, !isEnded, !inputGate.isTerminated, checkpointController.scope.isLive else {
            full?.continuation.resume(returning: .closed)
            return
        }

        if inputGate.isHistoryOnly {
            let update: TerminalGuardConfigurationUpdate
            if let config = full?.configuration {
                update = config.makeGuardUpdate(
                    colsOverride: resizeOverride?.cols,
                    rowsOverride: resizeOverride?.rows
                )
            } else if let size = resizeOverride {
                update = TerminalGuardConfigurationUpdate(cols: size.cols, rows: size.rows)
            } else {
                return
            }
            let commit = stateGuard.applyConfiguration(update)
            let appliedSize = TerminalSize(cols: commit.appliedCols, rows: commit.appliedRows)
            currentParsedSize = appliedSize
            state.gridSize = appliedSize
            let osc52Changed = applyOSC52Policy(from: full?.configuration)
            let events = stateGuard.drainEvents()
            if !events.isEmpty {
                processParseEvents(events, origin: .localResize, segmentShellGeneration: nil, consumedBytes: 0)
            }
            syncDec2026Timer()
            if commit.anythingChanged {
                checkpointController.markDirty(isEnded: isEnded)
                state.scroll = stateGuard.scrollState
                scheduleCoalescedPublish()
            }
            full?.continuation.resume(returning: (commit.anythingChanged || osc52Changed) ? .applied : .unchanged)
            return
        }

        // Remote/hosted session: NEVER mutate grid from local layout or configuration;
        // preserve authoritative `currentParsedSize` and apply non-grid settings only.
        guard let config = full?.configuration else { return }
        let update = config.makeGuardUpdate(preservingGridSize: currentParsedSize)
        let commit = stateGuard.applyConfiguration(update)
        let osc52Changed = applyOSC52Policy(from: config)
        let events = stateGuard.drainEvents()
        if !events.isEmpty {
            processParseEvents(events, origin: .localResize, segmentShellGeneration: nil, consumedBytes: 0)
        }
        syncDec2026Timer()
        if commit.gridChanged || commit.scrollbackChanged {
            checkpointController.markDirty(isEnded: isEnded)
        }
        if commit.anythingChanged {
            state.scroll = stateGuard.scrollState
            scheduleCoalescedPublish()
        }
        let anyChanged = commit.anythingChanged || osc52Changed
        full?.continuation.resume(returning: anyChanged ? .applied : .unchanged)
    }

    private func applyOSC52Policy(from config: TerminalEngineConfiguration?) -> Bool {
        guard let config else { return false }
        let changed = (config.osc52Policy != currentOSC52Policy)
        currentOSC52Policy = config.osc52Policy
        return changed
    }
}
