import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionPTYSessionsTests: XCTestCase {
    func testListRenameAndTerminateLocalAndPeerSessions() async throws {
        let server = ConnectionSocketScript()
        let client: any ConnectionService = ConnectionClient(transport: server)
        let sessions = client.ptySessions
        await server.enqueue(scriptEvents, .stream(epoch: "pty"))
        await server.enqueue("GET /v1/conn/pty-sessions", .response(body: try wireFixture("p2/pty-sessions.list.response.json")))
        let local = try await sessions.list()
        XCTAssertEqual(local.map(\.opener.kind), [.thisDevice, .ownDevice, .share])
        XCTAssertEqual(local.first?.labels?["airtty.workspaceId"], "example")
        XCTAssertEqual(local[1].exitCode, 0)
        XCTAssertEqual(local.first?.shellGeneration, 1)
        XCTAssertEqual(local.last?.opener.shareLabel, "QA")

        let host = "peer+id"
        let query = "?peerNodeId=peer%2Bid"
        await server.enqueue(
            "GET /v1/conn/pty-sessions" + query, .response(body: try wireFixture("p2/pty-sessions.list.peer.response.json"))
        )
        let peer = try await sessions.list(peerNodeID: host)
        XCTAssertEqual(peer, [local[2]])

        let id = "pty-session-example"
        let path = "/v1/conn/pty-sessions/" + id
        let patch = "PATCH " + path + query
        await server.enqueue(patch, .response(body: try wireFixture("p2/pty-sessions.patch.response.json")))
        let renamed = try await sessions.rename(ptySessionID: id, name: "DB", peerNodeID: host)
        XCTAssertEqual(renamed.name, "DB")
        XCTAssertFalse(renamed.nameIsDefault)
        let request = try await server.request(patch)
        XCTAssertEqual(
            try ContractJSONValue.parse(request.body),
            try ContractJSONValue.parse(wireFixture("p2/pty-sessions.patch.request.json"))
        )
        await server.enqueue("DELETE " + path + query, .response(status: "204 No Content"))
        try await sessions.terminate(ptySessionID: id, peerNodeID: host)
        await server.enqueue(
            "DELETE " + path, .response(status: "404 Not Found", body: try wireFixture("p2/pty-sessions.delete.error.json"))
        )
        do {
            try await sessions.terminate(ptySessionID: id)
            XCTFail("Deleting a missing session should fail")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .sessionNotFound)
        }
        await server.stop()
    }

    func testSnapshotReplacementAndLiveChangesUseOnePTYSessionDictionary() async throws {
        let store = ConnectionEventStore()
        let start = AirTTYSnapshotBoundary(epoch: "pty")
        let event = try AirTTYSSEEventPayload(type: .ptySession, data: wireFixture("p2/events.ptySession.json"))
        let rename = try AirTTYSSEEventPayload(type: .ptySession, data: wireFixture("p2/pty-sessions.patch.response.json"))
        let remove = try AirTTYSSEEventPayload(type: .ptySessionRemoved, data: wireFixture("p2/events.ptySessionRemoved.json"))
        func send(_ sequence: UInt64, _ payload: AirTTYSSEEventPayload) async throws {
            let cursor = try XCTUnwrap(AirTTYEventCursor("pty:\(sequence)"))
            try await store.apply(.init(cursor: cursor, payload: payload))
        }
        try await send(0, .snapshot(start))
        try await send(0, event)
        let staged = await store.current
        XCTAssertTrue(staged.ptySessions.isEmpty)
        try await send(10, .snapshotEnd(start))
        let committed = await store.current
        XCTAssertEqual(committed.ptySessions["pty-session-example"]?.name, "prod-db")
        try await send(11, rename)
        try await send(11, event)
        let changed = await store.current
        XCTAssertEqual(changed.ptySessions.values.map(\.name), ["DB"])
        try await send(12, remove)
        let removed = await store.current
        XCTAssertTrue(removed.ptySessions.isEmpty)
        try await send(13, event)
        try await send(0, .snapshot(start))
        try await send(14, .snapshotEnd(start))
        let replaced = await store.current
        XCTAssertTrue(replaced.ptySessions.isEmpty)
    }

    func testResumeGapAndShellReplacementPreserveOutputOrder() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "pty"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let start = streamFrame(8, try wireFixture("p2/pty.control.session.replay.json"))
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
        let output = streamFrame(1, Data("a".utf8))
            + streamFrame(8, try wireFixture("p2/pty.control.shellReplaced.json"))
            + streamFrame(1, Data("b".utf8))
            + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(start + output))
        let resume = AirTTYPTYResume(ptySessionID: "pty-session-example", resumeOffset: 1)
        let labels = ["airtty.sessionId": "tab-1"]
        let attachment = AirTTYTerminalAttachment(
            service: ConnectionClient(transport: server), target: connectionTestTarget,
            size: connectionTestSize, term: "xterm", name: "prod-db", labels: labels, resume: resume,
            requestContext: .init(source: .background)
        )
        await attachment.start()
        let events = try await withAirTTYTestDeadline("PTY events in wire order") {
            var result: [AirTTYTerminalEvent] = []
            for await event in attachment.events { result.append(event) }
            return result
        }
        guard case .attached(let info) = events.first else { return XCTFail("Missing attachment") }
        XCTAssertEqual(info.replayFrom, 8192)
        XCTAssertEqual(info.shellGeneration, 1)
        XCTAssertEqual(events.dropFirst(), [
            .output(Data("a".utf8)), .shellReplaced, .output(Data("b".utf8)), .ended(exitCode: 0, error: nil)
        ])
        let request = try await server.request(scriptTicket)
        let ticket = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYTicketRequest.self, from: request.body)
        XCTAssertEqual(ticket.pty?.name, "prod-db")
        XCTAssertEqual(ticket.pty?.labels, labels)
        XCTAssertEqual(ticket.pty?.resume, resume)
        await server.stop()
    }

    func testFakeDefaultNameReservesOnlyLiveNamesAndRecomputesOnReset() async throws {
        let fake = FakeConnectionService()
        let sessions = fake.ptySessions
        func open() async throws -> String {
            let handle = try await fake.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", name: " db ",
                requestContext: .init(source: .foreground)
            )
            return try XCTUnwrap(handle.ptySessionID)
        }
        let first = try await open()
        let second = try await open()
        let pair = try await sessions.list()
        XCTAssertEqual(Set(pair.map(\.name)), ["db", "db 2"])
        let manual = try await sessions.rename(ptySessionID: second, name: "db")
        XCTAssertFalse(manual.nameIsDefault)
        XCTAssertEqual(manual.name, "db")
        let restored = try await sessions.rename(ptySessionID: second, name: "")
        XCTAssertEqual(restored.name, "db 2")
        try await sessions.terminate(ptySessionID: first)
        let reused = try await sessions.rename(ptySessionID: second, name: "")
        XCTAssertTrue(reused.nameIsDefault)
        XCTAssertEqual(reused.name, "db")
        try await sessions.terminate(ptySessionID: second)
    }

    func testFakeHostedSessionTracksLocalChangesIndependentlyFromPeer() async throws {
        let fake = FakeConnectionService()
        let sessions = fake.ptySessions
        let handle = try await fake.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm", name: "db", labels: ["x": "y"],
            requestContext: .init(source: .foreground)
        )
        let id = try XCTUnwrap(handle.ptySessionID)
        let local = try await sessions.list()
        let initial = try XCTUnwrap(local.first)
        XCTAssertEqual(initial.labels, ["x": "y"])
        await fake.fakePTYSessions.insert(initial, peerNodeID: "peer")
        let renamed = try await sessions.rename(ptySessionID: id, name: "test")
        let state = await fake.events.current
        XCTAssertEqual(state.ptySessions, [id: renamed])
        let restored = try await sessions.rename(ptySessionID: id, name: "")
        XCTAssertEqual(restored, initial)
        try await sessions.terminate(ptySessionID: id)
        let after = await fake.events.current
        XCTAssertTrue(after.ptySessions.isEmpty)
        let peer = try await sessions.list(peerNodeID: "peer")
        XCTAssertEqual(peer, local)
    }
}
