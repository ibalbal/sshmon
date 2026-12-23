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

        func appendBatch(_ batch: [UInt8]) {
            lock.withLock { batches.append(batch) }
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

    func testOutputCoalescerCoalescesBurstsAndYieldsOnTimeSlice() async throws {
        let queue = DispatchQueue(label: "test.terminal.output.delivery")
        let box = OutputCaptureBox()
        let coalescer = TerminalOutputCoalescer(
            maxBatchBytes: 8_192,
            timeSliceNanoseconds: 1,
            highWaterBytes: 1_048_576,
            deliveryQueue: queue
        )
        coalescer.setAsyncSegmentBatchHandler { batch, done in
            box.appendBatch(batch.flatMap(\.bytes))
            done()
        }

        // Start with a full burst and a queued interactive item. A single batch exhausts the slice.
        let totalChunks = 80
        var expectedBytes: [UInt8] = []
        queue.suspend()
        do {
            defer { queue.resume() }
            for i in 0..<totalChunks {
                let chunk = Data(repeating: UInt8(i), count: 2_048)
                let start = UInt64(expectedBytes.count)
                expectedBytes.append(contentsOf: chunk)
                try await coalescer.enqueueSegmentWithBackpressure(
                    .init(bytes: chunk, kind: .live, offsets: start..<UInt64(expectedBytes.count), shellGeneration: 1)
                )
            }
            queue.async { box.recordInterleaved() }
        }
        await coalescer.waitUntilDrained()
        let snap = box.snapshot()
        XCTAssertTrue(snap.interleavedRan)
        XCTAssertGreaterThan(snap.batchesAtInterleave, 0)
        XCTAssertLessThan(snap.batchesAtInterleave, snap.batches.count)
        XCTAssertLessThan(snap.batches.count, totalChunks)
        XCTAssertEqual(snap.batches.flatMap { $0 }, expectedBytes)
    }

    func testOutputCoalescerDrainsBeforeExitBanner() async throws {
        let box = OutputCaptureBox()
        let coalescer = TerminalOutputCoalescer(deliveryQueue: DispatchQueue(label: "test.terminal.output.exit"))
        coalescer.setAsyncSegmentBatchHandler { batch, done in
            box.appendEvent("out:" + String(decoding: batch.flatMap(\.bytes), as: UTF8.self))
            done()
        }
        let bytes = Data("final-line\r\n".utf8)
        try await coalescer.enqueueSegmentWithBackpressure(
            .init(bytes: bytes, kind: .live, offsets: 0..<UInt64(bytes.count), shellGeneration: 1)
        )
        coalescer.enqueueBarrier { box.appendEvent("exited") }
        await coalescer.waitUntilDrained()
        XCTAssertEqual(box.snapshot().events, ["out:final-line\r\n", "exited"])
    }
}
