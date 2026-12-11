import SSHMonTestSupport
import XCTest

@MainActor
final class ConnectionTestDeadlineTests: XCTestCase {
    func testDeadlineKeepsTimeoutWhenUnblockingCancelsTheOperation() async {
        let (started, ready) = AsyncStream<Void>.makeStream()
        let (blocked, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let read = Task {
            ready.yield(())
            ready.finish()
            for await _ in blocked {}
            try Task.checkCancellation()
        }
        defer { read.cancel() }

        let limit: Duration = .milliseconds(10)
        do {
            try await nextAirTTYTestEvent(started, "start blocked read")
            try await withAirTTYTestDeadline("blocked read", timeout: limit, unblock: { read.cancel() }) {
                try await read.value
            }
            XCTFail("The blocked read must time out")
        } catch AirTTYTestWaitError.timeout(let label, let elapsed) {
            XCTAssertEqual(label, "blocked read")
            XCTAssertGreaterThanOrEqual(elapsed, limit)
            XCTAssertTrue(read.isCancelled)
        } catch {
            XCTFail("Expected the watchdog timeout, got \(error)")
        }
    }

    func testOperationCancellationIsReportedWithoutWaitingForTheDeadline() async {
        do {
            try await withAirTTYTestDeadline("cancelled operation") {
                throw CancellationError()
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected cancellation, got \(error)")
        }
    }

    func testParentCancellationIsReportedWithoutCallingItAStreamEnd() async throws {
        let (events, producer) = AsyncStream<Bool>.makeStream()
        let (started, ready) = AsyncStream<Void>.makeStream()
        defer { producer.finish() }
        let wait = Task {
            try await nextAirTTYTestEvent(events, "external cancellation") { _ in
                ready.yield(())
                return false
            }
        }
        defer { wait.cancel() }
        producer.yield(false)
        try await nextAirTTYTestEvent(started, "start stream wait")
        wait.cancel()
        do {
            _ = try await wait.value
            XCTFail("Expected parent cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected parent cancellation, got \(error)")
        }
    }
}
