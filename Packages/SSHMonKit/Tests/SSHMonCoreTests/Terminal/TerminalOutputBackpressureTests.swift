import Foundation
import XCTest
@testable import SSHMonCore

final class TerminalOutputBackpressureTests: XCTestCase {
    #if DEBUG
    func testExactHighWaterSuspendsBeforeRequestingNextEvent() async throws {
        let delivery = DispatchQueue(label: "terminal.test.exact.limit")
        delivery.suspend()
        var resumed = false
        defer { if !resumed { delivery.resume() } }
        let parked = expectation(description: "reader suspended before second next()")
        let coalescer = TerminalOutputCoalescer(highWaterBytes: 4, deliveryQueue: delivery)
        let first = AirTTYTerminalEvent.output(.init(bytes: Data([1, 2, 3, 4]), kind: .live, offsets: 0..<4, shellGeneration: 1))
        let next = AirTTYTerminalEvent.output(.init(bytes: Data([5]), kind: .live, offsets: 4..<5, shellGeneration: 1))
        let transport = FakeTerminalPTYTransport(script: [first, next])
        await transport.start(.new)
        let producer = Task {
            var events = transport.events.makeAsyncIterator()
            if case .output(let segment) = await events.next() {
                try await coalescer.enqueueWithBackpressure(segment.bytes)
            }
            try await coalescer.waitForCapacity { parked.fulfill() }
            return await events.next()
        }
        await fulfillment(of: [parked], timeout: 5)
        let remaining = await transport.remainingEventCount
        XCTAssertEqual(remaining, 1)
        XCTAssertEqual(coalescer.inFlightByteCount, 4)
        resumed = true
        delivery.resume()
        let received = try await producer.value
        XCTAssertEqual(received, next)
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
    }

    func testStoppedParserBoundsOversizedOutputAndStopsPullingScript() async throws {
        let limit = 2 * 1_024 * 1_024
        XCTAssertEqual(TerminalOutputCoalescer.defaultHighWaterBytes, limit)
        let delivery = DispatchQueue(label: "terminal.test.backpressure")
        delivery.suspend()
        var resumed = false
        defer { if !resumed { delivery.resume() } }
        let parked = expectation(description: "producer suspended at high water")
        parked.assertForOverFulfill = false
        let coalescer = TerminalOutputCoalescer(deliveryQueue: delivery)
        let (received, sink) = AsyncStream.makeStream(of: [UInt8].self)
        coalescer.setBatchHandler { [weak coalescer] batch in
            XCTAssertLessThanOrEqual(coalescer?.inFlightByteCount ?? Int.max, limit)
            sink.yield(batch)
        }

        let first = Data([1, 2, 3])
        let large = Data(repeating: 4, count: limit * 2)
        let last = Data([5, 6])
        let o1 = UInt64(first.count)
        let o2 = o1 + UInt64(large.count)
        let o3 = o2 + UInt64(last.count)
        let transport = FakeTerminalPTYTransport(script: [
            .output(.init(bytes: first, kind: .live, offsets: 0..<o1, shellGeneration: 1)),
            .output(.init(bytes: large, kind: .live, offsets: o1..<o2, shellGeneration: 1)),
            .output(.init(bytes: last, kind: .live, offsets: o2..<o3, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
        await transport.start(.new)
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
        resumed = true
        delivery.resume()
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
        var signaled = false
        defer { if !signaled { release.signal() } }
        let coalescer = TerminalOutputCoalescer(highWaterBytes: 4, deliveryQueue: delivery) { batch in
            if batch == [0, 1, 2, 3] {
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        }
        try await coalescer.enqueueWithBackpressure(Data([0, 1, 2, 3]))
        await fulfillment(of: [entered], timeout: 5)
        let producer = Task {
            try await coalescer.enqueueWithBackpressure(Data([4])) { parked.fulfill() }
        }
        await fulfillment(of: [parked], timeout: 5)
        XCTAssertEqual(coalescer.pendingByteCount, 0)
        XCTAssertEqual(coalescer.inFlightByteCount, 4)
        signaled = true
        release.signal()
        try await producer.value
        delivery.sync { coalescer.flushSynchronously() }
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
    }

    func testCancellationResetAndInvalidateReleaseParkedProducers() async throws {
        enum Stop: CaseIterable { case cancel, reset, invalidate }
        for stop in Stop.allCases {
            let delivery = DispatchQueue(label: "terminal.test.stop")
            delivery.suspend()
            defer { delivery.resume() }
            let coalescer = TerminalOutputCoalescer(highWaterBytes: 1, deliveryQueue: delivery)
            let parked = expectation(description: "suspended before \(stop)")
            let producer = Task {
                try await coalescer.enqueueWithBackpressure(Data([1, 2])) { parked.fulfill() }
            }
            await fulfillment(of: [parked], timeout: 5)
            switch stop {
            case .cancel: producer.cancel()
            case .reset: coalescer.reset()
            case .invalidate: coalescer.invalidate()
            }
            do {
                try await producer.value
                XCTFail("Expected cancellation after \(stop)")
            } catch is CancellationError {}
            XCTAssertEqual(coalescer.pendingByteCount, stop == .cancel ? 1 : 0)
            if stop == .reset {
                try await coalescer.enqueueWithBackpressure(Data([3]))
                XCTAssertEqual(coalescer.pendingByteCount, 1)
            }
        }
    }
}
