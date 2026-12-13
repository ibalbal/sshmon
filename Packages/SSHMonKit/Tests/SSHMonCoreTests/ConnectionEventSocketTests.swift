import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionEventSocketTests: XCTestCase {
    private enum Scenario: String, CaseIterable {
        case firstConnection
        case replay
        case idleReplay
        case expiredCursor
        case newEpoch
        case interruptedSnapshot
        case snapshotClosesAbsentPrompt
        case snapshotClosesAbsentSession
    }

    func testSubscriptionReplaysAndReplacesStateAtomically() async throws {
        for scenario in Scenario.allCases {
            do {
                try await exercise(scenario)
            } catch {
                XCTFail("\(scenario.rawValue): \(error)")
            }
        }
    }

    func testSSERejectsMissingEpochHeaderAndMismatchedEventID() async throws {
        try await withAttachmentServer { server in
            let http = AirTTYConnectionHTTP(transport: server)
            for epoch in [nil, "different-epoch"] {
                let event = try sseBytes("snapshot", "airtty-example-epoch:0", wireFixture("q38/events.snapshot.json"))
                let reply = ConnectionScriptReply.stream(epoch: epoch, event)
                await server.enqueue(scriptEvents, ConnectionScriptReply(wireData: reply.wireData + Data("0\r\n\r\n".utf8)))
                do {
                    try await http.events(lastEventID: nil) { _, _ in
                        XCTAssertNotNil(epoch, "A missing header must reject the response before it is connected")
                    } receive: { _ in
                        XCTFail("A response with an invalid epoch must not deliver events")
                    }
                    XCTFail("Expected an SSE protocol error")
                } catch let error as AirTTYConnError {
                    XCTAssertEqual(error.code, .internal)
                    XCTAssertEqual(error.stage, .channel)
                    XCTAssertFalse(error.retryable)
                }
            }
        }
    }

    private func exercise(_ scenario: Scenario) async throws {
        try await withAttachmentServer { server in
        let epoch = "airtty-example-epoch"
        await server.enqueue(scriptEvents, .stream(epoch: epoch))
        let client = ConnectionClient(transport: server)
        // The client starts SSE without an interactive request or an observer.
        let first = try await server.request(scriptEvents, timeout: .seconds(5))
        let updates = await client.events.updates()
        let recorder = EventStateRecorder()
        let collect = Task {
            for await value in updates { await recorder.append(value) }
        }
        defer { collect.cancel() }

        XCTAssertNil(first.headers["last-event-id"], scenario.rawValue)
        try await first.write(ConnectionScriptReply.chunk(Data(": keepalive\n\n".utf8)))
        try await first.sendSSE("snapshot", "\(epoch):0", wireFixture("q38/events.snapshot.json"))
        try await first.sendSSE("prompt", "\(epoch):0", wireFixture("events.prompt.json"))
        try await first.sendSSE("route", "\(epoch):0", wireFixture("events.route.json"))
        try await first.sendSSE("state", "\(epoch):0", connectedState())
        try await first.sendSSE("snapshotEnd", "\(epoch):42", wireFixture("q38/events.snapshotEnd.json"))
        let initialUpdates = try await recorder.waitForCount(2, "Initial SSE snapshot committed")
        let snapshotCursor = await client.events.lastEventID
        XCTAssertEqual(snapshotCursor, "\(epoch):42", scenario.rawValue)

        let baseline = await client.events.current
        XCTAssertEqual(initialUpdates, [ConnectionEventState(), baseline], scenario.rawValue)
        XCTAssertEqual(initialUpdates.first?.link, .down, scenario.rawValue)
        XCTAssertEqual(baseline.link, .up(epoch: epoch), scenario.rawValue)
        XCTAssertEqual(baseline.prompts.keys.sorted(), ["prompt-example"], scenario.rawValue)
        XCTAssertEqual(baseline.sessions.keys.sorted(), ["session-example"], scenario.rawValue)
        XCTAssertEqual(baseline.sessions["session-example"]?.state.phase, .connected, scenario.rawValue)
        XCTAssertEqual(baseline.sessions["session-example"]?.route?.rttMs, 12, scenario.rawValue)

        let derived = await client.events.session("session-example")
        let derivedInitial = try await nextAirTTYTestEvent(derived, "Initial SSE session snapshot")
        XCTAssertEqual(derivedInitial, baseline.sessions["session-example"], scenario.rawValue)
        let connections = await server.requestCount(scriptEvents)
        XCTAssertEqual(connections, 1, scenario.rawValue)
        if scenario == .firstConnection {
            try await first.sendSSE("daemonStatus", "\(epoch):43", wireFixture("q51/daemon-status-event.json"))
            try await first.sendSSE("state", "\(epoch):44", wireFixture("q36/events.state.failed.json"))
            let changes = try await recorder.waitForCount(4, "SSE live invalidation and session failure")
            var invalidated = baseline
            invalidated.daemonStatusRevision = 42
            let live = await client.events.current
            XCTAssertEqual(live.sessions["session-example"]?.state.error?.reason, .revoked)
            XCTAssertEqual(live.daemonStatusRevision, 42)
            XCTAssertEqual(changes, [ConnectionEventState(), baseline, invalidated, live])
            return
        }

        let nextEpoch = scenario == .newEpoch ? "new-process" : epoch
        await server.enqueue(scriptEvents, .stream(epoch: nextEpoch))
        try await first.waitForResponseComplete(timeout: .seconds(5))
        first.close()
        let next = try await server.request(scriptEvents, index: 1, timeout: .seconds(5))
        XCTAssertEqual(next.headers["last-event-id"], "\(epoch):42", scenario.rawValue)
        var down = baseline
        down.link = .down
        let disconnected = try await recorder.waitForCount(3, "SSE link down")
        XCTAssertEqual(disconnected, [ConnectionEventState(), baseline, down], scenario.rawValue)
        if nextEpoch == epoch {
            let recovered = try await recorder.waitForCount(4, "SSE link restored in the same epoch")
            XCTAssertEqual(recovered, [ConnectionEventState(), baseline, down, baseline], scenario.rawValue)
        }

        switch scenario {
        case .replay:
            try await next.sendSSE("promptClosed", "\(epoch):43", wireFixture("events.promptClosed.json"))
            try await next.sendSSE("state", "\(epoch):44", wireFixture("events.state.closed.json"))
            try await next.sendSSE("daemonStatus", "\(epoch):45", wireFixture("q51/daemon-status-event.json"))
            let changes = try await recorder.waitForCount(7, "SSE replayed prompt, session close and invalidation")
            XCTAssertEqual(changes[4].link, .up(epoch: epoch))
            XCTAssertTrue(changes[4].prompts.isEmpty)
            XCTAssertEqual(changes[4].sessions["session-example"], baseline.sessions["session-example"])
            XCTAssertEqual(changes[5].sessions["session-example"]?.state.exitCode, 0)
            var invalidated = changes[5]
            invalidated.daemonStatusRevision = 42
            XCTAssertEqual(changes[6], invalidated)
            let cursor = await client.events.lastEventID
            XCTAssertEqual(cursor, "\(epoch):45")
        case .idleReplay:
            let current = await client.events.current
            XCTAssertEqual(current, baseline)
            let cursor = await client.events.lastEventID
            XCTAssertEqual(cursor, "\(epoch):42")
        case .interruptedSnapshot:
            try await proveInterruptedSnapshotRestarts(
                next, server: server, client: client, epoch: epoch, baseline: baseline, down: down, recorder: recorder
            )
        case .expiredCursor, .newEpoch, .snapshotClosesAbsentPrompt, .snapshotClosesAbsentSession:
            try await proveReplacement(
                scenario, request: next, client: client, epoch: nextEpoch,
                beforeSnapshot: nextEpoch == epoch ? baseline : down, recorder: recorder
            )
        case .firstConnection:
            XCTFail("The first-connection scenario unexpectedly reconnected")
        }
        }
    }

    private func proveInterruptedSnapshotRestarts(
        _ request: ConnectionScriptRequest, server: ConnectionSocketScript, client: ConnectionClient,
        epoch: String, baseline: ConnectionEventState, down: ConnectionEventState, recorder: EventStateRecorder
    ) async throws {
        let (applied, notifyApplied) = AsyncStream<AirTTYSSEEventEnvelope>.makeStream()
        await client.events.observeAppliedEvents { notifyApplied.yield($0) }
        defer { notifyApplied.finish() }
        try await request.sendSSE("snapshot", "\(epoch):0", wireFixture("q38/events.snapshot.json"))
        try await request.sendSSE("prompt", "\(epoch):0", fixtureJSON(
            "events.prompt.json", replacing: ["promptId": "incomplete-prompt"]
        ))
        // Wait deterministically until the snapshot start and staged prompt have been applied.
        try await nextAirTTYTestEvent(applied, "Interrupted SSE snapshot staged prompt") { event in
            guard event.cursor.epoch == epoch, event.cursor.sequence == 0 else { return false }
            if case .prompt(let prompt) = event.payload { return prompt.id == "incomplete-prompt" }
            return false
        }
        await client.events.observeAppliedEvents(nil)
        let cursorDuring = await client.events.lastEventID
        XCTAssertNil(cursorDuring)
        let during = await client.events.current
        XCTAssertEqual(during, baseline)

        await server.enqueue(scriptEvents, .stream(epoch: epoch))
        request.close()
        let restarted = try await server.request(scriptEvents, index: 2, timeout: .seconds(5))
        XCTAssertNil(restarted.headers["last-event-id"])
        try await restarted.sendSSE("snapshot", "\(epoch):0", wireFixture("q38/events.snapshot.json"))
        try await restarted.sendSSE("state", "\(epoch):0", connectedState())
        try await restarted.sendSSE("snapshotEnd", "\(epoch):65", wireFixture("q38/events.snapshotEnd.json"))
        let changes = try await recorder.waitForCount(6, "SSE snapshot committed after interruption")
        XCTAssertEqual(changes[4], down)
        XCTAssertEqual(changes[5].link, .up(epoch: epoch))
        XCTAssertTrue(changes[5].prompts.isEmpty)
        XCTAssertEqual(changes[5].sessions["session-example"]?.state.phase, .connected)
        let acceptedCursor = await client.events.lastEventID
        XCTAssertEqual(acceptedCursor, "\(epoch):65")
    }

    private func proveReplacement(
        _ scenario: Scenario, request: ConnectionScriptRequest, client: ConnectionClient,
        epoch: String, beforeSnapshot: ConnectionEventState, recorder: EventStateRecorder
    ) async throws {
        let (applied, notifyApplied) = AsyncStream<AirTTYSSEEventEnvelope>.makeStream()
        await client.events.observeAppliedEvents { notifyApplied.yield($0) }
        defer { notifyApplied.finish() }
        let sequence = scenario == .newEpoch ? 1 : 302
        try await request.write(ConnectionScriptReply.chunk(Data(": keepalive\n\n".utf8)))
        try await request.sendSSE("snapshot", "\(epoch):0", fixtureJSON(
            "q38/events.snapshot.json", replacing: ["epoch": epoch]
        ))
        if scenario != .snapshotClosesAbsentPrompt {
            let promptID = scenario == .newEpoch ? "new-process-prompt" : "prompt-example"
            try await request.sendSSE("prompt", "\(epoch):0", fixtureJSON(
                "events.prompt.json", replacing: ["promptId": promptID]
            ))
        }
        if scenario != .snapshotClosesAbsentSession {
            try await request.sendSSE("route", "\(epoch):0", wireFixture("events.route.json"))
            try await request.sendSSE("state", "\(epoch):0", wireFixture("events.state.reconnecting.json"))
        }
        // Wait deterministically until staged entries are applied; state must still be unpublished here.
        try await nextAirTTYTestEvent(applied, "Replacement SSE snapshot staged (\(scenario.rawValue))") { event in
            guard event.cursor.epoch == epoch, event.cursor.sequence == 0 else { return false }
            if scenario == .snapshotClosesAbsentSession {
                if case .prompt = event.payload { return true }
                return false
            }
            if case .state = event.payload { return true }
            return false
        }
        await client.events.observeAppliedEvents(nil)
        let cursorDuring = await client.events.lastEventID
        XCTAssertNil(cursorDuring, scenario.rawValue)
        let current = await client.events.current
        XCTAssertEqual(current, beforeSnapshot, scenario.rawValue)

        try await request.sendSSE("snapshotEnd", "\(epoch):\(sequence)", fixtureJSON(
            "q38/events.snapshotEnd.json", replacing: ["epoch": epoch]
        ))
        let count = scenario == .newEpoch ? 4 : 5
        let changes = try await recorder.waitForCount(count, "Replacement SSE snapshot committed")
        let replacement = changes[count - 1]
        XCTAssertEqual(replacement.link, .up(epoch: epoch), scenario.rawValue)
        XCTAssertEqual(replacement.prompts.isEmpty, scenario == .snapshotClosesAbsentPrompt, scenario.rawValue)
        if scenario == .newEpoch {
            XCTAssertEqual(replacement.prompts.keys.sorted(), ["new-process-prompt"])
        }
        if scenario == .snapshotClosesAbsentSession {
            XCTAssertEqual(replacement.sessions["session-example"]?.state.phase, .closed)
            XCTAssertNil(replacement.sessions["session-example"]?.route)
        } else {
            XCTAssertEqual(replacement.sessions["session-example"]?.state.phase, .reconnecting, scenario.rawValue)
        }
        let acceptedCursor = await client.events.lastEventID
        XCTAssertEqual(acceptedCursor, "\(epoch):\(sequence)", scenario.rawValue)
    }

    func testSameEpochSSEReconnectBuriedUnderStatusFloodLatchesRecoveryBeforeLossyCoalescing() async throws {
        try await withAttachmentServer { server in
            let epoch = "sse-flood-epoch"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch, seq: 1)))
            var flood = Data()
            for rev in 2...35 {
                flood.append(sseBytes("daemonStatus", "\(epoch):\(rev)", Data(#"{"revision":\#(rev)}"#.utf8)))
            }
            await server.enqueue(scriptEvents, .stream(epoch: epoch, flood))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)

            let edges = await AirTTYAttachmentLinkEdges(events: client.events)
            defer { edges.cancel() }
            let lossy = await client.events.updates()
            let floodDone = ConnectionScriptGate()
            defer { floodDone.release() }
            await client.events.observeAppliedEvents { envelope in
                if case .daemonStatus(let status) = envelope.payload, status.revision >= 35 { floodDone.release() }
            }

            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()
            try await floodDone.wait("All 34 post-reconnect SSE updates applied", timeout: .seconds(5))
            await client.events.observeAppliedEvents(nil)

            // Confirm `.bufferingNewest(16)` lost `.down`, while `edges` latched same-epoch recovery!
            let links = try await withAirTTYTestDeadline("lossy updates") {
                var collected: [AirTTYDaemonLink] = []
                for await state in lossy {
                    collected.append(state.link)
                    if collected.count == 16 { break }
                }
                return collected
            }
            XCTAssertEqual(links.count, 16)
            XCTAssertFalse(links.contains(.down))
            let outcome = try await withAirTTYTestDeadline("latched same-epoch recovery") { await edges.next() }
            XCTAssertEqual(outcome, .success(.linkReady))
        }
    }
}

private actor EventStateRecorder {
    private var values = [ConnectionEventState]()
    private let counts: AsyncStream<Int>
    private let publish: AsyncStream<Int>.Continuation

    init() {
        (counts, publish) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func append(_ value: ConnectionEventState) {
        values.append(value)
        publish.yield(values.count)
    }

    func waitForCount(_ count: Int, _ label: String) async throws -> [ConnectionEventState] {
        if values.count < count {
            try await nextAirTTYTestEvent(counts, label) { $0 >= count }
        }
        return Array(values.prefix(count))
    }
}

func connectedState(sessionID: String = "session-example") -> Data {
    Data(#"{"sessionId":"\#(sessionID)","state":"connected"}"#.utf8)
}
