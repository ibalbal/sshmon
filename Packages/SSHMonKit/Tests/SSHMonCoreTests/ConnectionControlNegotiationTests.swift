import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionControlNegotiationTests: XCTestCase {
    private let plan = "POST /v1/conn/plan"

    func testFirstSSEAndConcurrentJSONShareOneHelloAndVersionAllRequests() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "first"))
        let count = 12
        for _ in 0..<count {
            await server.enqueue(plan, .response(body: try wireFixture("plan.response.json")))
        }
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        await server.enqueue(scriptUpgrade("sftp"), try sftpReadyReply(server, epoch: "first"))
        let client = ConnectionClient(transport: server)
        try await withThrowingTaskGroup(of: AirTTYRoutePlan.self) { group in
            for _ in 0..<count {
                group.addTask { try await client.plan(connectionTestTarget) }
            }
            for try await result in group { XCTAssertFalse(result.candidates.isEmpty) }
        }
        let sftp = try await client.openSFTP(
            connectionTestTarget, interactive: false, requestContext: .init(source: .foreground)
        )
        let negotiated = await client.protocolState.hello?.protocol.capabilities ?? []
        XCTAssertTrue(negotiated.contains("pty.replayUntil"))
        XCTAssertTrue(negotiated.contains("pty.outputGeneration"))
        XCTAssertTrue(negotiated.contains("pty.outputSize"))
        XCTAssertTrue(negotiated.contains("pty.resumeIntent"))
        XCTAssertTrue(negotiated.contains("pty.closeRequest"))
        XCTAssertTrue(negotiated.contains("conn.credentialSplit"))
        for (key, expected) in [(scriptHello, 1), (scriptEvents, 1), (plan, count), (scriptTicket, 1),
                                (scriptUpgrade("sftp"), 1)] {
            for index in 0..<expected {
                let request = try await withAirTTYTestDeadline(key) {
                    try await server.request(key, index: index)
                }
                let version = request.headers["airtty-protocol"]
                XCTAssertEqual(version, "2.0")
                if key == scriptHello {
                    XCTAssertEqual(request.headers["airtty-client"], "app")
                }
                let route = key.prefix(while: { $0 != "?" })
                print("ConnectionClient \(route) airtty-protocol: \(version ?? "missing") upgrade: \(request.headers["upgrade"] ?? "-")")
            }
            let recorded = await server.requestCount(key)
            XCTAssertEqual(recorded, expected)
        }
        await sftp.close()
        await server.stop()
    }

    func testOldNetdWrongVersionMissingCapabilityAndOldAppStopBeforeSSEOrBusiness() async throws {
        var old = AirTTYProtocolHandshake.local
        old.protocolVersion = "0.9"
        old.minProtocolVersion = "0.8"
        func handshakeWithout(_ excluded: [String]) -> AirTTYProtocolHandshake {
            var value = AirTTYProtocolHandshake.local
            value.capabilities = AirTTYProtocolHandshake.baseline.filter { !excluded.contains($0) }
            return value
        }
        let cases: [(ConnectionScriptReply, AirTTYUpgrade.Target, [String]?)] = [
            (.legacyNetd, .localNetd, nil),
            (try .hello(instance: "old", handshake: old), .localNetd, nil),
            (try .hello(instance: "missing-gen", handshake: handshakeWithout(["pty.shellGeneration"])), .localNetd, ["pty.shellGeneration"]),
            (try .hello(instance: "missing-replay", handshake: handshakeWithout(["pty.replayUntil"])), .localNetd, ["pty.replayUntil"]),
            (try .hello(instance: "missing-outgen", handshake: handshakeWithout(["pty.outputGeneration"])), .localNetd, ["pty.outputGeneration"]),
            (try .hello(instance: "missing-outsize", handshake: handshakeWithout(["pty.outputSize"])), .localNetd, ["pty.outputSize"]),
            (try .hello(instance: "missing-resume-intent", handshake: handshakeWithout(["pty.resumeIntent"])), .localNetd, ["pty.resumeIntent"]),
            (try .hello(instance: "missing-close-req", handshake: handshakeWithout(["pty.closeRequest"])), .localNetd, ["pty.closeRequest"]),
            (try .hello(instance: "missing-cred-split", handshake: handshakeWithout(["conn.credentialSplit"])), .localNetd, ["conn.credentialSplit"]),
            (try .hello(instance: "missing-both", handshake: handshakeWithout(["pty.replayUntil", "pty.outputGeneration"])),
             .localNetd, ["pty.replayUntil", "pty.outputGeneration"]),
            (.response(status: "412 Precondition Failed", body: try wireFixture("p2-11/error.upgradeRequired.app.json")), .app, nil),
        ]
        for (reply, target, missing) in cases {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptHello, reply)
            let client = ConnectionClient(transport: server)
            let updates = await client.protocolUpdates()
            let state = try await nextAirTTYTestEvent(updates, "upgrade required") {
                if case .upgradeRequired = $0 { return true }
                return false
            }
            guard case .upgradeRequired(let failure) = state else { return XCTFail("not terminal") }
            XCTAssertEqual(failure.code, .upgradeRequired)
            XCTAssertFalse(failure.retryable)
            XCTAssertEqual(failure.upgrade?.target, target)
            if let missing { XCTAssertEqual(failure.upgrade?.missingCapabilities, missing) }
            let terminal = try await nextAirTTYTestEvent(await client.events.updates(), "SSE stopped") {
                $0.protocolError != nil
            }
            XCTAssertEqual(terminal.protocolError, failure)
            for _ in 0..<3 {
                do {
                    let result = try await client.plan(connectionTestTarget)
                    XCTFail("unexpected plan \(result)")
                } catch let error as AirTTYConnError {
                    XCTAssertEqual(error, failure)
                }
            }
            let hellos = await server.requestCount(scriptHello)
            let subscriptions = await server.requestCount(scriptEvents)
            let attempts = await server.requestCount(plan)
            XCTAssertEqual([hellos, subscriptions, attempts], [1, 0, 0])
            print("control target=\(target) missing=\(missing ?? []) hello=\(hellos) SSE=\(subscriptions) plan=\(attempts)")
            await server.stop()
        }
    }

    func testEpochReplacementNegotiatesAgainBeforePublishingNewSSE() async throws {
        let server = ConnectionSocketScript()
        var future = AirTTYProtocolHandshake.local
        future.protocolVersion = "2.1"
        await server.enqueue(scriptHello, try .hello(instance: "before", handshake: future))
        await server.enqueue(scriptEvents, .stream(epoch: "before"))
        let client = ConnectionClient(transport: server)
        let first = try await server.request(scriptEvents)
        try await first.waitForResponseComplete()
        let states = await client.protocolUpdates()
        let before = await client.protocolState
        guard case .degraded(let oldHello) = before else { return XCTFail("expected degraded") }
        XCTAssertEqual(oldHello.instanceId, "before")
        await server.enqueue(scriptEvents, .stream(epoch: "after"))
        first.close()
        let observed = try await withAirTTYTestDeadline("new SSE hello") {
            var observed: [AirTTYControlProtocolState] = []
            for await state in states {
                observed.append(state)
                if state.hello?.instanceId == "after" { break }
            }
            return observed
        }
        let current = await client.protocolState
        guard case .compatible(let hello) = current else { return XCTFail("expected compatible") }
        XCTAssertEqual(hello.instanceId, "after")
        XCTAssertEqual(observed, [before, .unnegotiated, .negotiating, current])
        let count = await server.requestCount(scriptHello)
        XCTAssertEqual(count, 2)
        print("SSE epoch=before->after hello=\(count) degraded->unnegotiated->negotiating->compatible")
        await server.stop()
    }

    func testInstanceChangeOnBusinessResponseRechecksCapabilitiesWithoutReplaying() async throws {
        for dropped in ["pty.replayFrom", "pty.replayUntil", "pty.outputGeneration", "pty.outputSize", "pty.resumeIntent", "pty.closeRequest", "conn.credentialSplit"] {
            let server = ConnectionSocketScript()
            let http = AirTTYConnectionHTTP(transport: server)
            var response = ConnectionScriptReply.response(status: "204 No Content")
            response.instance = "other"
            var reduced = AirTTYProtocolHandshake.local
            reduced.capabilities?.removeAll { $0 == dropped }
            await server.enqueue(scriptHello, try .hello(instance: "initial"))
            await server.enqueue(scriptHello, try .hello(instance: "other", handshake: reduced))
            let path = "/v1/conn/environment"
            await server.enqueue("POST " + path, response)
            do {
                try await http.empty("POST", path)
                XCTFail("The new process did not offer \(dropped)")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error.upgrade?.target, .localNetd)
                XCTAssertEqual(error.upgrade?.missingCapabilities, [dropped])
            }
            let count = await server.requestCount("POST " + path)
            let hellos = await server.requestCount(scriptHello)
            XCTAssertEqual([count, hellos], [1, 2])
            await server.stop()
        }
    }

    func testPeerUpgradeFailurePreservesTargetAndDoesNotDisableLocalControl() async throws {
        let server = ConnectionSocketScript()
        let http = AirTTYConnectionHTTP(transport: server)
        let data = try wireFixture("p2-11/error.upgradeRequired.peerNetd.json")
        await server.enqueue(scriptTicket, .response(status: "412 Precondition Failed", body: data))
        await server.enqueue(scriptTicket, .response(status: "204 No Content"))
        do {
            try await http.empty("POST", "/v1/conn/ticket")
            XCTFail("expected peer error")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.upgrade?.target, .peerNetd)
            XCTAssertEqual(error.stage, .peer)
            XCTAssertEqual(error, try JSONDecoder().decode(AirTTYConnError.self, from: data))
        }
        try await http.empty("POST", "/v1/conn/ticket")
        let count = await server.requestCount(scriptHello)
        XCTAssertEqual(count, 1)
        await server.stop()
    }

    func testUnavailableHelloUsesExistingSSERecovery() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "recovered"))
        let transport = InitiallyUnavailable(server: server)
        let http = AirTTYConnectionHTTP(transport: transport)
        let store = ConnectionEventStore(http: http) { delay in
            XCTAssertEqual(delay, .milliseconds(250))
        }
        let states = await http.negotiator.updates()
        await store.start()
        let recorded = try await withAirTTYTestDeadline("SSE recovers from hello socket failure") {
            var recorded: [AirTTYControlProtocolState] = []
            for await state in states {
                recorded.append(state)
                if state.hello != nil { break }
            }
            return recorded
        }
        let current = await http.negotiator.state
        XCTAssertEqual(recorded, [.unnegotiated, .negotiating, .unreachable, .negotiating, current])
        let subscription = try await withAirTTYTestDeadline("restored SSE") {
            try await server.request(scriptEvents)
        }
        XCTAssertEqual(subscription.headers["airtty-protocol"], "2.0")
        await server.stop()
    }
}

actor InitiallyUnavailable: ConnectionTransport {
    private let server: ConnectionSocketScript
    private var first = true

    init(server: ConnectionSocketScript) { self.server = server }

    func connect() async throws -> FileDescriptorStream {
        if first {
            first = false
            throw AirTTYSocketError.unavailable
        }
        return try await server.connect()
    }
}
