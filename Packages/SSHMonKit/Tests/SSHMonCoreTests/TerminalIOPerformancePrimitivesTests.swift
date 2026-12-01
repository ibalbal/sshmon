import Foundation
import XCTest
@testable import SSHMonCore

final class TerminalIOPerformancePrimitivesTests: XCTestCase {
    private final class InputCaptureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var firstWritePending = true
        private var bytes: [UInt8] = []
        private var writeCount = 0
        private var resizes: [(Int, Int)] = []

        func beginWrite() -> Bool {
            lock.withLock {
                writeCount += 1
                if firstWritePending {
                    firstWritePending = false
                    return true
                }
                return false
            }
        }

        func incrementWriteCount() -> Int {
            lock.withLock {
                writeCount += 1
                return writeCount
            }
        }

        func addResizePenalty() {
            lock.withLock { writeCount += 100 }
        }

        func appendBytes(_ chunk: [UInt8]) {
            lock.withLock { bytes.append(contentsOf: chunk) }
        }

        func appendResize(cols: Int, rows: Int) {
            lock.withLock { resizes.append((cols, rows)) }
        }

        func snapshot() -> (text: String, resizes: [(Int, Int)], writeCount: Int) {
            lock.withLock {
                (String(decoding: bytes, as: UTF8.self), resizes, writeCount)
            }
        }
    }

    private final class OutputCaptureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [[UInt8]] = []
        private var interleavedRan = false
        private var batchesAtInterleave = 0
        private var events: [String] = []

        func appendBatch(_ batch: [UInt8]) -> Int {
            lock.withLock {
                batches.append(batch)
                return batches.reduce(0) { $0 + $1.count }
            }
        }

        func recordInterleaved() {
            lock.withLock {
                interleavedRan = true
                batchesAtInterleave = batches.count
            }
        }

        func appendEvent(_ event: String) {
            lock.withLock { events.append(event) }
        }

        func snapshot() -> (batches: [[UInt8]], interleavedRan: Bool, batchesAtInterleave: Int, events: [String]) {
            lock.withLock { (batches, interleavedRan, batchesAtInterleave, events) }
        }
    }

    func testInputDispatcherPreservesStrictFIFOAndCoalescesResizesWithoutBlockingCaller() {
        let blockFirstWrite = DispatchSemaphore(value: 0)
        let firstWriteStarted = DispatchSemaphore(value: 0)
        let box = InputCaptureBox()

        let dispatcher = TerminalInputDispatcher(
            label: "test.terminal.input.fifo",
            writeHandler: { bytes in
                if box.beginWrite() {
                    firstWriteStarted.signal()
                    _ = blockFirstWrite.wait(timeout: .now() + 2)
                }
                box.appendBytes(bytes)
            },
            resizeHandler: { cols, rows in
                box.appendResize(cols: cols, rows: rows)
            }
        )

        // First keystroke enters writeHandler and blocks on simulated QUIC/reattach backpressure.
        XCTAssertTrue(dispatcher.enqueueWrite(Array("A".utf8)))
        XCTAssertEqual(firstWriteStarted.wait(timeout: .now() + 2), .success)

        // Subsequent keystrokes and rapid resize bursts must enqueue in microseconds without blocking.
        let t0 = DispatchTime.now().uptimeNanoseconds
        var expected = "A"
        for i in 0..<40 {
            let token = "k\(i),"
            expected += token
            XCTAssertTrue(dispatcher.enqueueWrite(Array(token.utf8)))
        }
        for step in 1...20 {
            XCTAssertTrue(dispatcher.enqueueResize(cols: 80 + step, rows: 24 + (step % 5)))
        }
        expected += "END"
        XCTAssertTrue(dispatcher.enqueueWrite(Array("END".utf8)))
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(elapsedMs, 50.0, "Enqueuing input while transport is blocked must never stall caller")

        blockFirstWrite.signal()
        dispatcher.waitUntilIdle()

        let snap = box.snapshot()
        XCTAssertEqual(snap.text, expected, "Input bytes must preserve exact FIFO order")
        XCTAssertEqual(snap.resizes.count, 1, "Rapid queued resize burst must coalesce to a single latest call")
        XCTAssertEqual(snap.resizes.first?.0, 100)
        XCTAssertEqual(snap.resizes.first?.1, 24)
        XCTAssertLessThan(snap.writeCount, 10, "Backlogged consecutive writes should coalesce to reduce framing churn")
    }

    func testInputDispatcherInvalidateDropsQueuedWorkWithoutDeadlockingBlockedWrite() {
        let releaseBlockedWrite = DispatchSemaphore(value: 0)
        let writeEntered = DispatchSemaphore(value: 0)
        let box = InputCaptureBox()

        let dispatcher = TerminalInputDispatcher(
            label: "test.terminal.input.invalidate",
            writeHandler: { _ in
                let idx = box.incrementWriteCount()
                if idx == 1 {
                    writeEntered.signal()
                    _ = releaseBlockedWrite.wait(timeout: .now() + 2)
                }
            },
            resizeHandler: { _, _ in
                box.addResizePenalty()
            }
        )

        XCTAssertTrue(dispatcher.enqueueWrite([0x61]))
        XCTAssertEqual(writeEntered.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(dispatcher.enqueueWrite([0x62]))
        XCTAssertTrue(dispatcher.enqueueResize(cols: 120, rows: 40))

        let t0 = DispatchTime.now().uptimeNanoseconds
        dispatcher.invalidate()
        let invalidateMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        XCTAssertLessThan(invalidateMs, 25.0, "invalidate() must return immediately even when a write is blocked")
        XCTAssertFalse(dispatcher.enqueueWrite([0x63]))
        XCTAssertFalse(dispatcher.enqueueResize(cols: 80, rows: 24))

        releaseBlockedWrite.signal()
        dispatcher.waitUntilIdle()

        XCTAssertEqual(box.snapshot().writeCount, 1, "Queued writes/resizes after invalidate() must not run")
    }

    func testOutputCoalescerCoalescesBurstsYieldsOnTimeSliceAndUnblocksBackpressureOnInvalidate() {
        let deliveryQueue = DispatchQueue(label: "test.terminal.output.delivery")
        let box = OutputCaptureBox()
        let allDelivered = expectation(description: "all coalesced bytes delivered")

        let totalChunks = 80
        let chunkSize = 2_048
        let expectedTotalBytes = totalChunks * chunkSize

        let coalescer = TerminalOutputCoalescer(
            maxBatchBytes: 8_192,
            timeSliceNanoseconds: 4_000_000,
            highWaterBytes: 1_048_576,
            deliveryQueue: deliveryQueue
        )
        coalescer.setBatchHandler { batch in
            // Sleep 5ms per 8KB batch so the 4ms time-slice forces a yield back to deliveryQueue.
            Thread.sleep(forTimeInterval: 0.005)
            let total = box.appendBatch(batch)
            if total >= expectedTotalBytes {
                allDelivered.fulfill()
            }
        }

        // Enqueue burst from a background producer.
        var expectedBytes: [UInt8] = []
        expectedBytes.reserveCapacity(expectedTotalBytes)
        for i in 0..<totalChunks {
            let chunk = [UInt8](repeating: UInt8(i % 251), count: chunkSize)
            expectedBytes.append(contentsOf: chunk)
            coalescer.enqueue(chunk)
        }

        // Schedule an interactive work item on the same deliveryQueue; time-slicing must let it run
        // before the entire 160KB flood finishes draining.
        deliveryQueue.async {
            box.recordInterleaved()
        }

        wait(for: [allDelivered], timeout: 5.0)
        deliveryQueue.sync {}

        let snap = box.snapshot()
        XCTAssertTrue(snap.interleavedRan)
        XCTAssertLessThan(snap.batches.count, totalChunks, "Small chunks must coalesce into larger batches")
        XCTAssertLessThan(snap.batchesAtInterleave, snap.batches.count, "Time-slicing must yield so queued input events are not starved")
        let flattened = snap.batches.flatMap { $0 }
        XCTAssertEqual(flattened, expectedBytes, "Coalesced delivery must preserve exact byte stream")

        // Verify high-water backpressure unblocks immediately on invalidate().
        let pauseQueue = DispatchQueue(label: "test.terminal.output.bp")
        let blockConsumer = DispatchSemaphore(value: 0)
        let consumerEntered = DispatchSemaphore(value: 0)
        let bpCoalescer = TerminalOutputCoalescer(
            maxBatchBytes: 1_024,
            timeSliceNanoseconds: 8_000_000,
            highWaterBytes: 4_096,
            deliveryQueue: pauseQueue
        ) { _ in
            consumerEntered.signal()
            _ = blockConsumer.wait(timeout: .now() + 2)
        }

        let producerFinished = expectation(description: "backpressured producer unblocked")
        DispatchQueue.global().async {
            bpCoalescer.enqueue([UInt8](repeating: 1, count: 1_024))
            _ = consumerEntered.wait(timeout: .now() + 2)
            bpCoalescer.enqueue([UInt8](repeating: 2, count: 4_096))
            // This next enqueue exceeds highWaterBytes=4096 and blocks until invalidate().
            bpCoalescer.enqueue([UInt8](repeating: 3, count: 1_024))
            producerFinished.fulfill()
        }

        Thread.sleep(forTimeInterval: 0.04)
        bpCoalescer.invalidate()
        blockConsumer.signal()
        wait(for: [producerFinished], timeout: 2.0)
    }

    func testOutputCoalescerFlushSynchronouslyDrainsBeforeExitBanner() {
        let deliveryQueue = DispatchQueue(label: "test.terminal.output.syncflush")
        let box = OutputCaptureBox()
        let coalescer = TerminalOutputCoalescer(
            maxBatchBytes: 1_024,
            timeSliceNanoseconds: 8_000_000,
            highWaterBytes: 0,
            deliveryQueue: deliveryQueue
        ) { batch in
            box.appendEvent("out:" + String(decoding: batch, as: UTF8.self))
        }

        coalescer.enqueue(Array("final-line\r\n".utf8))
        deliveryQueue.sync {
            coalescer.flushSynchronously()
            box.appendEvent("exited")
        }
        XCTAssertEqual(box.snapshot().events, ["out:final-line\r\n", "exited"])
    }
}
