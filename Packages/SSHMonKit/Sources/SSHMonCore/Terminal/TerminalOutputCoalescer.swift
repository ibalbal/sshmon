import Foundation
import os

/// Bounded, time-sliced terminal output coalescer shared by macOS and iOS sessions.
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
        case asyncSegments([AirTTYTerminalOutput], Int, epoch: UInt64, handler: AsyncSegmentBatchHandler?)
        case barrier(costBytes: Int, epoch: UInt64, action: @Sendable () -> Void)
    }

    private let lock = NSLock()
    private let deliveryQueue: DispatchQueue
    private let maxBatchBytes: Int
    private let timeSliceNanoseconds: UInt64
    private let highWaterBytes: Int
    private let maxPendingBarriers: Int

    private var asyncSegmentBatchHandler: AsyncSegmentBatchHandler?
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
        deliveryQueue: DispatchQueue = .main
    ) {
        self.maxBatchBytes = max(1_024, maxBatchBytes)
        self.timeSliceNanoseconds = timeSliceNanoseconds
        self.highWaterBytes = max(0, highWaterBytes)
        self.maxPendingBarriers = max(0, maxPendingBarriers)
        self.deliveryQueue = deliveryQueue
    }

    public func setAsyncSegmentBatchHandler(
        _ handler: (@Sendable ([AirTTYTerminalOutput], @escaping @Sendable () -> Void) -> Void)?
    ) {
        lock.withLock { asyncSegmentBatchHandler = handler }
    }

    public var pendingByteCount: Int { lock.withLock { pendingByteCountLocked } }
    /// Also counts the batch currently being parsed, until its handler or async completion returns.
    public var inFlightByteCount: Int { lock.withLock { inFlightBytes } }
    /// Counts both queued and currently executing barriers.
    public var inFlightBarrierCount: Int { lock.withLock { inFlightBarriers } }

    private var pendingByteCountLocked: Int {
        segmentQueue.pendingSegmentBytes + segmentQueue.pendingBarrierBytes
    }
    private var inFlightBytes: Int { pendingByteCountLocked + deliveringBytes }
    private var inFlightBarriers: Int { segmentQueue.pendingBarrierCount + deliveringBarriers }
    private var hasCapacity: Bool { hasCapacity(for: 1) }
    private func hasCapacity(for bytes: Int) -> Bool {
        (highWaterBytes == 0 || highWaterBytes - inFlightBytes >= max(1, bytes))
            && (maxPendingBarriers == 0 || inFlightBarriers < maxPendingBarriers)
    }
    private var hasPendingWorkLocked: Bool { !segmentQueue.isEmpty }
    private var isDrainedLocked: Bool { !hasPendingWorkLocked && !awaitingAsyncBatchCompletion && activeDeliveryCount == 0 }

    /// Call before requesting the next transport event to stop pulling at the limit.
    public func waitForCapacity() async throws { try await waitForCapacity(onSuspend: nil) }
    func waitForCapacity(onSuspend: (@Sendable () -> Void)?) async throws {
        let epoch = lock.withLock { generation }
        try await waitForCapacity(epoch: epoch, onSuspend: onSuspend)
    }

    /// Suspends without polling until all queued segments, async batches, and barriers finish draining.
    func waitUntilDrained() async {
        let (epoch, alreadyDone) = lock.withLock { (generation, invalidated || isDrainedLocked) }
        guard !alreadyDone else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = lock.withLock {
                    if invalidated || generation != epoch || isDrainedLocked || Task.isCancelled { return true }
                    drainWaiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            let waiter = self.lock.withLock { self.drainWaiters.removeValue(forKey: id) }
            waiter?.resume()
        }
    }

    /// Admits a structured output segment preserving kind, generation, and stream offsets.
    public func enqueueSegmentWithBackpressure(_ segment: AirTTYTerminalOutput) async throws {
        try await enqueueSegmentWithBackpressure(segment, onSuspend: nil)
    }
    func enqueueSegmentWithBackpressure(_ segment: AirTTYTerminalOutput, onSuspend: (@Sendable () -> Void)?) async throws {
        let epoch = lock.withLock { generation }
        let totalBytes = segment.bytes.count
        let validOffsets = TerminalOutputSegmentQueue.hasValidOffsetSpan(segment)

        if totalBytes == 0 {
            while true {
                let (admitted, schedule) = try lock.withLock {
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
            let (accepted, schedule) = try lock.withLock {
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
        let epoch = lock.withLock { generation }
        while true {
            let (admitted, schedule) = try lock.withLock {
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
        let shouldSchedule: Bool = lock.withLock {
            guard !invalidated else { return false }
            return appendBarrierLocked(costBytes: 0, action: action)
        }
        if shouldSchedule { scheduleDrain() }
    }

    private func checkActive(_ epoch: UInt64) throws {
        guard !invalidated, generation == epoch, !Task.isCancelled else { throw CancellationError() }
    }

    private func waitForCapacity(epoch: UInt64, bytes: Int = 1, onSuspend: (@Sendable () -> Void)?) async throws {
        let ready = try lock.withLock { try checkActive(epoch); return hasCapacity(for: bytes) }
        guard !ready else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                do {
                    let parked = try lock.withLock {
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
            let waiter = self.lock.withLock { self.waiters.removeValue(forKey: id) }
            waiter?.continuation.resume(throwing: CancellationError())
        }
        try lock.withLock { try checkActive(epoch) }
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

    /// Drops buffered segments, and barriers and re-arms the coalescer for reuse.
    public func reset() { clear(invalidating: false) }
    /// Permanently tears down the coalescer, releases handlers, and unblocks waiting producers.
    public func invalidate() { clear(invalidating: true) }

    private func clearBuffersLocked(keepingCapacity: Bool) {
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
        lock.lock()
        invalidated = invalidating
        generation &+= 1
        let cancelled = takeCapacityWaitersLocked(cancelling: true)
        let drained = takeDrainWaitersLocked()
        clearBuffersLocked(keepingCapacity: false)
        awaitingAsyncBatchCompletion = false
        deliveringBytes = 0; deliveringBarriers = 0; activeDeliveryCount = 0
        if invalidating {
            asyncSegmentBatchHandler = nil
        }
        lock.unlock()
        for waiter in cancelled { waiter.resume(throwing: CancellationError()) }
        for waiter in drained { waiter.resume() }
    }

    private func scheduleDrain() {
        deliveryQueue.async { [weak self] in self?.drainLoop() }
    }

    private func dequeueNextStepLocked() -> DrainStep {
        if invalidated {
            clearBuffersLocked(keepingCapacity: false)
            let drained = takeDrainWaitersLocked()
            return .none(drained: drained)
        }
        if awaitingAsyncBatchCompletion { return .none(drained: []) }

        if let next = segmentQueue.dequeueNext(maxBatchBytes: maxBatchBytes) {
            switch next {
            case .barrier(let costBytes, let action):
                deliveringBarriers += 1; deliveringBytes += costBytes; activeDeliveryCount += 1
                return .barrier(costBytes: costBytes, epoch: generation, action: action)
            case .segmentBatch(let batch, let takenBytes):
                deliveringBytes += takenBytes
                activeDeliveryCount += 1
                awaitingAsyncBatchCompletion = true
                return .asyncSegments(batch, takenBytes, epoch: generation, handler: asyncSegmentBatchHandler)
            }
        }

        clearBuffersLocked(keepingCapacity: true)
        let drained = isDrainedLocked ? takeDrainWaitersLocked() : []
        return .none(drained: drained)
    }

    private func finishDeliveryStep(bytes: Int, barriers: Int, epoch: UInt64, clearAsyncWait: Bool, scheduleNext: Bool) {
        let (readyWaiters, readyDrain, shouldSchedule) = lock.withLock {
            () -> ([CheckedContinuation<Void, any Error>], [CheckedContinuation<Void, Never>], Bool) in
            guard generation == epoch else { return ([], [], false) }
            deliveringBytes -= bytes
            deliveringBarriers -= barriers
            activeDeliveryCount -= 1
            if clearAsyncWait { awaitingAsyncBatchCompletion = false }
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

    private func drainLoop() {
        let startNs = DispatchTime.now().uptimeNanoseconds
        while true {
            let step = lock.withLock { dequeueNextStepLocked() }
            switch step {
            case .none(let drained):
                for waiter in drained { waiter.resume() }
                return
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
                if let handler { handler(batch, done) } else { done() }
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

            if timeSliceNanoseconds > 0,
               (DispatchTime.now().uptimeNanoseconds &- startNs) >= timeSliceNanoseconds {
                let (hasMore, drained) = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Never>]) in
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
