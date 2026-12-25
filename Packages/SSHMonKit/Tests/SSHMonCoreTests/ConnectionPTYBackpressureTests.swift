import Foundation
import os
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Real-socket (`socketpair`) backpressure tests driving `ConnectionClient -> AirTTYClientPTY -> AirTTYTerminalAttachment`.
/// Uses deterministic buffer/read hooks and `ConnectionScriptGate` barriers (zero sleeps/polling/`Task.yield` loops).
final class ConnectionPTYBackpressureTests: XCTestCase {
    // Test #8a: Tiny 1-byte events hit L2 event cap (16) and L1 event cap (256), halting new socket reads.
    func testTinyEventsEnforceL2AndL1EventCapsAndPauseSocketReads() async throws {
        try await withAttachmentServer { server in
            let totalFrames = 320
            let epoch = "bp-tiny"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-tiny", ticket: "ttiny"))

            let l2Full = ConnectionScriptGate()
            let l1Full = ConnectionScriptGate()
            let releaseTail = ConnectionScriptGate()
            defer { l2Full.release(); l1Full.release(); releaseTail.release() }
            let readStarts = AirTTYTestCounter()
            let readCompletes = AirTTYTestCounter()

            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-tiny", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)

            var expectedBytes = Data(capacity: totalFrames)
            var initialBatch = Data()
            for i in 0..<totalFrames {
                let byte = UInt8((i % 94) + 33)
                expectedBytes.append(byte)
                initialBatch.append(streamFrame(AttachmentWireFixture.dataFrame, Data([byte])))
            }
            let steps: [ConnectionScriptStep] = [
                .write(initialBatch), .wait(releaseTail), .write(try AttachmentWireFixture.exitControlFrame(0))
            ]
            await server.enqueue("GET /v1/conn/stream/pty?ticket=ttiny", .upgrade(head, steps: steps))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                l1BufferHooks: AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l1Full.release() }),
                onReadStart: { _ in readStarts.increment() },
                onReadComplete: { _ in readCompletes.increment() }
            ))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached")
            _ = try await puller.next("control")
            _ = try await puller.next("replayEnd")
            _ = try await puller.next("outputSize")

            try await l2Full.wait("L2 full barrier", timeout: .seconds(5))
            try await l1Full.wait("L1 full barrier", timeout: .seconds(5))

            let l2Paused = attachment.l2BufferMetrics()
            let l1PausedRaw = await attachment.l1BufferMetrics()
            let l1Paused = try XCTUnwrap(l1PausedRaw)
            XCTAssertEqual(l2Paused.bufferedEvents, AirTTYStreamBudget.l2MaxEvents)
            XCTAssertEqual(l1Paused.bufferedEvents, AirTTYStreamBudget.l1MaxEvents)
            XCTAssertEqual(readStarts.value, readCompletes.value, "L1 full must stop issuing new socket reads")
            XCTAssertLessThan(readStarts.value, totalFrames + 2)

            releaseTail.release()
            let rest = try await puller.drainAll("drain tiny events")
            var actualBytes = Data()
            var expectedOffset: UInt64 = 0
            var sawEnded = false
            for event in rest {
                switch event {
                case .output(let seg):
                    XCTAssertEqual(seg.kind, .live)
                    XCTAssertEqual(seg.shellGeneration, 1)
                    XCTAssertEqual(seg.offsets, expectedOffset..<(expectedOffset + UInt64(seg.bytes.count)))
                    expectedOffset = seg.offsets.upperBound
                    actualBytes.append(seg.bytes)
                case .ended(let code, let error):
                    XCTAssertFalse(sawEnded); XCTAssertEqual(code, 0); XCTAssertNil(error); sawEnded = true
                default: XCTFail("Unexpected event: \(event)")
                }
            }
            XCTAssertTrue(sawEnded); XCTAssertEqual(actualBytes, expectedBytes); XCTAssertEqual(expectedOffset, UInt64(totalFrames))

            let l2Final = attachment.l2BufferMetrics()
            let l1FinalRaw = await attachment.l1BufferMetrics()
            let l1Final = try XCTUnwrap(l1FinalRaw)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedEvents, AirTTYStreamBudget.l2MaxEvents)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedBytes, AirTTYStreamBudget.l2MaxBytes)
            XCTAssertLessThanOrEqual(l1Final.peakBufferedEvents, AirTTYStreamBudget.l1MaxEvents)
            XCTAssertLessThanOrEqual(l1Final.peakBufferedBytes, AirTTYStreamBudget.l1MaxBytes)
            print("[bp-evidence:tiny] L1 peakEvents=\(l1Final.peakBufferedEvents) peakBytes=\(l1Final.peakBufferedBytes) peakInFlight=\(l1Final.peakInFlightBytes) | L2 peakEvents=\(l2Final.peakBufferedEvents) peakBytes=\(l2Final.peakBufferedBytes) peakInFlight=\(l2Final.peakInFlightBytes)")
        }
    }

    // Test #8b: 32 KiB typical frames enforce STRICT L2 (256 KiB) & L1 (1 MiB) buffered budgets and pause reads.
    func testTypical32KiBFramesEnforceL2AndL1ByteBudgets() async throws {
        try await withAttachmentServer { server in
            let chunkSize = 32 * 1024
            let frameCount = 48
            let epoch = "bp-32k"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-32k", ticket: "t32k"))

            let l2Full = ConnectionScriptGate()
            let l1Full = ConnectionScriptGate()
            let writerFinished = ConnectionScriptGate()
            defer { l2Full.release(); l1Full.release(); writerFinished.release() }
            let readStarts = AirTTYTestCounter()
            let readCompletes = AirTTYTestCounter()

            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-32k", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)

            var expectedBytes = Data(capacity: chunkSize * frameCount)
            var payloadFrames: [Data] = []
            for i in 0..<frameCount {
                let chunk = Data(repeating: UInt8(i & 0xFF), count: chunkSize)
                expectedBytes.append(chunk)
                payloadFrames.append(streamFrame(AttachmentWireFixture.dataFrame, chunk))
            }
            let framesToSend = payloadFrames
            let steps: [ConnectionScriptStep] = [
                .run { _, writer in
                    for frame in framesToSend { try await writer.write(frame) }
                    try await writer.write(try AttachmentWireFixture.exitControlFrame(0))
                    writerFinished.release()
                }
            ]
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t32k", .upgrade(head, steps: steps))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                l1BufferHooks: AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l1Full.release() }),
                onReadStart: { _ in readStarts.increment() },
                onReadComplete: { _ in readCompletes.increment() }
            ))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached")
            _ = try await puller.next("control")
            _ = try await puller.next("replayEnd")
            _ = try await puller.next("outputSize")

            try await l2Full.wait("L2 256 KiB full", timeout: .seconds(5))
            try await l1Full.wait("L1 1 MiB full", timeout: .seconds(5))

            let l2Paused = attachment.l2BufferMetrics()
            let l1PausedRaw = await attachment.l1BufferMetrics()
            let l1Paused = try XCTUnwrap(l1PausedRaw)
            XCTAssertEqual(l2Paused.bufferedBytes, AirTTYStreamBudget.l2MaxBytes)
            XCTAssertEqual(l2Paused.bufferedEvents, 8)
            XCTAssertEqual(l1Paused.bufferedBytes, AirTTYStreamBudget.l1MaxBytes)
            XCTAssertEqual(l1Paused.bufferedEvents, 32)
            XCTAssertEqual(readStarts.value, readCompletes.value)
            XCTAssertLessThan(readStarts.value, frameCount + 2)

            let events = try await puller.drainAll("drain 32 KiB stream")
            try await writerFinished.wait("writer done", timeout: .seconds(5))
            var actual = Data(capacity: expectedBytes.count)
            var offset: UInt64 = 0
            for event in events {
                switch event {
                case .output(let seg):
                    XCTAssertLessThanOrEqual(seg.bytes.count, AirTTYStreamBudget.maxOutputSegmentBytes)
                    XCTAssertEqual(seg.offsets, offset..<(offset + UInt64(seg.bytes.count)))
                    offset = seg.offsets.upperBound; actual.append(seg.bytes)
                case .ended(let code, let error): XCTAssertEqual(code, 0); XCTAssertNil(error)
                default: XCTFail("Unexpected event: \(event)")
                }
            }
            XCTAssertEqual(actual, expectedBytes)
            let l2Final = attachment.l2BufferMetrics()
            let l1FinalRaw = await attachment.l1BufferMetrics()
            let l1Final = try XCTUnwrap(l1FinalRaw)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedEvents, AirTTYStreamBudget.l2MaxEvents)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedBytes, AirTTYStreamBudget.l2MaxBytes)
            XCTAssertLessThanOrEqual(l2Final.peakInFlightBytes, AirTTYStreamBudget.l2MaxBytes + AirTTYStreamBudget.maxOutputSegmentBytes)
            XCTAssertLessThanOrEqual(l1Final.peakBufferedEvents, AirTTYStreamBudget.l1MaxEvents)
            XCTAssertLessThanOrEqual(l1Final.peakBufferedBytes, AirTTYStreamBudget.l1MaxBytes)
            XCTAssertLessThanOrEqual(l1Final.peakInFlightBytes, AirTTYStreamBudget.l1MaxBytes + AirTTYStreamFrame.maxBytes)
            print("[bp-evidence:32k] L1 peakEvents=\(l1Final.peakBufferedEvents) peakBytes=\(l1Final.peakBufferedBytes) peakInFlight=\(l1Final.peakInFlightBytes) | L2 peakEvents=\(l2Final.peakBufferedEvents) peakBytes=\(l2Final.peakBufferedBytes) peakInFlight=\(l2Final.peakInFlightBytes)")
        }
    }

    // Test #8c: 1 MiB max frame + replay-boundary straddle enforces STRICT buffered <= maxBytes with separate in-flight.
    func testMax1MiBFrameAndReplayBoundaryStraddleUnderBackpressure() async throws {
        try await withAttachmentServer { server in
            let epoch = "bp-1m"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-1m", ticket: "t1m"))

            let maxFrameSize = AirTTYStreamFrame.maxBytes
            let replayUntil: UInt64 = 150_000
            var bigPayload = Data(count: maxFrameSize)
            bigPayload.withUnsafeMutableBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self)
                for i in 0..<maxFrameSize { ptr[i] = UInt8((i &* 31 &+ 7) & 0xFF) }
            }
            let tailPayload = Data(repeating: 0x54, count: 512 * 1024)
            let l2Full = ConnectionScriptGate()
            let l1Full = ConnectionScriptGate()
            defer { l2Full.release(); l1Full.release() }
            let readStarts = AirTTYTestCounter()
            let readCompletes = AirTTYTestCounter()

            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-1m", resumed: true, replayFrom: 0, replayUntil: replayUntil
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(3, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            let sendBig = bigPayload
            let sendTail = tailPayload
            let steps: [ConnectionScriptStep] = [
                .run { _, writer in
                    try await writer.write(streamFrame(AttachmentWireFixture.dataFrame, sendBig))
                    try await writer.write(streamFrame(AttachmentWireFixture.dataFrame, sendTail))
                    try await writer.write(try AttachmentWireFixture.exitControlFrame(0))
                }
            ]
            await server.enqueue("GET /v1/conn/stream/pty?ticket=t1m", .upgrade(head, steps: steps))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                l1BufferHooks: AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l1Full.release() }),
                onReadStart: { _ in readStarts.increment() },
                onReadComplete: { _ in readCompletes.increment() }
            ))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.restore(.init(ptySessionID: "pty-1m", resumeOffset: 0)))

            _ = try await puller.next("attached")
            _ = try await puller.next("control")
            _ = try await puller.next("outputSize")
            try await l2Full.wait("L2 full on 1 MiB frame", timeout: .seconds(5))
            try await l1Full.wait("L1 full on 1 MiB frame", timeout: .seconds(5))
            // L1 paused inside commitFrame for frame 2 (or reserveCapacity after it): exit frame (5th read) not started.
            XCTAssertEqual(readStarts.value, readCompletes.value)
            XCTAssertLessThan(readStarts.value, 5)

            let rest = try await puller.drainAll("drain 1 MiB + tail")
            var replayBytes = Data(); var liveBytes = Data()
            var sawReplayEndedAt: UInt64?; var cursor: UInt64 = 0
            for event in rest {
                switch event {
                case .output(let seg):
                    XCTAssertLessThanOrEqual(seg.bytes.count, AirTTYStreamBudget.maxOutputSegmentBytes)
                    XCTAssertEqual(seg.shellGeneration, 3)
                    XCTAssertEqual(seg.offsets, cursor..<(cursor + UInt64(seg.bytes.count)))
                    cursor = seg.offsets.upperBound
                    if seg.kind == .replay {
                        XCTAssertNil(sawReplayEndedAt); replayBytes.append(seg.bytes)
                    } else {
                        XCTAssertEqual(seg.kind, .live); XCTAssertEqual(sawReplayEndedAt, replayUntil); liveBytes.append(seg.bytes)
                    }
                case .replayEnded(let at): XCTAssertNil(sawReplayEndedAt); sawReplayEndedAt = at
                case .ended(let code, let error): XCTAssertEqual(code, 0); XCTAssertNil(error)
                default: XCTFail("Unexpected event: \(event)")
                }
            }
            XCTAssertEqual(sawReplayEndedAt, replayUntil)
            XCTAssertEqual(replayBytes, bigPayload.prefix(Int(replayUntil)))
            XCTAssertEqual(liveBytes, bigPayload.dropFirst(Int(replayUntil)) + tailPayload)
            XCTAssertEqual(cursor, UInt64(maxFrameSize + tailPayload.count))
            let l2Final = attachment.l2BufferMetrics()
            let l1FinalRaw = await attachment.l1BufferMetrics()
            let l1Final = try XCTUnwrap(l1FinalRaw)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedEvents, AirTTYStreamBudget.l2MaxEvents)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedBytes, AirTTYStreamBudget.l2MaxBytes)
            XCTAssertLessThanOrEqual(l2Final.peakInFlightBytes, AirTTYStreamBudget.l2MaxBytes + AirTTYStreamBudget.maxOutputSegmentBytes)
            XCTAssertLessThanOrEqual(l1Final.peakBufferedEvents, AirTTYStreamBudget.l1MaxEvents)
            XCTAssertLessThanOrEqual(l1Final.peakBufferedBytes, AirTTYStreamBudget.l1MaxBytes)
            XCTAssertLessThanOrEqual(l1Final.peakInFlightBytes, AirTTYStreamBudget.l1MaxBytes + AirTTYStreamFrame.maxBytes)
            print("[bp-evidence:1MiB+replay] L1 peakEvents=\(l1Final.peakBufferedEvents) peakBytes=\(l1Final.peakBufferedBytes) peakInFlight=\(l1Final.peakInFlightBytes) | L2 peakEvents=\(l2Final.peakBufferedEvents) peakBytes=\(l2Final.peakBufferedBytes) peakInFlight=\(l2Final.peakInFlightBytes)")
        }
    }

    // Test #8d: Pure control-event flood enforces strict L2/L1 caps, actual encoded cost (M1), and exact order.
    func testPureControlEventFloodEnforcesEventCapsAndPreservesOrder() async throws {
        try await withAttachmentServer { server in
            let totalControls = 310
            let epoch = "bp-ctrl"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-ctrl", ticket: "tctrl"))

            let l2Full = ConnectionScriptGate(); let l1Full = ConnectionScriptGate()
            defer { l2Full.release(); l1Full.release() }
            let readStarts = AirTTYTestCounter(); let readCompletes = AirTTYTestCounter()

            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-ctrl", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            var burst = Data()
            for i in 0..<totalControls {
                burst.append(try AttachmentWireFixture.presenceFrame(
                    yourRole: (i % 2 == 0) ? "observer" : "controller",
                    writeMode: (i % 3 == 0) ? "shared" : "exclusive",
                    controllerDeviceName: "Dev-\(i)"
                ))
            }
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tctrl", .upgrade(
                head, steps: [.write(burst), .write(try AttachmentWireFixture.exitControlFrame(0))]
            ))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(
                l1BufferHooks: AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l1Full.release() }),
                onReadStart: { _ in readStarts.increment() }, onReadComplete: { _ in readCompletes.increment() }
            ))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in l2Full.release() }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("initial control"); _ = try await puller.next("replayEnd")
            try await l2Full.wait("L2 full on control flood", timeout: .seconds(5))
            try await l1Full.wait("L1 full on control flood", timeout: .seconds(5))

            let l1PausedRaw = await attachment.l1BufferMetrics()
            let l1Paused = try XCTUnwrap(l1PausedRaw)
            XCTAssertEqual(attachment.l2BufferMetrics().bufferedEvents, AirTTYStreamBudget.l2MaxEvents)
            XCTAssertEqual(l1Paused.bufferedEvents, AirTTYStreamBudget.l1MaxEvents)
            XCTAssertEqual(readStarts.value, readCompletes.value)
            XCTAssertLessThan(readStarts.value, totalControls)

            let events = try await puller.drainAll("drain control flood")
            var observed: [AirTTYPTYControlState] = []; var sawEnded = false
            for event in events {
                switch event {
                case .controlChanged(let state): observed.append(state)
                case .ended(let code, let error): XCTAssertEqual(code, 0); XCTAssertNil(error); sawEnded = true
                default: XCTFail("Unexpected event: \(event)")
                }
            }
            XCTAssertTrue(sawEnded); XCTAssertEqual(observed.count, totalControls)
            for (i, state) in observed.enumerated() {
                XCTAssertEqual(state.role, (i % 2 == 0) ? .observer : .controller)
                XCTAssertEqual(state.writeMode, (i % 3 == 0) ? "shared" : "exclusive")
                XCTAssertEqual(state.controllerDeviceName, "Dev-\(i)")
            }
            let l2Final = attachment.l2BufferMetrics()
            let l1FinalRaw = await attachment.l1BufferMetrics()
            let l1Final = try XCTUnwrap(l1FinalRaw)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedEvents, AirTTYStreamBudget.l2MaxEvents)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedBytes, AirTTYStreamBudget.l2MaxBytes)
            XCTAssertGreaterThan(l2Final.peakBufferedBytes, AirTTYStreamBudget.l2MaxEvents * 64, "Actual encoded JSON cost must exceed 32 B placeholder")
            XCTAssertLessThanOrEqual(l1Final.peakBufferedEvents, AirTTYStreamBudget.l1MaxEvents)
            XCTAssertLessThanOrEqual(l1Final.peakBufferedBytes, AirTTYStreamBudget.l1MaxBytes)
            print("[bp-evidence:control-flood] L1 peakEvents=\(l1Final.peakBufferedEvents) peakBytes=\(l1Final.peakBufferedBytes) peakInFlight=\(l1Final.peakInFlightBytes) | L2 peakEvents=\(l2Final.peakBufferedEvents) peakBytes=\(l2Final.peakBufferedBytes) peakInFlight=\(l2Final.peakInFlightBytes)")
        }
    }

    // Test #8e (B4): Multi-producer contention — PTY output, SSE derived state, and input feedback racing for last L2 slot.
    func testMultiProducerContentionForLastL2SlotStopsPullingL1AndEnforcesStrictBudget() async throws {
        try await withAttachmentServer { server in
            let epoch = "bp-race"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-race", ticket: "trace"))

            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-race", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=trace", .upgrade(head, allowClientDisconnect: true))

            let l2ReservedLastSlot = ConnectionScriptGate()
            let twoContendersBlocked = ConnectionScriptGate()
            let l2FullWithAllThreeBlocked = ConnectionScriptGate()
            let l1Queued18 = ConnectionScriptGate()
            defer {
                l2ReservedLastSlot.release(); twoContendersBlocked.release()
                l2FullWithAllThreeBlocked.release(); l1Queued18.release()
            }

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(AirTTYPTYReadHooks(l1BufferHooks: AirTTYStreamBufferHooks(
                onEnqueue: { metrics in if metrics.enqueueCount >= 19 { l1Queued18.release() } }
            )))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(
                onReserve: { m in if m.bufferedEvents == 15 && m.activeReservations == 1 { l2ReservedLastSlot.release() } },
                onCapacityWaitEnter: { m in
                    if m.bufferedEvents == 15 && m.waitingProducers >= 2 { twoContendersBlocked.release() }
                    if m.bufferedEvents == 16 && m.waitingProducers >= 3 { l2FullWithAllThreeBlocked.release() }
                }
            ))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("attached"); _ = try await puller.next("control"); _ = try await puller.next("replayEnd"); _ = try await puller.next("outputSize")

            let sse = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=trace", timeout: .seconds(5))

            // Fill 15 of 16 L2 slots; forwardOutput reserves slot #16 before pulling frame #16 from L1.
            var first15 = Data()
            for i in 0..<15 { first15.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(97 + i)]))) }
            try await pty.write(first15)
            try await l2ReservedLastSlot.wait("forwardOutput reserved 16th L2 slot", timeout: .seconds(5))

            // SSE producer and local input-feedback producer both contend while slot #16 is atomically reserved.
            try await sse.sendSSE("state", "\(epoch):1", try AttachmentWireFixture.sseState(sessionID: "s-race", phase: "reconnecting", attempt: 1, retryInSeconds: 2))
            _ = try await nextAirTTYTestEvent(await client.events.session("s-race"), "SSE reconnecting observed") {
                $0?.state.phase == .reconnecting
            }
            await attachment.write(Data("q".utf8), token: attachment.testToken(1))
            try await twoContendersBlocked.wait("SSE + input blocked behind reserved 16th slot", timeout: .seconds(5))
            XCTAssertEqual(attachment.l2BufferMetrics().bufferedEvents, 15)
            XCTAssertEqual(attachment.l2BufferMetrics().activeReservations, 1)

            // Deliver frames 16, 17, 18 + exit: frame 16 takes its reserved slot; L2 full MUST stop pulling #17 from L1!
            var tail = Data()
            for i in 15..<18 { tail.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(97 + i)]))) }
            tail.append(try AttachmentWireFixture.exitControlFrame(0))
            try await pty.write(tail)
            try await l1Queued18.wait("L1 received all 18 frames", timeout: .seconds(5))
            try await l2FullWithAllThreeBlocked.wait("L2 full blocks forwardOutput before pulling #17", timeout: .seconds(5))

            let l1WhilePausedRaw = await attachment.l1BufferMetrics()
            let l1WhilePaused = try XCTUnwrap(l1WhilePausedRaw)
            XCTAssertEqual(l1WhilePaused.dequeueCount, 17, "L2 full must stop pulling frame #17 from L1")
            XCTAssertEqual(l1WhilePaused.bufferedEvents, 2)

            let events = try await puller.drainAll("drain contention stream")
            let outputBytes = events.reduce(into: Data()) { acc, ev in
                if case .output(let seg) = ev { acc.append(seg.bytes) }
            }
            XCTAssertEqual(outputBytes, Data((0..<18).map { UInt8(97 + $0) }))
            XCTAssertTrue(events.contains(.reconnecting(attempt: 1, retryInSeconds: 2)))
            XCTAssertTrue(events.contains(.input(.queued(totalBytes: 1))))
            XCTAssertEqual(events.last, .ended(exitCode: 0, error: nil))
            let l2Final = attachment.l2BufferMetrics()
            XCTAssertLessThanOrEqual(l2Final.peakBufferedEvents, AirTTYStreamBudget.l2MaxEvents)
            XCTAssertLessThanOrEqual(l2Final.peakBufferedBytes, AirTTYStreamBudget.l2MaxBytes)
        }
    }

    // Test #8f (M1 & B4 / Clause 7): Control events bill actual encoded JSON cost (oversized rejects with protocol error, zero clamping) and wakeup is targeted (no wake-all).
    func testControlEventEncodedCostAndBufferTargetedWakeup() async throws {
        let smallDenied = AirTTYTerminalEvent.controlDenied(reason: "no")
        let longDenied = AirTTYTerminalEvent.controlDenied(reason: String(repeating: "x", count: 500))
        let hugeDenied = AirTTYTerminalEvent.controlDenied(reason: String(repeating: "z", count: 400_000))
        XCTAssertNotEqual(try smallDenied.validatedBufferedByteCost(), 32)
        XCTAssertGreaterThan(try longDenied.validatedBufferedByteCost(), 500)
        XCTAssertThrowsError(try hugeDenied.validatedBufferedByteCost()) { error in
            let conn = error as? AirTTYConnError
            XCTAssertEqual(conn?.code, .internal); XCTAssertEqual(conn?.stage, .channel); XCTAssertEqual(conn?.retryable, false)
        }
        XCTAssertNotEqual(try AirTTYTerminalEvent.streamGap(resumeAt: 1).validatedBufferedByteCost(), try AirTTYTerminalEvent.streamGap(resumeAt: 1_000_000).validatedBufferedByteCost())

        // Targeted wakeup: with 3 producers waiting on a full 2-slot buffer, popping 1 slot wakes ONLY 1 producer.
        let threeParked = ConnectionScriptGate(); let oneWoken = ConnectionScriptGate()
        defer { threeParked.release(); oneWoken.release() }
        let buffer = AirTTYStreamBuffer<Int>(
            maxEvents: 2, maxBytes: 1024, byteCost: { _ in 10 },
            hooks: AirTTYStreamBufferHooks(
                onCapacityWaitEnter: { if $0.waitingProducers == 3 { threeParked.release() } },
                onCapacityWaitExit: { _ in oneWoken.release() }
            )
        )
        XCTAssertTrue(buffer.tryEnqueue(1)); XCTAssertTrue(buffer.tryEnqueue(2))
        let wokenCount = AirTTYTestCounter()
        let waiters = (0..<3).map { _ in Task { let res = await buffer.reserveCapacity(); if res != nil { wokenCount.increment() }; return res } }
        defer { buffer.abort(); for task in waiters { task.cancel() } }
        try await threeParked.wait("3 producers parked", timeout: .seconds(5))

        var iter = buffer.stream().makeAsyncIterator()
        let first = await iter.next(); XCTAssertEqual(first, 1)
        try await oneWoken.wait("1 producer woken", timeout: .seconds(5))
        let snap = buffer.metrics()
        XCTAssertEqual(snap.activeReservations, 1, "Only 1 producer may acquire the single freed slot")
        XCTAssertEqual(snap.waitingProducers, 2, "Remaining 2 producers must stay asleep (no wake-all)")
        XCTAssertLessThanOrEqual(snap.peakBufferedEvents, 2)
        buffer.abort(); for task in waiters { _ = await task.value }
    }
}
