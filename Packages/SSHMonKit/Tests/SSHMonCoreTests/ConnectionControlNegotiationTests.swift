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
        await server.enqueue(scriptUpgrade("sftp"), .upgrade())
        let client = ConnectionClient(transport: server)
        try await withThrowingTaskGroup(of: AirTTYRoutePlan.self) { group in
            for _ in 0..<count {
                group.addTask { try await client.plan(connectionTestTarget) }
            }
            for try await result in group { XCTAssertFalse(result.candidates.isEmpty) }
        }
        let sftp = try await client.openSFTP(
            connectionTestTarget, interactive: false, requestContext: .init(source: .background)
        )
        for (key, expected) in [(scriptHello, 1), (scriptEvents, 1), (plan, count), (scriptTicket, 1),
                                (scriptUpgrade("sftp"), 1)] {
            for index in 0..<expected {
                let request = try await withAirTTYTestDeadline(key) {
                    try await server.request(key, index: index)
                }
                let version = request.headers["airtty-protocol"]
                XCTAssertEqual(version, "1.0")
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
        var missing = AirTTYProtocolHandshake.local
        missing.capabilities = AirTTYProtocolHandshake.baseline.filter { $0 != "pty.shellGeneration" }
        let cases: [(ConnectionScriptReply, AirTTYUpgrade.Target, [String]?)] = [
            (.legacyNetd, .localNetd, nil),
            (try .hello(instance: "old", handshake: old), .localNetd, nil),
            (try .hello(instance: "missing", handshake: missing), .localNetd, ["pty.shellGeneration"]),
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
        future.protocolVersion = "1.1"
        await server.enqueue(scriptHello, try .hello(instance: "before", handshake: future))
        await server.enqueue(scriptEvents, .stream(epoch: "before"))
        let client = ConnectionClient(transport: server)
        let first = try await server.request(scriptEvents)
        let states = await client.protocolUpdates()
        let before = await client.protocolState
        guard case .degraded(let oldHello) = before else { return XCTFail("expected degraded") }
        XCTAssertEqual(oldHello.instanceId, "before")
        await server.enqueue(scriptEvents, .stream(epoch: "after"))
        first.socket.close()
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
        let server = ConnectionSocketScript()
        let http = AirTTYConnectionHTTP(transport: server)
        var response = ConnectionScriptReply.response(status: "204 No Content")
        response.instance = "other"
        var reduced = AirTTYProtocolHandshake.local
        reduced.capabilities?.removeAll { $0 == "pty.replayFrom" }
        await server.enqueue(scriptHello, try .hello(instance: "initial"))
        await server.enqueue(scriptHello, try .hello(instance: "other", handshake: reduced))
        let path = "/v1/conn/environment"
        await server.enqueue("POST " + path, response)
        do {
            try await http.empty("POST", path)
            XCTFail("The new process did not offer pty.replayFrom")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.upgrade?.target, .localNetd)
            XCTAssertEqual(error.upgrade?.missingCapabilities, ["pty.replayFrom"])
        }
        let count = await server.requestCount("POST " + path)
        let hellos = await server.requestCount(scriptHello)
        XCTAssertEqual([count, hellos], [1, 2])
        await server.stop()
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
        XCTAssertEqual(subscription.headers["airtty-protocol"], "1.0")
        await server.stop()
    }

    func testRenegotiateExitsLocalNetdUpgradeAndReestablishesSSE() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptHello, .legacyNetd)
        let client = ConnectionClient(transport: server)

        let terminalState = try await nextAirTTYTestEvent(await client.protocolUpdates(), "localNetd upgrade") {
            if case .upgradeRequired = $0 { return true }
            return false
        }
        guard case .upgradeRequired(let failure) = terminalState else { return XCTFail("expected upgradeRequired") }
        XCTAssertEqual(failure.upgrade?.target, .localNetd)

        let stoppedEvents = try await nextAirTTYTestEvent(await client.events.updates(), "SSE stopped for upgrade") {
            $0.protocolError == failure && $0.link == .down
        }
        XCTAssertEqual(stoppedEvents.protocolError, failure)

        // Upgrade server script to a compatible netd; without renegotiate(), zero requests are sent.
        let boundary = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": "upgraded"])
        let snapshot = sseBytes("snapshot", "upgraded:0", boundary)
            + sseBytes("snapshotEnd", "upgraded:0", boundary)
        await server.enqueue(scriptHello, try .hello(instance: "upgraded"))
        await server.enqueue(scriptEvents, .stream(epoch: "upgraded", snapshot))
        await server.enqueue(plan, .response(body: try wireFixture("plan.response.json")))

        // Without renegotiate(), repeated business calls fail immediately with zero socket traffic.
        for _ in 0..<3 {
            do {
                let unexpected = try await client.plan(connectionTestTarget)
                XCTFail("unexpected plan before renegotiate: \(unexpected)")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error, failure)
            }
        }
        do {
            let unexpected = try await client.trust.list()
            XCTFail("unexpected trust list before renegotiate: \(unexpected)")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, failure)
        }
        let idleCounts = [
            await server.requestCount(scriptHello),
            await server.requestCount(scriptEvents),
            await server.requestCount(plan),
            await server.requestCount("GET /v1/conn/trust"),
        ]
        XCTAssertEqual(idleCounts, [1, 0, 0, 0])

        let updates = await client.protocolUpdates()
        let eventUpdates = await client.events.updates()
        let hello = try await client.renegotiate()
        XCTAssertEqual(hello.instanceId, "upgraded")

        let observed = try await withAirTTYTestDeadline("renegotiate state transitions") {
            var states: [AirTTYControlProtocolState] = []
            for await state in updates {
                states.append(state)
                if state == .compatible(hello) { break }
            }
            return states
        }
        XCTAssertEqual(observed, [.upgradeRequired(failure), .unnegotiated, .negotiating, .compatible(hello)])
        let currentState = await client.protocolState
        XCTAssertEqual(currentState, .compatible(hello))

        let sseRequest = try await withAirTTYTestDeadline("re-established SSE") {
            try await server.request(scriptEvents)
        }
        XCTAssertEqual(sseRequest.headers["airtty-protocol"], "1.0")
        let liveEvents = try await nextAirTTYTestEvent(eventUpdates, "SSE live after renegotiate") {
            $0.protocolError == nil && $0.link == .up(epoch: "upgraded")
        }
        XCTAssertNil(liveEvents.protocolError)
        XCTAssertEqual(liveEvents.link, .up(epoch: "upgraded"))

        let planned = try await client.plan(connectionTestTarget)
        XCTAssertFalse(planned.candidates.isEmpty)

        // Calling renegotiate() when already compatible behaves like ensure() and sends no extra hello.
        let cached = try await client.renegotiate()
        XCTAssertEqual(cached, hello)
        let finalCounts = [
            await server.requestCount(scriptHello),
            await server.requestCount(scriptEvents),
            await server.requestCount(plan),
        ]
        XCTAssertEqual(finalCounts, [2, 1, 1])
        print("renegotiate localNetd->compatible hello=\(finalCounts[0]) SSE=\(finalCounts[1]) plan=\(finalCounts[2])")
        await server.stop()
    }

    func testRenegotiateDoesNotRetryAppUpgradeTarget() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(
            scriptHello,
            .response(status: "412 Precondition Failed", body: try wireFixture("p2-11/error.upgradeRequired.app.json"))
        )
        let client = ConnectionClient(transport: server)

        let terminalState = try await nextAirTTYTestEvent(await client.protocolUpdates(), "app upgrade") {
            if case .upgradeRequired = $0 { return true }
            return false
        }
        guard case .upgradeRequired(let failure) = terminalState else { return XCTFail("expected upgradeRequired") }
        XCTAssertEqual(failure.upgrade?.target, .app)
        _ = try await nextAirTTYTestEvent(await client.events.updates(), "SSE stopped for app upgrade") {
            $0.protocolError == failure
        }

        await server.enqueue(scriptHello, try .hello(instance: "should-not-be-called"))
        do {
            let unexpected = try await client.renegotiate()
            XCTFail("expected app upgrade error, got \(unexpected)")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, failure)
        }

        let currentState = await client.protocolState
        XCTAssertEqual(currentState, .upgradeRequired(failure))
        let counts = [await server.requestCount(scriptHello), await server.requestCount(scriptEvents)]
        XCTAssertEqual(counts, [1, 0])
        print("renegotiate app target skipped: hello=\(counts[0]) SSE=\(counts[1])")
        await server.stop()
    }

    func testConcurrentRenegotiateSendsSingleHello() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptHello, .legacyNetd)
        let transport = HeldSecondConnectTransport(server: server)
        let client = ConnectionClient(transport: transport)

        _ = try await nextAirTTYTestEvent(await client.protocolUpdates(), "localNetd upgrade") {
            if case .upgradeRequired = $0 { return true }
            return false
        }
        _ = try await nextAirTTYTestEvent(await client.events.updates(), "SSE stopped") {
            $0.protocolError != nil
        }

        await server.enqueue(scriptHello, try .hello(instance: "concurrent-upgraded"))
        await server.enqueue(scriptEvents, .stream(epoch: "concurrent-upgraded"))

        let first = Task { try await client.renegotiate() }
        try await withAirTTYTestDeadline("first renegotiate enters connect") {
            await transport.waitForHeldConnect()
        }
        let (joined, notifyJoined) = AsyncStream<Void>.makeStream()
        await client.negotiator.observeFlightJoin { notifyJoined.yield() }
        let second = Task { try await client.renegotiate() }
        try await withAirTTYTestDeadline("second renegotiate joins in-flight hello") {
            for await _ in joined { break }
        }
        await client.negotiator.observeFlightJoin(nil)
        notifyJoined.finish()
        await transport.releaseHeldConnect()

        let (helloA, helloB) = try await (first.value, second.value)
        XCTAssertEqual(helloA.instanceId, "concurrent-upgraded")
        XCTAssertEqual(helloB, helloA)
        _ = try await withAirTTYTestDeadline("SSE re-established after concurrent renegotiate") {
            try await server.request(scriptEvents)
        }
        let recoveredEvents = try await nextAirTTYTestEvent(await client.events.updates(), "protocolError cleared") {
            $0.protocolError == nil
        }
        XCTAssertNil(recoveredEvents.protocolError)
        let helloCount = await server.requestCount(scriptHello)
        let connectCount = await transport.connectCount
        XCTAssertEqual(helloCount, 2)
        XCTAssertEqual(connectCount, 3) // 1 initial 404 hello + 1 shared renegotiate hello + 1 re-established SSE
        print("concurrent renegotiate x2 -> total hello=\(helloCount) connects=\(connectCount)")
        await server.stop()
    }

    func testRenegotiateInOtherStatesAndFakeConnectionService() async throws {
        let server = ConnectionSocketScript()
        let transport = InitiallyUnavailable(server: server)
        let http = AirTTYConnectionHTTP(transport: transport)

        // Unnegotiated -> unreachable after first failure -> renegotiate succeeds like ensure().
        do {
            let unexpected = try await http.renegotiate()
            XCTFail("expected unavailable on first connect, got \(unexpected)")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .daemonUnavailable)
        }
        let unreachable = await http.negotiator.state
        XCTAssertEqual(unreachable, .unreachable)

        let hello = try await http.renegotiate()
        let compatible = await http.negotiator.state
        XCTAssertEqual(compatible, .compatible(hello))
        let second = try await http.renegotiate()
        XCTAssertEqual(second, hello)
        let hellos = await server.requestCount(scriptHello)
        XCTAssertEqual(hellos, 1)
        await server.stop()

        // FakeConnectionService sync: localNetd recovers, app throws without incrementing count.
        let fake = FakeConnectionService()
        let localUpgrade = AirTTYConnError(
            code: .upgradeRequired, message: "connection.upgrade.localNetd", stage: .channel,
            upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "1.0")
        )
        fake.enqueueError(localUpgrade, for: .plan)
        do {
            _ = try await fake.plan(connectionTestTarget)
            XCTFail("expected localNetd upgrade")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, localUpgrade)
        }
        XCTAssertEqual(fake.protocolState, .upgradeRequired(localUpgrade))
        let fakeHello = try await fake.renegotiate()
        XCTAssertEqual(fake.recordedRenegotiateCount, 1)
        XCTAssertEqual(fake.protocolState, .compatible(fakeHello))
        _ = try await fake.plan(connectionTestTarget)
        // Compatible state behaves like ensure().
        _ = try await fake.renegotiate()
        XCTAssertEqual(fake.recordedRenegotiateCount, 1)

        let appUpgrade = AirTTYConnError(
            code: .upgradeRequired, message: "connection.upgrade.app", stage: .channel,
            upgrade: AirTTYUpgrade(target: .app, requiredVersion: "2.0")
        )
        fake.scriptProtocolState(.upgradeRequired(appUpgrade))
        do {
            _ = try await fake.renegotiate()
            XCTFail("expected app upgrade")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, appUpgrade)
        }
        XCTAssertEqual(fake.recordedRenegotiateCount, 1)
        XCTAssertEqual(fake.protocolState, .upgradeRequired(appUpgrade))
    }

    func testRenegotiateRecoveringToDegradedRestartsSSEAndClearsProtocolError() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptHello, .legacyNetd)
        let client = ConnectionClient(transport: server)

        let terminalState = try await nextAirTTYTestEvent(await client.protocolUpdates(), "localNetd upgrade") {
            if case .upgradeRequired = $0 { return true }
            return false
        }
        guard case .upgradeRequired(let failure) = terminalState else { return XCTFail("expected upgradeRequired") }
        _ = try await nextAirTTYTestEvent(await client.events.updates(), "SSE stopped for upgrade") {
            $0.protocolError == failure && $0.link == .down
        }

        var newerMinor = AirTTYProtocolHandshake.local
        newerMinor.protocolVersion = "1.1"
        let boundary = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": "degraded-upgraded"])
        let snapshot = sseBytes("snapshot", "degraded-upgraded:0", boundary)
            + sseBytes("snapshotEnd", "degraded-upgraded:0", boundary)
        await server.enqueue(scriptHello, try .hello(instance: "degraded-upgraded", handshake: newerMinor))
        await server.enqueue(scriptEvents, .stream(epoch: "degraded-upgraded", snapshot))

        let updates = await client.protocolUpdates()
        let eventUpdates = await client.events.updates()
        let hello = try await client.renegotiate()
        XCTAssertEqual(hello.instanceId, "degraded-upgraded")

        let observed = try await withAirTTYTestDeadline("degraded renegotiate transitions") {
            var states: [AirTTYControlProtocolState] = []
            for await state in updates {
                states.append(state)
                if state == .degraded(hello) { break }
            }
            return states
        }
        XCTAssertEqual(observed, [.upgradeRequired(failure), .unnegotiated, .negotiating, .degraded(hello)])

        let liveEvents = try await nextAirTTYTestEvent(eventUpdates, "SSE live after degraded renegotiate") {
            $0.protocolError == nil && $0.link == .up(epoch: "degraded-upgraded")
        }
        XCTAssertNil(liveEvents.protocolError)
        XCTAssertEqual(liveEvents.link, .up(epoch: "degraded-upgraded"))
        let counts = [await server.requestCount(scriptHello), await server.requestCount(scriptEvents)]
        XCTAssertEqual(counts, [2, 1])
        await server.stop()
    }

    func testStopCancelsProtocolObserverAndPreventsRestartOnRenegotiate() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptHello, .legacyNetd)
        let client = ConnectionClient(transport: server)

        _ = try await nextAirTTYTestEvent(await client.protocolUpdates(), "localNetd upgrade") {
            if case .upgradeRequired = $0 { return true }
            return false
        }
        _ = try await nextAirTTYTestEvent(await client.events.updates(), "SSE stopped for upgrade") {
            $0.protocolError != nil
        }

        await client.events.stop()

        await server.enqueue(scriptHello, try .hello(instance: "stopped-upgraded"))
        await server.enqueue(scriptEvents, .stream(epoch: "stopped-upgraded"))
        await server.enqueue(plan, .response(body: try wireFixture("plan.response.json")))

        let hello = try await client.renegotiate()
        XCTAssertEqual(hello.instanceId, "stopped-upgraded")
        let planned = try await client.plan(connectionTestTarget)
        XCTAssertFalse(planned.candidates.isEmpty)

        let sseCount = await server.requestCount(scriptEvents)
        XCTAssertEqual(sseCount, 0)
        await server.stop()
    }

    func testUpgradeDuringLiveSSERecoversWithSingleReaderAfterRenegotiate() async throws {
        let server = ConnectionSocketScript()
        let boundaryV1 = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": "live-v1"])
        let snapshotV1 = sseBytes("snapshot", "live-v1:0", boundaryV1)
            + sseBytes("snapshotEnd", "live-v1:0", boundaryV1)
        await server.enqueue(scriptHello, try .hello(instance: "live-v1"))
        await server.enqueue(scriptEvents, .stream(epoch: "live-v1", snapshotV1))
        let client = ConnectionClient(transport: server)

        let eventUpdates = await client.events.updates()
        _ = try await nextAirTTYTestEvent(eventUpdates, "initial live SSE") {
            $0.protocolError == nil && $0.link == .up(epoch: "live-v1")
        }

        await server.enqueue(
            plan,
            .response(status: "412 Precondition Failed", body: try wireFixture("p2-11/error.upgradeRequired.localNetd.json"))
        )
        let failure: AirTTYConnError
        do {
            let unexpected = try await client.plan(connectionTestTarget)
            XCTFail("expected 412 upgradeRequired, got \(unexpected)")
            return
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .upgradeRequired)
            XCTAssertEqual(error.upgrade?.target, .localNetd)
            failure = error
        }

        _ = try await nextAirTTYTestEvent(eventUpdates, "live SSE stopped for upgrade") {
            $0.protocolError == failure && $0.link == .down
        }

        let boundaryV2 = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": "live-v2"])
        let snapshotV2 = sseBytes("snapshot", "live-v2:0", boundaryV2)
            + sseBytes("snapshotEnd", "live-v2:0", boundaryV2)
        await server.enqueue(scriptHello, try .hello(instance: "live-v2"))
        await server.enqueue(scriptEvents, .stream(epoch: "live-v2", snapshotV2))

        let hello = try await client.renegotiate()
        XCTAssertEqual(hello.instanceId, "live-v2")
        let recovered = try await nextAirTTYTestEvent(eventUpdates, "live SSE recovered after renegotiate") {
            $0.protocolError == nil && $0.link == .up(epoch: "live-v2")
        }
        XCTAssertNil(recovered.protocolError)
        XCTAssertEqual(recovered.link, .up(epoch: "live-v2"))
        let counts = [await server.requestCount(scriptHello), await server.requestCount(scriptEvents)]
        XCTAssertEqual(counts, [2, 2])
        await server.stop()
    }
}

private actor InitiallyUnavailable: ConnectionTransport {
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

private actor HeldSecondConnectTransport: ConnectionTransport {
    private let server: ConnectionSocketScript
    private(set) var connectCount = 0
    private var heldStarted = false
    private var startedWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    private var released = false

    init(server: ConnectionSocketScript) { self.server = server }

    func connect() async throws -> FileDescriptorStream {
        connectCount += 1
        if connectCount == 2 {
            heldStarted = true
            startedWaiter?.resume()
            startedWaiter = nil
            if !released {
                await withCheckedContinuation { continuation in
                    releaseWaiter = continuation
                }
            }
        }
        return try await server.connect()
    }

    func waitForHeldConnect() async {
        if heldStarted { return }
        await withCheckedContinuation { continuation in
            startedWaiter = continuation
        }
    }

    func releaseHeldConnect() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
