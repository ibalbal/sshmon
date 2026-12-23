import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// P2-11 patch D: a replaced netd answers a stale client instance with
/// helloRequired before running the request. The negotiator hellos again and
/// replays that request exactly once.
@MainActor
final class ConnectionControlHelloRequiredTests: XCTestCase {
    private let plan = "POST /v1/conn/plan"

    private func helloRequired(from instance: String) throws -> ConnectionScriptReply {
        let failure = AirTTYConnError(code: .helloRequired, message: "unknown client instance; send hello first", stage: .channel)
        var reply = try AttachmentWireFixture.errorReply(status: "428 Precondition Required", error: failure)
        reply.instance = instance
        return reply
    }

    private func connectedClient(_ server: ConnectionSocketScript) async throws -> ConnectionClient {
        await server.enqueue(scriptHello, try .hello(instance: "first"))
        await server.enqueue(plan, .response(body: try wireFixture("plan.response.json")))
        let client = ConnectionClient(transport: server)
        _ = try await client.plan(connectionTestTarget)
        return client
    }

    func testReplacedNetdRequestIsReplayedOnceAfterANewHello() async throws {
        let server = ConnectionSocketScript()
        let client = try await connectedClient(server)

        await server.enqueue(plan, try helloRequired(from: "second"))
        await server.enqueue(scriptHello, try .hello(instance: "second"))
        await server.enqueue(plan, .response(body: try wireFixture("plan.response.json")))
        _ = try await client.plan(connectionTestTarget)

        let counts = [await server.requestCount(scriptHello), await server.requestCount(plan)]
        XCTAssertEqual(counts, [2, 3])
        let replayed = try await server.request(plan, index: 2)
        let rejected = try await server.request(plan, index: 1)
        XCTAssertEqual(replayed.body, rejected.body)
        await server.stop()
    }

    func testSecondHelloRequiredIsThrownWithoutAnotherReplay() async throws {
        let server = ConnectionSocketScript()
        let client = try await connectedClient(server)

        await server.enqueue(plan, try helloRequired(from: "second"))
        await server.enqueue(scriptHello, try .hello(instance: "second"))
        await server.enqueue(plan, try helloRequired(from: "second"))
        do {
            let unexpected = try await client.plan(connectionTestTarget)
            XCTFail("plan succeeded after a repeated helloRequired: \(unexpected)")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .helloRequired)
            XCTAssertTrue(error.retryable)
        }

        let counts = [await server.requestCount(scriptHello), await server.requestCount(plan)]
        XCTAssertEqual(counts, [2, 3], "the request was replayed more than once")
        await server.stop()
    }
}
