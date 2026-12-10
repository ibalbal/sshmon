import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionPTYInputTests: XCTestCase {
    func testSameSessionReplacementFlushesFIFOAndReportsOverflow() async throws {
        let fixture = try await makeSession(managed: true)
        let first = Data(repeating: 65, count: 32 * 1024)
        let second = Data(repeating: 66, count: 32 * 1024)
        try await fixture.pty.write(first)
        try await fixture.pty.write(second)
        try await fixture.pty.write(Data("abc".utf8))
        let notice = try await firstNotice(fixture.pty)
        XCTAssertEqual(notice, .queueFull(rejectedBytes: 3))

        try await enqueuePTY(fixture.server, sessionID: "logical-replacement", managed: true, resumed: true)
        async let output = Self.replacementFrames(on: fixture.server)
        let replacement = try await fixture.client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: "pty-session-example", resumeOffset: 0), interactive: false
        )
        XCTAssertTrue(replacement.resumed)
        XCTAssertEqual(replacement.ptySessionID, fixture.pty.ptySessionID)
        XCTAssertFalse(replacement.clientInstanceID.isEmpty)
        XCTAssertNotEqual(replacement.clientInstanceID, fixture.pty.clientInstanceID)
        let oldPeer = try await fixture.server.request(scriptUpgrade("pty"))
        let oldFrame = try await Self.readFrame(from: oldPeer)
        XCTAssertEqual(oldFrame.0, 9, "Disconnected-session input must stay off the old wire")

        let (firstFrame, secondFrame) = try await output
        XCTAssertEqual(firstFrame.0, 1)
        XCTAssertEqual(secondFrame.0, 1)
        XCTAssertEqual(firstFrame.1, first)
        XCTAssertEqual(secondFrame.1, second)
        await replacement.close()
        await fixture.server.stop()
    }

    func testInStreamNewShellDiscardsQueuedInputWhileAuthUsesOnlyExplicitAnswer() async throws {
        let fixture = try await makeSession(managed: false)
        let pending = Data("stale keystrokes".utf8)
        try await fixture.pty.write(pending)

        try await fixture.sse.sendSSE("prompt", "queue-epoch:3", wireFixture("events.prompt.json"))
        try await connectionTestEventually { await fixture.client.events.current.prompts["prompt-example"] != nil }
        let promptPath = "POST /v1/conn/prompts/prompt-example"
        await fixture.server.enqueue(promptPath, .response(status: "204 No Content"))
        let answer = AirTTYPromptAnswer(accepted: true, secret: "explicit-approval")
        try await fixture.client.respond(promptID: "prompt-example", answer)
        let response = try await fixture.server.request(promptPath)
        XCTAssertEqual(try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPromptAnswer.self, from: response.body), answer)

        try await fixture.sse.sendSSE("state", "queue-epoch:4", connectedState())
        let notice = try await firstNotice(fixture.pty)
        XCTAssertEqual(notice, .discarded(bytes: pending.count))

        try await fixture.pty.write(Data("fresh".utf8))
        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        let frame = try await Self.readFrame(from: peer)
        XCTAssertEqual(frame.0, 1)
        XCTAssertEqual(frame.1, Data("fresh".utf8))
        await fixture.pty.close()
        await fixture.server.stop()
    }

    func testReplacementWithoutResumeDiscardsQueuedInput() async throws {
        let fixture = try await makeSession(managed: true)
        try await fixture.pty.write(Data("old shell".utf8))
        try await enqueuePTY(
            fixture.server, sessionID: "new-logical", managed: true, resumed: false, ptyID: "new-pty"
        )
        let replacement = try await fixture.client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: "pty-session-example", resumeOffset: 0), interactive: false
        )
        let notice = try await firstNotice(fixture.pty)
        XCTAssertEqual(notice, .discarded(bytes: 9))
        XCTAssertFalse(replacement.resumed)
        XCTAssertEqual(replacement.ptySessionID, "new-pty")
        try await replacement.write(Data("new".utf8))
        let peer = try await fixture.server.request(scriptUpgrade("pty"), index: 1)
        let frame = try await Self.readFrame(from: peer)
        XCTAssertEqual(frame.0, 1)
        XCTAssertEqual(frame.1, Data("new".utf8))
        await replacement.close()
        await fixture.server.stop()
    }

    func testTerminalFrameDiscardsQueuedInputAndReportsStructuredFailure() async throws {
        let fixture = try await makeSession(managed: true)
        let pending = Data("queued keystrokes".utf8)
        try await fixture.pty.write(pending)

        try await fixture.sse.sendSSE("state", "queue-epoch:3", wireFixture("q36/events.state.failed.json"))
        try await connectionTestEventually {
            await fixture.client.events.current.sessions["session-example"]?.state.phase == .failed
        }
        let later = Data("queued while the wire is open".utf8)
        try await fixture.pty.write(later)

        let payload = try wireFixture("q41/pty.error.json")
        let expected = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYPTYErrorControlMessage.self, from: payload
        ).error
        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        try await peer.socket.write(streamFrame(8, payload))

        do {
            _ = try await fixture.pty.waitExit()
            XCTFail("Expected the remote terminal error")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, expected)
            XCTAssertEqual(error.reason, .revoked)
            XCTAssertNotNil(error.detail?.revokedAt)
        }
        let notice = try await firstNotice(fixture.pty)
        XCTAssertEqual(notice, .discarded(bytes: pending.count + later.count))
        do {
            try await fixture.pty.write(Data("later".utf8))
            XCTFail("A terminal error must reject new input")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, expected)
        }
        await fixture.server.stop()
    }

    private struct Fixture: Sendable {
        let server: ConnectionSocketScript
        let client: ConnectionClient
        let sse: ConnectionScriptRequest
        let pty: any PTYHandle
    }

    private func makeSession(managed: Bool) async throws -> Fixture {
        let server = ConnectionSocketScript()
        let epoch = "queue-epoch"
        let boundary = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": epoch])
        let initial = sseBytes("snapshot", "\(epoch):0", boundary)
            + sseBytes("snapshotEnd", "\(epoch):0", boundary)
            + sseBytes("state", "\(epoch):1", connectedState())
        await server.enqueue(scriptEvents, .stream(initial))
        try await enqueuePTY(server, sessionID: "session-example", managed: managed, resumed: false)
        let client = ConnectionClient(transport: server)
        let pty = try await client.openPTY(connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false)
        let sse = try await server.request(scriptEvents)
        try await sse.sendSSE("state", "\(epoch):2", wireFixture("events.state.reconnecting.json"))
        try await connectionTestEventually { await client.events.current.sessions["session-example"]?.state.phase == .reconnecting }
        return Fixture(server: server, client: client, sse: sse, pty: pty)
    }

    private func enqueuePTY(
        _ server: ConnectionSocketScript, sessionID: String, managed: Bool, resumed: Bool,
        ptyID: String = "pty-session-example"
    ) async throws {
        await server.enqueue(
            scriptTicket, .response(body: try fixtureJSON("ticket.response.json", replacing: ["sessionId": sessionID]))
        )
        let session: [String: Any] = managed
            ? ["type": "session", "ptySessionId": ptyID, "resumed": resumed]
            : ["type": "session", "resumed": resumed]
        let payload = streamFrame(8, try JSONSerialization.data(withJSONObject: session))
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(payload))
    }

    private func firstNotice(_ handle: any PTYHandle) async throws -> AirTTYPTYInputEvent {
        try await connectionTestDeadline {
            for await notice in handle.inputEvents { return notice }
            throw ConnectionTestFailure.unexpectedEOF
        }
    }

    private nonisolated static func replacementFrames(on server: ConnectionSocketScript) async throws -> ((UInt8, Data), (UInt8, Data)) {
        let peer = try await server.request(scriptUpgrade("pty"), index: 1)
        return try await (readFrame(from: peer), readFrame(from: peer))
    }

    private nonisolated static func readFrame(from peer: ConnectionScriptRequest) async throws -> (UInt8, Data) {
        try await connectionTestDeadline(unblock: { peer.socket.close() }) {
            try await peer.readFrame()
        }
    }
}
