import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionPTYReplayBoundaryTests: XCTestCase {
    func testCrossFrameReplayAndStraddlingBoundary() async throws {
        let crossEvents = try await runAttachment(
            session: makeSession(replayFrom: 10, replayUntil: 16),
            frames: [
                genFrame(1, at: 10),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 10),
                streamFrame(1, Data("ab".utf8)),
                streamFrame(1, Data("cdef".utf8)),
                streamFrame(1, Data("gh".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(crossEvents.dropFirst()), [
            .controlChanged(Self.controllerState),
            .outputSize(cols: 80, rows: 24, atOffset: 10),
            .output(.init(bytes: Data("ab".utf8), kind: .replay, offsets: 10..<12, shellGeneration: 1)),
            .output(.init(bytes: Data("cdef".utf8), kind: .replay, offsets: 12..<16, shellGeneration: 1)),
            .replayEnded(at: 16),
            .output(.init(bytes: Data("gh".utf8), kind: .live, offsets: 16..<18, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])

        let straddleEvents = try await runAttachment(
            session: makeSession(replayFrom: 0, replayUntil: 4),
            frames: [
                genFrame(1, at: 0),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0),
                streamFrame(1, Data("abcdef".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(straddleEvents.dropFirst()), [
            .controlChanged(Self.controllerState),
            .outputSize(cols: 80, rows: 24, atOffset: 0),
            .output(.init(bytes: Data("abcd".utf8), kind: .replay, offsets: 0..<4, shellGeneration: 1)),
            .replayEnded(at: 4),
            .output(.init(bytes: Data("ef".utf8), kind: .live, offsets: 4..<6, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
    }

    func testFrameEndingExactlyAtReplayUntilEmitsReplayEndedImmediately() async throws {
        let server = ConnectionSocketScript()
        let releaseExit = ConnectionScriptGate()
        await server.enqueue(scriptEvents, .stream(epoch: "exact-end"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let start = streamFrame(8, try makeSession(replayFrom: 0, replayUntil: 4))
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
            + (try genFrame(1, at: 0))
            + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0))
            + streamFrame(1, Data("abcd".utf8))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(start, steps: [
            .wait(releaseExit),
            .write(exitFrame(0))
        ]))
        let attachment = AirTTYTerminalAttachment(
            service: ConnectionClient(transport: server), target: connectionTestTarget,
            size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
        )
        await attachment.start(.new)
        let puller = TerminalEventPuller(attachment.events)
        let firstFive: [AirTTYTerminalEvent] = try await withAirTTYTestDeadline(
            "replayEnded emitted immediately before exit",
            unblock: { releaseExit.release() }
        ) {
            var collected: [AirTTYTerminalEvent] = []
            while collected.count < 5, let event = try await puller.next("next replay event") {
                collected.append(event)
            }
            return collected
        }
        guard case .attached = firstFive[0] else { return XCTFail("Expected attached first") }
        XCTAssertEqual(Array(firstFive.dropFirst()), [
            .controlChanged(Self.controllerState),
            .outputSize(cols: 80, rows: 24, atOffset: 0),
            .output(.init(bytes: Data("abcd".utf8), kind: .replay, offsets: 0..<4, shellGeneration: 1)),
            .replayEnded(at: 4)
        ])
        releaseExit.release()
        let tail = try await puller.next("Exit after exact replay end")
        XCTAssertEqual(tail, .ended(exitCode: 0, error: nil))
        await server.stop()
    }

    func testEmptyReplayZeroOffsetAndConsecutiveEmptyReplayBoundaries() async throws {
        let observer = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "Host")
        let events = try await runAttachment(
            session: makeSession(replayFrom: 0, replayUntil: 0),
            frames: [
                boundaryFrame(currentOffset: 0, shellGeneration: 1, control: observer),
                streamFrame(8, try wireFixture("stream.pty.route.json")),
                boundaryFrame(currentOffset: 0, shellGeneration: 1, control: Self.controllerState),
                streamFrame(8, try wireFixture("stream.pty.route.json")),
                genFrame(1, at: 0),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0),
                streamFrame(1, Data("ok".utf8)),
                exitFrame(0)
            ]
        )
        let route = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYPTYRouteControlMessage.self, from: wireFixture("stream.pty.route.json")
        ).route
        XCTAssertEqual(Array(events.dropFirst()), [
            .controlChanged(Self.controllerState),
            .replayEnded(at: 0),
            .replayLegChanged(leg: 1, inReplay: false),
            .controlChanged(observer),
            .replayEnded(at: 0),
            .routeChanged(route),
            .replayLegChanged(leg: 2, inReplay: false),
            .controlChanged(Self.controllerState),
            .replayEnded(at: 0),
            .routeChanged(route),
            .outputSize(cols: 80, rows: 24, atOffset: 0),
            .output(.init(bytes: Data("ok".utf8), kind: .live, offsets: 0..<2, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
    }

    func testActiveReplaySupersededByReplayBoundaryAndTerminatedByExit() async throws {
        let superseded = try await runAttachment(
            session: makeSession(replayFrom: 0, replayUntil: 100),
            frames: [
                genFrame(1, at: 0),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0),
                streamFrame(1, Data("abcd".utf8)),
                boundaryFrame(currentOffset: 10, shellGeneration: 1, control: Self.controllerState),
                genFrame(1, at: 4),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 4),
                streamFrame(1, Data("123456".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(superseded.dropFirst()), [
            .controlChanged(Self.controllerState),
            .outputSize(cols: 80, rows: 24, atOffset: 0),
            .output(.init(bytes: Data("abcd".utf8), kind: .replay, offsets: 0..<4, shellGeneration: 1)),
            .replayLegChanged(leg: 1, inReplay: true),
            .controlChanged(Self.controllerState),
            .outputSize(cols: 80, rows: 24, atOffset: 4),
            .output(.init(bytes: Data("123456".utf8), kind: .replay, offsets: 4..<10, shellGeneration: 1)),
            .replayEnded(at: 10),
            .ended(exitCode: 0, error: nil)
        ])

        let interrupted = try await runAttachment(
            session: makeSession(replayFrom: 0, replayUntil: 50),
            frames: [
                genFrame(1, at: 0),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0),
                streamFrame(1, Data("hi".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(interrupted.dropFirst()), [
            .controlChanged(Self.controllerState),
            .outputSize(cols: 80, rows: 24, atOffset: 0),
            .output(.init(bytes: Data("hi".utf8), kind: .replay, offsets: 0..<2, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
    }

    func testOverflowRecoveryAcrossFramesCombinedWithRealOutputAndSyntheticBeforeGen() async throws {
        let events = try await runAttachment(
            session: makeSession(replayFrom: 10, replayUntil: 10),
            frames: [
                // Synthetic recovery arrives before any outputGeneration frame (valid per §2),
                // but outputSize MUST precede synthetic recovery bytes.
                overflowFrame(baseOffset: 100, recoveryBytes: 5),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 100),
                streamFrame(1, Data("12".utf8)),
                genFrame(1, at: 100),
                streamFrame(1, Data("345real".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(events.dropFirst()), [
            .controlChanged(Self.controllerState),
            .replayEnded(at: 10),
            .streamGap(resumeAt: 100),
            .outputSize(cols: 80, rows: 24, atOffset: 100),
            .output(.init(bytes: Data("12".utf8), kind: .synthetic, offsets: 100..<100, shellGeneration: 1)),
            .output(.init(bytes: Data("345".utf8), kind: .synthetic, offsets: 100..<100, shellGeneration: 1)),
            .output(.init(bytes: Data("real".utf8), kind: .live, offsets: 100..<104, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
    }

    func testOverflowPastReplayUntilEmitsStreamGapThenReplayEnded() async throws {
        let events = try await runAttachment(
            session: makeSession(replayFrom: 0, replayUntil: 10),
            frames: [
                genFrame(1, at: 0),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0),
                streamFrame(1, Data("ab".utf8)),
                overflowFrame(baseOffset: 50, recoveryBytes: 3),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 50),
                streamFrame(1, Data("123xy".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(events.dropFirst()), [
            .controlChanged(Self.controllerState),
            .outputSize(cols: 80, rows: 24, atOffset: 0),
            .output(.init(bytes: Data("ab".utf8), kind: .replay, offsets: 0..<2, shellGeneration: 1)),
            .streamGap(resumeAt: 50),
            .replayEnded(at: 50),
            .outputSize(cols: 80, rows: 24, atOffset: 50),
            .output(.init(bytes: Data("123".utf8), kind: .synthetic, offsets: 50..<50, shellGeneration: 1)),
            .output(.init(bytes: Data("xy".utf8), kind: .live, offsets: 50..<52, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
    }

    func testMidRecoveryGaplessReplayBoundaryClearsRecoveryBytesWhileRouteDoesNot() async throws {
        let route = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYPTYRouteControlMessage.self, from: wireFixture("stream.pty.route.json")
        ).route
        let routeEvents = try await runAttachment(
            session: makeSession(replayFrom: 0, replayUntil: 0),
            frames: [
                genFrame(1, at: 0),
                overflowFrame(baseOffset: 100, recoveryBytes: 5),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 100),
                streamFrame(1, Data("12".utf8)),
                streamFrame(8, try wireFixture("stream.pty.route.json")),
                streamFrame(1, Data("345real".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(routeEvents.dropFirst()), [
            .controlChanged(Self.controllerState),
            .replayEnded(at: 0),
            .streamGap(resumeAt: 100),
            .outputSize(cols: 80, rows: 24, atOffset: 100),
            .output(.init(bytes: Data("12".utf8), kind: .synthetic, offsets: 100..<100, shellGeneration: 1)),
            .routeChanged(route),
            .output(.init(bytes: Data("345".utf8), kind: .synthetic, offsets: 100..<100, shellGeneration: 1)),
            .output(.init(bytes: Data("real".utf8), kind: .live, offsets: 100..<104, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])

        let reattachEvents = try await runAttachment(
            session: makeSession(replayFrom: 0, replayUntil: 0),
            frames: [
                genFrame(1, at: 0),
                overflowFrame(baseOffset: 100, recoveryBytes: 5),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 100),
                streamFrame(1, Data("12".utf8)),
                boundaryFrame(currentOffset: 100, shellGeneration: 1, control: Self.controllerState),
                genFrame(1, at: 100),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 100),
                streamFrame(1, Data("real".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(reattachEvents.dropFirst()), [
            .controlChanged(Self.controllerState),
            .replayEnded(at: 0),
            .streamGap(resumeAt: 100),
            .outputSize(cols: 80, rows: 24, atOffset: 100),
            .output(.init(bytes: Data("12".utf8), kind: .synthetic, offsets: 100..<100, shellGeneration: 1)),
            .replayLegChanged(leg: 1, inReplay: false),
            .controlChanged(Self.controllerState),
            .replayEnded(at: 100),
            .outputSize(cols: 80, rows: 24, atOffset: 100),
            .output(.init(bytes: Data("real".utf8), kind: .live, offsets: 100..<104, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
    }

    func testDuplicateOverflowResetDoesNotDuplicateStreamGap() async throws {
        let events = try await runAttachment(
            session: makeSession(replayFrom: 0, replayUntil: 0),
            frames: [
                genFrame(1, at: 0),
                overflowFrame(baseOffset: 200, recoveryBytes: 2),
                overflowFrame(baseOffset: 200, recoveryBytes: 2),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 200),
                streamFrame(1, Data("RSok".utf8)),
                exitFrame(0)
            ]
        )
        XCTAssertEqual(Array(events.dropFirst()), [
            .controlChanged(Self.controllerState),
            .replayEnded(at: 0),
            .streamGap(resumeAt: 200),
            .outputSize(cols: 80, rows: 24, atOffset: 200),
            .output(.init(bytes: Data("RS".utf8), kind: .synthetic, offsets: 200..<200, shellGeneration: 1)),
            .output(.init(bytes: Data("ok".utf8), kind: .live, offsets: 200..<202, shellGeneration: 1)),
            .ended(exitCode: 0, error: nil)
        ])
    }

    func testReplayBoundaryRegressionAndUInt64OverflowFailWithProtocolError() async throws {
        let regressed = try await runAttachment(
            session: makeSession(replayFrom: 10, replayUntil: 20),
            frames: [
                genFrame(1, at: 10),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 10),
                streamFrame(1, Data("abcd".utf8)),
                boundaryFrame(currentOffset: 13, shellGeneration: 1, control: Self.controllerState)
            ]
        )
        guard case .ended(exitCode: nil, error: let regressionError) = regressed.last else {
            return XCTFail("Expected protocol error on boundary regression")
        }
        XCTAssertEqual(regressionError?.code, .internal)
        XCTAssertEqual(regressionError?.stage, .channel)
        XCTAssertEqual(regressionError?.retryable, false)

        let nearMax = UInt64.max - 2
        let overflowed = try await runAttachment(
            session: makeSession(replayFrom: nearMax, replayUntil: nearMax),
            frames: [
                genFrame(1, at: nearMax),
                try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: nearMax),
                streamFrame(1, Data("abcd".utf8))
            ]
        )
        guard case .ended(exitCode: nil, error: let overflowError) = overflowed.last else {
            return XCTFail("Expected protocol error on UInt64 offset overflow")
        }
        XCTAssertEqual(overflowError?.code, .internal)
        XCTAssertEqual(overflowError?.stage, .channel)
        XCTAssertEqual(overflowError?.retryable, false)
    }

    func testReplayBoundaryGenerationChangeEmitsShellReplacedDisposesPendingAndSendsAck() async throws {
        for emptyReplay in [false, true] {
            let server = ConnectionSocketScript()
            let epoch = emptyReplay ? "rb-gen-empty" : "rb-gen-data"
            let boundary = try fixtureJSON("q38/events.snapshot.json", replacing: ["epoch": epoch])
            let initialSSE = sseBytes("snapshot", "\(epoch):0", boundary)
                + sseBytes("snapshotEnd", "\(epoch):0", boundary)
                + sseBytes("state", "\(epoch):1", try fixtureJSON("events.state.reconnecting.json", replacing: ["sessionId": "session-example"]))
            await server.enqueue(scriptEvents, .stream(epoch: epoch, initialSSE))
            await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
            let head = streamFrame(8, try makeSession(replayFrom: 0, replayUntil: 0, shellGeneration: 1))
                + streamFrame(8, try wireFixture("stream.pty.route.json"))
            await server.enqueue(scriptUpgrade("pty"), .upgrade(head, allowClientDisconnect: true))

            let l2HasShellReplaced = ConnectionScriptGate()
            let ackCounter = AirTTYTestCounter()
            defer { l2HasShellReplaced.release() }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(onBeforeWireWrite: { frameType, _ in
                if frameType == AirTTYPTYFrame.control { ackCounter.increment() }
            }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget,
                size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
            )
            let expectedBeforeReplace = emptyReplay ? 8 : 7
            let l2EnqueueCounter = AirTTYTestCounter()
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onEnqueue: { _ in
                if l2EnqueueCounter.increment() >= expectedBeforeReplace { l2HasShellReplaced.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            do {
                _ = try await puller.next("attached")
                try await puller.expect(.controlChanged(Self.controllerState), "initial control")
                try await puller.expect(.replayEnded(at: 0), "initial empty replay")
                try await nextAirTTYTestEvent(await client.events.session("session-example"), "SSE reconnecting") {
                    $0?.state.phase == .reconnecting
                }

                // Queue pending input while reconnecting (gen 1).
                let stale = Data("stale".utf8)
                await attachment.write(stale, token: attachment.testToken(1))
                try await withAirTTYTestDeadline("queued notice") {
                    while true {
                        guard let event = try await puller.next("queued or reconnecting") else {
                            throw ConnectionTestFailure.unexpectedEOF
                        }
                        if event == .input(.queued(totalBytes: stale.count)) { return }
                    }
                }

                // In-stream replayBoundary advances writable generation 1 -> 2; hold exit until ACK arrives after L2 consume.
                let peer = try await server.request(scriptUpgrade("pty"))
                let nextOffset: UInt64 = emptyReplay ? 0 : 4
                var wire = try boundaryFrame(currentOffset: nextOffset, shellGeneration: 2, control: Self.controllerState)
                if !emptyReplay {
                    wire += try genFrame(2, at: 0)
                        + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                        + streamFrame(1, Data("new!".utf8))
                }
                try await peer.write(wire)

                // Clause 2: .shellReplaced(2) enqueued in L2 but NOT YET consumed -> ZERO ackShellGeneration sent!
                try await l2HasShellReplaced.wait("L2 enqueued replayBoundary + shellReplaced(2)", timeout: .seconds(5))
                XCTAssertEqual(ackCounter.value, 0, "ACK must not be sent while .shellReplaced(2) is only enqueued in L2")

                // Consume through .shellReplaced(2) -> now ACK MUST be sent and stale gen-1 input NEVER flushed.
                var remaining: [AirTTYTerminalEvent] = try await withAirTTYTestDeadline("consume through shellReplaced(2)") {
                    var collected: [AirTTYTerminalEvent] = []
                    while true {
                        guard let event = try await puller.next("post-boundary event") else {
                            throw ConnectionTestFailure.unexpectedEOF
                        }
                        collected.append(event)
                        if event == .shellReplaced(generation: 2) { return collected }
                    }
                }
                let ackFrame = try await withAirTTYTestDeadline("ackShellGeneration after L2 consume", unblock: { peer.close() }) {
                    try await peer.readFrame()
                }
                XCTAssertEqual(ackFrame.0, AirTTYPTYFrame.control)
                let ack = try AirTTYConnectionJSON.makeDecoder().decode(
                    AirTTYPTYAckShellGenerationControlMessage.self, from: ackFrame.1
                )
                XCTAssertEqual(ack, .init(shellGeneration: 2))

                try await peer.write(exitFrame(0))
                remaining.append(contentsOf: try await puller.drainAll("drain after exit"))
                let ordered = remaining.filter {
                    if case .reconnecting = $0 { return false }
                    if case .input = $0 { return false }
                    return true
                }
                let discards = remaining.filter { $0 == .input(.discarded(bytes: stale.count)) }
                XCTAssertEqual(discards.count, 1, "Q40 must discard old pending input exactly once")
                if emptyReplay {
                    XCTAssertEqual(ordered, [
                        .replayLegChanged(leg: 1, inReplay: false),
                        .controlChanged(Self.controllerState),
                        .replayEnded(at: 0),
                        .shellReplaced(generation: 2),
                        .ended(exitCode: 0, error: nil)
                    ])
                } else {
                    XCTAssertEqual(ordered, [
                        .replayLegChanged(leg: 1, inReplay: true),
                        .controlChanged(Self.controllerState),
                        .shellReplaced(generation: 2),
                        .outputSize(cols: 80, rows: 24, atOffset: 0),
                        .output(.init(bytes: Data("new!".utf8), kind: .replay, offsets: 0..<4, shellGeneration: 2)),
                        .replayEnded(at: 4),
                        .ended(exitCode: 0, error: nil)
                    ])
                }
                await server.stop()
            } catch {
                await attachment.detach()
                await server.stop()
                throw error
            }
        }
    }

    // MARK: - Helpers

    private static let controllerState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac")

    private func runAttachment(session: Data, frames: [Data]) async throws -> [AirTTYTerminalEvent] {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "replay-boundary"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        var payload = streamFrame(8, session) + streamFrame(8, try wireFixture("stream.pty.route.json"))
        for frame in frames { payload.append(frame) }
        await server.enqueue(scriptUpgrade("pty"), .upgrade(payload))
        let attachment = AirTTYTerminalAttachment(service: ConnectionClient(transport: server), target: connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background))
        await attachment.start(.new)
        let events = try await withAirTTYTestDeadline("Collect attachment events") {
            var collected: [AirTTYTerminalEvent] = []; for await event in attachment.events { collected.append(event) }; return collected
        }
        await server.stop(); return events
    }

    private func makeSession(replayFrom: UInt64, replayUntil: UInt64, shellGeneration: UInt64 = 1, control: AirTTYPTYControlState = ConnectionPTYReplayBoundaryTests.controllerState) throws -> Data { try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYSessionControlMessage(ptySessionId: "pty-session-example", resumed: true, replayFrom: replayFrom, replayUntil: replayUntil, shellGeneration: shellGeneration, control: control, accessScope: .owner)) }
    private func genFrame(_ generation: UInt64, at offset: UInt64) throws -> Data { streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYOutputGenerationControlMessage(shellGeneration: generation, atOffset: offset))) }
    private func boundaryFrame(currentOffset: UInt64, shellGeneration: UInt64, control: AirTTYPTYControlState) throws -> Data { streamFrame(8, try AirTTYConnectionJSON.makeEncoder().encode(AirTTYPTYReplayBoundaryControlMessage(currentOffset: currentOffset, shellGeneration: shellGeneration, control: control))) }
    private func overflowFrame(baseOffset: UInt64, recoveryBytes: Int) throws -> Data { streamFrame(8, try JSONSerialization.data(withJSONObject: ["type": "overflow_reset", "baseOffset": baseOffset, "recoveryBytes": recoveryBytes])) }
    private func exitFrame(_ code: Int32) -> Data { streamFrame(3, Data(#"{"exitCode":\#(code)}"#.utf8)) }
}
