import Foundation
import os
import XCTest
@testable import SSHMonCore

private func liveSeg(_ bytes: Data, at offset: UInt64 = 0, gen: UInt64 = 1) -> AirTTYTerminalOutput {
    AirTTYTerminalOutput(bytes: bytes, kind: .live, offsets: offset..<(offset + UInt64(bytes.count)), shellGeneration: gen)
}

final class TerminalOutputBackpressureTests: XCTestCase {

    #if DEBUG
    func testExactHighWaterSuspendsBeforeRequestingNextEvent() async throws {
        let delivery = DispatchQueue(label: "terminal.test.exact.limit"); delivery.suspend()
        var resumed = false; defer { if !resumed { delivery.resume() } }
        let parked = expectation(description: "reader suspended before second next()")
        let coalescer = TerminalOutputCoalescer(highWaterBytes: 4, deliveryQueue: delivery)
        let first = AirTTYTerminalEvent.output(liveSeg(Data([1, 2, 3, 4]), at: 0))
        let next = AirTTYTerminalEvent.output(liveSeg(Data([5]), at: 4))
        let transport = FakeTerminalPTYTransport(script: [first, next])
        await transport.start(.new, permit: AirTTYTerminalStartPermit.standalone(.new)!)
        let producer = Task {
            var events = transport.events.makeAsyncIterator()
            if case .output(let segment) = await events.next() { try await coalescer.enqueueWithBackpressure(segment.bytes) }
            try await coalescer.waitForCapacity { parked.fulfill() }
            return await events.next()
        }
        await fulfillment(of: [parked], timeout: 5)
        let remaining = await transport.remainingEventCount
        XCTAssertEqual(remaining, 1)
        XCTAssertEqual(coalescer.inFlightByteCount, 4)
        resumed = true; delivery.resume()
        let received = try await producer.value
        XCTAssertEqual(received, next)
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
    }

    func testStoppedParserBoundsOversizedOutputAndStopsPullingScript() async throws {
        let limit = 2 * 1_024 * 1_024
        XCTAssertEqual(TerminalOutputCoalescer.defaultHighWaterBytes, limit)
        let delivery = DispatchQueue(label: "terminal.test.backpressure"); delivery.suspend()
        var resumed = false; defer { if !resumed { delivery.resume() } }
        let parked = expectation(description: "producer suspended at high water")
        parked.assertForOverFulfill = false
        let coalescer = TerminalOutputCoalescer(deliveryQueue: delivery)
        let (received, sink) = AsyncStream.makeStream(of: [UInt8].self)
        coalescer.setBatchHandler { [weak coalescer] batch in
            XCTAssertLessThanOrEqual(coalescer?.inFlightByteCount ?? Int.max, limit)
            sink.yield(batch)
        }
        let first = Data([1, 2, 3]), large = Data(repeating: 4, count: limit * 2), last = Data([5, 6])
        let o1 = UInt64(first.count), o2 = o1 + UInt64(large.count)
        let transport = FakeTerminalPTYTransport(script: [
            .output(liveSeg(first, at: 0)), .output(liveSeg(large, at: o1)),
            .output(liveSeg(last, at: o2)), .ended(exitCode: 0, error: nil)
        ])
        await transport.start(.new, permit: AirTTYTerminalStartPermit.standalone(.new)!)
        let producer = Task {
            var events = transport.events.makeAsyncIterator()
            while true {
                try await coalescer.waitForCapacity()
                guard let event = await events.next() else { break }
                if case .output(let segment) = event {
                    try await coalescer.enqueueWithBackpressure(segment.bytes) { parked.fulfill() }
                }
            }
        }
        await fulfillment(of: [parked], timeout: 5)
        XCTAssertEqual(coalescer.inFlightByteCount, limit)
        let remaining = await transport.remainingEventCount
        XCTAssertEqual(remaining, 2)
        resumed = true; delivery.resume()
        try await producer.value
        delivery.sync { coalescer.flushSynchronously() }
        sink.finish()
        var bytes = Data()
        for await batch in received { bytes.append(contentsOf: batch) }
        XCTAssertEqual(bytes, first + large + last)
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
    }
    #endif

    func testCurrentBatchCountsUntilParserReturns() async throws {
        let delivery = DispatchQueue(label: "terminal.test.handler")
        let entered = expectation(description: "inside parser")
        let parked = expectation(description: "waiting for parser to return")
        let release = DispatchSemaphore(value: 0)
        var signaled = false; defer { if !signaled { release.signal() } }
        let coalescer = TerminalOutputCoalescer(highWaterBytes: 4, deliveryQueue: delivery) { batch in
            if batch == [0, 1, 2, 3] {
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        }
        try await coalescer.enqueueWithBackpressure(Data([0, 1, 2, 3]))
        await fulfillment(of: [entered], timeout: 5)
        let producer = Task { try await coalescer.enqueueWithBackpressure(Data([4])) { parked.fulfill() } }
        await fulfillment(of: [parked], timeout: 5)
        XCTAssertEqual(coalescer.pendingByteCount, 0)
        XCTAssertEqual(coalescer.inFlightByteCount, 4)
        signaled = true; release.signal()
        try await producer.value
        delivery.sync { coalescer.flushSynchronously() }
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
    }

    func testCancellationResetAndInvalidateReleaseParkedProducers() async throws {
        enum Stop: CaseIterable { case cancel, reset, invalidate }
        for stop in Stop.allCases {
            let delivery = DispatchQueue(label: "terminal.test.stop"); delivery.suspend()
            defer { delivery.resume() }
            let coalescer = TerminalOutputCoalescer(highWaterBytes: 1, deliveryQueue: delivery)
            let parked = expectation(description: "suspended before \(stop)")
            let producer = Task { try await coalescer.enqueueWithBackpressure(Data([1, 2])) { parked.fulfill() } }
            await fulfillment(of: [parked], timeout: 5)
            switch stop {
            case .cancel: producer.cancel()
            case .reset: coalescer.reset()
            case .invalidate: coalescer.invalidate()
            }
            do { try await producer.value; XCTFail("Expected cancellation after \(stop)") } catch is CancellationError {}
            XCTAssertEqual(coalescer.pendingByteCount, stop == .cancel ? 1 : 0)
            if stop == .reset {
                try await coalescer.enqueueWithBackpressure(Data([3]))
                XCTAssertEqual(coalescer.pendingByteCount, 1)
            }
        }
    }

    func testSegmentCoalescingMergesMatchingContiguousSegmentsAndSplitsOnBoundaries() async throws {
        let delivery = DispatchQueue(label: "terminal.test.segments.coalesce"); delivery.suspend()
        var resumed = false; defer { if !resumed { delivery.resume() } }
        let delivered = OSAllocatedUnfairLock(initialState: [[AirTTYTerminalOutput]]())
        let coalescer = TerminalOutputCoalescer(deliveryQueue: delivery)
        coalescer.setSegmentBatchHandler { batch in delivered.withLock { $0.append(batch) } }
        let inputs: [AirTTYTerminalOutput] = [
            .init(bytes: Data("rep".utf8), kind: .replay, offsets: 0..<3, shellGeneration: 1),
            .init(bytes: Data("lay".utf8), kind: .replay, offsets: 3..<6, shellGeneration: 1),
            liveSeg(Data("abc".utf8), at: 6), liveSeg(Data("def".utf8), at: 9),
            liveSeg(Data("g2!".utf8), at: 12, gen: 2), liveSeg(Data("gap".utf8), at: 20, gen: 2),
            .init(bytes: Data("sy".utf8), kind: .synthetic, offsets: 23..<23, shellGeneration: 2),
            .init(bytes: Data("nth".utf8), kind: .synthetic, offsets: 23..<23, shellGeneration: 2),
            .init(bytes: Data("alt".utf8), kind: .synthetic, offsets: 30..<30, shellGeneration: 2),
            liveSeg(Data("end".utf8), at: 30, gen: 2),
        ]
        for seg in inputs { try await coalescer.enqueueSegmentWithBackpressure(seg) }
        XCTAssertEqual(coalescer.pendingByteCount, inputs.reduce(0) { $0 + $1.bytes.count })
        resumed = true; delivery.resume()
        delivery.sync { coalescer.flushSynchronously() }
        let batches = delivered.withLock { $0 }
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first, [
            .init(bytes: Data("replay".utf8), kind: .replay, offsets: 0..<6, shellGeneration: 1),
            liveSeg(Data("abcdef".utf8), at: 6), liveSeg(Data("g2!".utf8), at: 12, gen: 2),
            liveSeg(Data("gap".utf8), at: 20, gen: 2),
            .init(bytes: Data("synth".utf8), kind: .synthetic, offsets: 23..<23, shellGeneration: 2),
            .init(bytes: Data("alt".utf8), kind: .synthetic, offsets: 30..<30, shellGeneration: 2),
            liveSeg(Data("end".utf8), at: 30, gen: 2),
        ])
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
    }

    func testMalformedAndEmptySegmentsPreserveExactOffsetsForCoreValidation() async throws {
        let delivery = DispatchQueue(label: "terminal.test.segments.malformed"); delivery.suspend()
        var resumed = false; defer { if !resumed { delivery.resume() } }
        let delivered = OSAllocatedUnfairLock(initialState: [AirTTYTerminalOutput]())
        let coalescer = TerminalOutputCoalescer(deliveryQueue: delivery)
        coalescer.setSegmentBatchHandler { batch in delivered.withLock { $0.append(contentsOf: batch) } }
        let malformed = AirTTYTerminalOutput(bytes: Data([1, 2, 3, 4]), kind: .live, offsets: 0..<2, shellGeneration: 1)
        let validNext = liveSeg(Data([5, 6]), at: 2)
        let emptyGap = AirTTYTerminalOutput(bytes: Data(), kind: .live, offsets: 10..<10, shellGeneration: 1)
        let badSynth = AirTTYTerminalOutput(bytes: Data([7]), kind: .synthetic, offsets: 10..<11, shellGeneration: 1)
        for seg in [malformed, validNext, emptyGap, badSynth] { try await coalescer.enqueueSegmentWithBackpressure(seg) }
        resumed = true; delivery.resume()
        delivery.sync { coalescer.flushSynchronously() }
        XCTAssertEqual(delivered.withLock { $0 }, [malformed, validNext, emptyGap, badSynth])
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
    }

    func testOversizedSegmentChunkingPreservesOffsetsUnderTwoMiBBudgetAndHoldsDeliveringBytes() async throws {
        let limit = TerminalOutputCoalescer.defaultHighWaterBytes
        let delivery = DispatchQueue(label: "terminal.test.segments.oversized"); delivery.suspend()
        var resumed = false; defer { if !resumed { delivery.resume() } }
        let parked = expectation(description: "oversized segment producer parked at 2 MiB")
        parked.assertForOverFulfill = false
        let coalescer = TerminalOutputCoalescer(deliveryQueue: delivery)
        let observed = OSAllocatedUnfairLock(initialState: [AirTTYTerminalOutput]())
        let maxObservedInFlight = OSAllocatedUnfairLock(initialState: 0)
        coalescer.setSegmentBatchHandler { [weak coalescer] batch in
            let current = coalescer?.inFlightByteCount ?? Int.max
            maxObservedInFlight.withLock { $0 = max($0, current) }
            observed.withLock { $0.append(contentsOf: batch) }
        }
        let totalCount = limit + 512 * 1_024
        var payload = Data(count: totalCount)
        payload.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<totalCount { bytes[i] = UInt8(truncatingIfNeeded: i) }
        }
        let baseOffset: UInt64 = 128
        let huge = liveSeg(payload, at: baseOffset, gen: 7)
        let producer = Task { try await coalescer.enqueueSegmentWithBackpressure(huge) { parked.fulfill() } }
        await fulfillment(of: [parked], timeout: 5)
        XCTAssertEqual(coalescer.inFlightByteCount, limit)
        resumed = true; delivery.resume()
        try await producer.value
        delivery.sync { coalescer.flushSynchronously() }
        XCTAssertLessThanOrEqual(maxObservedInFlight.withLock { $0 }, limit)
        let chunks = observed.withLock { $0 }
        XCTAssertGreaterThan(chunks.count, 1)
        var cursor = baseOffset
        var reconstructed = Data(); reconstructed.reserveCapacity(totalCount)
        for chunk in chunks {
            XCTAssertEqual(chunk.kind, .live); XCTAssertEqual(chunk.shellGeneration, 7)
            XCTAssertLessThanOrEqual(chunk.bytes.count, TerminalOutputCoalescer.defaultMaxBatchBytes)
            XCTAssertEqual(chunk.offsets.lowerBound, cursor)
            XCTAssertEqual(chunk.offsets.upperBound - chunk.offsets.lowerBound, UInt64(chunk.bytes.count))
            cursor = chunk.offsets.upperBound; reconstructed.append(chunk.bytes)
        }
        XCTAssertEqual(cursor, baseOffset + UInt64(totalCount))
        XCTAssertEqual(reconstructed, payload)
        XCTAssertEqual(coalescer.inFlightByteCount, 0)

        let holdQueue = DispatchQueue(label: "terminal.test.segments.hold")
        let entered = expectation(description: "entered segment batch handler")
        let waitParked = expectation(description: "second segment producer parked while handler busy")
        let release = DispatchSemaphore(value: 0)
        var released = false; defer { if !released { release.signal() } }
        let holdCoalescer = TerminalOutputCoalescer(highWaterBytes: 4, deliveryQueue: holdQueue)
        holdCoalescer.setSegmentBatchHandler { batch in
            if batch.first?.offsets == 0..<4 {
                entered.fulfill(); XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        }
        try await holdCoalescer.enqueueSegmentWithBackpressure(liveSeg(Data([1, 2, 3, 4]), at: 0))
        await fulfillment(of: [entered], timeout: 5)
        let blockedProducer = Task {
            try await holdCoalescer.enqueueSegmentWithBackpressure(liveSeg(Data([5]), at: 4)) { waitParked.fulfill() }
        }
        await fulfillment(of: [waitParked], timeout: 5)
        XCTAssertEqual(holdCoalescer.pendingByteCount, 0); XCTAssertEqual(holdCoalescer.inFlightByteCount, 4)
        released = true; release.signal()
        try await blockedProducer.value
        holdQueue.sync { holdCoalescer.flushSynchronously() }
        XCTAssertEqual(holdCoalescer.inFlightByteCount, 0)
    }

    func testBarriersRunStrictlyAfterPriorSegmentsAndPreventCrossBarrierMerging() async throws {
        let delivery = DispatchQueue(label: "terminal.test.segments.barrier"); delivery.suspend()
        var resumed = false; defer { if !resumed { delivery.resume() } }
        let log = OSAllocatedUnfairLock(initialState: [String]())
        let barrier2Ran = expectation(description: "final barrier ran")
        let coalescer = TerminalOutputCoalescer(maxBatchBytes: 1_024, deliveryQueue: delivery)
        coalescer.setSegmentBatchHandler { batch in
            for seg in batch {
                log.withLock { $0.append("begin:\(seg.offsets.lowerBound)..<\(seg.offsets.upperBound)") }
                log.withLock { $0.append("end:\(seg.offsets.lowerBound)..<\(seg.offsets.upperBound)") }
            }
        }
        try await coalescer.enqueueSegmentWithBackpressure(liveSeg(Data(repeating: 0x41, count: 2_048), at: 0))
        coalescer.enqueueBarrier { log.withLock { $0.append("barrier:1") } }
        try await coalescer.enqueueSegmentWithBackpressure(liveSeg(Data(repeating: 0x42, count: 16), at: 2_048))
        coalescer.enqueueBarrier { log.withLock { $0.append("barrier:2") }; barrier2Ran.fulfill() }
        resumed = true; delivery.resume()
        await fulfillment(of: [barrier2Ran], timeout: 5)
        delivery.sync { coalescer.flushSynchronously() }
        XCTAssertEqual(log.withLock { $0 }, [
            "begin:0..<1024", "end:0..<1024", "begin:1024..<2048", "end:1024..<2048",
            "barrier:1", "begin:2048..<2064", "end:2048..<2064", "barrier:2",
        ])
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
        XCTAssertEqual(coalescer.inFlightBarrierCount, 0)
    }

    func testResetAndInvalidateClearQueuedSegmentsAndBarriers() async throws {
        for shouldInvalidate in [false, true] {
            let delivery = DispatchQueue(label: "terminal.test.segments.clear.\(shouldInvalidate)"); delivery.suspend()
            var resumed = false; defer { if !resumed { delivery.resume() } }
            let barrierFired = OSAllocatedUnfairLock(initialState: false)
            let parked = expectation(description: "segment producer parked")
            let coalescer = TerminalOutputCoalescer(highWaterBytes: 2, deliveryQueue: delivery)
            coalescer.enqueueBarrier { barrierFired.withLock { $0 = true } }
            let producer = Task {
                try await coalescer.enqueueSegmentWithBackpressure(liveSeg(Data([1, 2, 3]), at: 0)) { parked.fulfill() }
            }
            await fulfillment(of: [parked], timeout: 5)
            if shouldInvalidate { coalescer.invalidate() } else { coalescer.reset() }
            do { try await producer.value; XCTFail("Expected CancellationError") } catch is CancellationError {}
            XCTAssertEqual(coalescer.pendingByteCount, 0); XCTAssertEqual(coalescer.inFlightBarrierCount, 0)
            resumed = true; delivery.resume()
            delivery.sync { coalescer.flushSynchronously() }
            XCTAssertFalse(barrierFired.withLock { $0 })
        }
    }

    func testBarrierStormPausesAtMaxPendingBarriersPreservesFIFOAndUnblocksOnCancelOrInvalidate() async throws {
        XCTAssertEqual(TerminalOutputCoalescer.defaultMaxPendingBarriers, 64)
        let delivery = DispatchQueue(label: "terminal.test.barrier.storm"); delivery.suspend()
        var resumed = false; defer { if !resumed { delivery.resume() } }
        let coalescer = TerminalOutputCoalescer(highWaterBytes: 1_024, maxPendingBarriers: 4, deliveryQueue: delivery)
        let parked = expectation(description: "barrier storm suspended at maxPendingBarriers")
        parked.assertForOverFulfill = false
        let executed = OSAllocatedUnfairLock(initialState: [Int]())

        let producer = Task {
            for idx in 0..<12 {
                try await coalescer.enqueueBarrierWithBackpressure(costBytes: 10, onSuspend: { parked.fulfill() }) {
                    executed.withLock { $0.append(idx) }
                }
            }
        }
        await fulfillment(of: [parked], timeout: 5)
        XCTAssertEqual(coalescer.inFlightBarrierCount, 4)
        XCTAssertEqual(coalescer.pendingByteCount, 40)
        XCTAssertEqual(coalescer.inFlightByteCount, 40)

        resumed = true; delivery.resume()
        try await producer.value
        await coalescer.waitUntilDrained()
        XCTAssertEqual(executed.withLock { $0 }, Array(0..<12))
        XCTAssertEqual(coalescer.inFlightBarrierCount, 0)
        XCTAssertEqual(coalescer.inFlightByteCount, 0)

        // Verify immediate unblock on task cancel and invalidate when parked at barrier limit.
        enum Stop: CaseIterable { case cancel, invalidate }
        for stop in Stop.allCases {
            let q = DispatchQueue(label: "terminal.test.barrier.stop.\(stop)"); q.suspend()
            defer { q.resume() }
            let c = TerminalOutputCoalescer(highWaterBytes: 1_024, maxPendingBarriers: 2, deliveryQueue: q)
            try await c.enqueueBarrierWithBackpressure(costBytes: 8) {}
            try await c.enqueueBarrierWithBackpressure(costBytes: 8) {}
            XCTAssertEqual(c.inFlightBarrierCount, 2)
            let stopParked = expectation(description: "barrier parked before \(stop)")
            let blocked = Task { try await c.enqueueBarrierWithBackpressure(costBytes: 8, onSuspend: { stopParked.fulfill() }) {} }
            await fulfillment(of: [stopParked], timeout: 5)
            if stop == .cancel { blocked.cancel() } else { c.invalidate() }
            do { try await blocked.value; XCTFail("Expected CancellationError for \(stop)") } catch is CancellationError {}
            XCTAssertEqual(c.inFlightBarrierCount, stop == .cancel ? 2 : 0)
            XCTAssertEqual(c.inFlightByteCount, stop == .cancel ? 16 : 0)
        }
    }

    func testAsyncSegmentBatchHoldsInFlightBlocksBarriersAllowsInterleavingAndWaitUntilDrained() async throws {
        let delivery = DispatchQueue(label: "terminal.test.async.segments")
        let coalescer = TerminalOutputCoalescer(highWaterBytes: 8, maxPendingBarriers: 8, deliveryQueue: delivery)
        let log = OSAllocatedUnfairLock(initialState: [String]())
        let pendingDone = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let batchEntered = expectation(description: "async batch handler entered")
        let interleavedRan = expectation(description: "interleaved work ran on deliveryQueue before done()")
        let barrierParked = expectation(description: "producer parked while async batch holds highWaterBytes")

        coalescer.setAsyncSegmentBatchHandler { batch, done in
            let desc = batch.map { "\($0.offsets.lowerBound)..<\($0.offsets.upperBound)" }.joined(separator: ",")
            log.withLock { $0.append("batch:\(desc)") }
            pendingDone.withLock { $0 = done }
            batchEntered.fulfill()
        }

        try await coalescer.enqueueSegmentWithBackpressure(liveSeg(Data(repeating: 0x61, count: 8), at: 0))
        await fulfillment(of: [batchEntered], timeout: 5)
        XCTAssertEqual(coalescer.pendingByteCount, 0)
        XCTAssertEqual(coalescer.inFlightByteCount, 8)

        // Queued barrier must NOT execute while async batch is awaiting completion.
        coalescer.enqueueBarrier { log.withLock { $0.append("barrier:sync") } }
        let blockedProducer = Task {
            try await coalescer.enqueueBarrierWithBackpressure(onSuspend: { barrierParked.fulfill() }) {
                log.withLock { $0.append("barrier:after") }
            }
        }
        await fulfillment(of: [barrierParked], timeout: 5)

        // Interleaved work on deliveryQueue runs right between async batch slices while batch is still open.
        delivery.async {
            log.withLock { $0.append("interleaved") }
            interleavedRan.fulfill()
        }
        await fulfillment(of: [interleavedRan], timeout: 5)
        XCTAssertEqual(log.withLock { $0 }, ["batch:0..<8", "interleaved"])

        let drainTask = Task { await coalescer.waitUntilDrained() }
        // Invoke done() twice to verify once-only idempotency.
        let done = try XCTUnwrap(pendingDone.withLock { $0 })
        done(); done()
        try await blockedProducer.value
        await drainTask.value
        await coalescer.waitUntilDrained()

        XCTAssertEqual(log.withLock { $0 }, ["batch:0..<8", "interleaved", "barrier:sync", "barrier:after"])
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
        XCTAssertEqual(coalescer.inFlightBarrierCount, 0)

        // Reset during an active async batch ignores stale done() from the prior epoch.
        let staleEntered = expectation(description: "stale async batch entered")
        let freshEntered = expectation(description: "fresh async batch entered")
        let doneSlots = OSAllocatedUnfairLock<[@Sendable () -> Void]>(initialState: [])
        coalescer.setAsyncSegmentBatchHandler { batch, done in
            let count = doneSlots.withLock { slots -> Int in slots.append(done); return slots.count }
            if count == 1 { staleEntered.fulfill() } else if count == 2 { freshEntered.fulfill() }
            _ = batch
        }
        try await coalescer.enqueueSegmentWithBackpressure(liveSeg(Data([1, 2, 3, 4]), at: 0))
        await fulfillment(of: [staleEntered], timeout: 5)
        XCTAssertEqual(coalescer.inFlightByteCount, 4)

        let resetDrain = Task { await coalescer.waitUntilDrained() }
        coalescer.reset()
        await resetDrain.value
        XCTAssertEqual(coalescer.inFlightByteCount, 0)

        try await coalescer.enqueueSegmentWithBackpressure(liveSeg(Data([9, 8, 7]), at: 0))
        await fulfillment(of: [freshEntered], timeout: 5)
        XCTAssertEqual(coalescer.inFlightByteCount, 3)

        let captured = doneSlots.withLock { $0 }
        captured[0]() // Stale epoch completion must be ignored!
        XCTAssertEqual(coalescer.inFlightByteCount, 3)
        captured[1]() // Active epoch completion drains cleanly.
        await coalescer.waitUntilDrained()
        XCTAssertEqual(coalescer.inFlightByteCount, 0)

        // Synchronous done() continues draining trailing barriers in the same deliveryQueue turn.
        let syncQ = DispatchQueue(label: "terminal.test.async.syncdone"); syncQ.suspend()
        var syncResumed = false; defer { if !syncResumed { syncQ.resume() } }
        let syncLog = OSAllocatedUnfairLock(initialState: [String]())
        let syncCoalescer = TerminalOutputCoalescer(deliveryQueue: syncQ)
        syncCoalescer.setAsyncSegmentBatchHandler { _, done in
            syncLog.withLock { $0.append("seg") }; done(); done()
        }
        try await syncCoalescer.enqueueSegmentWithBackpressure(liveSeg(Data([1, 2]), at: 0))
        syncCoalescer.enqueueBarrier { syncLog.withLock { $0.append("bar") } }
        let probeRan = expectation(description: "queued probe ran after same-turn drain")
        syncQ.async { syncLog.withLock { $0.append("probe") }; probeRan.fulfill() }
        syncResumed = true; syncQ.resume()
        await fulfillment(of: [probeRan], timeout: 5)
        XCTAssertEqual(syncLog.withLock { $0 }, ["seg", "bar", "probe"])
        XCTAssertEqual(syncCoalescer.inFlightByteCount, 0)
        XCTAssertEqual(syncCoalescer.inFlightBarrierCount, 0)
    }

    #if DEBUG
    func testFakeTransportDetachAndClosePreserveScriptAndDeliverScriptedVerdicts() async {
        let pendingOut = AirTTYTerminalEvent.output(liveSeg(Data("pre".utf8), at: 0))
        let tailOut = AirTTYTerminalEvent.output(liveSeg(Data("tail".utf8), at: 3))
        let discarded = AirTTYTerminalEvent.input(.discarded(bytes: 5))
        let detachEnded = AirTTYTerminalEvent.ended(exitCode: nil, error: nil)

        let detachTransport = FakeTerminalPTYTransport(script: [pendingOut])
        await detachTransport.setDetachEvents([tailOut, discarded, detachEnded])
        await detachTransport.start(.new, permit: AirTTYTerminalStartPermit.standalone(.new)!)
        var detachEvents = detachTransport.events.makeAsyncIterator()
        await detachTransport.detach()
        var drainedDetach: [AirTTYTerminalEvent] = []
        while let ev = await detachEvents.next() { drainedDetach.append(ev) }
        XCTAssertEqual(drainedDetach, [pendingOut, tailOut, discarded, detachEnded])

        let denied = AirTTYTerminalEvent.controlDenied(reason: "observer", kind: .close)
        let confirmedExit = AirTTYTerminalEvent.ended(exitCode: 130, error: nil)
        let closeTransport = FakeTerminalPTYTransport(script: [pendingOut], closeVerdicts: [[denied]])
        await closeTransport.enqueueCloseVerdict([confirmedExit])
        await closeTransport.start(.new, permit: AirTTYTerminalStartPermit.standalone(.new)!)
        var closeEvents = closeTransport.events.makeAsyncIterator()
        await closeTransport.close()
        let ev1 = await closeEvents.next(), ev2 = await closeEvents.next()
        XCTAssertEqual(ev1, pendingOut); XCTAssertEqual(ev2, denied)
        await closeTransport.close()
        let ev3 = await closeEvents.next(), ev4 = await closeEvents.next()
        XCTAssertEqual(ev3, confirmedExit); XCTAssertNil(ev4)

        let hookTransport = FakeTerminalPTYTransport(onClose: { transport in await transport.inject(denied) })
        await hookTransport.start(.new, permit: AirTTYTerminalStartPermit.standalone(.new)!)
        var hookEvents = hookTransport.events.makeAsyncIterator()
        await hookTransport.close()
        let hookDenied = await hookEvents.next()
        XCTAssertEqual(hookDenied, denied)
        await hookTransport.finishStream()
        let hookEOF = await hookEvents.next()
        XCTAssertNil(hookEOF)
    }
    #endif
}
