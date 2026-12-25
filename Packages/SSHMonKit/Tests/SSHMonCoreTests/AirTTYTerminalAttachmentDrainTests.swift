import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Deterministic Clause 8 terminal-state & drain tests over real sockets (`socketpair`):
/// L1+L2 full `upgradeRequired` drain preserving original error & suppressing ACKs,
/// cross-layer in-flight event (dequeued from L1, blocked committing to L2) draining intact,
/// must-deliver feedback draining before `.ended`, explicit consumer cancellation unblocking
/// without hang, `.opening` `upgradeRequired` unblock, and unified close-failure drain entry.
final class AirTTYTerminalAttachmentDrainTests: XCTestCase {
    // Clause 8: `upgradeRequired` while BOTH L1 (256) and L2 (16) are full drains every accepted event
    // in exact order, sends ZERO ACKs during drain, and delivers single `.ended(nil, upgradeRequired)`.
    func testUpgradeRequiredWhileL1AndL2FullDrainsAllAcceptedEventsInOrderWithoutAckAndPreservesError() async throws {
        try await withAttachmentServer { server in
            let epoch = "drain-full"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-dfull", ticket: "tdfull"))

            let l2Full = ConnectionScriptGate()
            let l1Full = ConnectionScriptGate()
            defer { l2Full.release(); l1Full.release() }
            let readStarts = AirTTYTestCounter()
            let readCompletes = AirTTYTestCounter()

            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-dfull", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)

            // 300 frames: frames 0..<30 in gen 1, then shellReplaced(2) + outputGeneration(2), then 30..<300 in gen 2.
            var burst = Data()
            var expectedChunks: [(bytes: Data, gen: UInt64)] = []
            for i in 0..<30 {
                let payload = Data(String(format: "G1-%04d!", i).utf8)
                expectedChunks.append((payload, 1))
                burst.append(streamFrame(AttachmentWireFixture.dataFrame, payload))
            }
            burst.append(try AttachmentWireFixture.shellReplacedFrame(2))
            burst.append(try AttachmentWireFixture.outputGenerationFrame(2, atOffset: UInt64(30 * 8)))
            for i in 30..<300 {
                let payload = Data(String(format: "G2-%04d!", i).utf8)
                expectedChunks.append((payload, 2))
                burst.append(streamFrame(AttachmentWireFixture.dataFrame, payload))
            }
            let sendBurst = burst
            await server.enqueue(
                "GET /v1/conn/stream/pty?ticket=tdfull",
                .upgrade(head, steps: [.write(sendBurst)], allowClientDisconnect: true)
            )

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                l1BufferHooks: AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l1Full.release() }),
                onReadStart: { _ in readStarts.increment() },
                onReadComplete: { _ in readCompletes.increment() }
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd"); _ = try await puller.next("outputSize")
            try await l2Full.wait("L2 full before upgradeRequired", timeout: .seconds(5))
            try await l1Full.wait("L1 full before upgradeRequired", timeout: .seconds(5))

            let l2Paused = attachment.l2BufferMetrics()
            let l1PausedRaw = await attachment.l1BufferMetrics()
            let l1Paused = try XCTUnwrap(l1PausedRaw)
            XCTAssertEqual(l2Paused.bufferedEvents, AirTTYStreamBudget.l2MaxEvents)
            XCTAssertEqual(l1Paused.bufferedEvents, AirTTYStreamBudget.l1MaxEvents)
            let acceptedCount = l1Paused.enqueueCount - 1 // 16 in L2 + 256 in L1 = 272 (excl. already-pulled outputSize; incl. shellReplaced(2) at index 30!)
            XCTAssertEqual(acceptedCount, AirTTYStreamBudget.l2MaxEvents + AirTTYStreamBudget.l1MaxEvents)

            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tdfull", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            // Trigger REAL `upgradeRequired` via SSE reconnect -> incompatible /hello while BOTH L1 & L2 are full!
            await server.enqueue(scriptHello, try AttachmentWireFixture.incompatibleHelloReply(instance: "v2-drain"))
            await server.enqueue(scriptEvents, .stream(epoch: "v2-drain"))
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()

            // Deterministically prove `stopReadingForDrain()` closed the PTY wire WITHOUT sending close/ACK BEFORE drain!
            do {
                _ = try await pty.readFrame(timeout: .seconds(5))
                XCTFail("Client must not send close or ackShellGeneration during upgradeRequired drain")
            } catch ConnectionTestFailure.unexpectedEOF {
                // Expected: local wire closed cleanly to stop new reads while preserving L1.
            }

            // Now consumer drains: ALL 272 accepted events (271 outputs + 1 shellReplaced(2)) must arrive in exact order!
            let drained = try await puller.drainAll("drain full L1+L2 after upgradeRequired")
            var outputIdx = 0
            var expectedOffset: UInt64 = 0
            var sawShellReplaced = false
            var endedEvents: [(Int32?, AirTTYConnError?)] = []
            for event in drained {
                switch event {
                case .output(let seg):
                    XCTAssertTrue(endedEvents.isEmpty, "Zero events allowed after .ended")
                    let expected = expectedChunks[outputIdx]
                    XCTAssertEqual(seg.bytes, expected.bytes, "Output #\(outputIdx) out of order or corrupted")
                    XCTAssertEqual(seg.shellGeneration, expected.gen)
                    XCTAssertEqual(seg.offsets, expectedOffset..<(expectedOffset + UInt64(expected.bytes.count)))
                    expectedOffset = seg.offsets.upperBound
                    outputIdx += 1
                case .shellReplaced(let gen):
                    XCTAssertEqual(gen, 2); XCTAssertEqual(outputIdx, 30); sawShellReplaced = true
                case .ended(let code, let error):
                    endedEvents.append((code, error))
                default:
                    XCTFail("Unexpected event during drain: \(event)")
                }
            }
            XCTAssertTrue(sawShellReplaced, "shellReplaced(2) accepted into L1 must drain in exact position")
            XCTAssertEqual(outputIdx, acceptedCount - 1, "Every accepted output in L2+L1 must drain intact")
            XCTAssertEqual(endedEvents.count, 1, "Exactly one terminal .ended required")
            XCTAssertNil(endedEvents.first?.0)
            XCTAssertEqual(endedEvents.first?.1?.code, .upgradeRequired, "Original upgradeRequired must not be overwritten by EOF/cancel")
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1, "No reconnect/reopen allowed during drain")
        }
    }

    // Clause 8: Event already dequeued from L1 and blocked committing to L2 (cross-layer in-flight!)
    // MUST drain intact in exact order before `.ended(nil, upgradeRequired)`.
    func testCrossLayerInFlightEventBlockedCommittingToL2DrainsIntactBeforeUpgradeEnded() async throws {
        try await withAttachmentServer { server in
            let epoch = "drain-inflight"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-inf", ticket: "tinf"))

            let inFlightBlocked = ConnectionScriptGate()
            let l1LoadedAll14 = ConnectionScriptGate()
            defer { inFlightBlocked.release(); l1LoadedAll14.release() }

            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-inf", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)

            // 7 x 32 KiB (224 KiB fills L2 leaving 32 KiB so slot #8 reservation succeeds)
            // + 1 x 64 KiB (chunk #8: dequeued from L1, BLOCKS inside L2.commit with reservedBytes == 64 KiB!)
            // + 6 x 32 KiB (chunks #9..#14 buffered in L1).
            let k32 = 32 * 1024; let k64 = 64 * 1024
            var chunks: [Data] = []
            for i in 0..<7 { chunks.append(Data(repeating: UInt8(0x30 + i), count: k32)) }
            chunks.append(Data(repeating: 0xAA, count: k64))
            for i in 0..<6 { chunks.append(Data(repeating: UInt8(0x61 + i), count: k32)) }
            var wire = Data()
            for chunk in chunks { wire.append(streamFrame(AttachmentWireFixture.dataFrame, chunk)) }
            let sendWire = wire
            await server.enqueue(
                "GET /v1/conn/stream/pty?ticket=tinf",
                .upgrade(head, steps: [.write(sendWire)], allowClientDisconnect: true)
            )

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(l1BufferHooks: AirTTYStreamBufferHooks(
                onEnqueue: { m in if m.enqueueCount >= 15 { l1LoadedAll14.release() } }
            )))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { m in
                if m.bufferedBytes == 7 * k32 && m.reservedBytes == k64 { inFlightBlocked.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd"); _ = try await puller.next("outputSize")
            try await l1LoadedAll14.wait("L1 accepted all 14 chunks", timeout: .seconds(5))
            try await inFlightBlocked.wait("Chunk #8 (64 KiB) dequeued from L1 & blocked in L2.commit", timeout: .seconds(5))

            // Mathematically confirm chunk #8 is cross-layer in-flight (left L1, not yet buffered in L2)!
            let l2Snap = attachment.l2BufferMetrics()
            let l1SnapRaw = await attachment.l1BufferMetrics()
            let l1Snap = try XCTUnwrap(l1SnapRaw)
            XCTAssertEqual(l2Snap.bufferedEvents, 7)
            XCTAssertEqual(l2Snap.bufferedBytes, 7 * k32)
            XCTAssertEqual(l2Snap.reservedBytes, k64)
            XCTAssertEqual(l1Snap.dequeueCount, 9, "outputSize + Chunk #8 must already be dequeued from L1")
            XCTAssertEqual(l1Snap.bufferedEvents, 6, "Chunks #9..#14 must remain buffered in L1")

            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tinf", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            await server.enqueue(scriptHello, try AttachmentWireFixture.incompatibleHelloReply(instance: "v2-inf"))
            await server.enqueue(scriptEvents, .stream(epoch: "v2-inf"))
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()

            do {
                _ = try await pty.readFrame(timeout: .seconds(5))
                XCTFail("Expected EOF on wire close for upgradeRequired")
            } catch ConnectionTestFailure.unexpectedEOF {}

            // Drain and assert ALL 14 chunks (L2 0..<7 + in-flight #8 + L1 9..<14) arrive intact before upgradeRequired!
            let drained = try await puller.drainAll("drain cross-layer in-flight + L1")
            var received = Data()
            var expectedOffset: UInt64 = 0
            var endedError: AirTTYConnError?
            var endedCount = 0
            for event in drained {
                switch event {
                case .output(let seg):
                    XCTAssertEqual(endedCount, 0)
                    XCTAssertEqual(seg.offsets, expectedOffset..<(expectedOffset + UInt64(seg.bytes.count)))
                    expectedOffset = seg.offsets.upperBound
                    received.append(seg.bytes)
                case .ended(let code, let error):
                    XCTAssertNil(code); endedError = error; endedCount += 1
                default:
                    XCTFail("Unexpected event: \(event)")
                }
            }
            let expectedAll = chunks.reduce(into: Data()) { $0.append($1) }
            XCTAssertEqual(received, expectedAll, "Cross-layer in-flight chunk #8 and all L1 chunks must drain intact")
            XCTAssertEqual(endedCount, 1)
            XCTAssertEqual(endedError?.code, .upgradeRequired)
        }
    }

    // Clause 8: Must-deliver feedback drains before `.ended`, and new writes during drain are rejected.
    func testMustDeliverFeedbackDrainsBeforeEndedAndRejectsNewInputsDuringDrain() async throws {
        try await withAttachmentServer { server in
            let epoch = "drain-fb"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-fb", ticket: "tfb"))

            let l2Full = ConnectionScriptGate()
            let feedbackWaiting = ConnectionScriptGate()
            defer { l2Full.release(); feedbackWaiting.release() }

            // Attach as exclusive observer so write emits must-deliver local `.controlDenied(kind: .write)` feedback!
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-fb", replayFrom: 0, replayUntil: 0, role: "observer", writeMode: "exclusive", controllerDeviceName: "Other"
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            var fill = Data()
            for i in 0..<16 { fill.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(65 + i)]))) }
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tfb", .upgrade(head + fill, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { m in
                if m.bufferedEvents == 16 && m.waitingProducers >= 1 { l2Full.release() }
                if m.bufferedEvents == 16 && m.waitingProducers >= 2 { feedbackWaiting.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd"); _ = try await puller.next("outputSize")
            try await l2Full.wait("L2 full with 16 outputs", timeout: .seconds(5))

            // Queue must-deliver feedback while L2 is full!
            await attachment.write(Data("denied".utf8), token: attachment.testToken(1))
            try await feedbackWaiting.wait("must-deliver feedback parked behind full L2", timeout: .seconds(5))

            // Trigger unified close-failure termination entry (also tests Group B Step 3 entry point!).
            let closeErr = AirTTYConnError(code: .timedOut, message: "Close timed out", retryable: false, stage: .channel)
            await attachment.beginDrainTermination(exitCode: nil, error: closeErr)
            // Secondary error must NEVER overwrite original terminal error!
            await attachment.beginDrainTermination(exitCode: nil, error: AirTTYConnError(code: .daemonUnavailable, message: "EOF", stage: .channel))
            // New write during `.draining` must be ignored (no new feedback).
            await attachment.write(Data("ignored-during-drain".utf8), token: attachment.testToken(1))

            let drained = try await puller.drainAll("drain outputs + feedback + close failure")
            let outputCount = drained.filter { if case .output = $0 { return true }; return false }.count
            let deniedCount = drained.filter { if case .controlDenied(_, .write) = $0 { return true }; return false }.count
            XCTAssertEqual(outputCount, 16)
            XCTAssertEqual(deniedCount, 1, "Must-deliver feedback before drain must arrive once; writes during drain ignored")
            XCTAssertEqual(drained.last, .ended(exitCode: nil, error: closeErr))
        }
    }

    // Clause 8: Explicit consumer cancellation during active `.draining` unblocks L1+L2 immediately without hang.
    func testExplicitConsumerCancellationDuringFullDrainUnblocksImmediately() async throws {
        try await withAttachmentServer { server in
            let epoch = "drain-cancel"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-dcan", ticket: "tdcan"))

            let l2Full = ConnectionScriptGate()
            let l1Full = ConnectionScriptGate()
            let l2Unblocked = ConnectionScriptGate()
            let l1Aborted = ConnectionScriptGate(), suffixCancelled = ConnectionScriptGate()
            let headerRead = ConnectionScriptGate()
            let holdConsumer = ConnectionScriptGate()
            defer {
                l2Full.release(); l1Full.release(); l2Unblocked.release()
                l1Aborted.release(); headerRead.release(); holdConsumer.release()
            }

            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-dcan", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            // Fill L2 (16 x 16 KiB = 256 KiB) + L1 (15 x 64 KiB = 960 KiB) + 128 KiB frame (splits into 2 x 64 KiB:
            // segment 1 fills L1 to 1 MiB, segment 2 parks in L1 `commitFrame` EnqueueWaiter with `reservedBytes == 64 KiB`!).
            // Upgrade cancels the suffix. Only consumer abandonment may discard the admitted prefix.
            var burst = Data()
            for _ in 0..<16 { burst.append(streamFrame(AttachmentWireFixture.dataFrame, Data(repeating: 0x42, count: 16 * 1024))) }
            burst.append(streamFrame(AttachmentWireFixture.dataFrame, Data(repeating: 0x43, count: 15 * 64 * 1024)))
            burst.append(streamFrame(AttachmentWireFixture.dataFrame, Data(repeating: 0x44, count: 128 * 1024)))
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tdcan", .upgrade(head, steps: [.write(burst)], allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(l1BufferHooks: AirTTYStreamBufferHooks(
                onCapacityWaitEnter: { m in if m.bufferedBytes == AirTTYStreamBudget.l1MaxBytes && m.reservedBytes > 0 { l1Full.release() } },
                onCapacityWaitExit: { m in
                    if m.waitingProducers == 0 && m.bufferedBytes == AirTTYStreamBudget.l1MaxBytes && m.reservedBytes == 0 {
                        suffixCancelled.release()
                    }
                },
                onAbort: { m in if m.waitingProducers == 0 && m.bufferedEvents == 0 { l1Aborted.release() } }
            )))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(
                onCapacityWaitEnter: { _ in l2Full.release() },
                onCapacityWaitExit: { m in if m.waitingProducers == 0 && m.bufferedEvents == 0 { l2Unblocked.release() } }
            ))
            await attachment.start(.new)

            let consumerTask = Task {
                var count = 0
                for await _ in attachment.events {
                    count += 1
                    if count == 4 {
                        headerRead.release()
                        try? await holdConsumer.wait("hold consumer", timeout: .seconds(5))
                    }
                }
            }
            defer { consumerTask.cancel() }

            try await headerRead.wait("header read", timeout: .seconds(5))
            try await l2Full.wait("L2 full", timeout: .seconds(5))
            try await l1Full.wait("L1 full with commitFrame EnqueueWaiter", timeout: .seconds(5))

            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tdcan", timeout: .seconds(5))
            try await pty.waitForResponseComplete(timeout: .seconds(5))

            // Enter `.draining` via real `upgradeRequired` while consumer is paused!
            await server.enqueue(scriptHello, try AttachmentWireFixture.incompatibleHelloReply(instance: "v2-dcan"))
            await server.enqueue(scriptEvents, .stream(epoch: "v2-dcan"))
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()
            do { _ = try await pty.readFrame(timeout: .seconds(5)); XCTFail("Expected wire EOF") } catch ConnectionTestFailure.unexpectedEOF {}

            try await suffixCancelled.wait("upgrade cancels the partial frame but preserves admitted L1")
            // Explicitly abandon consumption during drain: consumer cancel ALONE must abort BOTH L2 AND L1 BEFORE `detach()`!
            consumerTask.cancel()
            try await withAirTTYTestDeadline("cancelled consumer exited during drain") { await consumerTask.value }
            try await l2Unblocked.wait("L2 aborted & waiters unblocked by consumer cancel alone", timeout: .seconds(5))
            try await l1Aborted.wait("L1 admitted prefix discarded by consumer cancel alone", timeout: .seconds(5))
            XCTAssertEqual(attachment.l2BufferMetrics().waitingProducers, 0)
            XCTAssertEqual(attachment.l2BufferMetrics().bufferedEvents, 0)
            let l1AfterCancel = await attachment.l1BufferMetrics()
            XCTAssertEqual(l1AfterCancel?.waitingProducers, 0)
            XCTAssertEqual(l1AfterCancel?.bufferedEvents, 0)
            try await withAirTTYTestDeadline("detach after consumer cancel during drain") { await attachment.detach() }
        }
    }

    // Clause 8: `upgradeRequired` during `.opening` immediately cancels blocked open & emits single `.ended(nil, upgradeRequired)`.
    func testUpgradeRequiredDuringOpeningUnblocksPendingOpenAndEndsOnce() async throws {
        try await withAttachmentServer { server in
            let epoch = "drain-open"
            let ticketEntered = ConnectionScriptGate()
            let holdTicket = ConnectionScriptGate()
            defer { ticketEntered.release(); holdTicket.release() }

            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            let reply = try AttachmentWireFixture.ticketReply(sessionID: "s-dopen", ticket: "tdopen")
            await server.enqueue(scriptTicket, ConnectionScriptReply(
                wireData: reply.wireData,
                beforeResponse: [.run { _, _ in
                    ticketEntered.release()
                    try? await holdTicket.wait("hold ticket in opening", timeout: .seconds(5))
                }],
                allowClientDisconnect: true
            ))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            try await ticketEntered.wait("open entered ticket HTTP request", timeout: .seconds(5))

            // Trigger `upgradeRequired` while `open()` is blocked waiting for ticket response!
            await server.enqueue(scriptHello, try AttachmentWireFixture.incompatibleHelloReply(instance: "v2-open"))
            await server.enqueue(scriptEvents, .stream(epoch: "v2-open"))
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse1.close()

            // Must terminate immediately WITHOUT releasing `holdTicket`!
            guard case .ended(nil, let error?) = try await puller.next("ended on opening upgradeRequired") else {
                return XCTFail("Expected .ended(nil, upgradeRequired) during opening")
            }
            XCTAssertEqual(error.code, .upgradeRequired)
            try await puller.expect(nil, "single terminal event")
            holdTicket.release()
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 1)
        }
    }

    func testConsumerCloseDuringFullDrainReturnsBeforeNextRead() async throws {
        try await withAttachmentServer { server in
            let epoch = "close-draining"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: epoch, ticket: epoch))
            var head = try AttachmentWireFixture.sessionFrame() + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            for i in 0..<17 { head += streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(i)])) }
            await server.enqueue("GET /v1/conn/stream/pty?ticket=close-draining", .upgrade(head, allowClientDisconnect: true))
            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let full = ConnectionScriptGate()
            attachment.setL2BufferHooks(.init(onCapacityWaitEnter: {
                // All four headers (incl. outputSize) have left L2 and all sixteen slots now hold output.
                if $0.enqueueCount == 20 && $0.bufferedEvents == 16 { full.release() }
            }))
            let l2 = await attachment.buffer
            let upgrade = AirTTYConnError(
                code: .upgradeRequired, message: "Upgrade", retryable: false, stage: .channel,
                upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "2.0")
            )
            await attachment.start(.new)
            try await withAirTTYTestDeadline("consumer close during drain", unblock: { l2.abort() }) {
                var iterator = attachment.events.makeAsyncIterator()
                for _ in 0..<4 { _ = await iterator.next() }
                try await full.wait("full while processing replay end")
                await attachment.beginDrainTermination(exitCode: nil, error: upgrade)
                await attachment.close()
                XCTAssertEqual(attachment.l2BufferMetrics().bufferedEvents, 16)
                var tail: [AirTTYTerminalEvent] = []
                while let event = await iterator.next() { tail.append(event) }
                XCTAssertEqual(tail.count, 18)
                XCTAssertEqual(tail.last, .ended(exitCode: nil, error: upgrade))
            }
        }
    }
}
