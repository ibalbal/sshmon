import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

private let epoch = "sftp-start"
private let id = "session-example"
private let rawBanner = Data([0, 0, 0, 5, 2, 0, 0, 0, 3])
private let peer = AirTTYConnectionTarget(serverID: "peer", peerNodeID: "node-1", peerService: .peer)
private let closeSession = "POST /v1/conn/sessions/session-example/close"
private typealias Opening = Task<any SFTPHandle, Error>

private func snapshot(_ epoch: String, state: Data? = nil, sequence: Int = 1) -> Data {
    let boundary = Data(#"{"epoch":"\#(epoch)"}"#.utf8)
    return sseBytes("snapshot", "\(epoch):0", boundary)
        + (state.map { sseBytes("state", "\(epoch):0", $0) } ?? Data())
        + sseBytes("snapshotEnd", "\(epoch):\(sequence)", boundary)
}

/// Socket-level barrier: book the exchange and wait for the server's 101 write before driving SSE.
/// The server sends a byte banner to ensure startup does not consume raw subsystem bytes.
private struct Exchange: Sendable {
    let server: ConnectionSocketScript
    let client: ConnectionClient
    let events: ConnectionScriptRequest

    init() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: epoch, snapshot(epoch)))
        self.server = server
        client = ConnectionClient(transport: server)
        events = try await server.request(scriptEvents, timeout: .seconds(3))
        try await nextAirTTYTestEvent(await client.events.updates(), "SFTP initial snapshot") { $0.link == .up(epoch: epoch) }
    }

    func begin(
        target: AirTTYConnectionTarget = connectionTestTarget, index: Int = 0, before101: [ConnectionScriptStep] = []
    ) async throws -> Opening {
        let body = try fixtureJSON("ticket.response.json", replacing: ["sessionId": index == 0 ? id : "second"])
        await server.enqueue(scriptTicket, .response(body: body))
        await server.enqueue(scriptUpgrade("sftp"), .upgrade(rawBanner).beforeResponse(before101))
        await server.enqueue(index == 0 ? closeSession : "POST /v1/conn/sessions/second/close", .response(status: "204 No Content"))
        let opening = Task {
            try await client.openSFTP(
                target, interactive: true, requestContext: .init(source: .foreground)
            )
        }
        let wire = try await server.request(scriptUpgrade("sftp"), index: index, timeout: .seconds(3))
        try await wire.waitForResponseComplete(timeout: .seconds(3))
        let ticket = try await server.request(scriptTicket, index: index, timeout: .seconds(3))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: ticket.body) as? [String: Any])
        XCTAssertNil(json["credentials"])
        if target.peerService == .peer {
            XCTAssertNil(json["requestId"])
        } else {
            XCTAssertFalse((json["requestId"] as? String ?? "").isEmpty)
        }
        XCTAssertEqual(ticket.headers["airtty-instance"], events.headers["airtty-instance"])
        XCTAssertFalse(ticket.headers.keys.contains { $0.hasPrefix("airtty-auth-") })
        return opening
    }

    func finish(_ opening: Opening) async throws -> any SFTPHandle {
        try await withAirTTYTestDeadline("SFTP ready", unblock: { opening.cancel() }) { try await opening.value }
    }

    func assertFailed(
        _ opening: Opening, code: AirTTYConnectionErrorCode?, tickets: Int = 1,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        do {
            let handle = try await finish(opening)
            XCTFail("SFTP handed out a stream before readiness", file: file, line: line)
            await handle.close()
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, code, file: file, line: line)
        } catch is CancellationError {
            XCTAssertNil(code, file: file, line: line)
        }
        let ticketCount = await server.requestCount(scriptTicket)
        let upgradeCount = await server.requestCount(scriptUpgrade("sftp"))
        let closes = await server.requestCount("POST /v1/conn/sessions/\(tickets == 1 ? id : "second")/close")
        XCTAssertEqual(ticketCount, tickets, file: file, line: line)
        XCTAssertEqual(upgradeCount, tickets, file: file, line: line)
        XCTAssertEqual(closes, 1, file: file, line: line)
    }

    func establish() async throws {
        let first = try await begin()
        try await events.sendSSE("state", "\(epoch):2", connectedState())
        let handle = try await finish(first)
        let bytes = try await handle.read(maxBytes: rawBanner.count)
        XCTAssertEqual(bytes, rawBanner)
        await handle.close()
    }
}

final class P209SFTPReadinessTests: XCTestCase {
    func testSuccessiveTicketsHaveNoMaterialAndWaitForTheirOwnSession() async throws {
        let x = try await Exchange()
        try await x.establish()
        let second = try await x.begin(index: 1)
        try await x.events.sendSSE("state", "\(epoch):3", connectedState(sessionID: "second"))
        let handle = try await x.finish(second)
        await handle.close()
        await x.server.stop()
    }

    func testFailureAfter101DoesNotReplay() async throws {
        let x = try await Exchange()
        try await x.establish()
        let second = try await x.begin(index: 1)
        let error = AirTTYConnError.authRequired(.transportUnavailable, message: "unavailable")
        let failed = AirTTYStateEvent(sessionID: "second", state: .failed, error: error)
        try await x.events.sendSSE("state", "\(epoch):3", AirTTYConnectionJSON.makeEncoder().encode(failed))
        try await x.assertFailed(second, code: .authRequired, tickets: 2)
        await x.server.stop()
    }

    func testPeerRequiresConnectedStateAndRejectsEarlyClose() async throws {
        for closed in [false, true] {
            let x = try await Exchange()
            let opening = try await x.begin(target: peer)
            let state = closed ? Data(#"{"sessionId":"session-example","state":"closed"}"#.utf8) : connectedState()
            try await x.events.sendSSE("state", "\(epoch):2", state)
            if closed {
                try await x.assertFailed(opening, code: .daemonUnavailable)
            } else {
                let handle = try await x.finish(opening)
                await handle.close()
            }
            await x.server.stop()
        }
    }

    func testTerminalBefore101CannotBeOverwrittenByLaterConnectedState() async throws {
        let x = try await Exchange()
        let opening = try await x.begin(before101: [.run { _, _ in
            let closed = Data(#"{"sessionId":"session-example","state":"closed"}"#.utf8)
            try await x.events.sendSSE("state", "\(epoch):2", closed)
            try await x.events.sendSSE("state", "\(epoch):3", connectedState())
            try await nextAirTTYTestEvent(await x.client.events.session(id), "Connected observed before 101") {
                $0?.state.phase == .connected
            }
        }])
        try await x.assertFailed(opening, code: .daemonUnavailable)
        await x.server.stop()
    }

    func testSSEReconnectSupportsReplayAndCommitsOnlyCompleteSnapshot() async throws {
        for replay in [true, false] {
            let x = try await Exchange()
            let opening = try await x.begin()
            await x.server.enqueue(scriptEvents, .stream(epoch: epoch))
            x.events.close()
            let second = try await x.server.request(scriptEvents, index: 1, timeout: .seconds(3))
            XCTAssertEqual(second.headers["last-event-id"], "\(epoch):1")
            if replay {
                try await second.sendSSE("state", "\(epoch):2", connectedState())
            } else {
                let boundary = Data(#"{"epoch":"sftp-start"}"#.utf8)
                try await second.sendSSE("snapshot", "\(epoch):0", boundary)
                try await second.sendSSE("state", "\(epoch):0", connectedState())
                await x.server.enqueue(scriptEvents, .stream(epoch: epoch, snapshot(epoch, state: connectedState(), sequence: 2)))
                try await second.sendEOF()
                let third = try await x.server.request(scriptEvents, index: 2, timeout: .seconds(3))
                XCTAssertNil(third.headers["last-event-id"])
            }
            let handle = try await x.finish(opening)
            let tickets = await x.server.requestCount(scriptTicket)
            XCTAssertEqual(tickets, 1)
            await handle.close()
            await x.server.stop()
        }
    }

    func testSnapshotAbsenceEpochChangeAndCancellationNeverActivate() async throws {
        for replacement in [epoch, "another-epoch", nil] {
            let x = try await Exchange()
            let opening = try await x.begin()
            if let replacement {
                let entry = replacement == epoch ? nil : connectedState()
                await x.server.enqueue(scriptEvents, .stream(epoch: replacement, snapshot(replacement, state: entry)))
                x.events.close()
                _ = try await x.server.request(scriptEvents, index: 1, timeout: .seconds(3))
            } else {
                opening.cancel()
            }
            try await x.assertFailed(opening, code: replacement == nil ? nil : .daemonUnavailable)
            await x.server.stop()
        }
    }

    func testSnapshotCannotPublishTwoStatesForOneSession() async throws {
        let x = try await Exchange()
        let opening = try await x.begin()
        let boundary = Data(#"{"epoch":"sftp-start"}"#.utf8)
        let connecting = Data(#"{"sessionId":"session-example","state":"connecting"}"#.utf8)
        let invalid = sseBytes("snapshot", "\(epoch):0", boundary)
            + sseBytes("state", "\(epoch):0", connecting)
            + sseBytes("state", "\(epoch):0", connectedState())
            + sseBytes("snapshotEnd", "\(epoch):3", boundary)
        await x.server.enqueue(scriptEvents, .stream(epoch: epoch, invalid))
        x.events.close()
        try await x.assertFailed(opening, code: .internal)
        await x.server.stop()
    }

    func testStartupTimeoutWithoutSSE() async throws {
        let events = ConnectionEventStore()
        let waiter = await events.registerSFTP(id, epoch: epoch)
        do {
            try await waiter.wait(timeout: .zero)
            XCTFail("Expected timeout")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .timedOut)
        }
        await events.unregisterSFTP(waiter.key)
    }
}
