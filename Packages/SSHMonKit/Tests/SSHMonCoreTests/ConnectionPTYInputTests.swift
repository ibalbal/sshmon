import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionPTYInputTests: XCTestCase {
    func testInputAfterInitialWireRouteDoesNotWaitForSSEConnected() async throws {
        let server = ConnectionSocketScript()
        let epoch = "initial-pty"
        let boundary = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": epoch])
        let feed = sseBytes("snapshot", "\(epoch):0", boundary)
            + sseBytes("route", "\(epoch):0", try wireFixture("events.route.json"))
            + sseBytes("snapshotEnd", "\(epoch):1", boundary)
        await server.enqueue(scriptEvents, .stream(epoch: epoch, feed))
        try await enqueuePTY(server, sessionID: "session-example", managed: false, resumed: false)
        let client = ConnectionClient(transport: server)
        let pty = try await client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            requestContext: .init(source: .background)
        )
        _ = try await nextAirTTYTestEvent(await client.events.session(pty.sessionID), "Initial route with connecting SSE state") {
            $0?.route != nil && $0?.state.phase == .connecting
        }
        let marker = Data("first keystroke".utf8)
        try await pty.write(marker)
        let peer = try await server.request(scriptUpgrade("pty"))
        let frame = try await Self.readFrame(from: peer, label: "First keystroke sent before SSE connected")
        XCTAssertEqual(frame.0, AirTTYPTYFrame.data)
        XCTAssertEqual(frame.1, marker)
        await pty.close()
        await server.stop()
    }

    func testImmediatePasteReportsUnsentInputWithoutQueueingIt() async throws {
        let fixture = try await makeSession(managed: true)
        let pty = try XCTUnwrap(fixture.pty as? AirTTYClientPTY)
        let stale = try await pty.write(Data("stale review".utf8), canQueue: false, forGeneration: pty.shellGeneration)
        XCTAssertFalse(stale)
        let pending = await pty.activity.hasPendingInput()
        XCTAssertFalse(pending)

        try await fixture.sse.sendSSE("state", "queue-epoch:3", connectedState())
        try await nextAirTTYTestEvent(await fixture.client.events.session(pty.sessionID), "PTY connected") {
            $0?.state.phase == .connected
        }
        try await pty.write(Data("keystroke".utf8))
        let accepted = try await pty.write(Data("review".utf8), canQueue: false, forGeneration: pty.shellGeneration)
        XCTAssertTrue(accepted)
        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        let key = try await Self.readFrame(from: peer, label: "Keyboard input")
        let review = try await Self.readFrame(from: peer, label: "Current review paste")
        XCTAssertEqual(key.1, Data("keystroke".utf8))
        XCTAssertEqual(review.1, Data("review".utf8))
        await pty.close()
        await fixture.server.stop()
    }

    func testSameSessionReplacementFlushesFIFOAndReportsOverflow() async throws {
        let fixture = try await makeSession(managed: true)
        let first = Data(repeating: 65, count: 32 * 1024)
        let second = Data(repeating: 66, count: 32 * 1024)
        try await fixture.pty.write(first)
        try await fixture.pty.write(second)
        try await fixture.pty.write(Data("abc".utf8))
        var notices = fixture.pty.inputEvents.makeAsyncIterator()
        await assertNext(&notices, .queued(totalBytes: first.count))
        await assertNext(&notices, .queued(totalBytes: first.count + second.count))
        await assertNext(&notices, .queueFull(rejectedBytes: 3))

        try await enqueuePTY(fixture.server, sessionID: "logical-replacement", managed: true, resumed: true)
        async let output = Self.replacementFrames(on: fixture.server)
        let replacement = try await fixture.client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: "pty-session-example", resumeOffset: 0), interactive: false,
            requestContext: .init(source: .background)
        )
        XCTAssertTrue(replacement.resumed)
        XCTAssertEqual(replacement.ptySessionID, fixture.pty.ptySessionID)
        XCTAssertFalse(replacement.clientInstanceID.isEmpty)
        XCTAssertNotEqual(replacement.clientInstanceID, fixture.pty.clientInstanceID)
        let oldPeer = try await fixture.server.request(scriptUpgrade("pty"))
        let oldFrame = try await Self.readFrame(from: oldPeer, label: "Old PTY detach frame")
        XCTAssertEqual(oldFrame.0, 9, "Disconnected-session input must stay off the old wire")

        let (firstFrame, secondFrame) = try await output
        XCTAssertEqual(firstFrame.0, 1)
        XCTAssertEqual(secondFrame.0, 1)
        XCTAssertEqual(firstFrame.1, first)
        XCTAssertEqual(secondFrame.1, second)
        await assertNext(&notices, .flushed(bytes: first.count + second.count))
        await assertNext(&notices, nil)
        await replacement.close()
        await fixture.server.stop()
    }

    func testInStreamNewShellDiscardsQueuedInputWhileAuthUsesOnlyExplicitAnswer() async throws {
        let fixture = try await makeSession(managed: false)
        let pending = Data("stale keystrokes".utf8)
        try await fixture.pty.write(pending)
        var notices = fixture.pty.inputEvents.makeAsyncIterator()
        await assertNext(&notices, .queued(totalBytes: pending.count))

        try await registerTestPromptSource(fixture.client, epoch: "queue-epoch", sessionID: "session-example")
        try await fixture.sse.sendDirectedPrompt(
            AttachmentWireFixture.ssePrompt(promptID: "prompt-example", sessionID: "session-example")
        )
        try await nextAirTTYTestEvent(await fixture.client.events.updates(), "PTY authorization prompt") {
            $0.prompts["prompt-example"] != nil
        }
        let promptPath = "POST /v1/conn/prompts/prompt-example"
        await fixture.server.enqueue(promptPath, .response(status: "204 No Content"))
        let answer = AirTTYPromptAnswer(accepted: true, secret: "explicit-approval")
        try await fixture.client.respond(promptID: "prompt-example", answer)
        let response = try await fixture.server.request(promptPath)
        XCTAssertEqual(try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPromptAnswer.self, from: response.body), answer)

        try await fixture.sse.sendSSE("state", "queue-epoch:4", connectedState())
        await assertNext(&notices, .discarded(bytes: pending.count))

        try await fixture.pty.write(Data("fresh".utf8))
        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        let frame = try await Self.readFrame(from: peer, label: "Input after new shell connects")
        XCTAssertEqual(frame.0, 1)
        XCTAssertEqual(frame.1, Data("fresh".utf8))
        await fixture.pty.close()
        await fixture.server.stop()
    }

    func testHostedShellReplacementDiscardsQueuedInputBeforeSSERecovery() async throws {
        let fixture = try await makeSession(managed: true)
        let pending = Data("stale".utf8)
        try await fixture.pty.write(pending)
        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        try await peer.writeFrame(8, wireFixture("p2/pty.control.shellReplaced.json"))
        let notice = try await nextAirTTYTestEvent(fixture.pty.inputEvents, "Shell replacement discarded stale input") {
            $0 == .discarded(bytes: pending.count)
        }
        XCTAssertEqual(notice, .discarded(bytes: pending.count))
        let ackFrame = try await Self.readFrame(from: peer, label: "ackShellGeneration after Q40 disposal")
        XCTAssertEqual(ackFrame.0, AirTTYPTYFrame.control)
        let ack = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ackFrame.1)
        XCTAssertEqual(ack, .init(shellGeneration: 2))
        await fixture.pty.close()
        await fixture.server.stop()
    }

    func testResumeWhileSSHIsReconnectingTransfersQueueUntilShellReplacement() async throws {
        let fixture = try await makeSession(managed: true)
        let stale = Data("old shell".utf8)
        try await fixture.pty.write(stale)
        var oldNotices = fixture.pty.inputEvents.makeAsyncIterator()
        await assertNext(&oldNotices, .queued(totalBytes: stale.count))

        let id = "returning"
        let state = try fixtureJSON("events.state.reconnecting.json", replacing: ["sessionId": id])
        try await fixture.sse.sendSSE("state", "queue-epoch:3", state)
        try await nextAirTTYTestEvent(await fixture.client.events.session(id), "SSH reconnect in progress") {
            $0?.state.phase == .reconnecting
        }
        try await enqueuePTY(fixture.server, sessionID: id, managed: true, resumed: true)
        let replacement = try await fixture.client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: "pty-session-example", resumeOffset: 0),
            requestContext: .init(source: .background)
        )
        await assertNext(&oldNotices, nil)
        let queued = try await nextAirTTYTestEvent(replacement.inputEvents, "Transferred queue on resumed stream")
        XCTAssertEqual(queued, .queued(totalBytes: stale.count))
        let peer = try await fixture.server.request(scriptUpgrade("pty"), index: 1)
        try await peer.writeFrame(8, wireFixture("p2/pty.control.shellReplaced.json"))
        let discarded = try await nextAirTTYTestEvent(replacement.inputEvents, "Queue discarded on shell replacement")
        XCTAssertEqual(discarded, .discarded(bytes: stale.count))
        let ackFrame = try await Self.readFrame(from: peer, label: "ackShellGeneration before close")
        XCTAssertEqual(ackFrame.0, AirTTYPTYFrame.control)
        let ack = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ackFrame.1)
        XCTAssertEqual(ack, .init(shellGeneration: 2))
        await replacement.close()
        let second = try await Self.readFrame(from: peer, label: "No input sent to reconnecting SSH")
        XCTAssertEqual(second.0, AirTTYPTYFrame.close)
        await fixture.server.stop()
    }

    func testSameIDResumeDiscardsInputWhenShellChangedDuringDetach() async throws {
        let fixture = try await makeSession(managed: true, phase: .connected)
        let id = try XCTUnwrap(fixture.pty.ptySessionID)
        let offset = await fixture.pty.detach()
        let stale = Data("old shell".utf8)
        try await fixture.pty.write(stale)
        var notices = fixture.pty.inputEvents.makeAsyncIterator()
        await assertNext(&notices, .queued(totalBytes: stale.count))

        try await enqueuePTY(
            fixture.server, sessionID: "after-detach", managed: true, resumed: true, ptyID: id, generation: 2
        )
        let resumed = try await fixture.client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: id, resumeOffset: offset), requestContext: .init(source: .background)
        )
        XCTAssertTrue(resumed.resumed)
        XCTAssertEqual(resumed.ptySessionID, id)
        await assertNext(&notices, .discarded(bytes: stale.count))
        await assertNext(&notices, nil)
        let fresh = Data("fresh".utf8)
        try await resumed.write(fresh)
        let peer = try await fixture.server.request(scriptUpgrade("pty"), index: 1)
        let first = try await Self.readFrame(from: peer, label: "No stale input on new shell")
        XCTAssertEqual(first.0, AirTTYPTYFrame.data)
        XCTAssertEqual(first.1, fresh)
        await resumed.close()
        await fixture.server.stop()
    }

    func testInputQueuedAfterLiveShellReplacementUsesNewGeneration() async throws {
        let fixture = try await makeSession(managed: true)
        let id = try XCTUnwrap(fixture.pty.ptySessionID)
        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        let client = try XCTUnwrap(fixture.pty as? AirTTYClientPTY)
        try await peer.writeFrame(8, wireFixture("p2/pty.control.shellReplaced.json"))
        let change = try await nextAirTTYTestEvent(client.orderedEvents, "Live shell replacement")
        XCTAssertEqual(change, .shellReplaced(generation: 2))
        let ackFrame = try await Self.readFrame(from: peer, label: "ackShellGeneration on live replacement")
        XCTAssertEqual(ackFrame.0, AirTTYPTYFrame.control)
        let ack = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ackFrame.1)
        XCTAssertEqual(ack, .init(shellGeneration: 2))
        let offset = await client.detach()
        let pending = Data("new shell".utf8)
        try await client.write(pending)
        try await enqueuePTY(fixture.server, sessionID: "resumed", managed: true, resumed: true, generation: 2)
        let resumed = try await fixture.client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: id, resumeOffset: offset), requestContext: .init(source: .background)
        )
        let next = try await fixture.server.request(scriptUpgrade("pty"), index: 1)
        let frame = try await Self.readFrame(from: next, label: "Input from the same shell generation")
        XCTAssertEqual(frame.1, pending)
        await resumed.close()
        await fixture.server.stop()
    }

    func testInputDroppedBeforeSSHReconnectStateReportsDiscardedBytes() async throws {
        let fixture = try await makeSession(managed: true, phase: .connected)
        let input = Data("unsent!".utf8)
        try await fixture.pty.write(input)
        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        let frame = try await Self.readFrame(from: peer, label: "Input before reconnecting SSE")
        XCTAssertEqual(frame.1, input)
        try await peer.writeFrame(8, wireFixture("p2/pty.control.inputDropped.json"))
        let notice = try await nextAirTTYTestEvent(fixture.pty.inputEvents, "Host reported undelivered input")
        XCTAssertEqual(notice, .discarded(bytes: input.count))
        await fixture.pty.close()
        await fixture.server.stop()
    }

    func testReplacementWithoutResumeDiscardsQueuedInput() async throws {
        let fixture = try await makeSession(managed: true)
        try await fixture.pty.write(Data("old shell".utf8))
        var notices = fixture.pty.inputEvents.makeAsyncIterator()
        await assertNext(&notices, .queued(totalBytes: 9))
        try await enqueuePTY(
            fixture.server, sessionID: "new-logical", managed: true, resumed: false, ptyID: "new-pty"
        )
        let replacement = try await fixture.client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: "pty-session-example", resumeOffset: 0), interactive: false,
            requestContext: .init(source: .background)
        )
        await assertNext(&notices, .discarded(bytes: 9))
        await assertNext(&notices, nil)
        XCTAssertFalse(replacement.resumed)
        XCTAssertEqual(replacement.ptySessionID, "new-pty")
        try await replacement.write(Data("new".utf8))
        let peer = try await fixture.server.request(scriptUpgrade("pty"), index: 1)
        let frame = try await Self.readFrame(from: peer, label: "Input on replacement PTY")
        XCTAssertEqual(frame.0, 1)
        XCTAssertEqual(frame.1, Data("new".utf8))
        await replacement.close()
        await fixture.server.stop()
    }

    func testTerminalFrameDiscardsQueuedInputAndReportsStructuredFailure() async throws {
        let fixture = try await makeSession(managed: true)
        let pending = Data("queued keystrokes".utf8)
        try await fixture.pty.write(pending)
        var notices = fixture.pty.inputEvents.makeAsyncIterator()
        await assertNext(&notices, .queued(totalBytes: pending.count))

        try await fixture.sse.sendSSE("state", "queue-epoch:3", wireFixture("q36/events.state.failed.json"))
        try await nextAirTTYTestEvent(await fixture.client.events.session("session-example"), "PTY failure state") {
            $0?.state.phase == .failed
        }
        let later = Data("queued while the wire is open".utf8)
        try await fixture.pty.write(later)
        await assertNext(&notices, .queued(totalBytes: pending.count + later.count))

        let payload = try wireFixture("q41/pty.error.json")
        let expected = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYPTYErrorControlMessage.self, from: payload
        ).error
        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        try await peer.writeFrame(8, payload)

        do {
            _ = try await fixture.pty.waitExit()
            XCTFail("Expected the remote terminal error")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, expected)
            XCTAssertEqual(error.reason, .revoked)
            XCTAssertNotNil(error.detail?.revokedAt)
        }
        await assertNext(&notices, .discarded(bytes: pending.count + later.count))
        await assertNext(&notices, nil)
        do {
            try await fixture.pty.write(Data("later".utf8))
            XCTFail("A terminal error must reject new input")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error, expected)
        }
        await fixture.server.stop()
    }

    func testConnectedTransportLossRetainsInputUntilSameSessionResumeOrReplacement() async throws {
        try await exerciseTransportLoss(resumed: true, replacementID: "pty-session-example")
        try await exerciseTransportLoss(resumed: false, replacementID: "pty-session-example")
        try await exerciseTransportLoss(resumed: true, replacementID: "new-pty")
    }

    private func exerciseTransportLoss(resumed: Bool, replacementID: String) async throws {
        let fixture = try await makeSession(managed: true, phase: .connected)
        let oldPTY = fixture.pty
        let oldPeer = try await fixture.server.request(scriptUpgrade("pty"))
        let ptyID = try XCTUnwrap(oldPTY.ptySessionID)
        let beforeLoss = Data("input before disconnect".utf8)
        try await oldPTY.write(beforeLoss)
        let oldFrame = try await Self.readFrame(from: oldPeer, label: "Input before disconnect")
        XCTAssertEqual(oldFrame.0, 1)
        XCTAssertEqual(oldFrame.1, beforeLoss)

        oldPeer.close()
        try await assertDaemonUnavailable(oldPTY)

        var notices = oldPTY.inputEvents.makeAsyncIterator()
        let first = Data(repeating: 65, count: 32 * 1024)
        let second = Data(repeating: 66, count: 32 * 1024)
        try await oldPTY.write(first)
        await assertNext(&notices, .queued(totalBytes: first.count))
        try await oldPTY.write(second + Data("overflow".utf8))
        await assertNext(&notices, .queued(totalBytes: first.count + second.count))
        await assertNext(&notices, .queueFull(rejectedBytes: 8))

        let offset = await oldPTY.detach()
        try await enqueuePTY(
            fixture.server, sessionID: "replacement", managed: true, resumed: resumed, ptyID: replacementID
        )
        let sameSession = resumed && replacementID == ptyID
        async let replay = Self.readReplay(on: fixture.server, sameSession: sameSession)
        let replacement = try await fixture.client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm",
            resume: .init(ptySessionID: ptyID, resumeOffset: offset), interactive: false,
            requestContext: .init(source: .background)
        )
        XCTAssertEqual(replacement.resumed, resumed)
        XCTAssertEqual(replacement.ptySessionID, replacementID)
        let peer = try await fixture.server.request(scriptUpgrade("pty"), index: 1)
        if let (firstFrame, secondFrame) = try await replay {
            XCTAssertEqual(firstFrame.0, 1)
            XCTAssertEqual(secondFrame.0, 1)
            XCTAssertEqual(firstFrame.1, first)
            XCTAssertEqual(secondFrame.1, second)
            await assertNext(&notices, .flushed(bytes: first.count + second.count))
        } else {
            await assertNext(&notices, .discarded(bytes: first.count + second.count))
        }
        await assertNext(&notices, nil)
        let fresh = Data("fresh input".utf8)
        try await replacement.write(fresh)
        let freshFrame = try await Self.readFrame(from: peer, label: "Fresh input on replacement PTY")
        XCTAssertEqual(freshFrame.0, 1)
        XCTAssertEqual(freshFrame.1, fresh, "Only a verified same-session resume may receive queued input")
        await replacement.close()
        await fixture.server.stop()
    }

    private nonisolated static func readReplay(
        on server: ConnectionSocketScript, sameSession: Bool
    ) async throws -> ((UInt8, Data), (UInt8, Data))? {
        guard sameSession else { return nil }
        let peer = try await server.request(scriptUpgrade("pty"), index: 1)
        return try await (
            readFrame(from: peer, label: "First replayed frame"),
            readFrame(from: peer, label: "Second replayed frame")
        )
    }

    func testUnmanagedTransportLossDiscardsQueuedInputAndEndsInputEvents() async throws {
        let fixture = try await makeSession(managed: false)
        let input = Data("queued".utf8)
        try await fixture.pty.write(input)
        var notices = fixture.pty.inputEvents.makeAsyncIterator()
        await assertNext(&notices, .queued(totalBytes: input.count))

        let peer = try await fixture.server.request(scriptUpgrade("pty"))
        peer.close()
        try await assertDaemonUnavailable(fixture.pty)
        await assertNext(&notices, .discarded(bytes: input.count))
        await assertNext(&notices, nil)
        do {
            try await fixture.pty.write(input)
            XCTFail("An ended unmanaged attachment must reject further input")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .daemonUnavailable)
        }
        await fixture.server.stop()
    }

    private struct Fixture: Sendable {
        let server: ConnectionSocketScript
        let client: ConnectionClient
        let sse: ConnectionScriptRequest
        let pty: any PTYHandle
    }

    private func makeSession(managed: Bool, phase: AirTTYSessionPhase = .reconnecting) async throws -> Fixture {
        let server = ConnectionSocketScript()
        let epoch = "queue-epoch"
        let boundary = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": epoch])
        let initial = sseBytes("snapshot", "\(epoch):0", boundary)
            + sseBytes("snapshotEnd", "\(epoch):0", boundary)
            + sseBytes("state", "\(epoch):1", connectedState())
        await server.enqueue(scriptEvents, .stream(epoch: epoch, initial))
        try await enqueuePTY(server, sessionID: "session-example", managed: managed, resumed: false)
        let client = ConnectionClient(transport: server)
        let pty = try await client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false,
            requestContext: .init(source: .background)
        )
        let sse = try await server.request(scriptEvents)
        let states = await client.events.session("session-example")
        if phase == .reconnecting {
            try await sse.sendSSE("state", "\(epoch):2", wireFixture("events.state.reconnecting.json"))
        }
        _ = try await nextAirTTYTestEvent(states, "Initial session phase \(phase)") {
            $0?.state.phase == phase
        }
        return Fixture(server: server, client: client, sse: sse, pty: pty)
    }

    private func enqueuePTY(
        _ server: ConnectionSocketScript, sessionID: String, managed: Bool, resumed: Bool,
        ptyID: String = "pty-session-example", generation: UInt64 = 1
    ) async throws {
        await server.enqueue(
            scriptTicket, .response(body: try fixtureJSON("ticket.response.json", replacing: ["sessionId": sessionID]))
        )
        var session: [String: Any] = [
            "type": "session", "resumed": resumed, "replayFrom": 0, "replayUntil": 0,
            "control": ["role": "controller", "writeMode": "exclusive"]
        ]
        if managed { session["ptySessionId"] = ptyID }
        session["shellGeneration"] = generation
        let payload = streamFrame(8, try JSONSerialization.data(withJSONObject: session))
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(payload))
    }

    private func assertNext(
        _ iterator: inout AsyncStream<AirTTYPTYInputEvent>.Iterator,
        _ expected: AirTTYPTYInputEvent?,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let notice = await iterator.next(isolation: MainActor.shared)
        XCTAssertEqual(notice, expected, file: file, line: line)
    }

    private func assertDaemonUnavailable(_ handle: any PTYHandle) async throws {
        do {
            _ = try await handle.waitExit()
            XCTFail("A PTY without a terminal frame must end with a channel error")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .daemonUnavailable)
            XCTAssertEqual(error.stage, .channel)
            XCTAssertTrue(error.retryable)
        }
    }

    private nonisolated static func replacementFrames(on server: ConnectionSocketScript) async throws -> ((UInt8, Data), (UInt8, Data)) {
        let peer = try await server.request(scriptUpgrade("pty"), index: 1)
        return try await (
            readFrame(from: peer, label: "First queued frame on replacement PTY"),
            readFrame(from: peer, label: "Second queued frame on replacement PTY")
        )
    }

    private nonisolated static func readFrame(
        from peer: ConnectionScriptRequest, label: String
    ) async throws -> (UInt8, Data) {
        try await withAirTTYTestDeadline(label, unblock: { peer.close() }) {
            try await peer.readFrame()
        }
    }
}
