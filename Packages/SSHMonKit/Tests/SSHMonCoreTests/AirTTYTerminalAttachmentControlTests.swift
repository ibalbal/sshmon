import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Real-socket tests covering control role, handoff order & FIFO under L2 backpressure,
/// exclusive/shared observer write permissions, host-arbitrated close/demotion race & flood,
/// role change mid-replay, and `accessScope` (.owner/.guest/nil) (#7, B2, B3, B6.2, M8).
final class AirTTYTerminalAttachmentControlTests: XCTestCase {
    // Verifies all three accessScope values (.owner, .guest, nil) and initial controlChanged.
    func testRealSocketAccessScopeOwnerGuestAndNil() async throws {
        let cases: [(wire: String?, expected: AirTTYAttachAccessScope?, role: String, mode: String)] = [
            ("owner", .owner, "controller", "exclusive"),
            ("guest", .guest, "observer", "exclusive"),
            (nil, nil, "observer", "shared")
        ]
        for (idx, item) in cases.enumerated() {
            try await withAttachmentServer { server in
                let epoch = "scope-\(idx)"
                await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-\(idx)", ticket: "t\(idx)"))
                let head = try AttachmentWireFixture.sessionFrame(
                    ptySessionID: "pty-\(idx)", resumed: false, replayFrom: 0, replayUntil: 0,
                    role: item.role, writeMode: item.mode, controllerDeviceName: "HostMac", accessScope: item.wire
                ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
                await server.enqueue("GET /v1/conn/stream/pty?ticket=t\(idx)", .upgrade(head))

                let client = ConnectionClient(transport: server)
                let attachment = AirTTYTerminalAttachment(
                    service: client, target: connectionTestTarget, size: connectionTestSize,
                    term: "xterm", requestContext: .init(source: .foreground)
                )
                let puller = TerminalEventPuller(attachment.events)
                await attachment.start(.new)

                guard case .attached(let info) = try await puller.next("attached \(idx)") else { return XCTFail("expected attached") }
                XCTAssertEqual(info.accessScope, item.expected)
                try await puller.expect(
                    .controlChanged(.init(role: item.role == "controller" ? .controller : .observer, writeMode: item.mode, controllerDeviceName: "HostMac")),
                    "controlChanged \(idx)"
                )
                try await puller.expect(.replayEnded(at: 0), "replayEnd \(idx)")
                try await puller.expect(.ended(exitCode: 0, error: nil), "ended \(idx)")
            }
        }
    }

    // Verifies role change mid-replay, observer route change, and control_denied with updated role ordering.
    func testRealSocketRoleChangeMidReplayRouteChangeAndControlDeniedOrdering() async throws {
        try await withAttachmentServer { server in
            let epoch = "ctrl-mid-replay"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-ctrl", ticket: "tctrl"))
            let frames = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-ctrl", resumed: true, replayFrom: 0, replayUntil: 6,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "Mac-A"
            )
                + AttachmentWireFixture.routeFrame(kind: "direct")
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("abc".utf8))
                + AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "iPhone-B")
                + streamFrame(AttachmentWireFixture.dataFrame, Data("def".utf8))
                + AttachmentWireFixture.routeFrame(kind: "lan")
                + AttachmentWireFixture.controlDeniedFrame(
                    reason: "control claimed by Mac-A", yourRole: "observer", writeMode: "exclusive", controllerDeviceName: "Mac-A"
                )
                + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tctrl", .upgrade(frames))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.restore(.init(ptySessionID: "pty-ctrl", resumeOffset: 0)))

            guard case .attached(let info) = try await puller.next("attached") else { return XCTFail("expected attached") }
            XCTAssertEqual(info.replayFrom, 0); XCTAssertEqual(info.replayUntil, 6)
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac-A")), "initial observer")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 0), "outputSize")
            try await puller.expect(.output(.init(bytes: Data("abc".utf8), kind: .replay, offsets: 0..<3, shellGeneration: 1)), "replay 1")
            try await puller.expect(.controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: "iPhone-B")), "promoted mid-replay")
            try await puller.expect(.output(.init(bytes: Data("def".utf8), kind: .replay, offsets: 3..<6, shellGeneration: 1)), "replay 2")
            try await puller.expect(.replayEnded(at: 6), "replayEnded")
            guard case .routeChanged(let route) = try await puller.next("routeChanged") else { return XCTFail("expected routeChanged") }
            XCTAssertEqual(route.kind, .lan)
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac-A")), "demoted before denied")
            try await puller.expect(.controlDenied(reason: "control claimed by Mac-A"), "controlDenied")
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }

    // B3.2: Shared observer flushes queued input AFTER attached -> controlChanged -> replayEnded;
    // exclusive observer (!canWrite at adopt time) discards old queued input ONCE BEFORE new attached!
    func testRealSocketHandoffFlushesForSharedObserverAndDiscardsOnceForExclusiveObserver() async throws {
        for (mode, shouldFlush) in [("shared", true), ("exclusive", false)] {
            try await withAttachmentServer { server in
                let epoch1 = "ho-\(mode)-1"
                let epoch2 = "ho-\(mode)-2"
                await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s1-\(mode)", ticket: "t1"))
                let head1 = try AttachmentWireFixture.sessionFrame(
                    ptySessionID: "pty-ho", resumed: false, replayFrom: 0, replayUntil: 0,
                    role: "controller", writeMode: mode
                ) + AttachmentWireFixture.routeFrame()
                await server.enqueue("GET /v1/conn/stream/pty?ticket=t1", .upgrade(head1, steps: [.close]))

                await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s2-\(mode)", ticket: "t2"))
                let head2 = try AttachmentWireFixture.sessionFrame(
                    ptySessionID: "pty-ho", resumed: true, replayFrom: 0, replayUntil: 0,
                    role: "observer", writeMode: mode, controllerDeviceName: "OtherMac"
                ) + AttachmentWireFixture.routeFrame()
                await server.enqueue("GET /v1/conn/stream/pty?ticket=t2", .upgrade(head2, allowClientDisconnect: true))

                let client = ConnectionClient(transport: server)
                let attachment = AirTTYTerminalAttachment(
                    service: client, target: connectionTestTarget, size: connectionTestSize,
                    term: "xterm", requestContext: .init(source: .background)
                )
                let puller = TerminalEventPuller(attachment.events)
                await attachment.start(.new)

                _ = try await puller.next("attached 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("replayEnd 1")
                try await puller.expect(.daemonRestarting, "restarting")

                await attachment.write(Data("queued-cmd".utf8), token: attachment.testToken(1))
                try await puller.expect(.input(.queued(totalBytes: 10)), "queued")

                let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
                sse1.close()

                if !shouldFlush {
                    // Unwritable new handle discards old pending input ONCE during adopt, BEFORE new attached!
                    try await puller.expect(.input(.discarded(bytes: 10)), "discarded once before new attached in exclusive")
                }
                guard case .attached(let info2) = try await puller.next("attached 2") else { return XCTFail("expected attached 2") }
                XCTAssertTrue(info2.resumed)
                try await puller.expect(
                    .controlChanged(.init(role: .observer, writeMode: mode, controllerDeviceName: "OtherMac")),
                    "ctrl 2"
                )
                try await puller.expect(.replayEnded(at: 0), "replayEnd 2")

                let pty2 = try await server.request("GET /v1/conn/stream/pty?ticket=t2", timeout: .seconds(5))
                if shouldFlush {
                    try await puller.expect(.input(.flushed(bytes: 10)), "flushed in shared")
                    let (frameType, payload) = try await pty2.readFrame(timeout: .seconds(5))
                    XCTAssertEqual(frameType, AttachmentWireFixture.dataFrame)
                    XCTAssertEqual(payload, Data("queued-cmd".utf8))
                }
                try await pty2.write(try AttachmentWireFixture.exitControlFrame(0))
                try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
            }
        }
    }

    // B6.2: Demotion queued in L1 behind full L2 racing with `close()`: client MUST NOT kill local wire/L1,
    // sends close to host, receives demotion -> exact 1 controlDenied, and stays alive for live output!
    func testRealSocketCloseRacingWithQueuedDemotionInL1DeliversControlDeniedAndStaysAlive() async throws {
        try await withAttachmentServer { server in
            let epoch = "close-demote-race"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-dr", ticket: "tdr"))

            let l2Full = ConnectionScriptGate()
            let l1HasDemotion = ConnectionScriptGate()
            defer { l2Full.release(); l1HasDemotion.release() }

            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-dr", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac"
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0) + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tdr", .upgrade(head, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(l1BufferHooks: AirTTYStreamBufferHooks(
                onEnqueue: { m in if m.enqueueCount >= 18 { l1HasDemotion.release() } }
            )))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl controller"); _ = try await puller.next("replayEnd"); _ = try await puller.next("outputSize")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tdr", timeout: .seconds(5))

            // Fill L2 (16 outputs) AND queue a demotion presence_update in L1 behind it!
            var wireBatch = Data()
            for i in 0..<16 { wireBatch.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(65 + i)]))) }
            wireBatch.append(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "exclusive", controllerDeviceName: "OtherMac"))
            try await pty.write(wireBatch)
            try await l2Full.wait("L2 full with 16 outputs", timeout: .seconds(5))
            try await l1HasDemotion.wait("demotion queued in L1 behind full L2", timeout: .seconds(5))

            // Attachment's delivered state STILL thinks we are controller! Calling close() MUST send close to host,
            // NOT prematurely abort L1/L2!
            try await withAirTTYTestDeadline("close racing with L1 demotion") { await attachment.close() }
            let (frameType, closePayload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frameType, AttachmentWireFixture.closeFrame)
            let closeReq = try AttachmentWireFixture.decodeCloseRequest(closePayload)

            // Host denies close via closeDenied{requestID, reason} and sends subsequent live output.
            let reason = "only the active controller can close this session"
            try await pty.write(
                try AttachmentWireFixture.closeDeniedFrame(requestID: closeReq.requestID, reason: reason)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("survived".utf8))
            )

            for i in 0..<16 {
                try await puller.expect(.output(.init(bytes: Data([UInt8(65 + i)]), kind: .live, offsets: UInt64(i)..<UInt64(i + 1), shellGeneration: 1)), "out \(i)")
            }
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "OtherMac")), "queued demotion")
            try await puller.expect(.controlDenied(reason: reason, kind: .close), "host closeDenied")
            try await puller.expect(.output(.init(bytes: Data("survived".utf8), kind: .live, offsets: 16..<24, shellGeneration: 1)), "alive after denial")

            try await withAirTTYTestDeadline("detach after survived") { await attachment.detach() }
            let (detachType, _) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(detachType, AttachmentWireFixture.detachFrame)
            try await puller.expect(.ended(exitCode: nil, error: nil), "ended after detach")
            try await puller.expect(nil, "eof")
        }
    }

    // B6.2: Observer close under control flood delivers controlDenied ONCE, keeps alive, and allows repeat close after denial.
    func testRealSocketObserverCloseUnderControlFloodDeliversControlDeniedOnceAndAllowsRepeatClose() async throws {
        try await withAttachmentServer { server in
            let epoch = "obs-flood"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-obs", ticket: "tobs"))
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-obs", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "shared", controllerDeviceName: "OwnerMac"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tobs", .upgrade(head, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached")
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "shared", controllerDeviceName: "OwnerMac")), "ctrl observer shared")
            try await puller.expect(.replayEnded(at: 0), "replayEnd")

            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tobs", timeout: .seconds(5))
            try await withAirTTYTestDeadline("observer close #1") { await attachment.close() }
            let (frameType, closePayload1) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frameType, AttachmentWireFixture.closeFrame)
            let closeReq1 = try AttachmentWireFixture.decodeCloseRequest(closePayload1)

            // Host delivers a burst of 40 presence updates + guaranteed closeDenied + live output.
            let reason = "only the active controller can close this session"
            var flood = Data()
            for i in 0..<40 {
                flood.append(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "shared", controllerDeviceName: "Owner-\(i)"))
            }
            flood.append(try AttachmentWireFixture.closeDeniedFrame(requestID: closeReq1.requestID, reason: reason))
            flood.append(try AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0))
            flood.append(try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0))
            flood.append(streamFrame(AttachmentWireFixture.dataFrame, Data("still-alive".utf8)))
            try await pty.write(flood)

            for i in 0..<40 {
                try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "shared", controllerDeviceName: "Owner-\(i)")), "flood \(i)")
            }
            try await puller.expect(.controlDenied(reason: reason, kind: .close), "closeDenied #1")
            try await puller.expect(.outputSize(cols: 80, rows: 24, atOffset: 0), "outputSize")
            try await puller.expect(.output(.init(bytes: Data("still-alive".utf8), kind: .live, offsets: 0..<11, shellGeneration: 1)), "alive")

            // After denial cleared the in-flight close, a repeat close() sends a fresh close frame with a distinct requestID.
            try await withAirTTYTestDeadline("observer close #2") { await attachment.close() }
            let (frameType2, closePayload2) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frameType2, AttachmentWireFixture.closeFrame)
            let closeReq2 = try AttachmentWireFixture.decodeCloseRequest(closePayload2)
            XCTAssertNotEqual(closeReq2.requestID, closeReq1.requestID)
            try await pty.write(try AttachmentWireFixture.closeDeniedFrame(requestID: closeReq2.requestID, reason: reason))
            try await puller.expect(.controlDenied(reason: reason, kind: .close), "closeDenied #2")

            try await withAirTTYTestDeadline("detach") { await attachment.detach() }
            let (detachType, _) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(detachType, AttachmentWireFixture.detachFrame)
            try await puller.expect(.ended(exitCode: nil, error: nil), "ended")
        }
    }

    // B2 & #7: Exclusive observer normal write & writeImmediately rejected locally with `.controlDenied` and zero wire writes;
    // shared observer writes reach the wire.
    func testRealSocketExclusiveObserverWritesRejectedLocallyAndSharedObserverAllowed() async throws {
        try await withAttachmentServer { server in
            let epoch = "obs-write"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-ew", ticket: "tew"))
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-ew", resumed: false, replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "MacHost"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tew", .upgrade(head, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tew", timeout: .seconds(5))

            // Exclusive observer: normal write and writeImmediately both rejected locally, never sent on wire!
            await attachment.write(Data("blocked".utf8), token: attachment.testToken(1))
            guard case .controlDenied = try await puller.next("local denied 1") else { return XCTFail("expected controlDenied") }
            let immediateSent = try await attachment.writeImmediately(Data("nope".utf8), forSessionID: "s-ew", token: attachment.testToken(1))
            XCTAssertFalse(immediateSent)
            guard case .controlDenied = try await puller.next("local denied 2") else { return XCTFail("expected controlDenied") }

            // Promote to shared write mode: writes now flow to wire, and previously rejected input is NEVER flushed!
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "shared", controllerDeviceName: "MacHost"))
            try await puller.expect(.controlChanged(.init(role: .observer, writeMode: "shared", controllerDeviceName: "MacHost")), "shared mode")

            await attachment.write(Data("ok".utf8), token: attachment.testToken(1))
            let sentShared = try await attachment.writeImmediately(Data("!".utf8), forSessionID: "s-ew", token: attachment.testToken(1))
            XCTAssertTrue(sentShared)

            let (ft1, p1) = try await pty.readFrame(timeout: .seconds(5))
            let (ft2, p2) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft1, AttachmentWireFixture.dataFrame); XCTAssertEqual(p1, Data("ok".utf8))
            XCTAssertEqual(ft2, AttachmentWireFixture.dataFrame); XCTAssertEqual(p2, Data("!".utf8))
            try await withAirTTYTestDeadline("detach") { await attachment.detach() }
        }
    }

    // B3.1 & #7: Handoff while L2 is full + concurrent new write preserves strict FIFO (old queued input before new write).
    func testRealSocketHandoffUnderFullL2PreservesStrictFIFOForConcurrentWrites() async throws {
        try await withAttachmentServer { server in
            let epoch1 = "fifo-e1"; let epoch2 = "fifo-e2"
            await server.enqueue(scriptEvents, .stream(epoch: epoch1, try AttachmentWireFixture.sseSnapshot(epoch: epoch1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-f1", ticket: "tf1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-fifo", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            // Send 14 outputs + EOF: L2 holds 14 outputs + daemonRestarting (15) + queued (16) = 16/16 FULL!
            var body1 = Data()
            for i in 0..<14 { body1.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(97 + i)]))) }
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tf1", .upgrade(head1 + body1, steps: [.sendEOF]))

            await server.enqueue(scriptEvents, .stream(epoch: epoch2, try AttachmentWireFixture.sseSnapshot(epoch: epoch2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-f2", ticket: "tf2"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-fifo", resumed: true, replayFrom: 14, replayUntil: 14)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tf2", .upgrade(head2, allowClientDisconnect: true))

            let l2HasDaemonRestarting = ConnectionScriptGate()
            let l2FullWithQueued = ConnectionScriptGate()
            let l2ParkedOnAttach2 = ConnectionScriptGate()
            let enteredHandoffBarrier = ConnectionScriptGate()
            let wireWrites = AirTTYTestCounter()
            defer {
                l2HasDaemonRestarting.release(); l2FullWithQueued.release()
                l2ParkedOnAttach2.release(); enteredHandoffBarrier.release()
            }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                onHandoffStaged: { _ in enteredHandoffBarrier.release() },
                onBeforeWireWrite: { frameType, _ in if frameType == AirTTYPTYFrame.data { wireWrites.increment() } }
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(
                onCapacityWaitEnter: { _ in l2ParkedOnAttach2.release() },
                onEnqueue: { m in
                    if m.bufferedEvents == 15 { l2HasDaemonRestarting.release() }
                    if m.bufferedEvents == 16 { l2FullWithQueued.release() }
                }
            ))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("replayEnd 1"); _ = try await puller.next("outputSize 1")
            try await l2HasDaemonRestarting.wait("L2 has 14 outputs + daemonRestarting", timeout: .seconds(5))

            // Queue "old-" while in outage: `.input(.queued(4))` fills slot 16/16 without blocking inputForwarder.
            await attachment.write(Data("old-".utf8), token: attachment.testToken(1))
            try await l2FullWithQueued.wait("L2 full (16/16) including queued notice", timeout: .seconds(5))

            // Trigger reconnect: attach() replaces handle with pty2 and parks on enqueue(.attached(info2)) while L2 is full!
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()
            let pty2 = try await server.request("GET /v1/conn/stream/pty?ticket=tf2", timeout: .seconds(5))
            try await pty2.waitForResponseComplete(timeout: .seconds(5))
            try await l2ParkedOnAttach2.wait("attach 2 parked on full L2 before release", timeout: .seconds(5))

            // Deterministically prove concurrent write("new") ACTUALLY ENTERED the handoff barrier BEFORE draining L2!
            let concurrentWrite = Task { await attachment.write(Data("new".utf8), token: attachment.testToken(1)) }
            defer { concurrentWrite.cancel() }
            try await enteredHandoffBarrier.wait("concurrent write entered handoff barrier", timeout: .seconds(5))
            try await withAirTTYTestDeadline("concurrent write staged", unblock: { concurrentWrite.cancel(); pty2.close() }) {
                await concurrentWrite.value
            }
            let immWhileUnreleased = try await attachment.writeImmediately(Data("no".utf8), forSessionID: "s-f2", token: attachment.testToken(1))
            XCTAssertFalse(immWhileUnreleased, "writeImmediately must return false while unreleased")
            XCTAssertEqual(wireWrites.value, 0, "Zero bytes may hit wire before .attached & .controlChanged are consumed")

            // Drain 14 outputs + daemonRestarting + queued(4) + attached 2 (still 0 wire writes!) -> ctrl 2 -> replayEnd -> queued(7) -> flushed(7).
            for i in 0..<14 {
                try await puller.expect(.output(.init(bytes: Data([UInt8(97 + i)]), kind: .live, offsets: UInt64(i)..<UInt64(i + 1), shellGeneration: 1)), "out \(i)")
            }
            try await puller.expect(.daemonRestarting, "daemonRestarting")
            try await puller.expect(.input(.queued(totalBytes: 4)), "queued old-")
            guard case .attached(let info2) = try await puller.next("attached 2") else { return XCTFail("expected attached 2") }
            XCTAssertEqual(info2.sessionID, "s-f2")
            XCTAssertEqual(wireWrites.value, 0, "Still 0 wire writes before initial .controlChanged is consumed")
            _ = try await puller.next("ctrl 2")
            try await puller.expect(.replayEnded(at: 14), "replayEnd 2")
            try await puller.expect(.input(.queued(totalBytes: 7)), "queued old- + new")
            try await puller.expect(.input(.flushed(bytes: 7)), "flushed old- + new")

            // Wire MUST receive "old-" strictly BEFORE "new"!
            let (ft1, p1) = try await pty2.readFrame(timeout: .seconds(5))
            let (ft2, p2) = try await pty2.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft1, AttachmentWireFixture.dataFrame); XCTAssertEqual(p1, Data("old-".utf8))
            XCTAssertEqual(ft2, AttachmentWireFixture.dataFrame); XCTAssertEqual(p2, Data("new".utf8))
            try await pty2.write(try AttachmentWireFixture.exitControlFrame(0))
            try await puller.expect(.ended(exitCode: 0, error: nil), "ended")
        }
    }
}
