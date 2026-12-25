import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class ConnectionPTYSessionsTests: XCTestCase {
    func testListRenameAndTerminateLocalAndPeerSessions() async throws {
        let server = ConnectionSocketScript()
        let client: any ConnectionService = ConnectionClient(transport: server)
        let sessions = client.ptySessions
        await server.enqueue(scriptEvents, .stream(epoch: "pty"))
        await server.enqueue("GET /v1/conn/pty-sessions", .response(body: try wireFixture("p2/pty-sessions.list.response.json")))
        let local = try await sessions.list()
        XCTAssertEqual(local.map(\.opener.kind), [.thisDevice, .ownDevice, .share])
        XCTAssertEqual(local.first?.labels?["airtty.workspaceId"], "example")
        XCTAssertEqual(local[1].exitCode, 0)
        XCTAssertEqual(local.first?.shellGeneration, 1)
        XCTAssertEqual(local.last?.opener.shareLabel, "QA")

        let host = "peer+id"
        let query = "?peerNodeId=peer%2Bid"
        await server.enqueue(
            "GET /v1/conn/pty-sessions" + query, .response(body: try wireFixture("p2/pty-sessions.list.peer.response.json"))
        )
        let peer = try await sessions.list(peerNodeID: host)
        XCTAssertEqual(peer, [local[2]])

        let id = "pty-session-example"
        let path = "/v1/conn/pty-sessions/" + id
        let patch = "PATCH " + path + query
        await server.enqueue(patch, .response(body: try wireFixture("p2/pty-sessions.patch.response.json")))
        let renamed = try await sessions.rename(ptySessionID: id, name: "DB", peerNodeID: host)
        XCTAssertEqual(renamed.name, "DB")
        XCTAssertFalse(renamed.nameIsDefault)
        let request = try await server.request(patch)
        XCTAssertEqual(
            try ContractJSONValue.parse(request.body),
            try ContractJSONValue.parse(wireFixture("p2/pty-sessions.patch.request.json"))
        )
        await server.enqueue("DELETE " + path + query, .response(status: "204 No Content"))
        try await sessions.terminate(ptySessionID: id, peerNodeID: host)
        await server.enqueue(
            "DELETE " + path, .response(status: "404 Not Found", body: try wireFixture("p2/pty-sessions.delete.error.json"))
        )
        do {
            try await sessions.terminate(ptySessionID: id)
            XCTFail("Deleting a missing session should fail")
        } catch let error as AirTTYConnError {
            XCTAssertEqual(error.code, .sessionNotFound)
        }
        await server.stop()
    }

    func testSnapshotReplacementAndLiveChangesUseOnePTYSessionDictionary() async throws {
        let store = ConnectionEventStore()
        let start = AirTTYSnapshotBoundary(epoch: "pty")
        let event = try AirTTYSSEEventPayload(type: .ptySession, data: wireFixture("p2/events.ptySession.json"))
        let rename = try AirTTYSSEEventPayload(type: .ptySession, data: wireFixture("p2/pty-sessions.patch.response.json"))
        let remove = try AirTTYSSEEventPayload(type: .ptySessionRemoved, data: wireFixture("p2/events.ptySessionRemoved.json"))
        func send(_ sequence: UInt64, _ payload: AirTTYSSEEventPayload) async throws {
            let cursor = try XCTUnwrap(AirTTYEventCursor("pty:\(sequence)"))
            try await store.apply(.init(cursor: cursor, payload: payload))
        }
        try await send(0, .snapshot(start))
        try await send(0, event)
        let staged = await store.current
        XCTAssertTrue(staged.ptySessions.isEmpty)
        try await send(10, .snapshotEnd(start))
        let committed = await store.current
        XCTAssertEqual(committed.ptySessions["pty-session-example"]?.name, "prod-db")
        try await send(11, rename)
        try await send(11, event)
        let changed = await store.current
        XCTAssertEqual(changed.ptySessions.values.map(\.name), ["DB"])
        try await send(12, remove)
        let removed = await store.current
        XCTAssertTrue(removed.ptySessions.isEmpty)
        try await send(13, event)
        try await send(0, .snapshot(start))
        try await send(14, .snapshotEnd(start))
        let replaced = await store.current
        XCTAssertTrue(replaced.ptySessions.isEmpty)
    }

    func testResumeGapAndShellReplacementPreserveOutputOrder() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "pty"))
        await server.enqueue(scriptTicket, .response(body: try wireFixture("ticket.response.json")))
        let start = streamFrame(8, try wireFixture("p2/pty.control.session.replay.json"))
            + streamFrame(8, try wireFixture("stream.pty.route.json"))
        let gen1 = try AirTTYConnectionJSON.makeEncoder().encode(
            AirTTYPTYOutputGenerationControlMessage(shellGeneration: 1, atOffset: 8192)
        )
        let gen2 = try AirTTYConnectionJSON.makeEncoder().encode(
            AirTTYPTYOutputGenerationControlMessage(shellGeneration: 2, atOffset: 8193)
        )
        let releaseExit = ConnectionScriptGate()
        defer { releaseExit.release() }
        let output = streamFrame(8, gen1)
            + (try AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 8192))
            + streamFrame(1, Data("a".utf8))
            + streamFrame(8, try wireFixture("p2/pty.control.shellReplaced.json"))
            + streamFrame(8, gen2)
            + streamFrame(1, Data("b".utf8))
        await server.enqueue(scriptUpgrade("pty"), .upgrade(start + output, steps: [
            .wait(releaseExit),
            .write(streamFrame(3, Data(#"{"exitCode":0}"#.utf8)))
        ]))
        let resume = AirTTYPTYResume(ptySessionID: "pty-session-example", resumeOffset: 1)
        let labels = ["airtty.sessionId": "tab-1"]
        let attachment = AirTTYTerminalAttachment(
            service: ConnectionClient(transport: server), target: connectionTestTarget,
            size: connectionTestSize, term: "xterm", name: "prod-db", labels: labels,
            requestContext: .init(source: .background)
        )
        let puller = TerminalEventPuller(attachment.events)
        await attachment.start(.restore(resume))
        guard case .attached(let info) = try await puller.next("attached") else { return XCTFail("Missing attachment") }
        XCTAssertEqual(info.replayFrom, 8192); XCTAssertEqual(info.replayUntil, 12288)
        XCTAssertEqual(info.shellGeneration, 1); XCTAssertEqual(info.accessScope, .guest)
        var events: [AirTTYTerminalEvent] = []
        for _ in 0..<6 {
            guard let ev = try await puller.next("ordered event") else { return XCTFail("Unexpected EOF") }
            events.append(ev)
        }
        let ptyPeer = try await server.request(scriptUpgrade("pty"))
        let ackFrame = try await withAirTTYTestDeadline("ackShellGeneration frame", unblock: { ptyPeer.close() }) {
            try await ptyPeer.readFrame()
        }
        XCTAssertEqual(ackFrame.0, AirTTYPTYFrame.control)
        let ack = try AirTTYConnectionJSON.makeDecoder().decode(
            AirTTYPTYAckShellGenerationControlMessage.self, from: ackFrame.1
        )
        XCTAssertEqual(ack, .init(shellGeneration: 2))
        releaseExit.release()
        events.append(contentsOf: try await puller.drainAll("drain exit"))
        XCTAssertEqual(events, [
            .controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: "Y's MacBook")),
            .streamGap(resumeAt: 8192),
            .outputSize(cols: 80, rows: 24, atOffset: 8192),
            .output(.init(bytes: Data("a".utf8), kind: .replay, offsets: 8192..<8193, shellGeneration: 1)),
            .shellReplaced(generation: 2),
            .output(.init(bytes: Data("b".utf8), kind: .replay, offsets: 8193..<8194, shellGeneration: 2)),
            .ended(exitCode: 0, error: nil)
        ])
        let request = try await server.request(scriptTicket)
        let ticket = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYTicketRequest.self, from: request.body)
        XCTAssertEqual(ticket.pty?.name, "prod-db")
        XCTAssertEqual(ticket.pty?.labels, labels)
        XCTAssertEqual(ticket.pty?.resume, resume)
        await server.stop()
    }

    func testFakeDefaultNameReservesOnlyLiveNamesAndRecomputesOnReset() async throws {
        let fake = FakeConnectionService()
        let sessions = fake.ptySessions
        func open() async throws -> String {
            let handle = try await fake.openPTY(
                connectionTestTarget, size: connectionTestSize, term: "xterm", name: " db ",
                requestContext: .init(source: .foreground)
            )
            return try XCTUnwrap(handle.ptySessionID)
        }
        let first = try await open()
        let second = try await open()
        let pair = try await sessions.list()
        XCTAssertEqual(Set(pair.map(\.name)), ["db", "db 2"])
        let manual = try await sessions.rename(ptySessionID: second, name: "db")
        XCTAssertFalse(manual.nameIsDefault)
        XCTAssertEqual(manual.name, "db")
        let restored = try await sessions.rename(ptySessionID: second, name: "")
        XCTAssertEqual(restored.name, "db 2")
        try await sessions.terminate(ptySessionID: first)
        let reused = try await sessions.rename(ptySessionID: second, name: "")
        XCTAssertTrue(reused.nameIsDefault)
        XCTAssertEqual(reused.name, "db")
        try await sessions.terminate(ptySessionID: second)
    }

    func testFakeHostedSessionTracksLocalChangesIndependentlyFromPeer() async throws {
        let fake = FakeConnectionService()
        let sessions = fake.ptySessions
        let handle = try await fake.openPTY(
            connectionTestTarget, size: connectionTestSize, term: "xterm", name: "db", labels: ["x": "y"],
            requestContext: .init(source: .foreground)
        )
        let id = try XCTUnwrap(handle.ptySessionID)
        let local = try await sessions.list()
        let initial = try XCTUnwrap(local.first)
        XCTAssertEqual(initial.labels, ["x": "y"])
        await fake.fakePTYSessions.insert(initial, peerNodeID: "peer")
        let renamed = try await sessions.rename(ptySessionID: id, name: "test")
        let state = await fake.events.current
        XCTAssertEqual(state.ptySessions, [id: renamed])
        let restored = try await sessions.rename(ptySessionID: id, name: "")
        XCTAssertEqual(restored, initial)
        try await sessions.terminate(ptySessionID: id)
        let after = await fake.events.current
        XCTAssertTrue(after.ptySessions.isEmpty)
        let peer = try await sessions.list(peerNodeID: "peer")
        XCTAssertEqual(peer, local)
    }

    // B2: Unified canWrite enforcement across normal write, writeImmediately, disconnect queueing,
    // and re-acquiring write permission (exclusive observer rejected; shared observer allowed).
    func testUnifiedCanWriteRejectsExclusiveObserverAcrossAllPathsAndAllowsSharedObserver() async throws {
        // 1. Exclusive observer: normal write, writeImmediately, disconnect queueing all rejected + local controlDenied;
        //    re-acquiring controller later must NOT flush previously rejected inputs.
        let server = ConnectionSocketScript()
        let epoch = "b2-excl"
        await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
        await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-excl", ticket: "texcl"))
        let head = try AttachmentWireFixture.sessionFrame(
            ptySessionID: "pty-b2", resumed: false, replayFrom: 0, replayUntil: 0,
            role: "observer", writeMode: "exclusive", controllerDeviceName: "OwnerMac"
        ) + AttachmentWireFixture.routeFrame()
        await server.enqueue("GET /v1/conn/stream/pty?ticket=texcl", .upgrade(head, allowClientDisconnect: true))

        let client = ConnectionClient(transport: server)
        let attachment = AirTTYTerminalAttachment(
            service: client, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", requestContext: .init(source: .foreground)
        )
        let puller = TerminalEventPuller(attachment.events)
        await attachment.start(.new)
        do {
            guard case .attached(let info) = try await puller.next("attached") else { return XCTFail("expected attached") }
            _ = try await puller.next("controlChanged")
            _ = try await puller.next("replayEnded")

            await attachment.write(Data("blocked-live".utf8), token: attachment.testToken(1))
            guard case .controlDenied = try await puller.next("denied live write") else { return XCTFail("expected controlDenied") }
            let immResult = try await attachment.writeImmediately(Data("blocked-imm".utf8), forSessionID: info.sessionID, token: attachment.testToken(info.shellGeneration))
            XCTAssertFalse(immResult, "Exclusive observer writeImmediately must return false")
            guard case .controlDenied = try await puller.next("denied immediate") else { return XCTFail("expected controlDenied") }

            // Enter SSE reconnecting (disconnect queueing path): exclusive observer must NOT queue!
            let sse = try await server.request(scriptEvents)
            try await sse.sendSSE("state", "\(epoch):1", try AttachmentWireFixture.sseState(sessionID: info.sessionID, phase: "reconnecting", attempt: 1))
            try await nextAirTTYTestEvent(await client.events.session(info.sessionID), "reconnecting state") { $0?.state.phase == .reconnecting }
            await attachment.write(Data("blocked-queued".utf8), token: attachment.testToken(1))
            try await withAirTTYTestDeadline("denied during reconnecting") {
                while true {
                    guard let ev = try await puller.next("denied during reconnecting") else {
                        throw ConnectionTestFailure.unexpectedEOF
                    }
                    if case .input(.queued) = ev { XCTFail("Exclusive observer must never queue input"); return }
                    if case .controlDenied = ev { return }
                }
            }

            // Re-acquire controller role & reconnect -> previously rejected inputs must NOT flush.
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=texcl")
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "Self"))
            try await withAirTTYTestDeadline("promoted to controller") {
                while true {
                    guard let ev = try await puller.next("promoted to controller") else {
                        throw ConnectionTestFailure.unexpectedEOF
                    }
                    if case .controlChanged(let state) = ev, state.role == .controller { return }
                }
            }
            try await sse.sendSSE("state", "\(epoch):2", try AttachmentWireFixture.sseState(sessionID: info.sessionID, phase: "connected"))
            try await nextAirTTYTestEvent(await client.events.session(info.sessionID), "connected state") { $0?.state.phase == .connected }

            let fresh = Data("allowed-now".utf8)
            let allowedNow = try await attachment.writeImmediately(fresh, forSessionID: info.sessionID, token: attachment.testToken(info.shellGeneration))
            XCTAssertTrue(allowedNow)
            let (frameType, payload) = try await pty.readFrame(timeout: .seconds(2))
            XCTAssertEqual(frameType, AirTTYPTYFrame.data)
            XCTAssertEqual(payload, fresh, "Only post-promotion input may reach the wire")
            await attachment.detach()
            await server.stop()
        } catch {
            await attachment.detach()
            await server.stop()
            throw error
        }

        // 2. Shared observer: allowed for normal write and writeImmediately.
        let sharedServer = ConnectionSocketScript()
        await sharedServer.enqueue(scriptEvents, .stream(epoch: "b2-shared", try AttachmentWireFixture.sseSnapshot(epoch: "b2-shared")))
        await sharedServer.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-shared", ticket: "tshared"))
        let sharedHead = try AttachmentWireFixture.sessionFrame(
            ptySessionID: "pty-b2s", resumed: false, replayFrom: 0, replayUntil: 0,
            role: "observer", writeMode: "shared", controllerDeviceName: "OwnerMac"
        ) + AttachmentWireFixture.routeFrame()
        await sharedServer.enqueue("GET /v1/conn/stream/pty?ticket=tshared", .upgrade(sharedHead, allowClientDisconnect: true))
        let sharedAttachment = AirTTYTerminalAttachment(
            service: ConnectionClient(transport: sharedServer), target: connectionTestTarget,
            size: connectionTestSize, term: "xterm", requestContext: .init(source: .foreground)
        )
        let sharedPuller = TerminalEventPuller(sharedAttachment.events)
        await sharedAttachment.start(.new)
        do {
            guard case .attached(let info) = try await sharedPuller.next("shared attached") else { return XCTFail("expected attached") }
            _ = try await sharedPuller.next("shared ctrl")
            _ = try await sharedPuller.next("shared replayEnd")
            await sharedAttachment.write(Data("sh-1".utf8), token: sharedAttachment.testToken(info.shellGeneration))
            let sharedImm = try await sharedAttachment.writeImmediately(Data("sh-2".utf8), forSessionID: info.sessionID, token: sharedAttachment.testToken(info.shellGeneration))
            XCTAssertTrue(sharedImm)
            let pty = try await sharedServer.request("GET /v1/conn/stream/pty?ticket=tshared")
            let f1 = try await pty.readFrame(timeout: .seconds(2))
            let f2 = try await pty.readFrame(timeout: .seconds(2))
            XCTAssertEqual(f1.1, Data("sh-1".utf8))
            XCTAssertEqual(f2.1, Data("sh-2".utf8))
            await sharedAttachment.detach()
            await sharedServer.stop()
        } catch {
            await sharedAttachment.detach()
            await sharedServer.stop()
            throw error
        }
    }

    // B3.1: Staged handoff barrier prevents concurrent new writes from leapfrogging staged input when L2 is full.
    func testHandoffBarrierPreservesFIFOWithL2FullAndConcurrentWrites() async throws {
        let server = ConnectionSocketScript()
        await server.enqueue(scriptEvents, .stream(epoch: "b3-fifo-1", try AttachmentWireFixture.sseSnapshot(epoch: "b3-fifo-1")))
        await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-f1", ticket: "tf1"))
        var head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-fifo", resumed: false, replayFrom: 0, replayUntil: 0)
            + AttachmentWireFixture.routeFrame()
            + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
            + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
        // 16 outputs fill L2 to 16/16; handle #1 EOF then blocks on .daemonRestarting until consumer pops 1 slot.
        for idx in 0..<16 { head1.append(streamFrame(AirTTYPTYFrame.data, Data([UInt8(65 + idx)]))) }
        await server.enqueue("GET /v1/conn/stream/pty?ticket=tf1", .upgrade(head1, steps: [.close]))

        await server.enqueue(scriptEvents, .stream(epoch: "b3-fifo-2", try AttachmentWireFixture.sseSnapshot(epoch: "b3-fifo-2")))
        await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-f2", ticket: "tf2"))
        let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-fifo", resumed: true, replayFrom: 16, replayUntil: 16)
            + AttachmentWireFixture.routeFrame()
        await server.enqueue("GET /v1/conn/stream/pty?ticket=tf2", .upgrade(head2, allowClientDisconnect: true))

        let client = ConnectionClient(transport: server)
        let enteredHandoffBarrier = ConnectionScriptGate()
        let wireWrites = AirTTYTestCounter()
        defer { enteredHandoffBarrier.release() }
        client.setPTYReadHooks(AirTTYPTYReadHooks(
            onHandoffStaged: { _ in enteredHandoffBarrier.release() },
            onBeforeWireWrite: { frameType, _ in if frameType == AirTTYPTYFrame.data { wireWrites.increment() } }
        ))
        let attachment = AirTTYTerminalAttachment(
            service: client, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", requestContext: .init(source: .background)
        )
        let l2FullBeforeRestart = ConnectionScriptGate()
        let pty2Opened = ConnectionScriptGate()
        let l2FullDuringHandle2Attach = ConnectionScriptGate()
        defer { l2FullBeforeRestart.release(); pty2Opened.release(); l2FullDuringHandle2Attach.release() }
        attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in
            l2FullBeforeRestart.release()
            if pty2Opened.isOpened { l2FullDuringHandle2Attach.release() }
        }))
        let puller = TerminalEventPuller(attachment.events)
        await attachment.start(.new)
        do {
            _ = try await puller.next("attached 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("replayEnd 1"); _ = try await puller.next("size 1")
            try await l2FullBeforeRestart.wait("L2 full on handle #1 EOF", timeout: .seconds(5))
            _ = try await puller.next("first output freeing slot for daemonRestarting")
            await attachment.write(Data("OLD-STAGED".utf8), token: attachment.testToken(1))
            _ = try await puller.next("second output freeing slot for queued notice")

            let sse1 = try await server.request(scriptEvents, index: 0)
            let openWatcher = Task {
                _ = try await server.request("GET /v1/conn/stream/pty?ticket=tf2", timeout: .seconds(2))
                pty2Opened.release()
            }
            defer { openWatcher.cancel() }
            sse1.close()
            try await pty2Opened.wait("handle #2 opened", timeout: .seconds(5))
            try await l2FullDuringHandle2Attach.wait("handle #2 attach suspended on full L2", timeout: .seconds(5))

            // Deterministically prove concurrent write ACTUALLY ENTERED the handoff barrier before draining L2,
            // and verify writeImmediately returns false without queueing while unreleased (Clause 3).
            let writeNew1 = Task { await attachment.write(Data("NEW-1".utf8), token: attachment.testToken(1)) }
            defer { writeNew1.cancel() }
            try await enteredHandoffBarrier.wait("concurrent write entered handoff barrier", timeout: .seconds(5))
            try await withAirTTYTestDeadline("concurrent write staged", unblock: { writeNew1.cancel() }) { await writeNew1.value }
            let immWhileUnreleased = try await attachment.writeImmediately(Data("NEW-2".utf8), forSessionID: "s-f2", token: attachment.testToken(1))
            XCTAssertFalse(immWhileUnreleased, "writeImmediately must return false while handoff is unreleased")
            XCTAssertEqual(wireWrites.value, 0, "Zero bytes may reach wire before .attached & .controlChanged are consumed")

            // Drain L2 through .attached -> .controlChanged -> .replayEnded -> .input(.flushed(15)).
            try await withAirTTYTestDeadline("drain L2 through handoff flush") {
                while true {
                    guard let event = try await puller.next("post-handoff L2 event") else {
                        throw ConnectionTestFailure.unexpectedEOF
                    }
                    if event == .input(.flushed(bytes: 15)) { return }
                }
            }
            let immAfterRelease = try await attachment.writeImmediately(Data("AFTER".utf8), forSessionID: "s-f2", token: attachment.testToken(1))
            XCTAssertTrue(immAfterRelease, "writeImmediately must succeed once .controlChanged is consumed")
            let pty2 = try await server.request("GET /v1/conn/stream/pty?ticket=tf2")
            let receivedWire: Data = try await withAirTTYTestDeadline("FIFO wire frames on handle #2", unblock: { pty2.close() }) {
                var collected = Data()
                while collected.count < 20 {
                    let frame = try await pty2.readFrame(timeout: .seconds(2))
                    XCTAssertEqual(frame.0, AirTTYPTYFrame.data)
                    collected.append(frame.1)
                }
                return collected
            }
            XCTAssertEqual(
                receivedWire, Data("OLD-STAGEDNEW-1AFTER".utf8),
                "Strict FIFO: adopted OLD-STAGED -> staged NEW-1 -> post-release AFTER; unreleased NEW-2 never sent"
            )
            await attachment.detach()
            await server.stop()
        } catch {
            await attachment.detach()
            await server.stop()
            throw error
        }
    }

    // B3.2: Immediate exit, structured error, bare EOF on new handle, and unwritable adopt all discard EXACTLY ONCE.
    func testHandoffImmediateExitErrorEOFAndUnwritableAdoptDiscardExactlyOnce() async throws {
        enum Mode: CaseIterable { case immediateExit, immediateError, immediateEOF, unwritableObserver, writeAfterEOF }
        let upstream = AirTTYConnError(code: .policyDenied, message: "Revoked", retryable: false, stage: .peer)
        for mode in Mode.allCases {
            let server = ConnectionSocketScript()
            let tag = "\(mode)"
            let eof = mode == .immediateEOF || mode == .writeAfterEOF
            await server.enqueue(scriptEvents, .stream(epoch: "b3-\(tag)-1", try AttachmentWireFixture.sseSnapshot(epoch: "b3-\(tag)-1")))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s1-\(tag)", ticket: "t1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-\(tag)") + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t1", .upgrade(head1, steps: [.close]))

            await server.enqueue(scriptEvents, .stream(epoch: "b3-\(tag)-2", try AttachmentWireFixture.sseSnapshot(epoch: "b3-\(tag)-2")))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s2-\(tag)", ticket: "t2"))
            var head2 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-\(tag)", resumed: true, role: mode == .unwritableObserver ? "observer" : "controller",
                writeMode: "exclusive", controllerDeviceName: "Other"
            ) + AttachmentWireFixture.routeFrame()
            if mode == .immediateError { head2 += try AttachmentWireFixture.errorControlFrame(upstream) }
            if !eof && mode != .immediateError { head2 += try AttachmentWireFixture.exitControlFrame(0) }
            let terminal = AirTTYTerminalEvent.ended(
                exitCode: eof || mode == .immediateError ? nil : 0, error: mode == .immediateError ? upstream : nil
            )
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t2", .upgrade(head2, steps: eof ? [.sendEOF] : []))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            do {
                // Subscribe with the initial link already up. Only closing SSE #1 can trigger recovery.
                try await AttachmentWireFixture.waitForLinkUp(client, epoch: "b3-\(tag)-1")
                await attachment.start(.new)
                _ = try await puller.next("attached 1")
                _ = try await puller.next("ctrl 1")
                try await puller.expect(.replayEnded(at: 0), "replayEnd 1")
                try await puller.expect(.daemonRestarting, "daemonRestarting 1")
                if mode != .writeAfterEOF {
                    await attachment.write(Data("pending-5".utf8), token: attachment.testToken(1))
                    try await puller.expect(.input(.queued(totalBytes: 9)), "queued before recovery")
                }

                // Hold back consumption (and handoff release) until the three header events
                // plus a discard or the second daemonRestarting have reached L2.
                let ready = ConnectionScriptGate()
                attachment.setL2BufferHooks(.init(onEnqueue: { if $0.bufferedEvents == 4 { ready.release() } }))
                try await server.request(scriptEvents, index: 0).close()
                try await ready.wait("immediate outcome for \(tag)", timeout: .seconds(5))
                var events: [AirTTYTerminalEvent] = []
                if eof {
                    while events.count < 5, let event = try await puller.next("second restart for \(tag)") {
                        events.append(event)
                        if event == .daemonRestarting { break }
                    }
                    XCTAssertEqual(events.last, .daemonRestarting)
                    if mode == .writeAfterEOF {
                        guard case .attached(let info) = events.first, info.resumed, info.sessionID == "s2-\(tag)" else {
                            throw ConnectionTestFailure.unexpectedEOF
                        }
                        await attachment.write(Data("pending-5".utf8), token: attachment.testToken(1))
                        try await puller.expect(.input(.queued(totalBytes: 9)), "queued after recovery and EOF")
                    }
                    await attachment.detach()
                }
                events += try await puller.drainAll("tail \(tag)")
                let inputs = events.filter { if case .input = $0 { return true }; return false }
                XCTAssertEqual(inputs, [.input(.discarded(bytes: 9))], "\(tag): \(events)")
                XCTAssertEqual(events.last, terminal, tag)
                XCTAssertEqual(events.filter { if case .ended = $0 { return true }; return false }.count, 1, tag)
                let attachIdx = try XCTUnwrap(events.firstIndex { if case .attached = $0 { return true }; return false })
                if mode == .unwritableObserver {
                    let d = try XCTUnwrap(events.firstIndex(of: .input(.discarded(bytes: 9)))); XCTAssertLessThan(d, attachIdx, "Unwritable adopt must discard BEFORE new .attached")
                }
                await server.stop()
            } catch { await attachment.detach(); await server.stop(); throw error }
        }
    }
}
