import Foundation
import os

/// Bounded, time-sliced terminal output coalescer shared by macOS and iOS sessions.
/// Supports legacy raw byte batches and ordered structured `AirTTYTerminalOutput`
/// segments with bounded synchronous/async barriers on `deliveryQueue`.
public final class TerminalOutputCoalescer: @unchecked Sendable {
    public static let defaultMaxBatchBytes = 262_144
    public static let defaultTimeSliceNanoseconds: UInt64 = 8_000_000
    public static let defaultHighWaterBytes = 2 * 1_024 * 1_024
    public static let defaultMaxPendingBarriers = 64

    private typealias AsyncSegmentBatchHandler =
        @Sendable ([AirTTYTerminalOutput], @escaping @Sendable () -> Void) -> Void
    private enum AsyncBatchState { case insideHandler, finishedSync, pendingAsync, finishedAsync }

    private enum DrainStep {
        case none(drained: [CheckedContinuation<Void, Never>])
        case raw([UInt8], epoch: UInt64, handler: (@Sendable ([UInt8]) -> Void)?)
        case segments([AirTTYTerminalOutput], Int, epoch: UInt64, handler: (@Sendable ([AirTTYTerminalOutput]) -> Void)?)
        case asyncSegments([AirTTYTerminalOutput], Int, epoch: UInt64, handler: AsyncSegmentBatchHandler)
        case barrier(costBytes: Int, epoch: UInt64, action: @Sendable () -> Void)
    }

    private let condition = NSCondition()
    private let deliveryQueue: DispatchQueue
    private let maxBatchBytes: Int
    private let timeSliceNanoseconds: UInt64
    private let highWaterBytes: Int
    private let maxPendingBarriers: Int

    private var batchHandler: (@Sendable ([UInt8]) -> Void)?
    private var segmentBatchHandler: (@Sendable ([AirTTYTerminalOutput]) -> Void)?
    private var asyncSegmentBatchHandler: AsyncSegmentBatchHandler?
    private var pendingBytes: [UInt8] = []
    private var readOffset = 0
    private var segmentQueue = TerminalOutputSegmentQueue()
    private var drainScheduled = false
    private var awaitingAsyncBatchCompletion = false
    private var invalidated = false
    private var deliveringBytes = 0
    private var deliveringBarriers = 0
    private var activeDeliveryCount = 0
    private var generation: UInt64 = 0
    private var waiters: [UUID: (bytes: Int, continuation: CheckedContinuation<Void, any Error>)] = [:]
    private var drainWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    public init(
        maxBatchBytes: Int = defaultMaxBatchBytes,
        timeSliceNanoseconds: UInt64 = defaultTimeSliceNanoseconds,
        highWaterBytes: Int = defaultHighWaterBytes,
        maxPendingBarriers: Int = defaultMaxPendingBarriers,
        deliveryQueue: DispatchQueue = .main,
        onBatch: (@Sendable ([UInt8]) -> Void)? = nil
    ) {
        self.maxBatchBytes = max(1_024, maxBatchBytes)
        self.timeSliceNanoseconds = timeSliceNanoseconds
        self.highWaterBytes = max(0, highWaterBytes)
        self.maxPendingBarriers = max(0, maxPendingBarriers)
        self.deliveryQueue = deliveryQueue
        self.batchHandler = onBatch
    }

    public func setBatchHandler(_ handler: (@Sendable ([UInt8]) -> Void)?) { condition.withLock { batchHandler = handler } }
    public func setSegmentBatchHandler(_ handler: (@Sendable ([AirTTYTerminalOutput]) -> Void)?) { condition.withLock { segmentBatchHandler = handler } }
    public func setAsyncSegmentBatchHandler(
        _ handler: (@Sendable ([AirTTYTerminalOutput], @escaping @Sendable () -> Void) -> Void)?
    ) {
        condition.withLock { asyncSegmentBatchHandler = handler }
    }

    public var pendingByteCount: Int { condition.withLock { pendingByteCountLocked } }
    /// Also counts the batch currently being parsed, until its handler or async completion returns.
    public var inFlightByteCount: Int { condition.withLock { inFlightBytes } }
    /// Counts both queued and currently executing barriers.
    public var inFlightBarrierCount: Int { condition.withLock { inFlightBarriers } }

    private var pendingByteCountLocked: Int {
        max(0, pendingBytes.count - readOffset) + segmentQueue.pendingSegmentBytes + segmentQueue.pendingBarrierBytes
    }
    private var inFlightBytes: Int { pendingByteCountLocked + deliveringBytes }
    private var inFlightBarriers: Int { segmentQueue.pendingBarrierCount + deliveringBarriers }
    private var hasCapacity: Bool { hasCapacity(for: 1) }
    private func hasCapacity(for bytes: Int) -> Bool {
        (highWaterBytes == 0 || highWaterBytes - inFlightBytes >= max(1, bytes))
            && (maxPendingBarriers == 0 || inFlightBarriers < maxPendingBarriers)
    }
    private var hasPendingWorkLocked: Bool { (pendingBytes.count - readOffset) > 0 || !segmentQueue.isEmpty }
    private var isDrainedLocked: Bool { !hasPendingWorkLocked && !awaitingAsyncBatchCompletion && activeDeliveryCount == 0 }

    /// Call before requesting the next transport event to stop pulling at the limit.
    public func waitForCapacity() async throws { try await waitForCapacity(onSuspend: nil) }
    func waitForCapacity(onSuspend: (@Sendable () -> Void)?) async throws {
        let epoch = condition.withLock { generation }
        try await waitForCapacity(epoch: epoch, onSuspend: onSuspend)
    }

    /// Suspends without polling until all queued bytes, segments, async batches, and barriers finish draining.
    func waitUntilDrained() async {
        let (epoch, alreadyDone) = condition.withLock { (generation, invalidated || isDrainedLocked) }
        guard !alreadyDone else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = condition.withLock {
                    if invalidated || generation != epoch || isDrainedLocked || Task.isCancelled { return true }
                    drainWaiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = self.condition.withLock { self.drainWaiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }

    /// The serial transport reader uses this instead of synchronous enqueue.
    public func enqueueWithBackpressure(_ data: Data) async throws { try await enqueueWithBackpressure(data, onSuspend: nil) }
    func enqueueWithBackpressure(_ data: Data, onSuspend: (@Sendable () -> Void)?) async throws {
        let epoch = condition.withLock { generation }
        var offset = data.startIndex
        while offset < data.endIndex {
            let (accepted, schedule) = try condition.withLock {
                try checkActive(epoch)
                guard hasCapacity else { return (0, false) }
                let remaining = data.endIndex - offset
                let count = highWaterBytes == 0 ? remaining : min(remaining, highWaterBytes - inFlightBytes)
                guard count > 0 else { return (0, false) }
                return (count, appendLocked(data[offset..<(offset + count)]))
            }
            offset += accepted
            if schedule { scheduleDrain() }
            if offset < data.endIndex { try await waitForCapacity(epoch: epoch, onSuspend: onSuspend) }
        }
    }

    /// Admits a structured output segment preserving kind, generation, and stream offsets.
    public func enqueueSegmentWithBackpressure(_ segment: AirTTYTerminalOutput) async throws {
        try await enqueueSegmentWithBackpressure(segment, onSuspend: nil)
    }
    func enqueueSegmentWithBackpressure(_ segment: AirTTYTerminalOutput, onSuspend: (@Sendable () -> Void)?) async throws {
        let epoch = condition.withLock { generation }
        let totalBytes = segment.bytes.count
        let validOffsets = TerminalOutputSegmentQueue.hasValidOffsetSpan(segment)

        if totalBytes == 0 {
            while true {
                let (admitted, schedule) = try condition.withLock {
                    try checkActive(epoch)
                    guard hasCapacity else { return (false, false) }
                    return (true, appendSegmentLocked(segment, validOffsetSpan: validOffsets))
                }
                if schedule { scheduleDrain() }
                if admitted { return }
                try await waitForCapacity(epoch: epoch, onSuspend: onSuspend)
            }
        }

        var consumed = 0
        let baseIndex = segment.bytes.startIndex
        while consumed < totalBytes {
            let (accepted, schedule) = try condition.withLock {
                try checkActive(epoch)
                guard hasCapacity else { return (0, false) }
                let remaining = totalBytes - consumed
                let count = (!validOffsets || highWaterBytes == 0) ? remaining : min(remaining, highWaterBytes - inFlightBytes)
                guard count > 0 else { return (0, false) }
                let chunk = TerminalOutputSegmentQueue.sliceSegment(segment, baseIndex: baseIndex, consumed: consumed, count: count)
                return (count, appendSegmentLocked(chunk, validOffsetSpan: validOffsets))
            }
            consumed += accepted
            if schedule { scheduleDrain() }
            if consumed < totalBytes { try await waitForCapacity(epoch: epoch, onSuspend: onSuspend) }
        }
    }

    /// Admits an ordered barrier subject to byte and pending-barrier backpressure.
    public func enqueueBarrierWithBackpressure(costBytes: Int = 0, _ action: @escaping @Sendable () -> Void) async throws {
        try await enqueueBarrierWithBackpressure(costBytes: costBytes, onSuspend: nil, action)
    }
    func enqueueBarrierWithBackpressure(
        costBytes: Int = 0,
        onSuspend: (@Sendable () -> Void)?,
        _ action: @escaping @Sendable () -> Void
    ) async throws {
        let cost = max(0, costBytes)
        // A barrier is indivisible. Never park a producer for capacity that cannot exist.
        guard highWaterBytes == 0 || cost <= highWaterBytes else {
            throw AirTTYConnectionHTTP.protocolError("Terminal barrier exceeds the L3 byte budget")
        }
        let epoch = condition.withLock { generation }
        while true {
            let (admitted, schedule) = try condition.withLock {
                try checkActive(epoch)
                guard hasCapacity(for: cost) else { return (false, false) }
                return (true, appendBarrierLocked(costBytes: cost, action: action))
            }
            if schedule { scheduleDrain() }
            if admitted { return }
            try await waitForCapacity(epoch: epoch, bytes: cost, onSuspend: onSuspend)
        }
    }

    /// Enqueues an ordered barrier executed synchronously on `deliveryQueue` strictly after
    /// all preceding segments have been completely processed.
    public func enqueueBarrier(_ action: @escaping @Sendable () -> Void) {
        let shouldSchedule: Bool = condition.withLock {
            guard !invalidated else { return false }
            return appendBarrierLocked(costBytes: 0, action: action)
        }
        if shouldSchedule { scheduleDrain() }
    }

    private func checkActive(_ epoch: UInt64) throws {
        guard !invalidated, generation == epoch, !Task.isCancelled else { throw CancellationError() }
    }

    private func waitForCapacity(epoch: UInt64, bytes: Int = 1, onSuspend: (@Sendable () -> Void)?) async throws {
        let ready = try condition.withLock { try checkActive(epoch); return hasCapacity(for: bytes) }
        guard !ready else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                do {
                    let parked = try condition.withLock {
                        try checkActive(epoch)
                        guard !hasCapacity(for: bytes) else { return false }
                        waiters[id] = (bytes, continuation)
                        return true
                    }
                    if parked { onSuspend?() } else { continuation.resume() }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            let waiter = self.condition.withLock { self.waiters.removeValue(forKey: id) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
        try condition.withLock { try checkActive(epoch) }
    }

    /// Appends raw PTY/SSH output bytes from a reader thread and schedules a coalesced drain.
    public func enqueue(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        condition.lock()
        if highWaterBytes > 0 && !Thread.isMainThread {
            while !invalidated && pendingByteCountLocked >= highWaterBytes { condition.wait() }
        }
        guard !invalidated else { condition.unlock(); return }
        let shouldSchedule = appendLocked(bytes)
        condition.unlock()
        if shouldSchedule { scheduleDrain() }
    }

    public func enqueue(_ data: Data) {
        guard !data.isEmpty else { return }
        enqueue(Array(data))
    }

    private func appendLocked(_ bytes: some Collection<UInt8>) -> Bool {
        if readOffset > 0 && readOffset >= pendingBytes.count {
            pendingBytes.removeAll(keepingCapacity: true); readOffset = 0
        } else if readOffset >= 65_536 && readOffset * 2 >= pendingBytes.count {
            pendingBytes.removeFirst(readOffset); readOffset = 0
        }
        pendingBytes.append(contentsOf: bytes)
        return armDrainLocked()
    }

    private func appendSegmentLocked(_ segment: AirTTYTerminalOutput, validOffsetSpan: Bool) -> Bool {
        segmentQueue.appendSegment(segment, validOffsetSpan: validOffsetSpan)
        return armDrainLocked()
    }

    private func appendBarrierLocked(costBytes: Int, action: @escaping @Sendable () -> Void) -> Bool {
        segmentQueue.appendBarrier(costBytes: costBytes, action: action)
        return armDrainLocked()
    }

    private func armDrainLocked() -> Bool {
        guard !drainScheduled else { return false }
        drainScheduled = true
        return true
    }

    /// Drains all currently queued output and barriers synchronously on `deliveryQueue`.
    public func flushSynchronously() { drainLoop(respectTimeSlice: false) }
    /// Drops buffered bytes, segments, and barriers and re-arms the coalescer for reuse.
    public func reset() { clear(invalidating: false) }
    /// Permanently tears down the coalescer, releases handlers, and unblocks waiting producers.
    public func invalidate() { clear(invalidating: true) }

    private func clearBuffersLocked(keepingCapacity: Bool) {
        pendingBytes.removeAll(keepingCapacity: keepingCapacity)
        readOffset = 0
        segmentQueue.removeAll(keepingCapacity: keepingCapacity)
        drainScheduled = false
    }

    private func takeCapacityWaitersLocked(cancelling: Bool = false) -> [CheckedContinuation<Void, any Error>] {
        guard !waiters.isEmpty else { return [] }
        let ready = waiters.filter { cancelling || hasCapacity(for: $0.value.bytes) }
        for id in ready.keys { waiters.removeValue(forKey: id) }
        return ready.values.map { $0.continuation }
    }

    private func takeDrainWaitersLocked() -> [CheckedContinuation<Void, Never>] {
        guard !drainWaiters.isEmpty else { return [] }
        defer { drainWaiters.removeAll() }
        return Array(drainWaiters.values)
    }

    private func clear(invalidating: Bool) {
        condition.lock()
        invalidated = invalidating
        generation &+= 1
        let cancelled = takeCapacityWaitersLocked(cancelling: true)
        let drained = takeDrainWaitersLocked()
        clearBuffersLocked(keepingCapacity: false)
        awaitingAsyncBatchCompletion = false
        deliveringBytes = 0; deliveringBarriers = 0; activeDeliveryCount = 0
        if invalidating {
            batchHandler = nil; segmentBatchHandler = nil; asyncSegmentBatchHandler = nil
        }
        condition.broadcast()
        condition.unlock()
        for waiter in cancelled { waiter.resume(throwing: CancellationError()) }
        for waiter in drained { waiter.resume() }
    }

    private func scheduleDrain() {
        deliveryQueue.async { [weak self] in self?.drainLoop(respectTimeSlice: true) }
    }

    private func dequeueNextStepLocked() -> DrainStep {
        if invalidated {
            clearBuffersLocked(keepingCapacity: false)
            let drained = takeDrainWaitersLocked()
            condition.broadcast()
            return .none(drained: drained)
        }
        if awaitingAsyncBatchCompletion { return .none(drained: []) }

        let rawAvailable = pendingBytes.count - readOffset
        if rawAvailable > 0 {
            let take = min(rawAvailable, maxBatchBytes)
            let batch = Array(pendingBytes[readOffset..<(readOffset + take)])
            deliveringBytes += take; activeDeliveryCount += 1; readOffset += take
            if readOffset >= pendingBytes.count { pendingBytes.removeAll(keepingCapacity: true); readOffset = 0 }
            if highWaterBytes == 0 || pendingByteCountLocked < highWaterBytes { condition.broadcast() }
            return .raw(batch, epoch: generation, handler: batchHandler)
        }

        if let next = segmentQueue.dequeueNext(maxBatchBytes: maxBatchBytes) {
            switch next {
            case .barrier(let costBytes, let action):
                deliveringBarriers += 1; deliveringBytes += costBytes; activeDeliveryCount += 1
                if highWaterBytes == 0 || pendingByteCountLocked < highWaterBytes { condition.broadcast() }
                return .barrier(costBytes: costBytes, epoch: generation, action: action)
            case .segmentBatch(let batch, let takenBytes):
                deliveringBytes += takenBytes; activeDeliveryCount += 1
                if highWaterBytes == 0 || pendingByteCountLocked < highWaterBytes { condition.broadcast() }
                if let asyncHandler = asyncSegmentBatchHandler {
                    awaitingAsyncBatchCompletion = true
                    return .asyncSegments(batch, takenBytes, epoch: generation, handler: asyncHandler)
                }
                return .segments(batch, takenBytes, epoch: generation, handler: segmentBatchHandler)
            }
        }

        clearBuffersLocked(keepingCapacity: true)
        let drained = isDrainedLocked ? takeDrainWaitersLocked() : []
        condition.broadcast()
        return .none(drained: drained)
    }

    private func finishDeliveryStep(bytes: Int, barriers: Int, epoch: UInt64, clearAsyncWait: Bool, scheduleNext: Bool) {
        let (readyWaiters, readyDrain, shouldSchedule) = condition.withLock {
            () -> ([CheckedContinuation<Void, any Error>], [CheckedContinuation<Void, Never>], Bool) in
            guard generation == epoch else { return ([], [], false) }
            deliveringBytes -= bytes
            deliveringBarriers -= barriers
            activeDeliveryCount -= 1
            if clearAsyncWait { awaitingAsyncBatchCompletion = false }
            if highWaterBytes == 0 || pendingByteCountLocked < highWaterBytes { condition.broadcast() }
            let capacityReady = hasCapacity ? takeCapacityWaitersLocked() : []
            let shouldSchedule: Bool
            if scheduleNext {
                shouldSchedule = !invalidated && hasPendingWorkLocked
                if !shouldSchedule { drainScheduled = false }
            } else {
                shouldSchedule = false
            }
            let drainReady = (invalidated || isDrainedLocked) ? takeDrainWaitersLocked() : []
            return (capacityReady, drainReady, shouldSchedule)
        }
        for waiter in readyWaiters { waiter.resume() }
        for waiter in readyDrain { waiter.resume() }
        if shouldSchedule { scheduleDrain() }
    }

    private func drainLoop(respectTimeSlice: Bool) {
        let startNs = DispatchTime.now().uptimeNanoseconds
        while true {
            let step = condition.withLock { dequeueNextStepLocked() }
            switch step {
            case .none(let drained):
                for waiter in drained { waiter.resume() }
                return
            case .raw(let batch, let epoch, let handler):
                handler?(batch)
                finishDeliveryStep(bytes: batch.count, barriers: 0, epoch: epoch, clearAsyncWait: false, scheduleNext: false)
            case .segments(let batch, let takenBytes, let epoch, let handler):
                handler?(batch)
                finishDeliveryStep(bytes: takenBytes, barriers: 0, epoch: epoch, clearAsyncWait: false, scheduleNext: false)
            case .asyncSegments(let batch, let takenBytes, let epoch, let handler):
                let state = OSAllocatedUnfairLock(initialState: AsyncBatchState.insideHandler)
                let done: @Sendable () -> Void = { [weak self] in
                    let shouldFinishAsync = state.withLock { s -> Bool in
                        switch s {
                        case .insideHandler: s = .finishedSync; return false
                        case .pendingAsync: s = .finishedAsync; return true
                        case .finishedSync, .finishedAsync: return false
                        }
                    }
                    if shouldFinishAsync {
                        self?.finishDeliveryStep(bytes: takenBytes, barriers: 0, epoch: epoch, clearAsyncWait: true, scheduleNext: true)
                    }
                }
                handler(batch, done)
                let completedSync = state.withLock { s -> Bool in
                    switch s {
                    case .insideHandler: s = .pendingAsync; return false
                    case .finishedSync: return true
                    case .pendingAsync, .finishedAsync: return false
                    }
                }
                if completedSync {
                    finishDeliveryStep(bytes: takenBytes, barriers: 0, epoch: epoch, clearAsyncWait: true, scheduleNext: false)
                } else {
                    return
                }
            case .barrier(let costBytes, let epoch, let action):
                action()
                finishDeliveryStep(bytes: costBytes, barriers: 1, epoch: epoch, clearAsyncWait: false, scheduleNext: false)
            }

            if respectTimeSlice && timeSliceNanoseconds > 0,
               (DispatchTime.now().uptimeNanoseconds &- startNs) >= timeSliceNanoseconds {
                let (hasMore, drained) = condition.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
                    let more = !invalidated && hasPendingWorkLocked && !awaitingAsyncBatchCompletion
                    if !more && !awaitingAsyncBatchCompletion { drainScheduled = false }
                    return (more, (invalidated || isDrainedLocked) ? takeDrainWaitersLocked() : [])
                }
                for waiter in drained { waiter.resume() }
                if hasMore { scheduleDrain() }
                return
            }
        }
    }
}
