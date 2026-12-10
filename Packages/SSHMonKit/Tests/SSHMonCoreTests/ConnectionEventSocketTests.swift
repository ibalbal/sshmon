import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionEventSocketTests: XCTestCase {
    private enum Scenario: String, CaseIterable {
        case firstConnection
        case replay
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

    private func exercise(_ scenario: Scenario) async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream())
        let client = ConnectionClient(transport: server)
        let updates = await client.events.updates()
        let recorder = EventStateRecorder()
        let collect = Task {
            for await value in updates { await recorder.append(value) }
        }
        defer { collect.cancel() }

        let first = try await server.request(scriptEvents)
        XCTAssertNil(first.headers["last-event-id"], scenario.rawValue)
        let epoch = "airtty-example-epoch"
        try await first.sendSSE("snapshot", "\(epoch):0", wireFixture("q38/events.snapshot.json"))
        try await first.sendSSE("prompt", "\(epoch):0", wireFixture("events.prompt.json"))
        try await first.sendSSE("route", "\(epoch):0", wireFixture("events.route.json"))
        try await first.sendSSE("state", "\(epoch):0", connectedState())
        try await first.sendSSE("snapshotEnd", "\(epoch):42", wireFixture("q38/events.snapshotEnd.json"))
        try await connectionTestEventually { await client.events.lastEventID == "\(epoch):42" }
        try await connectionTestEventually { await recorder.values.count >= 2 }

        let baseline = await client.events.current
        let initialUpdates = await recorder.values
        XCTAssertEqual(initialUpdates, [ConnectionEventState(), baseline], scenario.rawValue)
        XCTAssertEqual(baseline.prompts.keys.sorted(), ["prompt-example"], scenario.rawValue)
        XCTAssertEqual(baseline.sessions.keys.sorted(), ["session-example"], scenario.rawValue)
        XCTAssertEqual(baseline.sessions["session-example"]?.state.phase, .connected, scenario.rawValue)
        XCTAssertEqual(baseline.sessions["session-example"]?.route?.rttMs, 12, scenario.rawValue)

        let derived = await client.events.session("session-example")
        let derivedInitial = try await connectionTestDeadline {
            for await value in derived { return value }
            throw ConnectionTestFailure.unexpectedEOF
        }
        XCTAssertEqual(derivedInitial, baseline.sessions["session-example"], scenario.rawValue)
        let connections = await server.requestCount(scriptEvents)
        XCTAssertEqual(connections, 1, scenario.rawValue)
        if scenario == .firstConnection {
            try await first.sendSSE("state", "\(epoch):43", wireFixture("q36/events.state.failed.json"))
            try await connectionTestEventually { await recorder.values.count >= 3 }
            let live = await client.events.current
            XCTAssertEqual(live.sessions["session-example"]?.state.error?.reason, .revoked)
            let changes = await recorder.values
            XCTAssertEqual(changes, [ConnectionEventState(), baseline, live])
            await server.stop()
            return
        }

        await server.enqueue(scriptEvents, .stream())
        first.socket.close()
        let next = try await server.request(scriptEvents, index: 1)
        XCTAssertEqual(next.headers["last-event-id"], "\(epoch):42", scenario.rawValue)

        switch scenario {
        case .replay:
            try await next.sendSSE("promptClosed", "\(epoch):43", wireFixture("events.promptClosed.json"))
            try await next.sendSSE("state", "\(epoch):44", wireFixture("events.state.closed.json"))
            try await connectionTestEventually { await recorder.values.count >= 4 }
            let changes = await recorder.values
            XCTAssertEqual(changes.count, 4)
            XCTAssertTrue(changes[2].prompts.isEmpty)
            XCTAssertEqual(changes[2].sessions["session-example"], baseline.sessions["session-example"])
            XCTAssertEqual(changes[3].sessions["session-example"]?.state.exitCode, 0)
        case .interruptedSnapshot:
            try await proveInterruptedSnapshotRestarts(
                next, server: server, client: client, epoch: epoch, baseline: baseline, recorder: recorder
            )
        case .expiredCursor, .newEpoch, .snapshotClosesAbsentPrompt, .snapshotClosesAbsentSession:
            try await proveReplacement(
                scenario, request: next, client: client, oldEpoch: epoch, baseline: baseline, recorder: recorder
            )
        case .firstConnection:
            XCTFail("The first-connection scenario unexpectedly reconnected")
        }
        await server.stop()
    }

    private func proveInterruptedSnapshotRestarts(
        _ request: ConnectionScriptRequest, server: ConnectionSocketScript, client: ConnectionClient,
        epoch: String, baseline: ConnectionEventState, recorder: EventStateRecorder
    ) async throws {
        try await request.sendSSE("snapshot", "\(epoch):0", wireFixture("q38/events.snapshot.json"))
        try await request.sendSSE("prompt", "\(epoch):0", fixtureJSON(
            "events.prompt.json", replacing: ["promptId": "incomplete-prompt"]
        ))
        try await connectionTestEventually { await client.events.lastEventID == nil }
        let during = await client.events.current
        XCTAssertEqual(during, baseline)

        await server.enqueue(scriptEvents, .stream())
        request.socket.close()
        let restarted = try await server.request(scriptEvents, index: 2)
        XCTAssertNil(restarted.headers["last-event-id"])
        try await restarted.sendSSE("snapshot", "\(epoch):0", wireFixture("q38/events.snapshot.json"))
        try await restarted.sendSSE("state", "\(epoch):0", connectedState())
        try await restarted.sendSSE("snapshotEnd", "\(epoch):65", wireFixture("q38/events.snapshotEnd.json"))
        try await connectionTestEventually { await recorder.values.count >= 3 }

        let changes = await recorder.values
        XCTAssertEqual(changes.count, 3)
        XCTAssertTrue(changes[2].prompts.isEmpty)
        XCTAssertEqual(changes[2].sessions["session-example"]?.state.phase, .connected)
        let acceptedCursor = await client.events.lastEventID
        XCTAssertEqual(acceptedCursor, "\(epoch):65")
    }

    private func proveReplacement(
        _ scenario: Scenario, request: ConnectionScriptRequest, client: ConnectionClient,
        oldEpoch: String, baseline: ConnectionEventState, recorder: EventStateRecorder
    ) async throws {
        let epoch = scenario == .newEpoch ? "new-process" : oldEpoch
        let sequence = scenario == .newEpoch ? 1 : 302
        try await request.sendSSE("snapshot", "\(epoch):0", fixtureJSON(
            "q38/events.snapshot.json", replacing: ["epoch": epoch]
        ))
        if scenario != .snapshotClosesAbsentPrompt {
            try await request.sendSSE("prompt", "\(epoch):0", wireFixture("events.prompt.json"))
        }
        if scenario != .snapshotClosesAbsentSession {
            try await request.sendSSE("route", "\(epoch):0", wireFixture("events.route.json"))
            try await request.sendSSE("state", "\(epoch):0", wireFixture("events.state.reconnecting.json"))
        }
        try await connectionTestEventually { await client.events.lastEventID == nil }
        let current = await client.events.current
        XCTAssertEqual(current, baseline, scenario.rawValue)

        try await request.sendSSE("snapshotEnd", "\(epoch):\(sequence)", fixtureJSON(
            "q38/events.snapshotEnd.json", replacing: ["epoch": epoch]
        ))
        try await connectionTestEventually { await recorder.values.count >= 3 }
        let changes = await recorder.values
        XCTAssertEqual(changes.count, 3, scenario.rawValue)
        XCTAssertEqual(changes[2].prompts.isEmpty, scenario == .snapshotClosesAbsentPrompt, scenario.rawValue)
        if scenario == .snapshotClosesAbsentSession {
            XCTAssertEqual(changes[2].sessions["session-example"]?.state.phase, .closed)
            XCTAssertNil(changes[2].sessions["session-example"]?.route)
        } else {
            XCTAssertEqual(changes[2].sessions["session-example"]?.state.phase, .reconnecting, scenario.rawValue)
        }
        let acceptedCursor = await client.events.lastEventID
        XCTAssertEqual(acceptedCursor, "\(epoch):\(sequence)", scenario.rawValue)
    }
}

private actor EventStateRecorder {
    private(set) var values = [ConnectionEventState]()

    func append(_ value: ConnectionEventState) { values.append(value) }
}

func connectedState(sessionID: String = "session-example") -> Data {
    Data(#"{"sessionId":"\#(sessionID)","state":"connected"}"#.utf8)
}
