import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionPTYProtocolTests: XCTestCase {
    private static let validControl = #""control":{"role":"controller","writeMode":"exclusive"}"#

    func testSameIDResumeCannotReplayInputWithoutGeneration() async throws {
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4096,"replayUntil":4096,\#(Self.validControl)}"#)
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4096,"replayUntil":4096,"shellGeneration":0,\#(Self.validControl)}"#)
    }

    func testResumeCannotInferReplayFromOrReplayUntilOrControl() async throws {
        // Each negative fixture corrupts ONLY the target field so no case passes for the wrong reason.
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayUntil":4096,"shellGeneration":1,\#(Self.validControl)}"#)
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4096,"shellGeneration":1,\#(Self.validControl)}"#)
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4097,"replayUntil":4096,"shellGeneration":1,\#(Self.validControl)}"#)
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4096,"replayUntil":4096,"shellGeneration":1}"#)
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4096,"replayUntil":4096,"shellGeneration":1,"control":{"role":"admin","writeMode":"exclusive"}}"#)
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4096,"replayUntil":4096,"shellGeneration":1,"control":{"role":"controller","writeMode":"invalid"}}"#)
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4096,"replayUntil":4096,"shellGeneration":1,\#(Self.validControl),"accessScope":""}"#)
    }

    func testCrossHandleMonotonicityRejectsRegressingReplayFromAndWritableGeneration() async throws {
        // 1. Same hosted session resume with replayFrom < requested/baseline offset (4095 < 4096).
        try await rejectResume(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4095,"replayUntil":4096,"shellGeneration":1,\#(Self.validControl)}"#)

        // 2. Same hosted session where handle #1 advanced to writable shellGeneration 2, then resume regresses to 1.
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "m6-gen"))
        let ticket = try wireFixture("ticket.response.json")
        let route = streamFrame(8, try wireFixture("stream.pty.route.json"))
        let firstFrames = streamFrame(8, try wireFixture("pty-session-control.json"))
            + route
            + streamFrame(8, try wireFixture("p2/pty.control.shellReplaced.json"))
        let regressedGen = Data(#"{"type":"session","ptySessionId":"pty-session-example","resumed":true,"replayFrom":4096,"replayUntil":4096,"shellGeneration":1,\#(Self.validControl)}"#.utf8)
        await server.enqueue(scriptTicket, .response(body: ticket))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(firstFrames))
        await server.enqueue(scriptTicket, .response(body: ticket))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(streamFrame(8, regressedGen) + route))

        let client = ConnectionClient(transport: server)
        do {
            let first = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                requestContext: .init(source: .background)
            )
            let firstPTY = try XCTUnwrap(first as? AirTTYClientPTY)
            let replaced = try await nextAirTTYTestEvent(firstPTY.orderedEvents, "shellReplaced(2) on handle #1")
            XCTAssertEqual(replaced, .shellReplaced(generation: 2))
            let offset = await firstPTY.detach()
            do {
                let unexpected = try await client.openPTY(
                    connectionTestTarget, size: connectionTestSize, term: "xterm",
                    resume: .init(ptySessionID: "pty-session-example", resumeOffset: offset),
                    requestContext: .init(source: .background)
                )
                await unexpected.close()
                XCTFail("Expected non-retryable protocol error when writable shellGeneration regresses across handles")
            } catch let error as AirTTYConnError {
                assertProtocolError(error)
            }
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }

        // 3. Cold restore (no prior handle) with replayFrom < requested resumeOffset must also fail.
        let coldServer = ConnectionSocketScript()
        await coldServer.enqueue(scriptEvents, .stream(epoch: "m6-cold"))
        await coldServer.enqueue(scriptTicket, .response(body: ticket))
        let coldRegressed = Data(#"{"type":"session","ptySessionId":"pty-cold","resumed":true,"replayFrom":499,"replayUntil":500,"shellGeneration":1,\#(Self.validControl)}"#.utf8)
        await coldServer.enqueue(scriptUpgrade("pty"), .upgrade(streamFrame(8, coldRegressed) + route))
        let coldClient = ConnectionClient(transport: coldServer)
        do {
            let unexpected = try await coldClient.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                resume: .init(ptySessionID: "pty-cold", resumeOffset: 500),
                requestContext: .init(source: .background)
            )
            await unexpected.close()
            XCTFail("Expected protocol error when cold resume replayFrom regresses below resumeOffset")
        } catch let error as AirTTYConnError {
            assertProtocolError(error)
        }
        await coldServer.stop()
    }

    func testCrossHandleResumeAllowsHistoricalOutputGenerationAndResetsOnNewSession() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "m6-legal"))
        let ticket = try wireFixture("ticket.response.json")
        let route = streamFrame(8, try wireFixture("stream.pty.route.json"))
        let session1 = Data(#"{"type":"session","ptySessionId":"pty-hist","resumed":false,"replayFrom":100,"replayUntil":100,"shellGeneration":2,\#(Self.validControl)}"#.utf8)
        let session2 = Data(#"{"type":"session","ptySessionId":"pty-hist","resumed":true,"replayFrom":100,"replayUntil":104,"shellGeneration":2,\#(Self.validControl)}"#.utf8)
        let histGen1 = try AirTTYConnectionJSON.makeEncoder().encode(
            AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 100)
        )
        let session3New = Data(#"{"type":"session","ptySessionId":"pty-fresh","resumed":false,"replayFrom":0,"replayUntil":0,"shellGeneration":1,\#(Self.validControl)}"#.utf8)
        let freshGen1 = try AirTTYConnectionJSON.makeEncoder().encode(
            AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 0)
        )
        await server.enqueue(scriptTicket, .response(body: ticket))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(streamFrame(8, session1) + route))
        await server.enqueue(scriptTicket, .response(body: ticket))
        await server.enqueue(
            scriptUpgrade("pty"),
            .upgrade(streamFrame(8, session2) + route + streamFrame(8, histGen1) + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 100)) + streamFrame(1, Data("hist".utf8)) + streamFrame(3, Data(#"{"exitCode":0}"#.utf8)))
        )
        await server.enqueue(scriptTicket, .response(body: ticket))
        await server.enqueue(
            scriptUpgrade("pty"),
            .upgrade(streamFrame(8, session3New) + route + streamFrame(8, freshGen1) + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)) + streamFrame(1, Data("ok".utf8)) + streamFrame(3, Data(#"{"exitCode":0}"#.utf8)))
        )

        let client = ConnectionClient(transport: server)
        do {
            let first = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                requestContext: .init(source: .background)
            )
            let offset1 = await first.detach()
            XCTAssertEqual(offset1, 100)

            // Same session resume at writable gen 2 MUST allow historical outputGeneration 1.
            let resumed = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                resume: .init(ptySessionID: "pty-hist", resumeOffset: offset1),
                requestContext: .init(source: .background)
            )
            let resumedPTY = try XCTUnwrap(resumed as? AirTTYClientPTY)
            let resumedEvents = try await withAirTTYTestDeadline("Historical gen-1 output") {
                var collected: [AirTTYTerminalEvent] = []
                for await event in resumedPTY.orderedEvents { collected.append(event) }
                return collected
            }
            XCTAssertEqual(resumedEvents, [
                .outputSize(cols: 80, rows: 24, atOffset: 100),
                .output(.init(bytes: Data("hist".utf8), kind: .replay, offsets: 100..<104, shellGeneration: 1)),
                .replayEnded(at: 104)
            ])
            let resumedExit = try await resumedPTY.waitExit()
            XCTAssertEqual(resumedExit, 0)

            // New/replaced session (resumed == false, new ptySessionId) MUST reset baseline to offset 0, gen 1.
            let replaced = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm",
                resume: .init(ptySessionID: "pty-hist", resumeOffset: 104),
                requestContext: .init(source: .background)
            )
            let replacedPTY = try XCTUnwrap(replaced as? AirTTYClientPTY)
            let replacedEvents = try await withAirTTYTestDeadline("Replaced session output") {
                var collected: [AirTTYTerminalEvent] = []
                for await event in replacedPTY.orderedEvents { collected.append(event) }
                return collected
            }
            XCTAssertEqual(replacedEvents, [
                .outputSize(cols: 80, rows: 24, atOffset: 0),
                .output(.init(bytes: Data("ok".utf8), kind: .live, offsets: 0..<2, shellGeneration: 1))
            ])
            let replacedExit = try await replacedPTY.waitExit()
            XCTAssertEqual(replacedExit, 0)
            await server.stop()
        } catch {
            await server.stop()
            throw error
        }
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
            XCTFail("Accepted invalid session frame: \(invalidSession)")
        } catch let error as AirTTYConnError {
            assertProtocolError(error)
        }
        let discarded = try await nextAirTTYTestEvent(old.inputEvents, "Invalid metadata must discard the queue")
        XCTAssertEqual(discarded, .discarded(bytes: input.count))
        let replacement = try await server.request(scriptUpgrade("pty"), index: 1)
        let bytes = try await withAirTTYTestDeadline("Close before transfer", unblock: { replacement.close() }) {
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
            ("pty.replayUntil", "pty-session-control.json"),
            ("pty.hosted", "p2/pty.control.replayBoundary.json"),
            ("pty.replayFrom", "p2/pty.control.replayBoundary.json"),
            ("pty.replayUntil", "p2/pty.control.replayBoundary.json"),
            ("pty.shellGeneration", "p2/pty.control.replayBoundary.json"),
            ("pty.outputGeneration", "p2/pty.control.outputGeneration.json"),
            ("pty.shellGeneration", "p2/pty.control.outputGeneration.json"),
            ("pty.outputSize", "p2/pty.control.outputSize.json"),
            ("pty.outputGeneration", "p2/pty.control.ackShellGeneration.json"),
            ("pty.shellGeneration", "p2/pty.control.ackShellGeneration.json"),
            ("pty.shellGeneration", "p2/pty.control.shellReplaced.json"),
            ("pty.inputDropped", "p2/pty.control.inputDropped.json"),
            ("pty.resumeIntent", "p2/pty.control.session.lease.json"),
            ("pty.closeRequest", "p2/pty.control.closeDenied.json")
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
        for controlFixture in [
            "p2/pty.control.shellReplaced.json",
            "p2/pty.control.replayBoundary.json",
            "p2/pty.control.outputGeneration.json",
            "p2/pty.control.outputSize.json",
            "p2/pty.control.closeDenied.json"
        ] {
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
            try await wire.write(
                streamFrame(8, wireFixture(controlFixture))
                    + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
            )
            do {
                let code = try await handle.waitExit()
                XCTFail("Accepted \(controlFixture) from stale instance and exited with \(String(describing: code))")
            } catch let error as AirTTYConnError {
                assertProtocolError(error)
            }
            await server.stop()
        }
    }

    func testIncompleteOrInvalidLiveControlsEndStream() async throws {
        // pty-session-control.json starts at replayFrom=4096, shellGeneration=1.
        for invalid in [
            #"{"type":"shellReplaced"}"#,
            #"{"type":"shellReplaced","shellGeneration":0}"#,
            #"{"type":"shellReplaced","shellGeneration":1}"#,
            #"{"type":"inputDropped"}"#,
            #"{"type":"inputDropped","bytes":-1}"#,
            #"{"type":"overflow_reset","baseOffset":2}"#,
            #"{"type":"overflow_reset","recoveryBytes":0}"#,
            #"{"type":"overflow_reset","baseOffset":2,"recoveryBytes":-1}"#,
            #"{"type":"replayBoundary","shellGeneration":1,\#(Self.validControl)}"#,
            #"{"type":"replayBoundary","currentOffset":4096,"shellGeneration":0,\#(Self.validControl)}"#,
            #"{"type":"replayBoundary","currentOffset":4096,"shellGeneration":1}"#,
            #"{"type":"replayBoundary","currentOffset":4095,"shellGeneration":1,\#(Self.validControl)}"#,
            #"{"type":"outputGeneration","shellGeneration":1}"#,
            #"{"type":"outputGeneration","atOffset":4096}"#,
            #"{"type":"outputGeneration","shellGeneration":0,"atOffset":4096}"#,
            #"{"type":"outputGeneration","shellGeneration":1,"atOffset":4095}"#,
            #"{"type":"outputSize","cols":80,"rows":24}"#,
            #"{"type":"outputSize","cols":1,"rows":24,"atOffset":4096}"#,
            #"{"type":"outputSize","cols":80,"rows":0,"atOffset":4096}"#,
            #"{"type":"outputSize","cols":80,"rows":24,"atOffset":4095}"#,
            #"{"type":"ackShellGeneration","shellGeneration":1}"#,
            #"{"type":"presence_update","writeMode":"exclusive"}"#,
            #"{"type":"presence_update","yourRole":"admin","writeMode":"exclusive"}"#,
            #"{"type":"presence_update","yourRole":"observer","writeMode":"invalid"}"#,
            #"{"type":"presence_update","yourRole":"observer","writeMode":"exclusive","controlLease":"lease-1"}"#,
            #"{"type":"control_denied","yourRole":"invalid","reason":"denied"}"#,
            #"{"type":"control_denied","reason":"denied","controlLease":"lease-1"}"#,
            #"{"type":"closeDenied","reason":"denied"}"#,
            #"{"type":"closeDenied","requestID":"","reason":"denied"}"#,
            #"{"type":"closeDenied","requestID":"req-1"}"#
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

    func testOutputGenerationRegressionAndMissingGenerationEndStream() async throws {
        let gen2 = try AirTTYConnectionJSON.makeEncoder().encode(
            AirTTYPTYOutputGenerationControlMessage(shellGeneration: 2, atOffset: 4096)
        )
        let gen1 = try AirTTYConnectionJSON.makeEncoder().encode(
            AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 4096)
        )
        let sequences: [Data] = [
            // Real data before any outputGeneration frame.
            streamFrame(1, Data("unmarked".utf8)),
            // Generation regression within the same session (2 -> 1).
            streamFrame(8, gen2) + streamFrame(8, gen1) + streamFrame(1, Data("regressed".utf8)),
            // Generation regression after advancing offset.
            streamFrame(8, gen2) + streamFrame(1, Data("ab".utf8))
                + streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(
                    AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 4098)
                )),
            // replayBoundary shellGeneration regression after shellReplaced(2).
            streamFrame(8, try wireFixture("p2/pty.control.shellReplaced.json"))
                + streamFrame(8, Data(#"{"type":"replayBoundary","currentOffset":4096,"shellGeneration":1,\#(Self.validControl)}"#.utf8))
        ]
        for sequence in sequences {
            let server = ConnectionSocketScript()
            await server.enqueue(scriptEvents, .stream(epoch: "gen-check"))
            await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
            let frames = streamFrame(8, try wireFixture("pty-session-control.json"))
                + streamFrame(8, try wireFixture("stream.pty.route.json"))
                + sequence
                + streamFrame(3, Data(#"{"exitCode":0}"#.utf8))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(frames))
            let client = ConnectionClient(transport: server)
            let handle = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
            )
            do {
                let code = try await handle.waitExit()
                XCTFail("Expected protocol error, got exit \(String(describing: code))")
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

    // M1: Bounded input feedback buffer caps memory and losslessly accumulates byte totals under flood.
    func testBoundedInputFeedbackBufferAccumulatesLosslesslyUnderFlood() async throws {
        let feedback = AirTTYInputFeedbackBuffer(maxBuffered: 8)
        for i in 1...50 {
            XCTAssertTrue(feedback.yield(.input(.queued(totalBytes: i * 10))))
            XCTAssertTrue(feedback.yield(.input(.queueFull(rejectedBytes: 3))))
            XCTAssertTrue(feedback.yield(.input(.discarded(bytes: 5))))
            XCTAssertTrue(feedback.yield(.input(.flushed(bytes: 7))))
            XCTAssertTrue(feedback.yield(.controlDenied(reason: "denied-\(i)")))
        }
        feedback.finish()
        XCTAssertFalse(feedback.yield(.input(.discarded(bytes: 1))), "Finished feedback buffer must reject late yields")
        XCTAssertLessThanOrEqual(feedback.peakBufferedCount, 8)
        XCTAssertGreaterThan(feedback.coalescedCount, 0)

        var totalQueueFull = 0, totalDiscarded = 0, totalFlushed = 0
        var lastQueued = 0, lastDenied = ""
        for await event in feedback.stream() {
            switch event {
            case .input(.queued(let n)): lastQueued = n
            case .input(.queueFull(let n)): totalQueueFull += n
            case .input(.discarded(let n)): totalDiscarded += n
            case .input(.flushed(let n)): totalFlushed += n
            case .controlDenied(let reason, .write): lastDenied = reason
            default: XCTFail("Unexpected event \(event)")
            }
        }
        XCTAssertEqual(lastQueued, 500)
        XCTAssertEqual(totalQueueFull, 150)
        XCTAssertEqual(totalDiscarded, 250)
        XCTAssertEqual(totalFlushed, 350)
        XCTAssertEqual(lastDenied, "denied-50")

        // Real AirTTYClientPTY under 80 rejected exclusive-observer writes without draining stays bounded.
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "m1-pty", try AttachmentWireFixture.sseSnapshot(epoch: "m1-pty")))
        await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-m1", ticket: "tm1"))
        let head = try AttachmentWireFixture.sessionFrame(
            ptySessionID: "pty-m1", resumed: false, replayFrom: 0, replayUntil: 0,
            role: "observer", writeMode: "exclusive", controllerDeviceName: "Owner"
        ) + AttachmentWireFixture.routeFrame()
        await server.enqueue("GET /v1/conn/stream/pty?ticket=tm1", .upgrade(head, allowClientDisconnect: true))
        let client = ConnectionClient(transport: server)
        let opened = try await client.openPTYForAttachment(
            connectionTestTarget, size: connectionTestSize, term: "xterm", name: nil, labels: [:],
            resume: nil, interactive: false, credentialSource: nil, requestContext: .init(source: .background)
        )
        let pty = try XCTUnwrap(opened as? AirTTYClientPTY)
        for _ in 0..<80 { try await pty.write(Data("x".utf8)) }
        XCTAssertLessThanOrEqual(pty.feedbackPeakBufferedCount, AirTTYInputFeedbackBuffer.defaultMaxBuffered)
        await pty.close()
        await server.stop()
    }
}
