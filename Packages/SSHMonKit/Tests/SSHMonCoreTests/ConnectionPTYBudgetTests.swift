import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Deterministic Clause 7 control-event budget tests: exact 256 KiB boundary & +1B rejection,
/// JSON escape expansion overflow, explicit encoding failure (never 1-byte fallback), and
/// zero cost clamping across control frame wire payloads and derived `AirTTYTerminalEvent`s.
final class ConnectionPTYBudgetTests: XCTestCase {
    private struct FailingCostEncoder: AirTTYControlEventCostEncoder {
        struct Boom: Error {}
        func encode<Value: Encodable>(_ value: Value) throws -> Data { throw Boom() }
    }

    private func assertProtocolError(_ error: any Error, file: StaticString = #filePath, line: UInt = #line) {
        let conn = error as? AirTTYConnError
        XCTAssertEqual(conn?.code, .internal, "Expected non-retryable protocol error (.internal)", file: file, line: line)
        XCTAssertEqual(conn?.stage, .channel, "Expected channel stage protocol error", file: file, line: line)
        XCTAssertEqual(conn?.retryable, false, "Protocol error must be non-retryable", file: file, line: line)
    }

    func testControlEventAndWirePayloadExact256KiBBoundaryAndPlusOneByteRejection() throws {
        let limit = AirTTYStreamBudget.maxSingleEventBytes
        XCTAssertEqual(limit, 256 * 1024)

        // Control frame wire payload: exact 256 KiB accepted, 256 KiB + 1 byte rejected.
        let exactWireFrame = AirTTYStreamFrame(type: AirTTYPTYFrame.control, payload: Data(repeating: 0x20, count: limit))
        XCTAssertNoThrow(try exactWireFrame.validateControlPayloadBudget())
        let overWireFrame = AirTTYStreamFrame(type: AirTTYPTYFrame.control, payload: Data(repeating: 0x20, count: limit + 1))
        XCTAssertThrowsError(try overWireFrame.validateControlPayloadBudget()) { error in
            self.assertProtocolError(error)
        }

        // Derived control event (.controlDenied write & close): exact 256 KiB accepted, +1B rejected.
        for kind in [AirTTYControlDeniedKind.write, .close] {
            let overhead = try AirTTYTerminalEvent.controlDenied(reason: "", kind: kind).validatedBufferedByteCost()
            let exactReason = String(repeating: "a", count: limit - overhead)
            let exactEvent = AirTTYTerminalEvent.controlDenied(reason: exactReason, kind: kind)
            XCTAssertEqual(try exactEvent.validatedBufferedByteCost(), limit)

            let overEvent = AirTTYTerminalEvent.controlDenied(reason: exactReason + "b", kind: kind)
            XCTAssertThrowsError(try overEvent.validatedBufferedByteCost()) { error in
                self.assertProtocolError(error)
            }
            // Non-throwing shim must never clamp to maxSingleEventBytes.
            XCTAssertEqual(overEvent.bufferedByteCost, limit + 1)
        }

        // Output segments: exact 64 KiB and 256 KiB accepted, 256 KiB + 1B rejected (never clamped).
        let exactOutput = AirTTYTerminalEvent.output(.init(
            bytes: Data(repeating: 0x41, count: limit), kind: .live, offsets: 0..<UInt64(limit), shellGeneration: 1
        ))
        XCTAssertEqual(try exactOutput.validatedBufferedByteCost(), limit)
        let overOutput = AirTTYTerminalEvent.output(.init(
            bytes: Data(repeating: 0x41, count: limit + 1), kind: .live, offsets: 0..<UInt64(limit + 1), shellGeneration: 1
        ))
        XCTAssertThrowsError(try overOutput.validatedBufferedByteCost()) { error in
            self.assertProtocolError(error)
        }
    }

    func testJSONEscapeExpansionExceeding256KiBThrowsProtocolError() throws {
        let limit = AirTTYStreamBudget.maxSingleEventBytes

        // Quotes: 140,000 raw UTF-8 bytes (< 256 KiB) expand to > 280,000 JSON bytes (> 256 KiB).
        let quotes = String(repeating: "\"", count: 140_000)
        XCTAssertLessThan(quotes.utf8.count, limit)
        XCTAssertThrowsError(try AirTTYTerminalEvent.controlDenied(reason: quotes).validatedBufferedByteCost()) { error in
            self.assertProtocolError(error)
        }

        // Backslashes: 140,000 raw UTF-8 bytes expand to > 280,000 JSON bytes.
        let backslashes = String(repeating: "\\", count: 140_000)
        XCTAssertLessThan(backslashes.utf8.count, limit)
        XCTAssertThrowsError(try AirTTYTerminalEvent.controlDenied(reason: backslashes).validatedBufferedByteCost()) { error in
            self.assertProtocolError(error)
        }

        // Control chars: 45,000 raw UTF-8 bytes expand 6x (\u0001) to > 270,000 JSON bytes.
        let controlChars = String(repeating: "\u{0001}", count: 45_000)
        XCTAssertLessThan(controlChars.utf8.count, limit)
        XCTAssertThrowsError(try AirTTYTerminalEvent.controlDenied(reason: controlChars).validatedBufferedByteCost()) { error in
            self.assertProtocolError(error)
        }

        // Forward slashes: Foundation JSONEncoder escapes "/" -> "\/", expanding 140,000 bytes to > 280,000 bytes.
        let slashes = String(repeating: "/", count: 140_000)
        XCTAssertLessThan(slashes.utf8.count, limit)
        XCTAssertThrowsError(try AirTTYTerminalEvent.controlDenied(reason: slashes).validatedBufferedByteCost()) { error in
            self.assertProtocolError(error)
        }

        // controlChanged with controlLease: normal lease adds accurate bytes; escape expansion rejects.
        let noLease = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac")
        let withLease = AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-token-123456"
        )
        XCTAssertGreaterThan(
            try AirTTYTerminalEvent.controlChanged(withLease).validatedBufferedByteCost(),
            try AirTTYTerminalEvent.controlChanged(noLease).validatedBufferedByteCost()
        )
        let expandedLease = AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: controlChars
        )
        XCTAssertThrowsError(try AirTTYTerminalEvent.controlChanged(expandedLease).validatedBufferedByteCost()) { error in
            self.assertProtocolError(error)
        }
    }

    func testEncodingFailureThrowsExplicitProtocolErrorNeverFallsBackToOneByte() throws {
        // Real JSONEncoder failure on non-conforming IEEE 754 floats (zero test hooks needed).
        for invalid in [Double.nan, .infinity, -.infinity] {
            let event = AirTTYTerminalEvent.reconnecting(attempt: 1, retryInSeconds: invalid)
            XCTAssertThrowsError(try event.validatedBufferedByteCost()) { error in
                self.assertProtocolError(error)
            }
            XCTAssertGreaterThan(
                event.bufferedByteCost, AirTTYStreamBudget.maxSingleEventBytes,
                "Encoding failure must never fall back to 1 byte"
            )
        }

        // Injected failing encoder across control event variants must always throw non-retryable protocol error.
        let failingEncoder = FailingCostEncoder()
        let controlEvents: [AirTTYTerminalEvent] = [
            .controlDenied(reason: "denied", kind: .write),
            .controlDenied(reason: "close denied", kind: .close),
            .controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "l1")),
            .streamGap(resumeAt: 42),
            .shellReplaced(generation: 2),
            .daemonRestarting
        ]
        for event in controlEvents {
            XCTAssertThrowsError(try event.validatedBufferedByteCost(using: failingEncoder)) { error in
                self.assertProtocolError(error)
            }
        }
    }

    func testStreamBufferRejectsOversizedAndFailingCostAcrossAllEnqueuePathsAndReleasesReservation() async throws {
        let buffer = AirTTYStreamBuffer<Int>(
            maxEvents: 4, maxBytes: 1024, maxSingleEventBytes: 256,
            byteCost: { value in
                if value == -999 { throw AirTTYConnectionHTTP.protocolError("encode failed") }
                return value
            }
        )
        defer { buffer.abort() }

        // Unsatisfiable minBytes must never clamp or hang.
        let badRes = await buffer.reserveCapacity(minBytes: 1025)
        XCTAssertNil(badRes)
        let zeroRes = await buffer.reserveCapacity(minBytes: 0)
        XCTAssertNil(zeroRes)

        // tryEnqueue: rejects > maxSingleEventBytes (even when < maxBytes), negative, and throwing byteCost.
        XCTAssertFalse(buffer.tryEnqueue(257))
        XCTAssertFalse(buffer.tryEnqueue(-1))
        XCTAssertFalse(buffer.tryEnqueue(-999))
        XCTAssertEqual(buffer.metrics().bufferedEvents, 0)
        XCTAssertEqual(buffer.metrics().bufferedBytes, 0)

        // enqueue: throws protocol error immediately without waiting or clamping.
        do {
            _ = try await buffer.enqueue(257)
            XCTFail("Expected protocol error for cost > maxSingleEventBytes")
        } catch { assertProtocolError(error) }
        do {
            _ = try await buffer.enqueue(-999)
            XCTFail("Expected protocol error for failing byteCost")
        } catch { assertProtocolError(error) }

        // commit: rejects oversized / throwing cost AND releases reservation immediately.
        let res1Raw = await buffer.reserveCapacity()
        let res1 = try XCTUnwrap(res1Raw)
        XCTAssertEqual(buffer.metrics().activeReservations, 1)
        do {
            _ = try await buffer.commit(res1, element: 257)
            XCTFail("Expected protocol error on oversized commit")
        } catch { assertProtocolError(error) }
        XCTAssertEqual(buffer.metrics().activeReservations, 0, "Reservation must release immediately on error")

        let res2Raw = await buffer.reserveCapacity()
        let res2 = try XCTUnwrap(res2Raw)
        do {
            _ = try await buffer.commit(res2, element: -999)
            XCTFail("Expected protocol error on failing byteCost commit")
        } catch { assertProtocolError(error) }
        XCTAssertEqual(buffer.metrics().activeReservations, 0)

        // commitFrame: if ANY item exceeds maxSingleEventBytes, rejects atomically & releases reservation.
        let res3Raw = await buffer.reserveCapacity()
        let res3 = try XCTUnwrap(res3Raw)
        do {
            _ = try await buffer.commitFrame(res3, items: [(100, 100), (257, 257)])
            XCTFail("Expected protocol error on batch containing oversized item")
        } catch { assertProtocolError(error) }
        XCTAssertEqual(buffer.metrics().activeReservations, 0)
        XCTAssertEqual(buffer.metrics().bufferedEvents, 0)

        // Valid 256-byte commit succeeds cleanly after all rejected attempts.
        let res4Raw = await buffer.reserveCapacity()
        let res4 = try XCTUnwrap(res4Raw)
        let committed = try await buffer.commit(res4, element: 256)
        XCTAssertTrue(committed)
        XCTAssertEqual(buffer.metrics().bufferedEvents, 1)
        XCTAssertEqual(buffer.metrics().bufferedBytes, 256)
    }

    func testExactMaxBytesEnqueueWithActiveReservationUnblocksWhenConsumerPulls() async throws {
        let limit = AirTTYStreamBudget.maxSingleEventBytes
        let parked = ConnectionScriptGate()
        let delivered = ConnectionScriptGate()
        defer { parked.release(); delivered.release() }

        let buffer = AirTTYStreamBuffer<String>(
            maxEvents: AirTTYStreamBudget.l2MaxEvents,
            maxBytes: limit,
            maxSingleEventBytes: limit,
            byteCost: { _ in limit },
            hooks: AirTTYStreamBufferHooks(onCapacityWaitEnter: { _ in parked.release() })
        )
        defer { buffer.abort() }

        // Producer A holds an active reservation (reservedMinBytes == 1) on an empty buffer.
        let reservationRaw = await buffer.reserveCapacity(minBytes: 1)
        let reservation = try XCTUnwrap(reservationRaw)
        defer { reservation.cancel() }

        // Producer B enqueues an exact-maxBytes (256 KiB) event: 1 + 262,144 > 262,144, so it parks in enqueueWaiters.
        let enqueueTask = Task {
            try await buffer.enqueue("exact-256k", onDelivered: { delivered.release() })
        }
        defer { enqueueTask.cancel() }
        try await parked.wait("exact-maxBytes enqueue parked behind active reservation", timeout: .seconds(5))
        XCTAssertEqual(buffer.metrics().bufferedEvents, 0)
        XCTAssertEqual(buffer.metrics().waitingProducers, 1)

        // Consumer pulling `next()` MUST dequeue directly from enqueueWaiters without deadlocking!
        let pulled = try await withAirTTYTestDeadline("consumer pulls exact-maxBytes event") {
            var iter = buffer.stream().makeAsyncIterator()
            return await iter.next()
        }
        XCTAssertEqual(pulled, "exact-256k")
        try await delivered.wait("onDelivered fired strictly on dequeue", timeout: .seconds(5))
        let accepted = try await withAirTTYTestDeadline("enqueueTask completed") { try await enqueueTask.value }
        XCTAssertTrue(accepted)
        XCTAssertLessThanOrEqual(buffer.metrics().peakBufferedBytes, limit)
    }

    func testRealSocketControlFrameExact256KiBAcceptedAndPlusOneByteTerminatesWithoutHang() async throws {
        let limit = AirTTYStreamBudget.maxSingleEventBytes
        let overhead = try AirTTYTerminalEvent.controlDenied(reason: "", kind: .write).validatedBufferedByteCost()

        // Subcase 1: Exact 256 KiB derived control event (and <= 256 KiB wire frame) is accepted cleanly.
        try await withAttachmentServer { server in
            let epoch = "budget-exact"
            let allowExactControl = ConnectionScriptGate()
            let bufferedExact = ConnectionScriptGate()
            defer { allowExactControl.release(); bufferedExact.release() }
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-exact", ticket: "texact"))
            let exactReason = String(repeating: "a", count: limit - overhead)
            let wirePayload = Data(#"{"type":"control_denied","reason":"\#(exactReason)"}"#.utf8)
            XCTAssertEqual(wirePayload.count, limit)
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-exact", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
            let exitFrame = try AttachmentWireFixture.exitControlFrame(0)
            let tail = streamFrame(AttachmentWireFixture.controlFrame, wirePayload) + exitFrame
            await server.enqueue("GET /v1/conn/stream/pty?ticket=texact", .upgrade(
                head, steps: [.wait(allowExactControl), .write(tail)]
            ))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(onEnqueue: { m in
                if m.bufferedBytes == limit { bufferedExact.release() }
            }))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd")
            allowExactControl.release()
            try await bufferedExact.wait("exact 256 KiB event buffered in L2", timeout: .seconds(5))
            try await puller.expect(.controlDenied(reason: exactReason, kind: .write), "exact 256 KiB controlDenied accepted")
            try await puller.expect(.ended(exitCode: 0, error: nil), "normal exit")
            try await puller.expect(nil, "eof")
            XCTAssertEqual(attachment.l2BufferMetrics().peakBufferedBytes, limit)
        }

        // Subcase 2: 256 KiB + 1 byte wire control frame terminates with protocol error, releases reservation, no hang.
        try await withAttachmentServer { server in
            let epoch = "budget-over"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-over", ticket: "tover"))
            let overReason = String(repeating: "a", count: limit - overhead + 1)
            let overWire = Data(#"{"type":"control_denied","reason":"\#(overReason)"}"#.utf8)
            XCTAssertEqual(overWire.count, limit + 1)
            let frames = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-over", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("ok".utf8))
                + streamFrame(AttachmentWireFixture.controlFrame, overWire)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tover", .upgrade(frames, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd"); _ = try await puller.next("size")
            try await puller.expect(.output(.init(bytes: Data("ok".utf8), kind: .live, offsets: 0..<2, shellGeneration: 1)), "prior output drained")
            guard case .ended(nil, let error?) = try await puller.next("protocol error ended") else {
                return XCTFail("Expected non-retryable protocol error for 256 KiB + 1B control frame")
            }
            assertProtocolError(error)
            try await puller.expect(nil, "single ended")
            XCTAssertEqual(attachment.l2BufferMetrics().activeReservations, 0)
            let l1Metrics = await attachment.l1BufferMetrics()
            XCTAssertEqual(l1Metrics?.activeReservations, 0)
        }
    }

    func testRealSocketJSONEscapeExpansionOver256KiBTerminatesWithProtocolError() async throws {
        try await verifyEscapeExpansion(terminal: false)
    }

    func testOversizedEscapedErrorIsReplacedByProtocolError() async throws {
        try await verifyEscapeExpansion(terminal: true)
        let buffer = AirTTYStreamBuffer<AirTTYTerminalEvent>(
            maxEvents: 1, maxBytes: AirTTYStreamBudget.l2MaxBytes,
            maxSingleEventBytes: AirTTYStreamBudget.maxSingleEventBytes,
            byteCost: { try $0.validatedBufferedByteCost() }
        )
        let puller = TerminalEventPuller(buffer.stream())
        let oversized = AirTTYConnError(code: .invalidRequest, message: String(repeating: "/", count: 140_000))
        buffer.finish(delivering: .ended(exitCode: nil, error: oversized))
        guard case .ended(nil, let replacement?) = try await puller.next("terminal budget") else {
            return XCTFail("Expected replacement protocol error")
        }
        assertProtocolError(replacement)
        try await puller.expect(nil, "one bounded terminal")
    }

    private func verifyEscapeExpansion(terminal: Bool) async throws {
        try await withAttachmentServer { server in
            let epoch = "budget-escape"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-esc", ticket: "tesc"))

            // Raw wire JSON contains 140,000 unescaped "/" (~140 KiB < 256 KiB, passes wire payload check!),
            // while Foundation JSONEncoder escapes "/" -> "\/", expanding the derived event to > 280 KiB (> 256 KiB)!
            let slashes = String(repeating: "/", count: 140_000)
            let wirePayload = terminal
                ? Data(#"{"type":"error","error":{"code":"invalidRequest","message":"\#(slashes)","retryable":false,"stage":"channel"}}"#.utf8)
                : Data(#"{"type":"control_denied","reason":"\#(slashes)"}"#.utf8)
            XCTAssertLessThan(wirePayload.count, AirTTYStreamBudget.maxSingleEventBytes)
            let frames = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-esc", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("before".utf8))
                + streamFrame(AttachmentWireFixture.controlFrame, wirePayload)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tesc", .upgrade(frames, allowClientDisconnect: true))

            let client = ConnectionClient(transport: server)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached"); _ = try await puller.next("ctrl"); _ = try await puller.next("replayEnd"); _ = try await puller.next("size")
            try await puller.expect(.output(.init(bytes: Data("before".utf8), kind: .live, offsets: 0..<6, shellGeneration: 1)), "prior output drained")
            guard case .ended(nil, let error?) = try await puller.next("escape-expansion protocol error") else {
                return XCTFail("Expected protocol error when JSON escape expansion exceeds 256 KiB")
            }
            assertProtocolError(error)
            try await puller.expect(nil, "single ended")
            XCTAssertEqual(attachment.l2BufferMetrics().activeReservations, 0)
            let l1Metrics = await attachment.l1BufferMetrics()
            XCTAssertEqual(l1Metrics?.activeReservations, 0)
        }
    }
}
