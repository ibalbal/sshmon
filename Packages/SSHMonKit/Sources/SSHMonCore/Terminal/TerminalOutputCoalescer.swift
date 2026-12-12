import Foundation

/// Bounded, time-sliced terminal output coalescer shared by macOS and iOS in-process sessions.
///
/// Coalesces raw transport read chunks into contiguous batches delivered onto `deliveryQueue`
/// (typically `DispatchQueue.main`) while yielding back to the runloop after `timeSliceNanoseconds`
/// so high-throughput output floods never starve interactive keyboard or touch input.
///
/// When background producers outpace UI rendering past `highWaterBytes`, `enqueue` exerts clean
/// backpressure on the producer thread until draining frees space or `invalidate()`/`reset()` runs.
public final class TerminalOutputCoalescer: @unchecked Sendable {
    public static let defaultMaxBatchBytes = 262_144
    public static let defaultTimeSliceNanoseconds: UInt64 = 8_000_000
    public static let defaultHighWaterBytes = 2 * 1_024 * 1_024

    private let condition = NSCondition()
    private let deliveryQueue: DispatchQueue
    private let maxBatchBytes: Int
    private let timeSliceNanoseconds: UInt64
    private let highWaterBytes: Int

    private var batchHandler: (@Sendable ([UInt8]) -> Void)?
    private var pendingBytes: [UInt8] = []
    private var readOffset = 0
    private var drainScheduled = false
    private var invalidated = false
    private var deliveringBytes = 0
    private var generation: UInt64 = 0
    private var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    public init(
        maxBatchBytes: Int = defaultMaxBatchBytes,
        timeSliceNanoseconds: UInt64 = defaultTimeSliceNanoseconds,
        highWaterBytes: Int = defaultHighWaterBytes,
        deliveryQueue: DispatchQueue = .main,
        onBatch: (@Sendable ([UInt8]) -> Void)? = nil
    ) {
        self.maxBatchBytes = max(1_024, maxBatchBytes)
        self.timeSliceNanoseconds = timeSliceNanoseconds
        self.highWaterBytes = max(0, highWaterBytes)
        self.deliveryQueue = deliveryQueue
        self.batchHandler = onBatch
    }

    public func setBatchHandler(_ handler: (@Sendable ([UInt8]) -> Void)?) {
        condition.lock()
        batchHandler = handler
        condition.unlock()
    }

    public var pendingByteCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return max(0, pendingBytes.count - readOffset)
    }

    /// Also counts the batch currently being parsed, until its handler returns.
    public var inFlightByteCount: Int {
        condition.withLock { inFlightBytes }
    }

    private var inFlightBytes: Int { pendingBytes.count - readOffset + deliveringBytes }
    private var hasCapacity: Bool { highWaterBytes == 0 || inFlightBytes < highWaterBytes }

    /// Call before requesting the next transport event to stop pulling at the limit.
    public func waitForCapacity() async throws {
        try await waitForCapacity(onSuspend: nil)
    }

    func waitForCapacity(onSuspend: (@Sendable () -> Void)?) async throws {
        let epoch = condition.withLock { generation }
        try await waitForCapacity(epoch: epoch, onSuspend: onSuspend)
    }

    /// The serial transport reader uses this instead of synchronous enqueue.
    /// A large frame is admitted in order, only up to the remaining budget.
    public func enqueueWithBackpressure(_ data: Data) async throws {
        try await enqueueWithBackpressure(data, onSuspend: nil)
    }

    // The internal observer lets tests synchronize on suspension without timers.
    func enqueueWithBackpressure(_ data: Data, onSuspend: (@Sendable () -> Void)?) async throws {
        let epoch = condition.withLock { generation }
        var offset = data.startIndex
        while offset < data.endIndex {
            let (accepted, schedule) = try condition.withLock {
                try checkActive(epoch)
                let remaining = data.endIndex - offset
                let count = highWaterBytes == 0 ? remaining : min(remaining, highWaterBytes - inFlightBytes)
                guard count > 0 else { return (0, false) }
                return (count, appendLocked(data[offset..<(offset + count)]))
            }
            offset += accepted
            if schedule { scheduleDrain() }
            if offset < data.endIndex {
                try await waitForCapacity(epoch: epoch, onSuspend: onSuspend)
            }
        }
    }

    private func checkActive(_ epoch: UInt64) throws {
        guard !invalidated, generation == epoch, !Task.isCancelled else { throw CancellationError() }
    }

    private func waitForCapacity(epoch: UInt64, onSuspend: (@Sendable () -> Void)?) async throws {
        let ready = try condition.withLock {
            try checkActive(epoch)
            return hasCapacity
        }
        guard !ready else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                do {
                    let parked = try condition.withLock {
                        // Recheck under the same lock as cancellation and drain to avoid a missed wakeup.
                        try checkActive(epoch)
                        guard !hasCapacity else { return false }
                        waiters[id] = continuation
                        return true
                    }
                    if parked { onSuspend?() } else { continuation.resume() }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            let waiter = self.condition.withLock { self.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
        try condition.withLock { try checkActive(epoch) }
    }

    /// Appends raw PTY/SSH output bytes from a reader thread and schedules a coalesced drain.
    public func enqueue(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        condition.lock()
        if highWaterBytes > 0 && !Thread.isMainThread {
            while !invalidated && (pendingBytes.count - readOffset) >= highWaterBytes {
                condition.wait()
            }
        }
        guard !invalidated else {
            condition.unlock()
            return
        }
        let shouldSchedule = appendLocked(bytes)
        condition.unlock()

        if shouldSchedule { scheduleDrain() }
    }

    private func appendLocked(_ bytes: some Collection<UInt8>) -> Bool {
        if readOffset > 0 && readOffset >= pendingBytes.count {
            pendingBytes.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 && readOffset * 2 >= pendingBytes.count {
            pendingBytes.removeFirst(readOffset)
            readOffset = 0
        }
        pendingBytes.append(contentsOf: bytes)
        guard !drainScheduled else { return false }
        drainScheduled = true
        return true
    }

    public func enqueue(_ data: Data) {
        guard !data.isEmpty else { return }
        enqueue(Array(data))
    }

    /// Drains all currently queued output synchronously on the caller's thread (must be called
    /// on `deliveryQueue`, e.g. `@MainActor`, right before emitting a terminal closed/exited banner).
    public func flushSynchronously() {
        drainLoop(respectTimeSlice: false)
    }

    /// Drops buffered bytes and re-arms the coalescer for reuse (e.g. on session reconnect).
    public func reset() {
        clear(invalidating: false)
    }

    /// Permanently tears down the coalescer, releases its batch handler, and unblocks any
    /// backpressured reader thread immediately.
    public func invalidate() {
        clear(invalidating: true)
    }

    private func clear(invalidating: Bool) {
        condition.lock()
        invalidated = invalidating
        generation &+= 1
        let cancelled = waiters.values
        waiters.removeAll()
        pendingBytes.removeAll(keepingCapacity: false)
        readOffset = 0
        drainScheduled = false
        if invalidating { batchHandler = nil }
        condition.broadcast()
        condition.unlock()
        for waiter in cancelled { waiter.resume(throwing: CancellationError()) }
    }

    private func scheduleDrain() {
        deliveryQueue.async { [weak self] in
            self?.drainLoop(respectTimeSlice: true)
        }
    }

    private func drainLoop(respectTimeSlice: Bool) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        while true {
            condition.lock()
            if invalidated {
                pendingBytes.removeAll(keepingCapacity: false)
                readOffset = 0
                drainScheduled = false
                condition.broadcast()
                condition.unlock()
                return
            }

            let available = pendingBytes.count - readOffset
            guard available > 0 else {
                pendingBytes.removeAll(keepingCapacity: true)
                readOffset = 0
                drainScheduled = false
                condition.broadcast()
                condition.unlock()
                return
            }

            let take = min(available, maxBatchBytes)
            let batch = Array(pendingBytes[readOffset..<(readOffset + take)])
            deliveringBytes += take
            readOffset += take
            if readOffset >= pendingBytes.count {
                pendingBytes.removeAll(keepingCapacity: true)
                readOffset = 0
            }
            let remaining = pendingBytes.count - readOffset
            if highWaterBytes == 0 || remaining < highWaterBytes {
                condition.broadcast()
            }
            let handler = batchHandler
            condition.unlock()

            handler?(batch)

            condition.lock()
            deliveringBytes -= take
            if hasCapacity && !waiters.isEmpty {
                let ready = waiters.values
                waiters.removeAll()
                condition.unlock()
                for waiter in ready { waiter.resume() }
            } else {
                condition.unlock()
            }

            if respectTimeSlice && timeSliceNanoseconds > 0 {
                let elapsed = DispatchTime.now().uptimeNanoseconds &- startNs
                if elapsed >= timeSliceNanoseconds {
                    condition.lock()
                    let hasMore = !invalidated && (pendingBytes.count - readOffset) > 0
                    if !hasMore {
                        drainScheduled = false
                    }
                    condition.unlock()
                    if hasMore {
                        scheduleDrain()
                    }
                    return
                }
            }
        }
    }
}
