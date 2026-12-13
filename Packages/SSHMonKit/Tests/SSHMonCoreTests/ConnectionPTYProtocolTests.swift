import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionPTYProtocolTests: XCTestCase {
    func testSameIDResumeCannotReplayInputWithoutGeneration() async throws {
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":3}"#)
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":3,"shellGeneration":0}"#)
    }

    func testResumeCannotInferReplayFromRequestedOffset() async throws {
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"shellGeneration":1}"#)
    }

    private func rejectResume(_ invalidSession: String) async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "metadata"))
        let ticket = try wireFixture("ticket.response.json")
        let route = streamFrame(8, try wireFixture("stream.pty.route.json"))
        for session in [try wireFixture("pty-session-control.json"), Data(invalidSession.utf8)] {
            await server.enqueue(scriptTicket, .response(body: ticket))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(streamFrame(8, session) + route))
        }
        let client = ConnectionClient(transport: server)
        let old = try await client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
        )
        let id = try XCTUnwrap(old.ptySessionID)
        let offset = await old.detach()
        let input = Data("pending".utf8)
        try await old.write(input)
        let queued = try await nextAirTTYTestEvent(old.inputEvents, "Queued on detached PTY")
        XCTAssertEqual(queued, .queued(totalBytes: input.count))
        do {
            let unexpected = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                resume: .init(ptySessionID: id, resumeOffset: offset), requestContext: .init(source: .background)
            )
            await unexpected.close()
            XCTFail("Accepted invalid session frame")
        } catch let error as AirTTYConnError {
            assertProtocolError(error)
        }
        let discarded = try await nextAirTTYTestEvent(old.inputEvents, "Invalid metadata must discard the queue")
        XCTAssertEqual(discarded, .discarded(bytes: input.count))
        let replacement = try await server.request(scriptUpgrade("pty"), index: 1)
        let bytes = try await withAirTTYTestDeadline("Close before transfer", unblock: { replacement.socket.close() }) {
            try await replacement.socket.read(maxBytes: 1)
        }
        XCTAssertTrue(bytes.isEmpty, "Queued input must never reach an unverified shell")
        await server.stop()
    }

    func testControlFieldsCannotEnableUnnegotiatedBehavior() throws {
        let examples = [
            ("pty.hosted", "pty-session-control.json"),
            ("pty.shellGeneration", "pty-session-control.json"),
            ("pty.replayFrom", "pty-session-control.json"),
            ("pty.shellGeneration", "p2/pty.control.shellReplaced.json"),
            ("pty.inputDropped", "p2/pty.control.inputDropped.json")
        ]
        let baseline = Set(AirTTYProtocolHandshake.baseline)
        for (excluded, file) in examples {
            let message = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYControlMessage.self, from: wireFixture(file))
            try message.validate(capabilities: baseline)
            XCTAssertThrowsError(try message.validate(capabilities: baseline.subtracting([excluded]))) {
                self.assertProtocolError($0)
            }
        }
    }

    func testOldPTYControlCannotUseCapabilitiesAfterInstanceChange() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "old"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let start = streamFrame(8, try wireFixture("pty-session-control.json"))
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(start))
        let client = ConnectionClient(transport: server)
        let handle = try await client.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
        )
        let wire = try await server.request(scriptUpgrade("pty"))
        var reply = ConnectionScriptReply.response(body: try wireFixture("plan.response.json"))
        reply.instance = "new"
        await server.enqueue("POST /v1/conn/plan", reply)
        let plan = try await client.plan(connectionTestTarget)
        XCTAssertFalse(plan.candidates.isEmpty)
        try await wire.socket.write(
            streamFrame(8, wireFixture("p2/pty.control.shellReplaced.json"))
                + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
        )
        do {
            let code = try await handle.waitExit()
            XCTFail("Accepted control from stale instance and exited with \(String(describing: code))")
        } catch let error as AirTTYConnError {
            assertProtocolError(error)
        }
        await server.stop()
    }

    func testIncompleteOrInvalidLiveControlsEndStream() async throws {
        for invalid in [
            #"{"type":"shellReplaced"}"#, #"{"type":"shellReplaced","shellGeneration":0}"#,
            #"{"type":"inputDropped"}"#, #"{"type":"inputDropped","bytes":-1}"#,
            #"{"type":"overflow_reset","baseOffset":2}"#, #"{"type":"overflow_reset","recoveryBytes":0}"#,
            #"{"type":"overflow_reset","baseOffset":2,"recoveryBytes":-1}"#
        ] {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptEvents, .stream(epoch: "metadata"))
            await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
            let frames = streamFrame(8, try wireFixture("pty-session-control.json"))
                + streamFrame(8, try wireFixture("stream.pty.route.json"))
                + streamFrame(8, Data(invalid.utf8))
                + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(frames))
            let client = ConnectionClient(transport: server)
            let handle = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
            )
            do {
                let code = try await handle.waitExit()
                XCTFail("Accepted \(invalid) and exited with \(String(describing: code))")
            } catch let error as AirTTYConnError {
                assertProtocolError(error)
            }
            await server.stop()
        }
    }

    private func assertProtocolError(_ error: any Error, file: StaticString = #filePath, line: UInt = #line) {
        let failure = error as? AirTTYConnError
        XCTAssertEqual(failure?.code, .internal, file: file, line: line)
        XCTAssertEqual(failure?.stage, .channel, file: file, line: line)
        XCTAssertEqual(failure?.retryable, false, file: file, line: line)
    }
}
