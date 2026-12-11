import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionSFTPEndTests: XCTestCase {
    func testEOFAwaitsReplayedFailureAndRetainsItsDetailAfterClosed() async throws {
        let server = ConnectionSocketScript()
        let epoch = "first-sftp"
        await server.enqueue(scriptEvents, .stream(epoch: epoch))
        let client = ConnectionClient(transport: server)
        let initial = try await server.request(scriptEvents)
        try await sendSnapshot(on: initial, epoch: epoch, sequence: 11, includeSession: false)
        try await nextAirTTYTestEvent(await client.events.updates(), "Initial SFTP event snapshot") {
            $0.link == .up(epoch: epoch)
        }
        let snapshotCursor = await client.events.lastEventID
        XCTAssertEqual(snapshotCursor, "first-sftp:11")

        let (sftp, wire) = try await openSFTP(client, server: server)
        let id = sftp.sessionID
        try await initial.sendSSE("state", "first-sftp:12", connectedState(sessionID: id))
        try await nextAirTTYTestEvent(await client.events.session(id), "SFTP session connected event") {
            $0?.state.phase == .connected
        }
        let connectedCursor = await client.events.lastEventID
        XCTAssertEqual(connectedCursor, "first-sftp:12")
        await server.enqueue(scriptEvents, .stream(epoch: epoch))
        initial.socket.close()
        wire.socket.close()

        let replay = try await server.request(scriptEvents, index: 1)
        XCTAssertEqual(replay.headers["last-event-id"], "first-sftp:12")
        try await replay.sendSSE("state", "first-sftp:13", fixtureJSON(
            "q36/events.state.failed.json", replacing: ["sessionId": id]
        ))
        try await replay.sendSSE("state", "first-sftp:14", fixtureJSON(
            "events.state.closed.json", replacing: ["sessionId": id]
        ))
        let expected = ISO8601DateFormatter().date(from: "2026-12-09T14:30:00Z")
        for _ in 0..<2 {
            do {
                _ = try await withAirTTYTestDeadline("SFTP read after replayed failure") {
                    try await sftp.read(maxBytes: 1)
                }
                XCTFail("Expected the structured SFTP failure")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error.code, .policyDenied)
                XCTAssertEqual(error.reason, .revoked)
                XCTAssertEqual(error.detail?.revokedAt, expected)
            }
        }
        await server.stop()
    }

    func testEOFMissingFromReconnectSnapshotIsConnectionError() async throws {
        for knownSession in [false, true] {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptEvents, .stream(epoch: "old-sftp"))
            let client = ConnectionClient(transport: server)
            let (sftp, wire) = try await openSFTP(client, server: server)
            let initial = try await server.request(scriptEvents)
            try await sendSnapshot(
                on: initial, epoch: "old-sftp", sequence: 12, includeSession: knownSession, id: sftp.sessionID
            )
            try await nextAirTTYTestEvent(await client.events.updates(), "Old daemon SFTP event snapshot") {
                $0.link == .up(epoch: "old-sftp")
            }
            let snapshotCursor = await client.events.lastEventID
            XCTAssertEqual(snapshotCursor, "old-sftp:12")
            await server.enqueue(scriptEvents, .stream(epoch: "restarted-sftp"))
            initial.socket.close()
            wire.socket.close()

            let reconnected = try await server.request(scriptEvents, index: 1)
            XCTAssertEqual(reconnected.headers["last-event-id"], "old-sftp:12")
            try await sendSnapshot(on: reconnected, epoch: "restarted-sftp", sequence: 0, includeSession: false)
            do {
                _ = try await withAirTTYTestDeadline("SFTP read after missing session in replacement snapshot") {
                    try await sftp.read(maxBytes: 1)
                }
                XCTFail("Expected a connection error for a missing SFTP session")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error.code, .daemonUnavailable)
                XCTAssertEqual(error.stage, .channel)
                XCTAssertTrue(error.retryable)
            }
            await server.stop()
        }
    }

    func testClosedEventAndLocalCloseBothReleaseEOF() async throws {
        for localClose in [false, true] {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptEvents, .stream(epoch: "closing-sftp"))
            let client = ConnectionClient(transport: server)
            let (sftp, wire) = try await openSFTP(client, server: server)
            let initial = try await server.request(scriptEvents)
            try await sendSnapshot(
                on: initial, epoch: "closing-sftp", sequence: 2, includeSession: true, id: sftp.sessionID
            )
            wire.socket.close()
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    if localClose {
                        await sftp.close()
                    } else {
                        do {
                            let closed = Data(#"{"sessionId":"\#(sftp.sessionID)","state":"closed"}"#.utf8)
                            try await initial.sendSSE("state", "closing-sftp:3", closed)
                        } catch {
                            XCTFail("Could not publish SFTP close: \(error)")
                        }
                    }
                }
                do {
                    let eof = try await withAirTTYTestDeadline(localClose ? "SFTP local close EOF" : "SFTP remote close EOF") {
                        try await sftp.read(maxBytes: 1)
                    }
                    XCTAssertTrue(eof.isEmpty)
                } catch {
                    XCTFail("SFTP close did not release the pending read: \(error)")
                }
            }
            await server.stop()
        }
    }

    func testInitialSnapshotOverlappingTicketIsRecapturedWhenEOFMakesAbsenceAmbiguous() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "cold-sftp"))
        let client = ConnectionClient(transport: server)
        let (sftp, wire) = try await openSFTP(client, server: server)
        let initial = try await server.request(scriptEvents)
        await server.enqueue(scriptEvents, .stream(epoch: "cold-sftp"))
        wire.socket.close()
        try await sendSnapshot(on: initial, epoch: "cold-sftp", sequence: 20, includeSession: false)

        let read = Task { try await sftp.read(maxBytes: 1) }
        defer { read.cancel() }
        let refreshed = try await server.request(scriptEvents, index: 1)
        XCTAssertNil(refreshed.headers["last-event-id"])
        try await sendSnapshot(on: refreshed, epoch: "cold-sftp", sequence: 20, includeSession: false)
        do {
            _ = try await withAirTTYTestDeadline("SFTP read after refreshed snapshot", unblock: { read.cancel() }) {
                try await read.value
            }
            XCTFail("Expected a connection error after the refreshed snapshot")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .daemonUnavailable)
            XCTAssertEqual(error.stage, .channel)
            XCTAssertTrue(error.retryable)
        }
        await server.stop()
    }

    private func openSFTP(
        _ client: ConnectionClient, server: ConnectionSocketScript
    ) async throws -> (any SFTPHandle, ConnectionScriptRequest) {
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        await server.enqueue(scriptUpgrade("sftp"), .upgrade())
        let sftp = try await client.openSFTP(
            connectionTestTarget, interactive: false,
            requestContext: .init(source: .background)
        )
        return (sftp, try await server.request(scriptUpgrade("sftp")))
    }

    private func sendSnapshot(
        on request: ConnectionScriptRequest, epoch: String, sequence: Int, includeSession: Bool, id: String = ""
    ) async throws {
        let boundary = Data(#"{"epoch":"\#(epoch)"}"#.utf8)
        try await request.sendSSE("snapshot", "\(epoch):0", boundary)
        if includeSession {
            try await request.sendSSE("state", "\(epoch):0", connectedState(sessionID: id))
        }
        try await request.sendSSE("snapshotEnd", "\(epoch):\(sequence)", boundary)
    }
}
