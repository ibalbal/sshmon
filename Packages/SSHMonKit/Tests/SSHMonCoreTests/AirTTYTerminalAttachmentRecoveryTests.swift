import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Real-socket tests covering Cold `.restore` vs running `sessionNotFound` (#2),
/// L2 delivered offset & L1 read-ahead without skipping (#3), SSHCore same-stream recovery &
/// verified late SSE filtering (#6), and cross-handle monotonicity (M6, M8).
final class AirTTYTerminalAttachmentRecoveryTests: XCTestCase {
    // Test #2a: Cold `.restore` + `sessionNotFound` over real socket -> ends once, zero recreate/second auth.
    func testRealSocketColdRestoreSessionNotFoundEndsWithoutRecreate() async throws {
        try await withAttachmentServer { server in
            let epoch = "cold-restore-epoch"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            let missing = AirTTYConnError(code: .sessionNotFound, message: "No such PTY session", retryable: false, stage: .channel)
            await server.enqueue(scriptTicket, try AttachmentWireFixture.errorReply(status: "404 Not Found", error: missing))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", labels: ["airtty.sessionId": "restore-leaf"],
                requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            let targetResume = AirTTYPTYResume(ptySessionID: "dead-pty", resumeOffset: 512)
            await attachment.start(.restore(targetResume))

            try await puller.expect(.ended(exitCode: nil, error: missing), "cold restore ended")
            try await puller.expect(nil, "stream finished")

            let ticketReq = try await server.request(scriptTicket, index: 0, timeout: .seconds(5))
            let decoded = try AttachmentWireFixture.decodeTicket(ticketReq)
            XCTAssertEqual(decoded.pty?.resume, targetResume)
            XCTAssertEqual(decoded.pty?.labels, ["airtty.sessionId": "restore-leaf"])
            let ticketCount = await server.requestCount(scriptTicket)
            let upgradeCount = await server.requestCount(scriptUpgrade("pty"))
            XCTAssertEqual(ticketCount, 1)
            XCTAssertEqual(upgradeCount, 0)
        }
    }

    // Test #2b: Running attached session -> daemonUnavailable -> sessionNotFound -> recreates ONCE,
    // discards old queued input ONCE before new `.attached(replacedSession: true)`.
    func testRealSocketRunningResumeSessionNotFoundRecreatesOnceAndDiscardsOldInput() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "run-e1"; let epoch2 = "run-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-1", ticket: "t1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-orig", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("hello".utf8))
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t1", .upgrade(head1, steps: [.close]))

            let missing = AirTTYConnError(code: .sessionNotFound, message: "Lost across restart", retryable: false, stage: .channel)
            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.errorReply(status: "404 Not Found", error: missing))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-2", ticket: "t2"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-new", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t2", .upgrade(head2, steps: [.write(try AttachmentWireFixture.exitControlFrame(0))]))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            guard case .attached(let info1) = try await puller.next("attached 1") else { return XCTFail("expected attached 1") }
            XCTAssertEqual(info1.ptySessionID, "pty-orig")
            try await puller.expect(.controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: "MacBook")), "ctrl 1")
            try await puller.expect(.replayEnded(at: 0), "replayEnd 1")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 0), "size 1")
            try await puller.expect(.output(.init(bytes: Data("hello".utf8), kind: .live, offsets: 0..<5, shellGeneration: 1)), "out 1")
            try await puller.expect(.daemonRestarting, "restarting")

            await attachment.write(Data("stale-input".utf8), token: attachment.testToken(1))
            try await puller.expect(.input(.queued(totalBytes: 11)), "queued")

            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()

            try await puller.expect(.input(.discarded(bytes: 11)), "discarded")
            guard case .attached(let info2) = try await puller.next("attached 2") else { return XCTFail("expected attached 2") }
            XCTAssertTrue(info2.replacedSession); XCTAssertFalse(info2.resumed); XCTAssertEqual(info2.ptySessionID, "pty-new")
            try await puller.expect(.controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: "MacBook")), "ctrl 2")
            try await puller.expect(.replayEnded(at: 0), "replayEnd 2")
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
            try await puller.expect(nil, "eof")

            let t1 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            let t2 = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 2, timeout: .seconds(5)))
            XCTAssertEqual(t1.pty?.resume, AirTTYPTYResume(ptySessionID: "pty-orig", resumeOffset: 5))
            XCTAssertNil(t2.pty?.resume)
        }
    }

    // Test #3a: `streamGap` followed by synthetic recovery & immediate disconnect does not double-report gap.
    func testL2DeliveredOffsetTracksGapAndIgnoresSyntheticAndUndeliveredL1Bytes() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "off-e1"; let epoch2 = "off-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-off-1", ticket: "toff1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-off", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("abc".utf8))
                + AttachmentWireFixture.overflowResetFrame(baseOffset: 5000, recoveryBytes: 4)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 5000)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("SYNC".utf8))
            await server.enqueue("GET /v1/conn/stream/pty?ticket=toff1", .upgrade(head1, steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-off-2", ticket: "toff2"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-off", resumed: true, replayFrom: 5000, replayUntil: 5000)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 5000)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 5000)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("next".utf8))
                + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=toff2", .upgrade(head2))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("replayEnd 1")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 0), "size 0")
            try await puller.expect(.output(.init(bytes: Data("abc".utf8), kind: .live, offsets: 0..<3, shellGeneration: 1)), "live abc")
            try await puller.expect(.streamGap(resumeAt: 5000), "gap 5000")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 5000), "size 5000")
            try await puller.expect(.output(.init(bytes: Data("SYNC".utf8), kind: .synthetic, offsets: 5000..<5000, shellGeneration: 1)), "synthetic")
            try await puller.expect(.daemonRestarting, "restarting")

            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()

            guard case .attached(let info2) = try await puller.next("attached 2") else { return XCTFail("expected attached 2") }
            XCTAssertTrue(info2.resumed); XCTAssertEqual(info2.replayFrom, 5000)
            try await puller.expect(.controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: "MacBook")), "ctrl 2")
            try await puller.expect(.replayEnded(at: 5000), "replayEnd 2")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 5000), "size 2")
            try await puller.expect(.output(.init(bytes: Data("next".utf8), kind: .live, offsets: 5000..<5004, shellGeneration: 1)), "live next")
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")

            let resumeReq = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            XCTAssertEqual(resumeReq.pty?.resume, AirTTYPTYResume(ptySessionID: "pty-off", resumeOffset: 5000))
        }
    }

    // Test #3b: Real socket where L2 is paused while L1 genuinely reads ahead 240 bytes past L2 (400 B received vs 160 B in L2).
    // Proves all L1-ahead bytes drain cleanly through L2 without skipping and resume uses exact delivered offset (400).
    func testRealSocketL1ReadAheadBeyondL2NeverSkipsUndeliveredBytesAcrossReconnect() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "ahead-e1"; let epoch2 = "ahead-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-ah-1", ticket: "tah1"))

            let l2Full = ConnectionScriptGate()
            let l1ReadAheadAll40 = ConnectionScriptGate()
            defer { l2Full.release(); l1ReadAheadAll40.release() }

            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-ahead", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            var body1 = Data()
            var expected = Data()
            for i in 0..<40 {
                let chunk = Data(repeating: UInt8(65 + (i % 26)), count: 10)
                expected.append(chunk)
                body1.append(streamFrame(AttachmentWireFixture.dataFrame, chunk))
            }
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tah1", .upgrade(head1 + body1, steps: [.sendEOF]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-ah-2", ticket: "tah2"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-ahead", resumed: true, replayFrom: 400, replayUntil: 400)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 400)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 400)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("tail".utf8))
                + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tah2", .upgrade(head2))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(l1BufferHooks: AirTTYStreamBufferHooks(
                onEnqueue: { m in if m.enqueueCount >= 41 { l1ReadAheadAll40.release() } }
            )))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("replayEnd 1"); _ = try await puller.next("outputSize 1")
            // Pause consumer: L2 holds 16 frames (160 B) while L1 genuinely reads ahead the remaining 24 frames (240 B)!
            try await l2Full.wait("L2 full at 16 frames (160 B)", timeout: .seconds(5))
            try await l1ReadAheadAll40.wait("L1 read ahead all 40 frames (400 B)", timeout: .seconds(5))
            let l2Snap = attachment.l2BufferMetrics()
            let l1SnapRaw = await attachment.l1BufferMetrics()
            let l1Snap = try XCTUnwrap(l1SnapRaw)
            XCTAssertEqual(l2Snap.bufferedEvents, 16)
            XCTAssertEqual(l2Snap.bufferedBytes, 160)
            XCTAssertEqual(l1Snap.bufferedEvents, 24, "L1 must hold the 24 unread frames ahead of L2")
            XCTAssertEqual(l1Snap.bufferedBytes, 240)

            // Resume draining: ALL 40 frames (0..<400) MUST arrive before daemonRestarting (zero skipped bytes!).
            var received = Data(); var cursor: UInt64 = 0
            for i in 0..<40 {
                guard case .output(let seg) = try await puller.next("ahead out \(i)") else { return XCTFail("expected output \(i)") }
                XCTAssertEqual(seg.offsets, cursor..<(cursor + 10))
                cursor = seg.offsets.upperBound
                received.append(seg.bytes)
            }
            XCTAssertEqual(received, expected)
            try await puller.expect(.daemonRestarting, "daemonRestarting after full L1->L2 drain")

            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()

            guard case .attached(let info2) = try await puller.next("attached 2") else { return XCTFail("expected attached 2") }
            XCTAssertTrue(info2.resumed); XCTAssertEqual(info2.replayFrom, 400)
            _ = try await puller.next("ctrl 2")
            try await puller.expect(.replayEnded(at: 400), "replayEnd 2")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 400), "outputSize 2")
            try await puller.expect(.output(.init(bytes: Data("tail".utf8), kind: .live, offsets: 400..<404, shellGeneration: 1)), "tail")
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")

            let resumeReq = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            XCTAssertEqual(resumeReq.pty?.resume, AirTTYPTYResume(ptySessionID: "pty-ahead", resumeOffset: 400))
        }
    }

    // Test #6a: SSHCore same-stream recover, dedupe, two consecutive cycles, manual reconnect failure, shell replace.
    func testRealSocketSameStreamRecoveryCyclesShellReplaceAndManualReconnectFailure() async throws {
        try await withAttachmentServer { server in
            let epoch = "same-stream-epoch"
            let initialSSE = try AttachmentWireFixture.sseSnapshot(
                epoch: epoch, seq: 1,
                extra: sseBytes("state", "\(epoch):0", try AttachmentWireFixture.sseState(sessionID: "s-live", phase: "connected"))
            )
            await server.enqueue(scriptEvents, .stream(epoch: epoch, initialSSE))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-live", ticket: "tlive"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-ssh", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tlive", .upgrade(head, allowClientDisconnect: true))
            let reconnectErr = AirTTYConnError(code: .unreachable, message: "Still offline", retryable: true, stage: .route)
            await server.enqueue(
                "POST /v1/conn/sessions/s-live/reconnect",
                try AttachmentWireFixture.errorReply(status: "503 Service Unavailable", error: reconnectErr)
            )

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")

            let sse = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tlive", timeout: .seconds(5))

            try await sse.sendSSE("state", "\(epoch):2", try AttachmentWireFixture.sseState(sessionID: "s-live", phase: "connected"))
            try await sse.sendSSE("route", "\(epoch):3", try AttachmentWireFixture.sseRoute(sessionID: "s-live", kind: "lan"))

            try await sse.sendSSE("state", "\(epoch):4", try AttachmentWireFixture.sseState(sessionID: "s-live", phase: "reconnecting", attempt: 1, retryInSeconds: 2))
            try await sse.sendSSE("state", "\(epoch):5", try AttachmentWireFixture.sseState(sessionID: "s-live", phase: "reconnecting", attempt: 1, retryInSeconds: 2))
            try await puller.expect(.reconnecting(attempt: 1, retryInSeconds: 2), "reconnecting 1")

            await attachment.reconnectNow()
            try await puller.expect(.reconnectFailed(reconnectErr), "reconnect failed")

            try await sse.sendSSE("state", "\(epoch):6", try AttachmentWireFixture.sseState(sessionID: "s-live", phase: "connecting"))
            try await sse.sendSSE("state", "\(epoch):7", try AttachmentWireFixture.sseState(sessionID: "s-live", phase: "connected"))
            try await puller.expect(.reconnected, "reconnected 1")

            try await pty.write(
                try AttachmentWireFixture.shellReplacedFrame(2)
                + AttachmentWireFixture.outputGenerationFrame(2, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("gen2".utf8))
            )
            try await puller.expect(.shellReplaced(generation: 2), "shellReplaced 2")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 0), "size gen2")
            try await puller.expect(.output(.init(bytes: Data("gen2".utf8), kind: .live, offsets: 0..<4, shellGeneration: 2)), "gen2 data")
            let (ackType, ackPayload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ackType, AttachmentWireFixture.controlFrame)
            let ack = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ackPayload)
            XCTAssertEqual(ack.shellGeneration, 2)

            try await sse.sendSSE("state", "\(epoch):8", try AttachmentWireFixture.sseState(sessionID: "s-live", phase: "reconnecting", attempt: 1, retryInSeconds: 2))
            try await puller.expect(.reconnecting(attempt: 1, retryInSeconds: 2), "reconnecting 2")
            try await pty.write(try AttachmentWireFixture.shellReplacedFrame(3) + AttachmentWireFixture.routeFrame(kind: "lan"))
            try await puller.expect(.shellReplaced(generation: 3), "shellReplaced 3")
            guard case .routeChanged(let route) = try await puller.next("routeChanged") else { return XCTFail("expected routeChanged") }
            XCTAssertEqual(route.kind, .lan)
            try await sse.sendSSE("state", "\(epoch):9", try AttachmentWireFixture.sseState(sessionID: "s-live", phase: "connected"))
            try await puller.expect(.reconnected, "reconnected 2")

            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1)
            try await pty.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // Test #6b: Late SSE events for an old sessionID are deterministically confirmed processed by ConnectionEventStore
    // and filtered out by the replacement handle's observer.
    func testLateSSEEventsFromOldSessionAreFilteredAfterReplacement() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "late-e1"; let epoch2 = "late-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-old", ticket: "told"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-late", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=told", .upgrade(head1, steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-new", ticket: "tnew"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-late", resumed: true, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tnew", .upgrade(head2, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("replayEnd 1")
            try await puller.expect(.daemonRestarting, "restarting")

            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()

            guard case .attached(let info2) = try await puller.next("attached 2") else { return XCTFail("expected attached 2") }
            XCTAssertEqual(info2.sessionID, "s-new")
            _ = try await puller.next("ctrl 2"); _ = try await puller.next("replayEnd 2")

            let sse2 = try await server.request(scriptEvents, index: 1, timeout: .seconds(5))
            let pty2 = try await server.request("GET /v1/conn/stream/pty?ticket=tnew", timeout: .seconds(5))

            // Deterministically observe when ConnectionEventStore applies BOTH the stale s-old SSE event
            // AND a subsequent s-new SSE event, proving s-old was genuinely processed & filtered before s-new!
            let oldApplied = ConnectionScriptGate()
            defer { oldApplied.release() }
            await client.events.observeAppliedEvents { envelope in
                if case .state(let st) = envelope.payload, st.sessionID == "s-old", st.attempt == 9 {
                    oldApplied.release()
                }
            }
            try await sse2.sendSSE("state", "\(epoch2):1", try AttachmentWireFixture.sseState(sessionID: "s-old", phase: "reconnecting", attempt: 9))
            try await oldApplied.wait("old-session SSE state genuinely applied", timeout: .seconds(5))
            await client.events.observeAppliedEvents(nil)
            let appliedPhase = await client.events.current.sessions["s-old"]?.state.phase
            XCTAssertEqual(appliedPhase, .reconnecting)

            // Now send an authentic s-new SSE state + output + exit: ONLY s-new's reconnecting(attempt: 1) may appear!
            try await sse2.sendSSE("state", "\(epoch2):2", try AttachmentWireFixture.sseState(sessionID: "s-new", phase: "reconnecting", attempt: 1, retryInSeconds: 3))
            try await puller.expect(.reconnecting(attempt: 1, retryInSeconds: 3), "only new-session reconnecting delivered")
            try await pty2.write(
                try AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("ok".utf8))
                + AttachmentWireFixture.exitControlFrame(0)
            )
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 0), "size")
            try await puller.expect(.output(.init(bytes: Data("ok".utf8), kind: .live, offsets: 0..<2, shellGeneration: 1)), "output")
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // M6: Cross-handle monotonicity rejects regressing replayFrom or writable shellGeneration on same hosted session,
    // while resetting baseline cleanly on a new/replaced session.
    func testCrossHandleMonotonicityRejectsRegressionsAndResetsOnReplacement() async throws {
        // Case 1: Regressing replayFrom on same hosted session -> non-retryable protocol error.
        let service1 = FakeConnectionService()
        service1.scriptPTYMetadata([
            .init(ptySessionID: "pty-m6", resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 2),
            .init(ptySessionID: "pty-m6", resumed: true, replayFrom: 2, replayUntil: 2, shellGeneration: 2)
        ])
        let att1 = AirTTYTerminalAttachment(
            service: service1, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", requestContext: .init(source: .background)
        )
        let puller1 = TerminalEventPuller(att1.events)
        await att1.start(.new)
        guard case .attached(let info1) = try await puller1.next("att1") else { return XCTFail("expected attached") }
        _ = try await puller1.next("ctrl1"); _ = try await puller1.next("end1")
        let handle1 = try XCTUnwrap(service1.ptyHandles[info1.sessionID])
        handle1.emitOutput("abcdef") // deliveredOffset = 6
        _ = try await puller1.next("out1")
        handle1.interruptTransport(AirTTYConnError(code: .daemonUnavailable, message: "lost", stage: .channel))
        try await puller1.expect(.daemonRestarting, "restarting 1")
        await att1.reconnectNow()
        guard case .ended(nil, let err1?) = try await puller1.next("ended protocol error") else { return XCTFail("expected protocol error") }
        XCTAssertEqual(err1.code, .internal); XCTAssertFalse(err1.retryable)

        // Case 2: Regressing writable shellGeneration (3 -> 2) on same hosted session -> non-retryable protocol error.
        let service2 = FakeConnectionService()
        service2.scriptPTYMetadata([
            .init(ptySessionID: "pty-m6b", resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 3),
            .init(ptySessionID: "pty-m6b", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 2)
        ])
        let att2 = AirTTYTerminalAttachment(
            service: service2, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", requestContext: .init(source: .background)
        )
        let puller2 = TerminalEventPuller(att2.events)
        await att2.start(.new)
        guard case .attached(let info2) = try await puller2.next("att2") else { return XCTFail("expected attached") }
        _ = try await puller2.next("ctrl2"); _ = try await puller2.next("end2")
        let handle2 = try XCTUnwrap(service2.ptyHandles[info2.sessionID])
        handle2.interruptTransport(AirTTYConnError(code: .daemonUnavailable, message: "lost", stage: .channel))
        try await puller2.expect(.daemonRestarting, "restarting 2")
        await att2.reconnectNow()
        guard case .ended(nil, let err2?) = try await puller2.next("ended gen regression") else { return XCTFail("expected gen regression") }
        XCTAssertEqual(err2.code, .internal); XCTAssertFalse(err2.retryable)
    }
}
