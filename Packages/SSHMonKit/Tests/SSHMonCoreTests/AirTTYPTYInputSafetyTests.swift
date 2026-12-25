import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Deterministic real-socket tests for P2-00 §2 Clauses 1, 2, and 4:
/// - L2 consumer delivery barrier for `ackShellGeneration` (enqueue != delivery)
/// - G1 -> G2 -> G3 consecutive shell replacements (old G2 ACK cannot release G3)
/// - ACK write failure semantics without retracting delivered `.shellReplaced`
/// - Write permission validation: unauth->auth, auth->unauth->auth, P1 direct throw, shared observer.
final class AirTTYPTYInputSafetyTests: XCTestCase {
    private static let controller = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "MacBook")

    // Clause 2: L2 enqueued but NOT YET consumed -> NO ackShellGeneration sent; frozen writes rejected;
    // once consumer dequeues .shellReplaced(2), ACK is sent and G2 writes unlock.
    func testShellReplacedAckDeferredUntilL2ConsumerDequeuesAndRejectsFrozenWrites() async throws {
        try await withAttachmentServer { server in
            let epoch = "c2-defer-ack"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-c2", ticket: "tc2"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-c2", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tc2", .upgrade(head, allowClientDisconnect: true))

            let l2HasShellReplaced = ConnectionScriptGate()
            let ackSentCount = AirTTYTestCounter()
            let dataSentCount = AirTTYTestCounter()
            let l2EnqueueCount = AirTTYTestCounter()
            defer { l2HasShellReplaced.release() }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(onBeforeWireWrite: { frameType, _ in
                if frameType == AirTTYPTYFrame.control { ackSentCount.increment() }
                if frameType == AirTTYPTYFrame.data { dataSentCount.increment() }
            }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            // L2 enqueues: 1=attached, 2=controlChanged, 3=replayEnded, 4=outputSize, 5=output("pre"), 6=shellReplaced(2).
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onEnqueue: { _ in
                if l2EnqueueCount.increment() >= 6 { l2HasShellReplaced.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd"); _ = try await puller.next("outputSize")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tc2", timeout: .seconds(5))

            // Send live output + shellReplaced(2); pause consumer so both sit enqueued in L2.
            try await pty.write(
                streamFrame(AttachmentWireFixture.dataFrame, Data("pre".utf8))
                + AttachmentWireFixture.shellReplacedFrame(2)
            )
            try await l2HasShellReplaced.wait("L2 enqueued output + shellReplaced(2)", timeout: .seconds(5))

            // While .shellReplaced(2) is ONLY enqueued in L2 (not yet consumed):
            // 1. ZERO ackShellGeneration frames sent.
            // 2. Both write() and writeImmediately() are rejected (NEVER forwarded to G2).
            XCTAssertEqual(ackSentCount.value, 0, "ACK must NOT be sent before consumer dequeues .shellReplaced(2)")
            let frozenImm = try await attachment.writeImmediately(Data("imm-frozen".utf8), forSessionID: "s-c2", token: attachment.testToken(1))
            XCTAssertFalse(frozenImm, "writeImmediately must return false while frozen")
            await attachment.write(Data("norm-frozen".utf8), token: attachment.testToken(1))
            XCTAssertEqual(dataSentCount.value, 0, "Frozen writes must NOT reach wire")
            XCTAssertEqual(ackSentCount.value, 0, "Still zero ACKs while .shellReplaced(2) unconsumed")

            // Dequeue output("pre") ONLY -> .shellReplaced(2) still unconsumed -> STILL 0 ACKs!
            try await puller.expect(.output(.init(bytes: Data("pre".utf8), kind: .live, offsets: 0..<3, shellGeneration: 1)), "pre output")
            XCTAssertEqual(ackSentCount.value, 0, "Still zero ACKs until .shellReplaced(2) itself is dequeued")

            // NOW dequeue .shellReplaced(2) -> client MUST send ackShellGeneration(2)!
            try await puller.expect(.shellReplaced(generation: 2), "shellReplaced 2")
            let (ackType, ackPayload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ackType, AirTTYPTYFrame.control)
            let ack = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ackPayload)
            XCTAssertEqual(ack, .init(shellGeneration: 2))

            try await puller.expect(.input(.discarded(bytes: 10)), "frozen immediate discarded once")
            try await puller.expect(.input(.discarded(bytes: 11)), "frozen write discarded once")

            // After ACK completes, G2 input succeeds and ONLY post-ACK input reaches the wire.
            let okAfterAck = try await attachment.writeImmediately(Data("g2-ok".utf8), forSessionID: "s-c2", token: attachment.testToken(2))
            XCTAssertTrue(okAfterAck)
            let (ft, payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft, AirTTYPTYFrame.data); XCTAssertEqual(payload, Data("g2-ok".utf8))

            try await pty.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // Clause 2: G1 -> G2 -> G3 consecutive replacements where G3 arrives while G2 ACK is in flight:
    // completing G2 ACK MUST NOT release G3; only consuming .shellReplaced(3) + ACK(3) unlocks G3.
    func testConsecutiveShellReplacementsG1ToG2ToG3OldG2AckCannotReleaseG3() async throws {
        try await withAttachmentServer { server in
            let epoch = "c2-g1g2g3"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-g3", ticket: "tg3"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-g3", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tg3", .upgrade(head, allowClientDisconnect: true))

            let g2AckInFlight = ConnectionScriptGate()
            let releaseG2Ack = ConnectionScriptGate()
            let l2HasG3 = ConnectionScriptGate()
            let l2EnqueueCount = AirTTYTestCounter()
            let ackWrites = AirTTYTestCounter()
            defer { g2AckInFlight.release(); releaseG2Ack.release(); l2HasG3.release() }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(onBeforeWireWrite: { frameType, _ in
                guard frameType == AirTTYPTYFrame.control else { return }
                if ackWrites.increment() == 1 {
                    g2AckInFlight.release()
                    try? await releaseG2Ack.wait("release G2 ACK", timeout: .seconds(5))
                }
            }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            // L2 enqueues: 1=attached, 2=ctrl, 3=replayEnd, 4=shellReplaced(2), 5=shellReplaced(3).
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onEnqueue: { _ in
                if l2EnqueueCount.increment() >= 5 { l2HasG3.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tg3", timeout: .seconds(5))

            // G1 -> G2: consume .shellReplaced(2) so G2 ACK enters flight and pauses on gate.
            try await pty.write(try AttachmentWireFixture.shellReplacedFrame(2))
            try await puller.expect(.shellReplaced(generation: 2), "shellReplaced 2")
            try await g2AckInFlight.wait("G2 ACK in flight", timeout: .seconds(5))

            // While G2 ACK is in flight, G2 -> G3 arrives and enters L2!
            try await pty.write(try AttachmentWireFixture.shellReplacedFrame(3))
            try await l2HasG3.wait("L2 enqueued shellReplaced(3)", timeout: .seconds(5))

            // Complete G2 ACK on wire.
            releaseG2Ack.release()
            let (ack2Type, ack2Payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ack2Type, AirTTYPTYFrame.control)
            XCTAssertEqual(
                try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ack2Payload),
                .init(shellGeneration: 2)
            )

            // G2 ACK succeeded, yet G3 is NOT yet consumed/acked -> writes MUST STILL BE FROZEN!
            let blockedImm = try await attachment.writeImmediately(Data("stale-g2".utf8), forSessionID: "s-g3", token: attachment.testToken(2))
            XCTAssertFalse(blockedImm, "Old G2 ACK must NOT release G3 freeze")
            await attachment.write(Data("stale-norm".utf8), token: attachment.testToken(2))

            // Now consume .shellReplaced(3) -> G3 ACK is sent and G3 unlocks!
            try await puller.expect(.shellReplaced(generation: 3), "shellReplaced 3")
            let (ack3Type, ack3Payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ack3Type, AirTTYPTYFrame.control)
            XCTAssertEqual(
                try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ack3Payload),
                .init(shellGeneration: 3)
            )
            try await puller.expect(.input(.discarded(bytes: 8)), "stale G2 immediate discarded once")
            try await puller.expect(.input(.discarded(bytes: 10)), "frozen write during G3 discarded once")

            let g3Sent = try await attachment.writeImmediately(Data("g3-ok".utf8), forSessionID: "s-g3", token: attachment.testToken(3))
            XCTAssertTrue(g3Sent)
            let (ft, payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft, AirTTYPTYFrame.data); XCTAssertEqual(payload, Data("g3-ok".utf8))

            try await pty.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // Clause 2: ACK write failure follows M4 write-failure semantics without retracting delivered .shellReplaced(2):
    // (1) Silent half-close (SHUT_WR -> EPIPE, no server error) proves ACK EPIPE alone unblocks read side into .daemonRestarting;
    // (2) Half-close + late structured error preserves the exact structured error with zero retries.
    func testShellReplacedAckWriteFailurePropagatesWriteFailureWithoutRetractingEvent() async throws {
        // Subcase 1: Silent half-close — ACK EPIPE alone unblocks silent read side via M4 noteTransportWriteFailure.
        try await withAttachmentServer { server in
            let epoch = "c2-ack-epipe-silent"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-afs", ticket: "tafs"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-afs", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tafs", .upgrade(head, allowClientDisconnect: true))
            let ackAttempted = ConnectionScriptGate(); defer { ackAttempted.release() }
            let capture = AirTTYStreamCaptureTransport(server); let client = ConnectionClient(transport: capture)
            client.setPTYReadHooks(AirTTYPTYReadHooks(onBeforeWireWrite: { frameType, _ in
                if frameType == AirTTYPTYFrame.control { ackAttempted.release() }
            }))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background))
            let puller = TerminalEventPuller(attachment.events); await attachment.start(.new)
            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tafs", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            try XCTUnwrap(capture.lastStream).shutdownWrite()
            try await pty.write(try AttachmentWireFixture.shellReplacedFrame(2))
            try await puller.expect(.shellReplaced(generation: 2), "shellReplaced 2 delivered before ACK EPIPE")
            try await ackAttempted.wait("ACK write attempted onto half-closed socket", timeout: .seconds(5))
            let immResult = try? await attachment.writeImmediately(Data("nope".utf8), forSessionID: "s-afs", token: attachment.testToken(2))
            XCTAssertNotEqual(immResult, true, "Failed ACK must never unlock generation")
            try await puller.expect(.daemonRestarting, "ACK EPIPE alone unblocked silent read side via M4")
            await attachment.detach(); try await puller.expect(.ended(exitCode: nil, error: nil), "ended after detach")
        }

        // Subcase 2: Half-close + late structured error preserves the exact error with zero retries.
        try await withAttachmentServer { server in
            let epoch = "c2-ack-fail-err"
            let revoked = AirTTYConnError(code: .policyDenied, message: "Revoked after ACK EPIPE", retryable: false, stage: .peer)
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-af", ticket: "taf"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-af", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=taf", .upgrade(head, allowClientDisconnect: true))
            let ackAttempted = ConnectionScriptGate(); defer { ackAttempted.release() }
            let capture = AirTTYStreamCaptureTransport(server); let client = ConnectionClient(transport: capture)
            client.setPTYReadHooks(AirTTYPTYReadHooks(onBeforeWireWrite: { frameType, _ in
                if frameType == AirTTYPTYFrame.control { ackAttempted.release() }
            }))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background))
            let puller = TerminalEventPuller(attachment.events); await attachment.start(.new)
            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=taf", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            try XCTUnwrap(capture.lastStream).shutdownWrite()
            try await pty.write(try AttachmentWireFixture.shellReplacedFrame(2))
            try await puller.expect(.shellReplaced(generation: 2), "shellReplaced 2 delivered before late error")
            try await ackAttempted.wait("ACK write attempted onto half-closed socket", timeout: .seconds(5))
            try await pty.write(try AttachmentWireFixture.errorControlFrame(revoked))
            try await puller.expect(.ended(exitCode: nil, error: revoked), "late structured error preserved")
            try await puller.expect(nil, "eof")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1, "Zero retries on non-retryable structured error")
        }
    }

    // Clause 4: Unauthorized -> authorized: write started while unauthorized (even with busy input lane!)
    // rejects immediately BEFORE suspension with .controlDenied and NEVER sends even after promotion.
    func testPermissionUnauthorizedToAuthorizedNeverSendsOriginalInput() async throws {
        try await withAttachmentServer { server in
            let epoch = "c4-u2a"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-u2a", ticket: "tu2a"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-u2a", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tu2a", .upgrade(head, allowClientDisconnect: true))

            let blockerInFlight = ConnectionScriptGate()
            let releaseBlocker = ConnectionScriptGate()
            let laneWaitCount = AirTTYTestCounter()
            defer { blockerInFlight.release(); releaseBlocker.release() }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                onInputLaneWaitEnter: { laneWaitCount.increment() },
                onBeforeWireWrite: { frameType, payload in
                    if frameType == AirTTYPTYFrame.data, payload == Data("blocker".utf8) {
                        blockerInFlight.release()
                        try? await releaseBlocker.wait("release blocker", timeout: .seconds(5))
                    }
                }
            ))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tu2a", timeout: .seconds(5))

            // Hold input lane with an authorized in-flight write, then demote to exclusive observer.
            let blockerTask = Task { await attachment.write(Data("blocker".utf8), token: attachment.testToken(1)) }
            defer { blockerTask.cancel() }
            try await blockerInFlight.wait("blocker holding input lane", timeout: .seconds(5))

            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "exclusive", controllerDeviceName: "Other"))
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Other")), "demoted")

            // Write while unauthorized & lane busy: MUST reject synchronously before entering input lane!
            await attachment.write(Data("unauth".utf8), token: attachment.testToken(1))
            XCTAssertEqual(laneWaitCount.value, 0, "Unauthorized write must reject BEFORE waiting on input lane")
            guard case .controlDenied(_, .write) = try await puller.next("controlDenied write") else {
                return XCTFail("Expected .controlDenied(kind: .write)")
            }

            // Re-promote to controller, release blocker, send fresh write -> only fresh reaches the wire.
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "MacBook"))
            try await puller.expect(.controlChanged(Self.controller), "re-promoted")
            releaseBlocker.release()
            try await withAirTTYTestDeadline("blocker task finished", unblock: { releaseBlocker.release(); blockerTask.cancel() }) {
                await blockerTask.value
            }
            try await puller.expect(.input(.discarded(bytes: 7)), "parked blocker was revoked")
            await attachment.write(Data("fresh".utf8), token: attachment.testToken(1))

            let frame = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frame.1, Data("fresh".utf8), "Only fresh input may reach the wire")
            try await pty.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // Clause 4: Authorized -> unauthorized -> authorized while suspended:
    // original authorized write MUST NOT send even though permission was regained; discards ONCE!
    func testPermissionAuthorizedToUnauthorizedToAuthorizedDiscardsOnceAndNeverSends() async throws {
        try await withAttachmentServer { server in
            let epoch = "c4-aua"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-aua", ticket: "taua"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-aua", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=taua", .upgrade(head, allowClientDisconnect: true))

            let blockerInFlight = ConnectionScriptGate()
            let releaseBlocker = ConnectionScriptGate()
            let victimParked = ConnectionScriptGate()
            defer { blockerInFlight.release(); releaseBlocker.release(); victimParked.release() }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                onInputLaneWaitEnter: { victimParked.release() },
                onBeforeWireWrite: { frameType, payload in
                    if frameType == AirTTYPTYFrame.data, payload == Data("blocker".utf8) {
                        blockerInFlight.release()
                        try? await releaseBlocker.wait("release blocker", timeout: .seconds(5))
                    }
                }
            ))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=taua", timeout: .seconds(5))

            let blockerTask = Task { await attachment.write(Data("blocker".utf8), token: attachment.testToken(1)) }
            defer { blockerTask.cancel() }
            try await blockerInFlight.wait("blocker holding input lane", timeout: .seconds(5))

            // Start victim write while AUTHORIZED -> deterministically confirm it parked on input lane!
            let victimTask = Task { await attachment.write(Data("victim".utf8), token: attachment.testToken(1)) }
            defer { victimTask.cancel() }
            try await victimParked.wait("authorized victim parked waiting on input lane", timeout: .seconds(5))

            // Demote -> re-promote BEFORE releasing blocker!
            try await pty.write(
                try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "exclusive", controllerDeviceName: "Other")
                + AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "MacBook")
            )
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Other")), "demoted")
            try await puller.expect(.controlChanged(Self.controller), "re-promoted")

            // Release blocker -> victim wakes with stale revocationSeq -> MUST discard ONCE and NEVER send!
            releaseBlocker.release()
            try await withAirTTYTestDeadline("blocker & victim tasks finished", unblock: {
                releaseBlocker.release(); blockerTask.cancel(); victimTask.cancel()
            }) {
                await blockerTask.value
                await victimTask.value
            }
            try await puller.expect(.input(.discarded(bytes: 7)), "parked blocker was revoked")
            try await puller.expect(.input(.discarded(bytes: 6)), "revoked-then-regained input discarded ONCE")

            await attachment.write(Data("post-ok".utf8), token: attachment.testToken(1))
            let frame = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frame.1, Data("post-ok".utf8), "Only fresh input may reach the wire")
            try await pty.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // Clause 4: P1 direct PTYHandle.write() as exclusive observer throws explicit permission-denied error
    // (no silent discard / false success), while shared observer retains write permission.
    func testDirectP1PTYHandleExclusiveObserverThrowsPermissionDeniedAndSharedObserverWrites() async throws {
        try await withAttachmentServer { server in
            await server.enqueue(scriptEvents, .stream(epoch: "c4-p1", try AttachmentWireFixture.sseSnapshot(epoch: "c4-p1")))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-p1-ex", ticket: "tp1ex"))
            let exclHead = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-p1-ex", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "OwnerMac"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tp1ex", .upgrade(exclHead, allowClientDisconnect: true))

            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-p1-sh", ticket: "tp1sh"))
            let sharedHead = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-p1-sh", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "shared", controllerDeviceName: "OwnerMac"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tp1sh", .upgrade(sharedHead, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            let exclPTY = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false,
                requestContext: .init(source: .background)
            )
            do {
                try await exclPTY.write(Data("blocked".utf8))
                XCTFail("Direct P1 PTYHandle.write() as exclusive observer MUST throw explicit permission-denied error")
            } catch let error as AirTTYConnError {
                XCTAssertEqual(error.code, .policyDenied)
                XCTAssertFalse(error.retryable)
                XCTAssertEqual(error.reason, .notPermitted)
            }
            // Stream remains healthy: promoting to controller unlocks subsequent writes without flushing rejected bytes.
            let exclPeer = try await server.request("GET /v1/conn/stream/pty?ticket=tp1ex", timeout: .seconds(5))
            try await exclPeer.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "Self"))
            let exclClient = try XCTUnwrap(exclPTY as? AirTTYClientPTY)
            _ = try await nextAirTTYTestEvent(exclClient.orderedEvents, "promoted controlChanged") {
                if case .controlChanged(let state) = $0 { return state.role == .controller }
                return false
            }
            try await exclPTY.write(Data("allowed".utf8))
            let fExcl = try await exclPeer.readFrame(timeout: .seconds(5))
            XCTAssertEqual(fExcl.0, AirTTYPTYFrame.data); XCTAssertEqual(fExcl.1, Data("allowed".utf8))
            await exclPTY.close()

            // Shared observer retains write permission on direct P1 PTYHandle.
            let sharedPTY = try await client.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", interactive: false,
                requestContext: .init(source: .background)
            )
            try await sharedPTY.write(Data("shared-ok".utf8))
            let sharedPeer = try await server.request("GET /v1/conn/stream/pty?ticket=tp1sh", timeout: .seconds(5))
            let fShared = try await sharedPeer.readFrame(timeout: .seconds(5))
            XCTAssertEqual(fShared.0, AirTTYPTYFrame.data); XCTAssertEqual(fShared.1, Data("shared-ok".utf8))
            await sharedPTY.close()
        }
    }

    // Clause 1: Delivery notifications bind strictly to handle clientInstanceID & generation; late/foreign
    // notifications cannot release a newer handle or emit ACKs after cancel/drain.
    func testDeliveryGateBindsToClientInstanceIDPreservesFIFOAndRejectsLateAfterCancel() {
        let gate = AirTTYPTYDeliveryGate(clientInstanceID: "handle-A")
        XCTAssertFalse(gate.isHandoffDelivered)
        // Foreign handle notification must be ignored.
        XCTAssertFalse(gate.markHandoffDelivered(clientInstanceID: "handle-B"))
        XCTAssertFalse(gate.isHandoffDelivered)
        XCTAssertFalse(gate.enqueueShellReplacedAck(clientInstanceID: "handle-B", generation: 2))

        // Matching handle releases once (idempotent on duplicate) and preserves FIFO generation ACK order.
        XCTAssertTrue(gate.markHandoffDelivered(clientInstanceID: "handle-A"))
        XCTAssertTrue(gate.isHandoffDelivered)
        XCTAssertFalse(gate.markHandoffDelivered(clientInstanceID: "handle-A"))
        XCTAssertTrue(gate.enqueueShellReplacedAck(clientInstanceID: "handle-A", generation: 2))
        XCTAssertFalse(gate.enqueueShellReplacedAck(clientInstanceID: "handle-A", generation: 3))
        XCTAssertEqual(gate.nextPendingAckGeneration(), 2)
        XCTAssertEqual(gate.nextPendingAckGeneration(), 3)
        XCTAssertNil(gate.nextPendingAckGeneration())

        // Once cancelled (stop/drain/abort), late notifications never re-arm or enqueue ACKs.
        gate.cancel()
        XCTAssertFalse(gate.isHandoffDelivered)
        XCTAssertFalse(gate.markHandoffDelivered(clientInstanceID: "handle-A"))
        XCTAssertFalse(gate.enqueueShellReplacedAck(clientInstanceID: "handle-A", generation: 4))
        XCTAssertNil(gate.nextPendingAckGeneration())
    }
}
