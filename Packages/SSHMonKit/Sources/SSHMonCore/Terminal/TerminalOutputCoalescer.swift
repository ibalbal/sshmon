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
        if readOffset > 0 && readOffset >= pendingBytes.count {
            pendingBytes.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 && readOffset * 2 >= pendingBytes.count {
            pendingBytes.removeFirst(readOffset)
            readOffset = 0
        }
        pendingBytes.append(contentsOf: bytes)
        let shouldSchedule = !drainScheduled
        if shouldSchedule {
            drainScheduled = true
        }
        condition.unlock()

        if shouldSchedule {
            scheduleDrain()
        }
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
        condition.lock()
        pendingBytes.removeAll(keepingCapacity: false)
        readOffset = 0
        drainScheduled = false
        invalidated = false
        condition.broadcast()
        condition.unlock()
    }

    /// Permanently tears down the coalescer, releases its batch handler, and unblocks any
    /// backpressured reader thread immediately.
    public func invalidate() {
        condition.lock()
        invalidated = true
        pendingBytes.removeAll(keepingCapacity: false)
        readOffset = 0
        drainScheduled = false
        batchHandler = nil
        condition.broadcast()
        condition.unlock()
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
