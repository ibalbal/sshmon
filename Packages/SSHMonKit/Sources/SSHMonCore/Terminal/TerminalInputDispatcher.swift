import Foundation

/// Serializes terminal input writes and resize requests onto a dedicated `.userInteractive`
/// background queue so keystrokes and live window resizes never block the UI main thread on
/// SSH channel window backpressure, QUIC flow control, or peer PTY hot-migration.
///
/// Ordering guarantees:
/// - Input byte writes execute in strict FIFO order. Consecutive pending writes while the
///   worker is busy are coalesced (up to `maxCoalescedWriteBytes`) to minimize framing churn.
/// - Rapid resize bursts coalesce so superseded intermediate dimensions are dropped and the
///   latest `(cols, rows)` always wins.
public final class TerminalInputDispatcher: @unchecked Sendable {
    private enum Operation {
        case write([UInt8])
        case resize(cols: Int, rows: Int)
    }

    public static let defaultMaxCoalescedWriteBytes = 65_536

    private let queue: DispatchQueue
    private let lock = NSLock()
    private let maxCoalescedWriteBytes: Int
    private var writeHandler: (@Sendable ([UInt8]) -> Void)?
    private var resizeHandler: (@Sendable (Int, Int) -> Void)?
    private var operations: [Operation] = []
    private var headIndex = 0
    private var drainScheduled = false
    private var invalidated = false

    public init(
        label: String,
        qos: DispatchQoS = .userInteractive,
        maxCoalescedWriteBytes: Int = defaultMaxCoalescedWriteBytes,
        writeHandler: @escaping @Sendable ([UInt8]) -> Void,
        resizeHandler: @escaping @Sendable (Int, Int) -> Void
    ) {
        self.queue = DispatchQueue(label: label, qos: qos)
        self.maxCoalescedWriteBytes = max(1_024, maxCoalescedWriteBytes)
        self.writeHandler = writeHandler
        self.resizeHandler = resizeHandler
    }

    public var isInvalidated: Bool {
        lock.withLock { invalidated }
    }

    /// Enqueues terminal input bytes in strict FIFO order without blocking the caller.
    /// Returns `false` if the dispatcher has already been invalidated.
    @discardableResult
    public func enqueueWrite(_ bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return !isInvalidated }
        let shouldSchedule: Bool = lock.withLock {
            guard !invalidated else { return false }
            let lastIdx = operations.count - 1
            if lastIdx >= headIndex,
               case .write(var existing) = operations[lastIdx],
               existing.count + bytes.count <= maxCoalescedWriteBytes {
                // Swap out before mutating so `existing` keeps unique ownership (zero CoW copy).
                operations[lastIdx] = .write([])
                existing.append(contentsOf: bytes)
                operations[lastIdx] = .write(existing)
            } else {
                operations.append(.write(bytes))
            }
            if drainScheduled {
                return false
            }
            drainScheduled = true
            return true
        }
        if shouldSchedule {
            scheduleDrain()
        }
        return !isInvalidated
    }

    @discardableResult
    public func enqueueWrite(_ data: Data) -> Bool {
        guard !data.isEmpty else { return !isInvalidated }
        return enqueueWrite(Array(data))
    }

    /// Enqueues a terminal resize, superseding any unstarted earlier resize in the queue.
    /// Returns `false` if dimensions are invalid or the dispatcher has been invalidated.
    @discardableResult
    public func enqueueResize(cols: Int, rows: Int) -> Bool {
        guard cols > 0, rows > 0 else { return false }
        let shouldSchedule: Bool = lock.withLock {
            guard !invalidated else { return false }
            // Drop any superseded queued resize so rapid bursts collapse to the latest geometry.
            if headIndex < operations.count {
                var writeCursor = headIndex
                for readCursor in headIndex..<operations.count {
                    if case .resize = operations[readCursor] {
                        continue
                    }
                    if writeCursor != readCursor {
                        operations[writeCursor] = operations[readCursor]
                    }
                    writeCursor += 1
                }
                if writeCursor < operations.count {
                    operations.removeLast(operations.count - writeCursor)
                }
            }
            operations.append(.resize(cols: cols, rows: rows))
            if drainScheduled {
                return false
            }
            drainScheduled = true
            return true
        }
        if shouldSchedule {
            scheduleDrain()
        }
        return !isInvalidated
    }

    /// Prevents any further queued operations from starting and releases handler closures.
    /// Does NOT wait on an in-flight blocking transport call so teardown never deadlocks
    /// when a transport close is what unblocks the in-flight write.
    public func invalidate() {
        lock.withLock {
            invalidated = true
            operations.removeAll(keepingCapacity: false)
            headIndex = 0
            writeHandler = nil
            resizeHandler = nil
        }
    }

    /// Blocks the caller until all previously scheduled work on the serial I/O queue finishes.
    /// Intended for deterministic unit tests; never call from the I/O queue itself.
    public func waitUntilIdle() {
        queue.sync {}
    }

    private func scheduleDrain() {
        queue.async { [weak self] in
            self?.drainLoop()
        }
    }

    private func drainLoop() {
        while true {
            let next: (op: Operation, write: (@Sendable ([UInt8]) -> Void)?, resize: (@Sendable (Int, Int) -> Void)?)? = lock.withLock {
                if invalidated || headIndex >= operations.count {
                    operations.removeAll(keepingCapacity: !invalidated)
                    headIndex = 0
                    drainScheduled = false
                    return nil
                }
                let op = operations[headIndex]
                operations[headIndex] = .write([])
                headIndex += 1
                if headIndex >= operations.count {
                    operations.removeAll(keepingCapacity: true)
                    headIndex = 0
                } else if headIndex >= 64 && headIndex * 2 >= operations.count {
                    operations.removeFirst(headIndex)
                    headIndex = 0
                }
                return (op, writeHandler, resizeHandler)
            }

            guard let next else { return }
            switch next.op {
            case .write(let bytes):
                if !bytes.isEmpty {
                    next.write?(bytes)
                }
            case .resize(let cols, let rows):
                next.resize?(cols, rows)
            }
        }
    }
}
