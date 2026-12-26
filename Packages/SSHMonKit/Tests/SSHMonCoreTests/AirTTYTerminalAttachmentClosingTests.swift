import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Real-socket closing semantics under full L2/L1 queues (#9, B6.2, M8):
/// natural exit, structured error, bare EOF, full L1+L2 active close & detach (idempotent),
/// host-arbitrated close via clean EOF, host-not-reading bounded close, and real consumer Task cancellation.
final class AirTTYTerminalAttachmentClosingTests: XCTestCase {
    // Natural exit under full L2 delivers all admitted output then single `.ended(exitCode: 42, error: nil)`.
    func testFullQueueNaturalExitDeliversAllAdmittedOutputThenSingleEnded() async throws {
        try await withAttachmentServer { server in
            let count = 24
            let epoch = "close-exit"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-exit", ticket: "texit"))

            let l2Full = ConnectionScriptGate()
            defer { l2Full.release() }
            var wire = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-exit", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            for i in 0..<count { wire.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(65 + (i % 26))]))) }
            wire.append(try AttachmentWireFixture.exitControlFrame(42))
            await server.enqueue("GET /v1/conn/stream/pty?ticket=texit", .upgrade(wire))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("control"); _ = try await puller.next("replayEnd")
            try await l2Full.wait("L2 full before drain", timeout: .seconds(5))

            let events = try await puller.drainAll("drain after natural exit")
            let outputs = events.compactMap { if case .output(let seg) = $0 { return seg }; return nil }
            XCTAssertEqual(outputs.count, count)
            XCTAssertEqual(events.last, .ended(exitCode: 42, error: nil))
            XCTAssertEqual(events.filter { if case .ended = $0 { return true }; return false }.count, 1)
        }
    }

    // Structured error frame under full L2 delivers all admitted output first, then single `.ended(nil, error)`.
    func testFullQueueStructuredErrorDeliversAllAdmittedOutputThenSingleEnded() async throws {
        try await withAttachmentServer { server in
            let count = 20
            let epoch = "close-err"
            let upstream = AirTTYConnError(code: .policyDenied, message: "Share revoked", retryable: false, stage: .peer)
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-err", ticket: "terr"))

            let l2Full = ConnectionScriptGate()
            defer { l2Full.release() }
            var wire = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-err", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            for i in 0..<count { wire.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(97 + (i % 26))]))) }
            wire.append(try AttachmentWireFixture.errorControlFrame(upstream))
            await server.enqueue("GET /v1/conn/stream/pty?ticket=terr", .upgrade(wire))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("control"); _ = try await puller.next("replayEnd")
            try await l2Full.wait("L2 full before error", timeout: .seconds(5))

            let events = try await puller.drainAll("drain after structured error")
            let outputs = events.compactMap { if case .output(let seg) = $0 { return seg }; return nil }
            XCTAssertEqual(outputs.count, count)
            XCTAssertEqual(events.last, .ended(exitCode: nil, error: upstream))
            XCTAssertEqual(events.filter { if case .ended = $0 { return true }; return false }.count, 1)
        }
    }

    // Bare EOF under full L2 delivers all already-admitted events before emitting `.daemonRestarting`.
    func testFullQueueBareEOFDeliversAdmittedOutputBeforeDaemonRestarting() async throws {
        try await withAttachmentServer { server in
            let count = 20
            let epoch = "close-eof"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-eof", ticket: "teof"))

            let l2Full = ConnectionScriptGate()
            defer { l2Full.release() }
            var wire = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-eof", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            for i in 0..<count { wire.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(48 + (i % 10))]))) }
            await server.enqueue("GET /v1/conn/stream/pty?ticket=teof", .upgrade(wire, steps: [.sendEOF]))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("control"); _ = try await puller.next("replayEnd"); _ = try await puller.next("outputSize")
            try await l2Full.wait("L2 full on bare EOF", timeout: .seconds(5))

            var receivedCount = 0
            while receivedCount < count {
                guard case .output = try await puller.next("output \(receivedCount)") else {
                    return XCTFail("Expected output before daemonRestarting")
                }
                receivedCount += 1
            }
            try await puller.expect(.daemonRestarting, "daemonRestarting after EOF")
            try await withAirTTYTestDeadline("detach after EOF") { await attachment.detach() }
            try await puller.expect(.ended(exitCode: nil, error: nil), "ended after detach")
            try await puller.expect(nil, "eof")
        }
    }

    // Active `close()` and `detach()` under FULL L1 (256) + FULL L2 (16) return without deadlock,
    // send the exact wire frame (detach preserves host; close requests host termination), are idempotent,
    // and emit a single `.ended`.
    func testFullL1AndL2ActiveCloseAndDetachReturnWithoutDeadlockAndAreIdempotent() async throws {
        for isDetach in [false, true] {
            try await withAttachmentServer { server in
                let epoch = isDetach ? "full-detach" : "full-close"
                await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-\(epoch)", ticket: epoch))

                let l2Full = ConnectionScriptGate()
                let l1Full = ConnectionScriptGate()
                defer { l2Full.release(); l1Full.release() }
                let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-\(epoch)", replayFrom: 0, replayUntil: 0)
                    + AttachmentWireFixture.routeFrame()
                    + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                    + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                // 300 frames > L2 (16) + L1 (256) guarantees BOTH layers are full before close/detach.
                var burst = Data()
                for _ in 0..<300 { burst.append(streamFrame(AttachmentWireFixture.dataFrame, Data(repeating: 0x58, count: 64))) }
                let sendBurst = burst
                await server.enqueue(
                    "GET /v1/conn/stream/pty?ticket=\(epoch)",
                    .upgrade(head, steps: [.write(sendBurst)], allowClientDisconnect: true)
                )

                let client = ConnectionClient(transport: server)
                client.setPTYReadHooks(AirTTYPTYReadHooks(
                    l1BufferHooks: AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l1Full.release() })
                ))
                try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
                let attachment = AirTTYTerminalAttachment(
                    service: client, target: connectionTestTarget, size: connectionTestSize,
                    term: "xterm", requestContext: .init(source: .foreground)
                )
                attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
                let puller = TerminalEventPuller(attachment.events)
                await attachment.start(.new)

                _ = try await puller.next("attached"); _ = try await puller.next("control"); _ = try await puller.next("replayEnd"); _ = try await puller.next("outputSize")
                try await l2Full.wait("L2 full (\(epoch))", timeout: .seconds(5))
                try await l1Full.wait("L1 full (\(epoch))", timeout: .seconds(5))
                XCTAssertEqual(attachment.l2BufferMetrics().bufferedEvents, AirTTYStreamBudget.l2MaxEvents)
                let l1SnapRaw = await attachment.l1BufferMetrics()
                let l1Snap = try XCTUnwrap(l1SnapRaw)
                XCTAssertEqual(l1Snap.bufferedEvents, AirTTYStreamBudget.l1MaxEvents)

                let pty = try await server.request("GET /v1/conn/stream/pty?ticket=\(epoch)", timeout: .seconds(5))
                try await pty.waitForResponseComplete(timeout: .seconds(5))

                // Must NOT deadlock even when both L1 and L2 are 100% full; duplicate call is idempotent.
                if isDetach {
                    try await withAirTTYTestDeadline("detach #1") { await attachment.detach() }
                    try await withAirTTYTestDeadline("detach #2") { await attachment.detach() }
                } else {
                    try await withAirTTYTestDeadline("close #1") { await attachment.close() }
                    try await withAirTTYTestDeadline("close #2") { await attachment.close() }
                }
                let (frameType, framePayload) = try await pty.readFrame(timeout: .seconds(5))
                XCTAssertEqual(frameType, isDetach ? AttachmentWireFixture.detachFrame : AttachmentWireFixture.closeFrame)
                if !isDetach {
                    let closeReq = try AttachmentWireFixture.decodeCloseRequest(framePayload)
                    XCTAssertTrue(AirTTYPTYCloseRequestPayload.isValidRequestID(closeReq.requestID))
                }

                if !isDetach {
                    // Host arbitrates close and terminates the session with exit(0).
                    try await pty.write(try AttachmentWireFixture.exitControlFrame(0))
                }
                let remaining = try await puller.drainAll("drain after \(epoch)")
                let expectedEnded: AirTTYTerminalEvent = isDetach ? .ended(exitCode: nil, error: nil) : .ended(exitCode: 0, error: nil)
                XCTAssertEqual(remaining.last, expectedEnded)
                XCTAssertEqual(remaining.filter { if case .ended = $0 { return true }; return false }.count, 1)
            }
        }
    }

    // Clause 6: Bare EOF without `PTYFrameExit` after `close()` MUST surface an explicit error (never clean exit, never reconnect/recreate).
    func testControllerCloseBareEOFSurfacesExplicitErrorWithoutReconnect() async throws {
        try await withAttachmentServer { server in
            let epoch = "close-bare-eof"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-ceof", ticket: "tceof"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-ceof", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tceof", .upgrade(head, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("control"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tceof", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            try await withAirTTYTestDeadline("host close request") { await attachment.close() }
            let (frameType, payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frameType, AttachmentWireFixture.closeFrame)
            _ = try AttachmentWireFixture.decodeCloseRequest(payload)
            // Bare EOF without PTYFrameExit or closeDenied MUST NOT be interpreted as normal process exit.
            try await pty.sendEOF()

            guard case .ended(nil, let error?) = try await puller.next("explicit error on bare EOF") else {
                return XCTFail("Bare EOF after close must deliver explicit error, not clean exit")
            }
            XCTAssertEqual(error.code, .daemonUnavailable)
            try await puller.expect(nil, "stream finished")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1, "Unrecoverable disconnect after close must not trigger reconnect or recreate")
        }
    }

    // B6.2: When host stops reading and client send buffer fills, `close()` hits bounded deadline and never hangs.
    func testHostArbitratedCloseWhenHostNotReadingCompletesWithoutHanging() async throws {
        struct SendHookTransport: ConnectionTransport {
            let base: any ConnectionTransport
            let onSend: @Sendable (Int) -> Void
            func connect() async throws -> FileDescriptorStream {
                let stream = try await base.connect()
                stream.setBeforeSendHook(onSend)
                return stream
            }
        }
        try await withAttachmentServer { server in
            let epoch = "close-unresponsive"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-hung", ticket: "thung"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-hung", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=thung", .upgrade(head, allowClientDisconnect: true))

            let largeSendEntered = ConnectionScriptGate()
            defer { largeSendEntered.release() }
            let transport = SendHookTransport(base: server) { count in
                if count >= 512 * 1024 { largeSendEntered.release() }
            }
            let client = ConnectionClient(transport: transport)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("control"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=thung", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            // Server never reads from `pty`. Saturate the socket send buffer with a 1 MiB write ahead of `close()`.
            let blockedWrite = Task {
                await attachment.write(Data(repeating: 0x41, count: 1024 * 1024), token: attachment.testToken(1))
            }
            defer { blockedWrite.cancel() }
            try await largeSendEntered.wait("1 MiB send entered socket write", timeout: .seconds(5))

            // `close()` queues behind the blocked send, hits `closeWriteDeadline` (250ms), closes wire, and returns cleanly.
            try await withAirTTYTestDeadline("close with unresponsive host", timeout: .seconds(3), unblock: {
                blockedWrite.cancel(); pty.close()
            }) {
                await attachment.close()
            }
            try await withAirTTYTestDeadline("blocked write unblocked", timeout: .seconds(3), unblock: {
                blockedWrite.cancel(); pty.close()
            }) {
                await blockedWrite.value
            }
            let remaining = try await puller.drainAll("drain after unresponsive close")
            guard case .ended(nil, let closeError?) = remaining.last else {
                return XCTFail("Unresponsive host close must deliver explicit error, got \(String(describing: remaining.last))")
            }
            XCTAssertEqual(closeError.code, .timedOut)
            XCTAssertEqual(remaining.filter { if case .ended = $0 { return true }; return false }.count, 1)
        }
    }

    // #9: REAL consumer `Task.cancel()` (not just `break`) under full L1+L2 unblocks producers and preserves host on `detach()`.
    func testEarlyConsumerTaskCancellationUnderFullQueueUnblocksAndAllowsCleanDetach() async throws {
        try await withAttachmentServer { server in
            let epoch = "early-cancel"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-cancel", ticket: "tcancel"))

            let l2Full = ConnectionScriptGate()
            let l1Full = ConnectionScriptGate()
            let headerRead = ConnectionScriptGate()
            let holdConsumer = ConnectionScriptGate()
            defer { l2Full.release(); l1Full.release(); headerRead.release(); holdConsumer.release() }

            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-cancel", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            var burst = Data()
            for _ in 0..<300 { burst.append(streamFrame(AttachmentWireFixture.dataFrame, Data(repeating: 0x43, count: 64))) }
            await server.enqueue(
                "GET /v1/conn/stream/pty?ticket=tcancel",
                .upgrade(head, steps: [.write(burst)], allowClientDisconnect: true)
            )

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                l1BufferHooks: AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l1Full.release() })
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            await attachment.start(.new)

            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tcancel", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            let consumerTask = Task {
                var count = 0
                for await _ in attachment.events {
                    count += 1
                    if count == 4 {
                        headerRead.release()
                        // Stay suspended inside consumer loop until external Task.cancel() cancels this task!
                        try? await holdConsumer.wait()
                    }
                }
            }
            defer { consumerTask.cancel() }

            try await headerRead.wait("header read", timeout: .seconds(5))
            try await l2Full.wait("L2 full before cancel", timeout: .seconds(5))
            try await l1Full.wait("L1 full before cancel", timeout: .seconds(5))

            // Real Task cancellation while both L1 and L2 are full!
            consumerTask.cancel()
            try await withAirTTYTestDeadline("cancelled consumer exited", timeout: .seconds(5)) {
                await consumerTask.value
            }

            // Explicit detach after real task cancellation sends detach frame (preserves host session) without hanging.
            try await withAirTTYTestDeadline("detach after consumer cancel", timeout: .seconds(5)) {
                await attachment.detach()
            }
            let (frameType, _) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(frameType, AttachmentWireFixture.detachFrame)
        }
    }

    // B7 (Attached phase): Global `upgradeRequired` while PTY read is blocked waiting for data
    // immediately unblocks the attachment, delivers `.ended(nil, upgrade)` ONCE, and does not kill hosted PTY.
    func testRealSocketUpgradeRequiredWhileAttachedUnblocksSilentReadAndEndsOnce() async throws {
        try await withAttachmentServer { server in
            let epoch = "b7-att"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-b7a", ticket: "tb7a"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-b7a", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tb7a", .upgrade(head, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tb7a", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            // Keep PTY wire open & silent; trigger real `upgradeRequired` via SSE reconnect -> incompatible /hello!
            await server.enqueue(scriptHello, try AttachmentWireFixture.incompatibleHelloReply(instance: "v2-daemon"))
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            await server.enqueue(scriptEvents, .stream(epoch: "v2-daemon"))
            sse1.close()

            guard case .ended(nil, let error?) = try await puller.next("ended on attached upgradeRequired") else {
                return XCTFail("Expected .ended(nil, upgradeRequired)")
            }
            XCTAssertEqual(error.code, .upgradeRequired)
            try await puller.expect(nil, "single terminal event")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1)
            // Client must have aborted local wire without sending PTYFrameClose (server sees EOF, not closeFrame).
            do {
                _ = try await pty.readFrame(timeout: .seconds(2))
                XCTFail("Client must not send PTYFrameClose on local upgradeRequired")
            } catch ConnectionTestFailure.unexpectedEOF {
                // Expected: local wire closed cleanly without terminating hosted PTY.
            }
        }
    }

    // B7 (Waiting phase): Global `upgradeRequired` while waiting for daemon recovery ends ONCE without second open.
    func testRealSocketUpgradeRequiredWhileWaitingEndsOnceWithoutSecondOpen() async throws {
        try await withAttachmentServer { server in
            let epoch = "b7-wait"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-b7w", ticket: "tb7w"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-b7w", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tb7w", .upgrade(head, steps: [.close]))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            try await puller.expect(.daemonRestarting, "entered waiting phase")

            await server.enqueue(scriptHello, try AttachmentWireFixture.incompatibleHelloReply(instance: "v2-wait"))
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            await server.enqueue(scriptEvents, .stream(epoch: "v2-wait"))
            sse1.close()

            guard case .ended(nil, let error?) = try await puller.next("ended on waiting upgradeRequired") else {
                return XCTFail("Expected .ended(nil, upgradeRequired)")
            }
            XCTAssertEqual(error.code, .upgradeRequired)
            try await puller.expect(nil, "single terminal event")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1)
        }
    }

    // B7 (Manual reconnectNow): `reconnectNow()` receiving `upgradeRequired` terminates ONCE (never `.reconnectFailed`).
    func testRealSocketManualReconnectNowUpgradeRequiredEndsOnceWithoutReconnectFailed() async throws {
        try await withAttachmentServer { server in
            let epoch = "b7-recon"
            let upgrade = AirTTYConnError(
                code: .upgradeRequired, message: "Daemon requires upgrade", retryable: false, stage: .channel,
                upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "2.0")
            )
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-b7r", ticket: "tb7r"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-b7r", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tb7r", .upgrade(head, allowClientDisconnect: true))
            await server.enqueue("POST /v1/conn/sessions/s-b7r/reconnect", try AttachmentWireFixture.errorReply(status: "412 Precondition Failed", error: upgrade))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: connectionTestSize, term: "xterm", requestContext: .init(source: .foreground))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            await attachment.reconnectNow()

            try await puller.expect(.ended(exitCode: nil, error: upgrade), "ended directly without reconnectFailed")
            try await puller.expect(nil, "single terminal event")
        }
    }
}
