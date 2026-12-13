import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionEventBackoffTests: XCTestCase {
    func testSSERetryDoublesCapsAndResetsAfterSuccessfulConnection() async throws {
        let server = ConnectionSocketScript()
        let unavailable = ConnectionScriptReply.response(status: "503 Service Unavailable")
        for _ in 0..<7 { await server.enqueue(scriptEvents, unavailable) }
        await server.enqueue(scriptEvents, ConnectionScriptReply(
            wireData: ConnectionScriptReply.stream(epoch: "backoff").wireData + Data("0\r\n\r\n".utf8), instance: "backoff"
        ))
        await server.enqueue(scriptEvents, unavailable)

        let expected: [Duration] = [
            .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2),
            .seconds(4), .seconds(5), .seconds(5), .milliseconds(250), .milliseconds(500),
        ]
        let recorder = SSERetryRecorder(count: expected.count)
        let store = ConnectionEventStore(http: AirTTYConnectionHTTP(transport: server)) { delay in
            try await recorder.sleep(delay)
        }
        await store.start()

        let recorded = try await withAirTTYTestDeadline("SSE retry delay sequence") {
            var delays: [Duration] = []
            for await delay in recorder.delays { delays.append(delay) }
            return delays
        }
        XCTAssertEqual(recorded, expected)
        let requests = await server.requestCount(scriptEvents)
        XCTAssertEqual(requests, expected.count)
        await server.stop()
    }
}

private actor SSERetryRecorder {
    nonisolated let delays: AsyncStream<Duration>
    private let continuation: AsyncStream<Duration>.Continuation
    private var remaining: Int

    init(count: Int) {
        (delays, continuation) = AsyncStream.makeStream()
        remaining = count
    }

    func sleep(_ delay: Duration) throws {
        continuation.yield(delay)
        remaining -= 1
        if remaining == 0 {
            continuation.finish()
            throw CancellationError()
        }
    }
}
