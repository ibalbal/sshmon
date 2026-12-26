import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Deterministic real-socket tests for P2-00 §2 Clause 3 (Unconditional Handoff Barrier):
/// - Empty old pending (initial open & reconnect) still blocks until `.attached` + `.controlChanged` consumed
/// - Old input discarded (generation mismatch & unwritable) still blocks until consumed
/// - Q44 recreated session still blocks until consumed
/// - Concurrent write during `.opening` enters barrier and blocks until released
/// - Consumer calling `write(...)` / `writeImmediately(...)` while processing events never deadlocks.
final class AirTTYPTYHandoffBarrierTests: XCTestCase {
    private static let controller = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "MacBook")

    // Clause 3: Empty old pending (both initial open AND reconnect) keeps handle unreleased until L2 consumer
    // dequeues BOTH .attached AND initial .controlChanged; writeImmediately returns false while unreleased.
    func testUnconditionalHandoffBarrierBlocksWithEmptyOldPendingUntilControlChangedConsumed() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "c3-empty-1"; let epoch2 = "c3-empty-2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-e1", ticket: "te1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-empty", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=te1", .upgrade(head1, allowClientDisconnect: true))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-e2", ticket: "te2"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-empty", resumed: true, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=te2", .upgrade(head2, allowClientDisconnect: true))

            let l2Enqueue = AirTTYTestCounter()
            let initialHeaderEnqueued = ConnectionScriptGate()
            let reconnectHeaderEnqueued = ConnectionScriptGate()
            let stagedInitial = ConnectionScriptGate()
            let stagedReconnect = ConnectionScriptGate()
            let dataWrites = AirTTYTestCounter()
            let stagedCount = AirTTYTestCounter()
            defer {
                initialHeaderEnqueued.release(); reconnectHeaderEnqueued.release()
                stagedInitial.release(); stagedReconnect.release()
            }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                onHandoffStaged: { _ in
                    if stagedCount.increment() == 1 { stagedInitial.release() } else { stagedReconnect.release() }
                },
                onBeforeWireWrite: { frameType, _ in if frameType == AirTTYPTYFrame.data { dataWrites.increment() } }
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            // Initial: 1=attached, 2=ctrl, 3=replayEnd. After staged+flushed+daemonRestarting: reconnect header adds 3 more.
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onEnqueue: { _ in
                let count = l2Enqueue.increment()
                if count >= 3 { initialHeaderEnqueued.release() }
                if count >= 9 { reconnectHeaderEnqueued.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            // Part 1: Initial open (empty old pending) — header enqueued in L2, NOT YET consumed.
            try await initialHeaderEnqueued.wait("initial header enqueued in L2", timeout: .seconds(5))
            let imm1 = try await attachment.writeImmediately(Data("no-1".utf8), forSessionID: "s-e1", token: attachment.testToken(1))
            XCTAssertFalse(imm1, "writeImmediately must return false before .attached + .controlChanged consumed")
            await attachment.write(Data("init-staged".utf8), token: attachment.testToken(1))
            try await stagedInitial.wait("initial write entered handoff barrier", timeout: .seconds(5))
            XCTAssertEqual(dataWrites.value, 0, "Zero bytes on wire before L2 consumes .attached & .controlChanged")

            // Consume ONLY .attached -> STILL unreleased!
            _ = try await puller.next("attached 1")
            XCTAssertEqual(dataWrites.value, 0, "Zero bytes on wire before initial .controlChanged is consumed")
            let imm1AfterAttach = try await attachment.writeImmediately(Data("no-1b".utf8), forSessionID: "s-e1", token: attachment.testToken(1))
            XCTAssertFalse(imm1AfterAttach, "Still unreleased before initial .controlChanged is consumed")

            // Consume .controlChanged -> handoff releases and flushes "init-staged"!
            try await puller.expect(.controlChanged(Self.controller), "ctrl 1")
            try await puller.expect(.replayEnded(at: 0), "replayEnd 1")
            try await puller.expect(.input(.queued(totalBytes: 11)), "staged queued")
            try await puller.expect(.input(.flushed(bytes: 11)), "staged flushed")
            let pty1 = try await server.request("GET /v1/conn/stream/pty?ticket=te1", timeout: .seconds(5))
            let f1 = try await pty1.readFrame(timeout: .seconds(5))
            XCTAssertEqual(f1.0, AirTTYPTYFrame.data); XCTAssertEqual(f1.1, Data("init-staged".utf8))

            // Part 2: Reconnect with EMPTY old pending -> handle #2 STILL starts unreleased!
            pty1.close()
            try await puller.expect(.daemonRestarting, "daemonRestarting")
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()
            try await reconnectHeaderEnqueued.wait("handle #2 header enqueued in L2", timeout: .seconds(5))

            let writesBeforeHandle2 = dataWrites.value
            let imm2 = try await attachment.writeImmediately(Data("no-2".utf8), forSessionID: "s-e2", token: attachment.testToken(1))
            XCTAssertFalse(imm2, "Handle #2 with empty old pending must still block writeImmediately")
            await attachment.write(Data("reconn-staged".utf8), token: attachment.testToken(1))
            try await stagedReconnect.wait("reconnect write entered handoff barrier", timeout: .seconds(5))
            XCTAssertEqual(dataWrites.value, writesBeforeHandle2, "Zero handle #2 wire writes before consume")

            _ = try await puller.next("attached 2")
            XCTAssertEqual(dataWrites.value, writesBeforeHandle2, "Still 0 handle #2 wire writes before ctrl 2 consumed")
            try await puller.expect(.controlChanged(Self.controller), "ctrl 2")
            try await puller.expect(.replayEnded(at: 0), "replayEnd 2")
            try await puller.expect(.input(.queued(totalBytes: 13)), "reconn queued")
            try await puller.expect(.input(.flushed(bytes: 13)), "reconn flushed")
            let pty2 = try await server.request("GET /v1/conn/stream/pty?ticket=te2", timeout: .seconds(5))
            let f2 = try await pty2.readFrame(timeout: .seconds(5))
            XCTAssertEqual(f2.0, AirTTYPTYFrame.data); XCTAssertEqual(f2.1, Data("reconn-staged".utf8))

            try await pty2.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // Clause 3: Old input discarded by generation mismatch (G1->G2) AND concurrent write during .opening phase
    // (when L2 is full with handle #1 events so handle #2 attach() parks in .opening at old inputForwarder drain):
    // new write enters handle #2's barrier during .opening and NEVER reaches wire until .controlChanged is consumed!
    func testOldInputDiscardedAndConcurrentWriteDuringOpeningBlocksUntilReleased() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "c3-open-1"; let epoch2 = "c3-open-2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-o1", ticket: "to1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-open", resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1)
                + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            var body1 = Data()
            // 14 outputs + daemonRestarting (15) + queued(6) (16) fills L2 16/16 FULL!
            for i in 0..<14 { body1.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(97 + i)]))) }
            await server.enqueue("GET /v1/conn/stream/pty?ticket=to1", .upgrade(head1 + body1, steps: [.sendEOF]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-o2", ticket: "to2"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-open", resumed: true, replayFrom: 14, replayUntil: 14, shellGeneration: 2)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=to2", .upgrade(head2, allowClientDisconnect: true))

            let l2At15 = ConnectionScriptGate()
            let l2FullAt16 = ConnectionScriptGate()
            let oldForwarderParkedInOpening = ConnectionScriptGate()
            let enteredHandoffDuringOpening = ConnectionScriptGate()
            let dataWrites = AirTTYTestCounter()
            defer {
                l2At15.release(); l2FullAt16.release()
                oldForwarderParkedInOpening.release(); enteredHandoffDuringOpening.release()
            }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                onHandoffStaged: { _ in enteredHandoffDuringOpening.release() },
                onBeforeWireWrite: { frameType, _ in if frameType == AirTTYPTYFrame.data { dataWrites.increment() } }
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(
                onCapacityWaitEnter: { _ in oldForwarderParkedInOpening.release() },
                onEnqueue: { m in
                    if m.bufferedEvents == 15 { l2At15.release() }
                    if m.bufferedEvents == 16 { l2FullAt16.release() }
                }
            ))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("replayEnd 1"); _ = try await puller.next("outputSize 1")
            try await l2At15.wait("L2 has 14 outputs + daemonRestarting", timeout: .seconds(5))
            await attachment.write(Data("old-g1".utf8), token: attachment.testToken(1))
            try await l2FullAt16.wait("L2 full 16/16 with queued(6)", timeout: .seconds(5))

            // Reconnect opens handle #2 (gen 2): adopt() discards "old-g1" on handle #1 -> handle #1's inputForwarder
            // parks on full L2 while attach() stays in `.opening` awaiting `inputForwarder?.value`!
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()
            let pty2 = try await server.request("GET /v1/conn/stream/pty?ticket=to2", timeout: .seconds(5))
            try await pty2.waitForResponseComplete(timeout: .seconds(5))
            try await oldForwarderParkedInOpening.wait("old inputForwarder parked on full L2 while attach() is in .opening", timeout: .seconds(5))

            // Issue concurrent write DURING `.opening` (after old input was discarded on gen mismatch!).
            let writeTask = Task { await attachment.write(Data("during-opening".utf8), token: attachment.testToken(2)) }
            defer { writeTask.cancel() }
            try await enteredHandoffDuringOpening.wait("concurrent write during .opening entered handle #2 barrier", timeout: .seconds(5))
            try await withAirTTYTestDeadline("opening write task finished", unblock: { writeTask.cancel(); pty2.close() }) {
                await writeTask.value
            }
            XCTAssertEqual(dataWrites.value, 0, "Write during .opening MUST NOT bypass unreleased barrier")

            // Drain 14 outputs + daemonRestarting + queued(6) + old discarded(6) + attached 2 (still 0 wire writes!).
            for _ in 0..<14 { _ = try await puller.next("out") }
            try await puller.expect(.daemonRestarting, "daemonRestarting")
            try await puller.expect(.input(.queued(totalBytes: 6)), "queued old-g1")
            try await puller.expect(.input(.discarded(bytes: 6)), "old-g1 discarded once before attached 2")
            guard case .attached(let info2) = try await puller.next("attached 2") else { return XCTFail("expected attached 2") }
            XCTAssertEqual(info2.shellGeneration, 2)
            XCTAssertEqual(dataWrites.value, 0, "Still 0 wire writes until initial .controlChanged is consumed")

            try await puller.expect(.controlChanged(Self.controller), "ctrl 2")
            try await puller.expect(.replayEnded(at: 14), "replayEnd 2")
            try await puller.expect(.input(.queued(totalBytes: 14)), "queued during-opening")
            try await puller.expect(.input(.flushed(bytes: 14)), "flushed during-opening")

            let f = try await pty2.readFrame(timeout: .seconds(5))
            XCTAssertEqual(f.0, AirTTYPTYFrame.data); XCTAssertEqual(f.1, Data("during-opening".utf8))
            try await pty2.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // Clause 3: Q44 recreated session (resume -> sessionNotFound -> fresh new session, replacedSession == true)
    // still starts unreleased and blocks until L2 consumer dequeues .attached + .controlChanged.
    func testUnconditionalHandoffBarrierBlocksOnQ44RecreatedSession() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "c3-q44-1"; let epoch2 = "c3-q44-2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-q1", ticket: "tq1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-gone", shellGeneration: 1)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tq1", .upgrade(head1, steps: [.sendEOF]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            // First reconnect ticket hits sessionNotFound -> Q44 opens fresh session without resume.
            let notFound = AirTTYConnError(code: .sessionNotFound, message: "PTY gone", retryable: false, stage: .channel)
            await server.enqueue(scriptTicket, try AttachmentWireFixture.errorReply(status: "404 Not Found", error: notFound))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-q2", ticket: "tq2"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-fresh", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tq2", .upgrade(head2, allowClientDisconnect: true))

            let q44HeaderEnqueued = ConnectionScriptGate()
            let stagedQ44 = ConnectionScriptGate()
            let dataWrites = AirTTYTestCounter()
            let l2Enqueue = AirTTYTestCounter()
            defer { q44HeaderEnqueued.release(); stagedQ44.release() }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                onHandoffStaged: { _ in stagedQ44.release() },
                onBeforeWireWrite: { frameType, _ in if frameType == AirTTYPTYFrame.data { dataWrites.increment() } }
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            // 1..3: handle 1 header; 4: daemonRestarting; 5: queued(4); 6: discarded(4); 7..9: Q44 handle 2 header.
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onEnqueue: { _ in
                if l2Enqueue.increment() >= 9 { q44HeaderEnqueued.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            let gate = TerminalSessionInputGate()
            guard let first = try await puller.next("att 1"), let control = try await puller.next("ctrl 1") else {
                return XCTFail("missing initial attachment")
            }
            for event in [first, control] {
                gate.observeDeliveredEvent(event)
                gate.observeParsedEvent(event)
            }
            _ = try await puller.next("end 1")
            let blocked = ConnectionScriptGate()
            defer { blocked.release() }
            let token = gate.token(for: try XCTUnwrap(gate.captureParsed(.user)))
            let queued = Task {
                try await blocked.wait("first write blocked")
                await attachment.write(Data("late".utf8), token: token)
            }
            try await puller.expect(.daemonRestarting, "daemonRestarting")
            await attachment.write(Data("old!".utf8), token: attachment.testToken(1))
            try await puller.expect(.input(.queued(totalBytes: 4)), "queued old!")

            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()
            try await q44HeaderEnqueued.wait("Q44 recreated header enqueued in L2", timeout: .seconds(5))

            // Handle #2 is a Q44 recreated session -> MUST STILL BE UNRELEASED before .attached + .controlChanged consumed!
            let imm = try await attachment.writeImmediately(Data("no-q44".utf8), forSessionID: "s-q2", token: attachment.testToken(1))
            XCTAssertFalse(imm, "Q44 recreated handle must block writeImmediately before consume")
            await attachment.write(Data("q44-new".utf8), token: attachment.testToken(1))
            try await stagedQ44.wait("write entered Q44 handoff barrier", timeout: .seconds(5))
            XCTAssertEqual(dataWrites.value, 0, "Zero wire writes before Q44 .attached + .controlChanged consumed")

            try await puller.expect(.input(.discarded(bytes: 4)), "old! discarded once before Q44 attached")
            guard case .attached(let info2) = try await puller.next("Q44 attached") else { return XCTFail("expected attached") }
            XCTAssertTrue(info2.replacedSession)
            XCTAssertEqual(info2.ptySessionID, "pty-fresh")
            XCTAssertEqual(dataWrites.value, 0, "Still 0 wire writes before Q44 .controlChanged consumed")

            try await puller.expect(.controlChanged(Self.controller), "Q44 ctrl")
            try await puller.expect(.replayEnded(at: 0), "Q44 replayEnd")
            try await puller.expect(.input(.queued(totalBytes: 7)), "q44 queued")
            try await puller.expect(.input(.flushed(bytes: 7)), "q44 flushed")

            let pty2 = try await server.request("GET /v1/conn/stream/pty?ticket=tq2", timeout: .seconds(5))
            let f = try await pty2.readFrame(timeout: .seconds(5))
            XCTAssertEqual(f.0, AirTTYPTYFrame.data); XCTAssertEqual(f.1, Data("q44-new".utf8))
            blocked.release()
            try await queued.value
            XCTAssertEqual(dataWrites.value, 1, "late input reached recreated PTY")
            try await puller.expect(.input(.discarded(bytes: 4)), "late generation from replaced handle")
            let oldReply = try await attachment.writeImmediately(Data([42]), forSessionID: "s-q1", token: attachment.testToken(1))
            XCTAssertFalse(oldReply)
            try await puller.expect(.input(.discarded(bytes: 1)), "foreign handle even with same generation")
            try await pty2.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // Clause 3: Old input discarded because handle #2 is unwritable (exclusive observer) STILL starts unreleased:
    // even if promoted to controller before L2 consumes .attached + .controlChanged, barrier blocks wire writes!
    func testUnwritableOldInputDiscardedStillKeepsHandoffBarrierEvenIfPromotedBeforeConsume() async throws {
        try await verifyPromotionBeforeAdopt(revoked: false)
        try await verifyPromotionBeforeAdopt(revoked: true)
    }

    private func verifyPromotionBeforeAdopt(revoked: Bool) async throws {
        try await withAttachmentServer { server in
            let epoch1 = "c3-unw-1"; let epoch2 = "c3-unw-2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-u1", ticket: "tu1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-unw", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tu1", .upgrade(head1, steps: [.sendEOF]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-u2", ticket: "tu2"))
            var head2 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-unw", resumed: true, replayFrom: 0, replayUntil: 0,
                role: revoked ? "controller" : "observer", controllerDeviceName: revoked ? "MacBook" : "Other"
            ) + AttachmentWireFixture.routeFrame()
            if revoked { head2 += try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "exclusive") }
            head2 += try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "MacBook")
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tu2", .upgrade(head2, allowClientDisconnect: true))

            let l2HasPromoted = ConnectionScriptGate()
            let stagedAfterPromote = ConnectionScriptGate()
            let dataWrites = AirTTYTestCounter()
            let l2Enqueue = AirTTYTestCounter()
            defer { l2HasPromoted.release(); stagedAfterPromote.release() }

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            // 1..3: h1 header; 4: daemonRestarting; 5: queued(4); 6: discarded(4); 7..9: h2 header; 10: presence(controller).
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onEnqueue: { _ in
                if l2Enqueue.increment() >= (revoked ? 11 : 10) { l2HasPromoted.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("att 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("end 1")
            try await puller.expect(.daemonRestarting, "daemonRestarting")
            await attachment.write(Data("old!".utf8), token: attachment.testToken(1))
            try await puller.expect(.input(.queued(totalBytes: 4)), "queued old!")

            let promoted = ConnectionScriptGate()
            defer { promoted.release() }
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                // The next read starts only after all permission changes are applied and committed to L1.
                onReadStart: { if $0 == (revoked ? 3 : 2) { promoted.release() } },
                onBeforeAdopt: { try? await promoted.wait() },
                onHandoffStaged: { _ in stagedAfterPromote.release() },
                onBeforeWireWrite: { frameType, _ in if frameType == AirTTYPTYFrame.data { dataWrites.increment() } }
            ))
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()
            try await promoted.wait("promotion processed before adopt")
            try await l2HasPromoted.wait("h2 header + mid-stream promotion enqueued in L2", timeout: .seconds(5))

            // Handle #2 is now controller (canWrite == true), old input was discarded, yet .attached + initial .controlChanged
            // are STILL unconsumed -> handoff barrier MUST STILL BLOCK!
            let imm = try await attachment.writeImmediately(Data("no-u".utf8), forSessionID: "s-u2", token: attachment.testToken(1))
            XCTAssertFalse(imm, "writeImmediately must return false before initial .controlChanged consumed")
            await attachment.write(Data("after-promo".utf8), token: attachment.testToken(1))
            try await stagedAfterPromote.wait("write staged behind barrier after promotion", timeout: .seconds(5))
            XCTAssertEqual(dataWrites.value, 0, "Zero wire writes before .attached + initial .controlChanged consumed")

            try await puller.expect(.input(.discarded(bytes: 4)), "old! discarded once before attached 2")
            _ = try await puller.next("attached 2")
            XCTAssertEqual(dataWrites.value, 0, "Still 0 wire writes before initial .controlChanged consumed")
            try await puller.expect(.controlChanged(revoked ? Self.controller : .init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Other")), "initial ctrl")
            try await puller.expect(.replayEnded(at: 0), "replayEnd 2")

            let pty2 = try await server.request("GET /v1/conn/stream/pty?ticket=tu2", timeout: .seconds(5))
            let f = try await pty2.readFrame(timeout: .seconds(5))
            XCTAssertEqual(f.0, AirTTYPTYFrame.data); XCTAssertEqual(f.1, Data("after-promo".utf8))
            try await pty2.write(try AttachmentWireFixture.exitControlFrame(0))
            let tail = try await puller.drainAll("drain to ended")
            XCTAssertFalse(tail.contains(.input(.discarded(bytes: 4))))
            XCTAssertTrue(tail.contains(.controlChanged(Self.controller)), "promoted controlChanged delivered")
            XCTAssertTrue(tail.contains(.input(.flushed(bytes: 11))), "after-promo flushed once")
            XCTAssertEqual(tail.last, .ended(exitCode: 0, error: nil))
        }
    }

    // Clauses 1, 2, 3: Consumer synchronously calling write() & writeImmediately() inside its single event loop
    // while processing .attached, .controlChanged, and .shellReplaced MUST NEVER deadlock!
    func testConsumerReentrantWritesDuringAttachedControlChangedAndShellReplacedNeverDeadlock() async throws {
        try await withAttachmentServer { server in
            let epoch = "c3-reentrant"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-re", ticket: "tre"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-re", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tre", .upgrade(head, allowClientDisconnect: true))

            let wireWrites = AirTTYTestCounter()
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(onBeforeWireWrite: { frameType, _ in
                if frameType == AirTTYPTYFrame.data { wireWrites.increment() }
            }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            await attachment.start(.new)

            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tre", timeout: .seconds(5))
            let serverTask = Task { () throws -> [Data] in
                // Expect FIFO: "on-attached" (staged) -> "on-control" -> "on-control-imm".
                var frames: [Data] = []
                for _ in 0..<3 {
                    let (ft, payload) = try await pty.readFrame(timeout: .seconds(5))
                    XCTAssertEqual(ft, AirTTYPTYFrame.data)
                    frames.append(payload)
                }
                // Trigger shellReplaced(2), read ACK(2), then send exit(0).
                try await pty.write(try AttachmentWireFixture.shellReplacedFrame(2))
                let (ackType, ackPayload) = try await pty.readFrame(timeout: .seconds(5))
                XCTAssertEqual(ackType, AirTTYPTYFrame.control)
                let ack = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYPTYAckShellGenerationControlMessage.self, from: ackPayload)
                XCTAssertEqual(ack, .init(shellGeneration: 2))
                try await pty.write(try AttachmentWireFixture.exitControlFrame(0))
                return frames
            }
            defer { serverTask.cancel() }

            try await withAirTTYTestDeadline("consumer re-entrant loop completes without deadlock", unblock: { pty.close() }) {
                var sawAttached = false; var sawControl = false; var sawReplaced = false; var sawEnded = false
                for await event in attachment.events {
                    switch event {
                    case .attached(let info):
                        sawAttached = true
                        // Consumer calls write() & writeImmediately() BEFORE .controlChanged is consumed!
                        await attachment.write(Data("on-attached".utf8), token: attachment.testToken(1))
                        let imm = try await attachment.writeImmediately(Data("imm-early".utf8), forSessionID: info.sessionID, token: attachment.testToken(info.shellGeneration))
                        XCTAssertFalse(imm, "writeImmediately must return false while .controlChanged unconsumed")
                        XCTAssertEqual(wireWrites.value, 0, "Staged write on .attached must not hit wire yet")
                    case .controlChanged:
                        sawControl = true
                        // Consumer calls write() & writeImmediately() synchronously inside .controlChanged!
                        await attachment.write(Data("on-control".utf8), token: attachment.testToken(1))
                        let imm = try await attachment.writeImmediately(Data("on-control-imm".utf8), forSessionID: "s-re", token: attachment.testToken(1))
                        XCTAssertTrue(imm, "writeImmediately must succeed immediately after .controlChanged is dequeued")
                    case .shellReplaced(let gen):
                        sawReplaced = (gen == 2)
                        // Consumer calls write() synchronously inside .shellReplaced -> must NEVER deadlock!
                        await attachment.write(Data("on-replace".utf8), token: attachment.testToken(2))
                    case .ended(let code, let err):
                        XCTAssertEqual(code, 0); XCTAssertNil(err)
                        sawEnded = true
                    default:
                        break
                    }
                }
                XCTAssertTrue(sawAttached && sawControl && sawReplaced && sawEnded)
            }

            let received = try await withAirTTYTestDeadline("server frames", unblock: { pty.close() }) {
                try await serverTask.value
            }
            XCTAssertEqual(
                received, [Data("on-attached".utf8), Data("on-control".utf8), Data("on-control-imm".utf8)],
                "Strict FIFO preserved without deadlock"
            )
        }
    }
}
