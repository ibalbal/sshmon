#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionBarrierBudgetTests: XCTestCase {
    func testProductionReaderChargesAllControlBarriersAndOutputTogether() async throws {
        let presence = AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive",
            controllerDeviceName: String(repeating: "台", count: 42_000)
        )
        let script: [AirTTYTerminalEvent] = [
            .attached(makeTestAttachedInfo()), .output(makeOutputSegment("hello", at: 0)),
            .streamGap(resumeAt: 10), .replayEnded(at: 10), .shellReplaced(generation: 2),
            .routeChanged(makeTestRoute()), .controlChanged(presence),
            .controlDenied(reason: "a\n\"b", kind: .write),
            .reconnecting(attempt: 2, retryInSeconds: 3), .reconnected, .input(.queued(totalBytes: 5)),
            .daemonRestarting, .reconnectFailed(AirTTYConnError(code: .timedOut, message: "late")),
            .ended(exitCode: 0, error: nil)
        ]
        let expected = try script.reduce(0) { try $0 + $1.validatedBufferedByteCost() }
        let transport = FakeTerminalPTYTransport(script: script)
        let driver = TerminalSessionParserDriver(
            id: UUID(), stateGuard: TerminalStateGuard(), transport: transport, plugins: [],
            initialSize: TerminalSize(cols: 80, rows: 24), platformCallbacks: .init(),
            scheduler: ManualTerminalSessionScheduler(), framePublishInterval: .milliseconds(16),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), restorationMode: .automatic,
            dateProvider: { Date() }, serializeStateOverride: nil
        )
        let coalescer = TerminalOutputCoalescer(highWaterBytes: expected, deliveryQueue: driver.parserQueue)
        driver.parserQueue.suspend()
        // The reader returns only after admitting .ended. No parser work can have run yet.
        await TerminalSessionTransportWriter.runEventReader(
            transport: transport, openingIntent: .new, coalescer: coalescer, driver: driver, permit: AirTTYTerminalStartPermit.standalone(.new)!
        )
        XCTAssertEqual(coalescer.inFlightBarrierCount, script.count - 1)
        XCTAssertEqual(coalescer.inFlightByteCount, expected)
        let attempted = TestAsyncGate()
        let next = Task {
            try await coalescer.waitForCapacity { attempted.signal() }
            if coalescer.inFlightBarrierCount == script.count - 1 {
                XCTFail("Reader could pull more data at the exact L3 limit")
            }
            attempted.signal()
        }
        await attempted.wait()
        driver.parserQueue.resume()
        try await next.value
        await coalescer.waitUntilDrained()
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
        driver.shutdownOnDeinit()
    }

    func testBarrierWaitsForWholeCostWhenOnlyOneByteIsFree() async throws {
        let queue = DispatchQueue(label: "terminal.test.control.cost")
        let coalescer = TerminalOutputCoalescer(highWaterBytes: 32, deliveryQueue: queue)
        queue.suspend()
        var resumed = false
        defer { if !resumed { queue.resume() } }
        try await coalescer.enqueueSegmentWithBackpressure(
            .init(bytes: Data(repeating: 65, count: 31), kind: .live, offsets: 0..<31, shellGeneration: 1)
        )
        let attempted = TestAsyncGate()
        let producer = Task {
            try await coalescer.enqueueBarrierWithBackpressure(costBytes: 2, onSuspend: { attempted.signal() }) {}
            attempted.signal()
        }
        // Synchronize both the parked path and the erroneous immediate-admission path.
        await attempted.wait()
        XCTAssertEqual(coalescer.inFlightByteCount, 31)
        XCTAssertEqual(coalescer.inFlightBarrierCount, 0)
        resumed = true
        queue.resume()
        try await producer.value
        await coalescer.waitUntilDrained()
        XCTAssertEqual(coalescer.inFlightByteCount, 0)
    }

    func testOversizedControlEndsWithOrderedProtocolErrorInsteadOfNormalEOF() async {
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo()), .output(makeOutputSegment("hello", at: 0)),
            .controlDenied(reason: String(repeating: "x", count: AirTTYStreamBudget.maxSingleEventBytes), kind: .write),
            .ended(exitCode: 0, error: nil)
        ])
        let session = TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), plugins: [],
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        session.start()
        let ended = await waitUntil(session) {
            if case .ended = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(session.metrics.parsedOffset, 5)
        guard case .ended(nil, let error?) = session.state.link else {
            return XCTFail("Invalid control frame must terminate with a protocol error")
        }
        XCTAssertEqual(error.code, .internal)
        XCTAssertFalse(error.retryable)
        let detachCalls = await transport.calls.filter { $0 == .detach }
        XCTAssertEqual(detachCalls.count, 1)
    }
}
#endif
