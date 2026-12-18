import Foundation
import os

/// Cancellation detaches only this caller. Other clients (including detach) still
/// observe the shared result. Finish may precede installation of the continuation.
final class CheckpointSaveWaiter: Sendable {
    private struct State: Sendable {
        var done = false
        var continuation: CheckedContinuation<Void, Never>?
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    func finish() {
        let continuation = lock.withLock { state in
            state.done = true
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume()
    }

    func wait() async {
        await withTaskCancellationHandler {
            await waitForSettlement()
        } onCancel: { self.finish() }
    }

    func waitForSettlement() async {
        await withCheckedContinuation { continuation in
            let done = lock.withLock { state in
                if !state.done { state.continuation = continuation }
                return state.done
            }
            if done { continuation.resume() }
        }
    }
}

/// An inbox entry has no snapshot yet. Once taken by the parser, only the
/// parser mutates the batch. The MainActor receives a frozen waiter list.
final class CheckpointSaveBatch: @unchecked Sendable {
    let permit: AirTTYCheckpointSavePermit
    var version: UInt64 = 0
    var waiters: [CheckpointSaveWaiter]
    var publishing = false
    var joined: [[CheckpointSaveWaiter]] = []

    func takeWaiters() -> [CheckpointSaveWaiter] {
        defer { waiters = []; joined = [] }
        if joined.isEmpty { return waiters }
        return waiters + joined.joined()
    }

    init(_ permit: AirTTYCheckpointSavePermit, waiter: CheckpointSaveWaiter? = nil) {
        self.permit = permit
        self.waiters = waiter.map { [$0] } ?? []
    }

    func finish() {
        for waiter in waiters { waiter.finish() }
        waiters.removeAll()
    }
}

final class CheckpointSaveQueue: @unchecked Sendable {
    struct Inbox: Sendable {
        var version: UInt64 = 0
        var pending: CheckpointSaveBatch?
    }
    let inbox = OSAllocatedUnfairLock(initialState: Inbox())
    // Parser-confined. Keep the slot until the MainActor acknowledges publication.
    var active: [CheckpointSaveBatch] = []

    #if DEBUG
    enum Work: String, Sendable { case capture, snapshot, submission, pending, publication }
    let beforeStore = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)
    let didStore = OSAllocatedUnfairLock<(@Sendable (TerminalCheckpointCommitOutcome) -> Void)?>(initialState: nil)
    let observer = OSAllocatedUnfairLock<(@Sendable (Work, Int) -> Void)?>(initialState: nil)
    func count(_ work: Work, _ change: Int) { observer.withLock { $0 }?(work, change) }
    #endif

    func withdraw() -> [CheckpointSaveWaiter] {
        let queued = inbox.withLock { value in
            defer { value.pending = nil }
            return value.pending
        }
        var waiters = queued?.waiters ?? []
        for batch in active where !batch.publishing {
            waiters.append(contentsOf: batch.takeWaiters())
        }
        return waiters
    }

    func invalidate() { for waiter in withdraw() { waiter.finish() } }

    deinit { invalidate() }
}

extension TerminalSessionCheckpointController {
    var dirtySequence: UInt64 { saves.inbox.withLock { $0.version } }

    var currentBinding: CheckpointBinding? {
        let coordinator = checkpoints.coordinator
        return coordinator.lock.withLock { coordinator.controllers[controllerID]?.binding }
    }

    /// The inbox IS the single uncaptured batch. New mutations advance its version
    /// on the parser queue. A burst schedules only the first drain.
    func enqueueExplicitSave(driver: TerminalSessionParserDriver) -> CheckpointSaveWaiter {
        let waiter = CheckpointSaveWaiter()
        let authority = checkpoints.authority
        let (schedule, discarded) = saves.inbox.withLock { inbox -> (Bool, CheckpointSaveBatch?) in
            guard let binding = currentBinding else { waiter.finish(); return (false, nil) }
            if let queued = inbox.pending, authority.join(queued.permit, binding: binding,
                snapshot: queued.version, requested: inbox.version, registerWaiter: {
                    queued.waiters.append(waiter)
                }) { return (false, nil) }
            guard let permit = authority.issueSave(binding) else { waiter.finish(); return (false, nil) }
            let discarded = inbox.pending
            let next = CheckpointSaveBatch(permit, waiter: waiter)
            next.version = inbox.version
            inbox.pending = next
            #if DEBUG
            if discarded == nil { saves.count(.pending, 1) }
            #endif
            return (discarded == nil, discarded)
        }
        discarded?.finish()
        if schedule {
            parserQueue.async { [weak self, weak driver] in
                guard let self, let driver else { return }
                self.drainInbox(driver)
            }
        }
        return waiter
    }

    func discardInvalidPending() {
        let discarded = saves.inbox.withLock { inbox -> CheckpointSaveBatch? in
            guard let pending = inbox.pending, !checkpoints.authority.isCurrent(pending.permit) else { return nil }
            inbox.pending = nil
            return pending
        }
        discarded?.finish()
    }

    func drainInbox(_ driver: TerminalSessionParserDriver) {
        let authority = checkpoints.authority
        let request = saves.inbox.withLock { inbox -> CheckpointSaveBatch? in
            guard let request = inbox.pending else { return nil }
            let grant = request.permit.grant
            if authority.isCurrent(request.permit) {
                for batch in saves.active where !batch.publishing {
                    if authority.join(batch.permit, binding: grant.binding,
                                      snapshot: batch.version, requested: inbox.version, registerWaiter: {
                        batch.joined.append(request.waiters)
                        inbox.pending = nil
                    }) {
                        #if DEBUG
                        saves.count(.pending, -1)
                        #endif
                        return nil
                    }
                }
                if saves.active.count == 2 && reserveNewest(request, version: inbox.version) {
                    return nil
                }
            }
            inbox.pending = nil
            #if DEBUG
            saves.count(.pending, -1)
            #endif
            return request
        }
        guard let request else { return }
        if saves.active.count < 2 {
            capture(request, driver: driver)
        } else {
            request.finish()
        }
    }

    /// A successful marker switch advances the physical slot even for a same-key
    /// save. Retire superseded uncommitted grants under F0's lock, so that an
    /// older slow write cannot invalidate the newest reserved version. Never
    /// reissue a permit to recover from a stale operation.
    private func reserveNewest(_ batch: CheckpointSaveBatch, version: UInt64) -> Bool {
        let grant = batch.permit.grant
        return checkpoints.authority.join(batch.permit, binding: grant.binding,
                                          snapshot: batch.version, requested: version) {
            for older in saves.active {
                let prior = older.permit.grant
                if prior.binding == grant.binding && prior.order < grant.order {
                    prior.consumed = true
                }
            }
        }
    }

    func capture(_ batch: CheckpointSaveBatch, driver: TerminalSessionParserDriver) {
        guard let context = checkpointing,
              checkpoints.authority.isCurrent(batch.permit) else { batch.finish(); return }
        batch.version = dirtySequence
        markCapturedClean()
        saves.active.append(batch)
        #if DEBUG
        saves.count(.capture, 1)
        #endif
        let snapshot = captureCheckpoint(inputs: driver.currentCaptureInputs(), context: context,
                                         target: batch.permit.grant.binding.identity.host)
        #if DEBUG
        saves.count(.capture, -1)
        #endif
        guard let checkpoint = snapshot else {
            let valid = checkpoints.authority.isCurrent(batch.permit)
            settle(batch, outcome: valid ? .failed(.encoding) : .stale, driver: driver)
            return
        }
        guard reserveNewest(batch, version: dirtySequence) else { settle(batch, outcome: .stale, driver: driver); return }
        let store = checkpoints
        let hook = afterCommitBeforeSettleLock.withLock { $0 }
        #if DEBUG
        saves.count(.snapshot, 1)
        saves.count(.submission, 1)
        #endif
        Task.detached(priority: .userInitiated) { [weak self, weak driver] in
            #if DEBUG
            if let pause = self?.saves.beforeStore.withLock({ $0 }) { await pause() }
            #endif
            let outcome: TerminalCheckpointCommitOutcome
            do {
                try await store.save(checkpoint, using: batch.permit)
                outcome = .committed(savedAt: checkpoint.savedAt)
            } catch TerminalCheckpointStoreError.staleWrite { outcome = .stale }
            catch TerminalCheckpointStoreError.capacityExceeded { outcome = .failed(.capacityExceeded) }
            catch TerminalCheckpointStoreError.invalidCheckpoint { outcome = .failed(.encoding) }
            catch { outcome = .failed(.io) }
            #if DEBUG
            self?.saves.didStore.withLock { $0 }?(outcome)
            #endif
            if let hook { await hook() }
            #if DEBUG
            self?.saves.count(.submission, -1)
            self?.saves.count(.snapshot, -1)
            #endif
            self?.parserQueue.async { [weak self, weak driver] in
                guard let self, let driver else { return }
                self.settle(batch, outcome: outcome, driver: driver)
            }
        }
    }

    private func settle(_ batch: CheckpointSaveBatch, outcome: TerminalCheckpointCommitOutcome,
                        driver: TerminalSessionParserDriver) {
        batch.publishing = true
        _ = applyOutcome(outcome, permit: batch.permit, into: &driver.state)
        let waiters = batch.takeWaiters()
        #if DEBUG
        saves.count(.publication, 1)
        #endif
        driver.flushImmediately { [weak self, weak driver] _ in
            #if DEBUG
            self?.saves.count(.publication, -1)
            #endif
            self?.parserQueue.async { [weak self, weak driver] in
                guard let self, let driver else { return }
                self.saves.active.removeAll { $0 === batch }
                self.drainInbox(driver)
                if self.periodicDue && self.saves.active.isEmpty {
                    self.runPeriodicCapture(driver: driver)
                }
            }
            for waiter in waiters { waiter.finish() }
        }
    }
}
