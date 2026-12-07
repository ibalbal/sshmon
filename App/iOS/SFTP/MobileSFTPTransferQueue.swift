import Foundation
import Observation
import os

public enum MobileSFTPTransferDirection: String, Sendable, Equatable { case upload, download }

public enum MobileSFTPTransferState: Sendable, Equatable {
    case queued, running, completed, failed(String), cancelled
}

public struct MobileSFTPTransferItem: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let direction: MobileSFTPTransferDirection
    public let fileName: String
    public let remotePath: String
    public var bytesTransferred: UInt64
    public var totalBytes: UInt64?
    public var state: MobileSFTPTransferState
    public let createdAt: Date
    public var finishedAt: Date?

    public init(
        id: UUID = UUID(), direction: MobileSFTPTransferDirection, fileName: String, remotePath: String,
        bytesTransferred: UInt64 = 0, totalBytes: UInt64? = nil, state: MobileSFTPTransferState = .queued,
        createdAt: Date = Date(), finishedAt: Date? = nil
    ) {
        self.id = id; self.direction = direction; self.fileName = fileName; self.remotePath = remotePath
        self.bytesTransferred = bytesTransferred; self.totalBytes = totalBytes
        self.state = state; self.createdAt = createdAt; self.finishedAt = finishedAt
    }

    public var fraction: Double {
        if case .completed = state { return 1.0 }
        guard let totalBytes, totalBytes > 0 else { return 0 }
        return min(1.0, max(0, Double(bytesTransferred) / Double(totalBytes)))
    }

    public var isActive: Bool { state == .queued || state == .running }

    public var isRetryable: Bool {
        if case .failed = state { return true }
        return state == .cancelled
    }

    public var failureMessage: String? {
        if case .failed(let msg) = state { return msg }
        return nil
    }
}

/// Lock-guarded box so cancelling one transfer immediately shuts down ONLY its own `MobileSFTPFDClient`.
public final class MobileSFTPCancellableClientBox: Sendable {
    private struct BoxState: Sendable {
        var client: MobileSFTPFDClient?
        var cancelled: Bool = false
    }

    private let state = OSAllocatedUnfairLock(initialState: BoxState())

    public init() {}

    public func attach(_ client: MobileSFTPFDClient) -> Bool {
        let shouldClose = state.withLock { box -> Bool in
            if box.cancelled { return true }
            box.client = client
            return false
        }
        if shouldClose { client.close(); return false }
        return true
    }

    public func cancelAndClose() {
        let existing = state.withLock { box -> MobileSFTPFDClient? in
            box.cancelled = true
            defer { box.client = nil }
            return box.client
        }
        existing?.close()
    }

    public func clear() { state.withLock { $0.client = nil } }
}

/// Bounded 2-way FIFO concurrent SFTP transfer scheduler for iOS (Master Plan Section 5.5 #6).
/// Enqueueing never blocks the upload button or cancels sibling transfers; cancelling one item
/// tears down only that item's task/socket and promotes the next FIFO item when the slot unwinds.
@MainActor
@Observable
public final class MobileSFTPTransferQueue {
    public typealias ProgressReporter = @Sendable (UInt64, UInt64?) -> Void
    public typealias TransferOperation = @Sendable (@escaping ProgressReporter) async throws -> Void
    public typealias CompletionHook = @MainActor () -> Void

    private struct StoredJob {
        let operation: TransferOperation
        let onCompleted: CompletionHook?
    }

    public let maxConcurrent: Int
    public private(set) var items: [MobileSFTPTransferItem] = []

    @ObservationIgnored private var pendingOrder: [UUID] = []
    @ObservationIgnored private var jobs: [UUID: StoredJob] = [:]
    @ObservationIgnored private var runningTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var activeRunTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var inFlightSlotTokens: Set<UUID> = []
    @ObservationIgnored private var inFlightCountsByID: [UUID: Int] = [:]

    public init(maxConcurrent: Int = 2) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    public var runningCount: Int { items.reduce(0) { $0 + ($1.state == .running ? 1 : 0) } }
    public var queuedCount: Int { items.reduce(0) { $0 + ($1.state == .queued ? 1 : 0) } }
    public var activeCount: Int { runningCount + queuedCount }
    public var completedCount: Int { items.reduce(0) { $0 + ($1.state == .completed ? 1 : 0) } }
    public var inFlightCount: Int { inFlightSlotTokens.count }
    public var isIdle: Bool { inFlightSlotTokens.isEmpty && pendingOrder.isEmpty }
    var retainedJobCount: Int { jobs.count }

    @discardableResult
    public func enqueue(
        id: UUID = UUID(),
        direction: MobileSFTPTransferDirection,
        fileName: String,
        remotePath: String,
        totalBytes: UInt64? = nil,
        onCompleted: CompletionHook? = nil,
        operation: @escaping TransferOperation
    ) -> UUID {
        let item = MobileSFTPTransferItem(
            id: id, direction: direction, fileName: fileName, remotePath: remotePath,
            totalBytes: totalBytes, state: .queued
        )
        items.append(item)
        jobs[id] = StoredJob(operation: operation, onCompleted: onCompleted)
        pendingOrder.append(id)
        drainQueue()
        return id
    }

    public func item(for id: UUID) -> MobileSFTPTransferItem? { items.first(where: { $0.id == id }) }

    public func cancel(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        switch items[idx].state {
        case .queued:
            pendingOrder.removeAll { $0 == id }
            items[idx].state = .cancelled
            items[idx].finishedAt = Date()
        case .running:
            items[idx].state = .cancelled
            items[idx].finishedAt = Date()
            activeRunTokens.removeValue(forKey: id)
            runningTasks.removeValue(forKey: id)?.cancel()
        case .completed, .failed, .cancelled:
            break
        }
    }

    public func cancelAll(clearJobs: Bool = false) {
        let now = Date()
        pendingOrder.removeAll()
        for idx in items.indices where items[idx].isActive {
            items[idx].state = .cancelled
            items[idx].finishedAt = now
        }
        activeRunTokens.removeAll()
        if clearJobs { jobs.removeAll() }
        let tasks = Array(runningTasks.values)
        runningTasks.removeAll()
        tasks.forEach { $0.cancel() }
    }

    @discardableResult
    public func retry(id: UUID) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }),
              items[idx].isRetryable,
              jobs[id] != nil else { return false }
        items[idx].bytesTransferred = 0
        items[idx].state = .queued
        items[idx].finishedAt = nil
        if !pendingOrder.contains(id) { pendingOrder.append(id) }
        drainQueue()
        return true
    }

    public func clearCompleted() {
        let doneIDs = Set(items.compactMap { $0.state == .completed ? $0.id : nil })
        guard !doneIDs.isEmpty else { return }
        items.removeAll { doneIDs.contains($0.id) }
        pendingOrder.removeAll { doneIDs.contains($0) }
        doneIDs.forEach { jobs.removeValue(forKey: $0) }
    }

    public func remove(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }), !items[idx].isActive else { return }
        items.remove(at: idx)
        pendingOrder.removeAll { $0 == id }
        jobs.removeValue(forKey: id)
    }

    private func drainQueue() {
        var cursor = 0
        while inFlightSlotTokens.count < maxConcurrent, cursor < pendingOrder.count {
            let nextID = pendingOrder[cursor]
            guard let idx = items.firstIndex(where: { $0.id == nextID }),
                  items[idx].state == .queued, let job = jobs[nextID] else {
                pendingOrder.remove(at: cursor); continue
            }
            if (inFlightCountsByID[nextID] ?? 0) > 0 { cursor += 1; continue }
            pendingOrder.remove(at: cursor)
            start(id: nextID, index: idx, job: job)
        }
    }

    private func start(id: UUID, index: Int, job: StoredJob) {
        let runToken = UUID()
        items[index].state = .running
        items[index].finishedAt = nil
        activeRunTokens[id] = runToken
        inFlightSlotTokens.insert(runToken)
        inFlightCountsByID[id, default: 0] += 1

        let reportProgress: ProgressReporter = { [weak self] done, total in
            Task { @MainActor [weak self] in
                self?.applyProgress(id: id, runToken: runToken, done: done, total: total)
            }
        }
        runningTasks[id] = Task { @MainActor [weak self] in
            let outcome: Result<Void, any Error>
            do {
                try await Self.runOffMainActor(job.operation, progress: reportProgress)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            self?.finishRun(id: id, runToken: runToken, outcome: outcome, onCompleted: job.onCompleted)
        }
    }

    private nonisolated static func runOffMainActor(
        _ operation: @escaping TransferOperation,
        progress: @escaping ProgressReporter
    ) async throws {
        try await operation(progress)
    }

    private func applyProgress(id: UUID, runToken: UUID, done: UInt64, total: UInt64?) {
        guard activeRunTokens[id] == runToken,
              let idx = items.firstIndex(where: { $0.id == id }),
              items[idx].state == .running else { return }
        if items[idx].bytesTransferred != done { items[idx].bytesTransferred = done }
        if let total, items[idx].totalBytes != total { items[idx].totalBytes = total }
    }

    private func finishRun(
        id: UUID,
        runToken: UUID,
        outcome: Result<Void, any Error>,
        onCompleted: CompletionHook?
    ) {
        inFlightSlotTokens.remove(runToken)
        if let activeForID = inFlightCountsByID[id] {
            if activeForID <= 1 { inFlightCountsByID.removeValue(forKey: id) }
            else { inFlightCountsByID[id] = activeForID - 1 }
        }
        defer { drainQueue() }
        guard activeRunTokens[id] == runToken else { return }
        activeRunTokens.removeValue(forKey: id)
        runningTasks.removeValue(forKey: id)
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].finishedAt = Date()

        switch outcome {
        case .success:
            if let total = items[idx].totalBytes {
                items[idx].bytesTransferred = max(items[idx].bytesTransferred, total)
            }
            items[idx].state = .completed
            jobs.removeValue(forKey: id)
            onCompleted?()
        case .failure(let error):
            items[idx].state = (error is CancellationError || Task.isCancelled)
                ? .cancelled
                : .failed(error.localizedDescription)
        }
    }
}
